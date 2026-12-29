-- | Case-2 multi-tier IR splitting pass (`Octo.Split`).
-- |
-- | Operates directly on `mu`'s post-inference typed CoreFn (`Mu.CoreFn.Module`),
-- | before PBO runs on each target slice:
-- | 1. Detects every `Octo.call @Target body` site (including nested mesh calls).
-- | 2. Computes free local variables with field-projection narrowing (`x.field`).
-- | 3. Validates wire serializability (`CodecGen.validateWireType`).
-- | 4. Lambda-lifts endpoints into per-target `Octo.Gen.Worker<Target>` modules
-- |    and rewrites caller sites into typed UDS `Octo.invokeRpc` calls.
-- | 5. Slices modules per active target at declaration granularity so foreign FFI
-- |    never leaks across runtimes.
module Octo.Compiler.Split
  ( Capture(..)
  , LiftedEndpoint
  , BrowserPushEndpoint
  , CallEdge
  , TargetSlice
  , SplitResult
  , splitModules
  , splitModulesWithFfiDeps
  , splitModulesFull
  , splitModulesFullFast
  , splitModulesSingleTarget
  , rewriteSingleModuleIncremental
  , moduleImportsOcto
  , formatInspectReport
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl, intercalate)
import Data.List (List(..))
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String (Pattern(..))
import Data.String as String
import Data.Tuple (Tuple(..))
import Mu.CoreFn.Types
  ( Ann
  , Bind(..)
  , Binder(..)
  , CaseAlternative(..)
  , CoreFnType(..)
  , DataDecl
  , Expr(..)
  , Literal(..)
  , Module
  , ModuleName
  , Qualified(..)
  , SourceSpan
  , emptyAnn
  , emptySpan
  , typedAnn
  )
import Mu.FFI.Host as MuHost
import Mu.Host.Default.ToJson as FastToJson
import Octo.Compiler.CodecGen
  ( CodecState
  , TypeRegistry
  , buildCodecsModule
  , buildTypeRegistry
  , canonicalTypeKey
  , collectDirectTypeAdtsStrInto
  , emptyCodecState
  , genDecodeExpr
  , genEncodeExpr
  , isArrayBufferType
  , isBytesType
  , mkBytesTy
  , mkEffectTy
  , mkOnTy
  , mkReaderTy
  , mkWireVar
  , mkWriterTy
  , prettyType
  , validateWireType
  )
import Octo.Compiler.Host as OctoHost
import Octo.Compiler.PurlogAnalysis
  ( PolyTargetMap
  , analyzeSecurityAndPerfLint
  , computePolyCallerTargets
  , lintHintsForInspect
  )
import Octo.Compiler.Target
  ( Target(..)
  , canServePublicGateway
  , extractOnTypeWithServer
  , parseTarget
  , publicGatewayWhitelistLabel
  , targetFromCoreFnTypeWithServer
  , targetName
  , targetToCoreFnType
  , workerModuleName
  )

data Capture
  = WholeCapture
      { name :: String
      , ty :: CoreFnType
      }
  | FieldCapture
      { baseName :: String
      , fields :: Array String
      , paramName :: String
      , ty :: CoreFnType
      }

captureParamName :: Capture -> String
captureParamName = case _ of
  WholeCapture c -> c.name
  FieldCapture c -> c.paramName

captureDisplayName :: Capture -> String
captureDisplayName = case _ of
  WholeCapture c -> c.name
  FieldCapture c -> c.baseName <> "." <> intercalate "." c.fields

captureType :: Capture -> CoreFnType
captureType = case _ of
  WholeCapture c -> c.ty
  FieldCapture c -> c.ty

buildFieldCaptureExpr :: SourceSpan -> { baseName :: String, fields :: Array String, paramName :: String, ty :: CoreFnType } -> Expr
buildFieldCaptureExpr sp fc =
  let
    n = Array.length fc.fields
    baseVar = Var (annOf sp CFAny) (Qualified Nothing fc.baseName)
    go i acc = case Array.index fc.fields i of
      Nothing -> acc
      Just f ->
        let ty = if i == n - 1 then fc.ty else CFAny
        in go (i + 1) (Accessor (annOf sp ty) f acc)
  in
    go 0 baseVar

type LiftedEndpoint =
  { target :: Target
  , caller :: Target
  , opId :: Int
  , name :: String
  , isPublic :: Boolean
  , isInternal :: Boolean
  , isStream :: Boolean
  , isForget :: Boolean
  , site :: String
  , span :: SourceSpan
  , captures :: Array Capture
  , retTy :: CoreFnType
  , body :: Expr
  }

type BrowserPushEndpoint =
  { pushId :: Int
  , caller :: Target
  , site :: String
  , span :: SourceSpan
  , captures :: Array Capture
  , body :: Expr
  }

type CallEdge =
  { from :: Target
  , to :: Target
  }

type TargetSlice =
  { target :: Target
  , entryModule :: ModuleName
  , isOrchestrator :: Boolean
  , isPublicGateway :: Boolean
  , endpoints :: Array LiftedEndpoint
  , publicEndpoints :: Array LiftedEndpoint
  , modules :: Array Module
  , trimmedKeys :: Set String
  }

type SplitResult =
  { entryTarget :: Target
  , serverTarget :: Target
  , entryModule :: ModuleName
  , endpoints :: Array LiftedEndpoint
  , browserPushEndpoints :: Array BrowserPushEndpoint
  , edges :: Array CallEdge
  , startOrder :: Array Target
  , schemaHash :: String
  , slices :: Array TargetSlice
  , hints :: Array String
  , rewrittenModKeys :: Set String
  , trimmedModKeys :: Set String
  , octoModSigs :: Array OctoHost.OctoModSig
  }

type SplitState =
  { nextOpByTarget :: Map Target Int
  , nextPubOpByTarget :: Map Target Int
  , nextBrowserPushId :: Int
  , endpoints :: Array LiftedEndpoint
  , browserPushEndpoints :: Array BrowserPushEndpoint
  , channelTypeKeys :: Set String
  , edges :: Set (Tuple Target Target)
  , codecs :: CodecState
  , activeCallers :: Array Target
  }

emptyState :: SplitState
emptyState =
  { nextOpByTarget: Map.empty
  , nextPubOpByTarget: Map.empty
  , nextBrowserPushId: 1
  , endpoints: []
  , browserPushEndpoints: []
  , channelTypeKeys: Set.empty
  , edges: Set.empty
  , codecs: emptyCodecState
  , activeCallers: []
  }

annOf :: SourceSpan -> CoreFnType -> Ann
annOf sp ty = typedAnn sp ty Nothing

mkRuntimeVar :: SourceSpan -> String -> CoreFnType -> Expr
mkRuntimeVar sp name ty = Var (annOf sp ty) (Qualified (Just [ "Octo", "Runtime" ]) name)

mkResponderTy :: CoreFnType
mkResponderTy = CFAdt [ "Octo", "Runtime", "Responder" ] []

mkStreamSinkTy :: CoreFnType -> CoreFnType
mkStreamSinkTy a = CFAdt [ "Octo", "StreamSink" ] [ a ]

mkOctoVar :: SourceSpan -> String -> CoreFnType -> Expr
mkOctoVar sp name ty = Var (annOf sp ty) (Qualified (Just [ "Octo" ]) name)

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

mkBindOn :: SourceSpan -> Target -> CoreFnType -> CoreFnType -> Expr -> String -> Expr -> Expr
mkBindOn sp tgt tyA tyB ma binderName body =
  let
    tgtTy = targetToCoreFnType tgt
    onA = mkOnTy tgt tyA
    onB = mkOnTy tgt tyB
    contTy = CFFunc [ tyA ] onB
    polyTy = CFForAll [ "t", "a", "b" ]
      (CFFunc
        [ CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFTypeVar "a" ]
        , CFFunc [ CFTypeVar "a" ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFTypeVar "b" ])
        ]
        (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFTypeVar "b" ]))
    t1Ty = CFForAll [ "a", "b" ]
      (CFFunc
        [ CFAdt [ "Octo", "On" ] [ tgtTy, CFTypeVar "a" ]
        , CFFunc [ CFTypeVar "a" ] (CFAdt [ "Octo", "On" ] [ tgtTy, CFTypeVar "b" ])
        ]
        (CFAdt [ "Octo", "On" ] [ tgtTy, CFTypeVar "b" ]))
    t2Ty = CFForAll [ "b" ]
      (CFFunc
        [ onA
        , CFFunc [ tyA ] (CFAdt [ "Octo", "On" ] [ tgtTy, CFTypeVar "b" ])
        ]
        (CFAdt [ "Octo", "On" ] [ tgtTy, CFTypeVar "b" ]))
    instTy = CFFunc [ onA, contTy ] onB
    headExpr =
      TypeApp (annOf sp instTy)
        (TypeApp (annOf sp t2Ty)
          (TypeApp (annOf sp t1Ty) (mkOctoVar sp "bindOn" polyTy) tgtTy)
          tyA)
        tyB
  in
    App (annOf sp onB)
      (App (annOf sp (CFFunc [ contTy ] onB)) headExpr ma)
      (Abs (annOf sp contTy) binderName body)

mkLiftOnEffect :: SourceSpan -> Target -> CoreFnType -> Expr -> Expr
mkLiftOnEffect sp tgt tyA effExpr =
  let
    tgtTy = targetToCoreFnType tgt
    effA = mkEffectTy tyA
    onA = mkOnTy tgt tyA
    polyTy = CFForAll [ "t", "a" ]
      (CFFunc [ mkEffectTy (CFTypeVar "a") ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFTypeVar "a" ]))
    t1Ty = CFForAll [ "a" ]
      (CFFunc [ mkEffectTy (CFTypeVar "a") ] (CFAdt [ "Octo", "On" ] [ tgtTy, CFTypeVar "a" ]))
    instTy = CFFunc [ effA ] onA
    headExpr =
      TypeApp (annOf sp instTy)
        (TypeApp (annOf sp t1Ty) (mkOctoVar sp "liftEffectInternal" polyTy) tgtTy)
        tyA
  in
    App (annOf sp onA) headExpr effExpr

formatSite :: SourceSpan -> String
formatSite sp =
  let
    fileName = case Array.last (String.split (Pattern "/") sp.name) of
      Just f -> f
      Nothing -> sp.name
  in
    fileName <> ":" <> show sp.start.line

-- | Unwind `TypeApp` wrappers around an expression.
unwindTypeApps :: Expr -> { head :: Expr, typeArgs :: Array CoreFnType }
unwindTypeApps = go []
  where
  go acc = case _ of
    TypeApp _ inner ty -> go (Array.cons ty acc) inner
    other -> { head: other, typeArgs: acc }

-- | Check if an `App` expression is an `Octo.call` boundary crossing.
matchCallOn
  :: Target
  -> Target
  -> Ann
  -> Expr
  -> Expr
  -> Maybe { toTarget :: Target, fromTarget :: Target, retTy :: CoreFnType }
matchCallOn serverTarget currentTarget appAnn fnExpr bodyExpr =
  let
    fnInner = case fnExpr of
      App _ f _ -> f
      other -> other
    u = unwindTypeApps fnInner
  in case u.head of
    Var _ (Qualified (Just [ "Octo" ]) "call") ->
      let
        bodyOn = exprAnn bodyExpr >>= _.typ >>= extractOnTypeWithServer serverTarget
        appOn = appAnn.typ >>= extractOnTypeWithServer serverTarget
        mTo = case Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget of
          Just t -> Just t
          Nothing -> map _.target bodyOn
        fromT = case appOn of
          Just o -> o.target
          Nothing -> case Array.index u.typeArgs 1 >>= targetFromCoreFnTypeWithServer serverTarget of
            Just t -> t
            Nothing -> currentTarget
        mRet = case bodyOn of
          Just o -> Just o.resultType
          Nothing -> case appOn of
            Just o -> Just o.resultType
            Nothing -> Array.index u.typeArgs 2
      in case mTo, mRet of
        Just toT, Just retTy -> Just { toTarget: toT, fromTarget: fromT, retTy }
        _, _ -> Nothing
    _ -> Nothing

-- | Check if an `App` expression is an `Octo.callAndForget @To body` site.
matchCallAndForget
  :: Target
  -> Target
  -> Ann
  -> Expr
  -> Expr
  -> Maybe { toTarget :: Target, fromTarget :: Target }
matchCallAndForget serverTarget currentTarget appAnn fnExpr bodyExpr =
  let
    stripDicts e = case e of
      App _ f _ -> stripDicts f
      other -> other
    u = unwindTypeApps (stripDicts fnExpr)
  in case u.head of
    Var _ (Qualified (Just [ "Octo" ]) "callAndForget") ->
      let
        bodyOn = exprAnn bodyExpr >>= _.typ >>= extractOnTypeWithServer serverTarget
        appOn = appAnn.typ >>= extractOnTypeWithServer serverTarget
        mTo = case Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget of
          Just t -> Just t
          Nothing -> map _.target bodyOn
        fromT = case appOn of
          Just o -> o.target
          Nothing -> case Array.index u.typeArgs 1 >>= targetFromCoreFnTypeWithServer serverTarget of
            Just t -> t
            Nothing -> currentTarget
      in map (\toT -> { toTarget: toT, fromTarget: fromT }) mTo
    _ -> Nothing

-- | Check if an `App` expression is an `Octo.callAndForgetFor audience body` site.
matchCallAndForgetFor
  :: Target
  -> Target
  -> Ann
  -> Expr
  -> Expr
  -> Maybe { fromTarget :: Target, audienceExpr :: Expr }
matchCallAndForgetFor serverTarget currentTarget appAnn fnApp _ = case fnApp of
  App _ fnDict audienceExpr ->
    let
      fnHead = case fnDict of
        App _ f _ -> f
        other -> other
      u = unwindTypeApps fnHead
    in case u.head of
      Var _ (Qualified (Just [ "Octo" ]) "callAndForgetFor") ->
        let
          appOn = appAnn.typ >>= extractOnTypeWithServer serverTarget
          fromT = case appOn of
            Just o -> o.target
            Nothing -> case Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget of
              Just t -> t
              Nothing -> currentTarget
        in Just { fromTarget: fromT, audienceExpr }
      _ -> Nothing
  _ -> Nothing

extractChannelElemType :: CoreFnType -> Maybe CoreFnType
extractChannelElemType = case _ of
  CFAdt [ "Octo", "Channel" ] [ a ] -> Just a
  CFTypeApp (CFAdt [ "Octo", "Channel" ] []) [ a ] -> Just a
  _ -> Nothing

-- | Check if an `App` expression is an `Octo.push chan audience val` site.
matchChannelPush
  :: Target
  -> Target
  -> Ann
  -> Expr
  -> Expr
  -> Maybe { fromTarget :: Target, chanExpr :: Expr, audienceExpr :: Expr, valTy :: CoreFnType }
matchChannelPush serverTarget currentTarget appAnn fnApp valExpr = case fnApp of
  App _ (App _ fnDict chanExpr) audienceExpr ->
    let
      fnHead = case fnDict of
        App _ f _ -> f
        other -> other
      u = unwindTypeApps fnHead
    in case u.head of
      Var _ (Qualified (Just [ "Octo" ]) "push") ->
        let
          appOn = appAnn.typ >>= extractOnTypeWithServer serverTarget
          fromT = case appOn of
            Just o -> o.target
            Nothing -> case Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget of
              Just t -> t
              Nothing -> currentTarget
          mValTy = case Array.index u.typeArgs 1 of
            Just t -> Just t
            Nothing -> case exprAnn chanExpr >>= _.typ >>= extractChannelElemType of
              Just t -> Just t
              Nothing -> exprAnn valExpr >>= _.typ
        in map (\valTy -> { fromTarget: fromT, chanExpr, audienceExpr, valTy }) mValTy
      _ -> Nothing
  _ -> Nothing

-- | Check if an `App` expression is an `Octo.subscribe chan handler` site.
matchChannelSubscribe
  :: Expr
  -> Expr
  -> Maybe { chanExpr :: Expr, valTy :: CoreFnType }
matchChannelSubscribe fnApp handlerExpr = case fnApp of
  App _ fnHead chanExpr ->
    let
      u = unwindTypeApps fnHead
    in case u.head of
      Var _ (Qualified (Just [ "Octo" ]) "subscribe") ->
        let
          mValTy = case Array.index u.typeArgs 0 of
            Just t -> Just t
            Nothing -> case exprAnn chanExpr >>= _.typ >>= extractChannelElemType of
              Just t -> Just t
              Nothing -> case exprAnn handlerExpr >>= _.typ of
                Just (CFFunc [ a ] _) -> Just a
                _ -> Nothing
        in map (\valTy -> { chanExpr, valTy }) mValTy
      _ -> Nothing
  _ -> Nothing

-- | Check if an `App` expression is an `Octo.callStream @To producer consumer` site.
matchCallStreamOn
  :: Target
  -> Target
  -> Ann
  -> Expr
  -> Expr
  -> Maybe { toTarget :: Target, fromTarget :: Target, chunkTy :: CoreFnType, producerExpr :: Expr, consumerExpr :: Expr }
matchCallStreamOn serverTarget currentTarget appAnn fnApp consumerExpr = case fnApp of
  App _ fnExpr0 producerExpr ->
    let
      fnExpr = case fnExpr0 of
        App _ f _ -> f
        other -> other
      u = unwindTypeApps fnExpr
    in case u.head of
      Var _ (Qualified (Just [ "Octo" ]) "callStream") ->
        let
          appOn = appAnn.typ >>= extractOnTypeWithServer serverTarget
          fromT = case appOn of
            Just o -> o.target
            Nothing -> case Array.index u.typeArgs 1 >>= targetFromCoreFnTypeWithServer serverTarget of
              Just t -> t
              Nothing -> currentTarget
          prodTarget = case exprAnn producerExpr >>= _.typ of
            Just (CFFunc _ ret) -> map _.target (extractOnTypeWithServer serverTarget ret)
            _ -> Nothing
          mTo = case Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget of
            Just t -> Just t
            Nothing -> prodTarget
          mChunk = case Array.index u.typeArgs 2 of
            Just t -> Just t
            Nothing -> case exprAnn consumerExpr >>= _.typ of
              Just (CFFunc [ cty ] _) -> Just cty
              _ -> Nothing
        in case mTo, mChunk of
          Just toT, Just chunkTy ->
            Just { toTarget: toT, fromTarget: fromT, chunkTy, producerExpr, consumerExpr }
          _, _ -> Nothing
      _ -> Nothing
  _ -> Nothing

-- | Check if an `App` expression is an `Octo.Aff.callAff @To body` site inside `Aff` / `MonadAff m`.
matchCallOnAff
  :: Target
  -> Target
  -> Ann
  -> Expr
  -> Expr
  -> Maybe { toTarget :: Target, fromTarget :: Target, mTy :: CoreFnType, retTy :: CoreFnType, dictExpr :: Expr }
matchCallOnAff serverTarget currentTarget appAnn fnApp bodyExpr = case fnApp of
  App _ fnExpr dictExpr ->
    let
      u = unwindTypeApps fnExpr
    in case u.head of
      Var _ (Qualified (Just [ "Octo", "Aff" ]) "callAff") ->
        let
          bodyOn = exprAnn bodyExpr >>= _.typ >>= extractOnTypeWithServer serverTarget
          mTo = case Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget of
            Just t -> Just t
            Nothing -> map _.target bodyOn
          mRet = case bodyOn of
            Just o -> Just o.resultType
            Nothing -> Array.index u.typeArgs 2
          mMonad = case Array.index u.typeArgs 1 of
            Just mt -> Just mt
            Nothing -> case appAnn.typ of
              Just (CFAdt fqn _) -> Just (CFAdt fqn [])
              Just (CFTypeApp c _) -> Just c
              _ -> Nothing
        in case mTo, mRet, mMonad of
          Just toT, Just retTy, Just mTy ->
            Just { toTarget: toT, fromTarget: currentTarget, mTy, retTy, dictExpr }
          _, _, _ -> Nothing
      _ -> Nothing
  _ -> Nothing

exprAnn :: Expr -> Maybe Ann
exprAnn = case _ of
  Var a _ -> Just a
  Literal a _ -> Just a
  Constructor a _ _ _ -> Just a
  Accessor a _ _ -> Just a
  ObjectUpdate a _ _ _ -> Just a
  Abs a _ _ -> Just a
  App a _ _ -> Just a
  TypeApp a _ _ -> Just a
  Case a _ _ -> Just a
  Let a _ _ -> Just a

-- | Detect the target of a top-level declaration from its type signature if it returns `On T a`.
inferDeclTarget :: Target -> Target -> Ann -> Expr -> Target
inferDeclTarget serverTarget fallback ann expr =
  let
    fromTy = ann.typ >>= extractReturnOnTarget serverTarget
    fromExprTy = exprAnn expr >>= _.typ >>= extractReturnOnTarget serverTarget
  in case fromTy of
    Just t -> t
    Nothing -> case fromExprTy of
      Just t -> t
      Nothing -> fallback

extractReturnOnTarget :: Target -> CoreFnType -> Maybe Target
extractReturnOnTarget serverTarget = case _ of
  CFForAll _ inner -> extractReturnOnTarget serverTarget inner
  CFConstrainedType _ inner -> extractReturnOnTarget serverTarget inner
  CFFunc _ ret -> extractReturnOnTarget serverTarget ret
  other -> map _.target (extractOnTypeWithServer serverTarget other)

