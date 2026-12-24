-- | CoreFn IR binary codec synthesizer.
-- |
-- | Inspects `mu`'s post-inference typed IR (`CoreFnType` + `DataDecl`) and
-- | synthesizes native PureScript `CoreFn.Expr` encoders and decoders directly
-- | over `Octo.Wire` primitives, before PBO runs on each target slice.
-- |
-- | ADT codecs (including directly and mutually recursive ADTs) are hoisted into
-- | top-level bindings in `Octo.Gen.Codecs` so codecs are deduplicated across
-- | call sites and never rely on local recursive Effect closures.
module Octo.Compiler.CodecGen
  ( TypeRegistry
  , AdtEntry
  , CodecState
  , codecsModuleName
  , emptyCodecState
  , buildCodecsModule
  , buildTypeRegistry
  , validateWireType
  , canonicalTypeKey
  , prettyType
  , genEncodeExpr
  , genDecodeExpr
  , mkWireVar
  , mkEffectTy
  , mkBytesTy
  , mkWriterTy
  , mkReaderTy
  , mkOnTy
  , isBytesType
  , isArrayBufferType
  , collectTypeAdts
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl, intercalate)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Mu.CoreFn.Types
  ( Ann
  , Bind(..)
  , Binder(..)
  , CaseAlternative(..)
  , ConstructorType(..)
  , CoreFnType(..)
  , DataDecl
  , Expr(..)
  , Literal(..)
  , Meta(..)
  , Module
  , ModuleName
  , Qualified(..)
  , SourceSpan
  , emptySpan
  , typedAnn
  )
import Octo.Compiler.Target (Target, targetToCoreFnType)

type CtorFieldInfo =
  { ctorName :: String
  , fieldNames :: Array String
  , fieldTypes :: Array CoreFnType
  }

type AdtEntry =
  { modName :: ModuleName
  , decl :: DataDecl
  , ctorType :: ConstructorType
  , ctors :: Array CtorFieldInfo
  }

type TypeRegistry = Map (Array String) AdtEntry

type CodecBinding =
  { ann :: Ann
  , ident :: String
  , expr :: Expr
  }

type CodecState =
  { nextId :: Int
  , encMap :: Map String String
  , decMap :: Map String String
  , bindings :: Array CodecBinding
  }

codecsModuleName :: ModuleName
codecsModuleName = [ "Octo", "Gen", "Codecs" ]

emptyCodecState :: CodecState
emptyCodecState =
  { nextId: 0
  , encMap: Map.empty
  , decMap: Map.empty
  , bindings: []
  }

buildCodecsModule :: CodecState -> Maybe Module
buildCodecsModule st
  | Array.null st.bindings = Nothing
  | otherwise =
      let
        sp = emptySpan
        decls = [ Rec st.bindings ]
        exports = map _.ident st.bindings
      in
        Just
          { sourceSpan: sp
          , moduleName: codecsModuleName
          , modulePath: ".octopurs/gen/Codecs.purs"
          , imports: []
          , exports
          , reExports: []
          , foreigns: []
          , decls
          , dataDecls: []
          , classDecls: []
          , comments: []
          , builtWith: "0.15.15"
          }

buildTypeRegistry :: Array Module -> TypeRegistry
buildTypeRegistry mods = foldl addMod Map.empty mods
  where
  addMod :: TypeRegistry -> Module -> TypeRegistry
  addMod acc m =
    let
      ctorFieldsMap :: Map String (Array String)
      ctorFieldsMap = foldl collectCtorFields Map.empty m.decls
    in
      foldl
        (\reg d ->
          let
            fqn = Array.snoc m.moduleName d.name
            ctorType = if Array.length d.constructors == 1 then ProductType else SumType
            ctors = map
              (\c ->
                let
                  fNames = case Map.lookup c.name ctorFieldsMap of
                    Just ns -> ns
                    Nothing -> Array.mapWithIndex (\i _ -> "value" <> show i) c.fields
                in
                  { ctorName: c.name
                  , fieldNames: fNames
                  , fieldTypes: c.fields
                  }
              )
              d.constructors
          in
            Map.insert fqn { modName: m.moduleName, decl: d, ctorType, ctors } reg
        )
        acc
        m.dataDecls

  collectCtorFields :: Map String (Array String) -> Bind -> Map String (Array String)
  collectCtorFields mp = case _ of
    NonRec _ ident (Constructor _ _ _ fieldNames) -> Map.insert ident fieldNames mp
    _ -> mp

mkUint8Ty :: CoreFnType
mkUint8Ty = CFAdt [ "Data", "ArrayBuffer", "Types", "Uint8" ] []

mkBytesTy :: CoreFnType
mkBytesTy = CFAdt [ "Data", "ArrayBuffer", "Types", "ArrayView" ] [ mkUint8Ty ]

mkWriterTy :: CoreFnType
mkWriterTy = CFAdt [ "Octo", "Runtime", "Writer" ] []

mkReaderTy :: CoreFnType
mkReaderTy = CFAdt [ "Octo", "Runtime", "Reader" ] []

mkEffectTy :: CoreFnType -> CoreFnType
mkEffectTy a = CFAdt [ "Effect", "Effect" ] [ a ]

mkOnTy :: Target -> CoreFnType -> CoreFnType
mkOnTy t a = CFAdt [ "Octo", "On" ] [ targetToCoreFnType t, a ]

isUint8Tag :: CoreFnType -> Boolean
isUint8Tag = case _ of
  CFAdt [ "Data", "ArrayBuffer", "Types", "Uint8" ] [] -> true
  _ -> false

