{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.STM (atomically, writeTVar)
import Control.Exception (SomeException, finally, try)
import Control.Monad (forM_, unless, when)
import qualified Data.ByteString.Char8 as BSC
import Data.IORef
import Data.List (isInfixOf)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Hedgehog
import qualified Hedgehog.Gen as Gen
import qualified Hedgehog.Range as Range
import System.Directory
  ( createDirectoryIfMissing
  , doesFileExist
  , getTemporaryDirectory
  , removeDirectoryRecursive
  , removeFile
  )
import System.FilePath ((</>))
import System.IO (hClose, openTempFile)
import System.Posix.Files (setFileMode)
import System.Process.Typed (proc)
import GHC.IO.Encoding (setLocaleEncoding, utf8)
import Test.Tasty
import Test.Tasty.Hedgehog
import Utai (Message (..), Role (..))
import Yamaarashi.Flow
import qualified Yamaarashi.Flow.PacketCodec as PacketCodec
import qualified Yamaarashi.Flow.Process as Proc
import qualified Yamaarashi.Flow.Router as Router
import qualified Yamaarashi.Flow.WorkDAG as WorkDAG
import qualified Data.ByteString.Lazy as BSL
import qualified Data.Text.Encoding as TE
import qualified Yamaarashi.Daemon.Control as Ctl
import qualified Yamaarashi.Daemon.Store as Store
import ExtraSpecs (extraSpecs)

main :: IO ()
main = setLocaleEncoding utf8 >> defaultMain tests

tests :: TestTree
tests = testGroup "Yamaarashi Flow Scheduler" $
  [ testProperty "Mid-run resumption: pre-cached A & B skipped, only C runs" prop_resumption
  , testProperty "Early cutoff: identical output hash prunes downstream nodes" prop_early_cutoff
  , testProperty "Dependency change: changed output forces downstream re-execution" prop_dependency_change
  , testProperty "Cycle detection: cyclic graph rejected before execution" prop_cycle_detection
  , testProperty "Kanban board: pure projection tracks lifecycle and attempts" prop_kanban_lifecycle_projection
  , testProperty "Kanban board: ASCII rendering formats columns with cards" prop_kanban_ascii_rendering
  , testProperty "Task ledger: direct-sqlite event append and ordered retrieval" prop_task_ledger_direct_sqlite
  , testProperty "Task ledger: database vacuum cleans up storage" prop_task_ledger_vacuum
  , testProperty "AF_UNIX daemon RPC roundtrip, live mutation, and immutable running rejection" prop_control_af_unix_roundtrip_and_lifecycle
  , testProperty "Pure DAG renderers produce ASCII tree and Graphviz DOT with semantic colors" prop_pure_dag_renderers
  , testProperty "Daemon end-to-end worker execution, triage inbox digest, and status rendering" prop_control_daemon_worker_execution
  , testProperty "Daemon worker cancellation preserves StateCanceled with zero triage digest" prop_control_cancel_preserves_canceled
  , testProperty "Worker systemd scope wrapper resolves binary and scope arguments" prop_control_wrap_with_systemd
  , testProperty "CLI daemon args parsing obeys options" prop_cli_parse_daemon_args
  , testProperty "Executor telemetry migration is idempotent and aggregates origins + JSON" prop_telemetry_migration_and_roundtrip
  , testProperty "Static bypass guard enforces strict-executor and allow-static-override" prop_static_bypass_guard
  , testProperty "Commit trailer formatter emits dynamic trailers without hardcoded stale model" prop_commit_trailers_dynamic
  , testProperty "Router Level-1 openrouter:free 429 locks out OpenRouter while keeping Kilo & Ollama" prop_router_level1_lockout
  , testProperty "Router Level-2 model 429 locks out only that model on same gateway" prop_router_level2_isolation
  , testProperty "Router FAIL_EMPTY_200 and 403 classify as quarantine" prop_router_quarantine_classification
  , testProperty "Router airgap packet excludes logs_for_training models" prop_router_airgap_exclusion
  , testProperty "Router UCB scorer ranks high-pass above failing while exploring T=0" prop_router_ucb_scoring
  , testProperty "Telemetry distinguishes 100% attempt share from 0% completion rate" prop_telemetry_attempt_vs_completion
  , testProperty "Router systems-typed quality floor keeps cogito:3b behind >=0.50 models" prop_router_quality_floor
  , testProperty "Router catalog-import clears stale http_unavailable_401 on fresh PASS_TOOL" prop_router_clears_stale_401
  , testProperty "Telemetry timeout/error row preserves wall_ms > 0" prop_telemetry_timeout_wall_ms
  , testProperty "Trace classifier distinguishes turn1_http_stall from mcp_tool_friction" prop_trace_classifier
  , testProperty "Malformed patch (bare @@) returns failure in < 2s without hanging on stdin" prop_malformed_patch_no_hang
  , testProperty "runBoundedProc kills sleeping child process group on timeout and abort in < 5s" prop_bounded_proc_group_kill
  , testProperty "Tier-0 admission gate rejects >80 KB prompt in 0 turns with NEEDS_SUBDIVISION and undead state" prop_tier0_oversized_admission
  , testProperty "WorkDAG abort -> undead blocks downstream, revive -> pending, replace splices [A->B->C] & rejects invalid transitions" prop_workdag_abort_revive_replace
  , testProperty "DirectDiffPrompt forbids interactive tool directives, RoleSystem separates diff protocol, and NEEDS_SUBDIVISION prefix is unique" prop_direct_diff_prompt_and_rolesystem
  ] ++ extraSpecs

-- | 3-step pipeline: nodeA -> nodeB -> nodeC
nodeA, nodeB, nodeC :: TaskNode
nodeA = TaskNode (TaskId "nodeA") "Step A" Deterministic Set.empty (Just (VFSLocation "$_/stepA"))
nodeB = TaskNode (TaskId "nodeB") "Step B" Deterministic (Set.singleton (TaskId "nodeA")) (Just (VFSLocation "$_/stepB"))
nodeC = TaskNode (TaskId "nodeC") "Step C" Deterministic (Set.singleton (TaskId "nodeB")) (Just (VFSLocation "$_/stepC"))

pipelineGraph :: TaskGraph
pipelineGraph = buildGraph [nodeA, nodeB, nodeC]

prop_resumption :: Property
prop_resumption = property $ do
  -- Track which nodes actually ran
  executedNodesRef <- evalIO $ newIORef ([] :: [TaskId])

  -- Initial store simulating a run interrupted after nodeB
  let initialStore = SchedulerStore $ Map.fromList
        [ ( TaskId "nodeA"
          , TaskResultRecord Executed "hashA" "outputA"
          )
        , ( TaskId "nodeB"
          , TaskResultRecord Executed "hashB" "outputB"
          )
        ]

      runner node = do
        modifyIORef executedNodesRef (nodeId node :)
        pure ("output_" <> BSC.pack (show (nodeId node)), "hash_" <> BSC.pack (show (nodeId node)))

  eResult <- evalIO $ runTaskGraph runner pipelineGraph initialStore
  case eResult of
    Left err -> do
      annotateShow err
      failure
    Right (results, finalStore) -> do
      executedNodes <- evalIO $ readIORef executedNodesRef

      -- Only nodeC should have been executed!
      executedNodes === [TaskId "nodeC"]

      -- nodeA and nodeB were skipped; nodeC was executed
      (resultStatus <$> Map.lookup (TaskId "nodeA") results) === Just Skipped
      (resultStatus <$> Map.lookup (TaskId "nodeB") results) === Just Skipped
      (resultStatus <$> Map.lookup (TaskId "nodeC") results) === Just Executed

      -- Final store contains all three nodes
      Map.member (TaskId "nodeA") (unStore finalStore) === True
      Map.member (TaskId "nodeB") (unStore finalStore) === True
      Map.member (TaskId "nodeC") (unStore finalStore) === True

prop_early_cutoff :: Property
prop_early_cutoff = property $ do
  -- First run: all 3 nodes execute
  executed1Ref <- evalIO $ newIORef ([] :: [TaskId])
  let runner1 node = do
        modifyIORef executed1Ref (nodeId node :)
        pure ("payload_" <> BSC.pack (show (nodeId node)), "hash_" <> BSC.pack (show (nodeId node)))

  eResult1 <- evalIO $ runTaskGraph runner1 pipelineGraph emptyStore
  case eResult1 of
    Left err -> do
      annotateShow err
      failure
    Right (results1, store1) -> do
      executed1 <- evalIO $ readIORef executed1Ref
      length executed1 === 3
      (resultStatus <$> Map.lookup (TaskId "nodeA") results1) === Just Executed
      (resultStatus <$> Map.lookup (TaskId "nodeB") results1) === Just Executed
      (resultStatus <$> Map.lookup (TaskId "nodeC") results1) === Just Executed

      -- Second run: nodeA is externally dirtied, but yields IDENTICAL hash!
      executed2Ref <- evalIO $ newIORef ([] :: [TaskId])
      let isDirtyA node = nodeId node == TaskId "nodeA"
          runner2 node = do
            modifyIORef executed2Ref (nodeId node :)
            -- Produces the same hash as run 1!
            pure ("payload_" <> BSC.pack (show (nodeId node)), "hash_" <> BSC.pack (show (nodeId node)))

      eResult2 <- evalIO $ runTaskGraphEx isDirtyA runner2 pipelineGraph store1
      case eResult2 of
        Left err2 -> do
          annotateShow err2
          failure
        Right (results2, _) -> do
          executed2 <- evalIO $ readIORef executed2Ref

          -- Only nodeA executed! nodeB and nodeC were pruned by early cutoff!
          executed2 === [TaskId "nodeA"]
          (resultStatus <$> Map.lookup (TaskId "nodeA") results2) === Just Executed
          (resultStatus <$> Map.lookup (TaskId "nodeB") results2) === Just Skipped
          (resultStatus <$> Map.lookup (TaskId "nodeC") results2) === Just Skipped

prop_dependency_change :: Property
prop_dependency_change = property $ do
  -- Run 1: establish baseline
  let runner1 node = pure ("payload_" <> BSC.pack (show (nodeId node)), "hash_" <> BSC.pack (show (nodeId node)))
  Right (_, store1) <- evalIO $ runTaskGraph runner1 pipelineGraph emptyStore

  -- Run 2: nodeA is dirtied and produces a DIFFERENT hash, causing nodeB to also produce a different hash
  executedRef <- evalIO $ newIORef ([] :: [TaskId])
  let isDirtyA node = nodeId node == TaskId "nodeA"
      runner2 node = do
        modifyIORef executedRef (nodeId node :)
        pure ("new_payload_" <> BSC.pack (show (nodeId node)), "new_hash_" <> BSC.pack (show (nodeId node)))

  Right (results2, _) <- evalIO $ runTaskGraphEx isDirtyA runner2 pipelineGraph store1
  executed <- evalIO $ readIORef executedRef

  -- All 3 nodes had to re-execute because outputs cascaded
  length executed === 3
  (resultStatus <$> Map.lookup (TaskId "nodeA") results2) === Just Executed
  (resultStatus <$> Map.lookup (TaskId "nodeB") results2) === Just Executed
  (resultStatus <$> Map.lookup (TaskId "nodeC") results2) === Just Executed

prop_cycle_detection :: Property
prop_cycle_detection = property $ do
  let cyclicA = TaskNode (TaskId "cA") "cA" Deterministic (Set.singleton (TaskId "cB")) Nothing
      cyclicB = TaskNode (TaskId "cB") "cB" Deterministic (Set.singleton (TaskId "cA")) Nothing
      cyclicGraph = buildGraph [cyclicA, cyclicB]

  eResult <- evalIO $ runTaskGraph (\_ -> pure ("x", "h")) cyclicGraph emptyStore
  case eResult of
    Left err -> err === "Cycle detected in task graph"
    Right _  -> failure

prop_kanban_lifecycle_projection :: Property
prop_kanban_lifecycle_projection = property $ do
  taskId <- forAll $ Gen.text (Range.linear 3 15) Gen.alphaNum
  attempts <- forAll $ Gen.int (Range.linear 1 5)

  let mkEvents 0 = [ (taskId, "TASK_ENQUEUED", "Enqueued") ]
      mkEvents n = concat
        [ [ (taskId, "TASK_ENQUEUED", "Enqueued") ]
        , concat [ [ (taskId, "STEP_STARTED", "Start attempt " <> T.pack (show i))
                   , (taskId, "VERIFICATION_STARTED", "Verify " <> T.pack (show i))
                   , (taskId, "STEP_FAILED", "Failed " <> T.pack (show i))
                   ]
                 | i <- [1 .. (n - 1)]
                 ]
        , [ (taskId, "STEP_STARTED", "Start attempt " <> T.pack (show n))
          , (taskId, "VERIFICATION_STARTED", "Verify " <> T.pack (show n))
          , (taskId, "TASK_COMPLETED", "Success")
          ]
        ]

  let events = mkEvents attempts
      board = projectKanban events
      mCard = Map.lookup taskId (kbCards board)

  case mCard of
    Nothing -> failure
    Just card -> do
      kcTaskId card === taskId
      kcColumn card === ColDone
      kcAttempts card === attempts
      kcLastEvent card === "TASK_COMPLETED"

prop_task_ledger_direct_sqlite :: Property
prop_task_ledger_direct_sqlite = property $ do
  taskId <- forAll $ Gen.text (Range.linear 3 15) Gen.alphaNum
  payload1 <- forAll $ Gen.text (Range.linear 5 30) Gen.alphaNum
  payload2 <- forAll $ Gen.text (Range.linear 5 30) Gen.alphaNum

  rows <- evalIO $ do
    tmpDir <- getTemporaryDirectory
    (tmpFile, h) <- openTempFile tmpDir "ledger-test-.db"
    hClose h
    let cleanup = do
          _ <- try @SomeException (removeFile tmpFile)
          _ <- try @SomeException (removeFile (tmpFile <> "-wal"))
          _ <- try @SomeException (removeFile (tmpFile <> "-shm"))
          pure ()
    (`finally` cleanup) $ do
      initTaskLedger tmpFile
      logTaskEvent tmpFile taskId "TASK_STARTED" payload1
      logTaskEvent tmpFile taskId "TASK_COMPLETED" payload2
      readTaskEvents tmpFile taskId

  length rows === 2
  case rows of
    [(_, t1, ev1, p1), (_, t2, ev2, p2)] -> do
      t1 === taskId
      ev1 === "TASK_STARTED"
      p1 === payload1
      t2 === taskId
      ev2 === "TASK_COMPLETED"
      p2 === payload2
    _ -> failure

prop_kanban_ascii_rendering :: Property
prop_kanban_ascii_rendering = property $ do
  taskId <- forAll $ Gen.text (Range.linear 3 15) Gen.alphaNum
  let events =
        [ (taskId, "TASK_STARTED", "started")
        , (taskId, "STEP_STARTED", "attempt 1")
        , (taskId, "VERIFICATION_PASSED", "verified")
        , (taskId, "TASK_COMPLETED", "done")
        ]
      board = projectKanban events
      ascii = renderKanbanAscii board
  assert ("=== DONE" `T.isInfixOf` ascii)
  assert (taskId `T.isInfixOf` ascii)
  assert ("[attempts: 1, last: TASK_COMPLETED]" `T.isInfixOf` ascii)

prop_task_ledger_vacuum :: Property
prop_task_ledger_vacuum = property $ do
  taskId <- forAll $ Gen.text (Range.linear 3 15) Gen.alphaNum
  payload <- forAll $ Gen.text (Range.linear 5 30) Gen.alphaNum
  res <- evalIO $ do
    tmpDir <- getTemporaryDirectory
    (tmpFile, h) <- openTempFile tmpDir "ledger-vacuum-test-.db"
    hClose h
    let cleanup = do
          _ <- try @SomeException (removeFile tmpFile)
          _ <- try @SomeException (removeFile (tmpFile <> "-wal"))
          _ <- try @SomeException (removeFile (tmpFile <> "-shm"))
          pure ()
    (`finally` cleanup) $ do
      initTaskLedger tmpFile
      logTaskEvent tmpFile taskId "TASK_STARTED" payload
      vacuumTaskLedger tmpFile
      readTaskEvents tmpFile taskId
  length res === 1

---------------------------------------------------------------------------------
-- AF_UNIX Daemon Control & DAG Properties (TP-YAMA-Q02-004)
---------------------------------------------------------------------------------

prop_pure_dag_renderers :: Property
prop_pure_dag_renderers = property $ do
  let p1 = Store.PacketRecord "PKT-001" "ARC-1" "CAMP-1" "." "p1.json" "{}" 5 4 Store.StatePending "Impl" Nothing 0 1 Nothing []
      p2 = Store.PacketRecord "PKT-002" "ARC-1" "CAMP-1" "." "p2.json" "{}" 5 4 Store.StateRunning "Impl" (Just 123) 0 1 Nothing ["PKT-001"]
      p3 = Store.PacketRecord "PKT-003" "ARC-1" "CAMP-1" "." "p3.json" "{}" 5 4 Store.StateBlockedTriage "Impl" Nothing 1 1 Nothing ["PKT-002"]
      p4 = Store.PacketRecord "PKT-004" "ARC-1" "CAMP-1" "." "p4.json" "{}" 5 4 Store.StateCompleted "Impl" Nothing 0 1 Nothing []
      pkts = [p1, p2, p3, p4]

      ascii = Ctl.renderDagAscii pkts
  assert ("=== Yamaarashi WorkDAG State ===" `T.isInfixOf` ascii)
  assert ("[READY]" `T.isInfixOf` ascii)
  assert ("[RUNNING]" `T.isInfixOf` ascii)
  assert ("[BLOCKED_TRIAGE]" `T.isInfixOf` ascii)
  assert ("[COMPLETED]" `T.isInfixOf` ascii)

  let dot = Ctl.renderDagDot pkts
  assert ("digraph YamaarashiWorkDAG {" `T.isInfixOf` dot)
  assert ("#fff275" `T.isInfixOf` dot)
  assert ("#ff7b72" `T.isInfixOf` dot)
  assert ("#7ee787" `T.isInfixOf` dot)
  assert ("\"PKT-001\" -> \"PKT-002\";" `T.isInfixOf` dot)

prop_control_af_unix_roundtrip_and_lifecycle :: Property
prop_control_af_unix_roundtrip_and_lifecycle = property $ do
  tmpRoot <- evalIO getTemporaryDirectory
  t <- forAll $ Gen.int (Range.linear 1000 999999)
  let testDir = tmpRoot </> ("yama-ctl-test-" ++ show t)
      sockPath = testDir </> "ctl.sock"
      dbPath = testDir </> "events.sqlite3"
      pktPath1 = testDir </> "PKT-01.json"
      pktPath2 = testDir </> "PKT-01-v2.json"
      pktPathArc = testDir </> "PKT-CUSTOM-ARC.json"

  evalIO $ createDirectoryIfMissing True testDir
  evalIO $ writeFile pktPath1 "{\"schemaVersion\":\"3.0.0\",\"id\":\"PKT-01\",\"title\":\"Test Packet\"}"
  evalIO $ writeFile pktPath2 "{\"schemaVersion\":\"3.0.0\",\"id\":\"PKT-01\",\"title\":\"Test Packet Updated\"}"
  evalIO $ writeFile pktPathArc "{\"schemaVersion\":\"3.0.0\",\"id\":\"PKT-CUSTOM-ARC\",\"arcId\":\"ARC-CUSTOM-EXPLICIT\",\"title\":\"Custom Arc Packet\"}"

  let cfg = Ctl.DaemonConfig
        { Ctl.dcSocketPath = Just sockPath
        , Ctl.dcDbPath     = dbPath
        , Ctl.dcMplCap     = 4
        , Ctl.dcMode       = "interactive"
        , Ctl.dcOnce       = False
        , Ctl.dcNoSystemd  = True
        , Ctl.dcWorkerCmd  = Just "true"
        }

  daemonTidRef <- evalIO $ newIORef Nothing
  let cleanup = do
        mTid <- readIORef daemonTidRef
        forM_ mTid killThread
        _ <- try @SomeException (removeDirectoryRecursive testDir)
        pure ()

  evalIO $ (`finally` cleanup) $ do
    -- 1. Fork daemon in background
    tid <- forkIO $ Ctl.runDaemonServer cfg
    writeIORef daemonTidRef (Just tid)

    -- 2. Wait up to 1 second for socket to appear
    let waitSock (n :: Int) = do
          ex <- doesFileExist sockPath
          if ex || n <= 0
            then pure ()
            else threadDelay 50000 >> waitSock (n - 1)
    waitSock 20

    -- 3. Ping
    rPing <- Ctl.sendControlReq sockPath Ctl.ReqPing
    case rPing of
      Right Ctl.RespPong -> pure ()
      _                  -> error "Expected RespPong"

    -- 4. Submit
    rSub <- Ctl.sendControlReq sockPath (Ctl.ReqSubmit pktPath1)
    case rSub of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Expected RespOk on submit"

    rSubArc <- Ctl.sendControlReq sockPath (Ctl.ReqSubmit pktPathArc)
    case rSubArc of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Expected RespOk on submit with explicit arcId"

    -- 5. Status
    rStat <- Ctl.sendControlReq sockPath (Ctl.ReqStatus False True)
    case rStat of
      Right (Ctl.RespStatus st) ->
        if "PKT-01" `T.isInfixOf` st
          then pure ()
          else error "Expected PKT-01 in status"
      _ -> error "Expected RespStatus"

    -- 6. Reprioritize
    rPrio <- Ctl.sendControlReq sockPath (Ctl.ReqReprioritize "packet" "PKT-01" 9)
    case rPrio of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Expected RespOk on reprioritize"

    -- 7. Edit pending packet
    rEdit <- Ctl.sendControlReq sockPath (Ctl.ReqEditPacket "PKT-01" pktPath2)
    case rEdit of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Expected RespOk on edit pending"

    -- 8. Reject edit on running packet with ERR_IMMUTABLE_RUNNING
    Store.setPacketState dbPath "PKT-01" Store.StateRunning

    rEditRunning <- Ctl.sendControlReq sockPath (Ctl.ReqEditPacket "PKT-01" pktPath2)
    case rEditRunning of
      Right (Ctl.RespError err) ->
        if "ERR_IMMUTABLE_RUNNING" `T.isInfixOf` err
          then pure ()
          else error ("Expected ERR_IMMUTABLE_RUNNING, got: " ++ T.unpack err)
      _ -> error "Expected RespError on running edit"

    -- 9. Pause
    rPause <- Ctl.sendControlReq sockPath (Ctl.ReqPause "packet" "PKT-01")
    case rPause of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Expected RespOk on pause"

    -- 10. Set MPL
    rMpl <- Ctl.sendControlReq sockPath (Ctl.ReqSetMpl 8)
    case rMpl of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Expected RespOk on set-mpl"

    -- 11. Drain
    rDrain <- Ctl.sendControlReq sockPath Ctl.ReqDrain
    case rDrain of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Expected RespOk on drain"

prop_cli_parse_daemon_args :: Property
prop_cli_parse_daemon_args = property $ do
  mpl <- forAll $ Gen.int (Range.linear 1 64)
  let cfg = Ctl.parseDaemonArgs ["--socket", "/tmp/sock", "--mpl", show mpl, "--once", "--no-systemd"] Ctl.defaultDaemonConfig
  Ctl.dcSocketPath cfg === Just "/tmp/sock"
  Ctl.dcMplCap cfg === mpl
  Ctl.dcOnce cfg === True
  Ctl.dcNoSystemd cfg === True

prop_control_daemon_worker_execution :: Property
prop_control_daemon_worker_execution = withTests 5 $ property $ do
  tmpRoot <- evalIO getTemporaryDirectory
  t <- forAll $ Gen.int (Range.linear 1000 999999)
  let testDir = tmpRoot </> ("yama-daemon-e2e-" ++ show t)
      sockPath = testDir </> "daemon.sock"
      dbPath = testDir </> "repo" </> ".yamaarashi" </> "events.sqlite3"
      workerScript = testDir </> "worker.sh"
      passPktPath = testDir </> "PKT-PASS.json"
      failPktPath = testDir </> "PKT-FAIL.json"

  evalIO $ do
    createDirectoryIfMissing True (testDir </> "repo" </> ".yamaarashi")
    writeFile workerScript $ unlines
      [ "#!/usr/bin/env bash"
      , "target=\"${1:-}\""
      , "case \"$target\" in"
      , "  *FAIL*)"
      , "    echo 'Simulated worker failure stderr' >&2"
      , "    exit 1"
      , "    ;;"
      , "  *)"
      , "    echo 'Simulated worker success stdout'"
      , "    exit 0"
      , "    ;;"
      , "esac"
      ]
    setFileMode workerScript 0o755

    writeFile passPktPath "{\"schemaVersion\":\"3.0.0\",\"id\":\"PKT-PASS\",\"title\":\"Passing Packet\",\"priority\":5,\"pert\":{\"mostLikely\":2}}"
    writeFile failPktPath "{\"schemaVersion\":\"3.0.0\",\"id\":\"PKT-FAIL\",\"title\":\"Failing Packet\",\"priority\":10,\"pert\":{\"mostLikely\":3}}"

  let cfg = Ctl.DaemonConfig
        { Ctl.dcSocketPath = Just sockPath
        , Ctl.dcDbPath     = dbPath
        , Ctl.dcMplCap     = 2
        , Ctl.dcMode       = "interactive"
        , Ctl.dcOnce       = False
        , Ctl.dcNoSystemd  = True
        , Ctl.dcWorkerCmd  = Just workerScript
        }

  daemonTidRef <- evalIO $ newIORef Nothing
  let cleanup = do
        mTid <- readIORef daemonTidRef
        forM_ mTid killThread
        _ <- try @SomeException (removeDirectoryRecursive testDir)
        pure ()

  evalIO $ (`finally` cleanup) $ do
    tid <- forkIO $ Ctl.runDaemonServer cfg
    writeIORef daemonTidRef (Just tid)

    -- Wait for socket
    let waitSock (n :: Int) = do
          ex <- doesFileExist sockPath
          if ex || n <= 0
            then pure ()
            else threadDelay 50000 >> waitSock (n - 1)
    waitSock 30

    -- Submit both packets
    rSub1 <- Ctl.sendControlReq sockPath (Ctl.ReqSubmit passPktPath)
    case rSub1 of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Failed to submit PKT-PASS"

    rSub2 <- Ctl.sendControlReq sockPath (Ctl.ReqSubmit failPktPath)
    case rSub2 of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Failed to submit PKT-FAIL"

    -- Wait for workers to execute
    let waitFinished (n :: Int) = do
          rStat <- Ctl.sendControlReq sockPath (Ctl.ReqStatus False True)
          case rStat of
            Right (Ctl.RespStatus st)
              | "[COMPLETED]" `T.isInfixOf` st && "[BLOCKED_TRIAGE]" `T.isInfixOf` st -> pure ()
              | n <= 0 -> error ("Timeout waiting for workers to complete. Last status: " ++ T.unpack st)
              | otherwise -> threadDelay 200000 >> waitFinished (n - 1)
            _ -> threadDelay 200000 >> waitFinished (n - 1)
    waitFinished 50

    -- Verify status shows both
    rFinalStat <- Ctl.sendControlReq sockPath (Ctl.ReqStatus False True)
    case rFinalStat of
      Right (Ctl.RespStatus st) -> do
        unless ("PKT-PASS" `T.isInfixOf` st && "[COMPLETED]" `T.isInfixOf` st) $
          error "PKT-PASS not marked completed in status"
        unless ("PKT-FAIL" `T.isInfixOf` st && "[BLOCKED_TRIAGE]" `T.isInfixOf` st) $
          error "PKT-FAIL not marked blocked triage in status"
      _ -> error "Expected RespStatus"

    -- Verify triage inbox has PKT-FAIL.json
    let triageFile = testDir </> "repo" </> ".yamaarashi" </> "triage-inbox" </> "PKT-FAIL.json"
    triageEx <- doesFileExist triageFile
    unless triageEx $
      error ("Expected triage bundle missing: " ++ triageFile)

    triageContent <- readFile triageFile
    unless ("WorkerExecutionFailed" `isInfixOf` triageContent || "WorkerException" `isInfixOf` triageContent) $
      error ("Triage bundle missing failing gate: " ++ triageContent)

    -- Verify ReqTriageNext pops the failure digest
    rTriage <- Ctl.sendControlReq sockPath Ctl.ReqTriageNext
    case rTriage of
      Right (Ctl.RespTriage (Just cnt)) ->
        unless ("PKT-FAIL" `T.isInfixOf` cnt) $
          error "ReqTriageNext did not return PKT-FAIL digest"
      _ -> error "Expected RespTriage with Just"

prop_control_cancel_preserves_canceled :: Property
prop_control_cancel_preserves_canceled = withTests 5 $ property $ do
  tmpRoot <- evalIO getTemporaryDirectory
  t <- forAll $ Gen.int (Range.linear 1000 999999)
  let testDir = tmpRoot </> ("yama-cancel-test-" ++ show t)
      sockPath = testDir </> "daemon.sock"
      dbPath = testDir </> "repo" </> ".yamaarashi" </> "events.sqlite3"
      workerScript = testDir </> "sleep-worker.sh"
      sleepPktPath = testDir </> "PKT-SLEEP.json"

  evalIO $ do
    createDirectoryIfMissing True (testDir </> "repo" </> ".yamaarashi")
    writeFile workerScript $ unlines
      [ "#!/usr/bin/env bash"
      , "sleep 30"
      ]
    setFileMode workerScript 0o755
    writeFile sleepPktPath "{\"schemaVersion\":\"3.0.0\",\"id\":\"PKT-SLEEP\",\"arcId\":\"ARC-SLEEP\",\"title\":\"Sleep Packet\",\"priority\":1,\"pert\":{\"mostLikely\":1}}"

  let cfg = Ctl.DaemonConfig
        { Ctl.dcSocketPath = Just sockPath
        , Ctl.dcDbPath     = dbPath
        , Ctl.dcMplCap     = 2
        , Ctl.dcMode       = "interactive"
        , Ctl.dcOnce       = False
        , Ctl.dcNoSystemd  = True
        , Ctl.dcWorkerCmd  = Just workerScript
        }

  daemonTidRef <- evalIO $ newIORef Nothing
  let cleanup = do
        mTid <- readIORef daemonTidRef
        forM_ mTid killThread
        _ <- try @SomeException (removeDirectoryRecursive testDir)
        pure ()

  evalIO $ (`finally` cleanup) $ do
    tid <- forkIO $ Ctl.runDaemonServer cfg
    writeIORef daemonTidRef (Just tid)

    let waitSock (n :: Int) = do
          ex <- doesFileExist sockPath
          if ex || n <= 0
            then pure ()
            else threadDelay 50000 >> waitSock (n - 1)
    waitSock 30

    rSub <- Ctl.sendControlReq sockPath (Ctl.ReqSubmit sleepPktPath)
    case rSub of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Failed to submit PKT-SLEEP"

    -- Wait until PKT-SLEEP is running
    let waitRunning (n :: Int) = do
          mPkt <- Store.getPacket dbPath "PKT-SLEEP"
          case mPkt of
            Just p | Store.prState p == Store.StateRunning -> pure ()
            _ | n <= 0 -> error "Timeout waiting for PKT-SLEEP to enter StateRunning"
              | otherwise -> threadDelay 50000 >> waitRunning (n - 1)
    waitRunning 60

    -- Cancel the running packet
    rCancel <- Ctl.sendControlReq sockPath (Ctl.ReqCancel "PKT-SLEEP")
    case rCancel of
      Right (Ctl.RespOk _) -> pure ()
      _                    -> error "Failed to cancel PKT-SLEEP"

    -- Wait for worker process to terminate and verify StateCanceled is preserved
    let waitCanceled (n :: Int) = do
          mPkt <- Store.getPacket dbPath "PKT-SLEEP"
          case mPkt of
            Just p | Store.prState p == Store.StateCanceled -> pure ()
            _ | n <= 0 -> error "Timeout waiting for StateCanceled"
              | otherwise -> threadDelay 100000 >> waitCanceled (n - 1)
    waitCanceled 50

    threadDelay 200000
    mFinalPkt <- Store.getPacket dbPath "PKT-SLEEP"
    case mFinalPkt of
      Just p -> do
        unless (Store.prState p == Store.StateCanceled) $
          error ("Expected StateCanceled to be preserved, got: " ++ show (Store.prState p))
      Nothing -> error "PKT-SLEEP missing from store"

    -- Verify NO triage inbox file created for PKT-SLEEP
    let triageFile = testDir </> "repo" </> ".yamaarashi" </> "triage-inbox" </> "PKT-SLEEP.json"
    triageEx <- doesFileExist triageFile
    when triageEx $
      error "Spurious triage bundle created for canceled packet!"

prop_control_wrap_with_systemd :: Property
prop_control_wrap_with_systemd = property $ do
  let (exe1, args1) = Ctl.wrapWithSystemd False (Just "/usr/bin/systemd-run") "0-3" "/path/to/yamaarashi-exec" ["run", "packet.dhall"]
  exe1 === "/usr/bin/systemd-run"
  take 1 args1 === ["--user"]
  diff (any (== "/path/to/yamaarashi-exec") args1) (==) True

  let (exe2, args2) = Ctl.wrapWithSystemd True (Just "/usr/bin/systemd-run") "0-3" "/path/to/yamaarashi-exec" ["run", "packet.dhall"]
  exe2 === "/path/to/yamaarashi-exec"
  args2 === ["run", "packet.dhall"]

  let (exe3, args3) = Ctl.wrapWithSystemd False Nothing "0-3" "/path/to/yamaarashi-exec" ["run", "packet.dhall"]
  exe3 === "/path/to/yamaarashi-exec"
  args3 === ["run", "packet.dhall"]

prop_telemetry_migration_and_roundtrip :: Property
prop_telemetry_migration_and_roundtrip = withTests 1 $ property $ do
  tmpDir <- evalIO getTemporaryDirectory
  (dbPath, h) <- evalIO $ openTempFile tmpDir "yama-telemetry-test.sqlite3"
  evalIO $ hClose h
  evalIO $ (`finally` removeFile dbPath) $ do
    -- Idempotent migration check
    initTaskLedger dbPath
    initTaskLedger dbPath

    let mkRow pid arc origin outcome mReason diffL wall = ExecutorTelemetryRow
          { etPacketId          = pid
          , etArcId             = arc
          , etRepoDir           = "/tmp/repo"
          , etAttempt           = 1
          , etRequestedExecutor = "utai"
          , etActualExecutor    = "utai"
          , etProviderModel     = Just "mistral/codestral-latest"
          , etExecutionOrigin   = origin
          , etOutcome           = outcome
          , etFallbackReason    = mReason
          , etDiffLinesAuthored = diffL
          , etRepairCycles      = 0
          , etWallMs            = wall
          , etTokensIn          = Just 100
          , etTokensOut         = Just 50
          }
    recordExecutorTelemetry dbPath (mkRow "PKT-1" "FRANK-Q03" LiveTier2Agent OutcomePass Nothing 42 1200)
    recordExecutorTelemetry dbPath (mkRow "PKT-2" "FRANK-Q03" StaticPatchScript OutcomePass (Just "operator_static_override") 10 200)
    recordExecutorTelemetry dbPath (mkRow "PKT-3" "YAMA-Q03" Tier1Fallback OutcomePass (Just "tier1_fallback") 25 800)
    recordExecutorTelemetry dbPath (mkRow "PKT-4" "YAMA-Q03" Tier1TriageRepair OutcomeGateFail (Just "triage") 5 500)

    rows <- readExecutorTelemetry dbPath Nothing Nothing Nothing
    unless (length rows == 4) $
      error ("Expected 4 telemetry rows, got " ++ show (length rows))

    let summary = aggregateTelemetry rows
        jsonTxt = renderTelemetryJson summary
    unless (tsTotalAttempts (tsumOverall summary) == 4) $
      error ("Expected total_attempts = 4, got " ++ show (tsTotalAttempts (tsumOverall summary)))
    forM_ ["live_tier2_agent", "static_patch_script", "tier1_fallback", "tier1_triage_repair"] $ \k ->
      unless (k `T.isInfixOf` jsonTxt) $
        error ("Missing key in telemetry JSON: " ++ T.unpack k)

prop_static_bypass_guard :: Property
prop_static_bypass_guard = property $ do
  decideStaticBypass "utai" True False False === RunLiveAgent
  decideStaticBypass "utai" True True False === RunStaticScript "operator_static_override"
  case decideStaticBypass "utai" True False True of
    RejectStaticBypass msg -> assert ("ERR_STATIC_BYPASS_REJECTED" `T.isInfixOf` msg)
    other                  -> annotateShow other >> failure
  decideStaticBypass "auto" True False False === RunStaticScript "script_short_circuit"

prop_commit_trailers_dynamic :: Property
prop_commit_trailers_dynamic = property $ do
  let t1 = formatCommitTrailers "utai" (Just "mistral/codestral-latest") (Just "Claude Opus") LiveTier2Agent
      t2 = formatCommitTrailers "script" Nothing Nothing StaticPatchScript
  assert ("Assisted-by: Utai (mistral/codestral-latest)" `T.isInfixOf` t1)
  assert ("Orchestrated-by: Claude Opus" `T.isInfixOf` t1)
  assert ("Execution-Origin: live_tier2_agent" `T.isInfixOf` t1)
  assert ("Execution-Origin: static_patch_script" `T.isInfixOf` t2)
  assert (not (("Gemini " <> "3.8 Flash") `T.isInfixOf` t1))
  assert (not (("Gemini " <> "3.8 Flash") `T.isInfixOf` t2))

sampleCatalogJson :: BSL.ByteString
sampleCatalogJson = BSL.fromStrict $ TE.encodeUtf8 $ T.unlines
  [ "{\"schema_version\":\"0.1.0\",\"results\":["
  , "  {\"gateway\":\"openrouter\",\"model_id\":\"or/modelA:free\",\"throttle_domain\":\"openrouter:free\",\"context_length\":128000,\"is_free\":true,\"logs_for_training\":true,\"status\":\"PASS_TOOL\",\"latency_ms\":500,\"niche_priors\":{\"systems-typed\":0.7,\"tooling-plumbing\":0.7,\"docs-triage\":0.7}},"
  , "  {\"gateway\":\"openrouter\",\"model_id\":\"or/modelB:free\",\"throttle_domain\":\"openrouter:free\",\"context_length\":128000,\"is_free\":true,\"logs_for_training\":false,\"status\":\"PASS_TOOL\",\"latency_ms\":600,\"niche_priors\":{\"systems-typed\":0.65,\"tooling-plumbing\":0.65,\"docs-triage\":0.65}},"
  , "  {\"gateway\":\"kilo\",\"model_id\":\"kilo/modelK:free\",\"throttle_domain\":\"kilo:ip-anon\",\"context_length\":128000,\"is_free\":true,\"logs_for_training\":false,\"status\":\"PASS_TOOL\",\"latency_ms\":700,\"niche_priors\":{\"systems-typed\":0.68,\"tooling-plumbing\":0.68,\"docs-triage\":0.68}}"
  , "]}"
  ]

withTempRouterDb :: (FilePath -> IO a) -> IO a
withTempRouterDb action = do
  tmpDir <- getTemporaryDirectory
  (dbPath, h) <- openTempFile tmpDir "yama-router-test.sqlite3"
  hClose h
  finally (action dbPath) (removeFile dbPath)

prop_router_level1_lockout :: Property
prop_router_level1_lockout = withTests 1 $ property $ do
  evalIO $ withTempRouterDb $ \dbPath -> do
    _ <- Router.importCatalogBytes dbPath sampleCatalogJson
    Router.recordThrottleEvent dbPath (Router.Level1GatewayAccount "openrouter:free") 60 False "level1_gateway_429:openrouter:free"
    cands <- Router.selectCandidates dbPath Router.NicheSystemsTyped False False
    let ids = map (Router.ccModelId . Router.scCandidate) cands
    when ("or/modelA:free" `elem` ids || "or/modelB:free" `elem` ids) $
      error ("Expected OpenRouter models to be locked out, got: " ++ show ids)
    unless ("kilo/modelK:free" `elem` ids && any (\c -> Router.ccGateway (Router.scCandidate c) == "ollama") cands) $
      error ("Expected kilo and ollama to remain eligible, got: " ++ show ids)

prop_router_level2_isolation :: Property
prop_router_level2_isolation = withTests 1 $ property $ do
  evalIO $ withTempRouterDb $ \dbPath -> do
    _ <- Router.importCatalogBytes dbPath sampleCatalogJson
    Router.recordThrottleEvent dbPath (Router.Level2ModelPool "openrouter" "or/modelA:free") 60 False "level2_model_429:or/modelA:free"
    cands <- Router.selectCandidates dbPath Router.NicheSystemsTyped False False
    let ids = map (Router.ccModelId . Router.scCandidate) cands
    when ("or/modelA:free" `elem` ids) $
      error ("Expected modelA to be locked out, got: " ++ show ids)
    unless ("or/modelB:free" `elem` ids) $
      error ("Expected modelB on openrouter to remain eligible, got: " ++ show ids)

prop_router_quarantine_classification :: Property
prop_router_quarantine_classification = property $ do
  case Router.classifyThrottleError "openrouter" "m1" "openrouter:free" (Just 403) "Forbidden" of
    Just (Router.Level2ModelPool "openrouter" "m1", _, True, _) -> success
    other -> annotateShow other >> failure
  case Router.classifyThrottleError "kilo" "m2" "kilo:ip-anon" (Just 200) "Empty 200 content" of
    Just (Router.Level2ModelPool "kilo" "m2", _, True, "fail_empty_200") -> success
    other -> annotateShow other >> failure

prop_router_airgap_exclusion :: Property
prop_router_airgap_exclusion = withTests 1 $ property $ do
  evalIO $ withTempRouterDb $ \dbPath -> do
    _ <- Router.importCatalogBytes dbPath sampleCatalogJson
    cands <- Router.selectCandidates dbPath Router.NicheSystemsTyped False True
    let ids = map (Router.ccModelId . Router.scCandidate) cands
    when ("or/modelA:free" `elem` ids) $
      error ("Expected logs_for_training=true model to be excluded on airgap packet, got: " ++ show ids)
    unless ("or/modelB:free" `elem` ids && "kilo/modelK:free" `elem` ids) $
      error ("Expected non-logging models to remain eligible, got: " ++ show ids)

prop_router_ucb_scoring :: Property
prop_router_ucb_scoring = property $ do
  let candA = Router.CatalogCandidate "kilo" "good" "kilo:ip-anon" 128000 True False "PASS_TOOL" 500 0.7 0.7 0.7
      candB = Router.CatalogCandidate "kilo" "bad"  "kilo:ip-anon" 128000 True False "PASS_TOOL" 500 0.7 0.7 0.7
      candC = Router.CatalogCandidate "kilo" "new"  "kilo:ip-anon" 128000 True False "PASS_TOOL" 500 0.7 0.7 0.7
      stGood = Just (Router.ModelTelemetryStats 10 9 10)
      stBad  = Just (Router.ModelTelemetryStats 10 0 1)
      scGood = Router.scoreCandidate 20 Router.NicheSystemsTyped candA stGood
      scBad  = Router.scoreCandidate 20 Router.NicheSystemsTyped candB stBad
      scNew  = Router.scoreCandidate 20 Router.NicheSystemsTyped candC Nothing
  assert (scGood > scBad)
  assert (scNew > scBad)

prop_telemetry_attempt_vs_completion :: Property
prop_telemetry_attempt_vs_completion = property $ do
  let failRow = ExecutorTelemetryRow
        { etPacketId = "P1", etArcId = "A1", etRepoDir = "/tmp", etAttempt = 1
        , etRequestedExecutor = "utai", etActualExecutor = "utai"
        , etProviderModel = Just "kilo/m", etExecutionOrigin = LiveTier2Agent
        , etOutcome = OutcomeRateLimited, etFallbackReason = Just "429"
        , etDiffLinesAuthored = 0, etRepairCycles = 0, etWallMs = 100
        , etTokensIn = Nothing, etTokensOut = Nothing
        }
      s = tsumOverall (aggregateTelemetry [failRow, failRow])
  tsPacketsCompleted s === 0
  tsAttemptSharePct s === 100.0
  tsCompletionRatePct s === 0.0

prop_router_quality_floor :: Property
prop_router_quality_floor = withTests 1 $ property $ do
  evalIO $ withTempRouterDb $ \dbPath -> do
    let catJson = BSL.fromStrict $ TE.encodeUtf8 $ T.unlines
          [ "{\"schema_version\":\"0.1.0\",\"results\":["
          , "  {\"gateway\":\"ollama\",\"model_id\":\"cogito:3b\",\"throttle_domain\":\"ollama:local\",\"context_length\":32000,\"is_free\":true,\"logs_for_training\":false,\"status\":\"PASS_TOOL\",\"latency_ms\":50,\"niche_priors\":{\"systems-typed\":0.35,\"tooling-plumbing\":0.40,\"docs-triage\":0.45}},"
          , "  {\"gateway\":\"kilo\",\"model_id\":\"kilo/strong:free\",\"throttle_domain\":\"kilo:ip-anon\",\"context_length\":1000000,\"is_free\":true,\"logs_for_training\":true,\"status\":\"PASS_TOOL\",\"latency_ms\":1500,\"niche_priors\":{\"systems-typed\":0.70,\"tooling-plumbing\":0.70,\"docs-triage\":0.70}}"
          , "]}"
          ]
    _ <- Router.importCatalogBytes dbPath catJson
    cands <- Router.selectCandidates dbPath Router.NicheSystemsTyped False False
    let ids = map (Router.ccModelId . Router.scCandidate) cands
    case ids of
      ("kilo/strong:free" : _) -> pure ()
      other -> error ("Expected kilo/strong:free ahead of cogito:3b, got: " ++ show other)

prop_router_clears_stale_401 :: Property
prop_router_clears_stale_401 = withTests 1 $ property $ do
  evalIO $ withTempRouterDb $ \dbPath -> do
    _ <- Router.importCatalogBytes dbPath sampleCatalogJson
    Router.recordThrottleEvent dbPath (Router.Level2ModelPool "openrouter" "or/modelA:free") 86400 True "http_unavailable_401"
    candsBefore <- Router.selectCandidates dbPath Router.NicheSystemsTyped False False
    when ("or/modelA:free" `elem` map (Router.ccModelId . Router.scCandidate) candsBefore) $
      error "Expected or/modelA:free to be quarantined before fresh PASS_TOOL import"
    _ <- Router.importCatalogBytes dbPath sampleCatalogJson
    candsAfter <- Router.selectCandidates dbPath Router.NicheSystemsTyped False False
    unless ("or/modelA:free" `elem` map (Router.ccModelId . Router.scCandidate) candsAfter) $
      error "Expected fresh PASS_TOOL import to clear stale http_unavailable_401 quarantine"

prop_telemetry_timeout_wall_ms :: Property
prop_telemetry_timeout_wall_ms = withTests 1 $ property $ do
  evalIO $ withTempRouterDb $ \dbPath -> do
    initTaskLedger dbPath
    let row = ExecutorTelemetryRow
          { etPacketId = "PKT-TMO", etArcId = "ARC-1", etRepoDir = "/tmp", etAttempt = 1
          , etRequestedExecutor = "utai", etActualExecutor = "utai"
          , etProviderModel = Just "kilo/m", etExecutionOrigin = LiveTier2Agent
          , etOutcome = OutcomeRateLimited, etFallbackReason = Just "level2_timeout:m"
          , etDiffLinesAuthored = 0, etRepairCycles = 0, etWallMs = 180012
          , etTokensIn = Nothing, etTokensOut = Nothing
          }
    recordExecutorTelemetry dbPath row
    rows <- readExecutorTelemetry dbPath Nothing Nothing Nothing
    case rows of
      [r] -> unless (etWallMs r > 0) $ error ("Expected wall_ms > 0, got: " ++ show (etWallMs r))
      _   -> error ("Expected 1 telemetry row, got: " ++ show (length rows))

prop_trace_classifier :: Property
prop_trace_classifier = property $ do
  let stallEntry = Router.TurnTraceEntry 1 "kilo" "m" 180000 0 0 "timeout" [] []
      frictionEntry = Router.TurnTraceEntry 1 "kilo" "m" 5000 100 50 "completed"
        [ Router.TurnToolCall "bogus_tool" False (Just "unknown_tool")
        , Router.TurnToolCall "read_file" False (Just "invalid_args")
        ] []
  Router.classifyTraceEntries [stallEntry] === "turn1_http_stall"
  Router.classifyTraceEntries [frictionEntry] === "mcp_tool_friction"

prop_malformed_patch_no_hang :: Property
prop_malformed_patch_no_hang = withTests 1 $ property $ do
  evalIO $ do
    tmpRoot <- getTemporaryDirectory
    let wtDir = tmpRoot </> "yama-malformed-patch-wt"
        patchPath = wtDir </> "bad.patch"
    createDirectoryIfMissing True wtDir
    flip finally (removeDirectoryRecursive wtDir) $ do
      t0 <- getCurrentTime
      abortVar <- Proc.noAbortVar
      let badDiff = T.unlines
            [ "--- a/foo.txt"
            , "+++ b/foo.txt"
            , "@@"
            ]
      res <- Proc.applyDiffSection abortVar wtDir patchPath badDiff
      t1 <- getCurrentTime
      let elapsed = realToFrac (diffUTCTime t1 t0) :: Double
      unless (elapsed < 2.0) $
        error ("Malformed patch took too long (" ++ show elapsed ++ "s)")
      case res of
        Left _  -> pure ()
        Right r -> error ("Expected Left on malformed patch, got Right: " ++ show r)

prop_bounded_proc_group_kill :: Property
prop_bounded_proc_group_kill = withTests 1 $ property $ do
  evalIO $ do
    -- 1. Timeout kills child process group in < 5s
    abortVar1 <- Proc.noAbortVar
    t0 <- getCurrentTime
    r1 <- Proc.runBoundedProc abortVar1 1 (proc "sh" ["-c", "sleep 60 & wait"])
    t1 <- getCurrentTime
    let dt1 = realToFrac (diffUTCTime t1 t0) :: Double
    unless (dt1 < 5.0) $
      error ("Timed-out child group cleanup exceeded 5s: " ++ show dt1)
    case r1 of
      Proc.ProcTimedOut 1 -> pure ()
      other               -> error ("Expected ProcTimedOut 1, got: " ++ show other)

    -- 2. Abort signal kills sleeping child process group in < 5s
    abortVar2 <- Proc.noAbortVar
    t2 <- getCurrentTime
    _ <- forkIO $ do
      threadDelay 150000
      atomically $ writeTVar abortVar2 (Just "test_abort")
    r2 <- Proc.runBoundedProc abortVar2 30 (proc "sh" ["-c", "sleep 60 & wait"])
    t3 <- getCurrentTime
    let dt2 = realToFrac (diffUTCTime t3 t2) :: Double
    unless (dt2 < 5.0) $
      error ("Aborted child group cleanup exceeded 5s: " ++ show dt2)
    case r2 of
      Proc.ProcAborted "test_abort" -> pure ()
      other                         -> error ("Expected ProcAborted test_abort, got: " ++ show other)

prop_tier0_oversized_admission :: Property
prop_tier0_oversized_admission = withTests 1 $ property $ do
  evalIO $ withTempRouterDb $ \dbPath -> do
    let bigPkt = PacketCodec.TaskPacket
          { PacketCodec.packetId = "PKT-BIG"
          , PacketCodec.packetTitle = "Big Packet"
          , PacketCodec.packetDescription = "Oversized packet"
          , PacketCodec.packetPackages = ["yamaarashi-flow"]
          , PacketCodec.packetExecutor = "utai"
          , PacketCodec.packetRequestedExecutor = "utai"
          , PacketCodec.packetModel = Nothing
          , PacketCodec.packetSkills = []
          , PacketCodec.packetMaxTurns = Just 4
          , PacketCodec.packetRunBudget = Just 600
          , PacketCodec.packetMaxRepairAttempts = Just 2
          , PacketCodec.packetAllowMetered = False
          , PacketCodec.packetSeedFiles = ["a.hs"]
          , PacketCodec.packetRepo = Just "/tmp/repo"
          , PacketCodec.packetRawYaml = "{}"
          , PacketCodec.packetGitStrategy = Nothing
          , PacketCodec.packetEphemeralPaths = []
          , PacketCodec.packetSchemaVersion = Nothing
          , PacketCodec.packetFilePath = Nothing
          , PacketCodec.packetAttachments = []
          , PacketCodec.packetVerificationCmds = ["cabal v2-test"]
          , PacketCodec.packetPriority = 1
          , PacketCodec.packetPertMostLikely = 1
          , PacketCodec.packetDependsOn = []
          , PacketCodec.packetArcId = Just "ARC-BIG"
          , PacketCodec.packetAssumeContract = []
          , PacketCodec.packetGuaranteeContract = []
          }
    res <- WorkDAG.enforceTier2Admission dbPath bigPkt "/tmp/repo" "PKT-BIG.dhall" WorkDAG.defaultAdmissionPolicy 90000 1
    case res of
      Right () -> error "Expected oversized packet rejection in 0 turns"
      Left msg -> unless ("NEEDS_SUBDIVISION" `T.isInfixOf` msg) $ error ("Unexpected rejection message: " ++ T.unpack msg)
    evs <- readTaskEvents dbPath "PKT-BIG"
    unless (any (\(_, _, et, _) -> et == "NEEDS_SUBDIVISION") evs) $
      error "Expected NEEDS_SUBDIVISION event in task_events"
    mRow <- Store.getPacket dbPath "PKT-BIG"
    case mRow of
      Just r  -> unless (Store.prState r == Store.StateUndead) $ error ("Expected StateUndead, got " ++ show (Store.prState r))
      Nothing -> error "Expected PKT-BIG row in packets table"

prop_workdag_abort_revive_replace :: Property
prop_workdag_abort_revive_replace = withTests 1 $ property $ do
  evalIO $ withTempRouterDb $ \dbPath -> do
    WorkDAG.initWorkDagSchema dbPath
    let mkRec pid st deps = Store.PacketRecord pid "ARC-W" "CAMP-W" "/repo" (T.unpack pid ++ ".dhall") "{}" 1 1 st "Impl" Nothing 0 1 Nothing deps
    _ <- Store.submitPacket dbPath (mkRec "U" Store.StateCompleted [])
    _ <- Store.submitPacket dbPath (mkRec "P" Store.StatePending ["U"])
    _ <- Store.submitPacket dbPath (mkRec "D" Store.StatePending ["P"])

    -- 1. abort P -> undead, downstream D remains blocked
    abRes <- WorkDAG.abortPacket dbPath "P" (Just "stuck")
    unless (abRes == Right WorkDAG.AbortMarkedUndead) $ error ("Unexpected abort outcome: " ++ show abRes)
    ready1 <- Store.nextReadyPackets dbPath
    when ("D" `elem` map Store.prPacketId ready1 || "P" `elem` map Store.prPacketId ready1) $
      error ("Expected P and D blocked after abort, got: " ++ show (map Store.prPacketId ready1))

    -- 2. revive P -> restores pending, P is now ready while D still waits for P
    revRes <- WorkDAG.revivePacket dbPath "P"
    unless (revRes == Right ()) $ error ("Unexpected revive outcome: " ++ show revRes)
    ready2 <- Store.nextReadyPackets dbPath
    unless (map Store.prPacketId ready2 == ["P"]) $
      error ("Expected only P ready after revive, got: " ++ show (map Store.prPacketId ready2))

    -- Abort again so replace operates from undead, and splice [A -> B -> C]
    _ <- WorkDAG.abortPacket dbPath "P" (Just "subdivide")
    let subA = WorkDAG.ReplacementPacket "A" "ARC-W" "CAMP-W" "/repo" "A.dhall" "{}" 1 1 []
        subB = WorkDAG.ReplacementPacket "B" "ARC-W" "CAMP-W" "/repo" "B.dhall" "{}" 1 1 ["A"]
        subC = WorkDAG.ReplacementPacket "C" "ARC-W" "CAMP-W" "/repo" "C.dhall" "{}" 1 1 ["B"]
    repRes <- WorkDAG.replacePacket dbPath "P" [subA, subB, subC]
    case repRes of
      Left err -> error ("Expected successful splice, got error: " ++ T.unpack err)
      Right rr -> do
        unless (WorkDAG.rrEntryNodes rr == ["A"] && WorkDAG.rrExitNodes rr == ["C"]) $
          error ("Unexpected boundaries: " ++ show rr)

    mP <- Store.getPacket dbPath "P"
    case mP of
      Just p  -> unless (Store.prState p == Store.StateSuperseded && Store.prSupersededBy p == Just "C") $
        error ("Expected P superseded by C, got: " ++ show p)
      Nothing -> error "Missing parent P"

    mA <- Store.getPacket dbPath "A"
    mD <- Store.getPacket dbPath "D"
    case (mA, mD) of
      (Just a, Just d) -> do
        unless (Store.prDeps a == ["U"]) $ error ("Expected A deps == [U], got " ++ show (Store.prDeps a))
        unless (Store.prDeps d == ["C"]) $ error ("Expected D deps == [C], got " ++ show (Store.prDeps d))
      _ -> error "Missing spliced nodes A or D"

    -- Reject cyclic replacement and reject replacing/reviving running/completed/superseded packets
    _ <- Store.submitPacket dbPath (mkRec "RUN" Store.StateRunning ["U"])
    cycRes <- WorkDAG.replacePacket dbPath "A"
      [ WorkDAG.ReplacementPacket "X" "ARC-W" "CAMP-W" "/repo" "X.dhall" "{}" 1 1 ["Y"]
      , WorkDAG.ReplacementPacket "Y" "ARC-W" "CAMP-W" "/repo" "Y.dhall" "{}" 1 1 ["X"]
      ]
    case cycRes of
      Left _  -> pure ()
      Right _ -> error "Expected cycle rejection for X <-> Y"

    runRep <- WorkDAG.replacePacket dbPath "RUN"
      [ WorkDAG.ReplacementPacket "Z" "ARC-W" "CAMP-W" "/repo" "Z.dhall" "{}" 1 1 [] ]
    case runRep of
      Left _  -> pure ()
      Right _ -> error "Expected rejection replacing running packet"

    compRev <- WorkDAG.revivePacket dbPath "U"
    case compRev of
      Left _  -> pure ()
      Right _ -> error "Expected rejection reviving completed packet"

    -- Reject replacePacketFromFiles when verificationCmds is empty
    tmpDir <- getTemporaryDirectory
    (emptyVerifyDhall, h) <- openTempFile tmpDir "empty-verify.dhall"
    hClose h
    let dhallPath = emptyVerifyDhall ++ ".dhall"
    removeFile emptyVerifyDhall
    TIO.writeFile dhallPath $ T.unlines
      [ "{ id = \"SUB-EMPTY\""
      , ", title = \"Empty verify\""
      , ", description = \"desc\""
      , ", packages = [ \"yamaarashi-flow\" ]"
      , ", dependsOn = [] : List Text"
      , ", executor = \"auto\""
      , ", verificationCmds = [] : List Text"
      , "}"
      ]
    emptyCmdRes <- WorkDAG.replacePacketFromFiles dbPath "B" [dhallPath] `finally` removeFile dhallPath
    case emptyCmdRes of
      Left _  -> pure ()
      Right _ -> error "Expected rejection for replacement packet with empty verificationCmds"

prop_direct_diff_prompt_and_rolesystem :: Property
prop_direct_diff_prompt_and_rolesystem = withTests 1 $ property $ do
  let samplePkt = PacketCodec.TaskPacket
        { PacketCodec.packetId = "PKT-BOOT"
        , PacketCodec.packetTitle = "Bootstrap Prompt Check"
        , PacketCodec.packetDescription = "Test direct diff prompt separation"
        , PacketCodec.packetPackages = ["yamaarashi-flow"]
        , PacketCodec.packetExecutor = "utai"
        , PacketCodec.packetRequestedExecutor = "utai"
        , PacketCodec.packetModel = Nothing
        , PacketCodec.packetSkills = []
        , PacketCodec.packetMaxTurns = Just 4
        , PacketCodec.packetRunBudget = Just 600
        , PacketCodec.packetMaxRepairAttempts = Just 2
        , PacketCodec.packetAllowMetered = False
        , PacketCodec.packetSeedFiles = []
        , PacketCodec.packetRepo = Just "/tmp/repo"
        , PacketCodec.packetRawYaml = "{}"
        , PacketCodec.packetGitStrategy = Nothing
        , PacketCodec.packetEphemeralPaths = []
        , PacketCodec.packetSchemaVersion = Nothing
        , PacketCodec.packetFilePath = Nothing
        , PacketCodec.packetAttachments = []
        , PacketCodec.packetVerificationCmds = ["cabal v2-test yamaarashi-flow"]
        , PacketCodec.packetPriority = 1
        , PacketCodec.packetPertMostLikely = 1
        , PacketCodec.packetDependsOn = []
        , PacketCodec.packetArcId = Just "ARC-BOOT"
        , PacketCodec.packetAssumeContract = []
        , PacketCodec.packetGuaranteeContract = []
        }
      direct = Proc.buildWorkerPromptWithMode Proc.DirectDiffPrompt samplePkt
      repair = Proc.buildRepairPromptWithMode Proc.DirectDiffPrompt samplePkt "compile error" 2 3
  forM_ ["view_file", "replace_file_content", "write_to_file", "run_command", "WaitMsBeforeAsync", "ok memory", "kioku recall", "cxf search", "tricorder status", "grep -w"] $ \forbidden -> do
    assert (not (forbidden `T.isInfixOf` direct))
    assert (not (forbidden `T.isInfixOf` repair))
  case Proc.utaiMessages direct "## Context Body" of
    [Message rSys sysTxt, Message rUsr usrTxt] -> do
      rSys === RoleSystem
      rUsr === RoleUser
      assert ("Direct-Connexion Output Protocol" `T.isInfixOf` sysTxt)
      assert ("## Context Body" `T.isInfixOf` usrTxt)
      assert (not ("Direct-Connexion Output Protocol" `T.isInfixOf` usrTxt))
    other -> annotateShow other >> failure
  let formatted = WorkDAG.formatNeedsSubdivision 120000 81920 11 6
  assert ("NEEDS_SUBDIVISION: " `T.isPrefixOf` formatted)
  assert (not ("NEEDS_SUBDIVISION: NEEDS_SUBDIVISION:" `T.isInfixOf` formatted))







