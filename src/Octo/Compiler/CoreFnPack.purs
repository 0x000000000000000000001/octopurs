-- | Canonical `corefn.pack` v1 ("CFPK") binary IR encoder and decoder
-- | implementing Section 3 of `docs/backend-contract.md`.
-- |
-- | Layout:
-- |   - 16-byte header: "CFPK" | version=1 (u16 LE) | flags=0 (u16 LE)
-- |                     | module_count (u32 LE) | strtab_off (u32 LE)
-- |   - N * 48-byte Module Directory (name_str_id, path_str_id, 32B SHA-256 hash,
-- |     body_offset, body_length) enabling O(1) cache skip & random-access decode
-- |   - N concatenated compact tagged little-endian `Mu.CoreFn.Module` bodies
-- |   - Deduplicated UTF-8 String Table at `strtab_off`
module Octo.Compiler.CoreFnPack
  ( writeCoreFnPack
  , readCoreFnPackHeader
  , decodeCoreFnPackModule
  , decodeCoreFnPackAll
  , verifyPackRoundTrip
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Enum (fromEnum, toEnum)
import Data.Foldable (intercalate)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Mu.CoreFn.Types
  ( Ann
  , Bind(..)
  , Binder(..)
  , BindingUsage
  , CaseAlternative(..)
  , ClassDecl
  , Comment(..)
  , ConstructorType(..)
  , CoreFnType(..)
  , DataConstructor
  , DataDecl
  , Expr(..)
  , Literal(..)
  , Meta(..)
  , Module
  , ModuleName
  , Qualified(..)
  , SourcePos
  , SourceSpan
  , UsageInfo
  , VariableUse
  )
import Mu.Host.Default.ToJson as FastToJson
import Octo.Compiler.Host as Host

-- ---------------------------------------------------------------------------
-- Encoder
-- ---------------------------------------------------------------------------

writeCoreFnPack :: Array Module -> String -> Effect Host.PackWriteSummary
writeCoreFnPack mods outPath = do
  pb <- Host.packBuilderNew
  forEachArr mods \m -> do
    Host.packBeginModule pb (intercalate "." m.moduleName) m.modulePath
    encodeModule pb m
    Host.packEndModule pb
  Host.packFinishToFile pb outPath

forEachArr :: forall a. Array a -> (a -> Effect Unit) -> Effect Unit
forEachArr xs f = go 0
  where
  n = Array.length xs
  go i
    | i >= n = pure unit
    | otherwise = case Array.index xs i of
        Nothing -> pure unit
        Just x -> do
          f x
          go (i + 1)

encodeArr :: forall a. Host.PackBuilder -> (a -> Effect Unit) -> Array a -> Effect Unit
encodeArr pb enc xs = do
  Host.packWriteI32 pb (Array.length xs)
  forEachArr xs enc

encodeMaybe :: forall a. Host.PackBuilder -> (a -> Effect Unit) -> Maybe a -> Effect Unit
encodeMaybe pb enc = case _ of
  Nothing -> Host.packWriteU8 pb 0
  Just x -> do
    Host.packWriteU8 pb 1
    enc x

encodeBool :: Host.PackBuilder -> Boolean -> Effect Unit
encodeBool pb b = Host.packWriteU8 pb (if b then 1 else 0)

encodeSpan :: Host.PackBuilder -> SourceSpan -> Effect Unit
encodeSpan pb sp = do
  Host.packWriteStr pb sp.name
  Host.packWriteI32 pb sp.start.line
  Host.packWriteI32 pb sp.start.column
  Host.packWriteI32 pb sp.end.line
  Host.packWriteI32 pb sp.end.column

encodeModName :: Host.PackBuilder -> ModuleName -> Effect Unit
encodeModName pb mn = encodeArr pb (Host.packWriteStr pb) mn

encodeQualified :: Host.PackBuilder -> Qualified String -> Effect Unit
encodeQualified pb (Qualified mMod ident) = do
  encodeMaybe pb (encodeModName pb) mMod
  Host.packWriteStr pb ident

encodeType :: Host.PackBuilder -> CoreFnType -> Effect Unit
encodeType pb = case _ of
  CFInt -> Host.packWriteU8 pb 0
  CFNumber -> Host.packWriteU8 pb 1
  CFString -> Host.packWriteU8 pb 2
  CFBoolean -> Host.packWriteU8 pb 3
  CFChar -> Host.packWriteU8 pb 4
  CFUnit -> Host.packWriteU8 pb 5
  CFAny -> Host.packWriteU8 pb 6
  CFTypeLevelString s -> do
    Host.packWriteU8 pb 7
    Host.packWriteStr pb s
  CFArray t -> do
    Host.packWriteU8 pb 8
    encodeType pb t
  CFTypeVar v -> do
    Host.packWriteU8 pb 9
    Host.packWriteStr pb v
  CFAdt fqn args -> do
    Host.packWriteU8 pb 10
    encodeArr pb (Host.packWriteStr pb) fqn
    encodeArr pb (encodeType pb) args
  CFTypeApp c args -> do
    Host.packWriteU8 pb 11
    encodeType pb c
    encodeArr pb (encodeType pb) args
  CFFunc args ret -> do
    Host.packWriteU8 pb 12
    encodeArr pb (encodeType pb) args
    encodeType pb ret
  CFRow fs mTail -> do
    Host.packWriteU8 pb 13
    encodeArr pb (\(Tuple k v) -> Host.packWriteStr pb k *> encodeType pb v) fs
    encodeMaybe pb (encodeType pb) mTail
  CFRecord r -> do
    Host.packWriteU8 pb 14
    encodeType pb r
  CFForAll vs b -> do
    Host.packWriteU8 pb 15
    encodeArr pb (Host.packWriteStr pb) vs
    encodeType pb b
  CFTypeLam vs b -> do
    Host.packWriteU8 pb 16
    encodeArr pb (Host.packWriteStr pb) vs
    encodeType pb b
  CFConstrainedType cs b -> do
    Host.packWriteU8 pb 17
    encodeArr pb (\(Tuple q as) -> encodeArr pb (Host.packWriteStr pb) q *> encodeArr pb (encodeType pb) as) cs
    encodeType pb b

encodeMeta :: Host.PackBuilder -> Meta -> Effect Unit
encodeMeta pb = case _ of
  IsConstructor ct fields -> do
    Host.packWriteU8 pb 0
    Host.packWriteU8 pb (case ct of
      ProductType -> 0
      SumType -> 1)
    encodeArr pb (Host.packWriteStr pb) fields
  IsNewtype -> Host.packWriteU8 pb 1
  IsTypeClassConstructor -> Host.packWriteU8 pb 2
  IsForeign -> Host.packWriteU8 pb 3
  IsWhere -> Host.packWriteU8 pb 4
  IsSyntheticApp -> Host.packWriteU8 pb 5

encodeBindingUsage :: Host.PackBuilder -> BindingUsage -> Effect Unit
encodeBindingUsage pb u = do
  Host.packWriteI32 pb u.bindingId
  encodeMaybe pb (Host.packWriteI32 pb) u.maxUses
  encodeMaybe pb (encodeBool pb) u.hasEscapingUseContext

encodeVariableUse :: Host.PackBuilder -> VariableUse -> Effect Unit
encodeVariableUse pb u = do
  Host.packWriteI32 pb u.bindingId
  encodeBool pb u.lastLocalUse

encodeUsage :: Host.PackBuilder -> UsageInfo -> Effect Unit
encodeUsage pb u = do
  encodeMaybe pb (encodeBindingUsage pb) u.bindingUsage
  encodeMaybe pb (encodeVariableUse pb) u.variableUse

encodeAnn :: Host.PackBuilder -> Ann -> Effect Unit
encodeAnn pb ann = do
  encodeSpan pb ann.sourceSpan
  encodeMaybe pb (encodeType pb) ann.typ
  encodeMaybe pb (encodeMeta pb) ann.meta
  encodeMaybe pb (encodeUsage pb) ann.usage

encodeLiteral :: forall a. Host.PackBuilder -> (a -> Effect Unit) -> Literal a -> Effect Unit
encodeLiteral pb enc = case _ of
  IntLiteral i -> do
    Host.packWriteU8 pb 0
    Host.packWriteI32 pb i
  NumberLiteral n -> do
    Host.packWriteU8 pb 1
    Host.packWriteF64 pb n
  StringLiteral s -> do
    Host.packWriteU8 pb 2
    Host.packWriteStr pb s
  CharLiteral c -> do
    Host.packWriteU8 pb 3
    Host.packWriteI32 pb (fromEnum c)
  BooleanLiteral b -> do
    Host.packWriteU8 pb 4
    encodeBool pb b
  ArrayLiteral xs -> do
    Host.packWriteU8 pb 5
    encodeArr pb enc xs
  ObjectLiteral fs -> do
    Host.packWriteU8 pb 6
    encodeArr pb (\(Tuple k v) -> Host.packWriteStr pb k *> enc v) fs

encodeExpr :: Host.PackBuilder -> Expr -> Effect Unit
encodeExpr pb = case _ of
  Var ann q -> do
    Host.packWriteU8 pb 0
    encodeAnn pb ann
    encodeQualified pb q
  Literal ann lit -> do
    Host.packWriteU8 pb 1
    encodeAnn pb ann
    encodeLiteral pb (encodeExpr pb) lit
  Constructor ann tyName ctorName fields -> do
    Host.packWriteU8 pb 2
    encodeAnn pb ann
    Host.packWriteStr pb tyName
    Host.packWriteStr pb ctorName
    encodeArr pb (Host.packWriteStr pb) fields
  Accessor ann field e -> do
    Host.packWriteU8 pb 3
    encodeAnn pb ann
    Host.packWriteStr pb field
    encodeExpr pb e
  ObjectUpdate ann e copyFields updates -> do
    Host.packWriteU8 pb 4
    encodeAnn pb ann
    encodeExpr pb e
    encodeMaybe pb (encodeArr pb (Host.packWriteStr pb)) copyFields
    encodeArr pb (\(Tuple k v) -> Host.packWriteStr pb k *> encodeExpr pb v) updates
  Abs ann param body -> do
    Host.packWriteU8 pb 5
    encodeAnn pb ann
    Host.packWriteStr pb param
    encodeExpr pb body
  App ann fn arg -> do
    Host.packWriteU8 pb 6
    encodeAnn pb ann
    encodeExpr pb fn
    encodeExpr pb arg
  TypeApp ann e ty -> do
    Host.packWriteU8 pb 7
    encodeAnn pb ann
    encodeExpr pb e
    encodeType pb ty
  Case ann exprs alts -> do
    Host.packWriteU8 pb 8
    encodeAnn pb ann
    encodeArr pb (encodeExpr pb) exprs
    encodeArr pb (encodeCaseAlt pb) alts
  Let ann binds body -> do
    Host.packWriteU8 pb 9
    encodeAnn pb ann
    encodeArr pb (encodeBind pb) binds
    encodeExpr pb body

encodeBind :: Host.PackBuilder -> Bind -> Effect Unit
encodeBind pb = case _ of
  NonRec ann ident expr -> do
    Host.packWriteU8 pb 0
    encodeAnn pb ann
    Host.packWriteStr pb ident
    encodeExpr pb expr
  Rec items -> do
    Host.packWriteU8 pb 1
    encodeArr pb (\it -> encodeAnn pb it.ann *> Host.packWriteStr pb it.ident *> encodeExpr pb it.expr) items

encodeBinder :: Host.PackBuilder -> Binder -> Effect Unit
encodeBinder pb = case _ of
  NullBinder ann -> do
    Host.packWriteU8 pb 0
    encodeAnn pb ann
  LiteralBinder ann lit -> do
    Host.packWriteU8 pb 1
    encodeAnn pb ann
    encodeLiteral pb (encodeBinder pb) lit
  VarBinder ann ident -> do
    Host.packWriteU8 pb 2
    encodeAnn pb ann
    Host.packWriteStr pb ident
  ConstructorBinder ann tyQ ctorQ binders -> do
    Host.packWriteU8 pb 3
    encodeAnn pb ann
    encodeQualified pb tyQ
    encodeQualified pb ctorQ
    encodeArr pb (encodeBinder pb) binders
  NamedBinder ann ident b -> do
    Host.packWriteU8 pb 4
    encodeAnn pb ann
    Host.packWriteStr pb ident
    encodeBinder pb b

encodeCaseAlt :: Host.PackBuilder -> CaseAlternative -> Effect Unit
encodeCaseAlt pb (CaseAlternative binders result) = do
  encodeArr pb (encodeBinder pb) binders
  case result of
    Left guards -> do
      Host.packWriteU8 pb 0
      encodeArr pb (\(Tuple g e) -> encodeExpr pb g *> encodeExpr pb e) guards
    Right body -> do
      Host.packWriteU8 pb 1
      encodeExpr pb body

encodeDataCtor :: Host.PackBuilder -> DataConstructor -> Effect Unit
encodeDataCtor pb dc = do
  Host.packWriteStr pb dc.name
  encodeArr pb (encodeType pb) dc.fields

encodeDataDecl :: Host.PackBuilder -> DataDecl -> Effect Unit
encodeDataDecl pb dd = do
  Host.packWriteStr pb dd.name
  encodeArr pb (Host.packWriteStr pb) dd.typeVars
  encodeArr pb (encodeDataCtor pb) dd.constructors

encodeClassDecl :: Host.PackBuilder -> ClassDecl -> Effect Unit
encodeClassDecl pb cd = do
  Host.packWriteStr pb cd.name
  encodeArr pb (Host.packWriteStr pb) cd.typeVars
  encodeArr pb (\(Tuple q as) -> encodeArr pb (Host.packWriteStr pb) q *> encodeArr pb (encodeType pb) as) cd.superclasses
  encodeArr pb (\(Tuple m ty) -> Host.packWriteStr pb m *> encodeType pb ty) cd.methods

encodeComment :: Host.PackBuilder -> Comment -> Effect Unit
encodeComment pb = case _ of
  LineComment s -> do
    Host.packWriteU8 pb 0
    Host.packWriteStr pb s
  BlockComment s -> do
    Host.packWriteU8 pb 1
    Host.packWriteStr pb s

encodeModule :: Host.PackBuilder -> Module -> Effect Unit
encodeModule pb m = do
  encodeSpan pb m.sourceSpan
  encodeModName pb m.moduleName
  Host.packWriteStr pb m.modulePath
  encodeArr pb (\(Tuple ann mn) -> encodeAnn pb ann *> encodeModName pb mn) m.imports
  encodeArr pb (Host.packWriteStr pb) m.exports
  encodeArr pb (\(Tuple mn names) -> encodeModName pb mn *> encodeArr pb (Host.packWriteStr pb) names) m.reExports
  encodeArr pb (\(Tuple ann name) -> encodeAnn pb ann *> Host.packWriteStr pb name) m.foreigns
  encodeArr pb (encodeBind pb) m.decls
  encodeArr pb (encodeDataDecl pb) m.dataDecls
  encodeArr pb (encodeClassDecl pb) m.classDecls
  encodeArr pb (encodeComment pb) m.comments
  Host.packWriteStr pb m.builtWith

-- ---------------------------------------------------------------------------
-- Decoder (O(1) directory access + selective or full module decoding)
-- ---------------------------------------------------------------------------

readCoreFnPackHeader :: String -> Effect Host.PackHeaderInfo
readCoreFnPackHeader path = do
  pr <- Host.packOpenFile path
  Host.packHeaderInfoImpl pr

decodeCoreFnPackModule :: Host.PackReader -> Int -> Effect (Either String Module)
decodeCoreFnPackModule pr idx = do
  ok <- Host.packSeekModule pr idx
  if not ok then do
    err <- Host.packReaderError pr
    pure (Left (if err == "" then "seek failed" else err))
  else do
    m <- decodeModule pr
    err <- Host.packReaderError pr
    if err /= "" then pure (Left err)
    else pure (Right m)

decodeCoreFnPackAll :: String -> Effect (Either String (Array Module))
decodeCoreFnPackAll path = do
  pr <- Host.packOpenFile path
  hdr <- Host.packHeaderInfoImpl pr
  if not hdr.ok then pure (Left hdr.error)
  else go pr hdr.moduleCount 0 []
  where
  go pr n i acc
    | i >= n = pure (Right acc)
    | otherwise = do
        res <- decodeCoreFnPackModule pr i
        case res of
          Left e -> pure (Left e)
          Right m -> go pr n (i + 1) (Array.snoc acc m)

decodeArr :: forall a. Host.PackReader -> Effect a -> Effect (Array a)
decodeArr pr dec = do
  n <- Host.packReadI32 pr
  go 0 n []
  where
  go i n acc
    | i >= n = pure acc
    | otherwise = do
        x <- dec
        go (i + 1) n (Array.snoc acc x)

decodeMaybe :: forall a. Host.PackReader -> Effect a -> Effect (Maybe a)
decodeMaybe pr dec = do
  tag <- Host.packReadU8 pr
  if tag == 0 then pure Nothing
  else map Just dec

decodeBool :: Host.PackReader -> Effect Boolean
decodeBool pr = map (_ /= 0) (Host.packReadU8 pr)

decodeSpan :: Host.PackReader -> Effect SourceSpan
decodeSpan pr = do
  name <- Host.packReadStr pr
  sl <- Host.packReadI32 pr
  sc <- Host.packReadI32 pr
  el <- Host.packReadI32 pr
  ec <- Host.packReadI32 pr
  pure { name, start: { line: sl, column: sc } :: SourcePos, end: { line: el, column: ec } :: SourcePos }

decodeModName :: Host.PackReader -> Effect ModuleName
decodeModName pr = decodeArr pr (Host.packReadStr pr)

decodeQualified :: Host.PackReader -> Effect (Qualified String)
decodeQualified pr = do
  mMod <- decodeMaybe pr (decodeModName pr)
  ident <- Host.packReadStr pr
  pure (Qualified mMod ident)

decodeType :: Host.PackReader -> Effect CoreFnType
decodeType pr = do
  tag <- Host.packReadU8 pr
  case tag of
    0 -> pure CFInt
    1 -> pure CFNumber
    2 -> pure CFString
    3 -> pure CFBoolean
    4 -> pure CFChar
    5 -> pure CFUnit
    6 -> pure CFAny
    7 -> map CFTypeLevelString (Host.packReadStr pr)
    8 -> map CFArray (decodeType pr)
    9 -> map CFTypeVar (Host.packReadStr pr)
    10 -> do
      fqn <- decodeArr pr (Host.packReadStr pr)
      args <- decodeArr pr (decodeType pr)
      pure (CFAdt fqn args)
    11 -> do
      c <- decodeType pr
      args <- decodeArr pr (decodeType pr)
      pure (CFTypeApp c args)
    12 -> do
      args <- decodeArr pr (decodeType pr)
      ret <- decodeType pr
      pure (CFFunc args ret)
    13 -> do
      fs <- decodeArr pr (Tuple <$> Host.packReadStr pr <*> decodeType pr)
      mTail <- decodeMaybe pr (decodeType pr)
      pure (CFRow fs mTail)
    14 -> map CFRecord (decodeType pr)
    15 -> do
      vs <- decodeArr pr (Host.packReadStr pr)
      b <- decodeType pr
      pure (CFForAll vs b)
    16 -> do
      vs <- decodeArr pr (Host.packReadStr pr)
      b <- decodeType pr
      pure (CFTypeLam vs b)
    17 -> do
      cs <- decodeArr pr (Tuple <$> decodeArr pr (Host.packReadStr pr) <*> decodeArr pr (decodeType pr))
      b <- decodeType pr
      pure (CFConstrainedType cs b)
    _ -> pure CFAny

decodeMeta :: Host.PackReader -> Effect Meta
decodeMeta pr = do
  tag <- Host.packReadU8 pr
  case tag of
    0 -> do
      ctTag <- Host.packReadU8 pr
      let ct = if ctTag == 0 then ProductType else SumType
      fields <- decodeArr pr (Host.packReadStr pr)
      pure (IsConstructor ct fields)
    1 -> pure IsNewtype
    2 -> pure IsTypeClassConstructor
    3 -> pure IsForeign
    4 -> pure IsWhere
    _ -> pure IsSyntheticApp

decodeBindingUsage :: Host.PackReader -> Effect BindingUsage
decodeBindingUsage pr = do
  bindingId <- Host.packReadI32 pr
  maxUses <- decodeMaybe pr (Host.packReadI32 pr)
  hasEscapingUseContext <- decodeMaybe pr (decodeBool pr)
  pure { bindingId, maxUses, hasEscapingUseContext }

decodeVariableUse :: Host.PackReader -> Effect VariableUse
decodeVariableUse pr = do
  bindingId <- Host.packReadI32 pr
  lastLocalUse <- decodeBool pr
  pure { bindingId, lastLocalUse }

decodeUsage :: Host.PackReader -> Effect UsageInfo
decodeUsage pr = do
  bindingUsage <- decodeMaybe pr (decodeBindingUsage pr)
  variableUse <- decodeMaybe pr (decodeVariableUse pr)
  pure { bindingUsage, variableUse }

decodeAnn :: Host.PackReader -> Effect Ann
decodeAnn pr = do
  sourceSpan <- decodeSpan pr
  typ <- decodeMaybe pr (decodeType pr)
  meta <- decodeMaybe pr (decodeMeta pr)
  usage <- decodeMaybe pr (decodeUsage pr)
  pure { sourceSpan, typ, meta, usage }

decodeLiteral :: forall a. Host.PackReader -> Effect a -> Effect (Literal a)
decodeLiteral pr dec = do
  tag <- Host.packReadU8 pr
  case tag of
    0 -> map IntLiteral (Host.packReadI32 pr)
    1 -> map NumberLiteral (Host.packReadF64 pr)
    2 -> map StringLiteral (Host.packReadStr pr)
    3 -> do
      code <- Host.packReadI32 pr
      pure (CharLiteral (case toEnum code of
        Just c -> c
        Nothing -> ' '))
    4 -> map BooleanLiteral (decodeBool pr)
    5 -> map ArrayLiteral (decodeArr pr dec)
    _ -> map ObjectLiteral (decodeArr pr (Tuple <$> Host.packReadStr pr <*> dec))

decodeExpr :: Host.PackReader -> Effect Expr
decodeExpr pr = do
  tag <- Host.packReadU8 pr
  ann <- decodeAnn pr
  case tag of
    0 -> map (Var ann) (decodeQualified pr)
    1 -> map (Literal ann) (decodeLiteral pr (decodeExpr pr))
    2 -> do
      tyName <- Host.packReadStr pr
      ctorName <- Host.packReadStr pr
      fields <- decodeArr pr (Host.packReadStr pr)
      pure (Constructor ann tyName ctorName fields)
    3 -> do
      field <- Host.packReadStr pr
      e <- decodeExpr pr
      pure (Accessor ann field e)
    4 -> do
      e <- decodeExpr pr
      copyFields <- decodeMaybe pr (decodeArr pr (Host.packReadStr pr))
      updates <- decodeArr pr (Tuple <$> Host.packReadStr pr <*> decodeExpr pr)
      pure (ObjectUpdate ann e copyFields updates)
    5 -> do
      param <- Host.packReadStr pr
      body <- decodeExpr pr
      pure (Abs ann param body)
    6 -> do
      fn <- decodeExpr pr
      arg <- decodeExpr pr
      pure (App ann fn arg)
    7 -> do
      e <- decodeExpr pr
      ty <- decodeType pr
      pure (TypeApp ann e ty)
    8 -> do
      exprs <- decodeArr pr (decodeExpr pr)
      alts <- decodeArr pr (decodeCaseAlt pr)
      pure (Case ann exprs alts)
    _ -> do
      binds <- decodeArr pr (decodeBind pr)
      body <- decodeExpr pr
      pure (Let ann binds body)

decodeBind :: Host.PackReader -> Effect Bind
decodeBind pr = do
  tag <- Host.packReadU8 pr
  case tag of
    0 -> do
      ann <- decodeAnn pr
      ident <- Host.packReadStr pr
      expr <- decodeExpr pr
      pure (NonRec ann ident expr)
    _ -> do
      items <- decodeArr pr do
        ann <- decodeAnn pr
        ident <- Host.packReadStr pr
        expr <- decodeExpr pr
        pure { ann, ident, expr }
      pure (Rec items)

decodeBinder :: Host.PackReader -> Effect Binder
decodeBinder pr = do
  tag <- Host.packReadU8 pr
  ann <- decodeAnn pr
  case tag of
    0 -> pure (NullBinder ann)
    1 -> map (LiteralBinder ann) (decodeLiteral pr (decodeBinder pr))
    2 -> map (VarBinder ann) (Host.packReadStr pr)
    3 -> do
      tyQ <- decodeQualified pr
      ctorQ <- decodeQualified pr
      binders <- decodeArr pr (decodeBinder pr)
      pure (ConstructorBinder ann tyQ ctorQ binders)
    _ -> do
      ident <- Host.packReadStr pr
      b <- decodeBinder pr
      pure (NamedBinder ann ident b)

decodeCaseAlt :: Host.PackReader -> Effect CaseAlternative
decodeCaseAlt pr = do
  binders <- decodeArr pr (decodeBinder pr)
  resTag <- Host.packReadU8 pr
  res <-
    if resTag == 0 then
      map Left (decodeArr pr (Tuple <$> decodeExpr pr <*> decodeExpr pr))
    else
      map Right (decodeExpr pr)
  pure (CaseAlternative binders res)

decodeDataCtor :: Host.PackReader -> Effect DataConstructor
decodeDataCtor pr = do
  name <- Host.packReadStr pr
  fields <- decodeArr pr (decodeType pr)
  pure { name, fields }

decodeDataDecl :: Host.PackReader -> Effect DataDecl
decodeDataDecl pr = do
  name <- Host.packReadStr pr
  typeVars <- decodeArr pr (Host.packReadStr pr)
  constructors <- decodeArr pr (decodeDataCtor pr)
  pure { name, typeVars, constructors }

decodeClassDecl :: Host.PackReader -> Effect ClassDecl
decodeClassDecl pr = do
  name <- Host.packReadStr pr
  typeVars <- decodeArr pr (Host.packReadStr pr)
  superclasses <- decodeArr pr (Tuple <$> decodeArr pr (Host.packReadStr pr) <*> decodeArr pr (decodeType pr))
  methods <- decodeArr pr (Tuple <$> Host.packReadStr pr <*> decodeType pr)
  pure { name, typeVars, superclasses, methods }

decodeComment :: Host.PackReader -> Effect Comment
decodeComment pr = do
  tag <- Host.packReadU8 pr
  s <- Host.packReadStr pr
  pure (if tag == 0 then LineComment s else BlockComment s)

decodeModule :: Host.PackReader -> Effect Module
decodeModule pr = do
  sourceSpan <- decodeSpan pr
  moduleName <- decodeModName pr
  modulePath <- Host.packReadStr pr
  imports <- decodeArr pr (Tuple <$> decodeAnn pr <*> decodeModName pr)
  exports <- decodeArr pr (Host.packReadStr pr)
  reExports <- decodeArr pr (Tuple <$> decodeModName pr <*> decodeArr pr (Host.packReadStr pr))
  foreigns <- decodeArr pr (Tuple <$> decodeAnn pr <*> Host.packReadStr pr)
  decls <- decodeArr pr (decodeBind pr)
  dataDecls <- decodeArr pr (decodeDataDecl pr)
  classDecls <- decodeArr pr (decodeClassDecl pr)
  comments <- decodeArr pr (decodeComment pr)
  builtWith <- Host.packReadStr pr
  pure
    { sourceSpan
    , moduleName
    , modulePath
    , imports
    , exports
    , reExports
    , foreigns
    , decls
    , dataDecls
    , classDecls
    , comments
    , builtWith
    }

-- | Lossless round-trip check: encodes all `mods` to `packPath`, reads header +
-- | directory, decodes every module back, and checks canonical JSON identity.
verifyPackRoundTrip
  :: Array Module
  -> String
  -> Effect (Either String { bytes :: Int, modules :: Int, strings :: Int, encodeMs :: Int, decodeMs :: Int, sliceHash :: String })
verifyPackRoundTrip mods packPath = do
  t0 <- Host.nowMs
  summary <- writeCoreFnPack mods packPath
  t1 <- Host.nowMs
  decRes <- decodeCoreFnPackAll packPath
  t2 <- Host.nowMs
  case decRes of
    Left err -> pure (Left err)
    Right decoded ->
      if Array.length decoded /= Array.length mods then
        pure (Left ("module count mismatch: got " <> show (Array.length decoded) <> " want " <> show (Array.length mods)))
      else
        case findMismatch 0 mods decoded of
          Just err -> pure (Left err)
          Nothing ->
            pure (Right
              { bytes: summary.bytes
              , modules: summary.modules
              , strings: summary.strings
              , encodeMs: t1 - t0
              , decodeMs: t2 - t1
              , sliceHash: summary.sliceHash
              })
  where
  findMismatch i origs decs
    | i >= Array.length origs = Nothing
    | otherwise = case Array.index origs i, Array.index decs i of
        Just a, Just b ->
          let ja = FastToJson.moduleToJson a
              jb = FastToJson.moduleToJson b
          in if ja == jb then findMismatch (i + 1) origs decs
             else Just ("corefn.pack round-trip mismatch in module " <> intercalate "." a.moduleName)
        _, _ -> Just ("index out of range at " <> show i)
