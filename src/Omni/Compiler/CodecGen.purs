-- | CoreFn IR binary codec synthesizer.
-- |
-- | Inspects `mu`'s post-inference typed IR (`CoreFnType` + `DataDecl`) and
-- | synthesizes native PureScript `CoreFn.Expr` encoders and decoders directly
-- | over `Omni.Wire` primitives, before PBO runs on each target slice.
module Omni.Compiler.CodecGen
  ( TypeRegistry
  , AdtEntry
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
  , typedAnn
  )
import Omni.Compiler.Target (Target, targetToCoreFnType)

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

mkBytesTy :: CoreFnType
mkBytesTy = CFAdt [ "Omni", "Runtime", "Bytes" ] []

mkWriterTy :: CoreFnType
mkWriterTy = CFAdt [ "Omni", "Runtime", "Writer" ] []

mkReaderTy :: CoreFnType
mkReaderTy = CFAdt [ "Omni", "Runtime", "Reader" ] []

mkEffectTy :: CoreFnType -> CoreFnType
mkEffectTy a = CFAdt [ "Effect", "Effect" ] [ a ]

mkOnTy :: Target -> CoreFnType -> CoreFnType
mkOnTy t a = CFAdt [ "Omni", "On" ] [ targetToCoreFnType t, a ]

isBytesType :: CoreFnType -> Boolean
isBytesType = case _ of
  CFAdt [ "Omni", "Runtime", "Bytes" ] [] -> true
  CFAdt [ "Omni", "Wire", "Bytes" ] [] -> true
  CFAdt [ "Omni", "Bytes" ] [] -> true
  _ -> false

isHandleType :: CoreFnType -> Boolean
isHandleType = case _ of
  CFAdt [ "Omni", "Handle" ] [ _, _ ] -> true
  _ -> false

annOf :: SourceSpan -> CoreFnType -> Ann
annOf sp ty = typedAnn sp ty Nothing

annMeta :: SourceSpan -> CoreFnType -> Meta -> Ann
annMeta sp ty m = typedAnn sp ty (Just m)

mkWireVar :: SourceSpan -> String -> CoreFnType -> Expr
mkWireVar sp name ty = Var (annOf sp ty) (Qualified (Just [ "Omni", "Wire" ]) name)

mkRuntimeVar :: SourceSpan -> String -> CoreFnType -> Expr
mkRuntimeVar sp name ty = Var (annOf sp ty) (Qualified (Just [ "Omni", "Runtime" ]) name)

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
  go visited ty = case ty of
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
    CFAdt [ "Omni", "On" ] _ ->
      Left ("cannot serialize unexecuted On computation (" <> prettyType ty <> ") across runtime boundary")
    CFAdt [ "Effect", "Effect" ] _ ->
      Left ("cannot serialize unexecuted Effect (" <> prettyType ty <> ") across runtime boundary")
    CFAdt fqn args
      | isBytesType ty -> Right unit
      | isHandleType ty -> Right unit
      | Set.member fqn visited -> Right unit
      | otherwise -> case Map.lookup fqn reg of
          Nothing ->
            Left ("cannot serialize opaque foreign type " <> intercalate "." fqn <> " (wrap it in Omni.Handle or Omni.Resource)")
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

-- | Deterministic canonical schema signature for `OMNI_SCHEMA_HASH`.
canonicalTypeKey :: TypeRegistry -> CoreFnType -> String
canonicalTypeKey reg = go Set.empty
  where
  go visited ty = case ty of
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
      | isBytesType ty -> "Bytes"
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
prettyType = case _ of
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

mangleFqn :: Array String -> Array CoreFnType -> String
mangleFqn fqn args =
  let base = intercalate "_" fqn
  in
    if Array.null args then base
    else base <> "_" <> show (Array.length args)

