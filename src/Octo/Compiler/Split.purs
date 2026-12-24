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
  , formatInspectReport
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
import Octo.Compiler.CodecGen
  ( CodecState
  , TypeRegistry
  , buildCodecsModule
  , buildTypeRegistry
  , canonicalTypeKey
  , collectTypeAdts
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
import Octo.Compiler.Target
  ( Target(..)
  , canServePublicGateway
  , extractOnTypeWithServer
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
      , field :: String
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
  FieldCapture c -> c.baseName <> "." <> c.field

captureType :: Capture -> CoreFnType
captureType = case _ of
  WholeCapture c -> c.ty
  FieldCapture c -> c.ty

type LiftedEndpoint =
  { target :: Target
  , caller :: Target
  , opId :: Int
  , isPublic :: Boolean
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

-- | Free-variable & field-projection narrowing analysis.
type VarUsage =
  { bare :: Boolean
  , varTy :: Maybe CoreFnType
  , fields :: Map String CoreFnType
  }

analyzeCaptures :: Map String CoreFnType -> Expr -> Array Capture
analyzeCaptures scope expr =
  let
    usages :: Map String VarUsage
    usages = goExpr Set.empty Map.empty expr

    toCaptures :: Tuple String VarUsage -> Array Capture
    toCaptures (Tuple name u) =
      if u.bare || Map.isEmpty u.fields then
        let
          ty = case u.varTy of
            Just t -> t
            Nothing -> case Map.lookup name scope of
              Just t -> t
              Nothing -> CFAny
        in
          [ WholeCapture { name, ty } ]
      else
        map
          (\(Tuple field fty) ->
            FieldCapture
              { baseName: name
              , field
              , paramName: "__octo_cap_" <> name <> "_" <> field
              , ty: fty
              }
          )
          (Array.sortWith (\(Tuple f _) -> f) (Map.toUnfoldable u.fields))
  in
    Array.concatMap toCaptures (Array.sortWith (\(Tuple k _) -> k) (Map.toUnfoldable usages))
  where
  addBare :: String -> Maybe CoreFnType -> Map String VarUsage -> Map String VarUsage
  addBare name mTy acc =
    case Map.lookup name acc of
      Nothing -> Map.insert name { bare: true, varTy: mTy, fields: Map.empty } acc
      Just u ->
        let ty' = case u.varTy of
              Just _ -> u.varTy
              Nothing -> mTy
        in Map.insert name (u { bare = true, varTy = ty' }) acc

  addField :: String -> String -> CoreFnType -> Map String VarUsage -> Map String VarUsage
  addField name field fty acc =
    case Map.lookup name acc of
      Nothing -> Map.insert name { bare: false, varTy: Nothing, fields: Map.singleton field fty } acc
      Just u -> Map.insert name (u { fields = Map.insert field fty u.fields }) acc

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
    Accessor accAnn field (Var varAnn (Qualified Nothing name)) ->
      if Set.member name bound then acc
      else case accAnn.typ of
        Just fty -> addField name field fty acc
        Nothing -> addBare name varAnn.typ acc
    Accessor _ _ inner -> goExpr bound acc inner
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

-- | Rewrite narrowed field projections (`invoice.country`) inside a lifted endpoint body
-- | into references to the synthetic capture parameter (`__octo_cap_invoice_country`).
rewriteFieldCaptures :: Array Capture -> Expr -> Expr
rewriteFieldCaptures captures expr =
  if Map.isEmpty fieldMap then expr
  else go Set.empty expr
  where
  fieldMap :: Map (Tuple String String) { paramName :: String, ty :: CoreFnType }
  fieldMap = foldl
    (\m c -> case c of
      FieldCapture fc -> Map.insert (Tuple fc.baseName fc.field) { paramName: fc.paramName, ty: fc.ty } m
      WholeCapture _ -> m
    )
    Map.empty
    captures

  go :: Set String -> Expr -> Expr
  go shadowed = case _ of
    Accessor accAnn field (Var varAnn (Qualified Nothing name)) ->
      if Set.member name shadowed then
        Accessor accAnn field (Var varAnn (Qualified Nothing name))
      else case Map.lookup (Tuple name field) fieldMap of
        Just info -> Var (typedAnn accAnn.sourceSpan info.ty Nothing) (Qualified Nothing info.paramName)
        Nothing -> Accessor accAnn field (Var varAnn (Qualified Nothing name))
    Accessor a field inner -> Accessor a field (go shadowed inner)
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
          FieldCapture fc ->
            Accessor (annOf sp fc.ty) fc.field (Var (annOf sp CFAny) (Qualified Nothing fc.baseName))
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
          FieldCapture fc ->
            Accessor (annOf sp fc.ty) fc.field (Var (annOf sp CFAny) (Qualified Nothing fc.baseName))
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
          FieldCapture fc ->
            Accessor (annOf sp fc.ty) fc.field (Var (annOf sp CFAny) (Qualified Nothing fc.baseName))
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
            FieldCapture fc -> Accessor (annOf sp fc.ty) fc.field (Var (annOf sp CFAny) (Qualified Nothing fc.baseName))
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
            FieldCapture fc -> Accessor (annOf sp fc.ty) fc.field (Var (annOf sp CFAny) (Qualified Nothing fc.baseName))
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

    servePolyTy = CFForAll [ "t" ] (CFFunc [ CFFunc [ CFInt, mkBytesTy, mkResponderTy ] (CFAdt [ "Octo", "On" ] [ CFTypeVar "t", CFUnit ]) ] (mkEffectTy CFUnit))
    serveInstTy = CFFunc [ dispatchTy ] (mkEffectTy CFUnit)
    mainExpr =
      if hasPublic then
        App (annOf sp (mkEffectTy CFUnit))
          (TypeApp (annOf sp serveInstTy) (mkOctoVar sp "servePublicWorker" servePolyTy) (targetToCoreFnType target))
          (Var (annOf sp dispatchTy) (Qualified (Just modName) "publicDispatch"))
      else
        App (annOf sp (mkEffectTy CFUnit))
          (TypeApp (annOf sp serveInstTy) (mkOctoVar sp "serveWorker" servePolyTy) (targetToCoreFnType target))
          (Var (annOf sp dispatchTy) (Qualified (Just modName) "dispatch"))
    mainDecl = NonRec (annOf sp (mkEffectTy CFUnit)) "main" mainExpr

    allDecls =
      intDecls
        <> pubDecls
        <> (if hasPublic then [ pubDispatchDecl, mainDecl ] else [ dispatchDecl, mainDecl ])
    refMods = Array.fromFoldable (Set.delete modName (collectModsInDecls allDecls))
    imports = map (\m -> Tuple (emptyAnn sp) m) refMods

  Right
    (Tuple
      { sourceSpan: sp
      , moduleName: modName
      , modulePath: ".octopurs/gen/Worker" <> targetName target <> ".purs"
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
splitModulesFull jsFfiDeps serverTarget entryTarget entryModule mods = do
  let reg = buildTypeRegistry mods
  Tuple rewrittenMods finalState <- rewriteAllModules reg serverTarget entryTarget mods emptyState

  -- Build synthesized worker modules for every target that receives lifted endpoints.
  let
    internalByTarget :: Map Target (Array LiftedEndpoint)
    internalByTarget = foldl
      (\m ep ->
        if ep.isPublic then m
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
    baseModMap0 :: Map ModuleName Module
    baseModMap0 = foldl (\m mod' -> Map.insert mod'.moduleName mod' m) Map.empty rewrittenMods
    baseModMap = case buildCodecsModule finalCodecs of
      Nothing -> baseModMap0
      Just cm ->
        let
          refMods = Array.fromFoldable (Set.delete cm.moduleName (collectModsInDecls cm.decls))
          cm' = cm { imports = map (\im -> Tuple (emptyAnn emptySpan) im) refMods }
        in
          Map.insert cm'.moduleName cm' baseModMap0

  slices <- traverseEither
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
          Just wm -> Map.insert wm.moduleName wm baseModMap
          Nothing -> baseModMap
        fullMap = case tgt, mBrowserMainMod of
          TargetBrowser, Just bm -> Map.insert bm.moduleName bm fullMap0
          _, _ -> fullMap0
        rootMod = case tgt, mBrowserMainMod of
          TargetBrowser, Just bm -> bm.moduleName
          _, _ ->
            if tgt == entryTarget then entryModule
            else workerModuleName tgt
        rootList = case tgt, mBrowserMainMod of
          TargetBrowser, Just bm -> [ Tuple bm.moduleName "main" ]
          _, _ ->
            if tgt == entryTarget then
              case Map.lookup tgt workerModsMap of
                Just wm -> [ Tuple entryModule "main", Tuple wm.moduleName "main" ]
                Nothing -> [ Tuple entryModule "main" ]
            else
              [ Tuple (workerModuleName tgt) "main" ]
        targetFfiDeps =
          if tgt == TargetJS || tgt == TargetBrowser then jsFfiDeps
          else Map.empty
        slicedMods = sliceForTarget reg targetFfiDeps fullMap rootList
      in
        Right
          { target: tgt
          , entryModule: rootMod
          , isOrchestrator: isOrch
          , isPublicGateway: isPubGw
          , endpoints: intEps
          , publicEndpoints: pubEps
          , modules: slicedMods
          }
    )
    activeTargets

  let hints = analyzePerfHints finalState.endpoints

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
    }

-- | Static performance & architecture hints emitted by Octo.Split for large or wide IPC captures.
analyzePerfHints :: Array LiftedEndpoint -> Array String
analyzePerfHints eps = Array.concatMap checkEp eps
  where
  checkEp :: LiftedEndpoint -> Array String
  checkEp ep = Array.concatMap (checkCap ep) ep.captures

  checkCap :: LiftedEndpoint -> Capture -> Array String
  checkCap ep = case _ of
    FieldCapture _ -> []
    WholeCapture c -> case c.ty of
      CFRecord (CFRow fs _) | Array.length fs >= 4 ->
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
            <> "' over IPC; for multi-MB buffers consider Octo.Shm (mmap) or Handle "
            <> targetName ep.caller <> " a"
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

-- | Rewrite all modules bottom-up, extracting `call` boundaries into `SplitState`.
rewriteAllModules
  :: TypeRegistry
  -> Target
  -> Target
  -> Array Module
  -> SplitState
  -> Either String (Tuple (Array Module) SplitState)
rewriteAllModules reg serverTarget defaultTarget mods st0 = loop 0 [] st0
  where
  n = Array.length mods
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index mods i of
        Nothing -> Right (Tuple acc st)
        Just m -> case rewriteModule reg serverTarget defaultTarget m st of
          Left err -> Left err
          Right (Tuple m' st') -> loop (i + 1) (Array.snoc acc m') st'

rewriteModule
  :: TypeRegistry
  -> Target
  -> Target
  -> Module
  -> SplitState
  -> Either String (Tuple Module SplitState)
rewriteModule reg serverTarget defaultTarget m st0 = do
  -- Skip rewriting Octo library modules themselves.
  if Array.index m.moduleName 0 == Just "Octo" then
    Right (Tuple m st0)
  else do
    Tuple decls' st1 <- rewriteBinds reg serverTarget defaultTarget Map.empty m.decls st0
    let cleanDecls = map stripUsageBind decls'
    let usedMods = Set.delete m.moduleName (collectModsInDecls cleanDecls)
    let existingImports = Set.fromFoldable (map (\(Tuple _ im) -> im) m.imports)
    let addedImports = Array.filter (\im -> not (Set.member im existingImports)) (Array.fromFoldable usedMods)
    let imports' = m.imports <> map (\im -> Tuple (emptyAnn m.sourceSpan) im) addedImports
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

rewriteBinds
  :: TypeRegistry
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Array Bind
  -> SplitState
  -> Either String (Tuple (Array Bind) SplitState)
rewriteBinds reg serverTarget currentTarget scope binds st0 = loop 0 [] st0
  where
  n = Array.length binds
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index binds i of
        Nothing -> Right (Tuple acc st)
        Just b -> case rewriteBind reg serverTarget currentTarget scope b st of
          Left err -> Left err
          Right (Tuple b' st') -> loop (i + 1) (Array.snoc acc b') st'

rewriteBind
  :: TypeRegistry
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Bind
  -> SplitState
  -> Either String (Tuple Bind SplitState)
rewriteBind reg serverTarget currentTarget scope bind0 st0 = case bind0 of
  NonRec ann ident expr -> do
    let tgt = inferDeclTarget serverTarget currentTarget ann expr
    Tuple expr' st1 <- rewriteExpr reg serverTarget tgt scope expr st0
    Right (Tuple (NonRec ann ident expr') st1)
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
          let tgt = inferDeclTarget serverTarget currentTarget g.ann g.expr
          in case rewriteExpr reg serverTarget tgt sc g.expr st of
            Left err -> Left err
            Right (Tuple e' st') -> loopRec grp (i + 1) (Array.snoc acc (g { expr = e' })) st' sc

rewriteExpr
  :: TypeRegistry
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Expr
  -> SplitState
  -> Either String (Tuple Expr SplitState)
rewriteExpr reg serverTarget currentTarget scope expr st0 = case expr of
  App appAnn fnExpr bodyExpr ->
    case matchCallStreamOn serverTarget currentTarget appAnn fnExpr bodyExpr of
      Just sm -> do
        let sp = appAnn.sourceSpan
        let site = formatSite sp
        if sm.fromTarget == sm.toTarget then do
          -- Same-runtime callStream: execute directly in-process with zero IPC!
          Tuple prodTransformed st1 <- rewriteExpr reg serverTarget sm.toTarget scope sm.producerExpr st0
          Tuple consTransformed st2 <- rewriteExpr reg serverTarget sm.fromTarget scope sm.consumerExpr st1
          case fnExpr of
            App fAnn headFn _ ->
              Right (Tuple (App appAnn (App fAnn headFn prodTransformed) consTransformed) st2)
            _ ->
              Right (Tuple (App appAnn fnExpr consTransformed) st2)
        else if sm.toTarget == TargetBrowser then
          Left (site <> ": error [OctoPlacementError]: cannot call Browser from " <> targetName sm.fromTarget <> " in streaming RPC")
        else if sm.fromTarget == TargetBrowser && not (canServePublicGateway sm.toTarget) then
          Left (site <> ": error [OctoPlacementError]: Browser can only stream from public gateway targets (" <> publicGatewayWhitelistLabel <> "), not @" <> targetName sm.toTarget)
        else do
          Tuple prodTransformed st1 <- rewriteExpr reg serverTarget sm.toTarget scope sm.producerExpr st0
          Tuple consTransformed st2 <- rewriteExpr reg serverTarget sm.fromTarget scope sm.consumerExpr st1
          let captures = analyzeCaptures scope prodTransformed
          validateCaptures reg site sm.toTarget captures
          case validateWireType reg sm.chunkTy of
            Left err ->
              Left (site <> ": error [OctoWireError]: in callStream @" <> targetName sm.toTarget <> ", stream chunk cannot be serialized: " <> err)
            Right _ -> do
              let isPub = sm.fromTarget == TargetBrowser
              let
                opId =
                  if isPub then case Map.lookup sm.toTarget st2.nextPubOpByTarget of
                    Just k -> k
                    Nothing -> 1
                  else case Map.lookup sm.toTarget st2.nextOpByTarget of
                    Just k -> k
                    Nothing -> 1
                liftedProd = stripUsageExpr (rewriteFieldCaptures captures prodTransformed)
                ep =
                  { target: sm.toTarget
                  , caller: sm.fromTarget
                  , opId
                  , isPublic: isPub
                  , isStream: true
                  , isForget: false
                  , site
                  , span: sp
                  , captures
                  , retTy: sm.chunkTy
                  , body: liftedProd
                  }
              Tuple rpcExpr cs' <- buildClientStreamRpcExpr reg sp sm.fromTarget sm.toTarget opId site captures sm.chunkTy consTransformed st2.codecs
              let
                st3 = st2
                  { nextOpByTarget =
                      if isPub then st2.nextOpByTarget
                      else Map.insert sm.toTarget (opId + 1) st2.nextOpByTarget
                  , nextPubOpByTarget =
                      if isPub then Map.insert sm.toTarget (opId + 1) st2.nextPubOpByTarget
                      else st2.nextPubOpByTarget
                  , endpoints = Array.snoc st2.endpoints ep
                  , edges = Set.insert (Tuple sm.fromTarget sm.toTarget) st2.edges
                  , codecs = cs'
                  }
              Right (Tuple rpcExpr st3)
      Nothing -> case matchCallAndForget serverTarget currentTarget appAnn fnExpr bodyExpr of
        Just fm -> do
          let sp = appAnn.sourceSpan
          let site = formatSite sp
          if fm.fromTarget == TargetBrowser || fm.toTarget == TargetBrowser then
            Left (site <> ": error [OctoPlacementError]: callAndForget is server-to-server only (use callAndForgetFor for Browser)")
          else if fm.fromTarget == fm.toTarget then do
            Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget fm.toTarget scope bodyExpr st0
            Right (Tuple bodyTransformed st1)
          else do
            Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget fm.toTarget scope bodyExpr st0
            let captures = analyzeCaptures scope bodyTransformed
            validateCaptures reg site fm.toTarget captures
            let
              opId = case Map.lookup fm.toTarget st1.nextOpByTarget of
                Just k -> k
                Nothing -> 1
              liftedBody = stripUsageExpr (rewriteFieldCaptures captures bodyTransformed)
              ep =
                { target: fm.toTarget
                , caller: fm.fromTarget
                , opId
                , isPublic: false
                , isStream: false
                , isForget: true
                , site
                , span: sp
                , captures
                , retTy: CFUnit
                , body: liftedBody
                }
            Tuple rpcExpr cs' <- buildClientForgetRpcExpr reg sp fm.fromTarget fm.toTarget opId site captures st1.codecs
            let
              st2 = st1
                { nextOpByTarget = Map.insert fm.toTarget (opId + 1) st1.nextOpByTarget
                , endpoints = Array.snoc st1.endpoints ep
                , edges = Set.insert (Tuple fm.fromTarget fm.toTarget) st1.edges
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
              Tuple audTransformed st1 <- rewriteExpr reg serverTarget bfm.fromTarget scope bfm.audienceExpr st0
              Tuple bodyTransformed st2 <- rewriteExpr reg serverTarget TargetBrowser scope bodyExpr st1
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
                  Tuple chanT st1 <- rewriteExpr reg serverTarget pm.fromTarget scope pm.chanExpr st0
                  Tuple audT st2 <- rewriteExpr reg serverTarget pm.fromTarget scope pm.audienceExpr st1
                  Tuple valT st3 <- rewriteExpr reg serverTarget pm.fromTarget scope bodyExpr st2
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
                    Tuple chanT st1 <- rewriteExpr reg serverTarget TargetBrowser scope subM.chanExpr st0
                    Tuple handlerT st2 <- rewriteExpr reg serverTarget TargetBrowser scope bodyExpr st1
                    Tuple subExpr cs' <- buildChannelSubscribeExpr reg sp chanT handlerT subM.valTy st2.codecs
                    let tKey = canonicalTypeKey reg subM.valTy
                    let st3 = st2 { codecs = cs', channelTypeKeys = Set.insert tKey st2.channelTypeKeys }
                    Right (Tuple subExpr st3)
              Nothing -> case matchCallOn serverTarget currentTarget appAnn fnExpr bodyExpr of
                Just match -> do
                  let sp = appAnn.sourceSpan
                  let site = formatSite sp
                  -- Same-runtime call: execute directly in-process with zero IPC!
                  if match.fromTarget == match.toTarget then do
                    Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget match.toTarget scope bodyExpr st0
                    Right (Tuple bodyTransformed st1)
                  -- Static placement security check: forbid calling Browser in sync RPC,
                  -- and restrict untrusted Browser callers to whitelisted public gateway targets.
                  else if match.toTarget == TargetBrowser then
                    Left (site <> ": error [OctoPlacementError]: cannot call Browser from " <> targetName match.fromTarget <> " in synchronous RPC")
                  else if match.fromTarget == TargetBrowser && not (canServePublicGateway match.toTarget) then
                    Left (site <> ": error [OctoPlacementError]: Browser can only call public gateway targets (" <> publicGatewayWhitelistLabel <> "), not @" <> targetName match.toTarget)
                  else do
                    -- 1. Bottom-up: transform inner body under `match.toTarget` first (enables arbitrary nested mesh!)
                    Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget match.toTarget scope bodyExpr st0
                    -- 2. Analyze free local variables with field-projection narrowing
                    let captures = analyzeCaptures scope bodyTransformed
                    -- 3. Validate wire serializability for every capture and return type
                    validateCaptures reg site match.toTarget captures
                    case validateWireType reg match.retTy of
                      Left err ->
                        Left (site <> ": error [OctoWireError]: in call @" <> targetName match.toTarget <> ", return value cannot be serialized: " <> err)
                      Right _ -> do
                        let isPub = match.fromTarget == TargetBrowser
                        -- Reserve op_id = 0 for built-in ping/healthcheck; user endpoints start at 1.
                        let
                          opId =
                            if isPub then case Map.lookup match.toTarget st1.nextPubOpByTarget of
                              Just k -> k
                              Nothing -> 1
                            else case Map.lookup match.toTarget st1.nextOpByTarget of
                              Just k -> k
                              Nothing -> 1
                          liftedBody = stripUsageExpr (rewriteFieldCaptures captures bodyTransformed)
                          ep =
                            { target: match.toTarget
                            , caller: match.fromTarget
                            , opId
                            , isPublic: isPub
                            , isStream: false
                            , isForget: false
                            , site
                            , span: sp
                            , captures
                            , retTy: match.retTy
                            , body: liftedBody
                            }
                        Tuple rpcExpr cs' <- buildClientRpcExpr reg sp match.fromTarget match.toTarget opId site captures match.retTy st1.codecs
                        let
                          st2 = st1
                            { nextOpByTarget =
                                if isPub then st1.nextOpByTarget
                                else Map.insert match.toTarget (opId + 1) st1.nextOpByTarget
                            , nextPubOpByTarget =
                                if isPub then Map.insert match.toTarget (opId + 1) st1.nextPubOpByTarget
                                else st1.nextPubOpByTarget
                            , endpoints = Array.snoc st1.endpoints ep
                            , edges = Set.insert (Tuple match.fromTarget match.toTarget) st1.edges
                            , codecs = cs'
                            }
                        Right (Tuple rpcExpr st2)
                Nothing -> case matchCallOnAff serverTarget currentTarget appAnn fnExpr bodyExpr of
                  Just am -> do
                    let sp = appAnn.sourceSpan
                    let site = formatSite sp
                    if am.fromTarget == am.toTarget then do
                      -- Same-runtime callAff: execute directly in-process with zero IPC!
                      Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget am.toTarget scope bodyExpr st0
                      Right (Tuple (App appAnn fnExpr bodyTransformed) st1)
                    else if am.toTarget == TargetBrowser then
                      Left (site <> ": error [OctoPlacementError]: cannot call Browser from " <> targetName am.fromTarget <> " in callAff")
                    else if am.fromTarget == TargetBrowser && not (canServePublicGateway am.toTarget) then
                      Left (site <> ": error [OctoPlacementError]: Browser can only call public gateway targets (" <> publicGatewayWhitelistLabel <> "), not @" <> targetName am.toTarget)
                    else do
                      Tuple bodyTransformed st1 <- rewriteExpr reg serverTarget am.toTarget scope bodyExpr st0
                      let captures = analyzeCaptures scope bodyTransformed
                      validateCaptures reg site am.toTarget captures
                      case validateWireType reg am.retTy of
                        Left err ->
                          Left (site <> ": error [OctoWireError]: in callAff @" <> targetName am.toTarget <> ", return value cannot be serialized: " <> err)
                        Right _ -> do
                          let isPub = am.fromTarget == TargetBrowser
                          let
                            opId =
                              if isPub then case Map.lookup am.toTarget st1.nextPubOpByTarget of
                                Just k -> k
                                Nothing -> 1
                              else case Map.lookup am.toTarget st1.nextOpByTarget of
                                Just k -> k
                                Nothing -> 1
                            liftedBody = stripUsageExpr (rewriteFieldCaptures captures bodyTransformed)
                            ep =
                              { target: am.toTarget
                              , caller: am.fromTarget
                              , opId
                              , isPublic: isPub
                              , isStream: false
                              , isForget: false
                              , site
                              , span: sp
                              , captures
                              , retTy: am.retTy
                              , body: liftedBody
                              }
                          Tuple rpcExpr cs' <- buildClientRpcAffExpr reg sp am.fromTarget am.toTarget am.mTy am.dictExpr opId site captures am.retTy st1.codecs
                          let
                            st2 = st1
                              { nextOpByTarget =
                                  if isPub then st1.nextOpByTarget
                                  else Map.insert am.toTarget (opId + 1) st1.nextOpByTarget
                              , nextPubOpByTarget =
                                  if isPub then Map.insert am.toTarget (opId + 1) st1.nextPubOpByTarget
                                  else st1.nextPubOpByTarget
                              , endpoints = Array.snoc st1.endpoints ep
                              , edges = Set.insert (Tuple am.fromTarget am.toTarget) st1.edges
                              , codecs = cs'
                              }
                          Right (Tuple rpcExpr st2)
                  Nothing -> do
                    Tuple fn' st1 <- rewriteExpr reg serverTarget currentTarget scope fnExpr st0
                    Tuple arg' st2 <- rewriteExpr reg serverTarget currentTarget scope bodyExpr st1
                    Right (Tuple (App appAnn fn' arg') st2)

  Abs ann param body -> do
    let
      scope' = case ann.typ of
        Just (CFFunc args _) -> case Array.index args 0 of
          Just pty -> Map.insert param pty scope
          Nothing -> scope
        _ -> scope
    Tuple body' st1 <- rewriteExpr reg serverTarget currentTarget scope' body st0
    Right (Tuple (Abs ann param body') st1)

  TypeApp ann inner ty -> do
    Tuple inner' st1 <- rewriteExpr reg serverTarget currentTarget scope inner st0
    Right (Tuple (TypeApp ann inner' ty) st1)

  Accessor ann field inner -> do
    Tuple inner' st1 <- rewriteExpr reg serverTarget currentTarget scope inner st0
    Right (Tuple (Accessor ann field inner') st1)

  ObjectUpdate ann base copy updates -> do
    Tuple base' st1 <- rewriteExpr reg serverTarget currentTarget scope base st0
    Tuple updates' st2 <- rewritePairs reg serverTarget currentTarget scope updates st1
    Right (Tuple (ObjectUpdate ann base' copy updates') st2)

  Literal ann lit -> case lit of
    ArrayLiteral xs -> do
      Tuple xs' st1 <- rewriteExprArray reg serverTarget currentTarget scope xs st0
      Right (Tuple (Literal ann (ArrayLiteral xs')) st1)
    ObjectLiteral fs -> do
      Tuple fs' st1 <- rewritePairs reg serverTarget currentTarget scope fs st0
      Right (Tuple (Literal ann (ObjectLiteral fs')) st1)
    other -> Right (Tuple (Literal ann other) st0)

  Case ann scrs alts -> do
    Tuple scrs' st1 <- rewriteExprArray reg serverTarget currentTarget scope scrs st0
    Tuple alts' st2 <- rewriteAlts reg serverTarget currentTarget scope alts st1
    Right (Tuple (Case ann scrs' alts') st2)

  Let ann binds body -> do
    Tuple3 binds' scope' st1 <- rewriteLetBinds reg serverTarget currentTarget scope binds st0
    Tuple body' st2 <- rewriteExpr reg serverTarget currentTarget scope' body st1
    Right (Tuple (Let ann binds' body') st2)

  other -> Right (Tuple other st0)

rewriteLetBinds
  :: TypeRegistry
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Array Bind
  -> SplitState
  -> Either String (Tuple3 (Array Bind) (Map String CoreFnType) SplitState)
rewriteLetBinds reg serverTarget currentTarget scope0 binds st0 = loop 0 [] scope0 st0
  where
  n = Array.length binds
  loop i acc sc st
    | i >= n = Right (Tuple3 acc sc st)
    | otherwise = case Array.index binds i of
        Nothing -> Right (Tuple3 acc sc st)
        Just b -> case b of
          NonRec ann ident e -> case rewriteExpr reg serverTarget currentTarget sc e st of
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
  -> Map String CoreFnType
  -> Array Expr
  -> SplitState
  -> Either String (Tuple (Array Expr) SplitState)
rewriteExprArray reg serverTarget currentTarget scope xs st0 = loop 0 [] st0
  where
  n = Array.length xs
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index xs i of
        Nothing -> Right (Tuple acc st)
        Just x -> case rewriteExpr reg serverTarget currentTarget scope x st of
          Left err -> Left err
          Right (Tuple x' st') -> loop (i + 1) (Array.snoc acc x') st'

rewritePairs
  :: TypeRegistry
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Array (Tuple String Expr)
  -> SplitState
  -> Either String (Tuple (Array (Tuple String Expr)) SplitState)
rewritePairs reg serverTarget currentTarget scope pairs st0 = loop 0 [] st0
  where
  n = Array.length pairs
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index pairs i of
        Nothing -> Right (Tuple acc st)
        Just (Tuple k e) -> case rewriteExpr reg serverTarget currentTarget scope e st of
          Left err -> Left err
          Right (Tuple e' st') -> loop (i + 1) (Array.snoc acc (Tuple k e')) st'

rewriteAlts
  :: TypeRegistry
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Array CaseAlternative
  -> SplitState
  -> Either String (Tuple (Array CaseAlternative) SplitState)
rewriteAlts reg serverTarget currentTarget scope alts st0 = loop 0 [] st0
  where
  n = Array.length alts
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index alts i of
        Nothing -> Right (Tuple acc st)
        Just (CaseAlternative bs res) ->
          let sc' = foldl collectBinderTypes scope bs
          in case res of
            Right body -> case rewriteExpr reg serverTarget currentTarget sc' body st of
              Left err -> Left err
              Right (Tuple body' st') ->
                loop (i + 1) (Array.snoc acc (CaseAlternative bs (Right body'))) st'
            Left gs -> case rewriteGuards reg serverTarget currentTarget sc' gs st of
              Left err -> Left err
              Right (Tuple gs' st') ->
                loop (i + 1) (Array.snoc acc (CaseAlternative bs (Left gs'))) st'

rewriteGuards
  :: TypeRegistry
  -> Target
  -> Target
  -> Map String CoreFnType
  -> Array (Tuple Expr Expr)
  -> SplitState
  -> Either String (Tuple (Array (Tuple Expr Expr)) SplitState)
rewriteGuards reg serverTarget currentTarget scope gs st0 = loop 0 [] st0
  where
  n = Array.length gs
  loop i acc st
    | i >= n = Right (Tuple acc st)
    | otherwise = case Array.index gs i of
        Nothing -> Right (Tuple acc st)
        Just (Tuple g e) -> do
          Tuple g' st1 <- rewriteExpr reg serverTarget currentTarget scope g st
          Tuple e' st2 <- rewriteExpr reg serverTarget currentTarget scope e st1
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

-- | Declaration-level reachability slicing per target!
-- | User modules are sliced at declaration granularity so foreign FFI never leaks
-- | across runtimes; reached stdlib modules are kept whole (with their transitive
-- | stdlib imports) so backend PBO stdlib rewrite rules always have full definitions.
sliceForTarget
  :: TypeRegistry
  -> Map ModuleName (Array ModuleName)
  -> Map ModuleName Module
  -> Array (Tuple ModuleName String)
  -> Array Module
sliceForTarget reg ffiModDeps allMods roots =
  let
    -- BFS reachability over (modName, ident) and referenced ADT FQNs
    reached = bfs Set.empty Set.empty Set.empty roots
    directModNames = Set.union
      (Set.fromFoldable (map (\(Tuple m _) -> m) (Array.fromFoldable reached.decls)))
      (Set.fromFoldable (Array.mapMaybe fqnMod (Array.fromFoldable reached.adts)))

    -- Expand transitive stdlib imports (including Record.Unsafe for PBO record rules)
    seedStdlib =
      let
        ru = [ "Record", "Unsafe" ]
        base = Array.filter isStdlibOrOctoMod (Array.fromFoldable directModNames)
      in
        if Map.member ru allMods then Array.cons ru base else base
    fullStdlibMods = expandStdlibImports Set.empty seedStdlib
    reachedModNames = Set.union directModNames fullStdlibMods

    trimMod :: ModuleName -> Maybe Module
    trimMod modName = case Map.lookup modName allMods of
      Nothing -> Nothing
      Just m ->
        if isStdlibOrOctoMod modName then
          Just (m { imports = Array.filter (\(Tuple _ im) -> Set.member im reachedModNames && Map.member im allMods) m.imports })
        else
          let
            keptDecls = Array.mapMaybe (filterBindKept modName reached.decls) m.decls
            keptNames = foldl collectBindNames Set.empty keptDecls
            keptForeigns = Array.filter (\(Tuple _ fn) -> Set.member (Tuple modName fn) reached.decls) m.foreigns
            keptForeignNames = Set.fromFoldable (map (\(Tuple _ fn) -> fn) keptForeigns)
            allKeptNames = Set.union keptNames keptForeignNames
            keptExports = Array.fromFoldable allKeptNames
            keptDataDecls = Array.filter (\d -> Set.member (Array.snoc modName d.name) reached.adts || anyCtorKept modName d reached.decls) m.dataDecls
            refMods = Set.delete modName (Set.union (collectModsInDecls keptDecls) (collectModsInDataDecls keptDataDecls))
            keptImports = map (\im -> Tuple (emptyAnn m.sourceSpan) im) (Array.filter (\im -> Set.member im reachedModNames && Map.member im allMods) (Array.fromFoldable refMods))
            keptReExports = Array.mapMaybe
              (\(Tuple rm names) ->
                if not (Set.member rm reachedModNames) then Nothing
                else if isStdlibOrOctoMod rm then Just (Tuple rm names)
                else
                  let
                    names' = Array.filter (\n -> Set.member (Tuple rm n) reached.decls) names
                  in
                    if Array.null names' then Nothing else Just (Tuple rm names')
              )
              m.reExports
          in
            Just (m
              { decls = keptDecls
              , foreigns = keptForeigns
              , exports = keptExports
              , imports = keptImports
              , reExports = keptReExports
              , dataDecls = keptDataDecls
              })
  in
    Array.mapMaybe trimMod (Array.fromFoldable reachedModNames)
  where
  expandStdlibImports :: Set ModuleName -> Array ModuleName -> Set ModuleName
  expandStdlibImports visited queue = case Array.uncons queue of
    Nothing -> visited
    Just { head, tail } ->
      if Set.member head visited then expandStdlibImports visited tail
      else
        let
          visited' = Set.insert head visited
          next = case Map.lookup head allMods of
            Nothing -> []
            Just m ->
              Array.filter
                (\im -> isStdlibOrOctoMod im && Map.member im allMods && not (Set.member im visited'))
                (map (\(Tuple _ im) -> im) m.imports)
        in
          expandStdlibImports visited' (tail <> next)

  bindIndex :: Map (Tuple ModuleName String) Bind
  bindIndex = foldl indexMod Map.empty (Array.fromFoldable (Map.values allMods))
  indexMod :: Map (Tuple ModuleName String) Bind -> Module -> Map (Tuple ModuleName String) Bind
  indexMod acc m = foldl (indexBind m.moduleName) acc m.decls

  indexBind :: ModuleName -> Map (Tuple ModuleName String) Bind -> Bind -> Map (Tuple ModuleName String) Bind
  indexBind mn acc b = case b of
    NonRec _ ident _ -> Map.insert (Tuple mn ident) b acc
    Rec grp -> foldl (\a g -> Map.insert (Tuple mn g.ident) (NonRec g.ann g.ident g.expr) a) acc grp

  filterBindKept :: ModuleName -> Set (Tuple ModuleName String) -> Bind -> Maybe Bind
  filterBindKept mn kept = case _ of
    b@(NonRec _ ident _) -> if Set.member (Tuple mn ident) kept then Just b else Nothing
    Rec grp ->
      let grp' = Array.filter (\g -> Set.member (Tuple mn g.ident) kept) grp
      in if Array.null grp' then Nothing else Just (Rec grp')

  collectBindNames :: Set String -> Bind -> Set String
  collectBindNames acc = case _ of
    NonRec _ ident _ -> Set.insert ident acc
    Rec grp -> foldl (\a g -> Set.insert g.ident a) acc grp

  anyCtorKept :: ModuleName -> DataDecl -> Set (Tuple ModuleName String) -> Boolean
  anyCtorKept mn d kept = Array.any (\c -> Set.member (Tuple mn c.name) kept) d.constructors

  fqnMod :: Array String -> Maybe ModuleName
  fqnMod fqn =
    if Array.length fqn <= 1 then Nothing
    else Just (Array.take (Array.length fqn - 1) fqn)

  allModRoots :: ModuleName -> Array (Tuple ModuleName String)
  allModRoots mn = case Map.lookup mn allMods of
    Nothing -> []
    Just m ->
      let
        declNames = Array.fromFoldable (foldl collectBindNames Set.empty m.decls)
        foreignNames = map (\(Tuple _ fn) -> fn) m.foreigns
        reExpNames = Array.concatMap (\(Tuple _ ns) -> ns) m.reExports
      in
        map (\n -> Tuple mn n) (declNames <> foreignNames <> reExpNames)

  bfs
    :: Set (Tuple ModuleName String)
    -> Set (Array String)
    -> Set ModuleName
    -> Array (Tuple ModuleName String)
    -> { decls :: Set (Tuple ModuleName String), adts :: Set (Array String) }
  bfs visDecls visAdts visFfiMods queue = case Array.uncons queue of
    Nothing -> { decls: visDecls, adts: visAdts }
    Just { head: key@(Tuple modName ident), tail } ->
      if Set.member key visDecls then
        bfs visDecls visAdts visFfiMods tail
      else
        let
          visDecls1 = Set.insert key visDecls
          Tuple visFfiMods1 ffiExtra =
            if Set.member modName visFfiMods then Tuple visFfiMods []
            else case Map.lookup modName ffiModDeps of
              Nothing -> Tuple (Set.insert modName visFfiMods) []
              Just depMods -> Tuple (Set.insert modName visFfiMods) (Array.concatMap allModRoots depMods)
        in case Map.lookup key bindIndex of
          Nothing ->
            -- Might be a foreign import or re-export; check foreigns/reExports in module
            let
              extra = case Map.lookup modName allMods of
                Nothing -> []
                Just m ->
                  let
                    fAdts = Array.concatMap
                      (\(Tuple ann fn) ->
                        if fn == ident then
                          case ann.typ of
                            Just t -> Array.fromFoldable (collectTypeAdts reg t)
                            Nothing -> []
                        else []
                      )
                      m.foreigns
                    reRefs = Array.concatMap
                      (\(Tuple rMod rNames) ->
                        if Array.elem ident rNames then [ Tuple rMod ident ] else []
                      )
                      m.reExports
                  in
                    reRefs <> adtCtorRefs fAdts
              visAdts1 = case Map.lookup modName allMods of
                Nothing -> visAdts
                Just m -> foldl
                  (\s (Tuple ann fn) ->
                    if fn == ident then case ann.typ of
                      Just t -> Set.union s (collectTypeAdts reg t)
                      Nothing -> s
                    else s
                  )
                  visAdts
                  m.foreigns
            in
              bfs visDecls1 visAdts1 visFfiMods1 (tail <> extra <> ffiExtra)
          Just b ->
            let
              refs = collectRefsInBind reg modName b
              visDecls2 = case b of
                Rec grp -> foldl (\s g -> Set.insert (Tuple modName g.ident) s) visDecls1 grp
                NonRec _ _ _ -> visDecls1
              newAdts = Set.difference refs.adts visAdts
              visAdts2 = Set.union visAdts refs.adts
              ctorRefs = adtCtorRefs (Array.fromFoldable newAdts)
              nextQueue = tail <> Array.fromFoldable refs.decls <> ctorRefs <> ffiExtra
            in
              bfs visDecls2 visAdts2 visFfiMods1 nextQueue

  adtCtorRefs :: Array (Array String) -> Array (Tuple ModuleName String)
  adtCtorRefs fqns =
    Array.concatMap
      (\fqn -> case Map.lookup fqn reg.adts of
        Nothing -> []
        Just entry -> map (\c -> Tuple entry.modName c.ctorName) entry.ctors
      )
      fqns

collectRefsInBind
  :: TypeRegistry
  -> ModuleName
  -> Bind
  -> { decls :: Set (Tuple ModuleName String), adts :: Set (Array String) }
collectRefsInBind reg curMod b = case b of
  NonRec ann _ e -> mergeRef (refsInAnn reg ann) (refsInExpr reg curMod e)
  Rec grp -> foldl (\acc g -> mergeRef acc (mergeRef (refsInAnn reg g.ann) (refsInExpr reg curMod g.expr))) emptyRef grp

type RefAcc = { decls :: Set (Tuple ModuleName String), adts :: Set (Array String) }

emptyRef :: RefAcc
emptyRef = { decls: Set.empty, adts: Set.empty }

mergeRef :: RefAcc -> RefAcc -> RefAcc
mergeRef a b = { decls: Set.union a.decls b.decls, adts: Set.union a.adts b.adts }

refsInAnn :: TypeRegistry -> Ann -> RefAcc
refsInAnn reg ann = case ann.typ of
  Nothing -> emptyRef
  Just ty -> { decls: Set.empty, adts: collectTypeAdts reg ty }

refsInExpr :: TypeRegistry -> ModuleName -> Expr -> RefAcc
refsInExpr reg curMod = go
  where
  go = case _ of
    Var ann (Qualified mMod name) ->
      let
        a = refsInAnn reg ann
        d = case mMod of
          Just m -> Set.singleton (Tuple m name)
          Nothing -> Set.empty
      in a { decls = Set.union a.decls d }
    Constructor ann typeName _ _ ->
      let a = refsInAnn reg ann
      in a { adts = Set.insert (Array.snoc curMod typeName) a.adts }
    Literal ann lit ->
      let a = refsInAnn reg ann
      in case lit of
        ArrayLiteral xs -> foldl (\acc x -> mergeRef acc (go x)) a xs
        ObjectLiteral fs -> foldl (\acc (Tuple _ x) -> mergeRef acc (go x)) a fs
        _ -> a
    Accessor ann _ e -> mergeRef (refsInAnn reg ann) (go e)
    ObjectUpdate ann base _ us ->
      foldl (\acc (Tuple _ e) -> mergeRef acc (go e)) (mergeRef (refsInAnn reg ann) (go base)) us
    Abs ann _ body -> mergeRef (refsInAnn reg ann) (go body)
    App ann f x -> mergeRef (refsInAnn reg ann) (mergeRef (go f) (go x))
    TypeApp ann e ty ->
      let a = mergeRef (refsInAnn reg ann) (go e)
      in a { adts = Set.union a.adts (collectTypeAdts reg ty) }
    Case ann scrs alts ->
      let
        a1 = foldl (\acc s -> mergeRef acc (go s)) (refsInAnn reg ann) scrs
      in
        foldl (\acc alt -> mergeRef acc (goAlt alt)) a1 alts
    Let ann binds body ->
      let
        a1 = foldl (\acc b -> mergeRef acc (collectRefsInBind reg curMod b)) (refsInAnn reg ann) binds
      in
        mergeRef a1 (go body)

  goAlt (CaseAlternative bs res) =
    let
      a1 = foldl (\acc b -> mergeRef acc (goBinder b)) emptyRef bs
    in case res of
      Right e -> mergeRef a1 (go e)
      Left gs -> foldl (\acc (Tuple g e) -> mergeRef acc (mergeRef (go g) (go e))) a1 gs

  goBinder = case _ of
    NullBinder ann -> refsInAnn reg ann
    VarBinder ann _ -> refsInAnn reg ann
    NamedBinder ann _ b -> mergeRef (refsInAnn reg ann) (goBinder b)
    LiteralBinder ann lit ->
      let a = refsInAnn reg ann
      in case lit of
        ArrayLiteral bs -> foldl (\acc b -> mergeRef acc (goBinder b)) a bs
        ObjectLiteral fs -> foldl (\acc (Tuple _ b) -> mergeRef acc (goBinder b)) a fs
        _ -> a
    ConstructorBinder ann (Qualified mTm tn) (Qualified mCm cn) bs ->
      let
        a0 = refsInAnn reg ann
        a1 = case mTm of
          Just m -> a0 { adts = Set.insert (Array.snoc m tn) a0.adts }
          Nothing -> a0
        a2 = case mCm of
          Just m -> a1 { decls = Set.insert (Tuple m cn) a1.decls }
          Nothing -> a1
      in
        foldl (\acc b -> mergeRef acc (goBinder b)) a2 bs

collectModsInDecls :: Array Bind -> Set ModuleName
collectModsInDecls = foldl (\acc b -> Set.union acc (goBind b)) Set.empty
  where
  goBind = case _ of
    NonRec ann _ e -> Set.union (modsInAnn ann) (goExpr e)
    Rec grp -> foldl (\a g -> Set.union a (Set.union (modsInAnn g.ann) (goExpr g.expr))) Set.empty grp

  modsInAnn ann = case ann.typ of
    Nothing -> Set.empty
    Just ty -> modsInType ty

  modsInType = case _ of
    CFArray t -> modsInType t
    CFAdt fqn args ->
      let
        mSelf = if Array.length fqn > 1 then Set.singleton (Array.take (Array.length fqn - 1) fqn) else Set.empty
      in foldl (\a t -> Set.union a (modsInType t)) mSelf args
    CFTypeApp c args -> foldl (\a t -> Set.union a (modsInType t)) (modsInType c) args
    CFFunc args ret -> foldl (\a t -> Set.union a (modsInType t)) (modsInType ret) args
    CFRecord r -> modsInType r
    CFRow fs mTail ->
      let s1 = foldl (\a (Tuple _ t) -> Set.union a (modsInType t)) Set.empty fs
      in case mTail of
        Nothing -> s1
        Just t -> Set.union s1 (modsInType t)
    CFForAll _ b -> modsInType b
    CFTypeLam _ b -> modsInType b
    CFConstrainedType cs b ->
      foldl (\a (Tuple q as) ->
        let mC = if Array.length q > 1 then Set.singleton (Array.take (Array.length q - 1) q) else Set.empty
        in foldl (\a2 t -> Set.union a2 (modsInType t)) (Set.union a mC) as
      ) (modsInType b) cs
    _ -> Set.empty

  goExpr = case _ of
    Var ann (Qualified mMod _) ->
      let s1 = modsInAnn ann
      in case mMod of
        Just m -> Set.insert m s1
        Nothing -> s1
    Literal ann lit ->
      let s1 = modsInAnn ann
      in case lit of
        ArrayLiteral xs -> foldl (\a x -> Set.union a (goExpr x)) s1 xs
        ObjectLiteral fs -> foldl (\a (Tuple _ x) -> Set.union a (goExpr x)) s1 fs
        _ -> s1
    Accessor ann _ e -> Set.union (modsInAnn ann) (goExpr e)
    ObjectUpdate ann base _ us ->
      foldl (\a (Tuple _ e) -> Set.union a (goExpr e)) (Set.union (modsInAnn ann) (goExpr base)) us
    Abs ann _ e -> Set.union (modsInAnn ann) (goExpr e)
    App ann f x -> Set.union (modsInAnn ann) (Set.union (goExpr f) (goExpr x))
    TypeApp ann e ty -> Set.union (modsInAnn ann) (Set.union (goExpr e) (modsInType ty))
    Case ann scrs alts ->
      let s1 = foldl (\a s -> Set.union a (goExpr s)) (modsInAnn ann) scrs
      in foldl (\a alt -> Set.union a (goAlt alt)) s1 alts
    Let ann binds body ->
      Set.union (modsInAnn ann) (Set.union (collectModsInDecls binds) (goExpr body))
    Constructor ann _ _ _ -> modsInAnn ann

  goAlt (CaseAlternative bs res) =
    let s1 = foldl (\a b -> Set.union a (goBinder b)) Set.empty bs
    in case res of
      Right e -> Set.union s1 (goExpr e)
      Left gs -> foldl (\a (Tuple g e) -> Set.union a (Set.union (goExpr g) (goExpr e))) s1 gs

  goBinder = case _ of
    NullBinder ann -> modsInAnn ann
    VarBinder ann _ -> modsInAnn ann
    NamedBinder ann _ b -> Set.union (modsInAnn ann) (goBinder b)
    LiteralBinder ann lit ->
      let s1 = modsInAnn ann
      in case lit of
        ArrayLiteral bs -> foldl (\a b -> Set.union a (goBinder b)) s1 bs
        ObjectLiteral fs -> foldl (\a (Tuple _ b) -> Set.union a (goBinder b)) s1 fs
        _ -> s1
    ConstructorBinder ann (Qualified m1 _) (Qualified m2 _) bs ->
      let
        s1 = modsInAnn ann
        s2 = case m1 of
          Just m -> Set.insert m s1
          Nothing -> s1
        s3 = case m2 of
          Just m -> Set.insert m s2
          Nothing -> s2
      in foldl (\a b -> Set.union a (goBinder b)) s3 bs

collectModsInDataDecls :: Array DataDecl -> Set ModuleName
collectModsInDataDecls = foldl (\acc d -> foldl (\a c -> foldl (\a2 ft -> Set.union a2 (modsInType ft)) a c.fields) acc d.constructors) Set.empty
  where
  modsInType = case _ of
    CFArray t -> modsInType t
    CFAdt fqn args ->
      let mSelf = if Array.length fqn > 1 then Set.singleton (Array.take (Array.length fqn - 1) fqn) else Set.empty
      in foldl (\a t -> Set.union a (modsInType t)) mSelf args
    CFTypeApp c args -> foldl (\a t -> Set.union a (modsInType t)) (modsInType c) args
    CFFunc args ret -> foldl (\a t -> Set.union a (modsInType t)) (modsInType ret) args
    CFRecord r -> modsInType r
    CFRow fs mTail ->
      let s1 = foldl (\a (Tuple _ t) -> Set.union a (modsInType t)) Set.empty fs
      in case mTail of
        Nothing -> s1
        Just t -> Set.union s1 (modsInType t)
    _ -> Set.empty

traverseStateEither :: forall a b s. (a -> s -> Either String (Tuple b s)) -> Array a -> s -> Either String (Tuple (Array b) s)
traverseStateEither f xs s0 = loop 0 [] s0
  where
  n = Array.length xs
  loop i acc s
    | i >= n = Right (Tuple acc s)
    | otherwise = case Array.index xs i of
        Nothing -> Right (Tuple acc s)
        Just x -> case f x s of
          Left err -> Left err
          Right (Tuple y s') -> loop (i + 1) (Array.snoc acc y) s'

traverseEither :: forall a b. (a -> Either String b) -> Array a -> Either String (Array b)
traverseEither f xs = loop 0 []
  where
  n = Array.length xs
  loop i acc
    | i >= n = Right acc
    | otherwise = case Array.index xs i of
        Nothing -> Right acc
        Just x -> case f x of
          Left err -> Left err
          Right y -> loop (i + 1) (Array.snoc acc y)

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
