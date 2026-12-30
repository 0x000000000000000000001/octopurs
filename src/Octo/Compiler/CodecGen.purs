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
  , CtorFieldInfo
  , OrdInstance
  , CodecBinding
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
  , collectDirectTypeAdtsInto
  , collectDirectTypeAdtsStrInto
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
  , isNewtype :: Boolean
  , ctors :: Array CtorFieldInfo
  }

type OrdInstance =
  { modName :: ModuleName
  , ident :: String
  , fullTy :: CoreFnType
  , typeVars :: Array String
  , constraints :: Array (Tuple (Array String) (Array CoreFnType))
  , targetTy :: CoreFnType
  }

type TypeRegistry =
  { adts :: Map (Array String) AdtEntry
  , ords :: Array OrdInstance
  }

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
buildTypeRegistry mods =
  { adts: foldl addModAdts Map.empty mods
  , ords: Array.concatMap collectModOrds mods
  }
  where
  addModAdts :: Map (Array String) AdtEntry -> Module -> Map (Array String) AdtEntry
  addModAdts acc m =
    let
      ctorFieldsMap :: Map String (Array String)
      ctorFieldsMap = foldl collectCtorFields Map.empty m.decls

      newtypeCtors :: Set String
      newtypeCtors = foldl collectNewtypeCtors Set.empty m.decls

      withDataDecls = foldl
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
            isNt = case d.constructors of
              [ singleCtor ] ->
                Array.length singleCtor.fields == 1 && Set.member singleCtor.name newtypeCtors
              _ -> false
          in
            Map.insert fqn { modName: m.moduleName, decl: d, ctorType, isNewtype: isNt, ctors } reg
        )
        acc
        m.dataDecls
    in
      -- mu emits newtypes as `NonRec _ ctorName (Abs ann _ _)` with `ann.meta == Just IsNewtype`
      -- (and omits them from `m.dataDecls`), so register them directly from `m.decls`.
      foldl (addNewtypeDecl m.moduleName) withDataDecls m.decls

  addNewtypeDecl :: ModuleName -> Map (Array String) AdtEntry -> Bind -> Map (Array String) AdtEntry
  addNewtypeDecl mn reg = case _ of
    NonRec _ ctorName (Abs ann _ _) | ann.meta == Just IsNewtype ->
      case ann.typ of
        Nothing -> reg
        Just fullTy ->
          let
            unwrapNt vs = case _ of
              CFForAll more b -> unwrapNt (vs <> more) b
              CFFunc [ innerTy ] (CFAdt fqn args) ->
                Just { fqn, args, innerTy, vs }
              _ -> Nothing
          in case unwrapNt [] fullTy of
            Nothing -> reg
            Just info ->
              if Map.member info.fqn reg then reg
              else
                let
                  tName = case Array.last info.fqn of
                    Just n -> n
                    Nothing -> ctorName
                  -- Preserve exact parameter order from the return type `CFAdt fqn args`
                  orderedVars = Array.mapWithIndex
                    (\idx a -> case a of
                      CFTypeVar v -> v
                      _ -> "__nt_tv_" <> show idx
                    )
                    info.args
                  decl =
                    { name: tName
                    , typeVars: orderedVars
                    , constructors: [ { name: ctorName, fields: [ info.innerTy ] } ]
                    }
                  ctorInfo =
                    { ctorName
                    , fieldNames: [ "value0" ]
                    , fieldTypes: [ info.innerTy ]
                    }
                in
                  Map.insert info.fqn
                    { modName: mn
                    , decl
                    , ctorType: ProductType
                    , isNewtype: true
                    , ctors: [ ctorInfo ]
                    }
                    reg
    _ -> reg

  collectCtorFields :: Map String (Array String) -> Bind -> Map String (Array String)
  collectCtorFields mp = case _ of
    NonRec _ ident (Constructor _ _ _ fieldNames) -> Map.insert ident fieldNames mp
    _ -> mp

  collectNewtypeCtors :: Set String -> Bind -> Set String
  collectNewtypeCtors s = case _ of
    NonRec _ ident (Abs ann _ _) | ann.meta == Just IsNewtype -> Set.insert ident s
    _ -> s

  collectModOrds :: Module -> Array OrdInstance
  collectModOrds m =
    let
      exportSet = Set.fromFoldable m.exports
    in
      Array.mapMaybe (extractOrdBind m.moduleName exportSet) m.decls

  extractOrdBind :: ModuleName -> Set String -> Bind -> Maybe OrdInstance
  extractOrdBind mn exportSet = case _ of
    NonRec ann ident _ | Set.member ident exportSet ->
      case ann.typ of
        Nothing -> Nothing
        Just fullTy ->
          let
            unwrapped = unwrapOrdType fullTy
          in
            case unwrapped.body of
              CFAdt [ "Data", "Ord", "Ord" ] [ targetTy ] ->
                if Array.all isOrdConstraint unwrapped.constraints then
                  Just
                    { modName: mn
                    , ident
                    , fullTy
                    , typeVars: unwrapped.typeVars
                    , constraints: unwrapped.constraints
                    , targetTy
                    }
                else Nothing
              _ -> Nothing
    _ -> Nothing

  isOrdConstraint :: Tuple (Array String) (Array CoreFnType) -> Boolean
  isOrdConstraint (Tuple cls args) = cls == [ "Data", "Ord", "Ord" ] && Array.length args == 1

  unwrapOrdType
    :: CoreFnType
    -> { typeVars :: Array String, constraints :: Array (Tuple (Array String) (Array CoreFnType)), body :: CoreFnType }
  unwrapOrdType = go [] []
    where
    go vs cs = case _ of
      CFForAll more b -> go (vs <> more) cs b
      CFConstrainedType more b -> go vs (cs <> more) b
      other -> { typeVars: vs, constraints: cs, body: other }

