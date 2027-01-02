-- | Interprocedural multi-tier program analyses powered by `Purlog`
-- | (100 % pure PureScript, zero-FFI SoA semi-naive Datalog).
-- |
-- | Provides three analyses directly over `Mu.CoreFn.Module`:
-- | 1. Polymorphic `forall t. On t a` context-sensitive target reachability
-- |    (`reaches_from_target(Decl, CallerTarget)`).
-- | 2. Strangler Fig migration planner (`blocked_by(Decl, Target, LeafFfi)`)
-- |    with unlock-impact ranking and minimal wire-serializable cut discovery.
-- | 3. Interprocedural distributed lint:
-- |    - N+1 RPC detection (`[OctoNPlusOneRpc]`, `[OctoRpcFanout]`),
-- |    - `Browser <-> @Server` untrusted taint flow (`[OctoUntrustedFlow]`,
-- |      `[OctoPublicBroadcastTaint]`),
-- |    - Server-only FFI leak detection in `@Browser` slices (`[OctoBrowserLeak]`).
module Octo.Compiler.PurlogAnalysis
  ( PolyTargetMap
  , LeafBlocker
  , SerializableCut
  , MigrationReport
  , LintSeverity(..)
  , LintFinding
  , LintReport
  , EndpointLintInput
  , BrowserPushLintInput
  , SliceLintInput
  , computePolyCallerTargets
  , analyzeMigration
  , formatMigrateReport
  , formatMigrateJson
  , analyzeSecurityAndPerfLint
  , formatLintReport
  , formatLintJson
  , lintHintsForInspect
  ) where

import Prelude

import Control.Monad.ST as ST
import Control.Monad.ST.Ref as STRef
import Data.Array as Array
import Data.Array.ST as STArray
import Data.Either (Either(..))
import Data.Foldable (foldl, intercalate)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust, maybe)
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
  , Expr(..)
  , Literal(..)
  , Module
  , ModuleName
  , Qualified(..)
  , SourceSpan
  )
import Mu.Host.Default.ToJson as FastToJson
import Octo.Compiler.CodecGen (TypeRegistry, prettyType, validateWireType)
import Octo.Compiler.Target
  ( Target(..)
  , extractOnTypeWithServer
  , targetFromCoreFnTypeWithServer
  , targetName
  )
import Partial.Unsafe (unsafePartial)
import Purlog.Iteration
  ( advance1
  , advance2
  , complete1
  , complete2
  , fromJoin1_2StaticTo1
  , fromJoin2_2StaticTo2
  , insert1
  , insert2
  , newVar1
  , newVar2
  )
import Purlog.Relation
  ( Rel2(..)
  , rel1FromST
  , rel1Rows
  , rel2FromST
  , rel2Swap
  )

type PolyTargetMap = Map String (Array Target)

type LeafBlocker =
  { decl :: String
  , modName :: String
  , ident :: String
  , modPath :: String
  , blockedDecls :: Int
  , solelyBlockedDecls :: Int
  , blockedModules :: Int
  }

type SerializableCut =
  { caller :: String
  , callee :: String
  , calleeType :: String
  , leafBlockersIsolated :: Int
  , callerCount :: Int
  }

type MigrationReport =
  { target :: Target
  , entryModule :: String
  , totalReachableDecls :: Int
  , readyDecls :: Int
  , blockedDecls :: Int
  , totalReachableMods :: Int
  , readyMods :: Int
  , blockedMods :: Int
  , leafBlockers :: Array LeafBlocker
  , serializableCuts :: Array SerializableCut
  }

data LintSeverity
  = LintWarning
  | LintInfo

derive instance Eq LintSeverity

severityLabel :: LintSeverity -> String
severityLabel = case _ of
  LintWarning -> "warning"
  LintInfo -> "info"

type LintFinding =
  { code :: String
  , severity :: LintSeverity
  , site :: String
  , decl :: String
  , message :: String
  }

type LintReport =
  { findings :: Array LintFinding
  , warningCount :: Int
  , infoCount :: Int
  }

type EndpointLintInput =
  { opId :: Int
  , name :: String
  , target :: Target
  , caller :: Target
  , isPublic :: Boolean
  , isStream :: Boolean
  , isForget :: Boolean
  , site :: String
  , captures :: Array { paramName :: String, displayName :: String, ty :: CoreFnType }
  , body :: Expr
  }

type BrowserPushLintInput =
  { pushId :: Int
  , caller :: Target
  , site :: String
  , captures :: Array { paramName :: String, displayName :: String, ty :: CoreFnType }
  , body :: Expr
  }

type SliceLintInput =
  { target :: Target
  , modules :: Array Module
  }

-- =============================================================================
-- Shared helpers
-- =============================================================================

atArr :: forall a. Array a -> Int -> a
atArr arr i = unsafePartial (Array.unsafeIndex arr i)

modDot :: ModuleName -> String
modDot = intercalate "."

declKeyOf :: ModuleName -> String -> String
declKeyOf mn ident = modDot mn <> "." <> ident

targetToInt :: Target -> Int
targetToInt = case _ of
  TargetGo -> 0
  TargetRust -> 1
  TargetJS -> 2
  TargetPHP -> 3
  TargetErl -> 4
  TargetPython -> 5
  TargetBrowser -> 6
  TargetWGSL -> 7
  TargetJava -> 8
  TargetDotNet -> 9
  TargetRuby -> 10

intToTarget :: Int -> Maybe Target
intToTarget = case _ of
  0 -> Just TargetGo
  1 -> Just TargetRust
  2 -> Just TargetJS
  3 -> Just TargetPHP
  4 -> Just TargetErl
  5 -> Just TargetPython
  6 -> Just TargetBrowser
  7 -> Just TargetWGSL
  8 -> Just TargetJava
  9 -> Just TargetDotNet
  10 -> Just TargetRuby
  _ -> Nothing

formatSpanSite :: SourceSpan -> String
formatSpanSite sp =
  if sp.name == "" then "<unknown>"
  else
    let
      fileName = case Array.last (String.split (Pattern "/") sp.name) of
        Just f -> f
        Nothing -> sp.name
    in
      fileName <> ":" <> show sp.start.line <> ":" <> show sp.start.column

exprAnnOf :: Expr -> Maybe Ann
exprAnnOf = case _ of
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

unwindTypeApps :: Expr -> { head :: Expr, typeArgs :: Array CoreFnType }
unwindTypeApps = go []
  where
  go acc = case _ of
    TypeApp _ inner ty -> go (Array.cons ty acc) inner
    other -> { head: other, typeArgs: acc }

unwindApps :: Expr -> { head :: Expr, args :: Array Expr }
unwindApps = go []
  where
  go acc = case _ of
    App _ f x -> go (Array.cons x acc) f
    other -> { head: other, args: acc }

stripDictApps :: Expr -> Expr
stripDictApps = case _ of
  App _ f _ -> stripDictApps f
  other -> other

-- | Match any Octo boundary call (`call`, `callAff`, `callAndForget`, `callStream`, `callAndForgetFor`).
matchOctoBoundary
  :: Target
  -> Expr
  -> Expr
  -> Maybe { kind :: String, toTarget :: Target, bodyExpr :: Expr, extraExprs :: Array Expr }
matchOctoBoundary serverTarget fnExpr argExpr =
  case matchStream of
    Just r -> Just r
    Nothing -> case matchForgetFor of
      Just r -> Just r
      Nothing -> case matchSimple of
        Just r -> Just r
        Nothing -> matchAff
  where
  matchStream = case fnExpr of
    App _ headFn prodExpr ->
      let u = unwindTypeApps (stripDictApps headFn)
      in case u.head of
        Var _ (Qualified (Just [ "Octo" ]) "callStream") ->
          let mTo = Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget
          in map (\t -> { kind: "callStream", toTarget: t, bodyExpr: prodExpr, extraExprs: [ argExpr ] }) mTo
        _ -> Nothing
    _ -> Nothing

  matchForgetFor = case fnExpr of
    App _ headFn audExpr ->
      let u = unwindTypeApps (stripDictApps headFn)
      in case u.head of
        Var _ (Qualified (Just [ "Octo" ]) "callAndForgetFor") ->
          Just { kind: "callAndForgetFor", toTarget: TargetBrowser, bodyExpr: argExpr, extraExprs: [ audExpr ] }
        _ -> Nothing
    _ -> Nothing

  matchSimple =
    let u = unwindTypeApps (stripDictApps fnExpr)
    in case u.head of
      Var _ (Qualified (Just [ "Octo" ]) nm) | nm == "call" || nm == "callAndForget" ->
        let
          mTo = case Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget of
            Just t -> Just t
            Nothing -> exprAnnOf argExpr >>= _.typ >>= extractOnTypeWithServer serverTarget <#> _.target
        in map (\t -> { kind: nm, toTarget: t, bodyExpr: argExpr, extraExprs: [] }) mTo
      _ -> Nothing

  matchAff = case fnExpr of
    App _ fDict _ ->
      let u = unwindTypeApps (stripDictApps fDict)
      in case u.head of
        Var _ (Qualified (Just [ "Octo", "Aff" ]) "callAff") ->
          let
            mTo = case Array.index u.typeArgs 0 >>= targetFromCoreFnTypeWithServer serverTarget of
              Just t -> Just t
              Nothing -> exprAnnOf argExpr >>= _.typ >>= extractOnTypeWithServer serverTarget <#> _.target
          in map (\t -> { kind: "callAff", toTarget: t, bodyExpr: argExpr, extraExprs: [] }) mTo
        _ -> Nothing
    _ -> Nothing

extractConcreteReturnOnTarget :: Target -> CoreFnType -> Maybe Target
extractConcreteReturnOnTarget serverTarget = case _ of
  CFForAll _ inner -> extractConcreteReturnOnTarget serverTarget inner
  CFConstrainedType _ inner -> extractConcreteReturnOnTarget serverTarget inner
  CFFunc _ ret -> extractConcreteReturnOnTarget serverTarget ret
  other -> map _.target (extractOnTypeWithServer serverTarget other)

isPolymorphicOnReturnType :: CoreFnType -> Boolean
isPolymorphicOnReturnType = case _ of
  CFForAll _ inner -> isPolymorphicOnReturnType inner
  CFConstrainedType _ inner -> isPolymorphicOnReturnType inner
  CFFunc _ ret -> isPolymorphicOnReturnType ret
  CFAdt [ "Octo", "On" ] [ CFTypeVar _, _ ] -> true
  CFTypeApp (CFAdt [ "Octo", "On" ] []) [ CFTypeVar _, _ ] -> true
  _ -> false