-- | Free-variable & deep field-projection narrowing analysis (> level 1, e.g. `cfg.db.host`).
type VarUsage =
  { bare :: Boolean
  , varTy :: Maybe CoreFnType
  , fieldPaths :: Map (Array String) CoreFnType
  }

unwindAccessorChain :: Expr -> Maybe { baseName :: String, baseTy :: Maybe CoreFnType, fields :: Array String, leafTy :: Maybe CoreFnType }
unwindAccessorChain = case _ of
  Accessor leafAnn leafField inner ->
    go inner [ leafField ] leafAnn.typ
  _ -> Nothing
  where
  go e acc leafTy = case e of
    Var varAnn (Qualified Nothing name) ->
      Just { baseName: name, baseTy: varAnn.typ, fields: acc, leafTy }
    Accessor _ f inner ->
      go inner (Array.cons f acc) leafTy
    _ -> Nothing

isStrictPrefixPath :: Array String -> Array String -> Boolean
isStrictPrefixPath shorter longer =
  Array.length shorter < Array.length longer
    && Array.take (Array.length shorter) longer == shorter

pruneSubsumedPaths :: Array (Tuple (Array String) CoreFnType) -> Array (Tuple (Array String) CoreFnType)
pruneSubsumedPaths paths =
  Array.filter (\(Tuple p _) -> not (Array.any (\(Tuple q _) -> isStrictPrefixPath q p) paths)) paths

analyzeCaptures :: Map String CoreFnType -> Expr -> Array Capture
analyzeCaptures scope expr =
  let
    usages :: Map String VarUsage
    usages = goExpr Set.empty Map.empty expr

    toCaptures :: Tuple String VarUsage -> Array Capture
    toCaptures (Tuple name u) =
      if u.bare || Map.isEmpty u.fieldPaths then
        let
          ty = case u.varTy of
            Just t -> t
            Nothing -> case Map.lookup name scope of
              Just t -> t
              Nothing -> CFAny
        in
          [ WholeCapture { name, ty } ]
      else
        let
          minimalPaths = pruneSubsumedPaths (Array.sortWith (\(Tuple p _) -> p) (Map.toUnfoldable u.fieldPaths))
        in
          Array.mapWithIndex
            (\idx (Tuple fields fty) ->
              FieldCapture
                { baseName: name
                , fields
                , paramName: "__octo_cap_" <> name <> "_" <> show idx <> "_" <> intercalate "_" fields
                , ty: fty
                }
            )
            minimalPaths
  in
    Array.concatMap toCaptures (Array.sortWith (\(Tuple k _) -> k) (Map.toUnfoldable usages))
  where
  addBare :: String -> Maybe CoreFnType -> Map String VarUsage -> Map String VarUsage
  addBare name mTy acc =
    case Map.lookup name acc of
      Nothing -> Map.insert name { bare: true, varTy: mTy, fieldPaths: Map.empty } acc
      Just u ->
        let ty' = case u.varTy of
              Just _ -> u.varTy
              Nothing -> mTy
        in Map.insert name (u { bare = true, varTy = ty' }) acc

  addFieldPath :: String -> Array String -> CoreFnType -> Map String VarUsage -> Map String VarUsage
  addFieldPath name path fty acc =
    case Map.lookup name acc of
      Nothing -> Map.insert name { bare: false, varTy: Nothing, fieldPaths: Map.singleton path fty } acc
      Just u -> Map.insert name (u { fieldPaths = Map.insert path fty u.fieldPaths }) acc

  goExpr :: Set String -> Map String VarUsage -> Expr -> Map String VarUsage
  goExpr bound acc = case _ of
    Var ann (Qualified Nothing name) ->
      if Set.member name bound then acc
      else addBare name ann.typ acc
    Var _ (Qualified (Just _) _) -> acc
    Constructor _ _ _ _ -> acc
    Literal _ lit -> case lit of
      ArrayLiteral xs -> foldl (goExpr bound) acc xs
      ObjectLiteral fs -> foldl (\a (Tuple _ e) -> goExpr bound a e) acc fs
      _ -> acc
    e@(Accessor _ _ inner) ->
      case unwindAccessorChain e of
        Just ch ->
          if Set.member ch.baseName bound then acc
          else case ch.leafTy of
            Just fty -> addFieldPath ch.baseName ch.fields fty acc
            Nothing -> addBare ch.baseName ch.baseTy acc
        Nothing -> goExpr bound acc inner
    ObjectUpdate _ base _ updates ->
      let a1 = goExpr bound acc base
      in foldl (\a (Tuple _ e) -> goExpr bound a e) a1 updates
    Abs _ param body -> goExpr (Set.insert param bound) acc body
    App _ f x -> goExpr bound (goExpr bound acc f) x
    TypeApp _ e _ -> goExpr bound acc e
    Case _ scrutinees alts ->
      let a1 = foldl (goExpr bound) acc scrutinees
      in foldl (goAlt bound) a1 alts
    Let _ binds body ->
      let
        Tuple bound' a1 = foldl goBind (Tuple bound acc) binds
      in
        goExpr bound' a1 body

  goBind :: Tuple (Set String) (Map String VarUsage) -> Bind -> Tuple (Set String) (Map String VarUsage)
  goBind (Tuple bound acc) = case _ of
    NonRec _ ident expr' ->
      Tuple (Set.insert ident bound) (goExpr bound acc expr')
    Rec group ->
      let
        bound' = foldl (\b g -> Set.insert g.ident b) bound group
        acc' = foldl (\a g -> goExpr bound' a g.expr) acc group
      in
        Tuple bound' acc'

  goAlt :: Set String -> Map String VarUsage -> CaseAlternative -> Map String VarUsage
  goAlt bound acc (CaseAlternative binders result) =
    let
      bound' = foldl collectBinderNames bound binders
    in case result of
      Right body -> goExpr bound' acc body
      Left guards ->
        foldl (\a (Tuple g e) -> goExpr bound' (goExpr bound' a g) e) acc guards

collectBinderNames :: Set String -> Binder -> Set String
collectBinderNames acc = case _ of
  NullBinder _ -> acc
  VarBinder _ name -> Set.insert name acc
  NamedBinder _ name inner -> collectBinderNames (Set.insert name acc) inner
  LiteralBinder _ lit -> case lit of
    ArrayLiteral bs -> foldl collectBinderNames acc bs
    ObjectLiteral fs -> foldl (\a (Tuple _ b) -> collectBinderNames a b) acc fs
    _ -> acc
  ConstructorBinder _ _ _ bs -> foldl collectBinderNames acc bs

collectBinderTypes :: Map String CoreFnType -> Binder -> Map String CoreFnType
collectBinderTypes acc = case _ of
  NullBinder _ -> acc
  VarBinder ann name -> case ann.typ of
    Just ty -> Map.insert name ty acc
    Nothing -> acc
  NamedBinder ann name inner ->
    let a1 = case ann.typ of
          Just ty -> Map.insert name ty acc
          Nothing -> acc
    in collectBinderTypes a1 inner
  LiteralBinder _ lit -> case lit of
    ArrayLiteral bs -> foldl collectBinderTypes acc bs
    ObjectLiteral fs -> foldl (\a (Tuple _ b) -> collectBinderTypes a b) acc fs
    _ -> acc
  ConstructorBinder _ _ _ bs -> foldl collectBinderTypes acc bs

-- | Rewrite narrowed field projections (`invoice.country`, `cfg.db.host`) inside a lifted
-- | endpoint body into references to the synthetic capture parameter (`__octo_cap_cfg_db_host`),
-- | preserving remaining tail projections when a shorter prefix was captured (`cfg.db`).
rewriteFieldCaptures :: Array Capture -> Expr -> Expr
rewriteFieldCaptures captures expr =
  if Map.isEmpty fieldMap then expr
  else go Set.empty expr
  where
  fieldMap :: Map (Tuple String (Array String)) { paramName :: String, ty :: CoreFnType }
  fieldMap = foldl
    (\m c -> case c of
      FieldCapture fc -> Map.insert (Tuple fc.baseName fc.fields) { paramName: fc.paramName, ty: fc.ty } m
      WholeCapture _ -> m
    )
    Map.empty
    captures

  findCapturedPrefix :: String -> Array String -> Maybe { info :: { paramName :: String, ty :: CoreFnType }, rest :: Array String }
  findCapturedPrefix baseName path = tryLen 1 (Array.length path)
    where
    tryLen k maxK
      | k > maxK = Nothing
      | otherwise =
          let pfx = Array.take k path
          in case Map.lookup (Tuple baseName pfx) fieldMap of
            Just info -> Just { info, rest: Array.drop k path }
            Nothing -> tryLen (k + 1) maxK

  wrapRemainingAccessors :: SourceSpan -> Maybe CoreFnType -> Expr -> Array String -> Expr
  wrapRemainingAccessors sp leafTy baseExpr rest = goRest 0 baseExpr
    where
    n = Array.length rest
    goRest i acc = case Array.index rest i of
      Nothing -> acc
      Just f ->
        let ty = if i == n - 1 then fromMaybe CFAny leafTy else CFAny
        in goRest (i + 1) (Accessor (typedAnn sp ty Nothing) f acc)

  go :: Set String -> Expr -> Expr
  go shadowed = case _ of
    e@(Accessor accAnn field inner) ->
      case unwindAccessorChain e of
        Just ch | not (Set.member ch.baseName shadowed) ->
          case findCapturedPrefix ch.baseName ch.fields of
            Just hit ->
              let capVar = Var (typedAnn accAnn.sourceSpan hit.info.ty Nothing) (Qualified Nothing hit.info.paramName)
              in wrapRemainingAccessors accAnn.sourceSpan ch.leafTy capVar hit.rest
            Nothing -> Accessor accAnn field (go shadowed inner)
        _ -> Accessor accAnn field (go shadowed inner)
    Literal a lit -> Literal a case lit of
      ArrayLiteral xs -> ArrayLiteral (map (go shadowed) xs)
      ObjectLiteral fs -> ObjectLiteral (map (\(Tuple k e) -> Tuple k (go shadowed e)) fs)
      other -> other
    ObjectUpdate a base copy updates ->
      ObjectUpdate a (go shadowed base) copy (map (\(Tuple k e) -> Tuple k (go shadowed e)) updates)
    Abs a param body -> Abs a param (go (Set.insert param shadowed) body)
    App a f x -> App a (go shadowed f) (go shadowed x)
    TypeApp a e t -> TypeApp a (go shadowed e) t
    Case a scrs alts ->
      Case a (map (go shadowed) scrs) (map (goAlt shadowed) alts)
    Let a binds body ->
      let
        Tuple sh' binds' = foldl goBind (Tuple shadowed []) binds
      in
        Let a binds' (go sh' body)
    other -> other

  goBind :: Tuple (Set String) (Array Bind) -> Bind -> Tuple (Set String) (Array Bind)
  goBind (Tuple sh acc) = case _ of
    NonRec a ident e ->
      Tuple (Set.insert ident sh) (Array.snoc acc (NonRec a ident (go sh e)))
    Rec grp ->
      let sh' = foldl (\s g -> Set.insert g.ident s) sh grp
      in Tuple sh' (Array.snoc acc (Rec (map (\g -> g { expr = go sh' g.expr }) grp)))

  goAlt :: Set String -> CaseAlternative -> CaseAlternative
  goAlt sh (CaseAlternative bs res) =
    let sh' = foldl collectBinderNames sh bs
    in CaseAlternative bs case res of
      Right e -> Right (go sh' e)
      Left gs -> Left (map (\(Tuple g e) -> Tuple (go sh' g) (go sh' e)) gs)

-- | Build the client-side `Octo.invokeRpc` expression replacing `call @To body`.
buildClientRpcExpr
  :: TypeRegistry
  -> SourceSpan
  -> Target
  -> Target
  -> Int
  -> String
  -> Array Capture
  -> CoreFnType
  -> CodecState
  -> Either String (Tuple Expr CodecState)
buildClientRpcExpr reg sp fromTarget toTarget opId site captures retTy cs0 = do
  let wName = "__octo_req_w"
  let rName = "__octo_res_r"
  let resBytesName = "__octo_res_bytes"
  let wVar = Var (annOf sp mkWriterTy) (Qualified Nothing wName)
  let rVar = Var (annOf sp mkReaderTy) (Qualified Nothing rName)
  let resBytesVar = Var (annOf sp mkBytesTy) (Qualified Nothing resBytesName)

  Tuple capEncodes cs1 <- traverseStateEither
    (\cap cs ->
      let
        valExpr = case cap of
          WholeCapture c -> Var (annOf sp c.ty) (Qualified Nothing c.name)
          FieldCapture fc -> buildFieldCaptureExpr sp fc
      in
        genEncodeExpr reg sp (captureType cap) wVar valExpr cs
    )
    captures
    cs0

  let finishCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "finishWriter" (CFFunc [ mkWriterTy ] (mkEffectTy mkBytesTy))) wVar
  let writeAndFinish = foldrSeqToFinish sp capEncodes finishCall
  let newWriterExpr = mkRuntimeVar sp "newWriter" (mkEffectTy mkWriterTy)
  let encodeReqExpr = mkBindEff sp mkWriterTy mkBytesTy newWriterExpr wName writeAndFinish

  Tuple decodeBody cs2 <- genDecodeExpr reg sp retTy rVar cs1
  let newReaderCall = App (annOf sp (mkEffectTy mkReaderTy)) (mkRuntimeVar sp "newReader" (CFFunc [ mkBytesTy ] (mkEffectTy mkReaderTy))) resBytesVar
  let decodeResExpr = Abs (annOf sp (CFFunc [ mkBytesTy ] (mkEffectTy retTy))) resBytesName
        (mkBindEff sp mkReaderTy retTy newReaderCall rName decodeBody)

  let fromTy = targetToCoreFnType fromTarget
  let onRetTy = mkOnTy fromTarget retTy
  let encReqTy = mkEffectTy mkBytesTy
  let decResTy = CFFunc [ mkBytesTy ] (mkEffectTy retTy)
  let invokePolyTy = CFForAll [ "t", "a" ]
        (CFFunc
          [ CFString, CFInt, CFString, encReqTy, CFFunc [ mkBytesTy ] (mkEffectTy (CFTypeVar "a")) ]
          (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFTypeVar "a" ]))
  let invokeT1Ty = CFForAll [ "a" ]
        (CFFunc
          [ CFString, CFInt, CFString, encReqTy, CFFunc [ mkBytesTy ] (mkEffectTy (CFTypeVar "a")) ]
          (CFAdt [ "Octo", "On" ] [ fromTy, CFTypeVar "a" ]))
  let invokeInstTy = CFFunc [ CFString, CFInt, CFString, encReqTy, decResTy ] onRetTy

  let head0 = TypeApp (annOf sp invokeInstTy)
        (TypeApp (annOf sp invokeT1Ty) (mkOctoVar sp "invokeRpc" invokePolyTy) fromTy)
        retTy
  let a1 = App (annOf sp (CFFunc [ CFInt, CFString, encReqTy, decResTy ] onRetTy)) head0 (Literal (annOf sp CFString) (StringLiteral (targetName toTarget)))
  let a2 = App (annOf sp (CFFunc [ CFString, encReqTy, decResTy ] onRetTy)) a1 (Literal (annOf sp CFInt) (IntLiteral opId))
  let a3 = App (annOf sp (CFFunc [ encReqTy, decResTy ] onRetTy)) a2 (Literal (annOf sp CFString) (StringLiteral site))
  let a4 = App (annOf sp (CFFunc [ decResTy ] onRetTy)) a3 encodeReqExpr
  Right (Tuple (App (annOf sp onRetTy) a4 decodeResExpr) cs2)

-- | Build the client-side `Octo.invokeStreamRpc` expression replacing `callStream @To producer consumer`.
buildClientStreamRpcExpr
  :: TypeRegistry
  -> SourceSpan
  -> Target
  -> Target
  -> Int
  -> String
  -> Array Capture
  -> CoreFnType
  -> Expr
  -> CodecState
  -> Either String (Tuple Expr CodecState)
buildClientStreamRpcExpr reg sp fromTarget toTarget opId site captures chunkTy consumerExpr cs0 = do
  let wName = "__octo_sreq_w"
  let rName = "__octo_sch_r"
  let chunkBytesName = "__octo_sch_bytes"
  let wVar = Var (annOf sp mkWriterTy) (Qualified Nothing wName)
  let rVar = Var (annOf sp mkReaderTy) (Qualified Nothing rName)
  let chunkBytesVar = Var (annOf sp mkBytesTy) (Qualified Nothing chunkBytesName)

  Tuple capEncodes cs1 <- traverseStateEither
    (\cap cs ->
      let
        valExpr = case cap of
          WholeCapture c -> Var (annOf sp c.ty) (Qualified Nothing c.name)
          FieldCapture fc -> buildFieldCaptureExpr sp fc
      in
        genEncodeExpr reg sp (captureType cap) wVar valExpr cs
    )
    captures
    cs0

  let finishCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "finishWriter" (CFFunc [ mkWriterTy ] (mkEffectTy mkBytesTy))) wVar
  let writeAndFinish = foldrSeqToFinish sp capEncodes finishCall
  let newWriterExpr = mkRuntimeVar sp "newWriter" (mkEffectTy mkWriterTy)
  let encodeReqExpr = mkBindEff sp mkWriterTy mkBytesTy newWriterExpr wName writeAndFinish

  Tuple decodeBody cs2 <- genDecodeExpr reg sp chunkTy rVar cs1
  let newReaderCall = App (annOf sp (mkEffectTy mkReaderTy)) (mkRuntimeVar sp "newReader" (CFFunc [ mkBytesTy ] (mkEffectTy mkReaderTy))) chunkBytesVar
  let decodeChunkExpr = Abs (annOf sp (CFFunc [ mkBytesTy ] (mkEffectTy chunkTy))) chunkBytesName
        (mkBindEff sp mkReaderTy chunkTy newReaderCall rName decodeBody)

  let fromTy = targetToCoreFnType fromTarget
  let onUnitTy = mkOnTy fromTarget CFUnit
  let encReqTy = mkEffectTy mkBytesTy
  let decChunkTy = CFFunc [ mkBytesTy ] (mkEffectTy chunkTy)
  let consumerTy = CFFunc [ chunkTy ] onUnitTy
  let invokePolyTy = CFForAll [ "t", "a" ]
        (CFFunc
          [ CFString, CFInt, CFString, encReqTy, CFFunc [ mkBytesTy ] (mkEffectTy (CFTypeVar "a")), CFFunc [ CFTypeVar "a" ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]) ]
          (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]))
  let invokeT1Ty = CFForAll [ "a" ]
        (CFFunc
          [ CFString, CFInt, CFString, encReqTy, CFFunc [ mkBytesTy ] (mkEffectTy (CFTypeVar "a")), CFFunc [ CFTypeVar "a" ] (CFAdt [ "Octo", "On" ] [ fromTy, CFUnit ]) ]
          (CFAdt [ "Octo", "On" ] [ fromTy, CFUnit ]))
  let invokeInstTy = CFFunc [ CFString, CFInt, CFString, encReqTy, decChunkTy, consumerTy ] onUnitTy

  let head0 = TypeApp (annOf sp invokeInstTy)
        (TypeApp (annOf sp invokeT1Ty) (mkOctoVar sp "invokeStreamRpc" invokePolyTy) fromTy)
        chunkTy
  let a1 = App (annOf sp (CFFunc [ CFInt, CFString, encReqTy, decChunkTy, consumerTy ] onUnitTy)) head0 (Literal (annOf sp CFString) (StringLiteral (targetName toTarget)))
  let a2 = App (annOf sp (CFFunc [ CFString, encReqTy, decChunkTy, consumerTy ] onUnitTy)) a1 (Literal (annOf sp CFInt) (IntLiteral opId))
  let a3 = App (annOf sp (CFFunc [ encReqTy, decChunkTy, consumerTy ] onUnitTy)) a2 (Literal (annOf sp CFString) (StringLiteral site))
  let a4 = App (annOf sp (CFFunc [ decChunkTy, consumerTy ] onUnitTy)) a3 encodeReqExpr
  let a5 = App (annOf sp (CFFunc [ consumerTy ] onUnitTy)) a4 decodeChunkExpr
  Right (Tuple (App (annOf sp onUnitTy) a5 consumerExpr) cs2)

-- | Build the client-side `Octo.Aff.invokeRpcAff` expression replacing `callAff @To body`.
buildClientRpcAffExpr
  :: TypeRegistry
  -> SourceSpan
  -> Target
  -> Target
  -> CoreFnType
  -> Expr
  -> Int
  -> String
  -> Array Capture
  -> CoreFnType
  -> CodecState
  -> Either String (Tuple Expr CodecState)