isBytesType :: CoreFnType -> Boolean
isBytesType = case _ of
  CFAdt [ "Data", "ArrayBuffer", "Types", "Uint8Array" ] [] -> true
  CFAdt [ "Data", "ArrayBuffer", "Types", "ArrayView" ] [ elem ] -> isUint8Tag elem
  CFTypeApp (CFAdt [ "Data", "ArrayBuffer", "Types", "ArrayView" ] []) [ elem ] -> isUint8Tag elem
  _ -> false

isHandleType :: CoreFnType -> Boolean
isHandleType = case _ of
  CFAdt [ "Octo", "Handle" ] [ _, _ ] -> true
  _ -> false

isNodeImmBufferType :: CoreFnType -> Boolean
isNodeImmBufferType = case _ of
  CFAdt [ "Node", "Buffer", "Immutable", "ImmutableBuffer" ] [] -> true
  _ -> false

isNodeMutBufferType :: CoreFnType -> Boolean
isNodeMutBufferType = case _ of
  CFAdt [ "Node", "Buffer", "Buffer" ] [] -> true
  _ -> false

isArrayBufferType :: CoreFnType -> Boolean
isArrayBufferType = case _ of
  CFAdt [ "Data", "ArrayBuffer", "Types", "ArrayBuffer" ] [] -> true
  _ -> false

encodeNodeImmBuffer :: SourceSpan -> Expr -> Expr -> Expr
encodeNodeImmBuffer sp wExpr immValExpr =
  let
    immTy = CFAdt [ "Node", "Buffer", "Immutable", "ImmutableBuffer" ] []
    encTy = CFAdt [ "Node", "Encoding", "Encoding" ] []
    hexCtor = Var (annOf sp encTy) (Qualified (Just [ "Node", "Encoding" ]) "Hex")
    toStrFn = Var (annOf sp (CFFunc [ encTy, immTy ] CFString)) (Qualified (Just [ "Node", "Buffer", "Immutable" ]) "toString")
    hexStr = App (annOf sp CFString) (App (annOf sp (CFFunc [ immTy ] CFString)) toStrFn hexCtor) immValExpr
    bytesExpr = App (annOf sp mkBytesTy) (mkRuntimeVar sp "bytesFromHex" (CFFunc [ CFString ] mkBytesTy)) hexStr
    effUnit = mkEffectTy CFUnit
  in
    App (annOf sp effUnit)
      (App (annOf sp (CFFunc [ mkBytesTy ] effUnit)) (mkRuntimeVar sp "writeBytes" (CFFunc [ mkWriterTy, mkBytesTy ] effUnit)) wExpr)
      bytesExpr

decodeNodeImmBuffer :: SourceSpan -> Int -> Expr -> Expr
decodeNodeImmBuffer sp depth rExpr =
  let
    immTy = CFAdt [ "Node", "Buffer", "Immutable", "ImmutableBuffer" ] []
    encTy = CFAdt [ "Node", "Encoding", "Encoding" ] []
    hexCtor = Var (annOf sp encTy) (Qualified (Just [ "Node", "Encoding" ]) "Hex")
    fromStrFn = Var (annOf sp (CFFunc [ CFString, encTy ] immTy)) (Qualified (Just [ "Node", "Buffer", "Immutable" ]) "fromString")
    bsName = "__octo_nbs_" <> show depth
    bsVar = Var (annOf sp mkBytesTy) (Qualified Nothing bsName)
    readBsCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "readBytes" (CFFunc [ mkReaderTy ] (mkEffectTy mkBytesTy))) rExpr
    hexStr = App (annOf sp CFString) (mkRuntimeVar sp "bytesToHex" (CFFunc [ mkBytesTy ] CFString)) bsVar
    immVal = App (annOf sp immTy) (App (annOf sp (CFFunc [ encTy ] immTy)) fromStrFn hexStr) hexCtor
  in
    mkBindEff sp mkBytesTy immTy readBsCall bsName (mkPureEff sp immTy immVal)

annOf :: SourceSpan -> CoreFnType -> Ann
annOf sp ty = typedAnn sp ty Nothing

annMeta :: SourceSpan -> CoreFnType -> Meta -> Ann
annMeta sp ty m = typedAnn sp ty (Just m)

mkWireVar :: SourceSpan -> String -> CoreFnType -> Expr
mkWireVar sp name ty = Var (annOf sp ty) (Qualified (Just [ "Octo", "Wire" ]) name)

mkRuntimeVar :: SourceSpan -> String -> CoreFnType -> Expr
mkRuntimeVar sp name ty = Var (annOf sp ty) (Qualified (Just [ "Octo", "Runtime" ]) name)

mkCodecVar :: SourceSpan -> String -> CoreFnType -> Expr
mkCodecVar sp name ty = Var (annOf sp ty) (Qualified (Just codecsModuleName) name)

mkSeqEff :: SourceSpan -> Expr -> Expr -> Expr
mkSeqEff sp e1 e2 =
  let
    effUnit = mkEffectTy CFUnit
    fnTy = CFFunc [ effUnit, effUnit ] effUnit
    app1Ty = CFFunc [ effUnit ] effUnit
  in
    App (annOf sp effUnit)
      (App (annOf sp app1Ty) (mkWireVar sp "seqEff" fnTy) e1)
      e2