unifyCoreType :: CoreFnType -> CoreFnType -> Maybe (Map String CoreFnType)
unifyCoreType pat concrete = go Map.empty pat concrete
  where
  go :: Map String CoreFnType -> CoreFnType -> CoreFnType -> Maybe (Map String CoreFnType)
  go sub p c = case p of
    CFTypeVar v -> case Map.lookup v sub of
      Nothing -> Just (Map.insert v c sub)
      Just prev -> if prev == c then Just sub else Nothing
    CFInt -> if c == CFInt then Just sub else Nothing
    CFNumber -> if c == CFNumber then Just sub else Nothing
    CFString -> if c == CFString then Just sub else Nothing
    CFBoolean -> if c == CFBoolean then Just sub else Nothing
    CFChar -> if c == CFChar then Just sub else Nothing
    CFUnit -> if c == CFUnit then Just sub else Nothing
    CFArray pa -> case c of
      CFArray ca -> go sub pa ca
      _ -> Nothing
    CFAdt pfqn pargs -> case c of
      CFAdt cfqn cargs | pfqn == cfqn && Array.length pargs == Array.length cargs ->
        goList sub pargs cargs
      _ -> Nothing
    _ -> Nothing

  goList :: Map String CoreFnType -> Array CoreFnType -> Array CoreFnType -> Maybe (Map String CoreFnType)
  goList sub ps cs = loop 0 sub
    where
    n = Array.length ps
    loop i acc
      | i >= n = Just acc
      | otherwise = case Tuple (Array.index ps i) (Array.index cs i) of
          Tuple (Just p1) (Just c1) -> case go acc p1 c1 of
            Nothing -> Nothing
            Just acc' -> loop (i + 1) acc'
          _ -> Nothing

resolveOrdExpr :: TypeRegistry -> SourceSpan -> Int -> CoreFnType -> Either String Expr
resolveOrdExpr reg sp depth keyTy
  | depth > 16 = Left ("Ord dictionary resolution exceeded depth limit for " <> prettyType keyTy)
  | otherwise = tryInstances 0
      where
      n = Array.length reg.ords
      tryInstances i
        | i >= n = Left ("cannot deserialize Map/Set key type " <> prettyType keyTy <> ": no Ord instance found in compiled modules")
        | otherwise = case Array.index reg.ords i of
            Nothing -> Left ("cannot deserialize Map/Set key type " <> prettyType keyTy <> ": no Ord instance found")
            Just inst -> case unifyCoreType inst.targetTy keyTy of
              Nothing -> tryInstances (i + 1)
              Just sub ->
                let
                  ordRetTy = CFAdt [ "Data", "Ord", "Ord" ] [ keyTy ]
                  baseVar = Var (annOf sp inst.fullTy) (Qualified (Just inst.modName) inst.ident)
                  withTypes = foldl
                    (\e v ->
                      let tv = case Map.lookup v sub of
                            Just t -> t
                            Nothing -> CFTypeVar v
                      in TypeApp (annOf sp ordRetTy) e tv
                    )
                    baseVar
                    inst.typeVars
                in
                  case resolveAllConstraints sub inst.constraints of
                    Left _ -> tryInstances (i + 1)
                    Right dictArgs ->
                      Right (foldl (\e d -> App (annOf sp ordRetTy) e d) withTypes dictArgs)

      resolveAllConstraints :: Map String CoreFnType -> Array (Tuple (Array String) (Array CoreFnType)) -> Either String (Array Expr)
      resolveAllConstraints sub cs = loopC 0 []
        where
        cn = Array.length cs
        loopC j acc
          | j >= cn = Right acc
          | otherwise = case Array.index cs j of
              Nothing -> Right acc
              Just (Tuple _ [ argPat ]) ->
                case resolveOrdExpr reg sp (depth + 1) (substType sub argPat) of
                  Left err -> Left err
                  Right dExpr -> loopC (j + 1) (Array.snoc acc dExpr)
              _ -> Left "unsupported non-unary Ord constraint"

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

isMapType :: CoreFnType -> Maybe (Tuple CoreFnType CoreFnType)
isMapType = case _ of
  CFAdt [ "Data", "Map", "Internal", "Map" ] [ k, v ] -> Just (Tuple k v)
  _ -> Nothing

isSetType :: CoreFnType -> Maybe CoreFnType
isSetType = case _ of
  CFAdt [ "Data", "Set", "Set" ] [ a ] -> Just a
  _ -> Nothing

isForeignObjectType :: CoreFnType -> Maybe CoreFnType
isForeignObjectType = case _ of
  CFAdt [ "Foreign", "Object", "Object" ] [ a ] -> Just a
  _ -> Nothing

isNonEmptyArrayType :: CoreFnType -> Maybe CoreFnType
isNonEmptyArrayType = case _ of
  CFAdt [ "Data", "Array", "NonEmpty", "Internal", "NonEmptyArray" ] [ a ] -> Just a
  _ -> Nothing

isDateType :: CoreFnType -> Boolean
isDateType = case _ of
  CFAdt [ "Data", "Date", "Date" ] [] -> true
  _ -> false

isBigIntType :: CoreFnType -> Boolean
isBigIntType = case _ of
  CFAdt [ "JS", "BigInt", "BigInt" ] [] -> true
  _ -> false