collectBinderNamesSet :: Set String -> Binder -> Set String
collectBinderNamesSet acc = case _ of
  NullBinder _ -> acc
  VarBinder _ n -> Set.insert n acc
  NamedBinder _ n b -> collectBinderNamesSet (Set.insert n acc) b
  LiteralBinder _ lit -> case lit of
    ArrayLiteral bs -> foldl collectBinderNamesSet acc bs
    ObjectLiteral fs -> foldl (\a (Tuple _ b) -> collectBinderNamesSet a b) acc fs
    _ -> acc
  ConstructorBinder _ _ _ bs -> foldl collectBinderNamesSet acc bs

isStdlibModName :: ModuleName -> Boolean
isStdlibModName mn = case Array.index mn 0 of
  Just "Prim" -> true
  Just "Prelude" -> true
  Just "Data" -> true
  Just "Control" -> true
  Just "Effect" -> true
  Just "Record" -> true
  Just "Partial" -> true
  Just "Unsafe" -> true
  Just "Safe" -> true
  Just "Type" -> true
  Just "Foreign" -> true
  Just "JS" -> true
  Just "Octo" -> true
  _ -> false

forEachDecl :: Module -> (Ann -> String -> Expr -> Array { ann :: Ann, ident :: String, expr :: Expr }) -> Array { ann :: Ann, ident :: String, expr :: Expr }
forEachDecl m _ = flattenBinds m.decls

flattenBinds :: Array Bind -> Array { ann :: Ann, ident :: String, expr :: Expr }
flattenBinds = Array.concatMap case _ of
  NonRec ann ident expr -> [ { ann, ident, expr } ]
  Rec grp -> map (\g -> { ann: g.ann, ident: g.ident, expr: g.expr }) grp

-- =============================================================================
-- 1. Polymorphic `forall t. On t a` Context-Sensitive Target Reachability
-- =============================================================================

-- | Computes `reaches_from_target(Decl, CallerTarget)` via semi-naive Datalog
-- | (`Purlog.Iteration.Var2`) so polymorphic `forall t. On t a` declarations
-- | inherit their exact concrete calling target(s) instead of falling back to
-- | `entryTarget`.
computePolyCallerTargets
  :: Target
  -> Target
  -> ModuleName
  -> Array Module
  -> PolyTargetMap