buildClientRpcAffExpr reg sp fromTarget toTarget mTy dictExpr opId site captures retTy cs0 = do
  let wName = "__octo_areq_w"
  let rName = "__octo_ares_r"
  let resBytesName = "__octo_ares_bytes"
  let wVar = Var (annOf sp mkWriterTy) (Qualified Nothing wName)
  let rVar = Var (annOf sp mkReaderTy) (Qualified Nothing rName)
  let resBytesVar = Var (annOf sp mkBytesTy) (Qualified Nothing resBytesName)

  Tuple capEncodes cs1 <- traverseStateEither
    (\cap cs ->
      let
        valExpr = case cap of
          WholeCapture c -> Var (annOf sp c.ty) (Qualified Nothing c.name)
          FieldCapture fc -> buildFieldCaptureExpr sp fc
      in
        genEncodeExpr reg sp (captureType cap) wVar valExpr cs
    )
    captures
    cs0

  let finishCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "finishWriter" (CFFunc [ mkWriterTy ] (mkEffectTy mkBytesTy))) wVar
  let writeAndFinish = foldrSeqToFinish sp capEncodes finishCall
  let newWriterExpr = mkRuntimeVar sp "newWriter" (mkEffectTy mkWriterTy)
  let encodeReqExpr = mkBindEff sp mkWriterTy mkBytesTy newWriterExpr wName writeAndFinish

  Tuple decodeBody cs2 <- genDecodeExpr reg sp retTy rVar cs1
  let newReaderCall = App (annOf sp (mkEffectTy mkReaderTy)) (mkRuntimeVar sp "newReader" (CFFunc [ mkBytesTy ] (mkEffectTy mkReaderTy))) resBytesVar
  let decodeResExpr = Abs (annOf sp (CFFunc [ mkBytesTy ] (mkEffectTy retTy))) resBytesName
        (mkBindEff sp mkReaderTy retTy newReaderCall rName decodeBody)

  let fromTy = targetToCoreFnType fromTarget
  let mRetTy = case mTy of
        CFAdt fqn args -> CFAdt fqn (Array.snoc args retTy)
        other -> CFTypeApp other [ retTy ]
  let encReqTy = mkEffectTy mkBytesTy
  let decResTy = CFFunc [ mkBytesTy ] (mkEffectTy retTy)
  let dictTy = case exprAnn dictExpr >>= _.typ of
        Just t -> t
        Nothing -> CFAny
  let invokeVar = Var (annOf sp CFAny) (Qualified (Just [ "Octo", "Aff" ]) "invokeRpcAff")
  let head0 = TypeApp (annOf sp CFAny)
        (TypeApp (annOf sp CFAny)
          (TypeApp (annOf sp CFAny) invokeVar mTy)
          fromTy)
        retTy
  let a0 = App (annOf sp (CFFunc [ CFString, CFInt, CFString, encReqTy, decResTy ] mRetTy)) head0 dictExpr
  let a1 = App (annOf sp (CFFunc [ CFInt, CFString, encReqTy, decResTy ] mRetTy)) a0 (Literal (annOf sp CFString) (StringLiteral (targetName toTarget)))
  let a2 = App (annOf sp (CFFunc [ CFString, encReqTy, decResTy ] mRetTy)) a1 (Literal (annOf sp CFInt) (IntLiteral opId))
  let a3 = App (annOf sp (CFFunc [ encReqTy, decResTy ] mRetTy)) a2 (Literal (annOf sp CFString) (StringLiteral site))
  let a4 = App (annOf sp (CFFunc [ decResTy ] mRetTy)) a3 encodeReqExpr
  Right (Tuple (App (annOf sp mRetTy) a4 decodeResExpr) cs2)

foldrSeqToFinish :: SourceSpan -> Array Expr -> Expr -> Expr
foldrSeqToFinish sp writes finishExpr = go (Array.length writes - 1) finishExpr
  where
  go i acc
    | i < 0 = acc
    | otherwise = case Array.index writes i of
        Nothing -> acc
        Just wExpr ->
          let acc' = mkBindEff sp CFUnit mkBytesTy wExpr "__octo_u" acc
          in go (i - 1) acc'

-- | Build the client-side `Octo.invokeForgetRpc` expression replacing `callAndForget @To body`.
buildClientForgetRpcExpr
  :: TypeRegistry
  -> SourceSpan
  -> Target
  -> Target
  -> Int
  -> String
  -> Array Capture
  -> CodecState
  -> Either String (Tuple Expr CodecState)
buildClientForgetRpcExpr reg sp fromTarget toTarget opId site captures cs0 = do
  let wName = "__octo_fw"
  let wVar = Var (annOf sp mkWriterTy) (Qualified Nothing wName)
  Tuple writeStmts cs1 <- traverseStateEither
    (\cap cs ->
      let capExpr = case cap of
            WholeCapture c -> Var (annOf sp c.ty) (Qualified Nothing c.name)
            FieldCapture fc -> buildFieldCaptureExpr sp fc
      in genEncodeExpr reg sp (captureType cap) wVar capExpr cs
    )
    captures
    cs0
  let finishCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "finishWriter" (CFFunc [ mkWriterTy ] (mkEffectTy mkBytesTy))) wVar
  let writeAndFinish = foldrSeqToFinish sp writeStmts finishCall
  let newWriterExpr = mkRuntimeVar sp "newWriter" (mkEffectTy mkWriterTy)
  let encodeReqExpr = mkBindEff sp mkWriterTy mkBytesTy newWriterExpr wName writeAndFinish

  let fromTy = targetToCoreFnType fromTarget
  let onUnitTy = mkOnTy fromTarget CFUnit
  let encReqTy = mkEffectTy mkBytesTy
  let invokePolyTy = CFForAll [ "t" ]
        (CFFunc [ CFString, CFInt, CFString, encReqTy ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]))
  let invokeInstTy = CFFunc [ CFString, CFInt, CFString, encReqTy ] onUnitTy
  let head0 = TypeApp (annOf sp invokeInstTy) (mkOctoVar sp "invokeForgetRpc" invokePolyTy) fromTy
  let a1 = App (annOf sp (CFFunc [ CFInt, CFString, encReqTy ] onUnitTy)) head0 (Literal (annOf sp CFString) (StringLiteral (targetName toTarget)))
  let a2 = App (annOf sp (CFFunc [ CFString, encReqTy ] onUnitTy)) a1 (Literal (annOf sp CFInt) (IntLiteral opId))
  let a3 = App (annOf sp (CFFunc [ encReqTy ] onUnitTy)) a2 (Literal (annOf sp CFString) (StringLiteral site))
  Right (Tuple (App (annOf sp onUnitTy) a3 encodeReqExpr) cs1)

-- | Build `Octo.invokeBrowserPush audience pushId encodeReq` replacing `callAndForgetFor audience body`.
buildBrowserPushExpr
  :: TypeRegistry
  -> SourceSpan
  -> Target
  -> Expr
  -> Int
  -> Array Capture
  -> CodecState
  -> Either String (Tuple Expr CodecState)
buildBrowserPushExpr reg sp fromTarget audienceExpr pushId captures cs0 = do
  let wName = "__octo_bpw"
  let wVar = Var (annOf sp mkWriterTy) (Qualified Nothing wName)
  Tuple writeStmts cs1 <- traverseStateEither
    (\cap cs ->
      let capExpr = case cap of
            WholeCapture c -> Var (annOf sp c.ty) (Qualified Nothing c.name)
            FieldCapture fc -> buildFieldCaptureExpr sp fc
      in genEncodeExpr reg sp (captureType cap) wVar capExpr cs
    )
    captures
    cs0
  let finishCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "finishWriter" (CFFunc [ mkWriterTy ] (mkEffectTy mkBytesTy))) wVar
  let writeAndFinish = foldrSeqToFinish sp writeStmts finishCall
  let newWriterExpr = mkRuntimeVar sp "newWriter" (mkEffectTy mkWriterTy)
  let encodeReqExpr = mkBindEff sp mkWriterTy mkBytesTy newWriterExpr wName writeAndFinish

  let audTy = CFAdt [ "Octo", "Audience" ] []
  let fromTy = targetToCoreFnType fromTarget
  let onUnitTy = mkOnTy fromTarget CFUnit
  let encReqTy = mkEffectTy mkBytesTy
  let invokePolyTy = CFForAll [ "t" ]
        (CFFunc [ audTy, CFInt, encReqTy ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]))
  let invokeInstTy = CFFunc [ audTy, CFInt, encReqTy ] onUnitTy
  let head0 = TypeApp (annOf sp invokeInstTy) (mkOctoVar sp "invokeBrowserPush" invokePolyTy) fromTy
  let a1 = App (annOf sp (CFFunc [ CFInt, encReqTy ] onUnitTy)) head0 audienceExpr
  let a2 = App (annOf sp (CFFunc [ encReqTy ] onUnitTy)) a1 (Literal (annOf sp CFInt) (IntLiteral pushId))
  Right (Tuple (App (annOf sp onUnitTy) a2 encodeReqExpr) cs1)

-- | Build `Octo.invokeChannelPush (Octo.channelName chan) audience encodeVal` replacing `push chan audience val`.
buildChannelPushExpr
  :: TypeRegistry
  -> SourceSpan
  -> Target
  -> Expr
  -> Expr
  -> Expr
  -> CoreFnType
  -> CodecState
  -> Either String (Tuple Expr CodecState)
buildChannelPushExpr reg sp fromTarget chanExpr audienceExpr valExpr valTy cs0 = do
  let wName = "__octo_cpw"
  let wVar = Var (annOf sp mkWriterTy) (Qualified Nothing wName)
  Tuple encVal cs1 <- genEncodeExpr reg sp valTy wVar valExpr cs0
  let finishCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "finishWriter" (CFFunc [ mkWriterTy ] (mkEffectTy mkBytesTy))) wVar
  let writeAndFinish = mkBindEff sp CFUnit mkBytesTy encVal "__octo_u" finishCall
  let newWriterExpr = mkRuntimeVar sp "newWriter" (mkEffectTy mkWriterTy)
  let encodeValExpr = mkBindEff sp mkWriterTy mkBytesTy newWriterExpr wName writeAndFinish

  let chanTy = CFAdt [ "Octo", "Channel" ] [ valTy ]
  let chanNamePoly = CFForAll [ "a" ] (CFFunc [ CFAdt [ "Octo", "Channel" ] [ CFTypeVar "a" ] ] CFString)
  let chanNameInst = CFFunc [ chanTy ] CFString
  let chanNameCall = App (annOf sp CFString) (TypeApp (annOf sp chanNameInst) (mkOctoVar sp "channelName" chanNamePoly) valTy) chanExpr

  let audTy = CFAdt [ "Octo", "Audience" ] []
  let fromTy = targetToCoreFnType fromTarget
  let onUnitTy = mkOnTy fromTarget CFUnit
  let encReqTy = mkEffectTy mkBytesTy
  let invokePolyTy = CFForAll [ "t" ]
        (CFFunc [ CFString, audTy, encReqTy ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]))
  let invokeInstTy = CFFunc [ CFString, audTy, encReqTy ] onUnitTy
  let head0 = TypeApp (annOf sp invokeInstTy) (mkOctoVar sp "invokeChannelPush" invokePolyTy) fromTy
  let a1 = App (annOf sp (CFFunc [ audTy, encReqTy ] onUnitTy)) head0 chanNameCall
  let a2 = App (annOf sp (CFFunc [ encReqTy ] onUnitTy)) a1 audienceExpr
  Right (Tuple (App (annOf sp onUnitTy) a2 encodeValExpr) cs1)

-- | Build `Octo.subscribeChannel (Octo.channelName chan) decodeVal handler` replacing `subscribe chan handler`.
buildChannelSubscribeExpr
  :: TypeRegistry
  -> SourceSpan
  -> Expr
  -> Expr
  -> CoreFnType
  -> CodecState
  -> Either String (Tuple Expr CodecState)
buildChannelSubscribeExpr reg sp chanExpr handlerExpr valTy cs0 = do
  let rName = "__octo_sub_r"
  let bytesName = "__octo_sub_bytes"
  let rVar = Var (annOf sp mkReaderTy) (Qualified Nothing rName)
  let bytesVar = Var (annOf sp mkBytesTy) (Qualified Nothing bytesName)
  Tuple decVal cs1 <- genDecodeExpr reg sp valTy rVar cs0
  let newReaderCall = App (annOf sp (mkEffectTy mkReaderTy)) (mkRuntimeVar sp "newReader" (CFFunc [ mkBytesTy ] (mkEffectTy mkReaderTy))) bytesVar
  let decodeValExpr = Abs (annOf sp (CFFunc [ mkBytesTy ] (mkEffectTy valTy))) bytesName
        (mkBindEff sp mkReaderTy valTy newReaderCall rName decVal)

  let chanTy = CFAdt [ "Octo", "Channel" ] [ valTy ]
  let chanNamePoly = CFForAll [ "a" ] (CFFunc [ CFAdt [ "Octo", "Channel" ] [ CFTypeVar "a" ] ] CFString)
  let chanNameInst = CFFunc [ chanTy ] CFString
  let chanNameCall = App (annOf sp CFString) (TypeApp (annOf sp chanNameInst) (mkOctoVar sp "channelName" chanNamePoly) valTy) chanExpr

  let onBrowserUnitTy = mkOnTy TargetBrowser CFUnit
  let unsubTy = mkEffectTy CFUnit
  let retOnTy = mkOnTy TargetBrowser unsubTy
  let decTy = CFFunc [ mkBytesTy ] (mkEffectTy valTy)
  let handlerTy = CFFunc [ valTy ] onBrowserUnitTy
  let subPolyTy = CFForAll [ "a" ]
        (CFFunc [ CFString, CFFunc [ mkBytesTy ] (mkEffectTy (CFTypeVar "a")), CFFunc [ CFTypeVar "a" ] onBrowserUnitTy ] retOnTy)
  let subInstTy = CFFunc [ CFString, decTy, handlerTy ] retOnTy
  let head0 = TypeApp (annOf sp subInstTy) (mkOctoVar sp "subscribeChannel" subPolyTy) valTy
  let a1 = App (annOf sp (CFFunc [ decTy, handlerTy ] retOnTy)) head0 chanNameCall
  let a2 = App (annOf sp (CFFunc [ handlerTy ] retOnTy)) a1 decodeValExpr
  Right (Tuple (App (annOf sp retOnTy) a2 handlerExpr) cs1)

-- | Build `Octo.Gen.BrowserMain` registering all `callAndForgetFor` push handlers before calling `entryModule.main`.
buildBrowserMainModule
  :: TypeRegistry
  -> ModuleName
  -> Array BrowserPushEndpoint
  -> CodecState
  -> Either String (Tuple Module CodecState)
buildBrowserMainModule reg userEntryMod pushEps cs0 = do
  Tuple handlerDecls cs1 <- traverseStateEither buildPushHandlerDecl pushEps cs0
  let sp = emptySpan
  let effUnit = mkEffectTy CFUnit
  let modName = [ "Octo", "Gen", "BrowserMain" ]
  let userMainExpr = Var (annOf sp effUnit) (Qualified (Just userEntryMod) "main")
  let
    regCalls = map
      (\bp ->
        let
          fnName = "__octo_bpush_" <> show bp.pushId
          fnTy = CFFunc [ mkBytesTy ] (mkOnTy TargetBrowser CFUnit)
          fnVar = Var (annOf sp fnTy) (Qualified (Just modName) fnName)
          regTy = CFFunc [ CFInt, fnTy ] effUnit
        in
          App (annOf sp effUnit)
            (App (annOf sp (CFFunc [ fnTy ] effUnit)) (mkOctoVar sp "registerBrowserPushHandler" regTy) (Literal (annOf sp CFInt) (IntLiteral bp.pushId)))
            fnVar
      )
      pushEps
  let mainExpr = foldl (mkSeqEff sp) userMainExpr []
  let fullMainExpr = Array.foldr (\regCall acc -> mkSeqEff sp regCall acc) userMainExpr regCalls
  let mainDecl = NonRec (annOf sp effUnit) "main" fullMainExpr
  let allDecls = Array.snoc handlerDecls mainDecl
  let refMods = Array.fromFoldable (Set.delete modName (collectModsInDecls allDecls))
  let imports = map (\m -> Tuple (emptyAnn sp) m) refMods
  let _ = mainExpr
  Right
    (Tuple
      { sourceSpan: sp
      , moduleName: modName
      , modulePath: ".octopurs/gen/BrowserMain.purs"
      , imports
      , exports: [ "main" ]
      , reExports: []
      , foreigns: []
      , decls: allDecls
      , dataDecls: []
      , classDecls: []
      , comments: []
      , builtWith: "0.15.15"
      }
      cs1)
  where
  buildPushHandlerDecl :: BrowserPushEndpoint -> CodecState -> Either String (Tuple Bind CodecState)
  buildPushHandlerDecl bp cs = do
    let sp = bp.span
    let payloadName = "__octo_bp_payload"
    let rName = "__octo_bp_r"
    let payloadVar = Var (annOf sp mkBytesTy) (Qualified Nothing payloadName)
    let rVar = Var (annOf sp mkReaderTy) (Qualified Nothing rName)
    let onUnitTy = mkOnTy TargetBrowser CFUnit
    Tuple decodedChain cs1 <- chainBrowserCapDecodes sp bp.captures rVar bp.body cs
    let newReaderCall = App (annOf sp (mkEffectTy mkReaderTy)) (mkRuntimeVar sp "newReader" (CFFunc [ mkBytesTy ] (mkEffectTy mkReaderTy))) payloadVar
    let fullBody = mkBindOn sp TargetBrowser mkReaderTy CFUnit (mkLiftOnEffect sp TargetBrowser mkReaderTy newReaderCall) rName decodedChain
    let fnTy = CFFunc [ mkBytesTy ] onUnitTy
    Right (Tuple (NonRec (annOf sp fnTy) ("__octo_bpush_" <> show bp.pushId) (Abs (annOf sp fnTy) payloadName fullBody)) cs1)

  chainBrowserCapDecodes :: SourceSpan -> Array Capture -> Expr -> Expr -> CodecState -> Either String (Tuple Expr CodecState)
  chainBrowserCapDecodes sp caps rVar tailExpr csInit = go (Array.length caps - 1) tailExpr csInit
    where
    go i acc cs
      | i < 0 = Right (Tuple acc cs)
      | otherwise = case Array.index caps i of
          Nothing -> Right (Tuple acc cs)
          Just cap -> do
            Tuple decExpr cs1 <- genDecodeExpr reg sp (captureType cap) rVar cs
            let lifted = mkLiftOnEffect sp TargetBrowser (captureType cap) decExpr
            let nextAcc = mkBindOn sp TargetBrowser (captureType cap) CFUnit lifted (captureParamName cap) acc
            go (i - 1) nextAcc cs1

-- | Build a target's synthesized `Octo.Gen.Worker<Target>` module.
-- | Supports both unary endpoints (`replyOk`) and streaming endpoints (`sendStreamChunk` / `sendStreamEnd`),
-- | keeping public (Browser -> Go/Rust) endpoints strictly isolated from internal UDS endpoints.
buildWorkerModule
  :: TypeRegistry
  -> Target
  -> Array LiftedEndpoint
  -> Array LiftedEndpoint
  -> CodecState
  -> Either String (Tuple Module CodecState)