isVariantType :: CoreFnType -> Maybe (Array (Tuple String CoreFnType))
isVariantType = case _ of
  CFAdt [ "Data", "Variant", "Variant" ] [ CFRow fields Nothing ] -> Just fields
  _ -> Nothing

isOpenVariantType :: CoreFnType -> Boolean
isOpenVariantType = case _ of
  CFAdt [ "Data", "Variant", "Variant" ] [ CFRow _ (Just _) ] -> true
  CFAdt [ "Data", "Variant", "Variant" ] [ _ ] -> true
  _ -> false

mkCoerceVal :: SourceSpan -> CoreFnType -> CoreFnType -> Expr -> Expr
mkCoerceVal sp fromTy toTy valExpr =
  let
    polyTy = CFForAll [ "a", "b" ] (CFFunc [ CFTypeVar "a" ] (CFTypeVar "b"))
    t1Ty = CFForAll [ "b" ] (CFFunc [ fromTy ] (CFTypeVar "b"))
    instTy = CFFunc [ fromTy ] toTy
    headExpr = TypeApp (annOf sp instTy) (TypeApp (annOf sp t1Ty) (mkWireVar sp "coerceVal" polyTy) fromTy) toTy
  in
    App (annOf sp toTy) headExpr valExpr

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
-- | Fast syntactic collector for ADT FQNs appearing directly in a `CoreFnType`
-- | (accumulator-based, zero intermediate `Set.union` or `substType` allocations).
-- | Transitive expansion of ADT constructor fields is performed ONCE per distinct
-- | ADT by `Octo.Split.sliceForTarget`'s visited-ADT BFS.
-- | Ultra-fast syntactic collector using flat dot-joined String keys (avoids
-- | boxed Ord (Array String) comparisons in Go/Rust OrdMap).
collectDirectTypeAdtsStrInto :: Set String -> CoreFnType -> Set String
collectDirectTypeAdtsStrInto acc = case _ of
  CFArray t -> collectDirectTypeAdtsStrInto acc t
  CFRecord r -> collectDirectTypeAdtsStrInto acc r
  CFRow fs mTail ->
    let
      acc1 = foldl (\a (Tuple _ t) -> collectDirectTypeAdtsStrInto a t) acc fs
    in case mTail of
      Nothing -> acc1
      Just tailTy -> collectDirectTypeAdtsStrInto acc1 tailTy
  CFFunc args ret ->
    foldl collectDirectTypeAdtsStrInto (collectDirectTypeAdtsStrInto acc ret) args
  CFTypeApp c args ->
    foldl collectDirectTypeAdtsStrInto (collectDirectTypeAdtsStrInto acc c) args
  CFForAll _ body -> collectDirectTypeAdtsStrInto acc body
  CFTypeLam _ body -> collectDirectTypeAdtsStrInto acc body
  CFConstrainedType cs body ->
    foldl (\a (Tuple _ as) -> foldl collectDirectTypeAdtsStrInto a as) (collectDirectTypeAdtsStrInto acc body) cs
  CFAdt fqn args ->
    let
      k = intercalate "." fqn
      acc0 = if Set.member k acc then acc else Set.insert k acc
      acc1 =
        if k == "Data.Map.Internal.Map" || k == "Foreign.Object.Object" then
          if Set.member "Data.Tuple.Tuple" acc0 then acc0 else Set.insert "Data.Tuple.Tuple" acc0
        else if k == "JS.BigInt.BigInt" then
          if Set.member "Data.Maybe.Maybe" acc0 then acc0 else Set.insert "Data.Maybe.Maybe" acc0
        else if k == "Data.Date.Date" then
          Set.insert "Data.Date.Component.Day"
            (Set.insert "Data.Date.Component.Month"
              (Set.insert "Data.Date.Component.Year" acc0))
        else acc0
    in
      foldl collectDirectTypeAdtsStrInto acc1 args
  _ -> acc