-- | Synthesize a CoreFn `Effect Unit` expression writing `valExpr` of type `ty` into `writerExpr`.
genEncodeExpr :: TypeRegistry -> SourceSpan -> CoreFnType -> Expr -> Expr -> Either String Expr
genEncodeExpr reg sp ty0 writerExpr valExpr =
  go Map.empty 0 ty0 writerExpr valExpr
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

  go :: Map String String -> Int -> CoreFnType -> Expr -> Expr -> Either String Expr
  go recEnv depth ty w v = case ty of
    CFInt -> Right (primWrite "writeI32" CFInt w v)
    CFNumber -> Right (primWrite "writeF64" CFNumber w v)
    CFString -> Right (primWrite "writeString" CFString w v)
    CFBoolean -> Right (primWrite "writeBool" CFBoolean w v)
    CFChar -> Right (primWrite "writeChar" CFChar w v)
    CFUnit -> Right (primWrite "writeUnit" CFUnit w v)
    CFArray elemTy -> do
      let elemVarName = "__omni_el_" <> show depth
      let wParamName = "__omni_aw_" <> show depth
      let wParamExpr = Var (annOf sp wTy) (Qualified Nothing wParamName)
      let elemVarExpr = Var (annOf sp elemTy) (Qualified Nothing elemVarName)
      elemBody <- go recEnv (depth + 1) elemTy wParamExpr elemVarExpr
      let encFnTy = CFFunc [ wTy, elemTy ] effUnit
      let encFn = Abs (annOf sp encFnTy) wParamName (Abs (annOf sp (CFFunc [ elemTy ] effUnit)) elemVarName elemBody)
      let polyTy = CFForAll [ "a" ] (CFFunc [ wTy, CFFunc [ wTy, CFTypeVar "a" ] effUnit, CFArray (CFTypeVar "a") ] effUnit)
      let instTy = CFFunc [ wTy, encFnTy, CFArray elemTy ] effUnit
      let headExpr = TypeApp (annOf sp instTy) (mkWireVar sp "writeArray" polyTy) elemTy
      Right
        (App (annOf sp effUnit)
          (App (annOf sp (CFFunc [ CFArray elemTy ] effUnit))
            (App (annOf sp (CFFunc [ encFnTy, CFArray elemTy ] effUnit)) headExpr w)
            encFn)
          v)
    CFRecord (CFRow fields Nothing) -> do
      let sorted = Array.sortWith (\(Tuple k _) -> k) fields
      if Array.null sorted then
        Right (mkPureEff sp CFUnit (Var (annOf sp CFUnit) (Qualified (Just [ "Data", "Unit" ]) "unit")))
      else do
        let recBindName = "__omni_rec_" <> show depth
        let recVar = Var (annOf sp ty) (Qualified Nothing recBindName)
        stmts <- traverseFields recEnv (depth + 1) w recVar sorted
        let seqBody = foldl1Seq sp stmts
        Right (Let (annOf sp effUnit) [ NonRec (annOf sp ty) recBindName v ] seqBody)
    CFAdt fqn args
      | isBytesType ty -> Right (primWrite "writeBytes" mkBytesTy w v)
      | isHandleType ty -> Right (primWrite "writeI32" CFInt w v)
      | otherwise ->
          let recKey = canonicalTypeKey reg ty
          in case Map.lookup recKey recEnv of
            Just fnName ->
              let fnTy = CFFunc [ wTy, ty ] effUnit
              in Right
                (App (annOf sp effUnit)
                  (App (annOf sp (CFFunc [ ty ] effUnit))
                    (Var (annOf sp fnTy) (Qualified Nothing fnName))
                    w)
                  v)
            Nothing -> case Map.lookup fqn reg of
              Nothing ->
                Left ("cannot synthesize encoder for opaque type " <> intercalate "." fqn)
              Just entry -> do
                let fnName = "__omni_enc_" <> mangleFqn fqn args <> "_" <> show depth
                let wName = "__omni_ew_" <> show depth
                let vName = "__omni_ev_" <> show depth
                let wVar = Var (annOf sp wTy) (Qualified Nothing wName)
                let vVar = Var (annOf sp ty) (Qualified Nothing vName)
                let recEnv' = Map.insert recKey fnName recEnv
                let sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                alts <- buildCtorEncodeAlts recEnv' (depth + 1) entry ty sub wVar
                let caseExpr = Case (annOf sp effUnit) [ vVar ] alts
                let fnTy = CFFunc [ wTy, ty ] effUnit
                let fnExpr = Abs (annOf sp fnTy) wName (Abs (annOf sp (CFFunc [ ty ] effUnit)) vName caseExpr)
                let callExpr =
                      App (annOf sp effUnit)
                        (App (annOf sp (CFFunc [ ty ] effUnit))
                          (Var (annOf sp fnTy) (Qualified Nothing fnName))
                          w)
                        v
                Right (Let (annOf sp effUnit) [ Rec [ { ann: annOf sp fnTy, ident: fnName, expr: fnExpr } ] ] callExpr)
    other ->
      Left ("cannot synthesize encoder for type " <> prettyType other)

  traverseFields :: Map String String -> Int -> Expr -> Expr -> Array (Tuple String CoreFnType) -> Either String (Array Expr)
  traverseFields recEnv depth w recVar fields = loop 0 []
    where
    n = Array.length fields
    loop i acc
      | i >= n = Right acc
      | otherwise = case Array.index fields i of
          Nothing -> Right acc
          Just (Tuple k fty) ->
            let fieldExpr = Accessor (annOf sp fty) k recVar
            in case go recEnv (depth + i + 1) fty w fieldExpr of
              Left err -> Left err
              Right stmt -> loop (i + 1) (Array.snoc acc stmt)

  buildCtorEncodeAlts
    :: Map String String
    -> Int
    -> AdtEntry
    -> CoreFnType
    -> Map String CoreFnType
    -> Expr
    -> Either String (Array CaseAlternative)
  buildCtorEncodeAlts recEnv depth entry adtTy sub wVar = loop 0 []
    where
    n = Array.length entry.ctors
    typeQual = Qualified (Just entry.modName) entry.decl.name
    loop idx acc
      | idx >= n = Right acc
      | otherwise = case Array.index entry.ctors idx of
          Nothing -> Right acc
          Just ctor -> do
            let ctorQual = Qualified (Just entry.modName) ctor.ctorName
            let fieldTypesInst = map (substType sub) ctor.fieldTypes
            let binders = Array.mapWithIndex
                  (\fi fty -> VarBinder (annOf sp fty) ("__omni_f_" <> show depth <> "_" <> show idx <> "_" <> show fi))
                  fieldTypesInst
            let ctorAnn = annMeta sp adtTy (IsConstructor entry.ctorType ctor.fieldNames)
            let pat = ConstructorBinder ctorAnn typeQual ctorQual binders
            let tagWrite = primWrite "writeU8" CFInt wVar (Literal (annOf sp CFInt) (IntLiteral idx))
            fieldWrites <- encodeCtorFields recEnv (depth + 1) idx wVar fieldTypesInst
            let body = foldl1Seq sp (Array.cons tagWrite fieldWrites)
            loop (idx + 1) (Array.snoc acc (CaseAlternative [ pat ] (Right body)))

  encodeCtorFields :: Map String String -> Int -> Int -> Expr -> Array CoreFnType -> Either String (Array Expr)
  encodeCtorFields recEnv depth idx wVar ftys = loop 0 []
    where
    n = Array.length ftys
    loop fi acc
      | fi >= n = Right acc
      | otherwise = case Array.index ftys fi of
          Nothing -> Right acc
          Just fty ->
            let fVar = Var (annOf sp fty) (Qualified Nothing ("__omni_f_" <> show (depth - 1) <> "_" <> show idx <> "_" <> show fi))
            in case go recEnv (depth + fi + 1) fty wVar fVar of
              Left err -> Left err
              Right st -> loop (fi + 1) (Array.snoc acc st)