buildWorkerModule reg target internalEps publicEps cs0 = do
  Tuple intDecls cs1 <- traverseStateEither (buildEndpointDecl "__octo_ep_") internalEps cs0
  Tuple pubDecls cs2 <- traverseStateEither (buildEndpointDecl "__octo_pub_") publicEps cs1
  let sp = emptySpan
  let opIdName = "__octo_op"
  let payloadName = "__octo_payload"
  let respName = "__octo_resp"
  let opIdVar = Var (annOf sp CFInt) (Qualified Nothing opIdName)
  let payloadVar = Var (annOf sp mkBytesTy) (Qualified Nothing payloadName)
  let respVar = Var (annOf sp mkResponderTy) (Qualified Nothing respName)
  let onUnitTy = mkOnTy target CFUnit
  let epFnTy = CFFunc [ mkBytesTy, mkResponderTy ] onUnitTy
  let modName = workerModuleName target
  let dispatchTy = CFFunc [ CFInt, mkBytesTy, mkResponderTy ] onUnitTy

  let
    mkDispatchDecl :: String -> String -> Boolean -> Array LiftedEndpoint -> Bind
    mkDispatchDecl declName fnPrefix includePing epList =
      let
        epAlts = map
          (\ep ->
            let
              fnName = fnPrefix <> show ep.opId
              fnVar = Var (annOf sp epFnTy) (Qualified (Just modName) fnName)
              callEp = App (annOf sp onUnitTy)
                (App (annOf sp (CFFunc [ mkResponderTy ] onUnitTy)) fnVar payloadVar)
                respVar
            in
              CaseAlternative [ LiteralBinder (annOf sp CFInt) (IntLiteral ep.opId) ] (Right callEp)
          )
          epList
        throwPolyTy = CFForAll [ "t", "a" ] (CFFunc [ CFString ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFTypeVar "a" ]))
        throwT1Ty = CFForAll [ "a" ] (CFFunc [ CFString ] (CFAdt [ "Octo", "On" ] [ targetToCoreFnType target, CFTypeVar "a" ]))
        throwInstTy = CFFunc [ CFString ] onUnitTy
        throwExpr = App (annOf sp onUnitTy)
          (TypeApp (annOf sp throwInstTy)
            (TypeApp (annOf sp throwT1Ty) (mkOctoVar sp "throw" throwPolyTy) (targetToCoreFnType target))
            CFUnit)
          (Literal (annOf sp CFString) (StringLiteral ("unknown endpoint opId on target " <> targetName target)))
        defaultAlt = CaseAlternative [ NullBinder (annOf sp CFInt) ] (Right throwExpr)
        pongBytes = App (annOf sp mkBytesTy) (mkRuntimeVar sp "bytesFromUtf8" (CFFunc [ CFString ] mkBytesTy)) (Literal (annOf sp CFString) (StringLiteral "pong"))
        replyPongEff = App (annOf sp (mkEffectTy CFUnit))
          (App (annOf sp (CFFunc [ mkBytesTy ] (mkEffectTy CFUnit)))
            (mkRuntimeVar sp "replyOk" (CFFunc [ mkResponderTy, mkBytesTy ] (mkEffectTy CFUnit)))
            respVar)
          pongBytes
        pingResp = mkLiftOnEffect sp target CFUnit replyPongEff
        pingAlt = CaseAlternative [ LiteralBinder (annOf sp CFInt) (IntLiteral 0) ] (Right pingResp)
        alts =
          if includePing then Array.cons pingAlt (Array.snoc epAlts defaultAlt)
          else Array.snoc epAlts defaultAlt
        dispatchBody = Case (annOf sp onUnitTy) [ opIdVar ] alts
        dispatchExpr =
          Abs (annOf sp dispatchTy) opIdName
            (Abs (annOf sp (CFFunc [ mkBytesTy, mkResponderTy ] onUnitTy)) payloadName
              (Abs (annOf sp (CFFunc [ mkResponderTy ] onUnitTy)) respName dispatchBody))
      in
        NonRec (annOf sp dispatchTy) declName dispatchExpr

    hasPublic = not (Array.null publicEps)
    dispatchDecl = mkDispatchDecl "dispatch" "__octo_ep_" true internalEps
    pubDispatchDecl = mkDispatchDecl "publicDispatch" "__octo_pub_" false publicEps
    activeDispatchName = if hasPublic then "publicDispatch" else "dispatch"
    activeDispatchVar = Var (annOf sp dispatchTy) (Qualified (Just modName) activeDispatchName)

    servePolyTy = CFForAll [ "t" ] (CFFunc [ CFFunc [ CFInt, mkBytesTy, mkResponderTy ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]) ] (mkEffectTy CFUnit))
    serveInstTy = CFFunc [ dispatchTy ] (mkEffectTy CFUnit)
    mainExpr =
      if hasPublic then
        App (annOf sp (mkEffectTy CFUnit))
          (TypeApp (annOf sp serveInstTy) (mkOctoVar sp "servePublicWorker" servePolyTy) (targetToCoreFnType target))
          activeDispatchVar
      else
        App (annOf sp (mkEffectTy CFUnit))
          (TypeApp (annOf sp serveInstTy) (mkOctoVar sp "serveWorker" servePolyTy) (targetToCoreFnType target))
          activeDispatchVar
    mainDecl = NonRec (annOf sp (mkEffectTy CFUnit)) "main" mainExpr

    -- For embeddable Rust `--lib` builds, expose direct in-process binary dispatchers
    -- alongside `main` (zero sockets, zero HTTP server, 100% OS-portable).
    embUnaryRetTy = CFFunc [ CFInt, mkBytesTy ] (mkEffectTy mkBytesTy)
    embUnaryPolyTy = CFForAll [ "t" ] (CFFunc [ CFFunc [ CFInt, mkBytesTy, mkResponderTy ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]) ] embUnaryRetTy)
    embUnaryInstTy = CFFunc [ dispatchTy ] embUnaryRetTy
    embUnaryExpr =
      App (annOf sp embUnaryRetTy)
        (TypeApp (annOf sp embUnaryInstTy) (mkOctoVar sp "dispatchWorker" embUnaryPolyTy) (targetToCoreFnType target))
        activeDispatchVar
    embUnaryDecl = NonRec (annOf sp embUnaryRetTy) "dispatchEmbedded" embUnaryExpr

    onChunkCbTy = CFFunc [ mkBytesTy ] (mkEffectTy CFUnit)
    embStreamRetTy = CFFunc [ CFInt, mkBytesTy, onChunkCbTy ] (mkEffectTy CFUnit)
    embStreamPolyTy = CFForAll [ "t" ] (CFFunc [ CFFunc [ CFInt, mkBytesTy, mkResponderTy ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]) ] embStreamRetTy)
    embStreamInstTy = CFFunc [ dispatchTy ] embStreamRetTy
    embStreamExpr =
      App (annOf sp embStreamRetTy)
        (TypeApp (annOf sp embStreamInstTy) (mkOctoVar sp "dispatchWorkerStream" embStreamPolyTy) (targetToCoreFnType target))
        activeDispatchVar
    embStreamDecl = NonRec (annOf sp embStreamRetTy) "dispatchEmbeddedStream" embStreamExpr

    extraRustDecls = if target == TargetRust then [ embUnaryDecl, embStreamDecl ] else []
    workerExports = if target == TargetRust then [ "main", "dispatchEmbedded", "dispatchEmbeddedStream" ] else [ "main" ]

    allDecls =
      intDecls
        <> pubDecls
        <> (if hasPublic then [ pubDispatchDecl, mainDecl ] else [ dispatchDecl, mainDecl ])
        <> extraRustDecls
    refMods = Array.fromFoldable (Set.delete modName (collectModsInDecls allDecls))
    imports = map (\m -> Tuple (emptyAnn sp) m) refMods

  Right
    (Tuple
      { sourceSpan: sp
      , moduleName: modName
      , modulePath: ".octopurs/gen/Worker" <> targetName target <> ".purs"
      , imports
      , exports: workerExports
      , reExports: []
      , foreigns: []
      , decls: allDecls
      , dataDecls: []
      , classDecls: []
      , comments: []
      , builtWith: "0.15.15"
      }
      cs2)
  where
  buildEndpointDecl :: String -> LiftedEndpoint -> CodecState -> Either String (Tuple Bind CodecState)
  buildEndpointDecl prefix ep cs = do
    let sp = ep.span
    let payloadName = "__octo_req_payload"
    let respName = "__octo_ep_resp"
    let rName = "__octo_req_r"
    let payloadVar = Var (annOf sp mkBytesTy) (Qualified Nothing payloadName)
    let respVar = Var (annOf sp mkResponderTy) (Qualified Nothing respName)
    let rVar = Var (annOf sp mkReaderTy) (Qualified Nothing rName)
    let onUnitTy = mkOnTy target CFUnit

    Tuple coreBody cs1 <-
      if ep.isForget then
        -- Fire-and-forget endpoint: execute `ep.body` (`On target Unit`) without sending a reply frame.
        Right (Tuple ep.body cs)
      else if ep.isStream then do
        -- Streaming endpoint: wrap responder into `StreamSink chunkTy`, run `ep.body sink`, then `sendStreamEnd`.
        let chName = "__octo_chunk_val"
        let cwName = "__octo_chunk_w"
        let cbName = "__octo_chunk_bytes"
        let chVar = Var (annOf sp ep.retTy) (Qualified Nothing chName)
        let cwVar = Var (annOf sp mkWriterTy) (Qualified Nothing cwName)
        let cbVar = Var (annOf sp mkBytesTy) (Qualified Nothing cbName)
        Tuple encChunk csA <- genEncodeExpr reg sp ep.retTy cwVar chVar cs
        let finishCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "finishWriter" (CFFunc [ mkWriterTy ] (mkEffectTy mkBytesTy))) cwVar
        let encodeAndFinish = mkBindEff sp CFUnit mkBytesTy encChunk "__octo_u" finishCall
        let sendChunkCall = App (annOf sp (mkEffectTy CFUnit))
              (App (annOf sp (CFFunc [ mkBytesTy ] (mkEffectTy CFUnit)))
                (mkRuntimeVar sp "sendStreamChunk" (CFFunc [ mkResponderTy, mkBytesTy ] (mkEffectTy CFUnit)))
                respVar)
              cbVar
        let encodeAndSend = mkBindEff sp mkBytesTy CFUnit encodeAndFinish cbName sendChunkCall
        let newWriterExpr = mkRuntimeVar sp "newWriter" (mkEffectTy mkWriterTy)
        let sinkFnExpr = Abs (annOf sp (CFFunc [ ep.retTy ] (mkEffectTy CFUnit))) chName
              (mkBindEff sp mkWriterTy CFUnit newWriterExpr cwName encodeAndSend)
        let sinkTy = mkStreamSinkTy ep.retTy
        let mkSinkPoly = CFForAll [ "a" ] (CFFunc [ CFFunc [ CFTypeVar "a" ] (mkEffectTy CFUnit) ] (mkStreamSinkTy (CFTypeVar "a")))
        let mkSinkInst = CFFunc [ CFFunc [ ep.retTy ] (mkEffectTy CFUnit) ] sinkTy
        let sinkExpr = App (annOf sp sinkTy) (TypeApp (annOf sp mkSinkInst) (mkOctoVar sp "mkStreamSink" mkSinkPoly) ep.retTy) sinkFnExpr
        let runProducer = App (annOf sp onUnitTy) ep.body sinkExpr
        let endEff = App (annOf sp (mkEffectTy CFUnit)) (mkRuntimeVar sp "sendStreamEnd" (CFFunc [ mkResponderTy ] (mkEffectTy CFUnit))) respVar
        let endOn = mkLiftOnEffect sp target CFUnit endEff
        Right (Tuple (mkBindOn sp target CFUnit CFUnit runProducer "__octo_su" endOn) csA)
      else do
        -- Unary endpoint: run `ep.body`, encode result, then `replyOk responder resBytes`.
        let wName = "__octo_res_w"
        let resName = "__octo_ep_res"
        let rbName = "__octo_res_bytes"
        let wVar = Var (annOf sp mkWriterTy) (Qualified Nothing wName)
        let resVar = Var (annOf sp ep.retTy) (Qualified Nothing resName)
        let rbVar = Var (annOf sp mkBytesTy) (Qualified Nothing rbName)
        Tuple encodeRes csA <- genEncodeExpr reg sp ep.retTy wVar resVar cs
        let finishCall = App (annOf sp (mkEffectTy mkBytesTy)) (mkRuntimeVar sp "finishWriter" (CFFunc [ mkWriterTy ] (mkEffectTy mkBytesTy))) wVar
        let encodeAndFinish = mkBindEff sp CFUnit mkBytesTy encodeRes "__octo_u" finishCall
        let replyCall = App (annOf sp (mkEffectTy CFUnit))
              (App (annOf sp (CFFunc [ mkBytesTy ] (mkEffectTy CFUnit)))
                (mkRuntimeVar sp "replyOk" (CFFunc [ mkResponderTy, mkBytesTy ] (mkEffectTy CFUnit)))
                respVar)
              rbVar
        let encodeAndReply = mkBindEff sp mkBytesTy CFUnit encodeAndFinish rbName replyCall
        let newWriterExpr = mkRuntimeVar sp "newWriter" (mkEffectTy mkWriterTy)
        let replyEff = mkBindEff sp mkWriterTy CFUnit newWriterExpr wName encodeAndReply
        let replyOn = mkLiftOnEffect sp target CFUnit replyEff
        Right (Tuple (mkBindOn sp target ep.retTy CFUnit ep.body resName replyOn) csA)

    Tuple decodedChain cs2 <- chainCaptureDecodes sp target ep.captures rVar coreBody cs1
    let newReaderCall = App (annOf sp (mkEffectTy mkReaderTy)) (mkRuntimeVar sp "newReader" (CFFunc [ mkBytesTy ] (mkEffectTy mkReaderTy))) payloadVar
    let fullBody = mkBindOn sp target mkReaderTy CFUnit (mkLiftOnEffect sp target mkReaderTy newReaderCall) rName decodedChain

    let fnTy = CFFunc [ mkBytesTy, mkResponderTy ] onUnitTy
    let fnExpr = Abs (annOf sp fnTy) payloadName (Abs (annOf sp (CFFunc [ mkResponderTy ] onUnitTy)) respName fullBody)
    Right (Tuple (NonRec (annOf sp fnTy) (prefix <> show ep.opId) fnExpr) cs2)

  chainCaptureDecodes :: SourceSpan -> Target -> Array Capture -> Expr -> Expr -> CodecState -> Either String (Tuple Expr CodecState)
  chainCaptureDecodes sp tgt caps rVar tailExpr csInit = go (Array.length caps - 1) tailExpr csInit
    where
    go i acc cs
      | i < 0 = Right (Tuple acc cs)
      | otherwise = case Array.index caps i of
          Nothing -> Right (Tuple acc cs)
          Just cap -> do
            Tuple decExpr cs1 <- genDecodeExpr reg sp (captureType cap) rVar cs
            let lifted = mkLiftOnEffect sp tgt (captureType cap) decExpr
            let nextAcc = mkBindOn sp tgt (captureType cap) CFUnit lifted (captureParamName cap) acc
            go (i - 1) nextAcc cs1

-- | Main entry point: split all compiled `Mu.CoreFn.Module`s across targets.
splitModules :: Target -> ModuleName -> Array Module -> Either String SplitResult
splitModules = splitModulesWithFfiDeps Map.empty

-- | Split compiled modules across targets, retaining modules referenced directly from
-- | JS/Browser sibling FFI files (e.g. `import ... from '../Some.Module/index.js'`).
splitModulesWithFfiDeps
  :: Map ModuleName (Array ModuleName)
  -> Target
  -> ModuleName
  -> Array Module
  -> Either String SplitResult
splitModulesWithFfiDeps jsFfiDeps = splitModulesFull jsFfiDeps TargetGo

-- | Full split entry point supporting explicit `serverTarget` resolution for `@Server`.
splitModulesFull
  :: Map ModuleName (Array ModuleName)
  -> Target
  -> Target
  -> ModuleName
  -> Array Module
  -> Either String SplitResult
splitModulesFull jsFfiDeps = splitModulesFullFast jsFfiDeps Map.empty

-- | Single-target collapse mode (`--single-target <lang>`):
-- | skips `Octo.Split` endpoint lifting entirely so all `call @Target`, `callAff @Target`,
-- | `callAndForget @Target`, and `callStream @Target` blocks execute in-process inside a single
-- | runtime (zero IPC, zero codecs, zero external workers) using that target's own FFI files.
splitModulesSingleTarget
  :: Map ModuleName (Array ModuleName)
  -> Target
  -> ModuleName
  -> Array Module
  -> Either String SplitResult
splitModulesSingleTarget jsFfiDeps forcedTarget entryModule mods =
  let
    baseModMap :: Map String Module
    baseModMap = foldl (\m mod' -> Map.insert (modKeyOf mod'.moduleName) mod' m) Map.empty mods

    jsFfiDepsByKey :: Map String (Array String)
    jsFfiDepsByKey =
      foldl
        (\acc (Tuple mn ds) -> Map.insert (modKeyOf mn) (map modKeyOf ds) acc)
        Map.empty
        (Map.toUnfoldable jsFfiDeps :: Array (Tuple ModuleName (Array ModuleName)))

    targetFfiDeps =
      if forcedTarget == TargetJS || forcedTarget == TargetBrowser then jsFfiDepsByKey
      else Map.empty

    entryKey = modKeyOf entryModule
    mReach = modLevelReach baseModMap targetFfiDeps [ entryKey ]
    sliceMods =
      if Set.isEmpty mReach then mods
      else Array.filter (\m -> Set.member (modKeyOf m.moduleName) mReach) mods

    schemaHash = MuHost.sha256Hex ("single-target:" <> targetName forcedTarget <> ":" <> entryKey)
    singleSlice :: TargetSlice
    singleSlice =
      { target: forcedTarget
      , entryModule
      , isOrchestrator: forcedTarget /= TargetBrowser
      , isPublicGateway: false
      , endpoints: []
      , publicEndpoints: []
      , modules: sliceMods
      , trimmedKeys: Set.empty
      }
  in
    Right
      { entryTarget: forcedTarget
      , serverTarget: forcedTarget
      , entryModule
      , endpoints: []
      , browserPushEndpoints: []
      , edges: []
      , startOrder: [ forcedTarget ]
      , schemaHash
      , slices: [ singleSlice ]
      , hints: []
      , rewrittenModKeys: Set.empty
      , trimmedModKeys: Set.empty
      , octoModSigs: []
      }

-- | Fast full split entry point accepting precomputed incompatible foreign module sets
-- | per target (`incompatForeigns`). When a large slice (> 300 reachable modules) has
-- | zero incompatible foreign modules at module level, module-level reachability is
-- | already exact and avoids walking tens of thousands of declarations.
splitModulesFullFast
  :: Map ModuleName (Array ModuleName)
  -> Map Target (Set String)
  -> Target
  -> Target
  -> ModuleName
  -> Array Module
  -> Either String SplitResult