mkBindEff :: SourceSpan -> CoreFnType -> CoreFnType -> Expr -> String -> Expr -> Expr
mkBindEff sp tyA tyB ma binderName body =
  let
    effA = mkEffectTy tyA
    effB = mkEffectTy tyB
    contTy = CFFunc [ tyA ] effB
    polyTy = CFForAll [ "a", "b" ] (CFFunc [ mkEffectTy (CFTypeVar "a"), CFFunc [ CFTypeVar "a" ] (mkEffectTy (CFTypeVar "b")) ] (mkEffectTy (CFTypeVar "b")))
    t1Ty = CFForAll [ "b" ] (CFFunc [ effA, CFFunc [ tyA ] (mkEffectTy (CFTypeVar "b")) ] (mkEffectTy (CFTypeVar "b")))
    instTy = CFFunc [ effA, contTy ] effB
    headExpr =
      TypeApp (annOf sp instTy)
        (TypeApp (annOf sp t1Ty) (mkWireVar sp "bindEff" polyTy) tyA)
        tyB
  in
    App (annOf sp effB)
      (App (annOf sp (CFFunc [ contTy ] effB)) headExpr ma)
      (Abs (annOf sp contTy) binderName body)

mkPureEff :: SourceSpan -> CoreFnType -> Expr -> Expr
mkPureEff sp tyA val =
  let
    effA = mkEffectTy tyA
    polyTy = CFForAll [ "a" ] (CFFunc [ CFTypeVar "a" ] (mkEffectTy (CFTypeVar "a")))
    instTy = CFFunc [ tyA ] effA
    headExpr = TypeApp (annOf sp instTy) (mkWireVar sp "pureEff" polyTy) tyA
  in
    App (annOf sp effA) headExpr val