collectDirectTypeAdtsInto :: Set (Array String) -> CoreFnType -> Set (Array String)
collectDirectTypeAdtsInto acc = case _ of
  CFArray t -> collectDirectTypeAdtsInto acc t
  CFRecord r -> collectDirectTypeAdtsInto acc r
  CFRow fs mTail ->
    let
      acc1 = foldl (\a (Tuple _ t) -> collectDirectTypeAdtsInto a t) acc fs
    in case mTail of
      Nothing -> acc1
      Just tailTy -> collectDirectTypeAdtsInto acc1 tailTy
  CFFunc args ret ->
    foldl collectDirectTypeAdtsInto (collectDirectTypeAdtsInto acc ret) args
  CFTypeApp c args ->
    foldl collectDirectTypeAdtsInto (collectDirectTypeAdtsInto acc c) args
  CFForAll _ body -> collectDirectTypeAdtsInto acc body
  CFTypeLam _ body -> collectDirectTypeAdtsInto acc body
  CFConstrainedType cs body ->
    foldl (\a (Tuple _ as) -> foldl collectDirectTypeAdtsInto a as) (collectDirectTypeAdtsInto acc body) cs
  CFAdt fqn args ->
    let
      acc0 = Set.insert fqn acc
      acc1 =
        if fqn == [ "Data", "Map", "Internal", "Map" ] || fqn == [ "Foreign", "Object", "Object" ] then
          Set.insert [ "Data", "Tuple", "Tuple" ] acc0
        else if fqn == [ "JS", "BigInt", "BigInt" ] then
          Set.insert [ "Data", "Maybe", "Maybe" ] acc0
        else if fqn == [ "Data", "Date", "Date" ] then
          Set.insert [ "Data", "Date", "Component", "Day" ]
            (Set.insert [ "Data", "Date", "Component", "Month" ]
              (Set.insert [ "Data", "Date", "Component", "Year" ] acc0))
        else acc0
    in
      foldl collectDirectTypeAdtsInto acc1 args
  _ -> acc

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
        extraBuiltins =
          if fqn == [ "Data", "Map", "Internal", "Map" ] || fqn == [ "Foreign", "Object", "Object" ] then
            Set.singleton [ "Data", "Tuple", "Tuple" ]
          else if fqn == [ "JS", "BigInt", "BigInt" ] then
            Set.singleton [ "Data", "Maybe", "Maybe" ]
          else if fqn == [ "Data", "Date", "Date" ] then
            Set.fromFoldable
              [ [ "Data", "Date", "Component", "Year" ]
              , [ "Data", "Date", "Component", "Month" ]
              , [ "Data", "Date", "Component", "Day" ]
              ]
          else Set.empty
      in
        if Set.member fqn visited then Set.union extraBuiltins (Set.insert fqn argAdts)
        else case Map.lookup fqn reg.adts of
          Nothing -> Set.union extraBuiltins (Set.insert fqn argAdts)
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
              Set.union extraBuiltins (Set.insert fqn (Set.union argAdts ctorAdts))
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
          | isBigIntType ty -> Right unit
          | isDateType ty -> Right unit
          | Just (Tuple kTy vTy) <- isMapType ty ->
              case go visited kTy of
                Left err -> Left err
                Right _ -> case go visited vTy of
                  Left err -> Left err
                  Right _ -> case resolveOrdExpr reg emptySpan 0 kTy of
                    Left err -> Left err
                    Right _ -> Right unit
          | Just elemTy <- isSetType ty ->
              case go visited elemTy of
                Left err -> Left err
                Right _ -> case resolveOrdExpr reg emptySpan 0 elemTy of
                  Left err -> Left err
                  Right _ -> Right unit
          | Just elemTy <- isForeignObjectType ty ->
              go visited elemTy
          | Just elemTy <- isNonEmptyArrayType ty ->
              go visited elemTy
          | Just vFields <- isVariantType ty ->
              traverseUnit (\(Tuple _ ft) -> go visited ft) vFields
          | isOpenVariantType ty ->
              Left ("cannot serialize open polymorphic Variant row " <> prettyType ty <> " across runtime boundary")
          | Set.member fqn visited -> Right unit
          | otherwise -> case Map.lookup fqn reg.adts of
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
          | isBigIntType ty -> "BigInt"
          | isDateType ty -> "Date"
          | Just (Tuple kTy vTy) <- isMapType ty -> "Map<" <> go visited kTy <> "," <> go visited vTy <> ">"
          | Just elemTy <- isSetType ty -> "Set<" <> go visited elemTy <> ">"
          | Just elemTy <- isForeignObjectType ty -> "ForeignObject<" <> go visited elemTy <> ">"
          | Just elemTy <- isNonEmptyArrayType ty -> "NonEmptyArray<" <> go visited elemTy <> ">"
          | Just vFields <- isVariantType ty ->
              let sorted = Array.sortWith (\(Tuple k _) -> k) vFields
              in "Variant<" <> intercalate "|" (map (\(Tuple k ft) -> k <> ":" <> go visited ft) sorted) <> ">"
          | Set.member fqn visited -> "Rec<" <> intercalate "." fqn <> ">"
          | otherwise -> case Map.lookup fqn reg.adts of
              Nothing -> "Opaque<" <> intercalate "." fqn <> ">"
              Just entry ->
                let
                  visited' = Set.insert fqn visited
                  sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                in
                  if entry.isNewtype then
                    case Array.index entry.ctors 0 of
                      Just c -> case Array.index c.fieldTypes 0 of
                        Just ft -> "Newtype<" <> intercalate "." fqn <> ":" <> go visited' (substType sub ft) <> ">"
                        Nothing -> "Newtype<" <> intercalate "." fqn <> ">"
                      Nothing -> "Newtype<" <> intercalate "." fqn <> ">"
                  else
                    let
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
          | isBigIntType ty ->
              let
                toStrVar = Var (annOf sp (CFFunc [ ty ] CFString)) (Qualified (Just [ "JS", "BigInt" ]) "toString")
                strExpr = App (annOf sp CFString) toStrVar v
              in
                Right (Tuple (primWrite "writeString" CFString w strExpr) st)
          | isDateType ty ->
              let
                monthTy = CFAdt [ "Data", "Date", "Component", "Month" ] []
                dName = "__octo_dt_" <> show depth
                dVar = Var (annOf sp ty) (Qualified Nothing dName)
                yExpr = App (annOf sp CFInt) (Var (annOf sp (CFFunc [ ty ] CFInt)) (Qualified (Just [ "Data", "Date" ]) "year")) dVar
                mExpr = App (annOf sp monthTy) (Var (annOf sp (CFFunc [ ty ] monthTy)) (Qualified (Just [ "Data", "Date" ]) "month")) dVar
                dayExpr = App (annOf sp CFInt) (Var (annOf sp (CFFunc [ ty ] CFInt)) (Qualified (Just [ "Data", "Date" ]) "day")) dVar
              in do
                Tuple encY st1 <- go (depth + 1) CFInt w yExpr st
                Tuple encM st2 <- go (depth + 2) monthTy w mExpr st1
                Tuple encD st3 <- go (depth + 3) CFInt w dayExpr st2
                let body = foldl1Seq sp [ encY, encM, encD ]
                Right (Tuple (Let (annOf sp effUnit) [ NonRec (annOf sp ty) dName v ] body) st3)
          | Just (Tuple kTy vTy) <- isMapType ty ->
              let
                arrCtorTy = CFAdt [ "Prim", "Array" ] []
                pairTy = CFAdt [ "Data", "Tuple", "Tuple" ] [ kTy, vTy ]
                pairsTy = CFArray pairTy
                unfoldArrTy = CFAdt [ "Data", "Unfoldable", "Unfoldable" ] [ arrCtorTy ]
                unfoldArrVar = Var (annOf sp unfoldArrTy) (Qualified (Just [ "Data", "Unfoldable" ]) "unfoldableArray")
                toUnfVar = Var (annOf sp (CFFunc [ unfoldArrTy, ty ] pairsTy)) (Qualified (Just [ "Data", "Map", "Internal" ]) "toUnfoldable")
                toUnfInst = TypeApp (annOf sp (CFFunc [ unfoldArrTy, ty ] pairsTy))
                  (TypeApp (annOf sp (CFFunc [ unfoldArrTy, ty ] pairsTy))
                    (TypeApp (annOf sp (CFFunc [ unfoldArrTy, ty ] pairsTy)) toUnfVar arrCtorTy) kTy) vTy
                pairsExpr = App (annOf sp pairsTy) (App (annOf sp (CFFunc [ ty ] pairsTy)) toUnfInst unfoldArrVar) v
              in
                go (depth + 1) pairsTy w pairsExpr st
          | Just elemTy <- isSetType ty ->
              let
                arrCtorTy = CFAdt [ "Prim", "Array" ] []
                arrTy = CFArray elemTy
                unfoldArrTy = CFAdt [ "Data", "Unfoldable", "Unfoldable" ] [ arrCtorTy ]
                unfoldArrVar = Var (annOf sp unfoldArrTy) (Qualified (Just [ "Data", "Unfoldable" ]) "unfoldableArray")
                toUnfVar = Var (annOf sp (CFFunc [ unfoldArrTy, ty ] arrTy)) (Qualified (Just [ "Data", "Set" ]) "toUnfoldable")
                toUnfInst = TypeApp (annOf sp (CFFunc [ unfoldArrTy, ty ] arrTy))
                  (TypeApp (annOf sp (CFFunc [ unfoldArrTy, ty ] arrTy)) toUnfVar arrCtorTy) elemTy
                arrExpr = App (annOf sp arrTy) (App (annOf sp (CFFunc [ ty ] arrTy)) toUnfInst unfoldArrVar) v
              in
                go (depth + 1) arrTy w arrExpr st
          | Just elemTy <- isForeignObjectType ty ->
              let
                arrCtorTy = CFAdt [ "Prim", "Array" ] []
                pairTy = CFAdt [ "Data", "Tuple", "Tuple" ] [ CFString, elemTy ]
                pairsTy = CFArray pairTy
                unfoldArrTy = CFAdt [ "Data", "Unfoldable", "Unfoldable" ] [ arrCtorTy ]
                unfoldArrVar = Var (annOf sp unfoldArrTy) (Qualified (Just [ "Data", "Unfoldable" ]) "unfoldableArray")
                toUnfVar = Var (annOf sp (CFFunc [ unfoldArrTy, ty ] pairsTy)) (Qualified (Just [ "Foreign", "Object" ]) "toUnfoldable")
                toUnfInst = TypeApp (annOf sp (CFFunc [ unfoldArrTy, ty ] pairsTy))
                  (TypeApp (annOf sp (CFFunc [ unfoldArrTy, ty ] pairsTy)) toUnfVar arrCtorTy) elemTy
                pairsExpr = App (annOf sp pairsTy) (App (annOf sp (CFFunc [ ty ] pairsTy)) toUnfInst unfoldArrVar) v
              in
                go (depth + 1) pairsTy w pairsExpr st
          | Just elemTy <- isNonEmptyArrayType ty ->
              let
                arrTy = CFArray elemTy
                unwrapped = mkCoerceVal sp ty arrTy v
              in
                go (depth + 1) arrTy w unwrapped st
          | Just vFields <- isVariantType ty -> do
              let sorted = Array.sortWith (\(Tuple k _) -> k) vFields
              let vBindName = "__octo_var_" <> show depth
              let vBindVar = Var (annOf sp ty) (Qualified Nothing vBindName)
              Tuple body st1 <- buildVariantEncodeChain (depth + 1) ty sorted w vBindVar st
              Right (Tuple (Let (annOf sp effUnit) [ NonRec (annOf sp ty) vBindName v ] body) st1)
          | otherwise ->
              let
                recKey = canonicalTypeKey reg ty
                fnTy = CFFunc [ wTy, ty ] effUnit
                callCodec fnName =
                  App (annOf sp effUnit)
                    (App (annOf sp (CFFunc [ ty ] effUnit)) (mkCodecVar sp fnName fnTy) w)
                    v
              in case Map.lookup fqn reg.adts of
                Just entry | entry.isNewtype ->
                  let
                    sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                  in case Array.index entry.ctors 0 of
                    Just c -> case Array.index c.fieldTypes 0 of
                      Just ft ->
                        let
                          innerTy = substType sub ft
                          unwrapped = mkCoerceVal sp ty innerTy v
                        in
                          go (depth + 1) innerTy w unwrapped st
                      Nothing -> Left ("invalid newtype " <> intercalate "." fqn)
                    Nothing -> Left ("invalid newtype " <> intercalate "." fqn)
                _ -> case Map.lookup recKey st.encMap of
                  Just fnName -> Right (Tuple (callCodec fnName) st)
                  Nothing -> case Map.lookup fqn reg.adts of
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

  buildVariantEncodeChain
    :: Int
    -> CoreFnType
    -> Array (Tuple String CoreFnType)
    -> Expr
    -> Expr
    -> CodecState
    -> Either String (Tuple Expr CodecState)
  buildVariantEncodeChain depth varTy sorted wVar vVar stInit = goIdx 0 stInit
    where
    n = Array.length sorted
    failPolyTy = CFForAll [ "a" ] (CFFunc [ CFString ] (mkEffectTy (CFTypeVar "a")))
    failInstTy = CFFunc [ CFString ] effUnit
    failExpr =
      App (annOf sp effUnit)
        (TypeApp (annOf sp failInstTy) (mkWireVar sp "failDecode" failPolyTy) CFUnit)
        (Literal (annOf sp CFString) (StringLiteral "unknown Variant tag during encode"))

    goIdx idx st
      | idx >= n = Right (Tuple failExpr st)
      | otherwise = case Array.index sorted idx of
          Nothing -> Right (Tuple failExpr st)
          Just (Tuple label fty) -> do
            let payloadName = "__octo_vp_" <> show depth <> "_" <> show idx
            let payloadVar = Var (annOf sp fty) (Qualified Nothing payloadName)
            Tuple encPayload st1 <- go (depth + idx + 1) fty wVar payloadVar st
            Tuple missExpr st2 <- goIdx (idx + 1) st1
            let tagWrite = primWrite "writeU8" CFInt wVar (Literal (annOf sp CFInt) (IntLiteral idx))
            let hitBody = mkSeqEff sp tagWrite encPayload
            let onHitFn = Abs (annOf sp (CFFunc [ fty ] effUnit)) payloadName hitBody
            let onMissFn = Abs (annOf sp (CFFunc [ CFUnit ] effUnit)) "__octo_vm" missExpr
            let vmPolyTy = CFForAll [ "v", "a", "r" ]
                  (CFFunc [ CFTypeVar "v", CFString, CFFunc [ CFTypeVar "a" ] (CFTypeVar "r"), CFFunc [ CFUnit ] (CFTypeVar "r") ] (CFTypeVar "r"))
            let vmInstTy = CFFunc [ varTy, CFString, CFFunc [ fty ] effUnit, CFFunc [ CFUnit ] effUnit ] effUnit
            let vmHead = TypeApp (annOf sp vmInstTy)
                  (TypeApp (annOf sp vmInstTy)
                    (TypeApp (annOf sp vmInstTy) (mkWireVar sp "variantMatch" vmPolyTy) varTy) fty) effUnit
            let callExpr =
                  App (annOf sp effUnit)
                    (App (annOf sp (CFFunc [ CFFunc [ CFUnit ] effUnit ] effUnit))
                      (App (annOf sp (CFFunc [ CFFunc [ fty ] effUnit, CFFunc [ CFUnit ] effUnit ] effUnit))
                        (App (annOf sp (CFFunc [ CFString, CFFunc [ fty ] effUnit, CFFunc [ CFUnit ] effUnit ] effUnit)) vmHead vVar)
                        (Literal (annOf sp CFString) (StringLiteral label)))
                      onHitFn)
                    onMissFn
            Right (Tuple callExpr st2)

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
          | isBigIntType ty ->
              let
                sName = "__octo_bis_" <> show depth
                sVar = Var (annOf sp CFString) (Qualified Nothing sName)
                maybeBiTy = CFAdt [ "Data", "Maybe", "Maybe" ] [ ty ]
                fromStrVar = Var (annOf sp (CFFunc [ CFString ] maybeBiTy)) (Qualified (Just [ "JS", "BigInt" ]) "fromString")
                parsedExpr = App (annOf sp maybeBiTy) fromStrVar sVar
                unwrapPoly = CFForAll [ "a" ] (CFFunc [ CFString, CFAdt [ "Data", "Maybe", "Maybe" ] [ CFTypeVar "a" ] ] (mkEffectTy (CFTypeVar "a")))
                unwrapInst = CFFunc [ CFString, maybeBiTy ] (mkEffectTy ty)
                unwrapCall =
                  App (annOf sp (mkEffectTy ty))
                    (App (annOf sp (CFFunc [ maybeBiTy ] (mkEffectTy ty)))
                      (TypeApp (annOf sp unwrapInst) (mkWireVar sp "unwrapOrFail" unwrapPoly) ty)
                      (Literal (annOf sp CFString) (StringLiteral "invalid BigInt wire payload")))
                    parsedExpr
              in
                Right (Tuple (mkBindEff sp CFString ty (primRead "readString" CFString r) sName unwrapCall) st)
          | isDateType ty ->
              let
                monthTy = CFAdt [ "Data", "Date", "Component", "Month" ] []
                yName = "__octo_dy_" <> show depth
                mName = "__octo_dm_" <> show depth
                dName = "__octo_dd_" <> show depth
                yVar = Var (annOf sp CFInt) (Qualified Nothing yName)
                mVar = Var (annOf sp monthTy) (Qualified Nothing mName)
                dVar = Var (annOf sp CFInt) (Qualified Nothing dName)
                canonVar = Var (annOf sp (CFFunc [ CFInt, monthTy, CFInt ] ty)) (Qualified (Just [ "Data", "Date" ]) "canonicalDate")
                dateVal = App (annOf sp ty) (App (annOf sp (CFFunc [ CFInt ] ty)) (App (annOf sp (CFFunc [ monthTy, CFInt ] ty)) canonVar yVar) mVar) dVar
              in do
                Tuple decY st1 <- go (depth + 1) CFInt r st
                Tuple decM st2 <- go (depth + 2) monthTy r st1
                Tuple decD st3 <- go (depth + 3) CFInt r st2
                let body = mkBindEff sp CFInt ty decY yName (mkBindEff sp monthTy ty decM mName (mkBindEff sp CFInt ty decD dName (mkPureEff sp ty dateVal)))
                Right (Tuple body st3)
          | Just (Tuple kTy vTy) <- isMapType ty -> do
              ordDict <- resolveOrdExpr reg sp 0 kTy
              let arrCtorTy = CFAdt [ "Prim", "Array" ] []
              let pairTy = CFAdt [ "Data", "Tuple", "Tuple" ] [ kTy, vTy ]
              let pairsTy = CFArray pairTy
              Tuple decPairs st1 <- go (depth + 1) pairsTy r st
              let pName = "__octo_mp_" <> show depth
              let pVar = Var (annOf sp pairsTy) (Qualified Nothing pName)
              let ordKTy = CFAdt [ "Data", "Ord", "Ord" ] [ kTy ]
              let foldArrTy = CFAdt [ "Data", "Foldable", "Foldable" ] [ arrCtorTy ]
              let foldArrVar = Var (annOf sp foldArrTy) (Qualified (Just [ "Data", "Foldable" ]) "foldableArray")
              let fromFoldVar = Var (annOf sp (CFFunc [ ordKTy, foldArrTy, pairsTy ] ty)) (Qualified (Just [ "Data", "Map", "Internal" ]) "fromFoldable")
              let fromFoldInst = TypeApp (annOf sp (CFFunc [ ordKTy, foldArrTy, pairsTy ] ty))
                    (TypeApp (annOf sp (CFFunc [ ordKTy, foldArrTy, pairsTy ] ty))
                      (TypeApp (annOf sp (CFFunc [ ordKTy, foldArrTy, pairsTy ] ty)) fromFoldVar arrCtorTy) kTy) vTy
              let mapExpr =
                    App (annOf sp ty)
                      (App (annOf sp (CFFunc [ pairsTy ] ty))
                        (App (annOf sp (CFFunc [ foldArrTy, pairsTy ] ty)) fromFoldInst ordDict)
                        foldArrVar)
                      pVar
              Right (Tuple (mkBindEff sp pairsTy ty decPairs pName (mkPureEff sp ty mapExpr)) st1)
          | Just elemTy <- isSetType ty -> do
              ordDict <- resolveOrdExpr reg sp 0 elemTy
              let arrCtorTy = CFAdt [ "Prim", "Array" ] []
              let arrTy = CFArray elemTy
              Tuple decArr st1 <- go (depth + 1) arrTy r st
              let aName = "__octo_sa_" <> show depth
              let aVar = Var (annOf sp arrTy) (Qualified Nothing aName)
              let ordATy = CFAdt [ "Data", "Ord", "Ord" ] [ elemTy ]
              let foldArrTy = CFAdt [ "Data", "Foldable", "Foldable" ] [ arrCtorTy ]
              let foldArrVar = Var (annOf sp foldArrTy) (Qualified (Just [ "Data", "Foldable" ]) "foldableArray")
              let fromFoldVar = Var (annOf sp (CFFunc [ foldArrTy, ordATy, arrTy ] ty)) (Qualified (Just [ "Data", "Set" ]) "fromFoldable")
              let fromFoldInst = TypeApp (annOf sp (CFFunc [ foldArrTy, ordATy, arrTy ] ty))
                    (TypeApp (annOf sp (CFFunc [ foldArrTy, ordATy, arrTy ] ty)) fromFoldVar arrCtorTy) elemTy
              let setExpr =
                    App (annOf sp ty)
                      (App (annOf sp (CFFunc [ arrTy ] ty))
                        (App (annOf sp (CFFunc [ ordATy, arrTy ] ty)) fromFoldInst foldArrVar)
                        ordDict)
                      aVar
              Right (Tuple (mkBindEff sp arrTy ty decArr aName (mkPureEff sp ty setExpr)) st1)
          | Just elemTy <- isForeignObjectType ty -> do
              let arrCtorTy = CFAdt [ "Prim", "Array" ] []
              let pairTy = CFAdt [ "Data", "Tuple", "Tuple" ] [ CFString, elemTy ]
              let pairsTy = CFArray pairTy
              Tuple decPairs st1 <- go (depth + 1) pairsTy r st
              let pName = "__octo_fp_" <> show depth
              let pVar = Var (annOf sp pairsTy) (Qualified Nothing pName)
              let foldArrTy = CFAdt [ "Data", "Foldable", "Foldable" ] [ arrCtorTy ]
              let foldArrVar = Var (annOf sp foldArrTy) (Qualified (Just [ "Data", "Foldable" ]) "foldableArray")
              let fromFoldVar = Var (annOf sp (CFFunc [ foldArrTy, pairsTy ] ty)) (Qualified (Just [ "Foreign", "Object" ]) "fromFoldable")
              let fromFoldInst = TypeApp (annOf sp (CFFunc [ foldArrTy, pairsTy ] ty))
                    (TypeApp (annOf sp (CFFunc [ foldArrTy, pairsTy ] ty)) fromFoldVar arrCtorTy) elemTy
              let objExpr =
                    App (annOf sp ty)
                      (App (annOf sp (CFFunc [ pairsTy ] ty)) fromFoldInst foldArrVar)
                      pVar
              Right (Tuple (mkBindEff sp pairsTy ty decPairs pName (mkPureEff sp ty objExpr)) st1)
          | Just elemTy <- isNonEmptyArrayType ty -> do
              let rParamName = "__octo_near_" <> show depth
              let rParamExpr = Var (annOf sp rTy) (Qualified Nothing rParamName)
              Tuple elemDecBody st1 <- go (depth + 1) elemTy rParamExpr st
              let decFnTy = CFFunc [ rTy ] (mkEffectTy elemTy)
              let decFn = Abs (annOf sp decFnTy) rParamName elemDecBody
              let arrTy = CFArray elemTy
              let polyTy = CFForAll [ "a" ] (CFFunc [ rTy, CFFunc [ rTy ] (mkEffectTy (CFTypeVar "a")) ] (mkEffectTy (CFArray (CFTypeVar "a"))))
              let instTy = CFFunc [ rTy, decFnTy ] (mkEffectTy arrTy)
              let headExpr = TypeApp (annOf sp instTy) (mkWireVar sp "readNonEmptyArray" polyTy) elemTy
              let readCall =
                    App (annOf sp (mkEffectTy arrTy))
                      (App (annOf sp (CFFunc [ decFnTy ] (mkEffectTy arrTy))) headExpr r)
                      decFn
              let arrName = "__octo_nea_" <> show depth
              let arrVar = Var (annOf sp arrTy) (Qualified Nothing arrName)
              Right (Tuple (mkBindEff sp arrTy ty readCall arrName (mkPureEff sp ty (mkCoerceVal sp arrTy ty arrVar))) st1)
          | Just vFields <- isVariantType ty -> do
              let sorted = Array.sortWith (\(Tuple k _) -> k) vFields
              let tagName = "__octo_vtag_" <> show depth
              let tagVar = Var (annOf sp CFInt) (Qualified Nothing tagName)
              Tuple vAlts st1 <- buildVariantDecodeAlts (depth + 1) ty sorted r st
              let failPolyTy = CFForAll [ "a" ] (CFFunc [ CFString ] (mkEffectTy (CFTypeVar "a")))
              let failInstTy = CFFunc [ CFString ] (mkEffectTy ty)
              let failExpr =
                    App (annOf sp (mkEffectTy ty))
                      (TypeApp (annOf sp failInstTy) (mkWireVar sp "failDecode" failPolyTy) ty)
                      (Literal (annOf sp CFString) (StringLiteral "unknown Variant tag"))
              let defaultAlt = CaseAlternative [ NullBinder (annOf sp CFInt) ] (Right failExpr)
              let caseExpr = Case (annOf sp (mkEffectTy ty)) [ tagVar ] (Array.snoc vAlts defaultAlt)
              Right (Tuple (mkBindEff sp CFInt ty (primRead "readU8" CFInt r) tagName caseExpr) st1)
          | otherwise ->
              let
                recKey = canonicalTypeKey reg ty
                fnTy = CFFunc [ rTy ] (mkEffectTy ty)
                callCodec fnName = App (annOf sp (mkEffectTy ty)) (mkCodecVar sp fnName fnTy) r
              in case Map.lookup fqn reg.adts of
                Just entry | entry.isNewtype ->
                  let
                    sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                  in case Array.index entry.ctors 0 of
                    Just c -> case Array.index c.fieldTypes 0 of
                      Just ft -> do
                        let innerTy = substType sub ft
                        Tuple decInner st1 <- go (depth + 1) innerTy r st
                        let nName = "__octo_nt_" <> show depth
                        let nVar = Var (annOf sp innerTy) (Qualified Nothing nName)
                        Right (Tuple (mkBindEff sp innerTy ty decInner nName (mkPureEff sp ty (mkCoerceVal sp innerTy ty nVar))) st1)
                      Nothing -> Left ("invalid newtype " <> intercalate "." fqn)
                    Nothing -> Left ("invalid newtype " <> intercalate "." fqn)
                _ -> case Map.lookup recKey st.decMap of
                  Just fnName -> Right (Tuple (callCodec fnName) st)
                  Nothing -> case Map.lookup fqn reg.adts of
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

  buildVariantDecodeAlts
    :: Int
    -> CoreFnType
    -> Array (Tuple String CoreFnType)
    -> Expr
    -> CodecState
    -> Either String (Tuple (Array CaseAlternative) CodecState)
  buildVariantDecodeAlts depth varTy sorted rVar stInit = loop 0 [] stInit
    where
    n = Array.length sorted
    loop idx acc st
      | idx >= n = Right (Tuple acc st)
      | otherwise = case Array.index sorted idx of
          Nothing -> Right (Tuple acc st)
          Just (Tuple label fty) -> do
            Tuple decVal st1 <- go (depth + idx + 1) fty rVar st
            let vName = "__octo_vd_" <> show depth <> "_" <> show idx
            let vVar = Var (annOf sp fty) (Qualified Nothing vName)
            let mkPoly = CFForAll [ "a", "v" ] (CFFunc [ CFString, CFTypeVar "a" ] (CFTypeVar "v"))
            let mkInst = CFFunc [ CFString, fty ] varTy
            let mkHead = TypeApp (annOf sp mkInst) (TypeApp (annOf sp mkInst) (mkWireVar sp "mkVariant" mkPoly) fty) varTy
            let mkVal = App (annOf sp varTy) (App (annOf sp (CFFunc [ fty ] varTy)) mkHead (Literal (annOf sp CFString) (StringLiteral label))) vVar
            let body = mkBindEff sp fty varTy decVal vName (mkPureEff sp varTy mkVal)
            let pat = LiteralBinder (annOf sp CFInt) (IntLiteral idx)
            loop (idx + 1) (Array.snoc acc (CaseAlternative [ pat ] (Right body))) st1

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