splitModulesFullFast jsFfiDeps incompatForeigns serverTarget entryTarget entryModule mods = do
  let reg = buildTypeRegistry mods
  let polyTargets = computePolyCallerTargets serverTarget entryTarget entryModule mods
  rewRes <- rewriteAllModules reg polyTargets serverTarget entryTarget mods (emptyState { activeCallers = [ entryTarget ] })
  let rewrittenMods = rewRes.mods
  let rewrittenKeySet = rewRes.rewKeys
  let octoModSigs = rewRes.sigs
  let finalState = rewRes.state

  -- Build synthesized worker modules for every target that receives lifted endpoints.
  let
    internalByTarget :: Map Target (Array LiftedEndpoint)
    internalByTarget = foldl
      (\m ep ->
        if not ep.isInternal then m
        else
          let cur = case Map.lookup ep.target m of
                Just arr -> arr
                Nothing -> []
          in Map.insert ep.target (Array.snoc cur ep) m
      )
      Map.empty
      finalState.endpoints

    publicByTarget :: Map Target (Array LiftedEndpoint)
    publicByTarget = foldl
      (\m ep ->
        if not ep.isPublic then m
        else
          let cur = case Map.lookup ep.target m of
                Just arr -> arr
                Nothing -> []
          in Map.insert ep.target (Array.snoc cur ep) m
      )
      Map.empty
      finalState.endpoints

    workerTargets = Array.nub (map _.target finalState.endpoints)

  Tuple workerModsList csAfterWorkers <- traverseStateEither
    (\tgt cs -> do
      let intEps = case Map.lookup tgt internalByTarget of
            Just arr -> arr
            Nothing -> []
      let pubEps = case Map.lookup tgt publicByTarget of
            Just arr -> arr
            Nothing -> []
      Tuple wm cs' <- buildWorkerModule reg tgt intEps pubEps cs
      Right (Tuple (Tuple tgt wm) cs')
    )
    workerTargets
    finalState.codecs

  Tuple mBrowserMainMod finalCodecs <-
    if entryTarget == TargetBrowser && not (Array.null finalState.browserPushEndpoints) then do
      Tuple bm cs' <- buildBrowserMainModule reg entryModule finalState.browserPushEndpoints csAfterWorkers
      Right (Tuple (Just bm) cs')
    else
      Right (Tuple Nothing csAfterWorkers)

  let workerModsMap = Map.fromFoldable workerModsList
  let activeTargets = Array.nub (Array.cons entryTarget workerTargets)
  let edges = map (\(Tuple from to) -> { from, to }) (Array.fromFoldable finalState.edges)
  let startOrder = topoStartOrder activeTargets edges

  let schemaSig = buildSchemaSignature reg finalState.endpoints finalState.browserPushEndpoints finalState.channelTypeKeys
  let schemaHash = MuHost.sha256Hex schemaSig

  let
    baseModMap0 :: Map String Module
    baseModMap0 = foldl (\m mod' -> Map.insert (modKeyOf mod'.moduleName) mod' m) Map.empty rewrittenMods
    Tuple baseModMap rewrittenKeySet1 = case buildCodecsModule finalCodecs of
      Nothing -> Tuple baseModMap0 rewrittenKeySet
      Just cm ->
        let
          refMods = Array.fromFoldable (Set.delete cm.moduleName (collectModsInDecls cm.decls))
          cm' = cm { imports = map (\im -> Tuple (emptyAnn emptySpan) im) refMods }
          ck = modKeyOf cm'.moduleName
        in
          Tuple (Map.insert ck cm' baseModMap0) (Set.insert ck rewrittenKeySet)

    rewrittenKeySet2 =
      foldl (\s (Tuple _ wm) -> Set.insert (modKeyOf wm.moduleName) s)
        (case mBrowserMainMod of
          Just bm -> Set.insert (modKeyOf bm.moduleName) rewrittenKeySet1
          Nothing -> rewrittenKeySet1
        )
        workerModsList

    isSingleTargetNoSplit =
      Array.length activeTargets == 1
        && Array.null finalState.endpoints
        && Array.null finalState.browserPushEndpoints

    -- Pre-build declaration index ONCE across ONLY modules reachable by decl-sliced targets!
    jsFfiDepsByKey :: Map String (Array String)
    jsFfiDepsByKey =
      foldl
        (\acc (Tuple mn ds) -> Map.insert (modKeyOf mn) (map modKeyOf ds) acc)
        Map.empty
        (Map.toUnfoldable jsFfiDeps :: Array (Tuple ModuleName (Array ModuleName)))

    -- Precompute per-target module-level reachability in <1ms to see if large slices
    -- can use the exact module-level fast path (zero incompatible foreign modules).
    targetPlan :: Array
      { tgt :: Target
      , intEps :: Array LiftedEndpoint
      , pubEps :: Array LiftedEndpoint
      , isPubGw :: Boolean
      , isOrch :: Boolean
      , fullMap :: Map String Module
      , rootMod :: ModuleName
      , rootList :: Array (Tuple String String)
      , targetFfiDeps :: Map String (Array String)
      , modReach :: Set String
      , fastModReach :: Maybe (Set String)
      }
    targetPlan = map
      (\tgt ->
        let
          intEps = case Map.lookup tgt internalByTarget of
            Just arr -> arr
            Nothing -> []
          pubEps = case Map.lookup tgt publicByTarget of
            Just arr -> arr
            Nothing -> []
          isPubGw = not (Array.null pubEps)
          isOrch =
            if entryTarget == TargetBrowser then isPubGw
            else tgt == entryTarget
          fullMap0 = case Map.lookup tgt workerModsMap of
            Just wm -> Map.insert (modKeyOf wm.moduleName) wm baseModMap
            Nothing -> baseModMap
          fullMap = case tgt, mBrowserMainMod of
            TargetBrowser, Just bm -> Map.insert (modKeyOf bm.moduleName) bm fullMap0
            _, _ -> fullMap0
          rootMod = case tgt, mBrowserMainMod of
            TargetBrowser, Just bm -> bm.moduleName
            _, _ ->
              if tgt == entryTarget then entryModule
              else workerModuleName tgt
          rustEmbedRoots =
            if tgt == TargetRust then
              case Map.lookup tgt workerModsMap of
                Just wm ->
                  let wmk = modKeyOf wm.moduleName
                  in [ Tuple wmk "dispatchEmbedded", Tuple wmk "dispatchEmbeddedStream" ]
                Nothing -> []
            else []
          rootList = (case tgt, mBrowserMainMod of
            TargetBrowser, Just bm -> [ Tuple (modKeyOf bm.moduleName) "main" ]
            _, _ ->
              if tgt == entryTarget then
                case Map.lookup tgt workerModsMap of
                  Just wm -> [ Tuple (modKeyOf entryModule) "main", Tuple (modKeyOf wm.moduleName) "main" ]
                  Nothing -> [ Tuple (modKeyOf entryModule) "main" ]
              else
                [ Tuple (modKeyOf (workerModuleName tgt)) "main" ]) <> rustEmbedRoots
          targetFfiDeps =
            if tgt == TargetJS || tgt == TargetBrowser then jsFfiDepsByKey
            else Map.empty
          modRoots = map (\(Tuple mk _) -> mk) rootList
          mReach = modLevelReach fullMap targetFfiDeps modRoots
          incompatSet = case Map.lookup tgt incompatForeigns of
            Just s -> s
            Nothing -> Set.empty
          hasIncompat =
            not (Map.member tgt incompatForeigns)
              || Array.any (\mk -> Set.member mk incompatSet) (Array.fromFoldable mReach)
          fastModReach =
            if not hasIncompat && Set.size mReach > 300 then Just mReach
            else Nothing
        in
          { tgt, intEps, pubEps, isPubGw, isOrch, fullMap, rootMod, rootList, targetFfiDeps, modReach: mReach, fastModReach }
      )
      activeTargets

    declSliceScope :: Set String
    declSliceScope =
      if isSingleTargetNoSplit then Set.empty
      else
        foldl
          (\acc p -> case p.fastModReach of
            Just _ -> acc
            Nothing -> Set.union acc p.modReach
          )
          Set.empty
          targetPlan

    adtsByStrKey :: Map String { modKey :: String, ctors :: Array { ctorName :: String, fieldTypes :: Array CoreFnType } }
    adtsByStrKey =
      if Set.isEmpty declSliceScope then Map.empty
      else
        foldl
          (\acc (Tuple fqn entry) ->
            let emk = modKeyOf entry.modName
            in
              if Set.member emk declSliceScope then
                Map.insert (modKeyOf fqn)
                  { modKey: emk
                  , ctors: map (\c -> { ctorName: c.ctorName, fieldTypes: c.fieldTypes }) entry.ctors
                  }
                  acc
              else acc
          )
          Map.empty
          (Map.toUnfoldable reg.adts :: Array (Tuple (Array String) _))

    baseBindIndex :: Map String (Map String Bind)
    baseBindIndex =
      if Set.isEmpty declSliceScope then Map.empty
      else
        foldl
          (\acc mk -> case Map.lookup mk baseModMap of
            Nothing -> acc
            Just m -> Map.insert mk (indexModBinds m) acc
          )
          Map.empty
          declSliceScope

    builtSlices :: Array TargetSlice
    builtSlices =
      if isSingleTargetNoSplit then
        [ { target: entryTarget
          , entryModule
          , isOrchestrator: entryTarget /= TargetBrowser
          , isPublicGateway: false
          , endpoints: []
          , publicEndpoints: []
          , modules: Array.fromFoldable (Map.values baseModMap)
          , trimmedKeys: Set.empty
          }
        ]
      else
        MuHost.parMap
          (\p ->
            case p.fastModReach of
              Just mReach ->
                let
                  keptMods = Array.fromFoldable $ List.reverse $ foldl
                    (\acc mk -> case Map.lookup mk p.fullMap of
                      Nothing -> acc
                      Just m ->
                        let
                          m' = m { imports = Array.filter (\(Tuple _ im) -> let ik = modKeyOf im in Set.member ik mReach && Map.member ik p.fullMap) m.imports }
                        in Cons m' acc
                    )
                    Nil
                    mReach
                in
                  { target: p.tgt
                  , entryModule: p.rootMod
                  , isOrchestrator: p.isOrch
                  , isPublicGateway: p.isPubGw
                  , endpoints: p.intEps
                  , publicEndpoints: p.pubEps
                  , modules: keptMods
                  , trimmedKeys: Set.empty
                  }
              Nothing ->
                let
                  bindIdx0 = case Map.lookup p.tgt workerModsMap of
                    Just wm -> Map.insert (modKeyOf wm.moduleName) (indexModBinds wm) baseBindIndex
                    Nothing -> baseBindIndex
                  bindIdx = case p.tgt, mBrowserMainMod of
                    TargetBrowser, Just bm -> Map.insert (modKeyOf bm.moduleName) (indexModBinds bm) bindIdx0
                    _, _ -> bindIdx0
                  sliced = sliceForTarget adtsByStrKey p.targetFfiDeps p.fullMap bindIdx p.rootList
                in
                  { target: p.tgt
                  , entryModule: p.rootMod
                  , isOrchestrator: p.isOrch
                  , isPublicGateway: p.isPubGw
                  , endpoints: p.intEps
                  , publicEndpoints: p.pubEps
                  , modules: sliced.modules
                  , trimmedKeys: sliced.trimmedKeys
                  }
          )
          targetPlan

    slices = builtSlices
    trimmedAll = foldl (\acc sl -> Set.union acc sl.trimmedKeys) Set.empty slices

  let perfHints = analyzePerfHints finalState.endpoints
  let
    lintRep = analyzeSecurityAndPerfLint serverTarget entryTarget entryModule
      (map (\ep ->
        { opId: ep.opId
        , name: ep.name
        , target: ep.target
        , caller: ep.caller
        , isPublic: ep.isPublic
        , isStream: ep.isStream
        , isForget: ep.isForget
        , site: ep.site
        , captures: map (\c -> { paramName: captureParamName c, displayName: captureDisplayName c, ty: captureType c }) ep.captures
        , body: ep.body
        }
      ) finalState.endpoints)
      (map (\bp ->
        { pushId: bp.pushId
        , caller: bp.caller
        , site: bp.site
        , captures: map (\c -> { paramName: captureParamName c, displayName: captureDisplayName c, ty: captureType c }) bp.captures
        , body: bp.body
        }
      ) finalState.browserPushEndpoints)
      (map (\sl -> { target: sl.target, modules: sl.modules }) slices)
      mods
  let hints = perfHints <> lintHintsForInspect lintRep

  Right
    { entryTarget
    , serverTarget
    , entryModule
    , endpoints: finalState.endpoints
    , browserPushEndpoints: finalState.browserPushEndpoints
    , edges
    , startOrder
    , schemaHash
    , slices
    , hints
    , rewrittenModKeys: rewrittenKeySet2
    , trimmedModKeys: trimmedAll
    , octoModSigs
    }

-- | Static performance & architecture hints emitted by Octo.Split for large or wide IPC captures.
-- | Avoids false positives on compact RPC DTO records (4 to 9 fields) passed whole intentionally;
-- | flags either mixed bare + field-projection captures (>= 4 fields, accidentally blocking narrowing)
-- | or genuinely wide records (>= 10 fields).
analyzePerfHints :: Array LiftedEndpoint -> Array String
analyzePerfHints eps = Array.concatMap checkEp eps
  where
  checkEp :: LiftedEndpoint -> Array String
  checkEp ep = Array.concatMap (checkCap ep) ep.captures

  exprAccessesFieldOf :: String -> Expr -> Boolean
  exprAccessesFieldOf varName = go Set.empty
    where
    go shadowed = case _ of
      Accessor _ _ (Var _ (Qualified Nothing n)) -> n == varName && not (Set.member n shadowed)
      Accessor _ _ inner -> go shadowed inner
      Literal _ lit -> case lit of
        ArrayLiteral xs -> Array.any (go shadowed) xs
        ObjectLiteral fs -> Array.any (\(Tuple _ e) -> go shadowed e) fs
        _ -> false
      ObjectUpdate _ base _ updates ->
        go shadowed base || Array.any (\(Tuple _ e) -> go shadowed e) updates
      Abs _ p b -> go (Set.insert p shadowed) b
      App _ f x -> go shadowed f || go shadowed x
      TypeApp _ e _ -> go shadowed e
      Case _ scrs alts ->
        Array.any (go shadowed) scrs || Array.any (goAlt shadowed) alts
      Let _ binds b ->
        let
          Tuple sh' hit = foldl goBind (Tuple shadowed false) binds
        in
          hit || go sh' b
      _ -> false

    goBind (Tuple sh hit) = case _ of
      NonRec _ ident e ->
        Tuple (Set.insert ident sh) (hit || go sh e)
      Rec grp ->
        let sh' = foldl (\s g -> Set.insert g.ident s) sh grp
        in Tuple sh' (hit || Array.any (\g -> go sh' g.expr) grp)

    goAlt sh (CaseAlternative bs res) =
      let sh' = foldl collectBinderNames sh bs
      in case res of
        Right e -> go sh' e
        Left gs -> Array.any (\(Tuple g e) -> go sh' g || go sh' e) gs

  checkCap :: LiftedEndpoint -> Capture -> Array String
  checkCap ep = case _ of
    FieldCapture _ -> []
    WholeCapture c -> case c.ty of
      CFRecord (CFRow fs _) | Array.length fs >= 10 || (Array.length fs >= 4 && exprAccessesFieldOf c.name ep.body) ->
        let
          sampleField = case Array.index fs 0 of
            Just (Tuple f _) -> c.name <> "." <> f
            Nothing -> c.name <> ".field"
        in
          [ "[OctoPerfHint] " <> ep.site <> " (call @" <> targetName ep.target
              <> "): captures whole record '" <> c.name <> "' (" <> show (Array.length fs)
              <> " fields); project only needed fields (e.g. " <> sampleField
              <> ") or split helper args so Octo.Split can narrow the wire payload"
          ]
      ty | (isBytesType ty || isArrayBufferType ty) && ep.caller /= TargetBrowser ->
        [ "[OctoPerfHint] " <> ep.site <> " (call @" <> targetName ep.target
            <> "): captures raw Bytes '" <> c.name
            <> "' over IPC; payloads >= 64 KiB auto-upgrade to shared mmap over local UDS (OCTO_SHM_AUTO_BYTES), or use Handle "
            <> targetName ep.caller <> " a to keep buffers local"
        ]
      CFArray _ | ep.caller == TargetBrowser ->
        [ "[OctoPerfHint] " <> ep.site <> " (call @" <> targetName ep.target
            <> "): sends Array '" <> c.name
            <> "' across the public Browser HTTP boundary; keep payload bounded under OCTO_MAX_PUBLIC_FRAME_BYTES"
        ]
      _ -> []

buildSchemaSignature :: TypeRegistry -> Array LiftedEndpoint -> Array BrowserPushEndpoint -> Set String -> String
buildSchemaSignature reg eps pushEps chanKeys =
  let
    epSigs = map
      (\ep ->
        (if ep.isPublic then "pub:" else "int:")
          <> (if ep.isForget then "forget:" else if ep.isStream then "stream:" else "unary:")
          <> targetName ep.target
          <> "#" <> show ep.opId
          <> "(" <> intercalate "," (map (canonicalTypeKey reg <<< captureType) ep.captures) <> ")"
          <> "->" <> canonicalTypeKey reg ep.retTy
      )
      eps
    pushSigs = map
      (\bp ->
        "bpush#" <> show bp.pushId
          <> "(" <> intercalate "," (map (canonicalTypeKey reg <<< captureType) bp.captures) <> ")"
      )
      pushEps
    chanSigs = map (\k -> "chan:" <> k) (Array.sort (Array.fromFoldable chanKeys))
  in
    intercalate "\n" (epSigs <> pushSigs <> chanSigs)

-- | Compute startup order: dependencies (targets called by others) start FIRST,
-- | orchestrator starts LAST.
topoStartOrder :: Array Target -> Array CallEdge -> Array Target
topoStartOrder targets edges = go Set.empty [] targets
  where
  depsOf :: Target -> Array Target
  depsOf t = Array.mapMaybe (\e -> if e.from == t && e.to /= t then Just e.to else Nothing) edges

  go :: Set Target -> Array Target -> Array Target -> Array Target
  go visited acc queue = case Array.uncons queue of
    Nothing -> acc
    Just { head, tail } ->
      let Tuple v' a' = visit visited acc Set.empty head
      in go v' a' tail

  visit :: Set Target -> Array Target -> Set Target -> Target -> Tuple (Set Target) (Array Target)
  visit visited acc stack t
    | Set.member t visited || Set.member t stack = Tuple visited acc
    | otherwise =
        let
          stack' = Set.insert t stack
          Tuple v1 a1 = foldl (\(Tuple v a) dep -> visit v a stack' dep) (Tuple visited acc) (depsOf t)
        in
          Tuple (Set.insert t v1) (Array.snoc a1 t)

modKeyOf :: ModuleName -> String
modKeyOf = intercalate "."

moduleImportsOcto :: Module -> Boolean
moduleImportsOcto m =
  Array.any (\(Tuple _ im) -> im == [ "Octo" ] || im == [ "Octo", "Aff" ]) m.imports

-- | Normalize spans and usage metadata for semantic endpoint body fingerprinting.
stripSpanAnn :: Ann -> Ann
stripSpanAnn a = a { sourceSpan = emptySpan, usage = Nothing }

stripSpanBind :: Bind -> Bind
stripSpanBind = case _ of
  NonRec a ident e -> NonRec (stripSpanAnn a) ident (stripSpanExpr e)
  Rec grp -> Rec (map (\g -> g { ann = stripSpanAnn g.ann, expr = stripSpanExpr g.expr }) grp)

stripSpanBinder :: Binder -> Binder
stripSpanBinder = case _ of
  NullBinder a -> NullBinder (stripSpanAnn a)
  VarBinder a n -> VarBinder (stripSpanAnn a) n
  NamedBinder a n b -> NamedBinder (stripSpanAnn a) n (stripSpanBinder b)
  LiteralBinder a lit -> LiteralBinder (stripSpanAnn a) case lit of
    ArrayLiteral bs -> ArrayLiteral (map stripSpanBinder bs)
    ObjectLiteral fs -> ObjectLiteral (map (\(Tuple k b) -> Tuple k (stripSpanBinder b)) fs)
    other -> other
  ConstructorBinder a tn cn bs -> ConstructorBinder (stripSpanAnn a) tn cn (map stripSpanBinder bs)

stripSpanExpr :: Expr -> Expr
stripSpanExpr = case _ of
  Var a q -> Var (stripSpanAnn a) q
  Constructor a tn cn fs -> Constructor (stripSpanAnn a) tn cn fs
  Literal a lit -> Literal (stripSpanAnn a) case lit of
    ArrayLiteral xs -> ArrayLiteral (map stripSpanExpr xs)
    ObjectLiteral fs -> ObjectLiteral (map (\(Tuple k e) -> Tuple k (stripSpanExpr e)) fs)
    other -> other
  Accessor a f e -> Accessor (stripSpanAnn a) f (stripSpanExpr e)
  ObjectUpdate a b c us -> ObjectUpdate (stripSpanAnn a) (stripSpanExpr b) c (map (\(Tuple k e) -> Tuple k (stripSpanExpr e)) us)
  Abs a p e -> Abs (stripSpanAnn a) p (stripSpanExpr e)
  App a f x -> App (stripSpanAnn a) (stripSpanExpr f) (stripSpanExpr x)
  TypeApp a e t -> TypeApp (stripSpanAnn a) (stripSpanExpr e) t
  Case a scrs alts -> Case (stripSpanAnn a) (map stripSpanExpr scrs) (map stripAlt alts)
  Let a bs e -> Let (stripSpanAnn a) (map stripSpanBind bs) (stripSpanExpr e)
  where
  stripAlt (CaseAlternative bs res) =
    CaseAlternative (map stripSpanBinder bs) case res of
      Right e -> Right (stripSpanExpr e)
      Left gs -> Left (map (\(Tuple g e) -> Tuple (stripSpanExpr g) (stripSpanExpr e)) gs)

exprCanonicalJson :: Expr -> String
exprCanonicalJson e =
  FastToJson.moduleToJson
    { sourceSpan: emptySpan
    , moduleName: [ "__OctoSig" ]
    , modulePath: ""
    , imports: []
    , exports: []
    , reExports: []
    , foreigns: []
    , decls: [ NonRec (emptyAnn emptySpan) "__e" (stripSpanExpr e) ]
    , dataDecls: []
    , classDecls: []
    , comments: []
    , builtWith: ""
    }

computeModEpSigHash :: TypeRegistry -> SplitState -> SplitState -> String
computeModEpSigHash reg stBefore stAfter =
  let
    newEps = Array.drop (Array.length stBefore.endpoints) stAfter.endpoints
    newPushes = Array.drop (Array.length stBefore.browserPushEndpoints) stAfter.browserPushEndpoints
    newChans = Array.sort (Array.fromFoldable (Set.difference stAfter.channelTypeKeys stBefore.channelTypeKeys))
    capSig c = case c of
      WholeCapture w -> "W:" <> w.name <> ":" <> canonicalTypeKey reg w.ty
      FieldCapture f -> "F:" <> f.baseName <> "." <> intercalate "." f.fields <> ":" <> f.paramName <> ":" <> canonicalTypeKey reg f.ty
    epSig ep =
      (if ep.isPublic then "P" else "I")
        <> (if ep.isForget then "F" else if ep.isStream then "S" else "U")
        <> ":" <> targetName ep.caller <> "->" <> targetName ep.target
        <> "#" <> show ep.opId
        <> "(" <> intercalate "," (map capSig ep.captures) <> ")"
        <> "->" <> canonicalTypeKey reg ep.retTy
        <> "=" <> exprCanonicalJson ep.body
    pushSig bp =
      "BP#" <> show bp.pushId <> ":" <> targetName bp.caller
        <> "(" <> intercalate "," (map capSig bp.captures) <> ")"
        <> "=" <> exprCanonicalJson bp.body
    codecSig =
      "C:" <> show stAfter.codecs.nextId
        <> "|E:" <> intercalate "," (map (\(Tuple k v) -> k <> "=" <> v) (Map.toUnfoldable stAfter.codecs.encMap :: Array (Tuple String String)))
        <> "|D:" <> intercalate "," (map (\(Tuple k v) -> k <> "=" <> v) (Map.toUnfoldable stAfter.codecs.decMap :: Array (Tuple String String)))
  in
    MuHost.sha256Hex
      ( intercalate "\n" (map epSig newEps <> map pushSig newPushes <> map (\c -> "CH:" <> c) newChans)
          <> "\n" <> codecSig
      )

snapshotTargetCounts :: Map Target Int -> Array OctoHost.TargetCount
snapshotTargetCounts m =
  map (\(Tuple t c) -> { target: targetName t, count: c }) (Map.toUnfoldable m)

restoreTargetCounts :: Array OctoHost.TargetCount -> Map Target Int
restoreTargetCounts =
  foldl
    (\acc item -> case parseTarget item.target of
      Just t -> Map.insert t item.count acc
      Nothing -> acc
    )
    Map.empty

snapshotKeyVals :: Map String String -> Array OctoHost.KeyVal
snapshotKeyVals m =
  map (\(Tuple k v) -> { k, v }) (Map.toUnfoldable m)

restoreKeyVals :: Array OctoHost.KeyVal -> Map String String
restoreKeyVals = foldl (\acc kv -> Map.insert kv.k kv.v acc) Map.empty

-- | Incrementally re-rewrite a single Octo-importing module against its cached before-state.
-- | Returns `Just rewrittenMod` ONLY when every extracted endpoint, capture, codec, and lifted body
-- | matches the cached fingerprint (early cutoff: worker runtimes and codecs stay 100% unchanged).
rewriteSingleModuleIncremental
  :: Array Module
  -> Target
  -> Target
  -> Module
  -> OctoHost.OctoModSig
  -> Maybe Module
rewriteSingleModuleIncremental wireAdtMods serverTarget entryTarget m sig =
  let
    reg = buildTypeRegistry (Array.snoc wireAdtMods m)
    stBefore =
      { nextOpByTarget: restoreTargetCounts sig.beforeNextOp
      , nextPubOpByTarget: restoreTargetCounts sig.beforeNextPubOp
      , nextBrowserPushId: sig.beforeNextPush
      , endpoints: []
      , browserPushEndpoints: []
      , channelTypeKeys: Set.empty
      , edges: Set.empty
      , codecs:
          { nextId: sig.beforeCodecNextId
          , encMap: restoreKeyVals sig.beforeEncMap
          , decMap: restoreKeyVals sig.beforeDecMap
          , bindings: []
          }
      , activeCallers: [ entryTarget ]
      }
  in case rewriteModule reg Map.empty serverTarget entryTarget m stBefore of
    Left _ -> Nothing
    Right (Tuple m' stAfter) ->
      if computeModEpSigHash reg stBefore stAfter == sig.epSigHash then Just m'
      else Nothing

-- | Rewrite all modules bottom-up, extracting `call` boundaries into `SplitState`.
-- | Fast-skips modules that do not import `Octo` or `Octo.Aff` in O(1) (sound because
-- | `mu` includes every referenced defining module in `m.imports`).
rewriteAllModules
  :: TypeRegistry
  -> PolyTargetMap
  -> Target
  -> Target
  -> Array Module
  -> SplitState
  -> Either String { mods :: Array Module, rewKeys :: Set String, sigs :: Array OctoHost.OctoModSig, state :: SplitState }
rewriteAllModules reg polyTargets serverTarget defaultTarget mods st0 = loop 0 Nil Set.empty Nil st0
  where
  n = Array.length mods
  loop i acc rewSet sigAcc st
    | i >= n = Right { mods: Array.fromFoldable (List.reverse acc), rewKeys: rewSet, sigs: Array.fromFoldable (List.reverse sigAcc), state: st }
    | otherwise = case Array.index mods i of
        Nothing -> Right { mods: Array.fromFoldable (List.reverse acc), rewKeys: rewSet, sigs: Array.fromFoldable (List.reverse sigAcc), state: st }
        Just m ->
          if Array.index m.moduleName 0 == Just "Octo" || not (moduleImportsOcto m) then
            loop (i + 1) (Cons m acc) rewSet sigAcc st
          else case rewriteModule reg polyTargets serverTarget defaultTarget m st of
            Left err -> Left err
            Right (Tuple m' st') ->
              let
                mk = modKeyOf m'.moduleName
                sig =
                  { modKey: mk
                  , beforeNextOp: snapshotTargetCounts st.nextOpByTarget
                  , beforeNextPubOp: snapshotTargetCounts st.nextPubOpByTarget
                  , beforeNextPush: st.nextBrowserPushId
                  , beforeCodecNextId: st.codecs.nextId
                  , beforeEncMap: snapshotKeyVals st.codecs.encMap
                  , beforeDecMap: snapshotKeyVals st.codecs.decMap
                  , epSigHash: computeModEpSigHash reg st st'
                  }
              in
                loop (i + 1) (Cons m' acc) (Set.insert mk rewSet) (Cons sig sigAcc) st'

rewriteModule
  :: TypeRegistry
  -> PolyTargetMap
  -> Target
  -> Target
  -> Module
  -> SplitState
  -> Either String (Tuple Module SplitState)
rewriteModule reg polyTargets serverTarget defaultTarget m st0 = do
  let modPrefix = intercalate "." m.moduleName
  Tuple decls' st1 <- rewriteBinds reg polyTargets modPrefix serverTarget defaultTarget Map.empty m.decls st0
  let cleanDecls = map stripUsageBind decls'
  let declMods = collectModsInDecls cleanDecls
  let dataMods = collectModsInDataDecls m.dataDecls
  let foreignMods = foldl (\a (Tuple ann _) -> case ann.typ of
        Just ty -> collectModsInType a ty
        Nothing -> a
      ) Set.empty m.foreigns
  let reExportMods = Set.fromFoldable (map (\(Tuple rm _) -> rm) m.reExports)
  let neededMods = Set.delete m.moduleName (Set.union declMods (Set.union dataMods (Set.union foreignMods reExportMods)))
  let isPrimOrSelf im = im == m.moduleName || Array.index im 0 == Just "Prim"
  let keptExisting = Array.filter (\(Tuple _ im) -> isPrimOrSelf im || Set.member im neededMods) m.imports
  let keptSet = Set.fromFoldable (map (\(Tuple _ im) -> im) keptExisting)
  let addedImports = Array.filter (\im -> not (Set.member im keptSet)) (Array.fromFoldable neededMods)
  let imports' = keptExisting <> map (\im -> Tuple (emptyAnn m.sourceSpan) im) addedImports
  Right (Tuple (m { decls = cleanDecls, imports = imports' }) st1)

stripUsageAnn :: Ann -> Ann
stripUsageAnn a = a { usage = Nothing }

stripUsageBind :: Bind -> Bind
stripUsageBind = case _ of
  NonRec a ident e -> NonRec (stripUsageAnn a) ident (stripUsageExpr e)
  Rec grp -> Rec (map (\g -> g { ann = stripUsageAnn g.ann, expr = stripUsageExpr g.expr }) grp)

stripUsageBinder :: Binder -> Binder
stripUsageBinder = case _ of
  NullBinder a -> NullBinder (stripUsageAnn a)
  VarBinder a n -> VarBinder (stripUsageAnn a) n
  NamedBinder a n b -> NamedBinder (stripUsageAnn a) n (stripUsageBinder b)
  LiteralBinder a lit -> LiteralBinder (stripUsageAnn a) case lit of
    ArrayLiteral bs -> ArrayLiteral (map stripUsageBinder bs)
    ObjectLiteral fs -> ObjectLiteral (map (\(Tuple k b) -> Tuple k (stripUsageBinder b)) fs)
    other -> other
  ConstructorBinder a tn cn bs -> ConstructorBinder (stripUsageAnn a) tn cn (map stripUsageBinder bs)

stripUsageExpr :: Expr -> Expr
stripUsageExpr = case _ of
  Var a q -> Var (stripUsageAnn a) q
  Constructor a tn cn fs -> Constructor (stripUsageAnn a) tn cn fs
  Literal a lit -> Literal (stripUsageAnn a) case lit of
    ArrayLiteral xs -> ArrayLiteral (map stripUsageExpr xs)
    ObjectLiteral fs -> ObjectLiteral (map (\(Tuple k e) -> Tuple k (stripUsageExpr e)) fs)
    other -> other
  Accessor a f e -> Accessor (stripUsageAnn a) f (stripUsageExpr e)
  ObjectUpdate a b c us -> ObjectUpdate (stripUsageAnn a) (stripUsageExpr b) c (map (\(Tuple k e) -> Tuple k (stripUsageExpr e)) us)
  Abs a p e -> Abs (stripUsageAnn a) p (stripUsageExpr e)
  App a f x -> App (stripUsageAnn a) (stripUsageExpr f) (stripUsageExpr x)
  TypeApp a e t -> TypeApp (stripUsageAnn a) (stripUsageExpr e) t
  Case a scrs alts -> Case (stripUsageAnn a) (map stripUsageExpr scrs) (map stripAlt alts)
  Let a bs e -> Let (stripUsageAnn a) (map stripUsageBind bs) (stripUsageExpr e)
  where
  stripAlt (CaseAlternative bs res) =
    CaseAlternative (map stripUsageBinder bs) case res of
      Right e -> Right (stripUsageExpr e)
      Left gs -> Left (map (\(Tuple g e) -> Tuple (stripUsageExpr g) (stripUsageExpr e)) gs)

resolveDeclCallers
  :: PolyTargetMap
  -> String
  -> Target
  -> Target
  -> String
  -> Ann
  -> Expr
  -> { primary :: Target, callers :: Array Target }
resolveDeclCallers polyTargets modPrefix serverTarget fallback ident ann expr =
  let
    fromTy = ann.typ >>= extractReturnOnTarget serverTarget
    fromExprTy = exprAnn expr >>= _.typ >>= extractReturnOnTarget serverTarget
  in case fromTy of
    Just t -> { primary: t, callers: [ t ] }
    Nothing -> case fromExprTy of
      Just t -> { primary: t, callers: [ t ] }
      Nothing ->
        let
          k = if modPrefix == "" then ident else modPrefix <> "." <> ident
        in case Map.lookup k polyTargets of
          Just ts | not (Array.null ts) ->
            let primary = if Array.elem TargetBrowser ts then TargetBrowser else fromMaybe fallback (Array.head ts)
            in { primary, callers: ts }
          _ -> { primary: fallback, callers: [ fallback ] }

rewriteBinds
  :: TypeRegistry
  -> PolyTargetMap
  -> String
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Array Bind
  -> SplitState
  -> Either String (Tuple (Array Bind) SplitState)
rewriteBinds reg polyTargets modPrefix serverTarget currentTarget scope binds st0 = loop 0 Nil st0
  where
  n = Array.length binds
  loop i acc st
    | i >= n = Right (Tuple (Array.fromFoldable (List.reverse acc)) st)
    | otherwise = case Array.index binds i of
        Nothing -> Right (Tuple (Array.fromFoldable (List.reverse acc)) st)
        Just b -> case rewriteBindWithPoly reg polyTargets modPrefix serverTarget currentTarget scope b st of
          Left err -> Left err
          Right (Tuple b' st') -> loop (i + 1) (Cons b' acc) st'

rewriteBind
  :: TypeRegistry
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Bind
  -> SplitState
  -> Either String (Tuple Bind SplitState)
rewriteBind reg = rewriteBindWithPoly reg Map.empty ""

rewriteBindWithPoly
  :: TypeRegistry
  -> PolyTargetMap
  -> String
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Bind
  -> SplitState
  -> Either String (Tuple Bind SplitState)
rewriteBindWithPoly reg polyTargets modPrefix serverTarget currentTarget scope bind0 st0 = case bind0 of
  NonRec ann ident expr -> do
    let rc = resolveDeclCallers polyTargets modPrefix serverTarget currentTarget ident ann expr
    let prevCallers = st0.activeCallers
    Tuple expr' st1 <- rewriteExpr reg serverTarget rc.primary ident scope expr (st0 { activeCallers = rc.callers })
    Right (Tuple (NonRec ann ident expr') (st1 { activeCallers = prevCallers }))
  Rec group -> do
    let
      scope' = foldl
        (\sc g -> case g.ann.typ of
          Just t -> Map.insert g.ident t sc
          Nothing -> sc
        )
        scope
        group
    Tuple group' st1 <- loopRec group 0 [] st0 scope'
    Right (Tuple (Rec group') st1)
  where
  loopRec grp i acc st sc
    | i >= Array.length grp = Right (Tuple acc st)
    | otherwise = case Array.index grp i of
        Nothing -> Right (Tuple acc st)
        Just g ->
          let
            rc = resolveDeclCallers polyTargets modPrefix serverTarget currentTarget g.ident g.ann g.expr
            prevCallers = st.activeCallers
          in case rewriteExpr reg serverTarget rc.primary g.ident sc g.expr (st { activeCallers = rc.callers }) of
            Left err -> Left err
            Right (Tuple e' st') -> loopRec grp (i + 1) (Array.snoc acc (g { expr = e' })) (st' { activeCallers = prevCallers }) sc

preferBindingName :: String -> String -> String
preferBindingName parent localName =
  if localName == "" || String.take 1 localName == "$" || String.take 2 localName == "__" then parent
  else localName

extractCalleeName :: Expr -> Maybe String
extractCalleeName = go
  where
  isStdlibMod m = case Array.index m 0 of
    Just "Prim" -> true
    Just "Control" -> true
    Just "Effect" -> true
    Just "Octo" -> true
    Just "Data" -> true
    Just "Prelude" -> true
    _ -> false
  go (App _ fn _) = go fn
  go (Abs _ _ body) = go body
  go (Var _ (Qualified mMod ident)) =
    if ident == "" || String.take 1 ident == "$" || String.take 2 ident == "__" then Nothing
    else case mMod of
      Just m | isStdlibMod m -> Nothing
      _ -> Just ident
  go _ = Nothing

inferEndpointName :: String -> Expr -> String
inferEndpointName encName body =
  if encName /= "" && encName /= "main" then encName
  else case extractCalleeName body of
    Just callee -> callee
    Nothing -> encName

rewriteExpr
  :: TypeRegistry
  -> Target
  -> Target
  -> String
  -> Map String CoreFnType
  -> Expr
  -> SplitState
  -> Either String (Tuple Expr SplitState)
rewriteExpr reg serverTarget currentTarget encName scope expr st0 = case expr of
  App appAnn fnExpr bodyExpr ->
    case matchCallStreamOn serverTarget currentTarget appAnn fnExpr bodyExpr of
      Just sm -> do
        let sp = appAnn.sourceSpan
        let site = formatSite sp
        let
          effCallers =
            if isJust (appAnn.typ >>= extractOnTypeWithServer serverTarget) || Array.null st0.activeCallers then
              [ sm.fromTarget ]
            else
              st0.activeCallers
          isPub = Array.elem TargetBrowser effCallers
          isInt = Array.any (_ /= TargetBrowser) effCallers
          prevCallers = st0.activeCallers
        if Array.all (_ == sm.toTarget) effCallers then do
          -- Same-runtime callStream: execute directly in-process with zero IPC!
          Tuple prodTransformed st1 <- rewriteExpr reg serverTarget sm.toTarget encName scope sm.producerExpr (st0 { activeCallers = [ sm.toTarget ] })
          Tuple consTransformed st2 <- rewriteExpr reg serverTarget sm.fromTarget encName scope sm.consumerExpr (st1 { activeCallers = prevCallers })
          case fnExpr of
            App fAnn headFn _ ->
              Right (Tuple (App appAnn (App fAnn headFn prodTransformed) consTransformed) st2)
            _ ->
              Right (Tuple (App appAnn fnExpr consTransformed) st2)
        else if sm.toTarget == TargetBrowser then
          Left (site <> ": error [OctoPlacementError]: cannot call Browser from " <> targetName sm.fromTarget <> " in streaming RPC")
        else if isPub && not (canServePublicGateway sm.toTarget) then
          Left (site <> ": error [OctoPlacementError]: Browser can only stream from public gateway targets (" <> publicGatewayWhitelistLabel <> "), not @" <> targetName sm.toTarget)
        else do
          Tuple prodTransformed st1 <- rewriteExpr reg serverTarget sm.toTarget encName scope sm.producerExpr (st0 { activeCallers = [ sm.toTarget ] })
          Tuple consTransformed st2 <- rewriteExpr reg serverTarget sm.fromTarget encName scope sm.consumerExpr (st1 { activeCallers = prevCallers })
          let captures = analyzeCaptures scope prodTransformed
          validateCaptures reg site sm.toTarget captures
          case validateWireType reg sm.chunkTy of
            Left err ->
              Left (site <> ": error [OctoWireError]: in callStream @" <> targetName sm.toTarget <> ", stream chunk cannot be serialized: " <> err)
            Right _ -> do
              let
                nextInt = fromMaybe 1 (Map.lookup sm.toTarget st2.nextOpByTarget)
                nextPub = fromMaybe 1 (Map.lookup sm.toTarget st2.nextPubOpByTarget)
                opId = if isPub && isInt then max nextInt nextPub else if isPub then nextPub else nextInt
                liftedProd = stripUsageExpr (rewriteFieldCaptures captures prodTransformed)
                ep =
                  { target: sm.toTarget
                  , caller: if isPub then TargetBrowser else sm.fromTarget
                  , opId
                  , name: inferEndpointName encName prodTransformed
                  , isPublic: isPub
                  , isInternal: isInt
                  , isStream: true
                  , isForget: false
                  , site
                  , span: sp
                  , captures
                  , retTy: sm.chunkTy
                  , body: liftedProd
                  }
              Tuple rpcExpr cs' <- buildClientStreamRpcExpr reg sp (if isPub then TargetBrowser else sm.fromTarget) sm.toTarget opId site captures sm.chunkTy consTransformed st2.codecs
              let
                st3 = st2
                  { nextOpByTarget =
                      if isInt then Map.insert sm.toTarget (opId + 1) st2.nextOpByTarget
                      else st2.nextOpByTarget
                  , nextPubOpByTarget =
                      if isPub then Map.insert sm.toTarget (opId + 1) st2.nextPubOpByTarget
                      else st2.nextPubOpByTarget
                  , endpoints = Array.snoc st2.endpoints ep
                  , edges = foldl (\es c -> if c == sm.toTarget then es else Set.insert (Tuple c sm.toTarget) es) st2.edges effCallers
                  , codecs = cs'
                  }
              Right (Tuple rpcExpr st3)
      Nothing -> case matchCallAndForget serverTarget currentTarget appAnn fnExpr bodyExpr of
        Just fm -> do
          let sp = appAnn.sourceSpan
          let site = formatSite sp
          let
            effCallers =
              if isJust (appAnn.typ >>= extractOnTypeWithServer serverTarget) || Array.null st0.activeCallers then
                [ fm.fromTarget ]
              else
                st0.activeCallers
            prevCallers = st0.activeCallers
          if Array.elem TargetBrowser effCallers || fm.toTarget == TargetBrowser then
            Left (site <> ": error [OctoPlacementError]: callAndForget is server-to-server only (use callAndForgetFor for Browser)")
          else if Array.all (_ == fm.toTarget) effCallers then do
            Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget fm.toTarget encName scope bodyExpr (st0 { activeCallers = [ fm.toTarget ] })
            Right (Tuple bodyTransformed (st1 { activeCallers = prevCallers }))
          else do
            Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget fm.toTarget encName scope bodyExpr (st0 { activeCallers = [ fm.toTarget ] })
            let st1' = st1 { activeCallers = prevCallers }
            let captures = analyzeCaptures scope bodyTransformed
            validateCaptures reg site fm.toTarget captures
            let
              opId = fromMaybe 1 (Map.lookup fm.toTarget st1'.nextOpByTarget)
              liftedBody = stripUsageExpr (rewriteFieldCaptures captures bodyTransformed)
              ep =
                { target: fm.toTarget
                , caller: fm.fromTarget
                , opId
                , name: inferEndpointName encName bodyTransformed
                , isPublic: false
                , isInternal: true
                , isStream: false
                , isForget: true
                , site
                , span: sp
                , captures
                , retTy: CFUnit
                , body: liftedBody
                }
            Tuple rpcExpr cs' <- buildClientForgetRpcExpr reg sp fm.fromTarget fm.toTarget opId site captures st1'.codecs
            let
              st2 = st1'
                { nextOpByTarget = Map.insert fm.toTarget (opId + 1) st1'.nextOpByTarget
                , endpoints = Array.snoc st1'.endpoints ep
                , edges = foldl (\es c -> if c == fm.toTarget then es else Set.insert (Tuple c fm.toTarget) es) st1'.edges effCallers
                , codecs = cs'
                }
            Right (Tuple rpcExpr st2)
        Nothing -> case matchCallAndForgetFor serverTarget currentTarget appAnn fnExpr bodyExpr of
          Just bfm -> do
            let sp = appAnn.sourceSpan
            let site = formatSite sp
            if bfm.fromTarget == TargetBrowser then
              Left (site <> ": error [OctoPlacementError]: callAndForgetFor cannot be invoked from @Browser; call @Server first")
            else do
              Tuple audTransformed st1 <- rewriteExpr reg serverTarget bfm.fromTarget encName scope bfm.audienceExpr st0
              Tuple bodyTransformed st2 <- rewriteExpr reg serverTarget TargetBrowser encName scope bodyExpr st1
              let captures = analyzeCaptures scope bodyTransformed
              validateCaptures reg site TargetBrowser captures
              let
                pushId = st2.nextBrowserPushId
                liftedBody = stripUsageExpr (rewriteFieldCaptures captures bodyTransformed)
                bp =
                  { pushId
                  , caller: bfm.fromTarget
                  , site
                  , span: sp
                  , captures
                  , body: liftedBody
                  }
              Tuple pushExpr cs' <- buildBrowserPushExpr reg sp bfm.fromTarget audTransformed pushId captures st2.codecs
              let
                st3 = st2
                  { nextBrowserPushId = pushId + 1
                  , browserPushEndpoints = Array.snoc st2.browserPushEndpoints bp
                  , codecs = cs'
                  }
              Right (Tuple pushExpr st3)
          Nothing -> case matchChannelPush serverTarget currentTarget appAnn fnExpr bodyExpr of
            Just pm -> do
              let sp = appAnn.sourceSpan
              let site = formatSite sp
              if pm.fromTarget == TargetBrowser then
                Left (site <> ": error [OctoPlacementError]: Channel push cannot be invoked from @Browser; call @Server first")
              else case validateWireType reg pm.valTy of
                Left err ->
                  Left (site <> ": error [OctoWireError]: in Channel push, payload cannot be serialized: " <> err)
                Right _ -> do
                  Tuple chanT st1 <- rewriteExpr reg serverTarget pm.fromTarget encName scope pm.chanExpr st0
                  Tuple audT st2 <- rewriteExpr reg serverTarget pm.fromTarget encName scope pm.audienceExpr st1
                  Tuple valT st3 <- rewriteExpr reg serverTarget pm.fromTarget encName scope bodyExpr st2
                  Tuple pushExpr cs' <- buildChannelPushExpr reg sp pm.fromTarget chanT audT valT pm.valTy st3.codecs
                  let tKey = canonicalTypeKey reg pm.valTy
                  let st4 = st3 { codecs = cs', channelTypeKeys = Set.insert tKey st3.channelTypeKeys }
                  Right (Tuple pushExpr st4)
            Nothing -> case matchChannelSubscribe fnExpr bodyExpr of
              Just subM -> do
                let sp = appAnn.sourceSpan
                let site = formatSite sp
                case validateWireType reg subM.valTy of
                  Left err ->
                    Left (site <> ": error [OctoWireError]: in Channel subscribe, payload cannot be deserialized: " <> err)
                  Right _ -> do
                    Tuple chanT st1 <- rewriteExpr reg serverTarget TargetBrowser encName scope subM.chanExpr st0
                    Tuple handlerT st2 <- rewriteExpr reg serverTarget TargetBrowser encName scope bodyExpr st1
                    Tuple subExpr cs' <- buildChannelSubscribeExpr reg sp chanT handlerT subM.valTy st2.codecs
                    let tKey = canonicalTypeKey reg subM.valTy
                    let st3 = st2 { codecs = cs', channelTypeKeys = Set.insert tKey st2.channelTypeKeys }
                    Right (Tuple subExpr st3)
              Nothing -> case matchCallOn serverTarget currentTarget appAnn fnExpr bodyExpr of
                Just match -> do
                  let sp = appAnn.sourceSpan
                  let site = formatSite sp
                  let
                    effCallers =
                      if isJust (appAnn.typ >>= extractOnTypeWithServer serverTarget) || Array.null st0.activeCallers then
                        [ match.fromTarget ]
                      else
                        st0.activeCallers
                    isPub = Array.elem TargetBrowser effCallers
                    isInt = Array.any (_ /= TargetBrowser) effCallers
                    prevCallers = st0.activeCallers
                  -- Same-runtime call: execute directly in-process with zero IPC!
                  if Array.all (_ == match.toTarget) effCallers then do
                    Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget match.toTarget encName scope bodyExpr (st0 { activeCallers = [ match.toTarget ] })
                    Right (Tuple bodyTransformed (st1 { activeCallers = prevCallers }))
                  -- Static placement security check: forbid calling Browser in sync RPC,
                  -- and restrict untrusted Browser callers to whitelisted public gateway targets.
                  else if match.toTarget == TargetBrowser then
                    Left (site <> ": error [OctoPlacementError]: cannot call Browser from " <> targetName match.fromTarget <> " in synchronous RPC")
                  else if isPub && not (canServePublicGateway match.toTarget) then
                    Left (site <> ": error [OctoPlacementError]: Browser can only call public gateway targets (" <> publicGatewayWhitelistLabel <> "), not @" <> targetName match.toTarget)
                  else do
                    -- 1. Bottom-up: transform inner body under `match.toTarget` first (enables arbitrary nested mesh!)
                    Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget match.toTarget encName scope bodyExpr (st0 { activeCallers = [ match.toTarget ] })
                    let st1' = st1 { activeCallers = prevCallers }
                    -- 2. Analyze free local variables with deep field-projection narrowing
                    let captures = analyzeCaptures scope bodyTransformed
                    -- 3. Validate wire serializability for every capture and return type
                    validateCaptures reg site match.toTarget captures
                    case validateWireType reg match.retTy of
                      Left err ->
                        Left (site <> ": error [OctoWireError]: in call @" <> targetName match.toTarget <> ", return value cannot be serialized: " <> err)
                      Right _ -> do
                        -- Reserve op_id = 0 for built-in ping/healthcheck; user endpoints start at 1.
                        let
                          nextInt = fromMaybe 1 (Map.lookup match.toTarget st1'.nextOpByTarget)
                          nextPub = fromMaybe 1 (Map.lookup match.toTarget st1'.nextPubOpByTarget)
                          opId = if isPub && isInt then max nextInt nextPub else if isPub then nextPub else nextInt
                          liftedBody = stripUsageExpr (rewriteFieldCaptures captures bodyTransformed)
                          callerPrimary = if isPub then TargetBrowser else match.fromTarget
                          ep =
                            { target: match.toTarget
                            , caller: callerPrimary
                            , opId
                            , name: inferEndpointName encName bodyTransformed
                            , isPublic: isPub
                            , isInternal: isInt
                            , isStream: false
                            , isForget: false
                            , site
                            , span: sp
                            , captures
                            , retTy: match.retTy
                            , body: liftedBody
                            }
                        Tuple rpcExpr cs' <- buildClientRpcExpr reg sp callerPrimary match.toTarget opId site captures match.retTy st1'.codecs
                        let
                          st2 = st1'
                            { nextOpByTarget =
                                if isInt then Map.insert match.toTarget (opId + 1) st1'.nextOpByTarget
                                else st1'.nextOpByTarget
                            , nextPubOpByTarget =
                                if isPub then Map.insert match.toTarget (opId + 1) st1'.nextPubOpByTarget
                                else st1'.nextPubOpByTarget
                            , endpoints = Array.snoc st1'.endpoints ep
                            , edges = foldl (\es c -> if c == match.toTarget then es else Set.insert (Tuple c match.toTarget) es) st1'.edges effCallers
                            , codecs = cs'
                            }
                        Right (Tuple rpcExpr st2)
                Nothing -> case matchCallOnAff serverTarget currentTarget appAnn fnExpr bodyExpr of
                  Just am -> do
                    let sp = appAnn.sourceSpan
                    let site = formatSite sp
                    let
                      effCallers = if Array.null st0.activeCallers then [ am.fromTarget ] else st0.activeCallers
                      isPub = Array.elem TargetBrowser effCallers
                      isInt = Array.any (_ /= TargetBrowser) effCallers
                      prevCallers = st0.activeCallers
                    if Array.all (_ == am.toTarget) effCallers then do
                      -- Same-runtime callAff: execute directly in-process with zero IPC!
                      Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget am.toTarget encName scope bodyExpr (st0 { activeCallers = [ am.toTarget ] })
                      Right (Tuple (App appAnn fnExpr bodyTransformed) (st1 { activeCallers = prevCallers }))
                    else if am.toTarget == TargetBrowser then
                      Left (site <> ": error [OctoPlacementError]: cannot call Browser from " <> targetName am.fromTarget <> " in callAff")
                    else if isPub && not (canServePublicGateway am.toTarget) then
                      Left (site <> ": error [OctoPlacementError]: Browser can only call public gateway targets (" <> publicGatewayWhitelistLabel <> "), not @" <> targetName am.toTarget)
                    else do
                      Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget am.toTarget encName scope bodyExpr (st0 { activeCallers = [ am.toTarget ] })
                      let st1' = st1 { activeCallers = prevCallers }
                      let captures = analyzeCaptures scope bodyTransformed
                      validateCaptures reg site am.toTarget captures
                      case validateWireType reg am.retTy of
                        Left err ->
                          Left (site <> ": error [OctoWireError]: in callAff @" <> targetName am.toTarget <> ", return value cannot be serialized: " <> err)
                        Right _ -> do
                          let
                            nextInt = fromMaybe 1 (Map.lookup am.toTarget st1'.nextOpByTarget)
                            nextPub = fromMaybe 1 (Map.lookup am.toTarget st1'.nextPubOpByTarget)
                            opId = if isPub && isInt then max nextInt nextPub else if isPub then nextPub else nextInt
                            liftedBody = stripUsageExpr (rewriteFieldCaptures captures bodyTransformed)
                            callerPrimary = if isPub then TargetBrowser else am.fromTarget
                            ep =
                              { target: am.toTarget
                              , caller: callerPrimary
                              , opId
                              , name: inferEndpointName encName bodyTransformed
                              , isPublic: isPub
                              , isInternal: isInt
                              , isStream: false
                              , isForget: false
                              , site
                              , span: sp
                              , captures
                              , retTy: am.retTy
                              , body: liftedBody
                              }
                          Tuple rpcExpr cs' <- buildClientRpcAffExpr reg sp callerPrimary am.toTarget am.mTy am.dictExpr opId site captures am.retTy st1'.codecs
                          let
                            st2 = st1'
                              { nextOpByTarget =
                                  if isInt then Map.insert am.toTarget (opId + 1) st1'.nextOpByTarget
                                  else st1'.nextOpByTarget
                              , nextPubOpByTarget =
                                  if isPub then Map.insert am.toTarget (opId + 1) st1'.nextPubOpByTarget
                                  else st1'.nextPubOpByTarget
                              , endpoints = Array.snoc st1'.endpoints ep
                              , edges = foldl (\es c -> if c == am.toTarget then es else Set.insert (Tuple c am.toTarget) es) st1'.edges effCallers
                              , codecs = cs'
                              }
                          Right (Tuple rpcExpr st2)
                  Nothing -> do
                    Tuple fn' st1 <- rewriteExpr reg serverTarget currentTarget encName scope fnExpr st0
                    Tuple arg' st2 <- rewriteExpr reg serverTarget currentTarget encName scope bodyExpr st1
                    Right (Tuple (App appAnn fn' arg') st2)

  Abs ann param body -> do
    let
      scope' = case ann.typ of
        Just (CFFunc args _) -> case Array.index args 0 of
          Just pty -> Map.insert param pty scope
          Nothing -> scope
        _ -> scope
    Tuple body' st1 <- rewriteExpr reg serverTarget currentTarget encName scope' body st0
    Right (Tuple (Abs ann param body') st1)

  TypeApp ann inner ty -> do
    Tuple inner' st1 <- rewriteExpr reg serverTarget currentTarget encName scope inner st0
    Right (Tuple (TypeApp ann inner' ty) st1)

  Accessor ann field inner -> do
    Tuple inner' st1 <- rewriteExpr reg serverTarget currentTarget encName scope inner st0
    Right (Tuple (Accessor ann field inner') st1)

  ObjectUpdate ann base copy updates -> do
    Tuple base' st1 <- rewriteExpr reg serverTarget currentTarget encName scope base st0
    Tuple updates' st2 <- rewritePairs reg serverTarget currentTarget encName scope updates st1
    Right (Tuple (ObjectUpdate ann base' copy updates') st2)

  Literal ann lit -> case lit of
    ArrayLiteral xs -> do
      Tuple xs' st1 <- rewriteExprArray reg serverTarget currentTarget encName scope xs st0
      Right (Tuple (Literal ann (ArrayLiteral xs')) st1)
    ObjectLiteral fs -> do
      Tuple fs' st1 <- rewritePairs reg serverTarget currentTarget encName scope fs st0
      Right (Tuple (Literal ann (ObjectLiteral fs')) st1)
    other -> Right (Tuple (Literal ann other) st0)

  Case ann scrs alts -> do
    Tuple scrs' st1 <- rewriteExprArray reg serverTarget currentTarget encName scope scrs st0
    Tuple alts' st2 <- rewriteAlts reg serverTarget currentTarget encName scope alts st1
    Right (Tuple (Case ann scrs' alts') st2)

  Let ann binds body -> do
    Tuple3 binds' scope' st1 <- rewriteLetBinds reg serverTarget currentTarget encName scope binds st0
    Tuple body' st2 <- rewriteExpr reg serverTarget currentTarget encName scope' body st1
    Right (Tuple (Let ann binds' body') st2)

  other -> Right (Tuple other st0)

rewriteLetBinds
  :: TypeRegistry
  -> Target
  -> Target
  -> String
  -> Map String CoreFnType
  -> Array Bind
  -> SplitState
  -> Either String (Tuple3 (Array Bind) (Map String CoreFnType) SplitState)
rewriteLetBinds reg serverTarget currentTarget encName scope0 binds st0 = loop 0 [] scope0 st0
  where
  n = Array.length binds
  loop i acc sc st
    | i >= n = Right (Tuple3 acc sc st)
    | otherwise = case Array.index binds i of
        Nothing -> Right (Tuple3 acc sc st)
        Just b -> case b of
          NonRec ann ident e -> case rewriteExpr reg serverTarget currentTarget (preferBindingName encName ident) sc e st of
            Left err -> Left err
            Right (Tuple e' st') ->
              let
                sc' = case ann.typ of
                  Just t -> Map.insert ident t sc
                  Nothing -> sc
              in
                loop (i + 1) (Array.snoc acc (NonRec ann ident e')) sc' st'
          Rec grp ->
            let
              sc' = foldl
                (\m g -> case g.ann.typ of
                  Just t -> Map.insert g.ident t m
                  Nothing -> m
                )
                sc
                grp
            in case rewriteBind reg serverTarget currentTarget sc' b st of
              Left err -> Left err
              Right (Tuple b' st') -> loop (i + 1) (Array.snoc acc b') sc' st'

data Tuple3 a b c = Tuple3 a b c

rewriteExprArray
  :: TypeRegistry
  -> Target
  -> Target
  -> String
  -> Map String CoreFnType
  -> Array Expr
  -> SplitState
  -> Either String (Tuple (Array Expr) SplitState)
rewriteExprArray reg serverTarget currentTarget encName scope xs st0 = loop 0 [] st0
  where
  n = Array.length xs
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index xs i of
        Nothing -> Right (Tuple acc st)
        Just x -> case rewriteExpr reg serverTarget currentTarget encName scope x st of
          Left err -> Left err
          Right (Tuple x' st') -> loop (i + 1) (Array.snoc acc x') st'

rewritePairs
  :: TypeRegistry
  -> Target
  -> Target
  -> String
  -> Map String CoreFnType
  -> Array (Tuple String Expr)
  -> SplitState
  -> Either String (Tuple (Array (Tuple String Expr)) SplitState)
rewritePairs reg serverTarget currentTarget encName scope pairs st0 = loop 0 [] st0
  where
  n = Array.length pairs
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index pairs i of
        Nothing -> Right (Tuple acc st)
        Just (Tuple k e) -> case rewriteExpr reg serverTarget currentTarget encName scope e st of
          Left err -> Left err
          Right (Tuple e' st') -> loop (i + 1) (Array.snoc acc (Tuple k e')) st'

rewriteAlts
  :: TypeRegistry
  -> Target
  -> Target
  -> String
  -> Map String CoreFnType
  -> Array CaseAlternative
  -> SplitState
  -> Either String (Tuple (Array CaseAlternative) SplitState)
rewriteAlts reg serverTarget currentTarget encName scope alts st0 = loop 0 [] st0
  where
  n = Array.length alts
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index alts i of
        Nothing -> Right (Tuple acc st)
        Just (CaseAlternative bs res) ->
          let sc' = foldl collectBinderTypes scope bs
          in case res of
            Right body -> case rewriteExpr reg serverTarget currentTarget encName sc' body st of
              Left err -> Left err
              Right (Tuple body' st') ->
                loop (i + 1) (Array.snoc acc (CaseAlternative bs (Right body'))) st'
            Left gs -> case rewriteGuards reg serverTarget currentTarget encName sc' gs st of
              Left err -> Left err
              Right (Tuple gs' st') ->
                loop (i + 1) (Array.snoc acc (CaseAlternative bs (Left gs'))) st'

rewriteGuards
  :: TypeRegistry
  -> Target
  -> Target
  -> String
  -> Map String CoreFnType
  -> Array (Tuple Expr Expr)
  -> SplitState
  -> Either String (Tuple (Array (Tuple Expr Expr)) SplitState)
rewriteGuards reg serverTarget currentTarget encName scope gs st0 = loop 0 [] st0
  where
  n = Array.length gs
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index gs i of
        Nothing -> Right (Tuple acc st)
        Just (Tuple g e) -> do
          Tuple g' st1 <- rewriteExpr reg serverTarget currentTarget encName scope g st
          Tuple e' st2 <- rewriteExpr reg serverTarget currentTarget encName scope e st1
          loop (i + 1) (Array.snoc acc (Tuple g' e')) st2

validateCaptures :: TypeRegistry -> String -> Target -> Array Capture -> Either String Unit
validateCaptures reg site toTarget caps = loop 0
  where
  n = Array.length caps
  loop i
    | i >= n = Right unit
    | otherwise = case Array.index caps i of
        Nothing -> Right unit
        Just cap -> case validateWireType reg (captureType cap) of
          Left err ->
            Left (site <> ": error [OctoWireError]: in call @" <> targetName toTarget <> ", captured variable '" <> captureDisplayName cap <> "' cannot be serialized: " <> err)
          Right _ -> loop (i + 1)

isStdlibOrOctoMod :: ModuleName -> Boolean
isStdlibOrOctoMod mn = case Array.index mn 0 of
  Just "Data" -> true
  Just "Control" -> true
  Just "Effect" -> true
  Just "Prelude" -> true
  Just "Record" -> true
  Just "Partial" -> true
  Just "Unsafe" -> true
  Just "Safe" -> true
  Just "Type" -> true
  Just "Prim" -> true
  Just "Foreign" -> true
  Just "JS" -> true
  Just "Octo" ->
    -- Keep synthesized Octo.Gen.* workers sliced cleanly; keep Octo/Octo.Wire/Octo.Runtime/Octo.Transport intact
    Array.index mn 1 /= Just "Gen"
  _ -> false

indexModBinds :: Module -> Map String Bind
indexModBinds m = foldl indexBind Map.empty m.decls
  where
  indexBind :: Map String Bind -> Bind -> Map String Bind
  indexBind acc b = case b of
    NonRec _ ident _ -> Map.insert ident b acc
    Rec grp -> foldl (\a g -> Map.insert g.ident (NonRec g.ann g.ident g.expr) a) acc grp

buildBindIndex :: Map String Module -> Map String (Map String Bind)
buildBindIndex allMods =
  foldl
    (\acc m -> Map.insert (modKeyOf m.moduleName) (indexModBinds m) acc)
    Map.empty
    (Map.values allMods)

modLevelReach
  :: Map String Module
  -> Map String (Array String)
  -> Array String
  -> Set String
modLevelReach allMods ffiDeps roots =
  let
    seed0 = List.fromFoldable roots
    seed = if Map.member "Record.Unsafe" allMods then Cons "Record.Unsafe" seed0 else seed0
  in go Set.empty seed
  where
  go visited = case _ of
    Nil -> visited
    Cons mk tail ->
      if Set.member mk visited then go visited tail
      else case Map.lookup mk allMods of
        Nothing -> go visited tail
        Just m ->
          let
            visited' = Set.insert mk visited
            q1 = foldl
              (\q (Tuple _ im) ->
                let ik = modKeyOf im
                in if Set.member ik visited' || not (Map.member ik allMods) then q else Cons ik q
              )
              tail
              m.imports
            q2 = case Map.lookup mk ffiDeps of
              Nothing -> q1
              Just ds -> foldl (\q d -> if Set.member d visited' || not (Map.member d allMods) then q else Cons d q) q1 ds
          in go visited' q2

-- | Declaration-level reachability slicing per target!
-- | O(D + E) List-worklist BFS with pre-indexed bindings, flat String module & ADT keys,
-- | shared visited ADT set (zero redundant inserts), and identity fast path for untrimmed modules.
sliceForTarget
  :: Map String { modKey :: String, ctors :: Array { ctorName :: String, fieldTypes :: Array CoreFnType } }
  -> Map String (Array String)
  -> Map String Module
  -> Map String (Map String Bind)
  -> Array (Tuple String String)
  -> { modules :: Array Module, trimmedKeys :: Set String }
sliceForTarget adtsByStrKey ffiModDeps allMods bindIndex roots =
  let
    reached = bfs Set.empty Set.empty Set.empty (List.fromFoldable roots)
    directModKeys =
      foldl (\s (Tuple mk _) -> Set.insert mk s)
        (foldl (\s fqnKey -> case fqnStrModKey fqnKey of
          Just mk -> Set.insert mk s
          Nothing -> s
        ) Set.empty reached.adts)
        reached.decls

    -- Expand transitive stdlib imports (including Record.Unsafe for PBO record rules)
    seedStdlib =
      let
        ru = "Record.Unsafe"
        base = foldl
          (\acc mk -> case Map.lookup mk allMods of
            Just m | isStdlibOrOctoMod m.moduleName -> Cons mk acc
            _ -> acc
          )
          Nil
          directModKeys
      in
        if Map.member ru allMods then Cons ru base else base
    fullStdlibMods = expandStdlibImports Set.empty seedStdlib
    reachedModKeys = Set.union directModKeys fullStdlibMods

    trimStep acc mk = case Map.lookup mk allMods of
      Nothing -> acc
      Just m ->
        if isStdlibOrOctoMod m.moduleName then
          let
            m' = m { imports = Array.filter (\(Tuple _ im) -> let ik = modKeyOf im in Set.member ik reachedModKeys && Map.member ik allMods) m.imports }
          in acc { mods = Cons m' acc.mods }
        else
          let
            countBindItems :: Array Bind -> Int
            countBindItems = foldl (\n b -> case b of
              NonRec _ _ _ -> n + 1
              Rec grp -> n + Array.length grp
            ) 0
            keptDecls = Array.mapMaybe (filterBindKept mk reached.decls) m.decls
            keptForeigns = Array.filter (\(Tuple _ fn) -> Set.member (Tuple mk fn) reached.decls) m.foreigns
            keptDataDecls = Array.filter (\d -> Set.member (mk <> "." <> d.name) reached.adts || anyCtorKept mk d reached.decls) m.dataDecls
            fullyKept =
              countBindItems keptDecls == countBindItems m.decls
                && Array.length keptForeigns == Array.length m.foreigns
                && Array.length keptDataDecls == Array.length m.dataDecls
            keptReExports = Array.mapMaybe
              (\(Tuple rm names) ->
                let rmk = modKeyOf rm
                in if not (Set.member rmk reachedModKeys) then Nothing
                else if isStdlibOrOctoMod rm then Just (Tuple rm names)
                else
                  let names' = Array.filter (\n -> Set.member (Tuple rmk n) reached.decls) names
                  in if Array.null names' then Nothing else Just (Tuple rm names')
              )
              m.reExports
          in
            if fullyKept then
              let
                keptImports = Array.filter (\(Tuple _ im) -> let ik = modKeyOf im in Set.member ik reachedModKeys && Map.member ik allMods) m.imports
                importsDropped = Array.any (\(Tuple _ im) -> Array.index im 0 /= Just "Prim" && im /= m.moduleName && not (Set.member (modKeyOf im) reachedModKeys)) m.imports
                reExportsDropped = Array.length keptReExports /= Array.length m.reExports
                m' = m { imports = keptImports, reExports = keptReExports }
                trimmed' = if importsDropped || reExportsDropped then Set.insert mk acc.trimmed else acc.trimmed
              in { mods: Cons m' acc.mods, trimmed: trimmed' }
            else
              let
                keptNames = foldl collectBindNames Set.empty keptDecls
                keptForeignNames = Set.fromFoldable (map (\(Tuple _ fn) -> fn) keptForeigns)
                allKeptNames = Set.union keptNames keptForeignNames
                keptExports = Array.fromFoldable allKeptNames
                refMods = Set.delete m.moduleName (Set.union (collectModsInDecls keptDecls) (collectModsInDataDecls keptDataDecls))
                keptImports = map (\im -> Tuple (emptyAnn m.sourceSpan) im)
                  (Array.filter (\im -> let ik = modKeyOf im in Set.member ik reachedModKeys && Map.member ik allMods) (Array.fromFoldable refMods))
                m' = m
                  { decls = keptDecls
                  , foreigns = keptForeigns
                  , exports = keptExports
                  , imports = keptImports
                  , reExports = keptReExports
                  , dataDecls = keptDataDecls
                  }
              in
                { mods: Cons m' acc.mods
                , trimmed: Set.insert mk acc.trimmed
                }

    finalAcc = foldl trimStep { mods: Nil, trimmed: Set.empty } reachedModKeys
  in
    { modules: Array.fromFoldable (List.reverse finalAcc.mods)
    , trimmedKeys: finalAcc.trimmed
    }
  where
  expandStdlibImports :: Set String -> List String -> Set String
  expandStdlibImports visited = case _ of
    Nil -> visited
    Cons head tail ->
      if Set.member head visited then expandStdlibImports visited tail
      else
        let
          visited' = Set.insert head visited
          nextQueue = case Map.lookup head allMods of
            Nothing -> tail
            Just m ->
              foldl
                (\q (Tuple _ im) ->
                  let ik = modKeyOf im
                  in if isStdlibOrOctoMod im && Map.member ik allMods && not (Set.member ik visited') then Cons ik q else q
                )
                tail
                m.imports
        in
          expandStdlibImports visited' nextQueue

  filterBindKept :: String -> Set (Tuple String String) -> Bind -> Maybe Bind
  filterBindKept mk kept = case _ of
    b@(NonRec _ ident _) -> if Set.member (Tuple mk ident) kept then Just b else Nothing
    Rec grp ->
      let grp' = Array.filter (\g -> Set.member (Tuple mk g.ident) kept) grp
      in if Array.null grp' then Nothing else Just (Rec grp')

  collectBindNames :: Set String -> Bind -> Set String
  collectBindNames acc = case _ of
    NonRec _ ident _ -> Set.insert ident acc
    Rec grp -> foldl (\a g -> Set.insert g.ident a) acc grp

  anyCtorKept :: String -> DataDecl -> Set (Tuple String String) -> Boolean
  anyCtorKept mk d kept = Array.any (\c -> Set.member (Tuple mk c.name) kept) d.constructors

  fqnStrModKey :: String -> Maybe String
  fqnStrModKey fqn = case String.lastIndexOf (Pattern ".") fqn of
    Just idx | idx > 0 -> Just (String.take idx fqn)
    _ -> Nothing

  pushAllModRoots :: List (Tuple String String) -> String -> List (Tuple String String)
  pushAllModRoots q0 mk = case Map.lookup mk allMods of
    Nothing -> q0
    Just m ->
      let
        q1 = foldl (\q b -> case b of
          NonRec _ ident _ -> Cons (Tuple mk ident) q
          Rec grp -> foldl (\qq g -> Cons (Tuple mk g.ident) qq) q grp
        ) q0 m.decls
        q2 = foldl (\q (Tuple _ fn) -> Cons (Tuple mk fn) q) q1 m.foreigns
        q3 = foldl (\q (Tuple _ ns) -> foldl (\qq n -> Cons (Tuple mk n) qq) q ns) q2 m.reExports
      in q3

  expandNewAdts
    :: Set String
    -> List (Tuple String String)
    -> List String
    -> { visAdts :: Set String, queue :: List (Tuple String String) }
  expandNewAdts visAdts q = case _ of
    Nil -> { visAdts, queue: q }
    Cons fqnKey rest ->
      if Set.member fqnKey visAdts then expandNewAdts visAdts q rest
      else
        let
          visAdts' = Set.insert fqnKey visAdts
        in case Map.lookup fqnKey adtsByStrKey of
          Nothing -> expandNewAdts visAdts' q rest
          Just entry ->
            let
              q' = foldl (\acc c -> Cons (Tuple entry.modKey c.ctorName) acc) q entry.ctors
              fieldAdts = foldl
                (\s c -> foldl (\s2 ft -> collectDirectTypeAdtsStrInto s2 ft) s c.fieldTypes)
                Set.empty
                entry.ctors
              rest' = foldl (\l a -> if Set.member a visAdts' then l else Cons a l) rest fieldAdts
            in
              expandNewAdts visAdts' q' rest'

  bfs
    :: Set (Tuple String String)
    -> Set String
    -> Set String
    -> List (Tuple String String)
    -> { decls :: Set (Tuple String String), adts :: Set String }
  bfs visDecls visAdts visFfiMods = case _ of
    Nil -> { decls: visDecls, adts: visAdts }
    Cons key@(Tuple mk ident) tail ->
      if Set.member key visDecls then
        bfs visDecls visAdts visFfiMods tail
      else
        let
          visDecls1 = Set.insert key visDecls
          Tuple visFfiMods1 qWithFfi =
            if Set.member mk visFfiMods then Tuple visFfiMods tail
            else case Map.lookup mk ffiModDeps of
              Nothing -> Tuple (Set.insert mk visFfiMods) tail
              Just depMods -> Tuple (Set.insert mk visFfiMods) (foldl pushAllModRoots tail depMods)
          mBind = case Map.lookup mk bindIndex of
            Nothing -> Nothing
            Just modBinds -> Map.lookup ident modBinds
        in case mBind of
          Nothing ->
            case Map.lookup mk allMods of
              Nothing -> bfs visDecls1 visAdts visFfiMods1 qWithFfi
              Just m ->
                let
                  fAdts = foldl
                    (\s (Tuple ann fn) ->
                      if fn == ident then case ann.typ of
                        Just t -> collectDirectTypeAdtsStrInto s t
                        Nothing -> s
                      else s
                    )
                    Set.empty
                    m.foreigns
                  qRe = foldl
                    (\q (Tuple rMod rNames) ->
                      if Array.elem ident rNames then Cons (Tuple (modKeyOf rMod) ident) q else q
                    )
                    qWithFfi
                    m.reExports
                  newAdtList = foldl (\l a -> if Set.member a visAdts then l else Cons a l) Nil fAdts
                  exp = expandNewAdts visAdts qRe newAdtList
                in
                  bfs visDecls1 exp.visAdts visFfiMods1 exp.queue
          Just b ->
            let
              refs = collectRefsInBind mk visAdts b
              visDecls2 = case b of
                Rec grp -> foldl (\s g -> Set.insert (Tuple mk g.ident) s) visDecls1 grp
                NonRec _ _ _ -> visDecls1
              qDecls = foldl (\q d -> if Set.member d visDecls2 then q else Cons d q) qWithFfi refs.decls
              exp = expandNewAdts visAdts qDecls refs.newAdts
            in
              bfs visDecls2 exp.visAdts visFfiMods1 exp.queue

collectRefsInBind
  :: String
  -> Set String
  -> Bind
  -> { decls :: Set (Tuple String String), newAdts :: List String }
collectRefsInBind curModKey visAdts b =
  let res = goBind { decls: Set.empty, seenAdts: visAdts, newAdts: Nil } b
  in { decls: res.decls, newAdts: res.newAdts }
  where
  addAdtKey acc k =
    if Set.member k acc.seenAdts then acc
    else acc { seenAdts = Set.insert k acc.seenAdts, newAdts = Cons k acc.newAdts }

  addType acc = case _ of
    CFArray t -> addType acc t
    CFRecord r -> addType acc r
    CFRow fs mTail ->
      let a1 = foldl (\a (Tuple _ t) -> addType a t) acc fs
      in case mTail of
        Nothing -> a1
        Just t -> addType a1 t
    CFFunc args ret -> foldl addType (addType acc ret) args
    CFTypeApp c args -> foldl addType (addType acc c) args
    CFForAll _ body -> addType acc body
    CFTypeLam _ body -> addType acc body
    CFConstrainedType cs body ->
      foldl (\a (Tuple _ as) -> foldl addType a as) (addType acc body) cs
    CFAdt fqn args ->
      let
        k = modKeyOf fqn
        a0 = addAdtKey acc k
        a1 =
          if k == "Data.Map.Internal.Map" || k == "Foreign.Object.Object" then addAdtKey a0 "Data.Tuple.Tuple"
          else if k == "JS.BigInt.BigInt" then addAdtKey a0 "Data.Maybe.Maybe"
          else if k == "Data.Date.Date" then addAdtKey (addAdtKey (addAdtKey a0 "Data.Date.Component.Year") "Data.Date.Component.Month") "Data.Date.Component.Day"
          else a0
      in foldl addType a1 args
    _ -> acc

  addAnn acc ann = case ann.typ of
    Nothing -> acc
    Just ty -> addType acc ty

  goBind acc = case _ of
    NonRec ann _ e -> goExpr (addAnn acc ann) e
    Rec grp -> foldl (\a g -> goExpr (addAnn a g.ann) g.expr) acc grp

  goExpr acc = case _ of
    Var ann (Qualified mMod name) ->
      let a = addAnn acc ann
      in case mMod of
        Just m -> a { decls = Set.insert (Tuple (modKeyOf m) name) a.decls }
        Nothing -> a
    Constructor ann typeName _ _ ->
      addAdtKey (addAnn acc ann) (curModKey <> "." <> typeName)
    Literal ann lit ->
      let a = addAnn acc ann
      in case lit of
        ArrayLiteral xs -> foldl goExpr a xs
        ObjectLiteral fs -> foldl (\a2 (Tuple _ x) -> goExpr a2 x) a fs
        _ -> a
    Accessor ann _ e -> goExpr (addAnn acc ann) e
    ObjectUpdate ann base _ us ->
      foldl (\a2 (Tuple _ e) -> goExpr a2 e) (goExpr (addAnn acc ann) base) us
    Abs ann _ body -> goExpr (addAnn acc ann) body
    App ann f x -> goExpr (goExpr (addAnn acc ann) f) x
    TypeApp ann e ty -> addType (goExpr (addAnn acc ann) e) ty
    Case ann scrs alts ->
      let a1 = foldl goExpr (addAnn acc ann) scrs
      in foldl goAlt a1 alts
    Let ann binds body ->
      let a1 = foldl goBind (addAnn acc ann) binds
      in goExpr a1 body

  goAlt acc (CaseAlternative bs res) =
    let a1 = foldl goBinder acc bs
    in case res of
      Right e -> goExpr a1 e
      Left gs -> foldl (\a2 (Tuple g e) -> goExpr (goExpr a2 g) e) a1 gs

  goBinder acc = case _ of
    NullBinder ann -> addAnn acc ann
    VarBinder ann _ -> addAnn acc ann
    NamedBinder ann _ b' -> goBinder (addAnn acc ann) b'
    LiteralBinder ann lit ->
      let a = addAnn acc ann
      in case lit of
        ArrayLiteral bs -> foldl goBinder a bs
        ObjectLiteral fs -> foldl (\a2 (Tuple _ b') -> goBinder a2 b') a fs
        _ -> a
    ConstructorBinder ann (Qualified mTm tn) (Qualified mCm cn) bs ->
      let
        a0 = addAnn acc ann
        a1 = case mTm of
          Just m -> addAdtKey a0 (modKeyOf m <> "." <> tn)
          Nothing -> a0
        a2 = case mCm of
          Just m -> a1 { decls = Set.insert (Tuple (modKeyOf m) cn) a1.decls }
          Nothing -> a1
      in
        foldl goBinder a2 bs

collectModsInDecls :: Array Bind -> Set ModuleName
collectModsInDecls = foldl goBind Set.empty
  where
  goBind acc = case _ of
    NonRec ann _ e -> goExpr (addAnn acc ann) e
    Rec grp -> foldl (\a g -> goExpr (addAnn a g.ann) g.expr) acc grp

  addAnn acc ann = case ann.typ of
    Nothing -> acc
    Just ty -> addType acc ty

  addType acc = case _ of
    CFArray t -> addType acc t
    CFAdt fqn args ->
      let
        a1 = if Array.length fqn > 1 then Set.insert (Array.take (Array.length fqn - 1) fqn) acc else acc
      in foldl addType a1 args
    CFTypeApp c args -> foldl addType (addType acc c) args
    CFFunc args ret -> foldl addType (addType acc ret) args
    CFRecord r -> addType acc r
    CFRow fs mTail ->
      let a1 = foldl (\a (Tuple _ t) -> addType a t) acc fs
      in case mTail of
        Nothing -> a1
        Just t -> addType a1 t
    CFForAll _ b -> addType acc b
    CFTypeLam _ b -> addType acc b
    CFConstrainedType cs b ->
      foldl (\a (Tuple q as) ->
        let a1 = if Array.length q > 1 then Set.insert (Array.take (Array.length q - 1) q) a else a
        in foldl addType a1 as
      ) (addType acc b) cs
    _ -> acc

  goExpr acc = case _ of
    Var ann (Qualified mMod _) ->
      let a = addAnn acc ann
      in case mMod of
        Just m -> Set.insert m a
        Nothing -> a
    Literal ann lit ->
      let a = addAnn acc ann
      in case lit of
        ArrayLiteral xs -> foldl goExpr a xs
        ObjectLiteral fs -> foldl (\a2 (Tuple _ x) -> goExpr a2 x) a fs
        _ -> a
    Accessor ann _ e -> goExpr (addAnn acc ann) e
    ObjectUpdate ann base _ us ->
      foldl (\a2 (Tuple _ e) -> goExpr a2 e) (goExpr (addAnn acc ann) base) us
    Abs ann _ e -> goExpr (addAnn acc ann) e
    App ann f x -> goExpr (goExpr (addAnn acc ann) f) x
    TypeApp ann e ty -> addType (goExpr (addAnn acc ann) e) ty
    Case ann scrs alts ->
      let a1 = foldl goExpr (addAnn acc ann) scrs
      in foldl goAlt a1 alts
    Let ann binds body ->
      goExpr (foldl goBind (addAnn acc ann) binds) body
    Constructor ann _ _ _ -> addAnn acc ann

  goAlt acc (CaseAlternative bs res) =
    let a1 = foldl goBinder acc bs
    in case res of
      Right e -> goExpr a1 e
      Left gs -> foldl (\a2 (Tuple g e) -> goExpr (goExpr a2 g) e) a1 gs

  goBinder acc = case _ of
    NullBinder ann -> addAnn acc ann
    VarBinder ann _ -> addAnn acc ann
    NamedBinder ann _ b -> goBinder (addAnn acc ann) b
    LiteralBinder ann lit ->
      let a = addAnn acc ann
      in case lit of
        ArrayLiteral bs -> foldl goBinder a bs
        ObjectLiteral fs -> foldl (\a2 (Tuple _ b) -> goBinder a2 b) a fs
        _ -> a
    ConstructorBinder ann (Qualified m1 _) (Qualified m2 _) bs ->
      let
        a1 = addAnn acc ann
        a2 = case m1 of
          Just m -> Set.insert m a1
          Nothing -> a1
        a3 = case m2 of
          Just m -> Set.insert m a2
          Nothing -> a2
      in foldl goBinder a3 bs

collectModsInType :: Set ModuleName -> CoreFnType -> Set ModuleName
collectModsInType acc = case _ of
  CFArray t -> collectModsInType acc t
  CFAdt fqn args ->
    let a1 = if Array.length fqn > 1 then Set.insert (Array.take (Array.length fqn - 1) fqn) acc else acc
    in foldl collectModsInType a1 args
  CFTypeApp c args -> foldl collectModsInType (collectModsInType acc c) args
  CFFunc args ret -> foldl collectModsInType (collectModsInType acc ret) args
  CFRecord r -> collectModsInType acc r
  CFRow fs mTail ->
    let a1 = foldl (\a (Tuple _ t) -> collectModsInType a t) acc fs
    in case mTail of
      Nothing -> a1
      Just t -> collectModsInType a1 t
  CFForAll _ b -> collectModsInType acc b
  CFTypeLam _ b -> collectModsInType acc b
  CFConstrainedType cs b ->
    foldl (\a (Tuple q as) ->
      let a1 = if Array.length q > 1 then Set.insert (Array.take (Array.length q - 1) q) a else a
      in foldl collectModsInType a1 as
    ) (collectModsInType acc b) cs
  _ -> acc

collectModsInDataDecls :: Array DataDecl -> Set ModuleName
collectModsInDataDecls = foldl (\acc d -> foldl (\a c -> foldl collectModsInType a c.fields) acc d.constructors) Set.empty

traverseStateEither :: forall a b s. (a -> s -> Either String (Tuple b s)) -> Array a -> s -> Either String (Tuple (Array b) s)
traverseStateEither f xs s0 = loop 0 Nil s0
  where
  n = Array.length xs
  loop i acc s
    | i >= n = Right (Tuple (Array.fromFoldable (List.reverse acc)) s)
    | otherwise = case Array.index xs i of
        Nothing -> Right (Tuple (Array.fromFoldable (List.reverse acc)) s)
        Just x -> case f x s of
          Left err -> Left err
          Right (Tuple y s') -> loop (i + 1) (Cons y acc) s'

traverseEither :: forall a b. (a -> Either String b) -> Array a -> Either String (Array b)
traverseEither f xs = loop 0 Nil
  where
  n = Array.length xs
  loop i acc
    | i >= n = Right (Array.fromFoldable (List.reverse acc))
    | otherwise = case Array.index xs i of
        Nothing -> Right (Array.fromFoldable (List.reverse acc))
        Just x -> case f x of
          Left err -> Left err
          Right y -> loop (i + 1) (Cons y acc)

-- | Pretty-print the `octopurs inspect` placement, capture, and dependency graph report.
formatInspectReport :: SplitResult -> String
formatInspectReport res =
  let
    graphStr =
      if Array.null res.edges then "(single runtime)"
      else intercalate " | " (map (\e -> targetName e.from <> " -> " <> targetName e.to) res.edges)
    orderStr = intercalate " -> " (map targetName res.startOrder)
    header =
      [ "octopurs inspect"
      , "  Entry:        " <> intercalate "." res.entryModule <> " (" <> targetName res.entryTarget <> ")"
      , "  Server:       " <> targetName res.serverTarget
      , "  Call graph:   " <> graphStr
      , "  Start order:  " <> orderStr
      , "  Schema hash:  " <> res.schemaHash
      , "  Endpoints (" <> show (Array.length res.endpoints) <> "):"
      ]
    epLines = map
      (\ep ->
        let
          caps =
            if Array.null ep.captures then "()"
            else "(" <> intercalate ", " (map (\c -> captureDisplayName c <> " :: " <> prettyType (captureType c)) ep.captures) <> ")"
          scopeTag = (if ep.isPublic then "PUBLIC " else "") <> (if ep.isForget then "FORGET " else if ep.isStream then "STREAM " else "")
          retLabel = if ep.isStream then "Stream (" <> prettyType ep.retTy <> ")" else prettyType ep.retTy
        in
          "    [" <> scopeTag <> targetName ep.target <> "#" <> show ep.opId <> "] "
            <> (if ep.name /= "" then ep.name <> " @ " else "")
            <> ep.site
            <> "  (" <> targetName ep.caller <> " -> " <> targetName ep.target <> ")"
            <> "  captures: " <> caps
            <> " -> " <> retLabel
      )
      res.endpoints
    pushLines =
      if Array.null res.browserPushEndpoints then []
      else
        [ "  Browser pushes (" <> show (Array.length res.browserPushEndpoints) <> "):" ]
          <> map
            (\bp ->
              let
                caps =
                  if Array.null bp.captures then "()"
                  else "(" <> intercalate ", " (map (\c -> captureDisplayName c <> " :: " <> prettyType (captureType c)) bp.captures) <> ")"
              in
                "    [PUSH browser#" <> show bp.pushId <> "] "
                  <> bp.site
                  <> "  (" <> targetName bp.caller <> " -> browser)"
                  <> "  captures: " <> caps
            )
            res.browserPushEndpoints
    sliceLines =
      [ "  Target slices:" ]
      <> map
        (\sl ->
          let
            roleStr =
              if sl.target == TargetBrowser then " (browser bundle)"
              else if sl.isPublicGateway then
                " (public HTTP/WS gateway, " <> show (Array.length sl.publicEndpoints) <> " public endpoint(s))"
              else if sl.isOrchestrator then " (orchestrator)"
              else " (worker, " <> show (Array.length sl.endpoints) <> " endpoint(s))"
          in
            "    " <> targetName sl.target <> ": " <> show (Array.length sl.modules) <> " modules" <> roleStr
        )
        res.slices
    hintLines =
      if Array.null res.hints then []
      else [ "  Diagnostics & hints (" <> show (Array.length res.hints) <> "):" ] <> map (\h -> "    " <> h) res.hints
  in
    intercalate "\n" (header <> epLines <> pushLines <> sliceLines <> hintLines)