substType :: Map String CoreFnType -> CoreFnType -> CoreFnType
substType sub = go
  where
  go = case _ of
    CFTypeVar v -> case Map.lookup v sub of
      Just t -> t
      Nothing -> CFTypeVar v
    CFArray t -> CFArray (go t)
    CFAdt fqn args -> CFAdt fqn (map go args)
    CFTypeApp c args -> CFTypeApp (go c) (map go args)
    CFFunc args ret -> CFFunc (map go args) (go ret)
    CFRecord r -> CFRecord (go r)
    CFRow fs mTail -> CFRow (map (\(Tuple k v) -> Tuple k (go v)) fs) (map go mTail)
    CFForAll vs b ->
      let sub' = foldl (\m v -> Map.delete v m) sub vs
      in CFForAll vs (substType sub' b)
    CFTypeLam vs b ->
      let sub' = foldl (\m v -> Map.delete v m) sub vs
      in CFTypeLam vs (substType sub' b)
    CFConstrainedType cs b ->
      CFConstrainedType (map (\(Tuple q as) -> Tuple q (map go as)) cs) (go b)
    other -> other

-- | Collect all ADT FQNs referenced inside a `CoreFnType`.
collectTypeAdts :: TypeRegistry -> CoreFnType -> Set (Array String)
collectTypeAdts reg = go Set.empty
  where
  go visited = case _ of
    CFArray t -> go visited t
    CFRecord r -> go visited r
    CFRow fs mTail ->
      let
        s1 = foldl (\acc (Tuple _ t) -> Set.union acc (go visited t)) Set.empty fs
      in case mTail of
        Nothing -> s1
        Just tailTy -> Set.union s1 (go visited tailTy)
    CFAdt fqn args ->
      let
        argAdts = foldl (\acc a -> Set.union acc (go visited a)) Set.empty args
      in
        if Set.member fqn visited then Set.insert fqn argAdts
        else case Map.lookup fqn reg of
          Nothing -> Set.insert fqn argAdts
          Just entry ->
            let
              visited' = Set.insert fqn visited
              sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
              ctorAdts = foldl
                (\acc c ->
                  foldl (\a2 ft -> Set.union a2 (go visited' (substType sub ft))) acc c.fieldTypes
                )
                Set.empty
                entry.ctors
            in
              Set.insert fqn (Set.union argAdts ctorAdts)
    _ -> Set.empty

-- | Validate that a `CoreFnType` can legally cross a UDS boundary.
validateWireType :: TypeRegistry -> CoreFnType -> Either String Unit
validateWireType reg = go Set.empty
  where
  go :: Set (Array String) -> CoreFnType -> Either String Unit
  go visited ty
    | isBytesType ty = Right unit
    | isArrayBufferType ty = Right unit
    | otherwise = case ty of
        CFInt -> Right unit
        CFNumber -> Right unit
        CFString -> Right unit
        CFBoolean -> Right unit
        CFChar -> Right unit
        CFUnit -> Right unit
        CFArray elemTy -> go visited elemTy
        CFRecord (CFRow fields Nothing) ->
          traverseUnit (\(Tuple _ ft) -> go visited ft) fields
        CFRecord _ ->
          Left ("cannot serialize open polymorphic record row " <> prettyType ty <> " across runtime boundary")
        CFFunc _ _ ->
          Left ("cannot serialize function/closure (" <> prettyType ty <> ") across runtime boundary")
        CFForAll _ _ ->
          Left ("cannot serialize polymorphic value (" <> prettyType ty <> ") across runtime boundary")
        CFConstrainedType _ _ ->
          Left ("cannot serialize constrained polymorphic value (" <> prettyType ty <> ") across runtime boundary")
        CFTypeVar v ->
          Left ("cannot serialize uninstantiated type variable '" <> v <> "' across runtime boundary")
        CFAny ->
          Left "cannot serialize erased Any type across runtime boundary"
        CFAdt [ "Octo", "On" ] _ ->
          Left ("cannot serialize unexecuted On computation (" <> prettyType ty <> ") across runtime boundary")
        CFAdt [ "Effect", "Effect" ] _ ->
          Left ("cannot serialize unexecuted Effect (" <> prettyType ty <> ") across runtime boundary")
        CFAdt fqn args
          | isHandleType ty -> Right unit
          | isNodeImmBufferType ty -> Right unit
          | isNodeMutBufferType ty -> Right unit
          | Set.member fqn visited -> Right unit
          | otherwise -> case Map.lookup fqn reg of
              Nothing ->
                Left ("cannot serialize opaque foreign type " <> intercalate "." fqn <> " (wrap it in Octo.Handle or Octo.Resource)")
              Just entry ->
                let
                  visited' = Set.insert fqn visited
                  sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                in
                  traverseUnit
                    (\c -> traverseUnit (\ft -> go visited' (substType sub ft)) c.fieldTypes)
                    entry.ctors
        other ->
          Left ("unsupported wire type " <> prettyType other)

traverseUnit :: forall a. (a -> Either String Unit) -> Array a -> Either String Unit
traverseUnit f xs = go 0
  where
  n = Array.length xs
  go i
    | i >= n = Right unit
    | otherwise = case Array.index xs i of
        Nothing -> Right unit
        Just x -> case f x of
          Left err -> Left err
          Right _ -> go (i + 1)

-- | Deterministic canonical schema signature for `OCTO_SCHEMA_HASH`.
canonicalTypeKey :: TypeRegistry -> CoreFnType -> String
canonicalTypeKey reg = go Set.empty
  where
  go visited ty
    | isBytesType ty = "Uint8Array"
    | isArrayBufferType ty = "ArrayBuffer"
    | otherwise = case ty of
        CFInt -> "Int"
        CFNumber -> "Number"
        CFString -> "String"
        CFBoolean -> "Boolean"
        CFChar -> "Char"
        CFUnit -> "Unit"
        CFArray t -> "Array<" <> go visited t <> ">"
        CFRecord (CFRow fields Nothing) ->
          let sorted = Array.sortWith (\(Tuple k _) -> k) fields
          in "{" <> intercalate "," (map (\(Tuple k v) -> k <> ":" <> go visited v) sorted) <> "}"
        CFAdt fqn args
          | isNodeImmBufferType ty -> "NodeImmBuffer"
          | isNodeMutBufferType ty -> "NodeBuffer"
          | isHandleType ty -> "Handle<" <> intercalate "," (map (go visited) args) <> ">"
          | Set.member fqn visited -> "Rec<" <> intercalate "." fqn <> ">"
          | otherwise -> case Map.lookup fqn reg of
              Nothing -> "Opaque<" <> intercalate "." fqn <> ">"
              Just entry ->
                let
                  visited' = Set.insert fqn visited
                  sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                  ctorSigs = map
                    (\c -> c.ctorName <> "(" <> intercalate "," (map (go visited' <<< substType sub) c.fieldTypes) <> ")")
                    entry.ctors
                in
                  intercalate "." fqn <> "[" <> intercalate "|" ctorSigs <> "]"
        other -> prettyType other

prettyType :: CoreFnType -> String
prettyType ty
  | isBytesType ty = "Uint8Array"
  | isArrayBufferType ty = "ArrayBuffer"
  | otherwise = case ty of
  CFInt -> "Int"
  CFNumber -> "Number"
  CFString -> "String"
  CFBoolean -> "Boolean"
  CFChar -> "Char"
  CFUnit -> "Unit"
  CFAny -> "Any"
  CFTypeLevelString s -> show s
  CFTypeVar v -> v
  CFArray t -> "Array (" <> prettyType t <> ")"
  CFRecord (CFRow fs mTail) ->
    let
      sorted = Array.sortWith (\(Tuple k _) -> k) fs
      body = intercalate ", " (map (\(Tuple k v) -> k <> " :: " <> prettyType v) sorted)
    in case mTail of
      Nothing -> "{ " <> body <> " }"
      Just t -> "{ " <> body <> " | " <> prettyType t <> " }"
  CFRecord r -> "Record (" <> prettyType r <> ")"
  CFRow fs _ -> intercalate ", " (map (\(Tuple k v) -> k <> " :: " <> prettyType v) fs)
  CFAdt fqn [] -> shortName fqn
  CFAdt fqn args -> shortName fqn <> " " <> intercalate " " (map prettyAtom args)
  CFTypeApp c args -> prettyAtom c <> " " <> intercalate " " (map prettyAtom args)
  CFFunc args ret -> intercalate " -> " (map prettyAtom args) <> " -> " <> prettyType ret
  CFForAll vs b -> "forall " <> intercalate " " vs <> ". " <> prettyType b
  CFTypeLam vs b -> "\\" <> intercalate " " vs <> " -> " <> prettyType b
  CFConstrainedType _ b -> prettyType b
  where
  shortName fqn = case Array.last fqn of
    Just n -> n
    Nothing -> "?"
  prettyAtom t = case t of
    CFAdt _ args | not (Array.null args) -> "(" <> prettyType t <> ")"
    CFFunc _ _ -> "(" <> prettyType t <> ")"
    CFArray _ -> "(" <> prettyType t <> ")"
    _ -> prettyType t

-- | Synthesize a CoreFn `Effect Unit` expression writing `valExpr` of type `ty` into `writerExpr`.
genEncodeExpr
  :: TypeRegistry
  -> SourceSpan
  -> CoreFnType
  -> Expr
  -> Expr
  -> CodecState
  -> Either String (Tuple Expr CodecState)
genEncodeExpr reg sp ty0 writerExpr valExpr st0 =
  go 0 ty0 writerExpr valExpr st0
  where
  effUnit = mkEffectTy CFUnit
  wTy = mkWriterTy

  primWrite :: String -> CoreFnType -> Expr -> Expr -> Expr
  primWrite fnName argTy w v =
    let
      fnTy = CFFunc [ wTy, argTy ] effUnit
      app1Ty = CFFunc [ argTy ] effUnit
      varExpr =
        if fnName == "writeUnit" || fnName == "writeChar" then mkWireVar sp fnName fnTy
        else mkRuntimeVar sp fnName fnTy
    in
      App (annOf sp effUnit)
        (App (annOf sp app1Ty) varExpr w)
        v

  go :: Int -> CoreFnType -> Expr -> Expr -> CodecState -> Either String (Tuple Expr CodecState)
  go depth ty w v st
    | isBytesType ty = Right (Tuple (primWrite "writeBytes" mkBytesTy w v) st)
    | isArrayBufferType ty = Right (Tuple (primWrite "writeArrayBufferRaw" ty w v) st)
    | otherwise = case ty of
        CFInt -> Right (Tuple (primWrite "writeI32" CFInt w v) st)
        CFNumber -> Right (Tuple (primWrite "writeF64" CFNumber w v) st)
        CFString -> Right (Tuple (primWrite "writeString" CFString w v) st)
        CFBoolean -> Right (Tuple (primWrite "writeBool" CFBoolean w v) st)
        CFChar -> Right (Tuple (primWrite "writeChar" CFChar w v) st)
        CFUnit -> Right (Tuple (primWrite "writeUnit" CFUnit w v) st)
        CFArray elemTy -> do
          let elemVarName = "__octo_el_" <> show depth
          let wParamName = "__octo_aw_" <> show depth
          let wParamExpr = Var (annOf sp wTy) (Qualified Nothing wParamName)
          let elemVarExpr = Var (annOf sp elemTy) (Qualified Nothing elemVarName)
          Tuple elemBody st1 <- go (depth + 1) elemTy wParamExpr elemVarExpr st
          let encFnTy = CFFunc [ wTy, elemTy ] effUnit
          let encFn = Abs (annOf sp encFnTy) wParamName (Abs (annOf sp (CFFunc [ elemTy ] effUnit)) elemVarName elemBody)
          let polyTy = CFForAll [ "a" ] (CFFunc [ wTy, CFFunc [ wTy, CFTypeVar "a" ] effUnit, CFArray (CFTypeVar "a") ] effUnit)
          let instTy = CFFunc [ wTy, encFnTy, CFArray elemTy ] effUnit
          let headExpr = TypeApp (annOf sp instTy) (mkWireVar sp "writeArray" polyTy) elemTy
          let
            callExpr =
              App (annOf sp effUnit)
                (App (annOf sp (CFFunc [ CFArray elemTy ] effUnit))
                  (App (annOf sp (CFFunc [ encFnTy, CFArray elemTy ] effUnit)) headExpr w)
                  encFn)
                v
          Right (Tuple callExpr st1)
        CFRecord (CFRow fields Nothing) -> do
          let sorted = Array.sortWith (\(Tuple k _) -> k) fields
          if Array.null sorted then
            Right (Tuple (mkPureEff sp CFUnit (Var (annOf sp CFUnit) (Qualified (Just [ "Data", "Unit" ]) "unit"))) st)
          else do
            let recBindName = "__octo_rec_" <> show depth
            let recVar = Var (annOf sp ty) (Qualified Nothing recBindName)
            Tuple stmts st1 <- traverseFields (depth + 1) w recVar sorted st
            let seqBody = foldl1Seq sp stmts
            Right (Tuple (Let (annOf sp effUnit) [ NonRec (annOf sp ty) recBindName v ] seqBody) st1)
        CFAdt fqn args
          | isHandleType ty -> Right (Tuple (primWrite "writeI32" CFInt w v) st)
          | isNodeImmBufferType ty ->
              Right (Tuple (encodeNodeImmBuffer sp w v) st)
          | isNodeMutBufferType ty ->
              let
                immTy = CFAdt [ "Node", "Buffer", "Immutable", "ImmutableBuffer" ] []
                freezeVar = Var (annOf sp (CFFunc [ ty ] (mkEffectTy immTy))) (Qualified (Just [ "Node", "Buffer" ]) "unsafeFreeze")
                freezeCall = App (annOf sp (mkEffectTy immTy)) freezeVar v
                ibName = "__octo_ib_" <> show depth
                ibVar = Var (annOf sp immTy) (Qualified Nothing ibName)
              in
                Right (Tuple (mkBindEff sp immTy CFUnit freezeCall ibName (encodeNodeImmBuffer sp w ibVar)) st)
          | otherwise ->
              let
                recKey = canonicalTypeKey reg ty
                fnTy = CFFunc [ wTy, ty ] effUnit
                callCodec fnName =
                  App (annOf sp effUnit)
                    (App (annOf sp (CFFunc [ ty ] effUnit)) (mkCodecVar sp fnName fnTy) w)
                    v
              in case Map.lookup recKey st.encMap of
                Just fnName -> Right (Tuple (callCodec fnName) st)
                Nothing -> case Map.lookup fqn reg of
                  Nothing ->
                    Left ("cannot synthesize encoder for opaque type " <> intercalate "." fqn)
                  Just entry -> do
                    let fnName = "enc_" <> show st.nextId
                    let st1 = st { nextId = st.nextId + 1, encMap = Map.insert recKey fnName st.encMap }
                    let wName = "__octo_ew"
                    let vName = "__octo_ev"
                    let wVar = Var (annOf sp wTy) (Qualified Nothing wName)
                    let vVar = Var (annOf sp ty) (Qualified Nothing vName)
                    let sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                    Tuple alts st2 <- buildCtorEncodeAlts 0 entry ty sub wVar st1
                    let caseExpr = Case (annOf sp effUnit) [ vVar ] alts
                    let fnExpr = Abs (annOf sp fnTy) wName (Abs (annOf sp (CFFunc [ ty ] effUnit)) vName caseExpr)
                    let st3 = st2 { bindings = Array.snoc st2.bindings { ann: annOf emptySpan fnTy, ident: fnName, expr: fnExpr } }
                    Right (Tuple (callCodec fnName) st3)
        other ->
          Left ("cannot synthesize encoder for type " <> prettyType other)

  traverseFields
    :: Int
    -> Expr
    -> Expr
    -> Array (Tuple String CoreFnType)
    -> CodecState
    -> Either String (Tuple (Array Expr) CodecState)
  traverseFields depth w recVar fields stInit = loop 0 [] stInit
    where
    n = Array.length fields
    loop i acc st
      | i >= n = Right (Tuple acc st)
      | otherwise = case Array.index fields i of
          Nothing -> Right (Tuple acc st)
          Just (Tuple k fty) ->
            let fieldExpr = Accessor (annOf sp fty) k recVar
            in case go (depth + i + 1) fty w fieldExpr st of
              Left err -> Left err
              Right (Tuple stmt st') -> loop (i + 1) (Array.snoc acc stmt) st'

  buildCtorEncodeAlts
    :: Int
    -> AdtEntry
    -> CoreFnType
    -> Map String CoreFnType
    -> Expr
    -> CodecState
    -> Either String (Tuple (Array CaseAlternative) CodecState)
  buildCtorEncodeAlts depth entry adtTy sub wVar stInit = loop 0 [] stInit
    where
    n = Array.length entry.ctors
    typeQual = Qualified (Just entry.modName) entry.decl.name
    loop idx acc st
      | idx >= n = Right (Tuple acc st)
      | otherwise = case Array.index entry.ctors idx of
          Nothing -> Right (Tuple acc st)
          Just ctor -> do
            let ctorQual = Qualified (Just entry.modName) ctor.ctorName
            let fieldTypesInst = map (substType sub) ctor.fieldTypes
            let binders = Array.mapWithIndex
                  (\fi fty -> VarBinder (annOf sp fty) ("__octo_f_" <> show depth <> "_" <> show idx <> "_" <> show fi))
                  fieldTypesInst
            let ctorAnn = annMeta sp adtTy (IsConstructor entry.ctorType ctor.fieldNames)
            let pat = ConstructorBinder ctorAnn typeQual ctorQual binders
            let tagWrite = primWrite "writeU8" CFInt wVar (Literal (annOf sp CFInt) (IntLiteral idx))
            Tuple fieldWrites st1 <- encodeCtorFields (depth + 1) idx wVar fieldTypesInst st
            let body = foldl1Seq sp (Array.cons tagWrite fieldWrites)
            loop (idx + 1) (Array.snoc acc (CaseAlternative [ pat ] (Right body))) st1

  encodeCtorFields
    :: Int
    -> Int
    -> Expr
    -> Array CoreFnType
    -> CodecState
    -> Either String (Tuple (Array Expr) CodecState)
  encodeCtorFields depth idx wVar ftys stInit = loop 0 [] stInit
    where
    n = Array.length ftys
    loop fi acc st
      | fi >= n = Right (Tuple acc st)
      | otherwise = case Array.index ftys fi of
          Nothing -> Right (Tuple acc st)
          Just fty ->
            let fVar = Var (annOf sp fty) (Qualified Nothing ("__octo_f_" <> show (depth - 1) <> "_" <> show idx <> "_" <> show fi))
            in case go (depth + fi + 1) fty wVar fVar st of
              Left err -> Left err
              Right (Tuple stmt st') -> loop (fi + 1) (Array.snoc acc stmt) st'

foldl1Seq :: SourceSpan -> Array Expr -> Expr
foldl1Seq sp exprs = case Array.uncons exprs of
  Nothing -> mkPureEff sp CFUnit (Var (annOf sp CFUnit) (Qualified (Just [ "Data", "Unit" ]) "unit"))
  Just { head, tail } -> foldl (mkSeqEff sp) head tail

-- | Synthesize a CoreFn `Effect ty` expression reading a value of type `ty` from `readerExpr`.
genDecodeExpr
  :: TypeRegistry
  -> SourceSpan
  -> CoreFnType
  -> Expr
  -> CodecState
  -> Either String (Tuple Expr CodecState)
genDecodeExpr reg sp ty0 readerExpr st0 =
  go 0 ty0 readerExpr st0
  where
  rTy = mkReaderTy

  primRead :: String -> CoreFnType -> Expr -> Expr
  primRead fnName retTy r =
    let
      effRet = mkEffectTy retTy
      fnTy = CFFunc [ rTy ] effRet
      varExpr =
        if fnName == "readUnit" || fnName == "readChar" then mkWireVar sp fnName fnTy
        else mkRuntimeVar sp fnName fnTy
    in
      App (annOf sp effRet) varExpr r

  go :: Int -> CoreFnType -> Expr -> CodecState -> Either String (Tuple Expr CodecState)
  go depth ty r st
    | isBytesType ty = Right (Tuple (primRead "readBytes" mkBytesTy r) st)
    | isArrayBufferType ty = Right (Tuple (primRead "readArrayBufferRaw" ty r) st)
    | otherwise = case ty of
        CFInt -> Right (Tuple (primRead "readI32" CFInt r) st)
        CFNumber -> Right (Tuple (primRead "readF64" CFNumber r) st)
        CFString -> Right (Tuple (primRead "readString" CFString r) st)
        CFBoolean -> Right (Tuple (primRead "readBool" CFBoolean r) st)
        CFChar -> Right (Tuple (primRead "readChar" CFChar r) st)
        CFUnit -> Right (Tuple (primRead "readUnit" CFUnit r) st)
        CFArray elemTy -> do
          let rParamName = "__octo_ar_" <> show depth
          let rParamExpr = Var (annOf sp rTy) (Qualified Nothing rParamName)
          Tuple elemDecBody st1 <- go (depth + 1) elemTy rParamExpr st
          let decFnTy = CFFunc [ rTy ] (mkEffectTy elemTy)
          let decFn = Abs (annOf sp decFnTy) rParamName elemDecBody
          let polyTy = CFForAll [ "a" ] (CFFunc [ rTy, CFFunc [ rTy ] (mkEffectTy (CFTypeVar "a")) ] (mkEffectTy (CFArray (CFTypeVar "a"))))
          let instTy = CFFunc [ rTy, decFnTy ] (mkEffectTy (CFArray elemTy))
          let headExpr = TypeApp (annOf sp instTy) (mkWireVar sp "readArray" polyTy) elemTy
          let
            callExpr =
              App (annOf sp (mkEffectTy (CFArray elemTy)))
                (App (annOf sp (CFFunc [ decFnTy ] (mkEffectTy (CFArray elemTy)))) headExpr r)
                decFn
          Right (Tuple callExpr st1)
        CFRecord (CFRow fields Nothing) -> do
          let sorted = Array.sortWith (\(Tuple k _) -> k) fields
          Tuple decSteps st1 <- decodeFields (depth + 1) r sorted st
          let objFields = map (\s -> Tuple s.label (Var (annOf sp s.fty) (Qualified Nothing s.varName))) decSteps
          let resultObj = Literal (annOf sp ty) (ObjectLiteral objFields)
          Right (Tuple (chainBinds sp ty decSteps (mkPureEff sp ty resultObj)) st1)
        CFAdt fqn args
          | isHandleType ty -> Right (Tuple (primRead "readI32" CFInt r) st)
          | isNodeImmBufferType ty ->
              Right (Tuple (decodeNodeImmBuffer sp depth r) st)
          | isNodeMutBufferType ty ->
              let
                immTy = CFAdt [ "Node", "Buffer", "Immutable", "ImmutableBuffer" ] []
                thawVar = Var (annOf sp (CFFunc [ immTy ] (mkEffectTy ty))) (Qualified (Just [ "Node", "Buffer" ]) "unsafeThaw")
                ibName = "__octo_dib_" <> show depth
                ibVar = Var (annOf sp immTy) (Qualified Nothing ibName)
              in
                Right (Tuple (mkBindEff sp immTy ty (decodeNodeImmBuffer sp depth r) ibName (App (annOf sp (mkEffectTy ty)) thawVar ibVar)) st)
          | otherwise ->
              let
                recKey = canonicalTypeKey reg ty
                fnTy = CFFunc [ rTy ] (mkEffectTy ty)
                callCodec fnName = App (annOf sp (mkEffectTy ty)) (mkCodecVar sp fnName fnTy) r
              in case Map.lookup recKey st.decMap of
                Just fnName -> Right (Tuple (callCodec fnName) st)
                Nothing -> case Map.lookup fqn reg of
                  Nothing ->
                    Left ("cannot synthesize decoder for opaque type " <> intercalate "." fqn)
                  Just entry -> do
                    let fnName = "dec_" <> show st.nextId
                    let st1 = st { nextId = st.nextId + 1, decMap = Map.insert recKey fnName st.decMap }
                    let rName = "__octo_dr"
                    let tagName = "__octo_tag"
                    let rVar = Var (annOf sp rTy) (Qualified Nothing rName)
                    let tagVar = Var (annOf sp CFInt) (Qualified Nothing tagName)
                    let sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                    Tuple ctorAlts st2 <- buildCtorDecodeAlts 0 entry ty args sub rVar st1
                    let failPolyTy = CFForAll [ "a" ] (CFFunc [ CFString ] (mkEffectTy (CFTypeVar "a")))
                    let failInstTy = CFFunc [ CFString ] (mkEffectTy ty)
                    let failExpr =
                          App (annOf sp (mkEffectTy ty))
                            (TypeApp (annOf sp failInstTy) (mkWireVar sp "failDecode" failPolyTy) ty)
                            (Literal (annOf sp CFString) (StringLiteral ("unknown tag for " <> intercalate "." fqn)))
                    let defaultAlt = CaseAlternative [ NullBinder (annOf sp CFInt) ] (Right failExpr)
                    let caseExpr = Case (annOf sp (mkEffectTy ty)) [ tagVar ] (Array.snoc ctorAlts defaultAlt)
                    let enterCall = App (annOf sp (mkEffectTy CFUnit)) (mkRuntimeVar sp "readerEnterDepth" (CFFunc [ rTy ] (mkEffectTy CFUnit))) rVar
                    let leaveCall = App (annOf sp (mkEffectTy CFUnit)) (mkRuntimeVar sp "readerLeaveDepth" (CFFunc [ rTy ] (mkEffectTy CFUnit))) rVar
                    let valName = "__octo_dv"
                    let valVar = Var (annOf sp ty) (Qualified Nothing valName)
                    let afterCase = mkBindEff sp ty ty caseExpr valName (mkBindEff sp CFUnit ty leaveCall "__octo_dl" (mkPureEff sp ty valVar))
                    let bodyExpr = mkBindEff sp CFUnit ty enterCall "__octo_de" (mkBindEff sp CFInt ty (primRead "readU8" CFInt rVar) tagName afterCase)
                    let fnExpr = Abs (annOf sp fnTy) rName bodyExpr
                    let st3 = st2 { bindings = Array.snoc st2.bindings { ann: annOf emptySpan fnTy, ident: fnName, expr: fnExpr } }
                    Right (Tuple (callCodec fnName) st3)
        other ->
          Left ("cannot synthesize decoder for type " <> prettyType other)

  decodeFields
    :: Int
    -> Expr
    -> Array (Tuple String CoreFnType)
    -> CodecState
    -> Either String (Tuple (Array { label :: String, varName :: String, fty :: CoreFnType, decExpr :: Expr }) CodecState)
  decodeFields depth r fields stInit = loop 0 [] stInit
    where
    n = Array.length fields
    loop i acc st
      | i >= n = Right (Tuple acc st)
      | otherwise = case Array.index fields i of
          Nothing -> Right (Tuple acc st)
          Just (Tuple k fty) -> case go (depth + i + 1) fty r st of
            Left err -> Left err
            Right (Tuple decExpr st') ->
              let varName = "__octo_rf_" <> show depth <> "_" <> show i
              in loop (i + 1) (Array.snoc acc { label: k, varName, fty, decExpr }) st'

  buildCtorDecodeAlts
    :: Int
    -> AdtEntry
    -> CoreFnType
    -> Array CoreFnType
    -> Map String CoreFnType
    -> Expr
    -> CodecState
    -> Either String (Tuple (Array CaseAlternative) CodecState)
  buildCtorDecodeAlts depth entry adtTy typeArgs sub rVar stInit = loop 0 [] stInit
    where
    n = Array.length entry.ctors
    loop idx acc st
      | idx >= n = Right (Tuple acc st)
      | otherwise = case Array.index entry.ctors idx of
          Nothing -> Right (Tuple acc st)
          Just ctor -> do
            let ftys = map (substType sub) ctor.fieldTypes
            Tuple steps st1 <- decodeCtorFields (depth + 1) idx rVar ftys st
            let ctorVal = buildCtorApp sp entry ctor adtTy typeArgs steps
            let body = chainBinds sp adtTy steps (mkPureEff sp adtTy ctorVal)
            let pat = LiteralBinder (annOf sp CFInt) (IntLiteral idx)
            loop (idx + 1) (Array.snoc acc (CaseAlternative [ pat ] (Right body))) st1

  decodeCtorFields
    :: Int
    -> Int
    -> Expr
    -> Array CoreFnType
    -> CodecState
    -> Either String (Tuple (Array { label :: String, varName :: String, fty :: CoreFnType, decExpr :: Expr }) CodecState)
  decodeCtorFields depth idx rVar ftys stInit = loop 0 [] stInit
    where
    n = Array.length ftys
    loop fi acc st
      | fi >= n = Right (Tuple acc st)
      | otherwise = case Array.index ftys fi of
          Nothing -> Right (Tuple acc st)
          Just fty -> case go (depth + fi + 1) fty rVar st of
            Left err -> Left err
            Right (Tuple decExpr st') ->
              let varName = "__octo_cf_" <> show depth <> "_" <> show idx <> "_" <> show fi
              in loop (fi + 1) (Array.snoc acc { label: "", varName, fty, decExpr }) st'

chainBinds
  :: SourceSpan
  -> CoreFnType
  -> Array { label :: String, varName :: String, fty :: CoreFnType, decExpr :: Expr }
  -> Expr
  -> Expr
chainBinds sp finalTy steps tailExpr = go (Array.length steps - 1) tailExpr
  where
  go i acc
    | i < 0 = acc
    | otherwise = case Array.index steps i of
        Nothing -> acc
        Just step -> go (i - 1) (mkBindEff sp step.fty finalTy step.decExpr step.varName acc)

buildCtorApp
  :: SourceSpan
  -> AdtEntry
  -> CtorFieldInfo
  -> CoreFnType
  -> Array CoreFnType
  -> Array { label :: String, varName :: String, fty :: CoreFnType, decExpr :: Expr }
  -> Expr
buildCtorApp sp entry ctor adtTy typeArgs steps =
  let
    meta = IsConstructor entry.ctorType ctor.fieldNames
    ctorQual = Qualified (Just entry.modName) ctor.ctorName
    baseFnTy =
      if Array.null steps then adtTy
      else CFFunc (map _.fty steps) adtTy
    polyTy =
      if Array.null entry.decl.typeVars then baseFnTy
      else CFForAll entry.decl.typeVars
        (if Array.null ctor.fieldTypes then CFAdt (Array.snoc entry.modName entry.decl.name) (map CFTypeVar entry.decl.typeVars)
         else CFFunc ctor.fieldTypes (CFAdt (Array.snoc entry.modName entry.decl.name) (map CFTypeVar entry.decl.typeVars)))
    varExpr = Var (annMeta sp polyTy meta) ctorQual
    appliedTypes = applyTypeArgs sp varExpr typeArgs baseFnTy
  in
    applyValueArgs sp appliedTypes steps adtTy

applyTypeArgs :: SourceSpan -> Expr -> Array CoreFnType -> CoreFnType -> Expr
applyTypeArgs sp headExpr typeArgs finalTy =
  foldl (\e t -> TypeApp (annOf sp finalTy) e t) headExpr typeArgs

applyValueArgs
  :: SourceSpan
  -> Expr
  -> Array { label :: String, varName :: String, fty :: CoreFnType, decExpr :: Expr }
  -> CoreFnType
  -> Expr
applyValueArgs sp headExpr steps finalTy = go 0 headExpr
  where
  n = Array.length steps
  go i acc
    | i >= n = acc
    | otherwise = case Array.index steps i of
        Nothing -> acc
        Just s ->
          let
            remTys = map _.fty (Array.drop (i + 1) steps)
            resTy = if Array.null remTys then finalTy else CFFunc remTys finalTy
          in
            go (i + 1) (App (annOf sp resTy) acc (Var (annOf sp s.fty) (Qualified Nothing s.varName)))