foldl1Seq :: SourceSpan -> Array Expr -> Expr
foldl1Seq sp exprs = case Array.uncons exprs of
  Nothing -> mkPureEff sp CFUnit (Var (annOf sp CFUnit) (Qualified (Just [ "Data", "Unit" ]) "unit"))
  Just { head, tail } -> foldl (mkSeqEff sp) head tail

-- | Synthesize a CoreFn `Effect ty` expression reading a value of type `ty` from `readerExpr`.
genDecodeExpr :: TypeRegistry -> SourceSpan -> CoreFnType -> Expr -> Either String Expr
genDecodeExpr reg sp ty0 readerExpr =
  go Map.empty 0 ty0 readerExpr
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

  go :: Map String String -> Int -> CoreFnType -> Expr -> Either String Expr
  go recEnv depth ty r = case ty of
    CFInt -> Right (primRead "readI32" CFInt r)
    CFNumber -> Right (primRead "readF64" CFNumber r)
    CFString -> Right (primRead "readString" CFString r)
    CFBoolean -> Right (primRead "readBool" CFBoolean r)
    CFChar -> Right (primRead "readChar" CFChar r)
    CFUnit -> Right (primRead "readUnit" CFUnit r)
    CFArray elemTy -> do
      let rParamName = "__omni_ar_" <> show depth
      let rParamExpr = Var (annOf sp rTy) (Qualified Nothing rParamName)
      elemDecBody <- go recEnv (depth + 1) elemTy rParamExpr
      let decFnTy = CFFunc [ rTy ] (mkEffectTy elemTy)
      let decFn = Abs (annOf sp decFnTy) rParamName elemDecBody
      let polyTy = CFForAll [ "a" ] (CFFunc [ rTy, CFFunc [ rTy ] (mkEffectTy (CFTypeVar "a")) ] (mkEffectTy (CFArray (CFTypeVar "a"))))
      let instTy = CFFunc [ rTy, decFnTy ] (mkEffectTy (CFArray elemTy))
      let headExpr = TypeApp (annOf sp instTy) (mkWireVar sp "readArray" polyTy) elemTy
      Right
        (App (annOf sp (mkEffectTy (CFArray elemTy)))
          (App (annOf sp (CFFunc [ decFnTy ] (mkEffectTy (CFArray elemTy)))) headExpr r)
          decFn)
    CFRecord (CFRow fields Nothing) -> do
      let sorted = Array.sortWith (\(Tuple k _) -> k) fields
      decSteps <- decodeFields recEnv (depth + 1) r sorted
      let objFields = map (\s -> Tuple s.label (Var (annOf sp s.fty) (Qualified Nothing s.varName))) decSteps
      let resultObj = Literal (annOf sp ty) (ObjectLiteral objFields)
      Right (chainBinds sp ty decSteps (mkPureEff sp ty resultObj))
    CFAdt fqn args
      | isBytesType ty -> Right (primRead "readBytes" mkBytesTy r)
      | isHandleType ty -> Right (primRead "readI32" CFInt r)
      | otherwise ->
          let recKey = canonicalTypeKey reg ty
          in case Map.lookup recKey recEnv of
            Just fnName ->
              let fnTy = CFFunc [ rTy ] (mkEffectTy ty)
              in Right (App (annOf sp (mkEffectTy ty)) (Var (annOf sp fnTy) (Qualified Nothing fnName)) r)
            Nothing -> case Map.lookup fqn reg of
              Nothing ->
                Left ("cannot synthesize decoder for opaque type " <> intercalate "." fqn)
              Just entry -> do
                let fnName = "__omni_dec_" <> mangleFqn fqn args <> "_" <> show depth
                let rName = "__omni_dr_" <> show depth
                let tagName = "__omni_tag_" <> show depth
                let rVar = Var (annOf sp rTy) (Qualified Nothing rName)
                let tagVar = Var (annOf sp CFInt) (Qualified Nothing tagName)
                let recEnv' = Map.insert recKey fnName recEnv
                let sub = Map.fromFoldable (Array.zip entry.decl.typeVars args)
                ctorAlts <- buildCtorDecodeAlts recEnv' (depth + 1) entry ty args sub rVar
                let failPolyTy = CFForAll [ "a" ] (CFFunc [ CFString ] (mkEffectTy (CFTypeVar "a")))
                let failInstTy = CFFunc [ CFString ] (mkEffectTy ty)
                let failExpr =
                      App (annOf sp (mkEffectTy ty))
                        (TypeApp (annOf sp failInstTy) (mkWireVar sp "failDecode" failPolyTy) ty)
                        (Literal (annOf sp CFString) (StringLiteral ("unknown tag for " <> intercalate "." fqn)))
                let defaultAlt = CaseAlternative [ NullBinder (annOf sp CFInt) ] (Right failExpr)
                let caseExpr = Case (annOf sp (mkEffectTy ty)) [ tagVar ] (Array.snoc ctorAlts defaultAlt)
                let bodyExpr = mkBindEff sp CFInt ty (primRead "readU8" CFInt rVar) tagName caseExpr
                let fnTy = CFFunc [ rTy ] (mkEffectTy ty)
                let fnExpr = Abs (annOf sp fnTy) rName bodyExpr
                let callExpr = App (annOf sp (mkEffectTy ty)) (Var (annOf sp fnTy) (Qualified Nothing fnName)) r
                Right (Let (annOf sp (mkEffectTy ty)) [ Rec [ { ann: annOf sp fnTy, ident: fnName, expr: fnExpr } ] ] callExpr)
    other ->
      Left ("cannot synthesize decoder for type " <> prettyType other)

  decodeFields
    :: Map String String
    -> Int
    -> Expr
    -> Array (Tuple String CoreFnType)
    -> Either String (Array { label :: String, varName :: String, fty :: CoreFnType, decExpr :: Expr })
  decodeFields recEnv depth r fields = loop 0 []
    where
    n = Array.length fields
    loop i acc
      | i >= n = Right acc
      | otherwise = case Array.index fields i of
          Nothing -> Right acc
          Just (Tuple k fty) -> case go recEnv (depth + i + 1) fty r of
            Left err -> Left err
            Right decExpr ->
              let varName = "__omni_rf_" <> show depth <> "_" <> show i
              in loop (i + 1) (Array.snoc acc { label: k, varName, fty, decExpr })

  buildCtorDecodeAlts
    :: Map String String
    -> Int
    -> AdtEntry
    -> CoreFnType
    -> Array CoreFnType
    -> Map String CoreFnType
    -> Expr
    -> Either String (Array CaseAlternative)
  buildCtorDecodeAlts recEnv depth entry adtTy typeArgs sub rVar = loop 0 []
    where
    n = Array.length entry.ctors
    loop idx acc
      | idx >= n = Right acc
      | otherwise = case Array.index entry.ctors idx of
          Nothing -> Right acc
          Just ctor -> do
            let ftys = map (substType sub) ctor.fieldTypes
            steps <- decodeCtorFields recEnv (depth + 1) idx rVar ftys
            let ctorVal = buildCtorApp sp entry ctor adtTy typeArgs steps
            let body = chainBinds sp adtTy steps (mkPureEff sp adtTy ctorVal)
            let pat = LiteralBinder (annOf sp CFInt) (IntLiteral idx)
            loop (idx + 1) (Array.snoc acc (CaseAlternative [ pat ] (Right body)))

  decodeCtorFields
    :: Map String String
    -> Int
    -> Int
    -> Expr
    -> Array CoreFnType
    -> Either String (Array { label :: String, varName :: String, fty :: CoreFnType, decExpr :: Expr })
  decodeCtorFields recEnv depth idx rVar ftys = loop 0 []
    where
    n = Array.length ftys
    loop fi acc
      | fi >= n = Right acc
      | otherwise = case Array.index ftys fi of
          Nothing -> Right acc
          Just fty -> case go recEnv (depth + fi + 1) fty rVar of
            Left err -> Left err
            Right decExpr ->
              let varName = "__omni_cf_" <> show depth <> "_" <> show idx <> "_" <> show fi
              in loop (fi + 1) (Array.snoc acc { label: "", varName, fty, decExpr })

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
