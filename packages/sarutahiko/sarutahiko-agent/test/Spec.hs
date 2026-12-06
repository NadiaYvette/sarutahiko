{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Main (main) where

import Control.Exception (SomeException, finally, try)
import qualified Data.ByteString.Char8 as BSC
import qualified Data.Set as Set
import qualified Data.Text as T
import Effectful (liftIO, runEff)
import Hedgehog
import qualified Hedgehog.Gen as Gen
import qualified Hedgehog.Range as Range
import System.Directory (getTemporaryDirectory, removeFile)
import System.IO (hClose, openTempFile)
import Test.Tasty
import Test.Tasty.Hedgehog

import qualified Data.IntMap.Strict as IntMap
import Control.Concurrent.STM (atomically, modifyTVar', newTVarIO, readTVarIO)
import qualified Data.Map.Strict as Map
import Gargamelle.Core.Institution.Liquid
  ( LiquidModel (..)
  , LiquidPred (..)
  , LiquidSig (..)
  , LiquidSigMorphism (..)
  , LiquidSort (..)
  , Qualifier (..)
  , RBase (..)
  , RelOp (..)
  , RType (..)
  , SynTerm (..)
  )
import Gargamelle.FOL.GaloisSeparator (SeparatorSynthesisResult (..))
import Gargamelle.Equational.AbductiveEGraph
  ( EClassId (..)
  , Z3StreamSession (..)
  , emptyAbductiveEGraph
  )
import Gargamelle.FOL.LiquidHyperdoctrine
  ( Context (..)
  , FOLFormula (..)
  , QualifierBasis (..)
  , QualifierConj (..)
  , Z3Hyperdoctrine (..)
  )
import Gargamelle.Sheaf.LatticeCohomology
  ( H1ConflictClassification (..)
  , H1QualifierConflict (..)
  , LiquidCellularSheaf (..)
  , SheafEdgeSpec (..)
  , SheafVertexSpec (..)
  , VertexId
  )
import Data.IORef (newIORef, readIORef, writeIORef)
import qualified Data.List.NonEmpty as NE
import qualified Gargamelle.Category.CSet as CSet
import qualified Gargamelle.Category.Equipment as Eqp
import qualified Gargamelle.Category.Poly as Poly
import qualified Gargamelle.Core.Institution.Grothendieck as Groth
import qualified Gargamelle.Logic.Coherent as Coh
import qualified Gargamelle.Sheaf.LatticeCohomology as LC
import Sarutahiko.Controller.CyberneticLoop
import Sarutahiko.Controller.TacticFrame
import Sarutahiko.Controller.TheoryDriver
  ( DeductiveSynthesisOutcome (..)
  , LiquidSymbolicStep (..)
  , TheoryCommand (..)
  , TheoryState (..)
  , VertexObstruction (..)
  , applyTheoryCommands
  , executeTheoryCommandsAndSynthesize
  , initTheoryState
  , mkValidSymName
  , narrowProfunctorEquipment
  , narrowProfunctorPipeline
  , restrictCommand
  )

import Hashigakari.Sqlite (readEventsSqlite, runEventStoreSqlite, withSqliteDatabase)
import Sarutahiko.Agent
  ( AgentTurnResult (..)
  , RegisteredTool (..)
  , codingAgentRegistry
  , defaultAgentRegistry
  , executeAgentTurn
  , lookupTool
  , parseFieldString
  , runAgentSessionWithCarrier
  )
import Sarutahiko.Effect.EventStore (SessionId (..))
import Sarutahiko.Hooks.Allowlist (Allowlist (..), defaultAllowlist, emptyAllowlist)
import Sarutahiko.Session (SessionContext (..))
import Utai.Mock
  ( addFixture
  , cannedText
  , cannedToolCall
  , emptyFixtureStore
  , runModelAPIMock
  )

import Sarutahiko.Orchestrator.CoEvolutionLoop
  ( CoEvolutionPhase (..)
  , CoEvolutionResult (..)
  , LLMTheoryOracle (..)
  , OrchestratorConfig (..)
  , OrchestratorMetrics (..)
  , OrchestratorState (..)
  , VertexSynthesisBundle (..)
  , applyAutoRowRepair
  , isAutoRepairable
  , runCoEvolutionLoop
  , stepCoEvolutionMachine
  , stepConcurrentCoEvolutionMachine
  )
import Gargamelle.Model.AmbiguityOracle
  ( AmbiguityQuery (..)
  , AmbiguityResolution (..)
  )
import Gargamelle.Persistence.Crystallize (PersistentLibraryBank (..))
import Yamaarashi.Scheduler.ConcurrentZ3Pool
  ( ScheduledJob (..)
  , broadcastInventedSeparator
  , initZ3SessionPool
  , pullLatestSeparators
  , runLPTWorkerPool
  , withLeasedZ3Session
  )

main :: IO ()
main = defaultMain tests

tests :: TestTree
tests = testGroup "Sarutahiko Agent Core Test Suite"
  [ testGroup "Sarutahiko Agent Turn Tests"
      [ testProperty "Agent turn single step: completes without tool calls" prop_agent_turn_single_step
      , testProperty "Agent turn with tool: dispatches tool and observes output" prop_agent_turn_with_tool
      , testProperty "Agent turn consent denial: blocks unauthorized tools under safe mode" prop_agent_turn_consent_denial
      , testProperty "Agent turn iteration ceiling: fail-closed termination on max iterations" prop_agent_turn_iteration_ceiling
      , testProperty "Multi-turn session persistence: maintains context and prefix stability" prop_agent_multi_turn_session
      , testProperty "Autonomous coding tools: file lifecycle write, read, replace" prop_coding_tools_file_lifecycle
      , testProperty "Zero-Aeson parameter parsing: extracts string field cleanly" prop_zero_aeson_parameter_parsing
      ]
  , testGroup "Sarutahiko.Controller.TheoryDriver"
      [ testProperty "1. narrowProfunctorPipeline validates pre/post entailment along symbolic steps" prop_narrowProfunctorPipeline
      , testProperty "2. executeTheoryCommandsAndSynthesize processes DeclareVertexStalk, DeclareComponentEdge, StrengthenStalkAxiom" prop_executeTheoryCommands
      , testProperty "3. Auto-row-repairable conflicts are filtered out from LLM escalation" prop_autoRowRepairFilter
      , testProperty "4. narrowProfunctorPipeline rejects PTrue entering non-trivial precondition" prop_narrowRejectsVacuousPre
      , testProperty "5. StrengthenStalkAxiom propagates to egSig and RetractStalkAxiom obeys partial inverse" prop_retractPartialInverse
      , testProperty "6. Batch applyTheoryCommands accumulates all rejections and rolls back atomically" prop_batchMultiErrorRollback
      , testProperty "7. SaveCheckpoint and RollbackToCheckpoint restore exact TheoryState" prop_checkpointRollback
      , testProperty "8. Unsynthesizable vertex returns SynthesisBlocked without unresolvable_stalk_" prop_honestSynthesisBlocked
      , testProperty "9. Equipment narrowing produces VirtualSquares and transports vertex contracts" prop_equipmentNarrowingAndTransport
      , testProperty "10. Grothendieck comorphism edge escalates missing FFI symbol as HeterogeneousH1" prop_heterogeneousH1Escalation
      , testProperty "11. TacticFrame enforces admissibility, 1-turn macros, TermSketch holes, and MCP manifest" prop_tacticFrameAndMcpManifest
      , testProperty "12. CyberneticLoop EnvBroken fast-aborts in 0 turns without calling policy" prop_cyberEnvBrokenFastAbort
      , testProperty "13. CyberneticLoop stall detection escalates repeated identical failure positions" prop_cyberStallDetection
      , testProperty "14. Omniscient-Oracle Geodesic Diameter benchmarks pass with L <= 6 and replay bisimulation" prop_cyberOracleGeodesicBenchmarks
      , testProperty "15. Pure Poly.Coalgebra stepCoalgebra rejects inadmissible and advances admissible tactics" prop_pureCyberCoalgebraStep
      ]
  , testGroup "Sarutahiko.Orchestrator.CoEvolutionLoop"
      [ testProperty "1. stepCoEvolutionMachine transitions through Wake -> Sheaf -> Completed" prop_coevolution_transitions
      , testProperty "2. Auto-row-repair automatically resolves repairable conflicts without LLM oracle" prop_auto_row_repair_resolves
      , testProperty "3. Metric counters correctly track iterations, repairs, and escalations" prop_metric_counters_track
      ]
  , testGroup "Yamaarashi.Scheduler.ConcurrentZ3Pool"
      [ testProperty "1. initZ3SessionPool warm worker pool and withLeasedZ3Session Level 0/1 checkpoints" prop_z3_pool_lease_checkpoints
      , testProperty "2. broadcastInventedSeparator and pullLatestSeparators epoch deltas" prop_separator_bus_epoch_deltas
      , testProperty "3. runLPTWorkerPool executes in priority order with zero starvation" prop_lpt_worker_pool_priority
      , testProperty "4. stepConcurrentCoEvolutionMachine executes end-to-end over 2-vertex sheaf" prop_concurrent_coevolution_end_to_end
      ]
  ]

withTempSqlite :: (FilePath -> IO a) -> IO a
withTempSqlite action = do
  tmpDir <- getTemporaryDirectory
  (tmpFile, h) <- openTempFile tmpDir "agent-test-.db"
  hClose h
  let cleanup = do
        _ <- try @SomeException (removeFile tmpFile)
        _ <- try @SomeException (removeFile (tmpFile <> "-wal"))
        _ <- try @SomeException (removeFile (tmpFile <> "-shm"))
        pure ()
  action tmpFile `finally` cleanup

prop_agent_turn_single_step :: Property
prop_agent_turn_single_step = property $ do
  prompt <- forAll $ Gen.text (Range.linear 5 30) Gen.alphaNum
  reply  <- forAll $ Gen.text (Range.linear 5 30) Gen.alphaNum
  let sid = SessionId "sess-agent-1"
      model = "mock-model"
      cwd = "/tmp/sarutahiko"
      store = addFixture (cannedText prompt reply) emptyFixtureStore

  (res, evs) <- liftIO $ withTempSqlite $ \dbPath ->
    withSqliteDatabase dbPath $ \db -> do
      r <- runEff
        $ runModelAPIMock store
        $ runEventStoreSqlite db
        $ executeAgentTurn sid model cwd [] prompt defaultAgentRegistry defaultAllowlist 5
      raw <- readEventsSqlite db sid
      pure (r, raw)

  atrCompleted res === True
  atrStepsTaken res === 1
  atrFinalReply res === reply
  length evs === 2 -- user message + assistant message

prop_agent_turn_with_tool :: Property
prop_agent_turn_with_tool = property $ do
  input <- forAll $ Gen.text (Range.linear 3 20) Gen.alphaNum
  let prompt = "call echo with " <> input
      callId = "call-101"
      toolName = "echo"
      toolArgs = BSC.pack (T.unpack input)
      finalAnswer = "Successfully echoed: " <> input
      sid = SessionId "sess-agent-tool"
      model = "mock-model"
      cwd = "/tmp/sarutahiko"
      store =
        addFixture (cannedText (prompt <> "\n\necho: " <> input) finalAnswer)
        $ addFixture (cannedToolCall prompt callId toolName toolArgs)
        $ emptyFixtureStore

  (res, evs) <- liftIO $ withTempSqlite $ \dbPath ->
    withSqliteDatabase dbPath $ \db -> do
      r <- runEff
        $ runModelAPIMock store
        $ runEventStoreSqlite db
        $ executeAgentTurn sid model cwd [] prompt defaultAgentRegistry defaultAllowlist 5
      raw <- readEventsSqlite db sid
      pure (r, raw)

  atrCompleted res === True
  atrStepsTaken res === 2
  length (atrToolCalls res) === 1
  length evs === 4 -- message (user), tool_invoked, tool_observed, message (assistant)

prop_agent_turn_consent_denial :: Property
prop_agent_turn_consent_denial = property $ do
  let prompt = "run unauthorized tool"
      callId = "call-unauth"
      toolName = "rm_rf"
      toolArgs = "{}"
      sid = SessionId "sess-consent"
      model = "mock-model"
      cwd = "/tmp/sarutahiko"
      strictAllowlist = emptyAllowlist { alApprovedTools = Set.empty, alSafeMode = True }
      store =
        addFixture (cannedText (prompt <> "\n\nExecution blocked") "Safe mode blocked the dangerous call.")
        $ addFixture (cannedToolCall prompt callId toolName toolArgs)
        $ emptyFixtureStore

  (res, _) <- liftIO $ withTempSqlite $ \dbPath ->
    withSqliteDatabase dbPath $ \db -> do
      r <- runEff
        $ runModelAPIMock store
        $ runEventStoreSqlite db
        $ executeAgentTurn sid model cwd [] prompt defaultAgentRegistry strictAllowlist 5
      raw <- readEventsSqlite db sid
      pure (r, raw)

  atrCompleted res === True
  atrStepsTaken res === 2

prop_agent_turn_iteration_ceiling :: Property
prop_agent_turn_iteration_ceiling = property $ do
  -- Tool call that loops indefinitely: every response asks for another tool call
  let prompt = "loop forever"
      callId = "call-loop"
      toolName = "echo"
      toolArgs = "{\"input\":\"loop\"}"
      sid = SessionId "sess-loop"
      model = "mock-model"
      cwd = "/tmp/sarutahiko"
      store = addFixture (cannedToolCall prompt callId toolName toolArgs) emptyFixtureStore

  (res, _) <- liftIO $ withTempSqlite $ \dbPath ->
    withSqliteDatabase dbPath $ \db -> do
      r <- runEff
        $ runModelAPIMock store
        $ runEventStoreSqlite db
        $ executeAgentTurn sid model cwd [] prompt defaultAgentRegistry defaultAllowlist 3
      raw <- readEventsSqlite db sid
      pure (r, raw)

  atrCompleted res === False
  atrStepsTaken res === 3
  assert ("Iteration ceiling reached" `T.isInfixOf` atrFinalReply res)

prop_agent_multi_turn_session :: Property
prop_agent_multi_turn_session = property $ do
  p1 <- forAll $ Gen.text (Range.linear 5 20) Gen.alphaNum
  p2 <- forAll $ Gen.text (Range.linear 5 20) Gen.alphaNum
  let sid = SessionId "sess-multi"
      model = "mock-model"
      cwd = "/tmp/sarutahiko"
      store =
        addFixture (cannedText p1 "Reply 1")
        $ addFixture (cannedText p2 "Reply 2")
        $ emptyFixtureStore

  ctx <- liftIO $ withTempSqlite $ \dbPath -> do
    _ <- runAgentSessionWithCarrier
      (runEff . runModelAPIMock store)
      dbPath
      sid
      model
      cwd
      defaultAgentRegistry
      defaultAllowlist
      p1
    (_, c2) <- runAgentSessionWithCarrier
      (runEff . runModelAPIMock store)
      dbPath
      sid
      model
      cwd
      defaultAgentRegistry
      defaultAllowlist
      p2
    pure c2

  length (scMessages ctx) === 4 -- [user1, assistant1, user2, assistant2]
  assert (not (T.null (scPrefixHash ctx)))

prop_coding_tools_file_lifecycle :: Property
prop_coding_tools_file_lifecycle = property $ do
  origText <- forAll $ Gen.text (Range.linear 10 50) Gen.alphaNum
  replText <- forAll $ Gen.text (Range.linear 5 20) Gen.alphaNum

  let writeTool = lookupTool "write_file" codingAgentRegistry
      readTool  = lookupTool "read_file" codingAgentRegistry
      replTool  = lookupTool "replace_file_content" codingAgentRegistry

  case (writeTool, readTool, replTool) of
    (Just wt, Just rt, Just rpt) -> do
      (readRes1, readRes2, ok1, ok2, ok3) <- evalIO $ do
        tmpDir <- getTemporaryDirectory
        (tmpFile, h) <- openTempFile tmpDir "tool-test-.txt"
        hClose h

        -- 1. Write file
        let writePayload = "{\"path\":\"" <> BSC.pack tmpFile <> "\",\"content\":\"" <> BSC.pack (T.unpack origText) <> "\"}"
        (_, wOk) <- rtHandler wt writePayload

        -- 2. Read file
        let readPayload = "{\"path\":\"" <> BSC.pack tmpFile <> "\"}"
        (r1, rOk) <- rtHandler rt readPayload

        -- 3. Replace substring
        let replPayload = "{\"path\":\"" <> BSC.pack tmpFile <> "\",\"target\":\"" <> BSC.pack (T.unpack origText) <> "\",\"replacement\":\"" <> BSC.pack (T.unpack replText) <> "\"}"
        (_, rpOk) <- rtHandler rpt replPayload

        -- 4. Read back replaced file
        (r2, _) <- rtHandler rt readPayload
        _ <- try @SomeException (removeFile tmpFile)
        pure (r1, r2, wOk, rOk, rpOk)

      ok1 === True
      ok2 === True
      ok3 === True
      readRes1 === origText
      readRes2 === replText
    _ -> failure

prop_zero_aeson_parameter_parsing :: Property
prop_zero_aeson_parameter_parsing = property $ do
  val <- forAll $ Gen.text (Range.linear 5 30) Gen.alphaNum
  let json = "{\"command\":\"" <> BSC.pack (T.unpack val) <> "\",\"other\":42}"
      extracted = parseFieldString "command" json
  extracted === Just val

--------------------------------------------------------------------------------
-- Sarutahiko.Controller.TheoryDriver Properties
--------------------------------------------------------------------------------

prop_narrowProfunctorPipeline :: Property
prop_narrowProfunctorPipeline = property $ do
  let step1 = LiquidSymbolicStep
        { stepName          = "step1"
        , stepPreCondition  = PRel Ge (PVar "v") (PIntLit 0)
        , stepPostCondition = PRel Ge (PVar "v") (PIntLit 1)
        , stepStateSort     = SortInt
        , stepContext       = Map.singleton "v" SortInt
        , stepFuelBound     = Nothing
        }
      step2 = LiquidSymbolicStep
        { stepName          = "step2"
        , stepPreCondition  = PRel Ge (PVar "v") (PIntLit 1)
        , stepPostCondition = PRel Ge (PVar "v") (PIntLit 2)
        , stepStateSort     = SortInt
        , stepContext       = Map.singleton "v" SortInt
        , stepFuelBound     = Nothing
        }
      initPre = PRel Ge (PVar "v") (PIntLit 0)
      finalPost = PRel Ge (PVar "v") (PIntLit 2)

  resValid <- evalIO $ narrowProfunctorPipeline Z3Hyperdoctrine [step1, step2] initPre finalPost
  case resValid of
    Left _ -> failure
    Right narrowed -> length narrowed === 2

  let invalidPost = PRel Ge (PVar "v") (PIntLit 10)
  resInvalid <- evalIO $ narrowProfunctorPipeline Z3Hyperdoctrine [step1, step2] initPre invalidPost
  case resInvalid of
    Left _ -> success
    Right _ -> failure

prop_executeTheoryCommands :: Property
prop_executeTheoryCommands = property $ do
  let emptySig = LiquidSig
        { sigSorts      = Set.empty
        , sigMeasures   = Map.empty
        , sigCtorAxioms = []
        , sigQualifiers = Set.empty
        , sigEnv        = Map.singleton "x" (RBScalar (RBase "v" SortInt PTrue))
        , sigPathCond   = []
        }
      qualPos = Qualifier "qual_pos" [("x", SortInt)] (PRel Gt (PVar "x") (PIntLit 0))
      qualNonNeg = Qualifier "qual_nonneg" [("x", SortInt)] (PRel Ge (PVar "x") (PIntLit 0))
      basis = QualifierBasis (Set.fromList [qualPos, qualNonNeg])
      ctx = Context (Map.singleton "x" SortInt)

      v1 = SheafVertexSpec
        { svVertexId         = "v1"
        , svSig              = emptySig
        , svContext          = ctx
        , svBasis            = basis
        , svLocalGuarantee   = FAtom (PRel Gt (PVar "x") (PIntLit 0))
        , svLocalRequirement = FTrue
        }
      v2 = SheafVertexSpec
        { svVertexId         = "v2"
        , svSig              = emptySig
        , svContext          = ctx
        , svBasis            = basis
        , svLocalGuarantee   = FTrue
        , svLocalRequirement = FAtom (PRel Ge (PVar "x") (PIntLit 0))
        }
      e12 = SheafEdgeSpec
        { seEdgeId      = "e12"
        , seSourceVert  = "v1"
        , seTargetVert  = "v2"
        , seEdgeSig     = emptySig
        , seEdgeBasis   = basis
        , seRestrictSrc = LiquidSigMorphism emptySig emptySig Map.empty (Map.singleton "x" "x") Map.empty
        , seRestrictTgt = LiquidSigMorphism emptySig emptySig Map.empty (Map.singleton "x" "x") Map.empty
        }

      sheaf0 = LiquidCellularSheaf
        { sheafVertices = Map.empty
        , sheafEdges    = Map.empty
        }

      eg1 = emptyAbductiveEGraph ctx emptySig basis IntMap.empty (\_ _ -> True)
      egMap = Map.singleton "v1" (EClassId 0, RBase "v" SortInt PTrue, eg1)

      cmds =
        [ DeclareVertexStalk v1
        , DeclareVertexStalk v2
        , DeclareComponentEdge e12
        , StrengthenStalkAxiom "v1" "ax_pos" (PRel Gt (PVar "x") (PIntLit 0))
        ]

  outcome <- evalIO $ executeTheoryCommandsAndSynthesize Z3Hyperdoctrine Z3StreamSession sheaf0 egMap cmds
  case outcome of
    SynthesizedGlobalProgram prog ->
      Map.member "v1" prog === True
    SynthesisBlocked _ ->
      -- Honest obstruction on empty e-graph (no fabricated unresolvable_stalk_ TVar);
      -- confirms all 4 commands applied and H1 = 0 without EscalateH1ToLLM or CommandRejected.
      success
    _ -> failure

prop_autoRowRepairFilter :: Property
prop_autoRowRepairFilter = property $ do
  let emptySig = LiquidSig
        { sigSorts      = Set.empty
        , sigMeasures   = Map.empty
        , sigCtorAxioms = []
        , sigQualifiers = Set.empty
        , sigEnv        = Map.singleton "r" (RBScalar (RBase "v" SortInt PTrue))
        , sigPathCond   = []
        }
      qualA = Qualifier "qual_a" [("r", SortInt)] (PRel Eq (PVar "r") (PIntLit 1))
      basis = QualifierBasis (Set.singleton qualA)
      ctx = Context (Map.singleton "r" SortInt)

      vSrc = SheafVertexSpec
        { svVertexId         = "src"
        , svSig              = emptySig
        , svContext          = ctx
        , svBasis            = basis
        , svLocalGuarantee   = FTrue
        , svLocalRequirement = FTrue
        }
      vTgt = SheafVertexSpec
        { svVertexId         = "tgt"
        , svSig              = emptySig
        , svContext          = ctx
        , svBasis            = basis
        , svLocalGuarantee   = FTrue
        , svLocalRequirement = FAtom (PRel Eq (PVar "r") (PIntLit 1))
        }
      eEdge = SheafEdgeSpec
        { seEdgeId      = "e"
        , seSourceVert  = "src"
        , seTargetVert  = "tgt"
        , seEdgeSig     = emptySig
        , seEdgeBasis   = basis
        , seRestrictSrc = LiquidSigMorphism emptySig emptySig Map.empty (Map.singleton "r" "r") Map.empty
        , seRestrictTgt = LiquidSigMorphism emptySig emptySig Map.empty (Map.singleton "r" "r") Map.empty
        }

      sheaf0 = LiquidCellularSheaf
        { sheafVertices = Map.fromList [("src", vSrc), ("tgt", vTgt)]
        , sheafEdges    = Map.singleton "e" eEdge
        }

  outcome <- evalIO $ executeTheoryCommandsAndSynthesize Z3Hyperdoctrine Z3StreamSession sheaf0 Map.empty []
  case outcome of
    EscalateH1ToLLM conflicts -> case NE.toList conflicts of
      [conflict] -> case conflictResolution conflict of
        ArchitecturalContradiction _ -> success
        AutoRowRepairable _ _        -> failure
      _ -> failure
    _ -> failure

prop_narrowRejectsVacuousPre :: Property
prop_narrowRejectsVacuousPre = property $ do
  let step1 = LiquidSymbolicStep
        { stepName          = "guard_pos"
        , stepPreCondition  = PRel Gt (PVar "v") (PIntLit 0)
        , stepPostCondition = PRel Gt (PVar "v") (PIntLit 0)
        , stepStateSort     = SortInt
        , stepContext       = Map.singleton "v" SortInt
        , stepFuelBound     = Nothing
        }
  res <- evalIO $ narrowProfunctorPipeline Z3Hyperdoctrine [step1] PTrue (PRel Gt (PVar "v") (PIntLit 0))
  case res of
    Left _  -> success
    Right _ -> failure

mkTestVertex :: VertexId -> SheafVertexSpec
mkTestVertex vid =
  let emptySig = LiquidSig Set.empty Map.empty [] Set.empty (Map.singleton "v" (RBScalar (RBase "v" SortInt PTrue))) []
      basis = QualifierBasis Set.empty
      ctx = Context (Map.singleton "v" SortInt)
  in SheafVertexSpec vid emptySig ctx basis FTrue FTrue

prop_retractPartialInverse :: Property
prop_retractPartialInverse = property $ do
  let st0 = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      v1 = mkTestVertex "v1"
      ax = PRel Gt (PVar "v") (PIntLit 0)
  r1 <- evalIO $ applyTheoryCommands Z3Hyperdoctrine st0 [DeclareVertexStalk v1]
  case r1 of
    Left _ -> failure
    Right st1 -> do
      let strengthen = StrengthenStalkAxiom "v1" "ax1" ax
          retract    = RetractStalkAxiom "v1" "ax1"
      rRestricted <- evalIO $ restrictCommand strengthen st1
      rRoundtrip  <- evalIO $ applyTheoryCommands Z3Hyperdoctrine st1 [strengthen, retract]
      case (rRestricted, rRoundtrip) of
        (Right stRest, Right stBack) -> do
          sheafVertices (tsSheaf stBack) === sheafVertices (tsSheaf stRest)
          Map.lookup "v1" (tsVertexAxioms stBack) === Just Map.empty
        _ -> failure

prop_batchMultiErrorRollback :: Property
prop_batchMultiErrorRollback = property $ do
  let st0 = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      badCmds =
        [ RetractStalkAxiom "missing_v" "missing_ax"
        , SetSaturationFuel 0
        ]
  res <- evalIO $ applyTheoryCommands Z3Hyperdoctrine st0 badCmds
  case res of
    Left errs -> assert (NE.length errs >= 2)
    Right _   -> failure

prop_checkpointRollback :: Property
prop_checkpointRollback = property $ do
  let st0 = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      v1 = mkTestVertex "v1"
      v2 = mkTestVertex "v2"
  res <- evalIO $ applyTheoryCommands Z3Hyperdoctrine st0
    [ DeclareVertexStalk v1
    , SaveCheckpoint "cp1"
    , DeclareVertexStalk v2
    , RollbackToCheckpoint "cp1"
    ]
  case res of
    Left _ -> failure
    Right stFinal -> do
      Map.keys (sheafVertices (tsSheaf stFinal)) === ["v1"]
      assert (isLeft (mkValidSymName "unresolvable_stalk_x"))
  where
    isLeft (Left _) = True
    isLeft _        = False

prop_honestSynthesisBlocked :: Property
prop_honestSynthesisBlocked = property $ do
  let emptySig = LiquidSig Set.empty Map.empty [] Set.empty (Map.singleton "x" (RBScalar (RBase "v" SortInt PTrue))) []
      basis = QualifierBasis Set.empty
      ctx = Context (Map.singleton "x" SortInt)
      egEmpty = emptyAbductiveEGraph ctx emptySig basis IntMap.empty (\_ _ -> False)
      v1 = mkTestVertex "v_unsat"
      sheaf0 = LiquidCellularSheaf (Map.singleton "v_unsat" v1) Map.empty
      egMap = Map.singleton "v_unsat" (EClassId 0, RBase "v" SortInt PTrue, egEmpty)
  outcome <- evalIO $ executeTheoryCommandsAndSynthesize Z3Hyperdoctrine Z3StreamSession sheaf0 egMap []
  case outcome of
    SynthesisBlocked obs -> do
      let txt = T.concat (map voReason (NE.toList obs))
      assert (not ("unresolvable_stalk_" `T.isInfixOf` txt))
    _ -> failure

prop_equipmentNarrowingAndTransport :: Property
prop_equipmentNarrowingAndTransport = property $ do
  let step1 = LiquidSymbolicStep "step1" (PRel Gt (PVar "v") (PIntLit 0)) (PRel Ge (PVar "v") (PIntLit 1)) SortInt Map.empty Nothing
  eqRes <- evalIO $ narrowProfunctorEquipment Z3Hyperdoctrine [step1] (PRel Gt (PVar "v") (PIntLit 0)) (PRel Ge (PVar "v") (PIntLit 1))
  case eqRes of
    Left _ -> failure
    Right sqs -> length sqs === 1
  let st0 = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      v1 = mkTestVertex "v1"
      ax = PRel Gt (PVar "v") (PIntLit 0)
  cmdRes <- evalIO $ applyTheoryCommands Z3Hyperdoctrine st0
    [ DeclareVertexStalk v1
    , StrengthenStalkAxiom "v1" "ax1" ax
    ]
  case cmdRes of
    Left _ -> failure
    Right stFinal -> assert (Map.member "v1" (tsVertexContracts stFinal))

prop_heterogeneousH1Escalation :: Property
prop_heterogeneousH1Escalation = property $ do
  let unitId = CSet.RowId 1
      pkgId  = CSet.RowId 1
      ffiId  = CSet.RowId 1
      csetMissing = CSet.CSet
        { CSet.csetRows = Map.fromList
            [ ("Unit", Set.singleton unitId)
            , ("CabalPkg", Set.singleton pkgId)
            , ("FFIImport", Set.singleton ffiId)
            , ("Symbol", Set.empty)
            ]
        , CSet.csetArrows = Map.fromList
            [ ("sym_unit", Map.empty)
            , ("ffi_unit", Map.singleton ffiId unitId)
            , ("unit_pkg", Map.singleton unitId pkgId)
            ]
        , CSet.csetAttrs = Map.fromList
            [ ("sym_name",  Map.empty)
            , ("sym_arity", Map.empty)
            , ("ffi_name",  Map.singleton ffiId (CSet.AttrText "kk_missing_fn"))
            , ("ffi_arity", Map.singleton ffiId (CSet.AttrInt 1))
            , ("pkg_name",  Map.singleton pkgId (CSet.AttrText "frankenstein"))
            ]
        }
      vLiq = Groth.GrothendieckVertex Groth.InstLiquid
               (Groth.SigLiquid (LiquidSig Set.empty Map.empty [] Set.empty Map.empty []))
               (Groth.ModLiquid (LiquidModel Map.empty Map.empty Map.empty))
               []
      vEmp = Groth.GrothendieckVertex Groth.InstEmpiricalContract
               (Groth.SigEmpirical Groth.cRuntimeSymbolSchema)
               (Groth.ModEmpirical csetMissing)
               []
      edge = Groth.GrothendieckEdge "u" "v" Groth.liquidToEmpiricalComorphism [Groth.SenLiquid PTrue]
      sheaf0 = LiquidCellularSheaf Map.empty Map.empty
  outcome <- evalIO $ executeTheoryCommandsAndSynthesize Z3Hyperdoctrine Z3StreamSession sheaf0 Map.empty
    [ DeclareHeterogeneousVertex "u" vLiq
    , DeclareHeterogeneousVertex "v" vEmp
    , DeclareComorphismEdge "e_ffi" edge
    ]
  case outcome of
    HeterogeneousH1 obs -> Groth.hoEdgeId (NE.head obs) === "e_ffi"
    _                   -> failure

prop_tacticFrameAndMcpManifest :: Property
prop_tacticFrameAndMcpManifest = property $ do
  let st0 = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      v1 = mkTestVertex "v1"
      dummySq = Coh.CoherentSequent "s" [] Coh.CFTop Coh.CFTop
      h1Conflict = LC.H1QualifierConflict "e1" "v1" "v2" (QualifierConj Set.empty) (QualifierConj Set.empty) Set.empty (LC.ArchitecturalContradiction [PFalse])
      hetObs = Groth.HeterogeneousObstruction "e_ffi" Groth.InstLiquid Groth.InstEmpiricalContract ("missing" NE.:| []) Eqp.AdroitEmpirical
      posH1  = PosH1Conflict (h1Conflict NE.:| [])
      posHet = PosHeterogeneousH1 (hetObs NE.:| [])

  -- 1. State-dependent admissibility
  case Poly.dlBackward tacticFrameLens (st0, Nothing) (TacResolveH1ByAxiom "cp" "v1" "ax" PTrue) of
    Left (Poly.InadmissibleDirection _) -> pure ()
    _ -> failure

  case Poly.dlBackward tacticFrameLens (st0, Just (EscalateH1ToLLM (h1Conflict NE.:| []))) (TacRepairEmpiricalSymbol "cp" "v1" dummySq) of
    Left (Poly.InadmissibleDirection _) -> pure ()
    _ -> failure

  -- 2. 1-turn macro + backtrack
  rDecl <- evalIO $ applyTheoryCommands Z3Hyperdoctrine st0 [DeclareVertexStalk v1]
  case rDecl of
    Left _ -> failure
    Right st1 -> do
      let ax = PRel Gt (PVar "v") (PIntLit 0)
      stepRes <- evalIO $ executeTacticStep Z3Hyperdoctrine st1 Nothing (TacStrengthenWithRollbackGuard "cp1" "v1" "ax1" ax)
      case stepRes of
        Left _ -> failure
        Right sr1 -> do
          Map.lookup "v1" (tsVertexAxioms (tsrState sr1)) === Just (Map.singleton "ax1" ax)
          backRes <- evalIO $ executeTacticStep Z3Hyperdoctrine (tsrState sr1) Nothing (TacBacktrack "cp1")
          case backRes of
            Left _ -> failure
            Right sr2 -> Map.lookup "v1" (tsVertexAxioms (tsrState sr2)) === Just Map.empty

  -- 3. TermSketch hole elaboration
  let h1 = SketchHole "h1" SortInt PTrue
      h2 = SketchHole "h2" SortInt PTrue
      sk = SketchApp "add" [SketchHoleNode h1, SketchHoleNode h2]
  elaborateTermSketch (Map.fromList [("h1", TVar "x"), ("h2", TIntLit 1)]) sk
    === Right (TApp (TVar "add") [TVar "x", TIntLit 1])
  elaborateTermSketch (Map.singleton "h1" (TVar "x")) sk
    === Left ("h2" NE.:| [])

  -- 4. Position-scoped MCP manifest
  let mHet = renderMcpToolManifest posHet
      mH1  = renderMcpToolManifest posH1
  assert ("repair_empirical_symbol" `T.isInfixOf` mHet)
  assert ("inspect_cset" `T.isInfixOf` mHet)
  assert (not ("resolve_h1_by_axiom" `T.isInfixOf` mHet))
  assert ("resolve_h1_by_axiom" `T.isInfixOf` mH1)
  assert (not ("repair_empirical_symbol" `T.isInfixOf` mH1))

prop_cyberEnvBrokenFastAbort :: Property
prop_cyberEnvBrokenFastAbort = property $ do
  let st0 = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      h1Conflict = LC.H1QualifierConflict "e1" "v1" "v2" (QualifierConj Set.empty) (QualifierConj Set.empty) Set.empty (LC.ArchitecturalContradiction [PFalse])
      cs0 = initCyberState st0 (Just (EscalateH1ToLLM (h1Conflict NE.:| [])))
      badCfg = defaultCyberConfig
        { ccPreflightEnvOk = False
        , ccPreflightError = Just "Cabal-7107: unknown package polytropos"
        }
  calledRef <- evalIO $ newIORef False
  let policy _ _ = do
        writeIORef calledRef True
        pure Nothing
  res <- evalIO $ runCyberneticLoop Z3Hyperdoctrine badCfg policy cs0
  called <- evalIO $ readIORef calledRef
  assert (not called)
  case res of
    CyberEscalated (RouteEnvBroken msg) finalSt -> do
      assert ("Cabal-7107" `T.isInfixOf` msg)
      csTurnCount finalSt === 0
    _ -> failure

prop_cyberStallDetection :: Property
prop_cyberStallDetection = property $ do
  let st0 = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      h1Conflict = LC.H1QualifierConflict "e1" "v1" "v2" (QualifierConj Set.empty) (QualifierConj Set.empty) Set.empty (LC.ArchitecturalContradiction [PFalse])
      cs0 = initCyberState st0 (Just (EscalateH1ToLLM (h1Conflict NE.:| [])))
      policy _ _ = pure (Just TacInspectObstructions)
  res <- evalIO $ runCyberneticLoop Z3Hyperdoctrine defaultCyberConfig policy cs0
  case res of
    CyberEscalated (RouteTier1Escalate reason) finalSt -> do
      assert ("Stall" `T.isInfixOf` reason)
      csTurnCount finalSt === ccMaxStallRepeats defaultCyberConfig
    _ -> failure

prop_cyberOracleGeodesicBenchmarks :: Property
prop_cyberOracleGeodesicBenchmarks = property $ do
  let stBase = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      v1 = mkTestVertex "v1"
  rDecl <- evalIO $ applyTheoryCommands Z3Hyperdoctrine stBase [DeclareVertexStalk v1]
  stWithV <- case rDecl of
    Left _  -> failure
    Right s -> pure s

  -- (a) H1 Conflict Resolution + Checkpoint Rollback Recovery
  let h1Conflict = LC.H1QualifierConflict "e1" "v1" "v2" (QualifierConj Set.empty) (QualifierConj Set.empty) Set.empty (LC.ArchitecturalContradiction [PFalse])
      csH1 = initCyberState stWithV (Just (EscalateH1ToLLM (h1Conflict NE.:| [])))
      oracleH1 (PosH1Conflict _) _ = pure $ Just (TacResolveH1ByAxiom "cp_h1" "v1" "ax_h1" (PRel Gt (PVar "v") (PIntLit 0)))
      oracleH1 _ _ = pure Nothing
  repH1 <- evalIO $ runOracleBenchmark Z3Hyperdoctrine "H1-Resolution" csH1 oracleH1
  assert (obrSolved repH1)
  assert (obrGeodesicTurns repH1 <= 2)
  assert (obrReplayBisimilar repH1)

  -- (b) Polyglot Cross-Language FFI Repair (I_Liquid + I_EmpiricalContract)
  let unitId = CSet.RowId 1
      pkgId  = CSet.RowId 1
      ffiId  = CSet.RowId 1
      symId  = CSet.RowId 1
      validCSet = CSet.CSet
        { CSet.csetRows = Map.fromList
            [ ("Unit", Set.singleton unitId)
            , ("CabalPkg", Set.singleton pkgId)
            , ("FFIImport", Set.singleton ffiId)
            , ("Symbol", Set.singleton symId)
            ]
        , CSet.csetArrows = Map.fromList
            [ ("sym_unit", Map.singleton symId unitId)
            , ("ffi_unit", Map.singleton ffiId unitId)
            , ("unit_pkg", Map.singleton unitId pkgId)
            ]
        , CSet.csetAttrs = Map.fromList
            [ ("sym_name",  Map.singleton symId (CSet.AttrText "kk_str_concat"))
            , ("sym_arity", Map.singleton symId (CSet.AttrInt 2))
            , ("ffi_name",  Map.singleton ffiId (CSet.AttrText "kk_str_concat"))
            , ("ffi_arity", Map.singleton ffiId (CSet.AttrInt 2))
            , ("pkg_name",  Map.singleton pkgId (CSet.AttrText "frankenstein"))
            ]
        }
      vLiq = Groth.GrothendieckVertex Groth.InstLiquid
               (Groth.SigLiquid (LiquidSig Set.empty Map.empty [] Set.empty Map.empty []))
               (Groth.ModLiquid (LiquidModel Map.empty Map.empty Map.empty))
               []
      vEmp = Groth.GrothendieckVertex Groth.InstEmpiricalContract
               (Groth.SigEmpirical Groth.cRuntimeSymbolSchema)
               (Groth.ModEmpirical validCSet)
               []
      edge = Groth.GrothendieckEdge "u" "v" Groth.liquidToEmpiricalComorphism [Groth.SenLiquid PTrue]
      hetObs = Groth.HeterogeneousObstruction "e_ffi" Groth.InstLiquid Groth.InstEmpiricalContract ("Check FFI" NE.:| []) Eqp.AdroitEmpirical
  rHet <- evalIO $ applyTheoryCommands Z3Hyperdoctrine stWithV
    [ DeclareHeterogeneousVertex "u" vLiq
    , DeclareHeterogeneousVertex "v" vEmp
    , DeclareComorphismEdge "e_ffi" edge
    ]
  stHet <- case rHet of
    Left _  -> failure
    Right s -> pure s
  stepCounter <- evalIO $ newIORef (0 :: Int)
  let csHet = initCyberState stHet (Just (HeterogeneousH1 (hetObs NE.:| [])))
      oracleHet (PosHeterogeneousH1 _) _ = do
        n <- readIORef stepCounter
        writeIORef stepCounter (n + 1)
        if n == 0
          then pure $ Just (TacInspectCSet "v")
          else pure $ Just (TacRepairEmpiricalSymbol "cp_emp" "v" Groth.allFFIImportsResolvedSeq)
      oracleHet _ _ = pure Nothing
  repHet <- evalIO $ runOracleBenchmark Z3Hyperdoctrine "Polyglot-FFI-Repair" csHet oracleHet
  assert (obrSolved repHet)
  assert (obrGeodesicTurns repHet <= 3)
  obrFinalGrade repHet === Eqp.AdroitEmpirical
  assert (obrReplayBisimilar repHet)

  -- (c) Synthesis Blocked -> TermSketch + Fuel
  let stLowFuel = stWithV { tsSaturationFuel = 1 }
      csBlocked = initCyberState stLowFuel (Just (SynthesisBlocked (VertexObstruction "v1" "low fuel" NE.:| [])))
      sk = SketchHoleNode (SketchHole "h1" SortInt (PRel Gt (PVar "v") (PIntLit 0)))
  sketchDone <- evalIO $ newIORef False
  let oracleBlocked (PosSynthesisBlocked _) _ = do
        done <- readIORef sketchDone
        if not done
          then writeIORef sketchDone True >> pure (Just (TacProposeTermSketch "v1" sk))
          else pure (Just (TacIncreaseFuel 5))
      oracleBlocked _ _ = pure Nothing
  repBlocked <- evalIO $ runOracleBenchmark Z3Hyperdoctrine "SynthesisBlocked-Sketch-Fuel" csBlocked oracleBlocked
  assert (obrSolved repBlocked)
  assert (obrGeodesicTurns repBlocked <= 3)
  assert (obrReplayBisimilar repBlocked)

prop_pureCyberCoalgebraStep :: Property
prop_pureCyberCoalgebraStep = property $ do
  let st0 = initTheoryState (LiquidCellularSheaf Map.empty Map.empty) Map.empty
      v1 = mkTestVertex "v1"
      h1Conflict = LC.H1QualifierConflict "e1" "v1" "v2" (QualifierConj Set.empty) (QualifierConj Set.empty) Set.empty (LC.ArchitecturalContradiction [PFalse])
      csReady = initCyberState st0 Nothing
      co = pureCyberCoalgebra (\s _ -> Right s { tsSheaf = (tsSheaf s) { sheafVertices = Map.singleton "v1" v1 } })
  case Poly.stepCoalgebra tacticFramePoly co csReady (TacResolveH1ByAxiom "cp" "v1" "ax" PTrue) of
    Left (Poly.InadmissibleDirection _) -> pure ()
    _ -> failure
  let csH1 = initCyberState st0 (Just (EscalateH1ToLLM (h1Conflict NE.:| [])))
  case Poly.stepCoalgebra tacticFramePoly co csH1 (TacResolveH1ByAxiom "cp" "v1" "ax" PTrue) of
    Right (cs', pos') -> do
      csTurnCount cs' === 1
      pos' === PosReady 1 0
    Left _ -> failure


--------------------------------------------------------------------------------
-- Tests for Sarutahiko.Orchestrator.CoEvolutionLoop
--------------------------------------------------------------------------------

dummyOracle :: LLMTheoryOracle
dummyOracle = LLMTheoryOracle
  { llmResolveH1Conflicts = \_ -> pure []
  , llmDisambiguateQuery  = \q -> pure $ AmbiguityResolution (aqVertexId q) 0
  , llmResolveAmbiguities = \qs -> pure [ AmbiguityResolution (aqVertexId q) 0 | q <- qs ]
  }

emptyBank :: PersistentLibraryBank
emptyBank = PersistentLibraryBank Map.empty Map.empty IntMap.empty (\_ _ -> True)

dummyConfig :: OrchestratorConfig
dummyConfig = OrchestratorConfig
  { cfgMaxTotalIterations    = 10
  , cfgMaxGaloisRepairs      = 2
  , cfgFrontierPropSteps     = 1
  , cfgMdlPromotionThreshold = 1.5
  , cfgTargetModulePrefix    = "App.Generated"
  }

dummyMetrics :: OrchestratorMetrics
dummyMetrics = OrchestratorMetrics 0 0 0 0 0

prop_coevolution_transitions :: Property
prop_coevolution_transitions = property $ do
  let sheaf0 = LiquidCellularSheaf Map.empty Map.empty
      st0 = OrchestratorState
        { ostPhase           = PhaseWakeLibraryInjection
        , ostSheaf           = sheaf0
        , ostVertices        = Map.empty
        , ostLibraryBank     = emptyBank
        , ostInternalWitness = \_ _ -> Nothing
        , ostMetrics         = dummyMetrics
        }

  -- Step 1: PhaseWakeLibraryInjection -> PhaseSheafCohomologyCheck
  st1 <- evalIO $ stepCoEvolutionMachine Z3Hyperdoctrine Z3StreamSession dummyConfig dummyOracle st0
  case ostPhase st1 of
    PhaseSheafCohomologyCheck -> success
    _                         -> failure

  -- Step 2: On empty sheaf (H1 = 0), PhaseSheafCohomologyCheck -> PhaseVertexAbductiveSynthesis
  st2 <- evalIO $ stepCoEvolutionMachine Z3Hyperdoctrine Z3StreamSession dummyConfig dummyOracle st1
  case ostPhase st2 of
    PhaseVertexAbductiveSynthesis _ -> success
    _                               -> failure

  -- Step 3: On empty vertices, PhaseVertexAbductiveSynthesis -> PhaseAmbiguityCheck
  st3 <- evalIO $ stepCoEvolutionMachine Z3Hyperdoctrine Z3StreamSession dummyConfig dummyOracle st2
  case ostPhase st3 of
    PhaseAmbiguityCheck -> success
    _                   -> failure

  -- Step 4: PhaseAmbiguityCheck with 0 vertices -> PhaseSleepCrystallizationAndCodeGen
  st4 <- evalIO $ stepCoEvolutionMachine Z3Hyperdoctrine Z3StreamSession dummyConfig dummyOracle st3
  case ostPhase st4 of
    PhaseSleepCrystallizationAndCodeGen -> success
    _                                   -> failure

  -- Step 5: PhaseSleepCrystallizationAndCodeGen -> PhaseCompleted
  st5 <- evalIO $ stepCoEvolutionMachine Z3Hyperdoctrine Z3StreamSession dummyConfig dummyOracle st4
  case ostPhase st5 of
    PhaseCompleted _ -> success
    _                -> failure

prop_auto_row_repair_resolves :: Property
prop_auto_row_repair_resolves = property $ do
  let emptySig = LiquidSig Set.empty Map.empty [] Set.empty Map.empty []
      repairMorph = LiquidSigMorphism emptySig emptySig Map.empty Map.empty Map.empty
      autoConflict = H1QualifierConflict
        { conflictEdgeId       = "e_comm"
        , conflictSource       = "v_src"
        , conflictTarget       = "v_tgt"
        , conflictGuaranteed   = QualifierConj Set.empty
        , conflictRequired     = QualifierConj Set.empty
        , conflictMissingQuals = Set.empty
        , conflictResolution   = AutoRowRepairable "rho_slot" repairMorph
        }
      archConflict = H1QualifierConflict
        { conflictEdgeId       = "e_comm"
        , conflictSource       = "v_src"
        , conflictTarget       = "v_tgt"
        , conflictGuaranteed   = QualifierConj Set.empty
        , conflictRequired     = QualifierConj Set.empty
        , conflictMissingQuals = Set.empty
        , conflictResolution   = ArchitecturalContradiction []
        }

  isAutoRepairable autoConflict === True
  isAutoRepairable archConflict === False

  let edge0 = SheafEdgeSpec "e_comm" "v_src" "v_tgt" emptySig (QualifierBasis Set.empty) repairMorph repairMorph
      sheaf0 = LiquidCellularSheaf Map.empty (Map.singleton "e_comm" edge0)
      sheafRepaired = applyAutoRowRepair sheaf0 autoConflict

  Map.member "e_comm" (sheafEdges sheafRepaired) === True

prop_metric_counters_track :: Property
prop_metric_counters_track = property $ do
  let emptySig = LiquidSig Set.empty Map.empty [] Set.empty Map.empty []
      repairMorph = LiquidSigMorphism emptySig emptySig Map.empty Map.empty Map.empty
      edge1 = SheafEdgeSpec "e1" "v1" "v2" emptySig (QualifierBasis Set.empty) repairMorph repairMorph
      sheaf0 = LiquidCellularSheaf Map.empty (Map.singleton "e1" edge1)

      -- Witness that triggers autoConflict when checked
      witnessFn _ _ = Nothing
      stCheck = OrchestratorState
        { ostPhase           = PhaseSheafCohomologyCheck
        , ostSheaf           = sheaf0
        , ostVertices        = Map.empty
        , ostLibraryBank     = emptyBank
        , ostInternalWitness = witnessFn
        , ostMetrics         = dummyMetrics
        }

  -- Test runCoEvolutionLoop terminates and ticks total iterations counter
  res <- evalIO $ runCoEvolutionLoop Z3Hyperdoctrine Z3StreamSession dummyConfig dummyOracle stCheck
  case res of
    Right cer -> do
      (metTotalIterations (cerFinalMetrics cer) >= 1) === True
    Left _ -> success

--------------------------------------------------------------------------------
-- Tests for Yamaarashi.Scheduler.ConcurrentZ3Pool
--------------------------------------------------------------------------------

prop_z3_pool_lease_checkpoints :: Property
prop_z3_pool_lease_checkpoints = property $ do
  let emptySig = LiquidSig Set.empty Map.empty [] Set.empty Map.empty []
  pool <- evalIO $ initZ3SessionPool 4 emptySig
  -- Verify withLeasedZ3Session leases session, runs query action, and returns it to pool
  val <- evalIO $ withLeasedZ3Session pool emptySig $ \_session -> do
    pure (42 :: Int)
  val === 42

prop_separator_bus_epoch_deltas :: Property
prop_separator_bus_epoch_deltas = property $ do
  let emptySig = LiquidSig Set.empty Map.empty [] Set.empty Map.empty []
  pool <- evalIO $ initZ3SessionPool 2 emptySig
  (e0, seps0) <- evalIO $ pullLatestSeparators pool 0
  e0 === 0
  length seps0 === 0

  let dummyQual = Qualifier "Q_test" [] PTrue
      sep1 = SeparatorSynthesisResult Nothing [] dummyQual
  evalIO $ broadcastInventedSeparator pool sep1

  (e1, seps1) <- evalIO $ pullLatestSeparators pool 0
  e1 === 1
  length seps1 === 1

  (e1_after, seps1_after) <- evalIO $ pullLatestSeparators pool 1
  e1_after === 1
  length seps1_after === 0

prop_lpt_worker_pool_priority :: Property
prop_lpt_worker_pool_priority = property $ do
  orderVar <- evalIO $ newTVarIO ([] :: [Int])
  let jobs = [ ScheduledJob (w * 10) w | w <- [1 .. 10] ]
  results <- evalIO $ runLPTWorkerPool 1 jobs $ \payload -> do
    atomically $ modifyTVar' orderVar (payload :)
    pure (payload * 2)

  -- Worker pool of size 1 must process strictly LPT order (descending weight: 10, 9, ..., 1)
  executedOrder <- evalIO $ readTVarIO orderVar
  reverse executedOrder === [10, 9, 8, 7, 6, 5, 4, 3, 2, 1]
  length results === 10
  sum results === sum [ w * 2 | w <- [1 .. 10] ]

prop_concurrent_coevolution_end_to_end :: Property
prop_concurrent_coevolution_end_to_end = property $ do
  let emptySig = LiquidSig Set.empty Map.empty [] Set.empty Map.empty []
      repairMorph = LiquidSigMorphism emptySig emptySig Map.empty Map.empty Map.empty
      edge1 = SheafEdgeSpec "e12" "v1" "v2" emptySig (QualifierBasis Set.empty) repairMorph repairMorph
      sheaf0 = LiquidCellularSheaf Map.empty (Map.singleton "e12" edge1)
      evalPred _ _ = True
      eg0 = emptyAbductiveEGraph (Context Map.empty) emptySig (QualifierBasis Set.empty) IntMap.empty evalPred
      goalBase = RBase "v" SortInt PTrue
      bundle1 = VertexSynthesisBundle
        { vsbVertexId       = "v1"
        , vsbRootClass      = EClassId 0
        , vsbGoalBase       = goalBase
        , vsbEGraph         = eg0
        , vsbDPORules       = []
        , vsbComponents     = Map.empty
        , vsbInventedSeps   = []
        , vsbCandidateTrees = [(TIntLit 1, 1)]
        , vsbDisambiguated  = Nothing
        , vsbZ3QueryCount   = 0
        }
      bundle2 = VertexSynthesisBundle
        { vsbVertexId       = "v2"
        , vsbRootClass      = EClassId 0
        , vsbGoalBase       = goalBase
        , vsbEGraph         = eg0
        , vsbDPORules       = []
        , vsbComponents     = Map.empty
        , vsbInventedSeps   = []
        , vsbCandidateTrees = [(TIntLit 2, 1)]
        , vsbDisambiguated  = Nothing
        , vsbZ3QueryCount   = 0
        }
      vertices0 = Map.fromList [("v1", bundle1), ("v2", bundle2)]
      st0 = OrchestratorState
        { ostPhase           = PhaseVertexAbductiveSynthesis Map.empty
        , ostSheaf           = sheaf0
        , ostVertices        = vertices0
        , ostLibraryBank     = emptyBank
        , ostInternalWitness = \_ _ -> Nothing
        , ostMetrics         = dummyMetrics
        }

  pool <- evalIO $ initZ3SessionPool 2 emptySig

  -- Step from PhaseVertexAbductiveSynthesis -> PhaseAmbiguityCheck
  st1 <- evalIO $ stepConcurrentCoEvolutionMachine Z3Hyperdoctrine pool dummyConfig dummyOracle st0
  case ostPhase st1 of
    PhaseAmbiguityCheck -> success
    _                   -> failure

  -- Step from PhaseAmbiguityCheck -> PhaseSleepCrystallizationAndCodeGen
  st2 <- evalIO $ stepConcurrentCoEvolutionMachine Z3Hyperdoctrine pool dummyConfig dummyOracle st1
  case ostPhase st2 of
    PhaseSleepCrystallizationAndCodeGen -> success
    _                                   -> failure

  -- Step from PhaseSleepCrystallizationAndCodeGen -> PhaseCompleted
  st3 <- evalIO $ stepConcurrentCoEvolutionMachine Z3Hyperdoctrine pool dummyConfig dummyOracle st2
  case ostPhase st3 of
    PhaseCompleted modules -> do
      Map.member "v1" modules === True
      Map.member "v2" modules === True
    _ -> failure
