{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Sarutahiko.Controller.TheoryDriver
  ( -- * 1. Bidirectional Liquid Profunctor & Proarrow Equipment
    LiquidSymbolicStep (..)
  , narrowProfunctorPipeline
  , stepToPolyContract
  , narrowProfunctorEquipment

    -- * 2. Coherent Theory State & Lexical Guards
  , AxiomId
  , CheckpointId
  , InvalidSymName (..)
  , mkValidSymName
  , TheorySnapshot (..)
  , TheoryState (..)
  , initTheoryState

    -- * 3. LLM Theory-Level Command Language & Restriction Category
  , TheoryCommand (..)
  , CommandRejection (..)
  , VertexObstruction (..)
  , DeductiveSynthesisOutcome (..)
  , restrictCommand
  , applyTheoryCommand
  , applyTheoryCommands
  , executeTheoryCommandsAndSynthesize
  , synthesizeVertexWithAutoMeasure
  ) where

import Control.Monad.IO.Class (MonadIO, liftIO)
import qualified Data.IntMap.Strict as IntMap
import Data.List.NonEmpty (NonEmpty (..))
import qualified Data.List.NonEmpty as NE
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified Data.Sequence as Seq
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Generics (Generic)

import Gargamelle.Category.Equipment
  ( ExitBranch (..)
  , PolyContract (..)
  , PortMode (..)
  , PortSpec (..)
  , QSpanWitness (..)
  , ResourceDiscipline (..)
  , VertMorph (..)
  , VirtualSquare (..)
  , WitnessGrade (..)
  , restrictContract
  , vId
  )
import Gargamelle.Core.Institution.Grothendieck
  ( GrothendieckEdge (..)
  , GrothendieckSheaf (..)
  , GrothendieckVertex (..)
  , HeterogeneousObstruction (..)
  , SomeSen (..)
  , checkGrothendieckSheaf
  , emptyGrothendieckSheaf
  )
import Gargamelle.Core.Institution.Liquid
  ( LiquidModel (..)
  , LiquidPred (..)
  , LiquidSig (..)
  , LiquidSort (..)
  , Qualifier (..)
  , RBase (..)
  , RType (..)
  , SymName
  , SynTerm (..)
  )
import Gargamelle.Equational.AbductiveEGraph
  ( AbductiveEGraph (..)
  , DPORule (..)
  , EClassId (..)
  , Z3StreamSession
  , applyAbductiveDPORule
  , emptyAbductiveEGraph
  , extractVerifiedDecisionTree
  , propagateGuardedFrontiers
  )
import Gargamelle.FOL.GaloisSeparator
  ( GaloisCollision (..)
  , SeparatorSynthesisResult (..)
  , synthesizeSeparator
  )
import Gargamelle.FOL.LiquidHyperdoctrine
  ( Context (..)
  , FOLFormula (..)
  , Hyperdoctrine (..)
  , LiquidSubHyperdoctrine (..)
  , QualifierBasis (..)
  )
import Gargamelle.Logic.Coherent
  ( CoherentSequent (..)
  )
import Gargamelle.Sheaf.LatticeCohomology
  ( CohomologyResult (..)
  , H1ConflictClassification (..)
  , H1QualifierConflict (..)
  , LiquidCellularSheaf (..)
  , SheafEdgeSpec (..)
  , SheafVertexSpec (..)
  , VertexId
  , solveSheafCohomology
  )

--------------------------------------------------------------------------------
-- 1. Bidirectional Liquid Profunctor Pipeline
--------------------------------------------------------------------------------

-- | A symbolic step profunctor representing a localized computation step with
-- pre/post conditions, sort constraints, multi-variable context, and optional fuel bounds.
data LiquidSymbolicStep = LiquidSymbolicStep
  { stepName          :: SymName
  , stepPreCondition  :: LiquidPred
  , stepPostCondition :: LiquidPred
  , stepStateSort     :: LiquidSort
  , stepContext       :: Map SymName LiquidSort
  , stepFuelBound     :: Maybe Integer
  } deriving stock (Eq, Show, Generic)

-- | Validates and narrows pre/post entailment along a pipeline of symbolic steps.
narrowProfunctorPipeline
  :: forall h. Hyperdoctrine h
  => h
  -> [LiquidSymbolicStep]
  -> LiquidPred
  -> LiquidPred
  -> IO (Either LiquidPred [LiquidSymbolicStep])
narrowProfunctorPipeline _proxy steps0 initPre finalPost = do
  forwardRes <- forwardPass initPre steps0
  case forwardRes of
    Left failPred -> pure (Left failPred)
    Right forwardSteps -> do
      backwardRes <- backwardPass finalPost (reverse forwardSteps)
      case backwardRes of
        Left failPred -> pure (Left failPred)
        Right narrowedRev -> pure (Right (reverse narrowedRev))
  where
    stepCtx :: LiquidSymbolicStep -> Context
    stepCtx s
      | Map.null (stepContext s) = Context (Map.singleton "v" (stepStateSort s))
      | otherwise                = Context (stepContext s)

    forwardPass :: LiquidPred -> [LiquidSymbolicStep] -> IO (Either LiquidPred [LiquidSymbolicStep])
    forwardPass _ [] = pure (Right [])
    forwardPass incomingPre (s : ss) = do
      let ctx = stepCtx s
      -- Non-vacuous forward entailment: incomingPre must entail stepPreCondition s BEFORE conjoining.
      preHolds <- entails @h ctx (FAtom incomingPre) (FAtom (stepPreCondition s))
      if not preHolds
        then pure (Left (stepPreCondition s))
        else do
          let combinedPre = case incomingPre of
                PTrue -> stepPreCondition s
                p     -> case stepPreCondition s of
                  PTrue -> p
                  sp    -> PAnd [p, sp]
              updatedStep = s { stepPreCondition = combinedPre }
          rest <- forwardPass (stepPostCondition updatedStep) ss
          case rest of
            Left f   -> pure (Left f)
            Right rs -> pure (Right (updatedStep : rs))

    backwardPass :: LiquidPred -> [LiquidSymbolicStep] -> IO (Either LiquidPred [LiquidSymbolicStep])
    backwardPass _ [] = pure (Right [])
    backwardPass goalPost (s : ss) = do
      let combinedPost = case goalPost of
            PTrue -> stepPostCondition s
            p     -> case stepPostCondition s of
              PTrue -> p
              sp    -> PAnd [sp, p]
          ctx = stepCtx s
      postHolds <- entails @h ctx (FAtom (stepPostCondition s)) (FAtom goalPost)
      if not postHolds
        then pure (Left goalPost)
        else do
          let updatedStep = s { stepPostCondition = combinedPost }
          rest <- backwardPass (stepPreCondition updatedStep) ss
          case rest of
            Left f   -> pure (Left f)
            Right rs -> pure (Right (updatedStep : rs))

-- | Lift a @LiquidSymbolicStep@ into a $(1, 1, 1, 0)$-ary @PolyContract@.
stepToPolyContract :: WitnessGrade -> LiquidSymbolicStep -> PolyContract WitnessGrade
stepToPolyContract grade s = PolyContract
  { pcName   = stepName s
  , pcInputs = [PortSpec "v" (stepStateSort s) PortNonlinear (stepPreCondition s)]
  , pcExits  = ExitBranch
      { exitName    = "ok"
      , exitOutputs = [PortSpec "v" (stepStateSort s) PortNonlinear (stepPostCondition s)]
      , exitPred    = stepPostCondition s
      } :| []
  , pcRegions   = []
  , pcWitnesses = QSpanWitness (stepName s) ResCart grade ("step:" <> stepName s) :| []
  }

-- | Equipment-backed narrowing: runs @narrowProfunctorPipeline@ and produces
-- @VirtualSquare WitnessGrade@ certificates witnessing the vertical refinement
-- from each original step contract to its narrowed contract.
narrowProfunctorEquipment
  :: forall h. Hyperdoctrine h
  => h
  -> [LiquidSymbolicStep]
  -> LiquidPred
  -> LiquidPred
  -> IO (Either LiquidPred [VirtualSquare WitnessGrade])
narrowProfunctorEquipment proxy steps0 initPre finalPost = do
  res <- narrowProfunctorPipeline proxy steps0 initPre finalPost
  pure $ fmap (zipWith mkSquare steps0) res
  where
    mkSquare :: LiquidSymbolicStep -> LiquidSymbolicStep -> VirtualSquare WitnessGrade
    mkSquare orig narrowed =
      let topC = stepToPolyContract SmtValidated orig
          botC = stepToPolyContract SmtValidated narrowed
          morph = VertMorph
            { vmId        = "narrow:" <> stepName orig
            , vmSource    = stepName orig
            , vmTarget    = stepName narrowed
            , vmPortMap   = Map.singleton "v" "v"
            , vmAddedPred = stepPreCondition narrowed
            }
      in VirtualSquare
           { vsId       = "sq:" <> stepName orig
           , vsTopChain = [topC]
           , vsBottom   = botC
           , vsLeft     = morph
           , vsRight    = morph
           , vsWitness  = QSpanWitness ("narrow:" <> stepName orig) ResCart SmtValidated ("eq:" <> stepName orig)
           }

--------------------------------------------------------------------------------
-- 2. Coherent Theory State, Lexical Guards & Restriction Category Commands
--------------------------------------------------------------------------------

type AxiomId = Text
type CheckpointId = Text

data InvalidSymName
  = EmptySymName
  | ForbiddenSymPrefix Text
  deriving stock (Eq, Show, Generic)

mkValidSymName :: Text -> Either InvalidSymName SymName
mkValidSymName raw
  | T.null stripped                        = Left EmptySymName
  | "unresolvable_" `T.isPrefixOf` stripped = Left (ForbiddenSymPrefix "unresolvable_")
  | "__sentinel_" `T.isPrefixOf` stripped   = Left (ForbiddenSymPrefix "__sentinel_")
  | otherwise                              = Right stripped
  where
    stripped = T.strip raw

data TheorySnapshot = TheorySnapshot
  { snapSheaf            :: LiquidCellularSheaf
  , snapVertexGraphs     :: Map VertexId (EClassId, RBase, AbductiveEGraph)
  , snapVertexAxioms     :: Map VertexId (Map AxiomId LiquidPred)
  , snapVertexContracts  :: Map VertexId (PolyContract WitnessGrade)
  , snapGrothendieckSheaf :: GrothendieckSheaf
  , snapSaturationFuel   :: Int
  } deriving stock (Generic)

data TheoryState = TheoryState
  { tsSheaf            :: LiquidCellularSheaf
  , tsVertexGraphs     :: Map VertexId (EClassId, RBase, AbductiveEGraph)
  , tsVertexAxioms     :: Map VertexId (Map AxiomId LiquidPred)
  , tsVertexContracts  :: Map VertexId (PolyContract WitnessGrade)
  , tsGrothendieckSheaf :: GrothendieckSheaf
  , tsSaturationFuel   :: Int
  , tsCheckpoints      :: Map CheckpointId TheorySnapshot
  } deriving stock (Generic)

initTheoryState
  :: LiquidCellularSheaf
  -> Map VertexId (EClassId, RBase, AbductiveEGraph)
  -> TheoryState
initTheoryState sh vgs = TheoryState
  { tsSheaf            = sh
  , tsVertexGraphs     = vgs
  , tsVertexAxioms     = Map.empty
  , tsVertexContracts  = Map.empty
  , tsGrothendieckSheaf = emptyGrothendieckSheaf
  , tsSaturationFuel   = 3
  , tsCheckpoints      = Map.empty
  }

-- | The high-level Theory Command DSL emitted by the LLM.
data TheoryCommand
  = DeclareVertexStalk SheafVertexSpec
  | DeclareComponentEdge SheafEdgeSpec
  | ProposeDPORewriteLaw VertexId DPORule
  | InjectBoundaryWitness VertexId LiquidModel
  | StrengthenStalkAxiom VertexId AxiomId LiquidPred
  | RetractStalkAxiom VertexId AxiomId
  | RemoveVertexStalk VertexId
  | AddQualifier VertexId LiquidPred
  | SetSaturationFuel Int
  | SaveCheckpoint CheckpointId
  | RollbackToCheckpoint CheckpointId
  | DeclareHeterogeneousVertex VertexId GrothendieckVertex
  | DeclareComorphismEdge Text GrothendieckEdge
  | AssertEmpiricalSentence VertexId CoherentSequent

data CommandRejection
  = MissingVertex VertexId
  | MissingEdgeSource VertexId
  | MissingEdgeTarget VertexId
  | MissingAxiom VertexId AxiomId
  | MissingCheckpoint CheckpointId
  | InvalidSaturationFuel Int
  | InvalidSymbolName InvalidSymName
  deriving stock (Eq, Show, Generic)

data VertexObstruction = VertexObstruction
  { voVertexId :: VertexId
  , voReason   :: Text
  } deriving stock (Eq, Show, Generic)

-- | Outcome of deductive synthesis across all sheaf vertices.
data DeductiveSynthesisOutcome
  = SynthesizedGlobalProgram (Map VertexId SynTerm)
  | EscalateH1ToLLM (NonEmpty H1QualifierConflict)
  | HeterogeneousH1 (NonEmpty HeterogeneousObstruction)
  | CommandRejected (NonEmpty CommandRejection)
  | SynthesisBlocked (NonEmpty VertexObstruction)
  deriving stock (Show, Generic)

-- | Recompute synchronized @sigPathCond@ on both @svSig@ and @egSig@,
-- and transport the vertex's horizontal @PolyContract@ via the equipment.
syncVertexAxioms :: VertexId -> Map AxiomId LiquidPred -> TheoryState -> TheoryState
syncVertexAxioms vid axMap st =
  let axList = Map.elems axMap
      sh0 = tsSheaf st
      sh1 = sh0 { sheafVertices = Map.adjust (\v -> v { svSig = (svSig v) { sigPathCond = axList } }) vid (sheafVertices sh0) }
      vgs1 = Map.adjust (\(cid, rb, eg) -> (cid, rb, eg { egSig = (egSig eg) { sigPathCond = axList } })) vid (tsVertexGraphs st)
      axPred = case axList of
        []  -> PTrue
        [p] -> p
        ps  -> PAnd ps
      morph = VertMorph ("sync:" <> vid) vid vid Map.empty axPred
      contracts1 = Map.adjust (restrictContract morph (vId vid)) vid (tsVertexContracts st)
  in st
    { tsSheaf           = sh1
    , tsVertexGraphs    = vgs1
    , tsVertexAxioms    = Map.insert vid axMap (tsVertexAxioms st)
    , tsVertexContracts = contracts1
    }

checkCommandPreconditions :: TheoryState -> TheoryCommand -> [CommandRejection]
checkCommandPreconditions st = \case
  DeclareVertexStalk vSpec ->
    case mkValidSymName (svVertexId vSpec) of
      Left inv -> [InvalidSymbolName inv]
      Right _  -> []
  DeclareComponentEdge eSpec ->
    let verts = sheafVertices (tsSheaf st)
        srcErr = [MissingEdgeSource (seSourceVert eSpec) | not (Map.member (seSourceVert eSpec) verts)]
        tgtErr = [MissingEdgeTarget (seTargetVert eSpec) | not (Map.member (seTargetVert eSpec) verts)]
    in srcErr ++ tgtErr
  ProposeDPORewriteLaw vid _ ->
    [MissingVertex vid | not (Map.member vid (tsVertexGraphs st))]
  InjectBoundaryWitness vid _ ->
    [MissingVertex vid | not (Map.member vid (tsVertexGraphs st))]
  StrengthenStalkAxiom vid axId _ ->
    let vErr = [MissingVertex vid | not (Map.member vid (sheafVertices (tsSheaf st)))]
        aErr = case mkValidSymName axId of
          Left inv -> [InvalidSymbolName inv]
          Right _  -> []
    in vErr ++ aErr
  RetractStalkAxiom vid axId ->
    if not (Map.member vid (sheafVertices (tsSheaf st)))
      then [MissingVertex vid]
      else case Map.lookup vid (tsVertexAxioms st) >>= Map.lookup axId of
        Nothing -> [MissingAxiom vid axId]
        Just _  -> []
  RemoveVertexStalk vid ->
    [MissingVertex vid | not (Map.member vid (sheafVertices (tsSheaf st)))]
  AddQualifier vid _ ->
    [MissingVertex vid | not (Map.member vid (sheafVertices (tsSheaf st)))]
  SetSaturationFuel fuel ->
    [InvalidSaturationFuel fuel | fuel <= 0]
  SaveCheckpoint cpId ->
    case mkValidSymName cpId of
      Left inv -> [InvalidSymbolName inv]
      Right _  -> []
  RollbackToCheckpoint cpId ->
    [MissingCheckpoint cpId | not (Map.member cpId (tsCheckpoints st))]
  DeclareHeterogeneousVertex vid _ ->
    case mkValidSymName vid of
      Left inv -> [InvalidSymbolName inv]
      Right _  -> []
  DeclareComorphismEdge _ e ->
    let verts = gsVertices (tsGrothendieckSheaf st)
        srcErr = [MissingEdgeSource (geSource e) | not (Map.member (geSource e) verts)]
        tgtErr = [MissingEdgeTarget (geTarget e) | not (Map.member (geTarget e) verts)]
    in srcErr ++ tgtErr
  AssertEmpiricalSentence vid _ ->
    [MissingVertex vid | not (Map.member vid (gsVertices (tsGrothendieckSheaf st)))]

-- | Restriction idempotent: checks all preconditions of a command without mutating state.
restrictCommand :: Applicative m => TheoryCommand -> TheoryState -> m (Either (NonEmpty CommandRejection) TheoryState)
restrictCommand cmd st = pure $ case checkCommandPreconditions st cmd of
  (r:rs) -> Left (r :| rs)
  []     -> Right st

-- | Apply a single TheoryCommand with strict restriction-category precondition checking.
applyTheoryCommand
  :: (MonadIO m, LiquidSubHyperdoctrine h)
  => h
  -> TheoryState
  -> TheoryCommand
  -> m (Either (NonEmpty CommandRejection) TheoryState)
applyTheoryCommand proxy st cmd = case checkCommandPreconditions st cmd of
  (r:rs) -> pure (Left (r :| rs))
  []     -> case cmd of
    DeclareVertexStalk vSpec -> do
      let vid = svVertexId vSpec
          sh0 = tsSheaf st
          sh1 = sh0 { sheafVertices = Map.insert vid vSpec (sheafVertices sh0) }
          defaultGoal = case Map.elems (sigEnv (svSig vSpec)) of
            (RBScalar rb : _) -> rb
            _                 -> RBase "v" SortInt PTrue
          defaultEg = emptyAbductiveEGraph (svContext vSpec) (svSig vSpec) (svBasis vSpec) IntMap.empty (\_ _ -> True)
          vgs1 = if Map.member vid (tsVertexGraphs st)
            then tsVertexGraphs st
            else Map.insert vid (EClassId 0, defaultGoal, defaultEg) (tsVertexGraphs st)
          axs1 = Map.insertWith (\_ old -> old) vid Map.empty (tsVertexAxioms st)
          defaultContract = stepToPolyContract AdroitEmpirical (LiquidSymbolicStep vid (rRefine defaultGoal) (rRefine defaultGoal) (rSort defaultGoal) Map.empty Nothing)
          contracts1 = Map.insertWith (\_ old -> old) vid defaultContract (tsVertexContracts st)
      pure $ Right st { tsSheaf = sh1, tsVertexGraphs = vgs1, tsVertexAxioms = axs1, tsVertexContracts = contracts1 }

    DeclareComponentEdge eSpec ->
      let sh0 = tsSheaf st
          sh1 = sh0 { sheafEdges = Map.insert (seEdgeId eSpec) eSpec (sheafEdges sh0) }
      in pure $ Right st { tsSheaf = sh1 }

    ProposeDPORewriteLaw vid dpoRule ->
      case Map.lookup vid (tsVertexGraphs st) of
        Nothing -> pure (Left (MissingVertex vid :| []))
        Just (rootCid, goalBase, eg) -> do
          eg' <- liftIO $ applyAbductiveDPORule proxy dpoRule rootCid eg
          pure $ Right st { tsVertexGraphs = Map.insert vid (rootCid, goalBase, eg') (tsVertexGraphs st) }

    InjectBoundaryWitness vid mdl ->
      case Map.lookup vid (tsVertexGraphs st) of
        Nothing -> pure (Left (MissingVertex vid :| []))
        Just (rootCid, goalBase, eg) ->
          let models = egWitnessModels eg
              nextKey = case IntMap.lookupMax models of
                Nothing     -> 0
                Just (k, _) -> k + 1
              eg' = eg { egWitnessModels = IntMap.insert nextKey mdl models }
          in pure $ Right st { tsVertexGraphs = Map.insert vid (rootCid, goalBase, eg') (tsVertexGraphs st) }

    StrengthenStalkAxiom vid axId ax ->
      let curAxs = Map.findWithDefault Map.empty vid (tsVertexAxioms st)
          newAxs = Map.insert axId ax curAxs
      in pure $ Right (syncVertexAxioms vid newAxs st)

    RetractStalkAxiom vid axId ->
      let curAxs = Map.findWithDefault Map.empty vid (tsVertexAxioms st)
          newAxs = Map.delete axId curAxs
      in pure $ Right (syncVertexAxioms vid newAxs st)

    RemoveVertexStalk vid ->
      let sh0 = tsSheaf st
          sh1 = sh0
            { sheafVertices = Map.delete vid (sheafVertices sh0)
            , sheafEdges    = Map.filter (\e -> seSourceVert e /= vid && seTargetVert e /= vid) (sheafEdges sh0)
            }
      in pure $ Right st
        { tsSheaf           = sh1
        , tsVertexGraphs    = Map.delete vid (tsVertexGraphs st)
        , tsVertexAxioms    = Map.delete vid (tsVertexAxioms st)
        , tsVertexContracts = Map.delete vid (tsVertexContracts st)
        }

    AddQualifier vid qPred ->
      let q = Qualifier ("ax_" <> vid) [("v", SortInt)] qPred
          addQToEg eg = eg { egBasis = QualifierBasis (Set.insert q (qbQualifiers (egBasis eg))) }
          addQToVert v = v { svBasis = QualifierBasis (Set.insert q (qbQualifiers (svBasis v))) }
          sh1 = (tsSheaf st) { sheafVertices = Map.adjust addQToVert vid (sheafVertices (tsSheaf st)) }
          vgs1 = Map.adjust (\(cid, rb, eg) -> (cid, rb, addQToEg eg)) vid (tsVertexGraphs st)
      in pure $ Right st { tsSheaf = sh1, tsVertexGraphs = vgs1 }

    SetSaturationFuel fuel ->
      pure $ Right st { tsSaturationFuel = fuel }

    SaveCheckpoint cpId ->
      let snap = TheorySnapshot
            { snapSheaf            = tsSheaf st
            , snapVertexGraphs     = tsVertexGraphs st
            , snapVertexAxioms     = tsVertexAxioms st
            , snapVertexContracts  = tsVertexContracts st
            , snapGrothendieckSheaf = tsGrothendieckSheaf st
            , snapSaturationFuel   = tsSaturationFuel st
            }
      in pure $ Right st { tsCheckpoints = Map.insert cpId snap (tsCheckpoints st) }

    RollbackToCheckpoint cpId ->
      case Map.lookup cpId (tsCheckpoints st) of
        Nothing -> pure (Left (MissingCheckpoint cpId :| []))
        Just snap -> pure $ Right st
          { tsSheaf            = snapSheaf snap
          , tsVertexGraphs     = snapVertexGraphs snap
          , tsVertexAxioms     = snapVertexAxioms snap
          , tsVertexContracts  = snapVertexContracts snap
          , tsGrothendieckSheaf = snapGrothendieckSheaf snap
          , tsSaturationFuel   = snapSaturationFuel snap
          }

    DeclareHeterogeneousVertex vid gv ->
      let gs0 = tsGrothendieckSheaf st
          gs1 = gs0 { gsVertices = Map.insert vid gv (gsVertices gs0) }
      in pure $ Right st { tsGrothendieckSheaf = gs1 }

    DeclareComorphismEdge eid ge ->
      let gs0 = tsGrothendieckSheaf st
          gs1 = gs0 { gsEdges = Map.insert eid ge (gsEdges gs0) }
      in pure $ Right st { tsGrothendieckSheaf = gs1 }

    AssertEmpiricalSentence vid sq ->
      let gs0 = tsGrothendieckSheaf st
          addSen gv = gv { gvSentences = gvSentences gv ++ [SenEmpirical sq] }
          gs1 = gs0 { gsVertices = Map.adjust addSen vid (gsVertices gs0) }
      in pure $ Right st { tsGrothendieckSheaf = gs1 }

-- | Apply a batch of TheoryCommands, accumulating ALL rejections across commands
-- in a @Seq CommandRejection@ and rolling back atomically if any rejection occurred.
applyTheoryCommands
  :: (MonadIO m, LiquidSubHyperdoctrine h)
  => h
  -> TheoryState
  -> [TheoryCommand]
  -> m (Either (NonEmpty CommandRejection) TheoryState)
applyTheoryCommands proxy st0 cmds = go st0 Seq.empty cmds
  where
    go curSt errs [] = pure $ case NE.nonEmpty (foldr (:) [] errs) of
      Just neErrs -> Left neErrs
      Nothing     -> Right curSt
    go curSt errs (c:cs) = do
      res <- applyTheoryCommand proxy curSt c
      case res of
        Left newErrs -> go curSt (errs <> Seq.fromList (NE.toList newErrs)) cs
        Right nextSt -> go nextSt errs cs

-- | Executes high-level theory commands, tests sheaf cohomology, applies auto-repaired
-- row conflicts to state, and synthesizes all vertex stalks when H^1 = 0.
executeTheoryCommandsAndSynthesize
  :: LiquidSubHyperdoctrine h
  => h
  -> Z3StreamSession
  -> LiquidCellularSheaf
  -> Map VertexId (EClassId, RBase, AbductiveEGraph)
  -> [TheoryCommand]
  -> IO DeductiveSynthesisOutcome
executeTheoryCommandsAndSynthesize proxy session sheaf0 vertexGraphs0 cmds = do
  let st0 = initTheoryState sheaf0 vertexGraphs0
  cmdRes <- applyTheoryCommands proxy st0 cmds
  case cmdRes of
    Left errs -> pure (CommandRejected errs)
    Right st1 -> case checkGrothendieckSheaf (tsGrothendieckSheaf st1) of
      Left hetObs -> pure (HeterogeneousH1 hetObs)
      Right _grade -> do
        cohomRes <- solveSheafCohomology proxy (tsSheaf st1) (\_ _ -> Nothing)
        case cohomRes of
          ObstructionH1 conflicts -> do
            let (repaired, irreducible) = foldr splitConflict ([], []) conflicts
                st2 = foldr applyAutoRepair st1 repaired
            case NE.nonEmpty irreducible of
              Just neIrr -> pure (EscalateH1ToLLM neIrr)
              Nothing    -> synthesizeAllVertices st2
          GlobalSectionH0 _globalEdgeSections ->
            synthesizeAllVertices st1
  where
    splitConflict c (rep, irr) = case conflictResolution c of
      ArchitecturalContradiction _ -> (rep, c : irr)
      AutoRowRepairable _ _        -> (c : rep, irr)

    applyAutoRepair c st = case conflictResolution c of
      AutoRowRepairable _ _ ->
        let vid = conflictSource c
            curAxs = Map.findWithDefault Map.empty vid (tsVertexAxioms st)
            missing = Set.toList (conflictMissingQuals c)
            newAxs = foldr (\(idx, p) m -> Map.insert ("auto_repair_" <> conflictEdgeId c <> "_" <> T.pack (show (idx :: Int))) p m) curAxs (zip [0..] missing)
        in syncVertexAxioms vid newAxs st
      _ -> st

    synthesizeAllVertices st = do
      results <- mapM (synthesizeVertexWithAutoMeasure proxy session (tsSaturationFuel st)) (Map.toList (tsVertexGraphs st))
      let obs = [ VertexObstruction vid reason | (vid, Left reason) <- results ]
          ok  = [ (vid, term) | (vid, Right term) <- results ]
      case NE.nonEmpty obs of
        Just neObs -> pure (SynthesisBlocked neObs)
        Nothing    -> pure (SynthesizedGlobalProgram (Map.fromList ok))

-- | Synthesizes a single vertex using AbductiveEGraph Set-Cover extraction.
-- Fails honestly with @Left reason@ instead of fabricating dummy collisions or sentinel TVars.
synthesizeVertexWithAutoMeasure
  :: h
  -> Z3StreamSession
  -> Int
  -> (VertexId, (EClassId, RBase, AbductiveEGraph))
  -> IO (VertexId, Either Text SynTerm)
synthesizeVertexWithAutoMeasure proxy session fuel (vid, (rootCid, goalBase, eg0)) = do
  let egSaturated = propagateGuardedFrontiers fuel eg0
  mTree <- extractVerifiedDecisionTree proxy session rootCid goalBase egSaturated
  case mTree of
    Just verifiedTerm -> pure (vid, Right verifiedTerm)
    Nothing -> do
      let models = IntMap.elems (egWitnessModels eg0)
      case models of
        (m1:m2:_) -> do
          SeparatorSynthesisResult{..} <- synthesizeSeparator (egSig eg0) (GaloisCollision m1 m2)
          let egRepaired = egSaturated
                { egBasis = QualifierBasis (Set.insert sepQualifier (qbQualifiers (egBasis eg0)))
                }
          mTreeRetry <- extractVerifiedDecisionTree proxy session rootCid goalBase egRepaired
          case mTreeRetry of
            Just t  -> pure (vid, Right t)
            Nothing -> pure (vid, Left ("No verified decision tree extracted for vertex " <> vid))
        _ -> pure (vid, Left ("Insufficient witness models to synthesize separator for vertex " <> vid))
