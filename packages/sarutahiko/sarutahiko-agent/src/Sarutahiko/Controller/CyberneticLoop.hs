{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Sarutahiko.Controller.CyberneticLoop
-- Description : Coalgebraic Cybernetic Controller, 3-Tier Router, Bisimulation Replay & Oracle Harness
--
-- Implements Chapter 5 of @GARGAMELLE_THEORY_TEXTBOOK.md@:
--   * Coalgebra $S y^S \to p$ over @TacticFrame@ (@CyberState@, @pureCyberCoalgebra@).
--   * 3-Tier cybernetic routing (@RouteTier0Local@, @RouteTier2Utai@, @RouteEnvBroken@,
--     @RouteTier1Escalate@) with @DriverPosition@ stall fingerprinting.
--   * Deterministic trace replay bisimulation check (@replayTraceBisimulation@).
--   * Zero-LLM Omniscient-Oracle Geodesic Diameter harness (@runOracleBenchmark@).
module Sarutahiko.Controller.CyberneticLoop
  ( -- * 1. Configuration & Routing Types
    CyberConfig (..)
  , defaultCyberConfig
  , RoutingTier (..)
  , TraceEntry (..)
  , CyberState (..)
  , initCyberState
    -- * 2. 3-Tier Router & Stall Fingerprinting
  , positionFingerprint
  , classifyRoutingTier
    -- * 3. Coalgebraic Step & Bounded Driver Loop
  , stepCyberLoop
  , pureCyberCoalgebra
  , CyberLoopResult (..)
  , TacticPolicy
  , runCyberneticLoop
    -- * 4. Bisimulation Replay & Omniscient-Oracle Geodesic Harness
  , replayTraceBisimulation
  , OracleBenchmarkReport (..)
  , runOracleBenchmark
  ) where

import Control.Monad.IO.Class (MonadIO)
import Data.List.NonEmpty (NonEmpty (..))
import qualified Data.List.NonEmpty as NE
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Generics (Generic)

import Gargamelle.Category.Equipment
  ( Pomoid (..)
  , WitnessGrade (..)
  )
import Gargamelle.Category.Poly
  ( Coalgebra (..)
  , DependentLens (..)
  , LensError
  )
import Gargamelle.Core.Institution.Grothendieck
  ( GrothendieckEdge (..)
  , GrothendieckSheaf (..)
  , GrothendieckVertex (..)
  , HeterogeneousObstruction (..)
  , InstitutionId (..)
  , checkGrothendieckSheaf
  , coTarget
  )
import Gargamelle.FOL.LiquidHyperdoctrine (LiquidSubHyperdoctrine)
import Gargamelle.Sheaf.LatticeCohomology
  ( H1QualifierConflict (..)
  )
import Sarutahiko.Controller.TacticFrame
  ( DriverPosition (..)
  , TacticAction (..)
  , TacticStepResult (..)
  , TacticTag
  , executeTacticStep
  , observeDriverPosition
  , renderMcpToolManifest
  , tacticFrameLens
  , tacticTagOf
  )
import Sarutahiko.Controller.TheoryDriver
  ( CommandRejection
  , DeductiveSynthesisOutcome (..)
  , TheoryCommand
  , TheoryState (..)
  , VertexObstruction (..)
  )

--------------------------------------------------------------------------------
-- 1. Configuration, Trace & State
--------------------------------------------------------------------------------

data CyberConfig = CyberConfig
  { ccMaxTurns        :: Int
  , ccMaxStallRepeats :: Int
  , ccPreflightEnvOk  :: Bool
  , ccPreflightError  :: Maybe Text
  } deriving stock (Eq, Show, Generic)

defaultCyberConfig :: CyberConfig
defaultCyberConfig = CyberConfig
  { ccMaxTurns        = 16
  , ccMaxStallRepeats = 2
  , ccPreflightEnvOk  = True
  , ccPreflightError  = Nothing
  }

data RoutingTier
  = RouteTier0Local Text
  | RouteTier2Utai Text Text
  | RouteEnvBroken Text
  | RouteTier1Escalate Text
  deriving stock (Eq, Show, Generic)

data TraceEntry = TraceEntry
  { teTurn           :: Int
  , tePositionBefore :: DriverPosition
  , teActionTag      :: TacticTag
  , tePositionAfter  :: DriverPosition
  , teGrade          :: WitnessGrade
  } deriving stock (Eq, Show, Generic)

data CyberState = CyberState
  { csTheory             :: TheoryState
  , csLastOutcome        :: Maybe DeductiveSynthesisOutcome
  , csGrade              :: WitnessGrade
  , csTurnCount          :: Int
  , csLastPosFingerprint :: Maybe Text
  , csStallCount         :: Int
  , csTrace              :: [TraceEntry]
  , csActions            :: [TacticAction]
  } deriving stock (Generic)

computeHonestGrade :: TheoryState -> WitnessGrade
computeHonestGrade st =
  let gs = tsGrothendieckSheaf st
      hasEmpirical =
        any ((== InstEmpiricalContract) . gvInst) (Map.elems (gsVertices gs))
          || any ((== InstEmpiricalContract) . coTarget . geComorphism) (Map.elems (gsEdges gs))
      grothGrade = case checkGrothendieckSheaf gs of
        Left obs -> foldl' qMul SmtValidated (fmap hoGrade obs)
        Right gr -> gr
      cap = if hasEmpirical then AdroitEmpirical else SmtValidated
  in min cap grothGrade

initCyberState :: TheoryState -> Maybe DeductiveSynthesisOutcome -> CyberState
initCyberState st mOut = CyberState
  { csTheory             = st
  , csLastOutcome        = mOut
  , csGrade              = computeHonestGrade st
  , csTurnCount          = 0
  , csLastPosFingerprint = Nothing
  , csStallCount         = 0
  , csTrace              = []
  , csActions            = []
  }

--------------------------------------------------------------------------------
-- 2. 3-Tier Router & Stall Detector
--------------------------------------------------------------------------------

-- | Concise deterministic fingerprint of a @DriverPosition@ for stall detection.
positionFingerprint :: DriverPosition -> Text
positionFingerprint = \case
  PosReady vc ec ->
    "ready:" <> T.pack (show vc) <> ":" <> T.pack (show ec)
  PosH1Conflict cs ->
    "h1:" <> T.intercalate "," (map conflictEdgeId (NE.toList cs))
  PosHeterogeneousH1 obs ->
    "het_h1:" <> T.intercalate "," (map hoEdgeId (NE.toList obs))
  PosSynthesisBlocked obs ->
    "blocked:" <> T.intercalate "," (map voVertexId (NE.toList obs))
  PosCommandRejected rejs ->
    "rejected:" <> T.pack (show (NE.length rejs))

-- | Classify the current observable position and budget into a routing tier.
classifyRoutingTier :: CyberConfig -> CyberState -> RoutingTier
classifyRoutingTier cfg st
  | not (ccPreflightEnvOk cfg) =
      RouteEnvBroken (fromMaybe "Preflight environment failed" (ccPreflightError cfg))
  | csTurnCount st >= ccMaxTurns cfg =
      RouteTier1Escalate "Turn budget exhausted"
  | csStallCount st >= ccMaxStallRepeats cfg =
      RouteTier1Escalate "Stall detected: repeated identical obstruction"
  | otherwise =
      case pos of
        PosReady{} ->
          RouteTier0Local "Ready for deterministic synthesis"
        PosH1Conflict _ ->
          RouteTier2Utai (positionFingerprint pos) (renderMcpToolManifest pos)
        PosHeterogeneousH1 _ ->
          RouteTier2Utai (positionFingerprint pos) (renderMcpToolManifest pos)
        PosSynthesisBlocked _ ->
          RouteTier2Utai (positionFingerprint pos) (renderMcpToolManifest pos)
        PosCommandRejected _ ->
          RouteTier2Utai (positionFingerprint pos) (renderMcpToolManifest pos)
  where
    pos = observeDriverPosition (csTheory st) (csLastOutcome st)

--------------------------------------------------------------------------------
-- 3. Coalgebraic Step & Bounded Driver Loop
--------------------------------------------------------------------------------

isSensorAction :: TacticAction -> Bool
isSensorAction = \case
  TacInspectStalk _      -> True
  TacInspectCSet _       -> True
  TacInspectObstructions -> True
  _                      -> False

nextOutcomeAfterAction
  :: Maybe DeductiveSynthesisOutcome
  -> TacticAction
  -> TacticStepResult
  -> Maybe DeductiveSynthesisOutcome
nextOutcomeAfterAction prevOut act sr
  | isSensorAction act = prevOut
  | otherwise = case tsrPosition sr of
      PosCommandRejected rejs -> Just (CommandRejected rejs)
      _ -> case checkGrothendieckSheaf (tsGrothendieckSheaf (tsrState sr)) of
        Left hetObs -> Just (HeterogeneousH1 hetObs)
        Right _ -> case (prevOut, act) of
          -- A TermSketch proposal without adequate saturation fuel keeps SynthesisBlocked
          -- active so the controller follows up with TacIncreaseFuel.
          (Just (SynthesisBlocked obs), TacProposeTermSketch _ _)
            | tsSaturationFuel (tsrState sr) < 3 -> Just (SynthesisBlocked obs)
          _ -> Nothing

advanceCyberState
  :: DriverPosition
  -> TacticAction
  -> TheoryState
  -> Maybe DeductiveSynthesisOutcome
  -> CyberState
  -> CyberState
advanceCyberState posBefore act st' mOut' st =
  let posAfter = observeDriverPosition st' mOut'
      fpBefore = positionFingerprint posBefore
      fpAfter  = positionFingerprint posAfter
      grade'   = computeHonestGrade st'
      turn'    = csTurnCount st + 1
      (lastFp', stall') = case posAfter of
        PosReady{} -> (Nothing, 0)
        _ ->
          let repeated = fpAfter == fpBefore || Just fpAfter == csLastPosFingerprint st
              sc = if repeated then csStallCount st + 1 else 0
          in (Just fpAfter, sc)
      entry = TraceEntry
        { teTurn           = turn'
        , tePositionBefore = posBefore
        , teActionTag      = tacticTagOf act
        , tePositionAfter  = posAfter
        , teGrade          = grade'
        }
  in CyberState
       { csTheory             = st'
       , csLastOutcome        = mOut'
       , csGrade              = grade'
       , csTurnCount          = turn'
       , csLastPosFingerprint = lastFp'
       , csStallCount         = stall'
       , csTrace              = csTrace st ++ [entry]
       , csActions            = csActions st ++ [act]
       }

-- | Execute one coalgebraic transition in @CyberState@.
stepCyberLoop
  :: (MonadIO m, LiquidSubHyperdoctrine h)
  => h
  -> CyberState
  -> TacticAction
  -> m (Either LensError CyberState)
stepCyberLoop proxy st act = do
  let posBefore = observeDriverPosition (csTheory st) (csLastOutcome st)
  stepRes <- executeTacticStep proxy (csTheory st) (csLastOutcome st) act
  pure $ fmap
    (\sr ->
      let mOut' = nextOutcomeAfterAction (csLastOutcome st) act sr
      in advanceCyberState posBefore act (tsrState sr) mOut' st)
    stepRes

-- | Pure @Gargamelle.Category.Poly.Coalgebra@ instance for algebraic law & @stepCoalgebra@ tests.
pureCyberCoalgebra
  :: (TheoryState -> [TheoryCommand] -> Either (NonEmpty CommandRejection) TheoryState)
  -> Coalgebra CyberState DriverPosition TacticAction
pureCyberCoalgebra applyPure = Coalgebra
  { coReadout = \st -> observeDriverPosition (csTheory st) (csLastOutcome st)
  , coUpdate  = \st act -> do
      let posBefore = observeDriverPosition (csTheory st) (csLastOutcome st)
      cmds <- dlBackward tacticFrameLens (csTheory st, csLastOutcome st) act
      if null cmds
        then pure (advanceCyberState posBefore act (csTheory st) (csLastOutcome st) st)
        else case applyPure (csTheory st) cmds of
          Left rejs ->
            pure (advanceCyberState posBefore act (csTheory st) (Just (CommandRejected rejs)) st)
          Right st' ->
            let mOut' = case checkGrothendieckSheaf (tsGrothendieckSheaf st') of
                  Left hetObs -> Just (HeterogeneousH1 hetObs)
                  Right _     -> Nothing
            in pure (advanceCyberState posBefore act st' mOut' st)
  }

data CyberLoopResult
  = CyberSolved CyberState WitnessGrade
  | CyberEscalated RoutingTier CyberState
  | CyberLensFailed LensError CyberState
  deriving stock (Generic)

type TacticPolicy m = DriverPosition -> Text -> m (Maybe TacticAction)

-- | Run the bounded 3-tier cybernetic feedback loop until @RouteTier0Local@
-- (@CyberSolved@), @RouteEnvBroken@ / @RouteTier1Escalate@ (@CyberEscalated@),
-- or policy termination.
runCyberneticLoop
  :: (MonadIO m, LiquidSubHyperdoctrine h)
  => h
  -> CyberConfig
  -> TacticPolicy m
  -> CyberState
  -> m CyberLoopResult
runCyberneticLoop proxy cfg policy st =
  case classifyRoutingTier cfg st of
    RouteTier0Local _ ->
      pure (CyberSolved st (csGrade st))
    tier@(RouteEnvBroken _) ->
      pure (CyberEscalated tier st)
    tier@(RouteTier1Escalate _) ->
      pure (CyberEscalated tier st)
    RouteTier2Utai _ manifest -> do
      let pos = observeDriverPosition (csTheory st) (csLastOutcome st)
      mAct <- policy pos manifest
      case mAct of
        Nothing ->
          pure (CyberEscalated (RouteTier1Escalate "Policy returned Nothing") st)
        Just act -> do
          res <- stepCyberLoop proxy st act
          case res of
            Left err  -> pure (CyberLensFailed err st)
            Right st' -> runCyberneticLoop proxy cfg policy st'

--------------------------------------------------------------------------------
-- 4. Bisimulation Replay & Omniscient-Oracle Geodesic Harness
--------------------------------------------------------------------------------

-- | Replay a recorded @[TacticAction]@ trace from initial @CyberState@ and verify
-- step-by-step @DriverPosition@ and @WitnessGrade@ bisimulation equality.
replayTraceBisimulation
  :: (MonadIO m, LiquidSubHyperdoctrine h)
  => h
  -> CyberState
  -> [TacticAction]
  -> [TraceEntry]
  -> m Bool
replayTraceBisimulation proxy st0 acts expected = do
  mTrace <- go st0 acts
  pure $ case mTrace of
    Nothing -> False
    Just replayed ->
      length replayed == length expected
        && and (zipWith sameStep replayed expected)
  where
    go st [] = pure (Just (csTrace st))
    go st (a : as) = do
      res <- stepCyberLoop proxy st a
      case res of
        Left _    -> pure Nothing
        Right st' -> go st' as

    sameStep a b =
      teTurn a == teTurn b
        && tePositionBefore a == tePositionBefore b
        && teActionTag a == teActionTag b
        && tePositionAfter a == tePositionAfter b
        && teGrade a == teGrade b

data OracleBenchmarkReport = OracleBenchmarkReport
  { obrName            :: Text
  , obrSolved          :: Bool
  , obrGeodesicTurns   :: Int
  , obrFinalGrade      :: WitnessGrade
  , obrReplayBisimilar :: Bool
  } deriving stock (Eq, Show, Generic)

-- | Execute a deterministic zero-LLM oracle benchmark and verify bisimilar replay.
runOracleBenchmark
  :: (MonadIO m, LiquidSubHyperdoctrine h)
  => h
  -> Text
  -> CyberState
  -> TacticPolicy m
  -> m OracleBenchmarkReport
runOracleBenchmark proxy name st0 policy = do
  res <- runCyberneticLoop proxy defaultCyberConfig policy st0
  case res of
    CyberSolved finalSt gr -> do
      bisim <- replayTraceBisimulation proxy st0 (csActions finalSt) (csTrace finalSt)
      pure OracleBenchmarkReport
        { obrName            = name
        , obrSolved          = True
        , obrGeodesicTurns   = csTurnCount finalSt
        , obrFinalGrade      = gr
        , obrReplayBisimilar = bisim
        }
    CyberEscalated _ finalSt -> do
      bisim <- replayTraceBisimulation proxy st0 (csActions finalSt) (csTrace finalSt)
      pure OracleBenchmarkReport
        { obrName            = name
        , obrSolved          = False
        , obrGeodesicTurns   = csTurnCount finalSt
        , obrFinalGrade      = csGrade finalSt
        , obrReplayBisimilar = bisim
        }
    CyberLensFailed _ finalSt -> do
      bisim <- replayTraceBisimulation proxy st0 (csActions finalSt) (csTrace finalSt)
      pure OracleBenchmarkReport
        { obrName            = name
        , obrSolved          = False
        , obrGeodesicTurns   = csTurnCount finalSt
        , obrFinalGrade      = csGrade finalSt
        , obrReplayBisimilar = bisim
        }