computePolyCallerTargets serverTarget entryTarget entryModule mods = ST.run do
  declIdRef <- STRef.new (Map.empty :: Map String Int)
  declKeysBuf <- STArray.new
  declConcreteBuf <- STArray.new
  declPolyBuf <- STArray.new
  declCountRef <- STRef.new 0

  let
    internDecl :: String -> ST.ST _ Int
    internDecl key = do
      m <- STRef.read declIdRef
      case Map.lookup key m of
        Just i -> pure i
        Nothing -> do
          i <- STRef.read declCountRef
          _ <- STRef.write (i + 1) declCountRef
          _ <- STRef.write (Map.insert key i m) declIdRef
          _ <- STArray.push key declKeysBuf
          _ <- STArray.push (-1) declConcreteBuf
          _ <- STArray.push false declPolyBuf
          pure i

  -- Pass 1: register all top-level declarations and their concrete/poly target tags.
  ST.for 0 (Array.length mods) \mi -> do
    let m = atArr mods mi
    let decls = flattenBinds m.decls
    ST.for 0 (Array.length decls) \di -> do
      let d = atArr decls di
      let key = declKeyOf m.moduleName d.ident
      dId <- internDecl key
      let
        mTy = case d.ann.typ of
          Just t -> Just t
          Nothing -> exprAnnOf d.expr >>= _.typ
        concT = mTy >>= extractConcreteReturnOnTarget serverTarget
        isPoly = maybe false isPolymorphicOnReturnType mTy
      case concT of
        Just t -> void (STArray.poke dId (targetToInt t) declConcreteBuf)
        Nothing -> pure unit
      when isPoly do
        void (STArray.poke dId true declPolyBuf)

  declConcreteArr <- STArray.unsafeFreeze declConcreteBuf
  declPolyArr <- STArray.unsafeFreeze declPolyBuf

  seedD0 <- STArray.new
  seedT1 <- STArray.new
  callSrc0 <- STArray.new
  callDst1 <- STArray.new

  -- Seed entryModule.main -> entryTarget (or all entryModule decls if no main).
  let mainKey = declKeyOf entryModule "main"
  dm0 <- STRef.read declIdRef
  case Map.lookup mainKey dm0 of
    Just mid -> do
      _ <- STArray.push mid seedD0
      void (STArray.push (targetToInt entryTarget) seedT1)
    Nothing -> pure unit

  -- Seed every concrete-target top-level declaration with its own concrete target.
  ST.for 0 (Array.length declConcreteArr) \did -> do
    let ct = atArr declConcreteArr did
    when (ct >= 0) do
      _ <- STArray.push did seedD0
      void (STArray.push ct seedT1)

  -- Pass 2: collect same-target call edges and boundary-body entry seeds.
  let
    resolveRef :: ModuleName -> Qualified String -> Maybe Int
    resolveRef selfMod (Qualified mbMod nm) =
      let targetMod = fromMaybe selfMod mbMod
      in Map.lookup (declKeyOf targetMod nm) dm0

    walkExpr :: ModuleName -> Int -> Maybe Int -> Set String -> Expr -> ST.ST _ Unit
    walkExpr selfMod callerId mbBoundaryTarget bound = case _ of
      Var _ q@(Qualified mbMod nm) ->
        if mbMod == Nothing && Set.member nm bound then pure unit
        else case resolveRef selfMod q of
          Nothing -> pure unit
          Just calleeId ->
            case mbBoundaryTarget of
              Just bTgt -> do
                _ <- STArray.push calleeId seedD0
                void (STArray.push bTgt seedT1)
              Nothing -> do
                _ <- STArray.push callerId callSrc0
                void (STArray.push calleeId callDst1)
      App _ f x ->
        case matchOctoBoundary serverTarget f x of
          Just bnd -> do
            walkExpr selfMod callerId (Just (targetToInt bnd.toTarget)) bound bnd.bodyExpr
            ST.for 0 (Array.length bnd.extraExprs) \ei ->
              walkExpr selfMod callerId mbBoundaryTarget bound (atArr bnd.extraExprs ei)
          Nothing -> do
            walkExpr selfMod callerId mbBoundaryTarget bound f
            walkExpr selfMod callerId mbBoundaryTarget bound x
      Abs _ p body -> walkExpr selfMod callerId mbBoundaryTarget (Set.insert p bound) body
      TypeApp _ e _ -> walkExpr selfMod callerId mbBoundaryTarget bound e
      Accessor _ _ e -> walkExpr selfMod callerId mbBoundaryTarget bound e
      Literal _ lit -> case lit of
        ArrayLiteral xs -> ST.for 0 (Array.length xs) \i -> walkExpr selfMod callerId mbBoundaryTarget bound (atArr xs i)
        ObjectLiteral fs -> ST.for 0 (Array.length fs) \i ->
          let Tuple _ e = atArr fs i
          in walkExpr selfMod callerId mbBoundaryTarget bound e
        _ -> pure unit
      ObjectUpdate _ base _ updates -> do
        walkExpr selfMod callerId mbBoundaryTarget bound base
        ST.for 0 (Array.length updates) \i ->
          let Tuple _ e = atArr updates i
          in walkExpr selfMod callerId mbBoundaryTarget bound e
      Case _ scrs alts -> do
        ST.for 0 (Array.length scrs) \i -> walkExpr selfMod callerId mbBoundaryTarget bound (atArr scrs i)
        ST.for 0 (Array.length alts) \i -> do
          let CaseAlternative bs res = atArr alts i
          let bound' = foldl collectBinderNamesSet bound bs
          case res of
            Right body -> walkExpr selfMod callerId mbBoundaryTarget bound' body
            Left guards -> ST.for 0 (Array.length guards) \gi -> do
              let Tuple g e = atArr guards gi
              walkExpr selfMod callerId mbBoundaryTarget bound' g
              walkExpr selfMod callerId mbBoundaryTarget bound' e
      Let _ binds body -> do
        boundRef <- STRef.new bound
        ST.for 0 (Array.length binds) \bi -> do
          bCur <- STRef.read boundRef
          case atArr binds bi of
            NonRec _ id' e' -> do
              walkExpr selfMod callerId mbBoundaryTarget bCur e'
              void (STRef.write (Set.insert id' bCur) boundRef)
            Rec grp -> do
              let bNext = foldl (\s g -> Set.insert g.ident s) bCur grp
              _ <- STRef.write bNext boundRef
              ST.for 0 (Array.length grp) \gi ->
                walkExpr selfMod callerId mbBoundaryTarget bNext (atArr grp gi).expr
        bFinal <- STRef.read boundRef
        walkExpr selfMod callerId mbBoundaryTarget bFinal body
      Constructor _ _ _ _ -> pure unit

  ST.for 0 (Array.length mods) \mi -> do
    let m = atArr mods mi
    when (Array.index m.moduleName 0 /= Just "Octo") do
      let decls = flattenBinds m.decls
      ST.for 0 (Array.length decls) \di -> do
        let d = atArr decls di
        case Map.lookup (declKeyOf m.moduleName d.ident) dm0 of
          Just cid -> walkExpr m.moduleName cid Nothing Set.empty d.expr
          Nothing -> pure unit

  -- Filter same-target call edges so propagation never overwrites a callee
  -- that already has an explicit concrete `On ConcreteTarget _` type.
  filtSrc0 <- STArray.new
  filtDst1 <- STArray.new
  rawSrc <- STArray.unsafeFreeze callSrc0
  rawDst <- STArray.unsafeFreeze callDst1
  ST.for 0 (Array.length rawSrc) \i -> do
    let dst = atArr rawDst i
    when (atArr declConcreteArr dst < 0) do
      _ <- STArray.push (atArr rawSrc i) filtSrc0
      void (STArray.push dst filtDst1)

  rSeed <- rel2FromST seedD0 seedT1
  rCalls <- rel2FromST filtSrc0 filtDst1

  vReachTgt <- newVar2
  insert2 rSeed vReachTgt
  running <- STRef.new true
  ST.while (STRef.read running) do
    changed <- advance2 vReachTgt
    if not changed then void (STRef.write false running)
    else fromJoin2_2StaticTo2 vReachTgt rCalls 2 1 vReachTgt

  Rel2 outD outT <- complete2 vReachTgt
  declKeys <- STArray.unsafeFreeze declKeysBuf

  -- Decode into `Map String (Array Target)` for polymorphic `On t` declarations.
  let
    addPair :: Map String (Set Target) -> Int -> Map String (Set Target)
    addPair acc idx =
      let
        dId = atArr outD idx
        tId = atArr outT idx
      in
        if not (atArr declPolyArr dId) then acc
        else case intToTarget tId of
          Nothing -> acc
          Just tgt ->
            let k = atArr declKeys dId
            in Map.alter (\prev -> Just (Set.insert tgt (fromMaybe Set.empty prev))) k acc

  accRef <- STRef.new (Map.empty :: Map String (Set Target))
  ST.for 0 (Array.length outD) \i -> do
    m <- STRef.read accRef
    void (STRef.write (addPair m i) accRef)
  finalSets <- STRef.read accRef
  pure (map Array.fromFoldable finalSets)

-- =============================================================================
-- 2. Strangler Fig Migration Planner (`blocked_by(Decl, Target, LeafFfi)`)
-- =============================================================================

unwrapMonadReturn :: CoreFnType -> CoreFnType
unwrapMonadReturn = case _ of
  CFForAll _ inner -> unwrapMonadReturn inner
  CFConstrainedType _ inner -> unwrapMonadReturn inner
  CFAdt [ "Effect", "Effect" ] [ a ] -> a
  CFAdt [ "Effect", "Aff", "Aff" ] [ a ] -> a
  CFAdt [ "Octo", "On" ] [ _, a ] -> a
  CFTypeApp (CFAdt [ "Effect", "Effect" ] []) [ a ] -> a
  CFTypeApp (CFAdt [ "Effect", "Aff", "Aff" ] []) [ a ] -> a
  CFTypeApp (CFAdt [ "Octo", "On" ] []) [ _, a ] -> a
  other -> other

decomposeFunctionType :: CoreFnType -> { params :: Array CoreFnType, ret :: CoreFnType }
decomposeFunctionType = go []
  where
  go acc = case _ of
    CFForAll _ inner -> go acc inner
    CFConstrainedType _ inner -> go acc inner
    CFFunc ps ret -> go (acc <> ps) ret
    other -> { params: acc, ret: other }

isWireCutSerializable :: TypeRegistry -> CoreFnType -> Boolean
isWireCutSerializable reg ty =
  let
    { params, ret } = decomposeFunctionType ty
    retVal = unwrapMonadReturn ret
    okParam p = case validateWireType reg p of
      Right _ -> true
      Left _ -> false
    okRet = case validateWireType reg retVal of
      Right _ -> true
      Left _ -> false
  in
    Array.all okParam params && okRet

-- | Compute the exact Strangler Fig migration readiness & blocker graph for
-- | migrating an application to `targetTo`, using `Purlog.Iteration` semi-naive
-- | Datalog propagation (`blocked_by(Decl, LeafFfi)`).
analyzeMigration
  :: TypeRegistry
  -> Target
  -> Target
  -> ModuleName
  -> Map Target (Set String)
  -> Array Module
  -> MigrationReport
analyzeMigration reg targetTo serverTarget entryModule incompatForeigns mods = ST.run do
  let incompatSet = fromMaybe Set.empty (Map.lookup targetTo incompatForeigns)

  declIdRef <- STRef.new (Map.empty :: Map String Int)
  declKeyBuf <- STArray.new
  declModBuf <- STArray.new
  declIdentBuf <- STArray.new
  declPathBuf <- STArray.new
  declTypeBuf <- STArray.new
  declIsLeafBuf <- STArray.new
  declIsStdBuf <- STArray.new
  declCountRef <- STRef.new 0

  let
    internDecl :: ModuleName -> String -> String -> Maybe CoreFnType -> Boolean -> ST.ST _ Int
    internDecl mn ident mpath mty isLeaf = do
      let key = declKeyOf mn ident
      m <- STRef.read declIdRef
      case Map.lookup key m of
        Just i -> pure i
        Nothing -> do
          i <- STRef.read declCountRef
          _ <- STRef.write (i + 1) declCountRef
          _ <- STRef.write (Map.insert key i m) declIdRef
          _ <- STArray.push key declKeyBuf
          _ <- STArray.push (modDot mn) declModBuf
          _ <- STArray.push ident declIdentBuf
          _ <- STArray.push mpath declPathBuf
          _ <- STArray.push mty declTypeBuf
          _ <- STArray.push isLeaf declIsLeafBuf
          _ <- STArray.push (isStdlibModName mn) declIsStdBuf
          pure i

  -- Pass 1: register all top-level bindings and foreign imports.
  ST.for 0 (Array.length mods) \mi -> do
    let m = atArr mods mi
    let mDot = modDot m.moduleName
    let isIncompatMod = Set.member mDot incompatSet
    ST.for 0 (Array.length m.foreigns) \fi -> do
      let Tuple ann fIdent = atArr m.foreigns fi
      void (internDecl m.moduleName fIdent m.modulePath ann.typ isIncompatMod)
    let decls = flattenBinds m.decls
    ST.for 0 (Array.length decls) \di -> do
      let d = atArr decls di
      let mTy = case d.ann.typ of
            Just t -> Just t
            Nothing -> exprAnnOf d.expr >>= _.typ
      void (internDecl m.moduleName d.ident m.modulePath mTy false)

  dm <- STRef.read declIdRef
  declIsLeafArr <- STArray.unsafeFreeze declIsLeafBuf
  declIsStdArr <- STArray.unsafeFreeze declIsStdBuf

  rootBuf <- STArray.new
  leafD0 <- STArray.new
  leafL1 <- STArray.new
  callSrc0 <- STArray.new
  callDst1 <- STArray.new

  -- Seed reachability from entryModule.main (or all exports of entryModule).
  let mainKey = declKeyOf entryModule "main"
  case Map.lookup mainKey dm of
    Just mid -> void (STArray.push mid rootBuf)
    Nothing ->
      ST.for 0 (Array.length mods) \mi -> do
        let m = atArr mods mi
        when (m.moduleName == entryModule) do
          ST.for 0 (Array.length m.exports) \ei -> do
            let ex = atArr m.exports ei
            case Map.lookup (declKeyOf entryModule ex) dm of
              Just eid -> void (STArray.push eid rootBuf)
              Nothing -> pure unit

  -- Seed leaf FFI blockers: blocked_by(leaf, leaf).
  ST.for 0 (Array.length declIsLeafArr) \did -> do
    when (atArr declIsLeafArr did) do
      _ <- STArray.push did leafD0
      void (STArray.push did leafL1)

  -- Pass 2: collect call graph edges (skipping calls already isolated inside
  -- an `Octo.call @Other` boundary where `Other /= targetTo`).
  let
    walkCalls :: ModuleName -> Int -> Set String -> Expr -> ST.ST _ Unit
    walkCalls selfMod callerId bound = case _ of
      Var _ (Qualified mbMod nm) ->
        if mbMod == Nothing && Set.member nm bound then pure unit
        else
          let tMod = fromMaybe selfMod mbMod
          in case Map.lookup (declKeyOf tMod nm) dm of
            Just calleeId -> do
              _ <- STArray.push callerId callSrc0
              void (STArray.push calleeId callDst1)
            Nothing -> pure unit
      App _ f x ->
        case matchOctoBoundary serverTarget f x of
          Just bnd -> do
            -- If already offloaded to a different target, it does not block `targetTo`!
            when (bnd.toTarget == targetTo) do
              walkCalls selfMod callerId bound bnd.bodyExpr
            ST.for 0 (Array.length bnd.extraExprs) \ei ->
              walkCalls selfMod callerId bound (atArr bnd.extraExprs ei)
          Nothing -> do
            walkCalls selfMod callerId bound f
            walkCalls selfMod callerId bound x
      Abs _ p body -> walkCalls selfMod callerId (Set.insert p bound) body
      TypeApp _ e _ -> walkCalls selfMod callerId bound e
      Accessor _ _ e -> walkCalls selfMod callerId bound e
      Literal _ lit -> case lit of
        ArrayLiteral xs -> ST.for 0 (Array.length xs) \i -> walkCalls selfMod callerId bound (atArr xs i)
        ObjectLiteral fs -> ST.for 0 (Array.length fs) \i ->
          let Tuple _ e = atArr fs i
          in walkCalls selfMod callerId bound e
        _ -> pure unit
      ObjectUpdate _ base _ updates -> do
        walkCalls selfMod callerId bound base
        ST.for 0 (Array.length updates) \i ->
          let Tuple _ e = atArr updates i
          in walkCalls selfMod callerId bound e
      Case _ scrs alts -> do
        ST.for 0 (Array.length scrs) \i -> walkCalls selfMod callerId bound (atArr scrs i)
        ST.for 0 (Array.length alts) \i -> do
          let CaseAlternative bs res = atArr alts i
          let bound' = foldl collectBinderNamesSet bound bs
          case res of
            Right body -> walkCalls selfMod callerId bound' body
            Left guards -> ST.for 0 (Array.length guards) \gi -> do
              let Tuple g e = atArr guards gi
              walkCalls selfMod callerId bound' g
              walkCalls selfMod callerId bound' e
      Let _ binds body -> do
        bRef <- STRef.new bound
        ST.for 0 (Array.length binds) \bi -> do
          bCur <- STRef.read bRef
          case atArr binds bi of
            NonRec _ id' e' -> do
              walkCalls selfMod callerId bCur e'
              void (STRef.write (Set.insert id' bCur) bRef)
            Rec grp -> do
              let bNext = foldl (\s g -> Set.insert g.ident s) bCur grp
              _ <- STRef.write bNext bRef
              ST.for 0 (Array.length grp) \gi ->
                walkCalls selfMod callerId bNext (atArr grp gi).expr
        bEnd <- STRef.read bRef
        walkCalls selfMod callerId bEnd body
      Constructor _ _ _ _ -> pure unit

  ST.for 0 (Array.length mods) \mi -> do
    let m = atArr mods mi
    let decls = flattenBinds m.decls
    ST.for 0 (Array.length decls) \di -> do
      let d = atArr decls di
      case Map.lookup (declKeyOf m.moduleName d.ident) dm of
        Just cid -> walkCalls m.moduleName cid Set.empty d.expr
        Nothing -> pure unit

  rRoots <- rel1FromST rootBuf
  rCalls <- rel2FromST callSrc0 callDst1
  let rRevCalls = rel2Swap rCalls

  -- Stratum 0: reachable declarations from entryModule.
  vReach <- newVar1
  insert1 rRoots vReach
  runReach <- STRef.new true
  ST.while (STRef.read runReach) do
    ch <- advance1 vReach
    if not ch then void (STRef.write false runReach)
    else fromJoin1_2StaticTo1 vReach rCalls 1 vReach
  reachRel <- complete1 vReach
  let reachSet = Set.fromFoldable (rel1Rows reachRel)

  -- Stratum 1: blocked_by(Decl, LeafFfi) via semi-naive Datalog.
  rLeafSeed <- rel2FromST leafD0 leafL1
  vBlocked <- newVar2
  insert2 rLeafSeed vBlocked
  runBlk <- STRef.new true
  ST.while (STRef.read runBlk) do
    ch <- advance2 vBlocked
    if not ch then void (STRef.write false runBlk)
    else fromJoin2_2StaticTo2 vBlocked rRevCalls 2 1 vBlocked
  Rel2 blkD blkL <- complete2 vBlocked

  declKeys <- STArray.unsafeFreeze declKeyBuf
  declMods <- STArray.unsafeFreeze declModBuf
  declIdents <- STArray.unsafeFreeze declIdentBuf
  declPaths <- STArray.unsafeFreeze declPathBuf
  declTypes <- STArray.unsafeFreeze declTypeBuf

  -- Build per-decl blocker sets (for reachable decls only) and per-leaf reverse stats.
  let
    buildBlkMaps :: { byDecl :: Map Int (Set Int), byLeaf :: Map Int (Set Int) }
    buildBlkMaps = ST.run do
      dMapRef <- STRef.new (Map.empty :: Map Int (Set Int))
      lMapRef <- STRef.new (Map.empty :: Map Int (Set Int))
      ST.for 0 (Array.length blkD) \i -> do
        let d = atArr blkD i
        let l = atArr blkL i
        when (Set.member d reachSet) do
          dm' <- STRef.read dMapRef
          lm' <- STRef.read lMapRef
          _ <- STRef.write (Map.alter (\prev -> Just (Set.insert l (fromMaybe Set.empty prev))) d dm') dMapRef
          void (STRef.write (Map.alter (\prev -> Just (Set.insert d (fromMaybe Set.empty prev))) l lm') lMapRef)
      byDecl <- STRef.read dMapRef
      byLeaf <- STRef.read lMapRef
      pure { byDecl, byLeaf }

    reachArr = Array.filter (\d -> not (atArr declIsStdArr d)) (rel1Rows reachRel)
    reachUserMods = foldl (\s d -> Set.insert (atArr declMods d) s) Set.empty reachArr
    blockedUserDecls = Array.filter (\d -> Map.member d buildBlkMaps.byDecl) reachArr
    blockedUserMods = foldl (\s d -> Set.insert (atArr declMods d) s) Set.empty blockedUserDecls

    leafBlockers :: Array LeafBlocker
    leafBlockers =
      let
        entries = Map.toUnfoldable buildBlkMaps.byLeaf :: Array (Tuple Int (Set Int))
        mkLeaf (Tuple lId dSet) =
          let
            userDs = Array.filter (\d -> not (atArr declIsStdArr d)) (Array.fromFoldable dSet)
            solely = Array.length $ Array.filter (\d ->
              case Map.lookup d buildBlkMaps.byDecl of
                Just ls -> Set.size ls == 1
                Nothing -> false
            ) userDs
            modsSet = foldl (\s d -> Set.insert (atArr declMods d) s) Set.empty userDs
          in
            { decl: atArr declKeys lId
            , modName: atArr declMods lId
            , ident: atArr declIdents lId
            , modPath: atArr declPaths lId
            , blockedDecls: Array.length userDs
            , solelyBlockedDecls: solely
            , blockedModules: Set.size modsSet
            }
        allLeaves = Array.filter (\lb -> lb.blockedDecls > 0) (map mkLeaf entries)
      in
        Array.sortBy (\a b -> compare b.solelyBlockedDecls a.solelyBlockedDecls <> compare b.blockedDecls a.blockedDecls <> compare a.decl b.decl) allLeaves

    -- Minimal wire-serializable Strangler Fig cuts:
    -- Edges `caller -> callee` where both are reachable user decls, callee is blocked,
    -- caller is not itself a leaf FFI, and callee's signature passes `validateWireType`.
    Rel2 cSrc cDst = rCalls
    serializableCuts :: Array SerializableCut
    serializableCuts = ST.run do
      -- Group callers per blocked wire-serializable callee.
      byCalleeRef <- STRef.new (Map.empty :: Map Int (Set Int))
      ST.for 0 (Array.length cSrc) \i -> do
        let u = atArr cSrc i
        let v = atArr cDst i
        when (u /= v && Set.member u reachSet && Set.member v reachSet
              && not (atArr declIsStdArr u) && not (atArr declIsLeafArr u)
              && Map.member v buildBlkMaps.byDecl) do
          case atArr declTypes v of
            Just vTy | isWireCutSerializable reg vTy -> do
              m <- STRef.read byCalleeRef
              void (STRef.write (Map.alter (\prev -> Just (Set.insert u (fromMaybe Set.empty prev))) v m) byCalleeRef)
            _ -> pure unit
      byCallee <- STRef.read byCalleeRef
      let
        items = Map.toUnfoldable byCallee :: Array (Tuple Int (Set Int))
        mkCut (Tuple vId callers) =
          let
            callerList = Array.sort (map (atArr declKeys) (Array.fromFoldable callers))
            sampleCaller = fromMaybe "" (Array.head callerList)
            vTyStr = case atArr declTypes vId of
              Just t -> prettyType t
              Nothing -> "?"
            leafCnt = case Map.lookup vId buildBlkMaps.byDecl of
              Just ls -> Set.size ls
              Nothing -> 0
          in
            { caller: sampleCaller
            , callee: atArr declKeys vId
            , calleeType: vTyStr
            , leafBlockersIsolated: leafCnt
            , callerCount: Set.size callers
            }
      pure (Array.sortBy (\a b -> compare b.callerCount a.callerCount <> compare b.leafBlockersIsolated a.leafBlockersIsolated <> compare a.callee b.callee) (map mkCut items))

  pure
    { target: targetTo
    , entryModule: modDot entryModule
    , totalReachableDecls: Array.length reachArr
    , readyDecls: max 0 (Array.length reachArr - Array.length blockedUserDecls)
    , blockedDecls: Array.length blockedUserDecls
    , totalReachableMods: Set.size reachUserMods
    , readyMods: max 0 (Set.size reachUserMods - Set.size blockedUserMods)
    , blockedMods: Set.size blockedUserMods
    , leafBlockers
    , serializableCuts
    }

formatMigrateReport :: Int -> MigrationReport -> String
formatMigrateReport topN rep =
  let
    pct a b = if b <= 0 then "100 %" else show ((a * 100) / b) <> " %"
    topLeaves = Array.take topN rep.leafBlockers
    topCuts = Array.take topN rep.serializableCuts
    header =
      [ "octopurs migrate --to " <> targetName rep.target <> " (powered by purlog)"
      , "  Entry:           " <> rep.entryModule
      , "  Ready decls:     " <> show rep.readyDecls <> " / " <> show rep.totalReachableDecls <> " (" <> pct rep.readyDecls rep.totalReachableDecls <> ")"
      , "  Ready modules:   " <> show rep.readyMods <> " / " <> show rep.totalReachableMods <> " (" <> pct rep.readyMods rep.totalReachableMods <> ")"
      , "  Leaf FFI blockers (" <> show (Array.length rep.leafBlockers) <> " total, showing top " <> show (Array.length topLeaves) <> "):"
      ]
    leafLines =
      if Array.null topLeaves then [ "    (none: 100 % ready to migrate to @" <> targetName rep.target <> "!)" ]
      else map (\lb ->
        "    - " <> lb.decl <> " (" <> lb.modPath <> "): blocks " <> show lb.blockedDecls <> " decls across " <> show lb.blockedModules <> " modules (sole blocker for " <> show lb.solelyBlockedDecls <> " decls)"
      ) topLeaves
    cutHeader = [ "  Minimal wire-serializable Strangler Fig cuts (" <> show (Array.length rep.serializableCuts) <> " total, showing top " <> show (Array.length topCuts) <> "):" ]
    cutLines =
      if Array.null topCuts then [ "    (none)" ]
      else map (\c ->
        "    - " <> c.callee <> " :: " <> c.calleeType <> "  (called by " <> show c.callerCount <> " decl(s), e.g. " <> c.caller <> "; isolates " <> show c.leafBlockersIsolated <> " leaf blocker(s))"
      ) topCuts
  in
    intercalate "\n" (header <> leafLines <> cutHeader <> cutLines)

formatMigrateJson :: Int -> MigrationReport -> String
formatMigrateJson topN rep =
  let
    esc s = "\"" <> FastToJson.escapeJsonString s <> "\""
    encLeaf lb =
      "    { \"decl\": " <> esc lb.decl
        <> ", \"module\": " <> esc lb.modName
        <> ", \"ident\": " <> esc lb.ident
        <> ", \"path\": " <> esc lb.modPath
        <> ", \"blockedDecls\": " <> show lb.blockedDecls
        <> ", \"solelyBlockedDecls\": " <> show lb.solelyBlockedDecls
        <> ", \"blockedModules\": " <> show lb.blockedModules
        <> " }"
    encCut c =
      "    { \"callee\": " <> esc c.callee
        <> ", \"sampleCaller\": " <> esc c.caller
        <> ", \"type\": " <> esc c.calleeType
        <> ", \"callerCount\": " <> show c.callerCount
        <> ", \"leafBlockersIsolated\": " <> show c.leafBlockersIsolated
        <> " }"
  in
    "{\n"
      <> "  \"target\": " <> esc (targetName rep.target) <> ",\n"
      <> "  \"entryModule\": " <> esc rep.entryModule <> ",\n"
      <> "  \"totalReachableDecls\": " <> show rep.totalReachableDecls <> ",\n"
      <> "  \"readyDecls\": " <> show rep.readyDecls <> ",\n"
      <> "  \"blockedDecls\": " <> show rep.blockedDecls <> ",\n"
      <> "  \"totalReachableMods\": " <> show rep.totalReachableMods <> ",\n"
      <> "  \"readyMods\": " <> show rep.readyMods <> ",\n"
      <> "  \"blockedMods\": " <> show rep.blockedMods <> ",\n"
      <> "  \"leafBlockers\": [\n" <> intercalate ",\n" (map encLeaf (Array.take topN rep.leafBlockers)) <> "\n  ],\n"
      <> "  \"serializableCuts\": [\n" <> intercalate ",\n" (map encCut (Array.take topN rep.serializableCuts)) <> "\n  ]\n"
      <> "}"

-- =============================================================================
-- 3. Interprocedural Distributed Lint (N+1 RPC + Browser <-> @Server Taint)
-- =============================================================================

isSequentialLoopCombinator :: Qualified String -> Boolean
isSequentialLoopCombinator = case _ of
  Qualified (Just [ "Data", "Traversable" ]) nm -> nm == "traverse" || nm == "for" || nm == "sequence"
  Qualified (Just [ "Data", "Foldable" ]) nm -> nm == "traverse_" || nm == "for_" || nm == "foldM" || nm == "sequence_"
  Qualified (Just [ "Control", "Monad", "Rec", "Class" ]) nm -> nm == "tailRecM" || nm == "tailRecM2" || nm == "tailRecM3" || nm == "whileJust" || nm == "untilJust"
  Qualified (Just [ "Control", "Monad", "Loops" ]) _ -> true
  Qualified (Just [ "Data", "Functor" ]) nm -> nm == "map"
  Qualified (Just [ "Data", "Array" ]) nm -> nm == "mapWithIndex"
  _ -> false

isParallelFanoutCombinator :: Qualified String -> Boolean
isParallelFanoutCombinator = case _ of
  Qualified (Just [ "Control", "Parallel" ]) nm -> nm == "parTraverse" || nm == "parTraverse_" || nm == "parSequence" || nm == "parSequence_"
  _ -> false

isSensitiveSinkDecl :: ModuleName -> String -> Boolean
isSensitiveSinkDecl mn ident =
  let
    mLower = String.toLower (modDot mn)
    iLower = String.toLower ident
    hasAny hay needles = Array.any (\p -> String.contains (Pattern p) hay) needles
    isOctoOrPure =
      Array.index mn 0 == Just "Octo"
        || Array.index mn 0 == Just "Prim"
        || Array.index mn 0 == Just "Data"
        || Array.index mn 0 == Just "Control"
        || Array.index mn 0 == Just "Prelude"
  in
    if mLower == "unsafe.coerce" then true
    else if isOctoOrPure then false
    else
      hasAny mLower [ "postgres", "sql", "mysql", "sqlite", "database", "db", "node.fs", "childprocess", "exec", "shell", "http", "client" ]
        || hasAny iLower [ "query", "exec", "sql", "eval", "shell", "spawn", "readfile", "writefile", "unlink", "openfile", "rawsql", "cmd" ]

isServerSecretFfiMod :: ModuleName -> Boolean
isServerSecretFfiMod mn =
  let mLower = String.toLower (modDot mn)
  in Array.any (\p -> String.contains (Pattern p) mLower)
    [ "node.process", "node.fs", "node.childprocess", "postgres", "redis", "rabbitmq", "amqp", "mysql", "sqlite" ]

isSanitizerReturnType :: CoreFnType -> Boolean
isSanitizerReturnType ty =
  let ret = unwrapMonadReturn (decomposeFunctionType ty).ret
  in case ret of
    CFAdt [ "Data", "Maybe", "Maybe" ] _ -> true
    CFAdt [ "Data", "Either", "Either" ] _ -> true
    CFTypeApp (CFAdt [ "Data", "Maybe", "Maybe" ] []) _ -> true
    CFTypeApp (CFAdt [ "Data", "Either", "Either" ] []) _ -> true
    CFInt -> true
    CFNumber -> true
    CFBoolean -> true
    _ -> false

isRawUntrustedType :: CoreFnType -> Boolean
isRawUntrustedType = case _ of
  CFInt -> false
  CFNumber -> false
  CFBoolean -> false
  CFUnit -> false
  CFChar -> false
  _ -> true

isAudienceAllExpr :: Expr -> Boolean
isAudienceAllExpr = case _ of
  Var _ (Qualified (Just [ "Octo" ]) "All") -> true
  Constructor _ _ "All" _ -> true
  TypeApp _ e _ -> isAudienceAllExpr e
  _ -> false

-- | Run interprocedural N+1 RPC, untrusted `Browser <-> @Server` taint flow,
-- | and `@Browser` server-FFI leak analyses over the split program via `Purlog`.
analyzeSecurityAndPerfLint
  :: Target
  -> Target
  -> ModuleName
  -> Array EndpointLintInput
  -> Array BrowserPushLintInput
  -> Array SliceLintInput
  -> Array Module
  -> LintReport
analyzeSecurityAndPerfLint serverTarget _entryTarget _entryModule endpoints _pushes slices mods = ST.run do
  declIdRef <- STRef.new (Map.empty :: Map String Int)
  declKeyBuf <- STArray.new
  declSpanBuf <- STArray.new
  declTypeBuf <- STArray.new
  declIsForeignBuf <- STArray.new
  declIsSinkBuf <- STArray.new
  declCountRef <- STRef.new 0

  let
    internDecl :: ModuleName -> String -> SourceSpan -> Maybe CoreFnType -> Boolean -> ST.ST _ Int
    internDecl mn ident sp mty isFor = do
      let key = declKeyOf mn ident
      m <- STRef.read declIdRef
      case Map.lookup key m of
        Just i -> pure i
        Nothing -> do
          i <- STRef.read declCountRef
          _ <- STRef.write (i + 1) declCountRef
          _ <- STRef.write (Map.insert key i m) declIdRef
          _ <- STArray.push key declKeyBuf
          _ <- STArray.push sp declSpanBuf
          _ <- STArray.push mty declTypeBuf
          _ <- STArray.push isFor declIsForeignBuf
          _ <- STArray.push (isFor && isSensitiveSinkDecl mn ident) declIsSinkBuf
          pure i

  ST.for 0 (Array.length mods) \mi -> do
    let m = atArr mods mi
    ST.for 0 (Array.length m.foreigns) \fi -> do
      let Tuple ann fIdent = atArr m.foreigns fi
      void (internDecl m.moduleName fIdent ann.sourceSpan ann.typ true)
    let decls = flattenBinds m.decls
    ST.for 0 (Array.length decls) \di -> do
      let d = atArr decls di
      let mTy = case d.ann.typ of
            Just t -> Just t
            Nothing -> exprAnnOf d.expr >>= _.typ
      void (internDecl m.moduleName d.ident d.ann.sourceSpan mTy false)

  dm <- STRef.read declIdRef
  declKeys <- STArray.unsafeFreeze declKeyBuf
  declSpans <- STArray.unsafeFreeze declSpanBuf
  declTypes <- STArray.unsafeFreeze declTypeBuf
  declIsSink <- STArray.unsafeFreeze declIsSinkBuf

  -- 1. Build call graph, direct RPC sites, and loop-combinator call sites.
  callSrc0 <- STArray.new
  callDst1 <- STArray.new
  rpcDecl0 <- STArray.new
  rpcSite1 <- STArray.new
  rpcSiteLabelsBuf <- STArray.new
  loopSitesRef <- STRef.new ([] :: Array { callerId :: Int, site :: String, kind :: String, isPar :: Boolean, callbackDecls :: Array Int, directRpcLabel :: Maybe String })

  let
    addRpcSite :: Int -> String -> ST.ST _ Int
    addRpcSite callerId label = do
      sid <- STArray.length rpcSiteLabelsBuf
      _ <- STArray.push label rpcSiteLabelsBuf
      _ <- STArray.push callerId rpcDecl0
      _ <- STArray.push sid rpcSite1
      pure sid

    collectRefsInExpr :: ModuleName -> Set String -> Expr -> { decls :: Array Int, directRpc :: Maybe String }
    collectRefsInExpr selfMod bound0 root = ST.run do
      dsBuf <- STArray.new
      rpcRef <- STRef.new (Nothing :: Maybe String)
      let
        go bnd = case _ of
          Var _ (Qualified mbMod nm) ->
            if mbMod == Nothing && Set.member nm bnd then pure unit
            else case Map.lookup (declKeyOf (fromMaybe selfMod mbMod) nm) dm of
              Just cid -> void (STArray.push cid dsBuf)
              Nothing -> pure unit
          App appAnn f x ->
            case matchOctoBoundary serverTarget f x of
              Just bnd' -> do
                _ <- STRef.write (Just (bnd'.kind <> " @" <> targetName bnd'.toTarget <> " at " <> formatSpanSite appAnn.sourceSpan)) rpcRef
                go bnd bnd'.bodyExpr
              Nothing -> do
                go bnd f
                go bnd x
          Abs _ p body -> go (Set.insert p bnd) body
          TypeApp _ e _ -> go bnd e
          Accessor _ _ e -> go bnd e
          Literal _ lit -> case lit of
            ArrayLiteral xs -> ST.for 0 (Array.length xs) \i -> go bnd (atArr xs i)
            ObjectLiteral fs -> ST.for 0 (Array.length fs) \i -> let Tuple _ e = atArr fs i in go bnd e
            _ -> pure unit
          ObjectUpdate _ base _ updates -> do
            go bnd base
            ST.for 0 (Array.length updates) \i -> let Tuple _ e = atArr updates i in go bnd e
          Case _ scrs alts -> do
            ST.for 0 (Array.length scrs) \i -> go bnd (atArr scrs i)
            ST.for 0 (Array.length alts) \i -> do
              let CaseAlternative bs res = atArr alts i
              let bnd' = foldl collectBinderNamesSet bnd bs
              case res of
                Right e -> go bnd' e
                Left gs -> ST.for 0 (Array.length gs) \gi -> let Tuple g e = atArr gs gi in go bnd' g *> go bnd' e
          Let _ binds body -> do
            bRef <- STRef.new bnd
            ST.for 0 (Array.length binds) \bi -> do
              bc <- STRef.read bRef
              case atArr binds bi of
                NonRec _ id' e' -> go bc e' *> void (STRef.write (Set.insert id' bc) bRef)
                Rec grp -> do
                  let bn = foldl (\s g -> Set.insert g.ident s) bc grp
                  _ <- STRef.write bn bRef
                  ST.for 0 (Array.length grp) \gi -> go bn (atArr grp gi).expr
            bf <- STRef.read bRef
            go bf body
          Constructor _ _ _ _ -> pure unit
      go bound0 root
      ds <- STArray.unsafeFreeze dsBuf
      dr <- STRef.read rpcRef
      pure { decls: Array.nub ds, directRpc: dr }

    walkDecl :: ModuleName -> Int -> Set String -> Expr -> ST.ST _ Unit
    walkDecl selfMod callerId bound = case _ of
      Var _ (Qualified mbMod nm) ->
        if mbMod == Nothing && Set.member nm bound then pure unit
        else case Map.lookup (declKeyOf (fromMaybe selfMod mbMod) nm) dm of
          Just calleeId -> do
            _ <- STArray.push callerId callSrc0
            void (STArray.push calleeId callDst1)
          Nothing -> pure unit
      e@(App appAnn f x) ->
        case matchOctoBoundary serverTarget f x of
          Just bnd -> do
            let lbl = bnd.kind <> " @" <> targetName bnd.toTarget <> " at " <> formatSpanSite appAnn.sourceSpan
            void (addRpcSite callerId lbl)
            walkDecl selfMod callerId bound bnd.bodyExpr
            ST.for 0 (Array.length bnd.extraExprs) \ei -> walkDecl selfMod callerId bound (atArr bnd.extraExprs ei)
          Nothing -> do
            -- Detect higher-order loop/traversal combinator calls at the outer application spine.
            let { head, args } = unwindApps e
            let headBase = (unwindTypeApps head).head
            case headBase of
              Var _ q | isSequentialLoopCombinator q || isParallelFanoutCombinator q -> do
                let isPar = isParallelFanoutCombinator q
                let combName = case q of Qualified _ nm -> nm
                -- Inspect non-dictionary arguments for callbacks reaching RPCs.
                let cbRefs = foldl (\acc a ->
                      let r = collectRefsInExpr selfMod bound a
                      in { decls: acc.decls <> r.decls
                         , directRpc: case acc.directRpc of
                             Just _ -> acc.directRpc
                             Nothing -> r.directRpc
                         }
                    ) { decls: [], directRpc: Nothing } args
                when (isJust cbRefs.directRpc || not (Array.null cbRefs.decls)) do
                  prev <- STRef.read loopSitesRef
                  void (STRef.write (Array.snoc prev { callerId, site: formatSpanSite appAnn.sourceSpan, kind: combName, isPar, callbackDecls: Array.nub cbRefs.decls, directRpcLabel: cbRefs.directRpc }) loopSitesRef)
              _ -> pure unit
            walkDecl selfMod callerId bound f
            walkDecl selfMod callerId bound x
      Abs _ p body -> walkDecl selfMod callerId (Set.insert p bound) body
      TypeApp _ e _ -> walkDecl selfMod callerId bound e
      Accessor _ _ e -> walkDecl selfMod callerId bound e
      Literal _ lit -> case lit of
        ArrayLiteral xs -> ST.for 0 (Array.length xs) \i -> walkDecl selfMod callerId bound (atArr xs i)
        ObjectLiteral fs -> ST.for 0 (Array.length fs) \i -> let Tuple _ e = atArr fs i in walkDecl selfMod callerId bound e
        _ -> pure unit
      ObjectUpdate _ base _ updates -> do
        walkDecl selfMod callerId bound base
        ST.for 0 (Array.length updates) \i -> let Tuple _ e = atArr updates i in walkDecl selfMod callerId bound e
      Case _ scrs alts -> do
        ST.for 0 (Array.length scrs) \i -> walkDecl selfMod callerId bound (atArr scrs i)
        ST.for 0 (Array.length alts) \i -> do
          let CaseAlternative bs res = atArr alts i
          let bound' = foldl collectBinderNamesSet bound bs
          case res of
            Right body -> walkDecl selfMod callerId bound' body
            Left gs -> ST.for 0 (Array.length gs) \gi -> let Tuple g e = atArr gs gi in walkDecl selfMod callerId bound' g *> walkDecl selfMod callerId bound' e
      Let _ binds body -> do
        bRef <- STRef.new bound
        ST.for 0 (Array.length binds) \bi -> do
          bc <- STRef.read bRef
          case atArr binds bi of
            NonRec _ id' e' -> walkDecl selfMod callerId bc e' *> void (STRef.write (Set.insert id' bc) bRef)
            Rec grp -> do
              let bn = foldl (\s g -> Set.insert g.ident s) bc grp
              _ <- STRef.write bn bRef
              ST.for 0 (Array.length grp) \gi -> walkDecl selfMod callerId bn (atArr grp gi).expr
        bf <- STRef.read bRef
        walkDecl selfMod callerId bf body
      Constructor _ _ _ _ -> pure unit

  ST.for 0 (Array.length mods) \mi -> do
    let m = atArr mods mi
    when (not (isStdlibModName m.moduleName)) do
      let decls = flattenBinds m.decls
      ST.for 0 (Array.length decls) \di -> do
        let d = atArr decls di
        case Map.lookup (declKeyOf m.moduleName d.ident) dm of
          Just cid -> walkDecl m.moduleName cid Set.empty d.expr
          Nothing -> pure unit

  rCalls <- rel2FromST callSrc0 callDst1
  let rRevCalls = rel2Swap rCalls
  rRpcSeed <- rel2FromST rpcDecl0 rpcSite1
  rpcLabels <- STArray.unsafeFreeze rpcSiteLabelsBuf

  -- Semi-naive Datalog: reaches_rpc(Decl, RpcSiteId).
  vReachRpc <- newVar2
  insert2 rRpcSeed vReachRpc
  runRpc <- STRef.new true
  ST.while (STRef.read runRpc) do
    ch <- advance2 vReachRpc
    if not ch then void (STRef.write false runRpc)
    else fromJoin2_2StaticTo2 vReachRpc rRevCalls 2 1 vReachRpc
  Rel2 rrD rrS <- complete2 vReachRpc

  -- Map decl -> reached RPC labels.
  rpcMapRef <- STRef.new (Map.empty :: Map Int (Array String))
  ST.for 0 (Array.length rrD) \i -> do
    let d = atArr rrD i
    let s = atArr rrS i
    let lbl = atArr rpcLabels s
    m <- STRef.read rpcMapRef
    void (STRef.write (Map.alter (\prev -> Just (Array.snoc (fromMaybe [] prev) lbl)) d m) rpcMapRef)
  rpcByDecl <- STRef.read rpcMapRef

  -- Cycle detection restricted to RPC-reaching declarations (tiny subgraph -> < 1 ms!).
  let rpcDeclSet = Set.fromFoldable (Map.keys rpcByDecl)
  subSrc0 <- STArray.new
  subDst1 <- STArray.new
  let Rel2 cs0 cs1 = rCalls
  ST.for 0 (Array.length cs0) \i -> do
    let u = atArr cs0 i
    let v = atArr cs1 i
    when (Set.member u rpcDeclSet && Set.member v rpcDeclSet) do
      _ <- STArray.push u subSrc0
      void (STArray.push v subDst1)
  rSubCalls <- rel2FromST subSrc0 subDst1
  -- Transitive closure `reachRev(dst, src)` over the RPC-reaching subgraph.
  vCycle <- newVar2
  insert2 (rel2Swap rSubCalls) vCycle
  runCyc <- STRef.new true
  ST.while (STRef.read runCyc) do
    ch <- advance2 vCycle
    if not ch then void (STRef.write false runCyc)
    else fromJoin2_2StaticTo2 vCycle rSubCalls 2 1 vCycle
  Rel2 cycA cycB <- complete2 vCycle

  findingsRef <- STRef.new ([] :: Array LintFinding)
  seenKeysRef <- STRef.new (Set.empty :: Set String)
  let
    addFinding :: LintFinding -> ST.ST _ Unit
    addFinding f = do
      seen <- STRef.read seenKeysRef
      let k = f.code <> "|" <> f.site <> "|" <> f.decl
      when (not (Set.member k seen)) do
        _ <- STRef.write (Set.insert k seen) seenKeysRef
        prev <- STRef.read findingsRef
        void (STRef.write (Array.snoc prev f) findingsRef)

  -- Emit recursive-cycle N+1 RPC findings.
  ST.for 0 (Array.length cycA) \i -> do
    let u = atArr cycA i
    let v = atArr cycB i
    when (u == v) do
      let dName = atArr declKeys u
      let dSite = formatSpanSite (atArr declSpans u)
      let rpcLbl = fromMaybe "RPC" (Map.lookup u rpcByDecl >>= Array.head)
      addFinding
        { code: "OctoNPlusOneRpc"
        , severity: LintWarning
        , site: dSite
        , decl: dName
        , message: "recursive cycle in '" <> dName <> "' transitively invokes " <> rpcLbl <> "; batch inputs outside the recursion to avoid N+1 RPC round-trips"
        }

  -- Emit traversal/loop-combinator N+1 RPC findings.
  loopSites <- STRef.read loopSitesRef
  ST.for 0 (Array.length loopSites) \i -> do
    let ls = atArr loopSites i
    let
      mbRpc = case ls.directRpcLabel of
        Just l -> Just l
        Nothing -> Array.findMap (\d -> Map.lookup d rpcByDecl >>= Array.head) ls.callbackDecls
    case mbRpc of
      Nothing -> pure unit
      Just rpcLbl -> do
        let callerName = atArr declKeys ls.callerId
        if ls.isPar then
          addFinding
            { code: "OctoRpcFanout"
            , severity: LintInfo
            , site: ls.site
            , decl: callerName
            , message: "'" <> ls.kind <> "' in '" <> callerName <> "' fans out concurrent calls to " <> rpcLbl <> "; consider batching if collection size is large"
            }
        else
          addFinding
            { code: "OctoNPlusOneRpc"
            , severity: LintWarning
            , site: ls.site
            , decl: callerName
            , message: "sequential '" <> ls.kind <> "' in '" <> callerName <> "' transitively invokes " <> rpcLbl <> "; batch inputs into one RPC or use parTraverse"
            }

  -- 2. Interprocedural Browser <-> @Server Taint Analysis (Purlog semi-naive Var1).
  -- Encode `(declId, paramIdx)` as `declId * 32 + paramIdx` (paramIdx in 0..30; 31 = return value).
  let
    maxP = 30
    encParam d p = d * 32 + min maxP p
    encRet d = d * 32 + 31

  taintSeedBuf <- STArray.new
  taintEdge0 <- STArray.new
  taintEdge1 <- STArray.new
  sinkHitSrc0 <- STArray.new
  sinkHitDecl1 <- STArray.new
  broadcastTaintSrcBuf <- STArray.new
  directTaintFindingsRef <- STRef.new ([] :: Array LintFinding)

  -- Build interprocedural taint transfer edges for every user declaration.
  let
    peelLamParams :: Expr -> { params :: Array String, body :: Expr }
    peelLamParams = go []
      where
      go acc = case _ of
        Abs _ p b -> go (Array.snoc acc p) b
        other -> { params: acc, body: other }

    -- Collect taint node IDs (`encParam`/`encRet` or local taint bindings) flowing out of an expression.
    collectExprTaintNodes :: ModuleName -> Map String (Array Int) -> Expr -> Array Int
    collectExprTaintNodes selfMod env = case _ of
      Var _ (Qualified Nothing nm) -> fromMaybe [] (Map.lookup nm env)
      Var _ (Qualified (Just m) nm) ->
        if m == [ "Octo" ] && nm == "getHttpContext" then [ -2 ] -- synthetic HttpContext source
        else case Map.lookup (declKeyOf m nm) dm of
          Just cid -> [ encRet cid ]
          Nothing -> []
      Accessor _ _ inner -> collectExprTaintNodes selfMod env inner
      TypeApp _ inner _ -> collectExprTaintNodes selfMod env inner
      Literal _ lit -> case lit of
        ArrayLiteral xs -> Array.concatMap (collectExprTaintNodes selfMod env) xs
        ObjectLiteral fs -> Array.concatMap (\(Tuple _ e) -> collectExprTaintNodes selfMod env e) fs
        _ -> []
      ObjectUpdate _ base _ updates ->
        collectExprTaintNodes selfMod env base <> Array.concatMap (\(Tuple _ e) -> collectExprTaintNodes selfMod env e) updates
      e@(App appAnn _ _) ->
        let
          isSanitized = case appAnn.typ of
            Just t -> isSanitizerReturnType t
            Nothing -> false
        in
          if isSanitized then []
          else
            let
              { head, args } = unwindApps e
              headBase = (unwindTypeApps head).head
            in
              case headBase of
                Var _ (Qualified mbMod nm) ->
                  case mbMod of
                    Just m | m == [ "Octo" ] && nm == "getHttpContext" -> [ -2 ]
                    Just m -> case Map.lookup (declKeyOf m nm) dm of
                      Just cid ->
                        let
                          calleeSan = case atArr declTypes cid of
                            Just ct -> isSanitizerReturnType ct
                            Nothing -> false
                        in
                          if calleeSan then []
                          else if isStdlibModName m then
                            Array.concatMap (collectExprTaintNodes selfMod env) args
                          else
                            [ encRet cid ]
                      Nothing -> Array.concatMap (collectExprTaintNodes selfMod env) args
                    Nothing ->
                      if Map.member nm env then fromMaybe [] (Map.lookup nm env)
                      else case Map.lookup (declKeyOf selfMod nm) dm of
                        Just cid ->
                          let calleeSan = maybe false isSanitizerReturnType (atArr declTypes cid)
                          in if calleeSan then [] else [ encRet cid ]
                        Nothing -> Array.concatMap (collectExprTaintNodes selfMod env) args
                Constructor _ _ _ _ -> Array.concatMap (collectExprTaintNodes selfMod env) args
                _ -> Array.concatMap (collectExprTaintNodes selfMod env) args
      Case _ scrs alts ->
        let
          scrNodes = Array.concatMap (collectExprTaintNodes selfMod env) scrs
          goAlt (CaseAlternative bs res) =
            let
              bNames = Array.fromFoldable (foldl collectBinderNamesSet Set.empty bs)
              env' = foldl (\m n -> Map.insert n scrNodes m) env bNames
            in case res of
              Right b -> collectExprTaintNodes selfMod env' b
              Left gs -> Array.concatMap (\(Tuple _ b) -> collectExprTaintNodes selfMod env' b) gs
        in Array.concatMap goAlt alts
      Let _ binds body ->
        let
          env' = foldl (\m b -> case b of
            NonRec _ id' e' -> Map.insert id' (collectExprTaintNodes selfMod m e') m
            Rec grp -> foldl (\m2 g -> Map.insert g.ident (collectExprTaintNodes selfMod m2 g.expr) m2) m grp
          ) env binds
        in collectExprTaintNodes selfMod env' body
      Abs _ _ body -> collectExprTaintNodes selfMod env body
      Constructor _ _ _ _ -> []

    walkTaintBody :: ModuleName -> Int -> Map String (Array Int) -> Expr -> ST.ST _ Unit
    walkTaintBody selfMod callerId env = case _ of
      e@(App appAnn f x) -> do
        let { head, args } = unwindApps e
        let headBase = (unwindTypeApps head).head
        case headBase of
          Var _ (Qualified mbMod nm) -> do
            let tMod = fromMaybe selfMod mbMod
            -- Check callAndForgetFor All / Channel.push ... All broadcast taint (pre- and post-split).
            when (tMod == [ "Octo" ] && (nm == "callAndForgetFor" || nm == "push" || nm == "invokeBrowserPush" || nm == "invokeChannelPush")) do
              when (Array.any isAudienceAllExpr args) do
                let allNodes = Array.concatMap (collectExprTaintNodes selfMod env) args
                ST.for 0 (Array.length allNodes) \ni -> do
                  let nd = atArr allNodes ni
                  if nd == -2 then do
                    prev <- STRef.read directTaintFindingsRef
                    void (STRef.write (Array.snoc prev
                      { code: "OctoPublicBroadcastTaint"
                      , severity: LintWarning
                      , site: formatSpanSite appAnn.sourceSpan
                      , decl: atArr declKeys callerId
                      , message: "untrusted HttpContext data flows into global Audience.All broadcast in '" <> atArr declKeys callerId <> "'"
                      }) directTaintFindingsRef)
                  else when (nd >= 0) do
                    void (STArray.push nd broadcastTaintSrcBuf)
            -- Record interprocedural argument -> callee param edges & sink hits.
            case Map.lookup (declKeyOf tMod nm) dm of
              Just calleeId -> do
                let isSink = atArr declIsSink calleeId
                ST.for 0 (Array.length args) \ai -> do
                  let argExpr = atArr args ai
                  let argNodes = collectExprTaintNodes selfMod env argExpr
                  let dstNode = encParam calleeId ai
                  ST.for 0 (Array.length argNodes) \ni -> do
                    let srcNode = atArr argNodes ni
                    if srcNode == -2 then do
                      if isSink then do
                        prev <- STRef.read directTaintFindingsRef
                        void (STRef.write (Array.snoc prev
                          { code: "OctoUntrustedFlow"
                          , severity: LintWarning
                          , site: formatSpanSite appAnn.sourceSpan
                          , decl: atArr declKeys callerId
                          , message: "untrusted HttpContext input reaches sensitive FFI sink '" <> atArr declKeys calleeId <> "' without validation"
                          }) directTaintFindingsRef)
                      else void (STArray.push dstNode taintSeedBuf)
                    else when (srcNode >= 0) do
                      _ <- STArray.push srcNode taintEdge0
                      _ <- STArray.push dstNode taintEdge1
                      when isSink do
                        _ <- STArray.push srcNode sinkHitSrc0
                        void (STArray.push calleeId sinkHitDecl1)
              Nothing -> pure unit
          _ -> pure unit
        walkTaintBody selfMod callerId env f
        walkTaintBody selfMod callerId env x
      Abs _ p body -> walkTaintBody selfMod callerId (Map.delete p env) body
      TypeApp _ e _ -> walkTaintBody selfMod callerId env e
      Accessor _ _ e -> walkTaintBody selfMod callerId env e
      Literal _ lit -> case lit of
        ArrayLiteral xs -> ST.for 0 (Array.length xs) \i -> walkTaintBody selfMod callerId env (atArr xs i)
        ObjectLiteral fs -> ST.for 0 (Array.length fs) \i -> let Tuple _ e = atArr fs i in walkTaintBody selfMod callerId env e
        _ -> pure unit
      ObjectUpdate _ base _ updates -> do
        walkTaintBody selfMod callerId env base
        ST.for 0 (Array.length updates) \i -> let Tuple _ e = atArr updates i in walkTaintBody selfMod callerId env e
      Case _ scrs alts -> do
        ST.for 0 (Array.length scrs) \i -> walkTaintBody selfMod callerId env (atArr scrs i)
        let scrNodes = Array.concatMap (collectExprTaintNodes selfMod env) scrs
        ST.for 0 (Array.length alts) \i -> do
          let CaseAlternative bs res = atArr alts i
          let bNames = Array.fromFoldable (foldl collectBinderNamesSet Set.empty bs)
          let env' = foldl (\m n -> Map.insert n scrNodes m) env bNames
          case res of
            Right b -> walkTaintBody selfMod callerId env' b
            Left gs -> ST.for 0 (Array.length gs) \gi -> let Tuple g b = atArr gs gi in walkTaintBody selfMod callerId env' g *> walkTaintBody selfMod callerId env' b
      Let _ binds body -> do
        eRef <- STRef.new env
        ST.for 0 (Array.length binds) \bi -> do
          ec <- STRef.read eRef
          case atArr binds bi of
            NonRec _ id' e' -> do
              walkTaintBody selfMod callerId ec e'
              let ns = collectExprTaintNodes selfMod ec e'
              void (STRef.write (Map.insert id' ns ec) eRef)
            Rec grp -> do
              ST.for 0 (Array.length grp) \gi -> walkTaintBody selfMod callerId ec (atArr grp gi).expr
        ef <- STRef.read eRef
        walkTaintBody selfMod callerId ef body
      _ -> pure unit

  ST.for 0 (Array.length mods) \mi -> do
    let m = atArr mods mi
    when (not (isStdlibModName m.moduleName)) do
      let decls = flattenBinds m.decls
      ST.for 0 (Array.length decls) \di -> do
        let d = atArr decls di
        case Map.lookup (declKeyOf m.moduleName d.ident) dm of
          Nothing -> pure unit
          Just cid -> do
            let { params, body } = peelLamParams d.expr
            let env0 = foldl (\acc (Tuple idx p) -> Map.insert p [ encParam cid idx ] acc) Map.empty (Array.mapWithIndex Tuple params)
            walkTaintBody m.moduleName cid env0 body
            -- Record param/callee -> return flow unless return type is a validation boundary.
            let sanRet = maybe false isSanitizerReturnType (atArr declTypes cid)
            when (not sanRet) do
              let retNodes = collectExprTaintNodes m.moduleName env0 body
              ST.for 0 (Array.length retNodes) \ni -> do
                let sn = atArr retNodes ni
                if sn == -2 then void (STArray.push (encRet cid) taintSeedBuf)
                else when (sn >= 0) do
                  _ <- STArray.push sn taintEdge0
                  void (STArray.push (encRet cid) taintEdge1)

  -- Seed taint from every public `Browser -> @Server` endpoint's raw untrusted captures!
  ST.for 0 (Array.length endpoints) \ei -> do
    let ep = atArr endpoints ei
    when ep.isPublic do
      let
        pubEnv = foldl (\acc cap ->
          if isRawUntrustedType cap.ty then Map.insert cap.paramName [ -3 ] acc
          else acc
        ) Map.empty ep.captures
      let
        walkPub :: Map String (Array Int) -> Expr -> ST.ST _ Unit
        walkPub env = case _ of
          e@(App appAnn f x) -> do
            let { head, args } = unwindApps e
            let headBase = (unwindTypeApps head).head
            case headBase of
              Var _ (Qualified mbMod nm) -> do
                when (mbMod == Just [ "Octo" ] && (nm == "callAndForgetFor" || nm == "push" || nm == "invokeBrowserPush" || nm == "invokeChannelPush") && Array.any isAudienceAllExpr args) do
                  let allNs = Array.concatMap (collectExprTaintNodes [] env) args
                  when (Array.elem (-3) allNs) do
                    addFinding
                      { code: "OctoPublicBroadcastTaint"
                      , severity: LintWarning
                      , site: ep.site
                      , decl: ep.name
                      , message: "untrusted Browser capture in public endpoint '" <> ep.name <> "' flows directly into global Audience.All broadcast"
                      }
                case mbMod of
                  Just m -> case Map.lookup (declKeyOf m nm) dm of
                    Just calleeId -> do
                      let isSink = atArr declIsSink calleeId
                      ST.for 0 (Array.length args) \ai -> do
                        let ns = collectExprTaintNodes [] env (atArr args ai)
                        when (Array.elem (-3) ns) do
                          if isSink then
                            addFinding
                              { code: "OctoUntrustedFlow"
                              , severity: LintWarning
                              , site: ep.site
                              , decl: ep.name
                              , message: "untrusted Browser input in public endpoint '" <> ep.name <> "' reaches sensitive FFI sink '" <> atArr declKeys calleeId <> "' without validation"
                              }
                          else void (STArray.push (encParam calleeId ai) taintSeedBuf)
                    Nothing -> pure unit
                  Nothing -> pure unit
              _ -> pure unit
            walkPub env f
            walkPub env x
          Abs _ p b -> walkPub (Map.delete p env) b
          TypeApp _ inner _ -> walkPub env inner
          Accessor _ _ inner -> walkPub env inner
          Literal _ lit -> case lit of
            ArrayLiteral xs -> ST.for 0 (Array.length xs) \i -> walkPub env (atArr xs i)
            ObjectLiteral fs -> ST.for 0 (Array.length fs) \i -> let Tuple _ e = atArr fs i in walkPub env e
            _ -> pure unit
          ObjectUpdate _ base _ updates -> do
            walkPub env base
            ST.for 0 (Array.length updates) \i -> let Tuple _ e = atArr updates i in walkPub env e
          Case _ scrs alts -> do
            ST.for 0 (Array.length scrs) \i -> walkPub env (atArr scrs i)
            let scrNs = Array.concatMap (collectExprTaintNodes [] env) scrs
            ST.for 0 (Array.length alts) \i -> do
              let CaseAlternative bs res = atArr alts i
              let env' = foldl (\m n -> Map.insert n scrNs m) env (Array.fromFoldable (foldl collectBinderNamesSet Set.empty bs))
              case res of
                Right b -> walkPub env' b
                Left gs -> ST.for 0 (Array.length gs) \gi -> let Tuple g b = atArr gs gi in walkPub env' g *> walkPub env' b
          Let _ binds body -> do
            eRef <- STRef.new env
            ST.for 0 (Array.length binds) \bi -> do
              ec <- STRef.read eRef
              case atArr binds bi of
                NonRec _ id' e' -> do
                  walkPub ec e'
                  let ns = collectExprTaintNodes [] ec e'
                  void (STRef.write (Map.insert id' ns ec) eRef)
                Rec grp -> ST.for 0 (Array.length grp) \gi -> walkPub ec (atArr grp gi).expr
            ef <- STRef.read eRef
            walkPub ef body
          _ -> pure unit
      walkPub pubEnv ep.body

  -- Solve interprocedural taint propagation in `Purlog.Iteration`!
  rTaintSeed <- rel1FromST taintSeedBuf
  rTaintEdges <- rel2FromST taintEdge0 taintEdge1
  vTaint <- newVar1
  insert1 rTaintSeed vTaint
  runTaint <- STRef.new true
  ST.while (STRef.read runTaint) do
    ch <- advance1 vTaint
    if not ch then void (STRef.write false runTaint)
    else fromJoin1_2StaticTo1 vTaint rTaintEdges 1 vTaint
  taintRel <- complete1 vTaint
  let taintedNodes = Set.fromFoldable (rel1Rows taintRel)

  -- Emit direct HttpContext taint findings.
  directF <- STRef.read directTaintFindingsRef
  ST.for 0 (Array.length directF) \i -> addFinding (atArr directF i)

  -- Emit interprocedural sink findings (tainted node reaching sensitive FFI sink).
  sinkSrcArr <- STArray.unsafeFreeze sinkHitSrc0
  sinkDeclArr <- STArray.unsafeFreeze sinkHitDecl1
  ST.for 0 (Array.length sinkSrcArr) \i -> do
    let sn = atArr sinkSrcArr i
    let sk = atArr sinkDeclArr i
    when (Set.member sn taintedNodes) do
      let callerId = sn / 32
      let callerName = if callerId >= 0 && callerId < Array.length declKeys then atArr declKeys callerId else "<unknown>"
      let callerSite = if callerId >= 0 && callerId < Array.length declSpans then formatSpanSite (atArr declSpans callerId) else "<unknown>"
      addFinding
        { code: "OctoUntrustedFlow"
        , severity: LintWarning
        , site: callerSite
        , decl: callerName
        , message: "interprocedural untrusted Browser input flows through '" <> callerName <> "' into sensitive FFI sink '" <> atArr declKeys sk <> "' without validation"
        }

  -- Emit interprocedural Audience.All broadcast findings.
  bcSrcArr <- STArray.unsafeFreeze broadcastTaintSrcBuf
  ST.for 0 (Array.length bcSrcArr) \i -> do
    let sn = atArr bcSrcArr i
    when (Set.member sn taintedNodes) do
      let callerId = sn / 32
      let callerName = if callerId >= 0 && callerId < Array.length declKeys then atArr declKeys callerId else "<unknown>"
      let callerSite = if callerId >= 0 && callerId < Array.length declSpans then formatSpanSite (atArr declSpans callerId) else "<unknown>"
      addFinding
        { code: "OctoPublicBroadcastTaint"
        , severity: LintWarning
        , site: callerSite
        , decl: callerName
        , message: "interprocedural untrusted Browser input flows through '" <> callerName <> "' into global Audience.All broadcast"
        }

  -- 3. Check `@Browser` slice for server-only / secret FFI modules.
  ST.for 0 (Array.length slices) \si -> do
    let sl = atArr slices si
    when (sl.target == TargetBrowser) do
      ST.for 0 (Array.length sl.modules) \mi -> do
        let m = atArr sl.modules mi
        when (not (Array.null m.foreigns) && isServerSecretFfiMod m.moduleName) do
          addFinding
            { code: "OctoBrowserLeak"
            , severity: LintWarning
            , site: formatSpanSite m.sourceSpan
            , decl: modDot m.moduleName
            , message: "server-only FFI module '" <> modDot m.moduleName <> "' is reachable inside the @Browser slice; move its call behind Octo.call @Server"
            }

  findings <- STRef.read findingsRef
  let warnCnt = Array.length (Array.filter (\f -> f.severity == LintWarning) findings)
  let infoCnt = Array.length (Array.filter (\f -> f.severity == LintInfo) findings)
  pure { findings, warningCount: warnCnt, infoCount: infoCnt }

formatLintReport :: LintReport -> String
formatLintReport rep =
  if Array.null rep.findings then
    "octopurs lint (powered by purlog): 0 warnings, 0 info findings (clean!)"
  else
    let
      header =
        [ "octopurs lint (powered by purlog): " <> show rep.warningCount <> " warning(s), " <> show rep.infoCount <> " info" ]
      lines = map (\f ->
        "  [" <> severityLabel f.severity <> "] [" <> f.code <> "] " <> f.site <> ": " <> f.message
      ) rep.findings
    in
      intercalate "\n" (header <> lines)

formatLintJson :: LintReport -> String
formatLintJson rep =
  let
    esc s = "\"" <> FastToJson.escapeJsonString s <> "\""
    encF f =
      "    { \"code\": " <> esc f.code
        <> ", \"severity\": " <> esc (severityLabel f.severity)
        <> ", \"site\": " <> esc f.site
        <> ", \"decl\": " <> esc f.decl
        <> ", \"message\": " <> esc f.message
        <> " }"
  in
    "{\n"
      <> "  \"warningCount\": " <> show rep.warningCount <> ",\n"
      <> "  \"infoCount\": " <> show rep.infoCount <> ",\n"
      <> "  \"findings\": [\n" <> intercalate ",\n" (map encF rep.findings) <> "\n  ]\n"
      <> "}"

lintHintsForInspect :: LintReport -> Array String
lintHintsForInspect rep =
  map (\f -> "[" <> f.code <> "] " <> f.site <> ": " <> f.message) rep.findings
