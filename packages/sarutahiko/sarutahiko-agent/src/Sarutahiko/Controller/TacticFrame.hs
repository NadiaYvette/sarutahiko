{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Sarutahiko.Controller.TacticFrame
-- Description : Overcomplete State-Dependent Tactic Frame via Poly & Dependent Lenses
--
-- Implements Chapter 4 (§4.3) of @GARGAMELLE_THEORY_TEXTBOOK.md@:
--   * @DriverPosition@ (polynomial positions of @TheoryDriver@).
--   * @TermSketch@ with @sketchHoles@ and @elaborateTermSketch@.
--   * @TacticTag@ and @TacticAction@ (overcomplete frame of sensors, macros,
--     and atomic kernel commands).
--   * @tacticFramePoly@ (@PolyInterface DriverPosition TacticAction@) and
--     @tacticFrameLens@ (@DependentLens@ compiling tactics to @[TheoryCommand]@).
--   * @executeTacticStep@ and position-scoped @renderMcpToolManifest@.
module Sarutahiko.Controller.TacticFrame
  ( -- * 1. Driver Positions
    DriverPosition (..)
  , observeDriverPosition
    -- * 2. TermSketch & Hole Elaboration
  , HoleId
  , SketchHole (..)
  , TermSketch (..)
  , sketchHoles
  , elaborateTermSketch
    -- * 3. Overcomplete Tactic Frame & Dependent Lens
  , TacticTag (..)
  , TacticAction (..)
  , tacticTagOf
  , admissibleTacticTags
  , tacticFramePoly
  , tacticFrameLens
    -- * 4. Tactic Execution & Position-Scoped MCP Manifest
  , TacticReadout (..)
  , TacticStepResult (..)
  , executeTacticStep
  , renderMcpToolManifest
  ) where

import Control.Monad.IO.Class (MonadIO)
import Data.List.NonEmpty (NonEmpty (..))
import qualified Data.List.NonEmpty as NE
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Generics (Generic)

import Gargamelle.Category.Poly
  ( DependentLens (..)
  , LensError (..)
  , PolyInterface (..)
  )
import Gargamelle.Core.Institution.Grothendieck
  ( GrothendieckSheaf (..)
  , GrothendieckVertex (..)
  , HeterogeneousObstruction (..)
  )
import Gargamelle.Core.Institution.Liquid
  ( LiquidPred (..)
  , LiquidSort (..)
  , SymName
  , SynTerm (..)
  )
import Gargamelle.FOL.LiquidHyperdoctrine (LiquidSubHyperdoctrine)
import Gargamelle.Logic.Coherent (CoherentSequent (..))
import Gargamelle.Sheaf.LatticeCohomology
  ( H1QualifierConflict (..)
  , LiquidCellularSheaf (..)
  , SheafVertexSpec (..)
  , VertexId
  )
import Sarutahiko.Controller.TheoryDriver
  ( AxiomId
  , CheckpointId
  , CommandRejection (..)
  , DeductiveSynthesisOutcome (..)
  , TheoryCommand (..)
  , TheoryState (..)
  , VertexObstruction (..)
  , applyTheoryCommands
  )

--------------------------------------------------------------------------------
-- 1. Driver Positions
--------------------------------------------------------------------------------

data DriverPosition
  = PosReady Int Int
  | PosH1Conflict (NonEmpty H1QualifierConflict)
  | PosHeterogeneousH1 (NonEmpty HeterogeneousObstruction)
  | PosSynthesisBlocked (NonEmpty VertexObstruction)
  | PosCommandRejected (NonEmpty CommandRejection)
  deriving stock (Eq, Show, Generic)

-- | Forward position projection $\phi_1$.
observeDriverPosition :: TheoryState -> Maybe DeductiveSynthesisOutcome -> DriverPosition
observeDriverPosition st mOutcome = case mOutcome of
  Just (EscalateH1ToLLM obs)     -> PosH1Conflict obs
  Just (HeterogeneousH1 obs)     -> PosHeterogeneousH1 obs
  Just (SynthesisBlocked obs)    -> PosSynthesisBlocked obs
  Just (CommandRejected rejs)    -> PosCommandRejected rejs
  Just (SynthesizedGlobalProgram _) -> readyPos
  Nothing                           -> readyPos
  where
    readyPos = PosReady
      (Map.size (sheafVertices (tsSheaf st)))
      (Map.size (sheafEdges (tsSheaf st)))

--------------------------------------------------------------------------------
-- 2. TermSketch & Hole Elaboration
--------------------------------------------------------------------------------

type HoleId = Text

data SketchHole = SketchHole
  { shId           :: HoleId
  , shExpectedSort :: LiquidSort
  , shObligation   :: LiquidPred
  } deriving stock (Eq, Show, Generic)

data TermSketch
  = SketchConcrete SynTerm
  | SketchHoleNode SketchHole
  | SketchApp SymName [TermSketch]
  | SketchIf LiquidPred TermSketch TermSketch
  deriving stock (Eq, Show, Generic)

sketchHoles :: TermSketch -> [SketchHole]
sketchHoles = \case
  SketchConcrete _  -> []
  SketchHoleNode h  -> [h]
  SketchApp _ args  -> concatMap sketchHoles args
  SketchIf _ t e    -> sketchHoles t ++ sketchHoles e

-- | Elaborate a @TermSketch@ given filled holes, returning @Left (NonEmpty HoleId)@
-- listing every unfilled hole if any are missing.
elaborateTermSketch :: Map HoleId SynTerm -> TermSketch -> Either (NonEmpty HoleId) SynTerm
elaborateTermSketch fills = go
  where
    go (SketchConcrete term) = Right term
    go (SketchHoleNode h) = case Map.lookup (shId h) fills of
      Just t  -> Right t
      Nothing -> Left (shId h :| [])
    go (SketchApp fn args) = do
      terms <- collectAll (map go args)
      Right (TApp (TVar fn) terms)
    go (SketchIf p t e) =
      case (go t, go e) of
        (Right tt, Right ee) -> Right (TIf p tt ee)
        (Left e1,  Left e2)  -> Left (e1 <> e2)
        (Left e1,  Right _)  -> Left e1
        (Right _,  Left e2)  -> Left e2

    collectAll :: [Either (NonEmpty HoleId) a] -> Either (NonEmpty HoleId) [a]
    collectAll xs =
      let errs = [e | Left es <- xs, e <- NE.toList es]
          vals = [v | Right v <- xs]
      in case NE.nonEmpty errs of
           Just ne -> Left ne
           Nothing -> Right vals

--------------------------------------------------------------------------------
-- 3. Overcomplete Tactic Frame & Dependent Lens
--------------------------------------------------------------------------------

data TacticTag
  = TagInspectStalk
  | TagInspectCSet
  | TagInspectObstructions
  | TagKernelCommand
  | TagProposeTermSketch
  | TagStrengthenWithGuard
  | TagResolveH1ByAxiom
  | TagRepairEmpiricalSymbol
  | TagBacktrack
  | TagIncreaseFuel
  deriving stock (Eq, Ord, Show, Enum, Bounded, Generic)

data TacticAction
  = TacInspectStalk VertexId
  | TacInspectCSet VertexId
  | TacInspectObstructions
  | TacKernelCommand TheoryCommand
  | TacProposeTermSketch VertexId TermSketch
  | TacStrengthenWithRollbackGuard CheckpointId VertexId AxiomId LiquidPred
  | TacResolveH1ByAxiom CheckpointId VertexId AxiomId LiquidPred
  | TacRepairEmpiricalSymbol CheckpointId VertexId CoherentSequent
  | TacBacktrack CheckpointId
  | TacIncreaseFuel Int

tacticTagOf :: TacticAction -> TacticTag
tacticTagOf = \case
  TacInspectStalk _                    -> TagInspectStalk
  TacInspectCSet _                     -> TagInspectCSet
  TacInspectObstructions               -> TagInspectObstructions
  TacKernelCommand _                   -> TagKernelCommand
  TacProposeTermSketch _ _             -> TagProposeTermSketch
  TacStrengthenWithRollbackGuard{}     -> TagStrengthenWithGuard
  TacResolveH1ByAxiom{}                -> TagResolveH1ByAxiom
  TacRepairEmpiricalSymbol{}           -> TagRepairEmpiricalSymbol
  TacBacktrack _                       -> TagBacktrack
  TacIncreaseFuel _                    -> TagIncreaseFuel

admissibleTacticTags :: DriverPosition -> [TacticTag]
admissibleTacticTags = \case
  PosReady{} ->
    [ TagInspectStalk, TagInspectCSet, TagKernelCommand
    , TagProposeTermSketch, TagStrengthenWithGuard, TagIncreaseFuel, TagBacktrack
    ]
  PosH1Conflict _ ->
    [ TagInspectObstructions, TagInspectStalk, TagResolveH1ByAxiom
    , TagStrengthenWithGuard, TagBacktrack, TagKernelCommand
    ]
  PosHeterogeneousH1 _ ->
    [ TagInspectObstructions, TagInspectCSet, TagRepairEmpiricalSymbol
    , TagBacktrack, TagKernelCommand
    ]
  PosSynthesisBlocked _ ->
    [ TagInspectObstructions, TagInspectStalk, TagProposeTermSketch
    , TagStrengthenWithGuard, TagIncreaseFuel, TagBacktrack, TagKernelCommand
    ]
  PosCommandRejected _ ->
    [ TagInspectObstructions, TagInspectStalk, TagBacktrack, TagKernelCommand ]

tacticFramePoly :: PolyInterface DriverPosition TacticAction
tacticFramePoly = PolyInterface
  { piName       = "TheoryDriverTacticFrame"
  , piDirections = const []
  , piAdmissible = \pos act -> tacticTagOf act `elem` admissibleTacticTags pos
  }

tacticFrameLens
  :: DependentLens
       (TheoryState, Maybe DeductiveSynthesisOutcome)
       [TheoryCommand]
       DriverPosition
       TacticAction
tacticFrameLens = DependentLens
  { dlName     = "TacticFrameLens"
  , dlForward  = uncurry observeDriverPosition
  , dlBackward = \(st, mOut) act ->
      let pos = observeDriverPosition st mOut
      in if not (piAdmissible tacticFramePoly pos act)
           then Left (InadmissibleDirection ("Tactic " <> T.pack (show (tacticTagOf act)) <> " inadmissible at " <> positionLabel pos))
           else compileAction act
  }
  where
    compileAction :: TacticAction -> Either LensError [TheoryCommand]
    compileAction = \case
      TacInspectStalk _      -> Right []
      TacInspectCSet _       -> Right []
      TacInspectObstructions -> Right []
      TacKernelCommand cmd   -> Right [cmd]
      TacProposeTermSketch vid sk ->
        let holes = sketchHoles sk
        in Right [AddQualifier vid (shObligation h) | h <- holes]
      TacStrengthenWithRollbackGuard cp vid axId p ->
        Right [SaveCheckpoint cp, StrengthenStalkAxiom vid axId p]
      TacResolveH1ByAxiom cp vid axId p ->
        Right [SaveCheckpoint cp, StrengthenStalkAxiom vid axId p]
      TacRepairEmpiricalSymbol cp vid sq ->
        Right [SaveCheckpoint cp, AssertEmpiricalSentence vid sq]
      TacBacktrack cp ->
        Right [RollbackToCheckpoint cp]
      TacIncreaseFuel n ->
        Right [SetSaturationFuel n]

--------------------------------------------------------------------------------
-- 4. Tactic Execution & Position-Scoped MCP Manifest
--------------------------------------------------------------------------------

data TacticReadout
  = ReadoutStalk (Maybe SheafVertexSpec)
  | ReadoutCSet (Maybe GrothendieckVertex)
  | ReadoutObstructions DriverPosition
  | ReadoutCompiled Int
  deriving stock (Show, Generic)

data TacticStepResult = TacticStepResult
  { tsrState    :: TheoryState
  , tsrPosition :: DriverPosition
  , tsrReadout  :: TacticReadout
  } deriving stock (Generic)

executeTacticStep
  :: (MonadIO m, LiquidSubHyperdoctrine h)
  => h
  -> TheoryState
  -> Maybe DeductiveSynthesisOutcome
  -> TacticAction
  -> m (Either LensError TacticStepResult)
executeTacticStep proxy st mOut act =
  case dlBackward tacticFrameLens (st, mOut) act of
    Left err -> pure (Left err)
    Right cmds -> do
      let readout0 = case act of
            TacInspectStalk vid    -> ReadoutStalk (Map.lookup vid (sheafVertices (tsSheaf st)))
            TacInspectCSet vid     -> ReadoutCSet (Map.lookup vid (gsVertices (tsGrothendieckSheaf st)))
            TacInspectObstructions -> ReadoutObstructions (observeDriverPosition st mOut)
            _                      -> ReadoutCompiled (length cmds)
      if null cmds
        then pure $ Right TacticStepResult
          { tsrState    = st
          , tsrPosition = observeDriverPosition st mOut
          , tsrReadout  = readout0
          }
        else do
          res <- applyTheoryCommands proxy st cmds
          case res of
            Left rejs ->
              let pos' = PosCommandRejected rejs
              in pure $ Right TacticStepResult
                { tsrState    = st
                , tsrPosition = pos'
                , tsrReadout  = ReadoutObstructions pos'
                }
            Right st' ->
              pure $ Right TacticStepResult
                { tsrState    = st'
                , tsrPosition = observeDriverPosition st' Nothing
                , tsrReadout  = readout0
                }

positionLabel :: DriverPosition -> Text
positionLabel = \case
  PosReady{}             -> "PosReady"
  PosH1Conflict _        -> "PosH1Conflict"
  PosHeterogeneousH1 _   -> "PosHeterogeneousH1"
  PosSynthesisBlocked _  -> "PosSynthesisBlocked"
  PosCommandRejected _   -> "PosCommandRejected"

-- | Render a compact, valid JSON MCP tool manifest containing ONLY the tools
-- admissible at @pos@.
renderMcpToolManifest :: DriverPosition -> Text
renderMcpToolManifest pos =
  "{\"position\":\"" <> positionLabel pos <> "\",\"tools\":["
    <> T.intercalate "," (map renderTool (admissibleTacticTags pos))
    <> "]}"
  where
    renderTool tag =
      let (tName, tDesc) = toolMeta tag
      in "{\"name\":\"" <> tName <> "\",\"description\":\"" <> tDesc
           <> "\",\"inputSchema\":{\"type\":\"object\"}}"

    toolMeta = \case
      TagInspectStalk          -> ("inspect_stalk", "Inspect local sheaf vertex stalk and axioms")
      TagInspectCSet           -> ("inspect_cset", "Inspect Grothendieck empirical C-set vertex")
      TagInspectObstructions   -> ("inspect_obstructions", "Inspect active H1 or synthesis obstructions")
      TagKernelCommand         -> ("kernel_command", "Execute an atomic TheoryCommand")
      TagProposeTermSketch     -> ("propose_term_sketch", "Propose a partial TermSketch with typed holes")
      TagStrengthenWithGuard   -> ("strengthen_with_guard", "Save checkpoint and strengthen stalk axiom")
      TagResolveH1ByAxiom      -> ("resolve_h1_by_axiom", "Resolve sheaf H1 conflict with guarded axiom")
      TagRepairEmpiricalSymbol -> ("repair_empirical_symbol", "Assert empirical CoherentSequent repair")
      TagBacktrack             -> ("backtrack", "Rollback TheoryState to a saved checkpoint")
      TagIncreaseFuel          -> ("increase_fuel", "Increase e-graph saturation fuel")
