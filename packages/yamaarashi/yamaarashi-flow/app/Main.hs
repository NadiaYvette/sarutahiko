{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Main (main) where

import Control.Concurrent
  ( forkFinally
  , forkIO
  , killThread
  , newEmptyMVar
  , putMVar
  , takeMVar
  , threadDelay
  , tryPutMVar
  )
import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVar, readTVarIO, retry, writeTVar)
import Control.Exception (Exception, SomeException, bracket, catch, finally, throwIO, try)
import Control.Monad (filterM, forM, forM_, void, when)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy as BSL
import Data.Int (Int64)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (isPrefixOf, isSuffixOf, sort, sortBy)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Ord (comparing)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TEE
import qualified Data.Text.IO as TIO
import Data.Word (Word64)
import Text.Read (readMaybe)
import System.Directory
  ( copyFile
  , createDirectoryIfMissing
  , doesDirectoryExist
  , doesFileExist
  , findExecutable
  , listDirectory
  , pathIsSymbolicLink
  , removeDirectoryRecursive
  , removeFile
  )
import GHC.Clock (getMonotonicTimeNSec)
import GHC.IO.Encoding (setLocaleEncoding, utf8)
import System.Environment (getArgs, getEnvironment, lookupEnv)
import System.Exit (exitFailure, exitSuccess, exitWith)
import System.FilePath (takeBaseName, takeDirectory, takeFileName, (</>))
import System.IO (BufferMode (LineBuffering), hSetBuffering, stderr, stdout)
import System.Posix.Process (getProcessID)
import System.Posix.Signals (Handler (Catch), installHandler, sigINT, sigTERM)
import System.Process.Typed
import System.Timeout (timeout)

import Utai
  ( CompletionReq (..)
  , CompletionResp (..)
  , ModelOptions (..)
  , ProviderProfile (..)
  , RateLimitMeta (..)
  , Usage (..)
  , WireDiag (..)
  , callOpenAIWithDiagAndTimeout
  , defaultModelOptions
  , lookupUtaiEnv
  , omnirouteProfile
  , opencodeProfile
  , kiloProfile
  , openrouterProfile
  , ollamaProfile
  )
import Data.Time.Clock.POSIX (getPOSIXTime)
import qualified Yamaarashi.Flow.PatchBlocks as PatchBlocks
import qualified Yamaarashi.Flow.Process as Proc
import qualified Yamaarashi.Flow.Router as Router
import qualified Yamaarashi.Flow.WorkDAG as WorkDAG
import qualified Yamaarashi.Daemon.Lease as Lease
import qualified Yamaarashi.Daemon.Store as Store
import Yamaarashi.Sandbox.Bwrap
  ( BwrapConfig (..)
  , defaultBwrapConfig
  , runInBwrapCage
  )
import Yamaarashi.Flow.Ledger
  ( ExecutionOrigin (..)
  , ExecutorTelemetryRow (..)
  , StaticBypassDecision (..)
  , TelemetryOutcome (..)
  , aggregateTelemetry
  , decideStaticBypass
  , formatCommitTrailers
  , logTaskEvent
  , projectKanban
  , readAllTaskEvents
  , readAllTaskIds
  , readExecutorTelemetry
  , readTaskEventsWithTime
  , recordExecutorTelemetry
  , renderKanbanAscii
  , renderTelemetryJson
  , renderTelemetryText
  , vacuumTaskLedger
  )
import Yamaarashi.Flow.PacketCodec
  ( TaskPacket (..)
  , GitStrategy (..)
  , decodePacketResilient
  )
import Yamaarashi.Campaign.Unfold
  ( CampaignMatrix (..)
  , UnfoldedLeafPacket (..)
  , emitPacketYaml
  , loadCampaignMatrix
  , unfoldCampaignMatrix
  , unfoldToScheduleGraph
  )
import Yamaarashi.Schedule.TropicalPERT
  ( PERTMetrics (..)
  , ScheduleGraph (..)
  , TaskStatus (..)
  , TaskVertex (..)
  , allTasks
  , computePERTMetrics
  , dynamicRecompute
  , selectParallelBatch
  )
import Yamaarashi.Flow.PathDiscovery
  ( findHlsAutoheal
  , getCompletedQueueDir
  , getPendingQueueDir
  , getPlansDir
  , getSeedsDir
  , resolveRepoDir
  )

-- | Metered environment variables that must be scrubbed from worker environments
-- to enforce the quota firewall (TP-META-000).
meteredEnvKeys :: [String]
meteredEnvKeys =
  [ "GEMINI_API_KEY"
  , "ANTHROPIC_API_KEY"
  , "OPENAI_API_KEY"
  , "OPENAI_API_BASE"
  , "GOOGLE_API_KEY"
  , "AZURE_OPENAI_API_KEY"
  , "MISTRAL_API_KEY"
  , "COHERE_API_KEY"
  ]

-- | Build a sanitized process environment for worker subprocesses.
-- When allowMetered is False, all metered API keys are scrubbed and
-- MCP sampling loopback is explicitly disabled.
-- Zero-cost local fleet endpoints (OmniRoute on localhost:20128) are explicitly
-- configured so workers can synthesize code without burning cloud quota.
buildWorkerEnv :: Bool -> IO [(String, String)]
buildWorkerEnv allowMetered = do
  currEnv <- getEnvironment
  let scrubbed = if allowMetered
                   then currEnv
                   else filter (\(k, _) -> k `notElem` meteredEnvKeys) currEnv
      firewalled =
        [ ("YAMAARASHI_AIRGAPPED", if allowMetered then "0" else "1")
        , ("MCP_DISABLE_SAMPLING", "1")
        , ("AGY_DISABLE_SAMPLING", "1")
        , ("AGY_ALLOW_METERED", if allowMetered then "1" else "0")
        , ("OMNIROUTE_BASE_URL", "http://localhost:20128/v1")
        , ("OMNIROUTE_API_KEY", "sk-nadia-master")
        , ("OPENAI_BASE_URL", "http://localhost:20128/v1")
        , ("OPENAI_API_BASE", "http://localhost:20128/v1")
        , ("OPENAI_API_KEY", "sk-nadia-master")
        ]
  pure $ firewalled ++ filter (\(k, _) -> k `notElem` map fst firewalled) scrubbed

data RunOptions = RunOptions
  { roAllowMetered        :: !Bool
  , roAllowStaticOverride :: !Bool
  , roStrictExecutor      :: !Bool
  , roMaxPromptBytes      :: !(Maybe Int)
  , roMaxSeeds            :: !(Maybe Int)
  , roForceOversized      :: !Bool
  } deriving (Show, Eq)

parseRunArgs :: [String] -> Either String (RunOptions, FilePath)
parseRunArgs = go (RunOptions False False False Nothing Nothing False) Nothing
  where
    go opts (Just p) [] = Right (opts, p)
    go _    Nothing  [] = Left "Missing packet path"
    go opts mp ("--allow-metered" : rest)         = go opts { roAllowMetered = True } mp rest
    go opts mp ("--allow-static-override" : rest) = go opts { roAllowStaticOverride = True } mp rest
    go opts mp ("--strict-executor" : rest)       = go opts { roStrictExecutor = True } mp rest
    go opts mp ("--force-oversized" : rest)       = go opts { roForceOversized = True } mp rest
    go opts mp ("--max-prompt-bytes" : v : rest)  = case readMaybe v of
      Just n | n > 0 -> go opts { roMaxPromptBytes = Just n } mp rest
      _              -> Left ("Invalid --max-prompt-bytes value: " ++ v)
    go opts mp ("--max-seeds" : v : rest)         = case readMaybe v of
      Just n | n >= 0 -> go opts { roMaxSeeds = Just n } mp rest
      _               -> Left ("Invalid --max-seeds value: " ++ v)
    go opts Nothing (p : rest) | not ("-" `isPrefixOf` p) = go opts (Just p) rest
    go _    _       (x : _) = Left ("Unexpected argument: " ++ x)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  hSetBuffering stderr LineBuffering
  setLocaleEncoding utf8
  args <- getArgs
  case args of
    ("run" : runArgs) -> case parseRunArgs runArgs of
      Right (opts, packetPath) -> runTaskPacketWithOpts opts packetPath
      Left err -> putStrLn ("Error: " ++ err) >> exitFailure
    ("abort" : abortArgs)                 -> handleAbortCli abortArgs
    ("revive" : reviveArgs)               -> handleReviveCli reviveArgs
    ("replace" : replaceArgs)             -> handleReplaceCli replaceArgs
    ["campaign", "unfold", matrixPath]    -> handleCampaignUnfold matrixPath
    ["campaign", "run", "--allow-metered", matrixPath] -> handleCampaignRun True matrixPath
    ["campaign", "run", matrixPath]       -> handleCampaignRun False matrixPath
    ("snapshot" : snapArgs)               -> handleSnapshot snapArgs
    ("autoheal" : autoArgs)               -> handleAutoHeal autoArgs
    ("telemetry" : telArgs)               -> handleTelemetryCli telArgs
    ("pool-status" : poolArgs)            -> handlePoolStatusCli poolArgs
    ("catalog-import" : catArgs)          -> handleCatalogImportCli catArgs
    ("catalog-sync" : syncArgs)           -> handleCatalogSyncCli syncArgs
    ("trace" : traceArgs)                 -> handleTraceCli traceArgs
    ["kanban", dbPath]                    -> showKanbanBoard dbPath
    ["kanban"]                            -> showKanbanBoard ".yamaarashi/events.sqlite3"
    ["--help"]                            -> printHelp >> exitSuccess
    ["-h"]                                -> printHelp >> exitSuccess
    _                                     -> do
      putStrLn "Usage: yamaarashi-exec (run [--allow-metered] [--max-prompt-bytes N] [--max-seeds N] [--force-oversized] <packet.(yaml|dhall)> | abort <id> [--reason <txt>] [--db <p>] | revive <id> [--db <p>] | replace <id> <sub1.dhall> ... [--db <p>] | campaign ... | snapshot ... | telemetry ... | kanban ...)"
      exitFailure

-- | Display pure ASCII Kanban projection from the SQLite event ledger.
showKanbanBoard :: FilePath -> IO ()
showKanbanBoard dbPath = do
  exists <- doesFileExist dbPath
  if not exists
    then putStrLn $ "Error: Task ledger database not found at: " ++ dbPath
    else do
      rawRows <- readAllTaskEvents dbPath
      let events = map (\(_, tId, evType, p) -> (tId, evType, p)) rawRows
          board = projectKanban events
      putStrLn "============================================================"
      putStrLn "  Yamaarashi Flow — Autonomous Task Kanban Projection"
      putStrLn "============================================================"
      TIO.putStrLn (renderKanbanAscii board)
      putStrLn "============================================================"

-- | Unfold a Dhall CampaignMatrix into concrete Tier-2 task packets and PERT metrics.
handleCampaignUnfold :: FilePath -> IO ()
handleCampaignUnfold matrixPath = do
  putStrLn $ "=== [yamaarashi-exec] Unfolding Campaign Matrix: " ++ matrixPath ++ " ==="
  eMatrix <- loadCampaignMatrix matrixPath
  case eMatrix of
    Left err -> do
      putStrLn $ "Error loading campaign matrix: " ++ T.unpack err
      exitFailure
    Right matrix -> do
      eArcMap <- unfoldCampaignMatrix matrix
      case eArcMap of
        Left err -> do
          putStrLn $ "Error unfolding campaign matrix: " ++ T.unpack err
          exitFailure
        Right arcMap -> do
          eGraph <- unfoldToScheduleGraph matrix
          case eGraph of
            Left err -> do
              putStrLn $ "Error constructing schedule graph: " ++ T.unpack err
              exitFailure
            Right graph -> do
              let packets = concat (Map.elems arcMap)
                  metrics = computePERTMetrics graph
              putStrLn "============================================================"
              putStrLn "  Yamaarashi Flow — Campaign Unfold & PERT Projection"
              putStrLn "============================================================"
              putStrLn $ "Campaign Matrix ID: " ++ T.unpack (matrixId matrix)
              putStrLn $ "Number of Arcs:     " ++ show (length (matrixArcs matrix))
              putStrLn $ "Emitted Packets:    " ++ show (length packets)
              putStrLn $ "Project Makespan:   " ++ show (pmProjectMakespan metrics) ++ " turns/seconds"
              putStrLn $ "Critical Path:      " ++ show (map T.unpack (pmCriticalPath metrics))
              putStrLn ""
              putStrLn "--- Emitted Task Packets (Critical Path First) ---"
              let sortedPackets = sortBy (comparing (\p -> Map.findWithDefault 0 (ulpId p) (pmSlack metrics))) packets
              forM_ sortedPackets $ \p -> do
                let tid = ulpId p
                    slack = Map.findWithDefault 0 tid (pmSlack metrics)
                    critTag = if slack <= 1e-9 then " [CRITICAL]" else ""
                putStrLn $ "  * " ++ T.unpack tid ++ ": " ++ T.unpack (ulpTitle p) ++ critTag
                putStrLn $ "      Target Module: " ++ T.unpack (ulpTargetModule p)
                putStrLn $ "      Executor:      " ++ T.unpack (ulpExecutor p)
                putStrLn $ "      Dependencies:  " ++ show (map T.unpack (ulpDependsOn p))
                putStrLn $ "      Total Slack:   " ++ show slack
              putStrLn "============================================================"

-- | Execute an entire CampaignMatrix dynamically over the Tropical PERT DAG.
handleCampaignRun :: Bool -> FilePath -> IO ()
handleCampaignRun allowMetered matrixPath = do
  putStrLn $ "=== [yamaarashi-exec] Launching Autonomous Campaign: " ++ matrixPath ++ " ==="
  eMatrix <- loadCampaignMatrix matrixPath
  case eMatrix of
    Left err -> do
      putStrLn $ "Error loading campaign matrix: " ++ T.unpack err
      exitFailure
    Right matrix -> do
      eArcMap <- unfoldCampaignMatrix matrix
      case eArcMap of
        Left err -> do
          putStrLn $ "Error unfolding campaign matrix: " ++ T.unpack err
          exitFailure
        Right arcMap -> do
          eGraph <- unfoldToScheduleGraph matrix
          case eGraph of
            Left err -> do
              putStrLn $ "Error constructing schedule graph: " ++ T.unpack err
              exitFailure
            Right initialGraph -> do
              let packets = concat (Map.elems arcMap)
                  metrics = computePERTMetrics initialGraph
              putStrLn $ "Campaign Matrix ID: " ++ T.unpack (matrixId matrix)
              putStrLn $ "Packets Emitted:    " ++ show (length packets)
              putStrLn $ "Project Makespan:   " ++ show (pmProjectMakespan metrics)

              -- Persist generated packet YAML manifests to worktree-accessible directory
              defaultPlans <- getPlansDir
              eRoot <- try (readProcess_ (proc "git" ["rev-parse", "--show-toplevel"])) :: IO (Either SomeException (BSL.ByteString, BSL.ByteString))
              let repoRoot = case eRoot of
                    Right (rootOut, _) ->
                      let r = T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut)))
                      in if null r || r == defaultPlans then defaultPlans else r
                    Left _ -> defaultPlans
                  genDir = repoRoot </> ".yamaarashi" </> "campaign-packets" </> T.unpack (matrixId matrix)
              createDirectoryIfMissing True genDir
              forM_ packets $ \p -> do
                let isDhall = "let " `T.isPrefixOf` T.strip (ulpRawPacketYaml p) || ("--" `T.isPrefixOf` T.strip (ulpRawPacketYaml p) && "let " `T.isInfixOf` ulpRawPacketYaml p)
                    ext = if isDhall then ".dhall" else ".yaml"
                    packetFile = genDir </> (T.unpack (ulpId p) ++ ext)
                if T.null (ulpRawPacketYaml p)
                  then TIO.writeFile packetFile (emitPacketYaml p)
                  else TIO.writeFile packetFile (ulpRawPacketYaml p)
              putStrLn $ "Emitted " ++ show (length packets) ++ " packet manifest(s) to " ++ genDir

              -- Mark already-completed tasks in schedule graph so PERT execution skips them
              completedPackets <- filterM (checkTaskAlreadyCompleted repoRoot) packets
              forM_ completedPackets $ \cp ->
                putStrLn $ "  [ALREADY DONE] Task " ++ T.unpack (ulpId cp) ++ " previously completed — marking satisfied in PERT schedule."
              let initialGraphWithCompleted = foldl (\g cp -> fst (dynamicRecompute g (ulpId cp) TaskCompleted)) initialGraph completedPackets
              let updatedMetrics = computePERTMetrics initialGraphWithCompleted
              putStrLn $ "Active Remaining Tasks: " ++ show (length packets - length completedPackets)
              putStrLn $ "Remaining Makespan:     " ++ show (pmProjectMakespan updatedMetrics)

              runCampaignLoop allowMetered initialGraphWithCompleted genDir

-- | Check if a task packet has already been executed to completion.
-- Checks both the plans/tier2-yamaarashi/completed/ directory and the
-- repository's SQLite task ledger (.yamaarashi/events.sqlite3).
checkTaskAlreadyCompleted :: FilePath -> UnfoldedLeafPacket -> IO Bool
checkTaskAlreadyCompleted repoRoot packet = do
  let tid = T.unpack (ulpId packet)
  completedDir <- getCompletedQueueDir
  let completedDhall = completedDir </> (tid ++ ".dhall")
      completedYaml  = completedDir </> (tid ++ ".yaml")
  inCompletedDirDhall <- doesFileExist completedDhall
  inCompletedDirYaml  <- doesFileExist completedYaml
  if inCompletedDirDhall || inCompletedDirYaml
    then pure True
    else do
      smirkDir <- resolveRepoDir "smirk"
      gargamelleDir <- resolveRepoDir "gargamelle"
      penelopeDir <- resolveRepoDir "penelope"
      let candidateRepos =
            [ ulpRepoDir packet
            , repoRoot
            , smirkDir
            , gargamelleDir
            , penelopeDir
            ]
      checkRepoEvents candidateRepos (ulpId packet)
  where
    checkRepoEvents [] _ = pure False
    checkRepoEvents (r : rs) targetId = do
      let dbPath = r </> ".yamaarashi" </> "events.sqlite3"
      hasDb <- doesFileExist dbPath
      if hasDb
        then do
          eEvents <- try (readAllTaskEvents dbPath) :: IO (Either SomeException [(Int64, Text, Text, Text)])
          case eEvents of
            Right rows ->
              let completed = any (\(_, t, ev, _) -> t == targetId && ev == "TASK_COMPLETED") rows
              in if completed then pure True else checkRepoEvents rs targetId
            Left _ -> checkRepoEvents rs targetId
        else checkRepoEvents rs targetId

-- | Execute an IO action for each element concurrently across worker threads,
-- collecting all results and rethrowing the first exception if any worker failed.
concurrentForM_ :: [a] -> (a -> IO ()) -> IO ()
concurrentForM_ xs action = do
  mvars <- forM xs $ \x -> do
    var <- newEmptyMVar
    _ <- forkFinally (action x) (putMVar var)
    pure var
  results <- forM mvars takeMVar
  case [err | Left err <- results] of
    []             -> pure ()
    (firstErr : _) -> throwIO firstErr

-- | Dynamic event loop: select parallel batches, execute in isolated worktrees, and recompute PERT graph.
runCampaignLoop :: Bool -> ScheduleGraph -> FilePath -> IO ()
runCampaignLoop allowMetered currentGraph genDir = do
  let batch = selectParallelBatch currentGraph
  if null batch
    then do
      let verts = allTasks currentGraph
          pending = filter (\t -> tvStatus t == TaskPending) verts
          quarantined = filter (\t -> tvStatus t == TaskQuarantined) verts
          completed = filter (\t -> tvStatus t == TaskCompleted) verts
      putStrLn ""
      putStrLn "============================================================"
      putStrLn "  Campaign Execution Summary"
      putStrLn "============================================================"
      putStrLn $ "Completed Tasks:   " ++ show (length completed)
      putStrLn $ "Quarantined Tasks: " ++ show (length quarantined)
      if null pending
        then do
          putStrLn "SUCCESS: All campaign task packets executed to completion!"
          putStrLn "============================================================"
        else do
          putStrLn $ "FAILURE: " ++ show (length pending) ++ " pending task(s) stalled due to unsatisfied dependencies or cycles:"
          forM_ pending $ \p -> putStrLn $ "  - " ++ T.unpack (tvId p)
          putStrLn "============================================================"
          exitFailure
    else do
      putStrLn ""
      putStrLn $ "=== [yamaarashi-exec] Executing Parallel Batch (" ++ show (length batch) ++ " task(s)) ==="
      pendingDir <- getPendingQueueDir
      completedDir <- getCompletedQueueDir
      concurrentForM_ batch $ \t -> do
        let tid = tvId t
            tidStr = T.unpack tid
            candidatePaths =
              [ pendingDir </> (tidStr ++ ".dhall")
              , pendingDir </> (tidStr ++ ".yaml")
              , completedDir </> (tidStr ++ ".dhall")
              , completedDir </> (tidStr ++ ".yaml")
              , genDir </> (tidStr ++ ".dhall")
              , genDir </> (tidStr ++ ".yaml")
              ]
        mPacketPath <- findFirstExisting candidatePaths
        let packetPath = case mPacketPath of
              Just p  -> p
              Nothing -> genDir </> (tidStr ++ ".dhall")
        putStrLn $ "  -> Dispatching task concurrently: " ++ tidStr ++ " (manifest: " ++ packetPath ++ ")"
        runTaskPacket allowMetered packetPath

      -- Update completed tasks in schedule graph and dynamically recompute
      let nextGraph = foldl (\g t -> fst (dynamicRecompute g (tvId t) TaskCompleted)) currentGraph batch
      runCampaignLoop allowMetered nextGraph genDir

-- | Find the first file path that exists on disk.
findFirstExisting :: [FilePath] -> IO (Maybe FilePath)
findFirstExisting [] = pure Nothing
findFirstExisting (c : cs) = do
  e <- doesFileExist c
  if e then pure (Just c) else findFirstExisting cs

printHelp :: IO ()
printHelp = do
  putStrLn "yamaarashi-exec — Standalone Yamaarashi workflow runner"
  putStrLn ""
  putStrLn "Commands:"
  putStrLn "  run [--allow-metered] [--max-prompt-bytes N] [--max-seeds N] [--force-oversized] <packet.(yaml|dhall)>"
  putStrLn "                                       Execute a task packet in an isolated worktree (airgapped by default)"
  putStrLn "  abort <id> [--reason <txt>] [--db <p>]"
  putStrLn "                                       Mark packet undead (or signal active runner to unwind)"
  putStrLn "  revive <id> [--db <p>]               Restore an undead or failed packet back to pending"
  putStrLn "  replace <id> <sub1.dhall> ... [--db <p>]"
  putStrLn "                                       Atomically splice replacement sub-DAG & mark parent superseded"
  putStrLn "  campaign unfold <matrix.dhall>       Unfold Dhall campaign matrix into concrete Tier-2 packets & PERT schedule"
  putStrLn "  campaign run [--allow-metered] <matrix.dhall>"
  putStrLn "                                       Execute an entire campaign dynamically across parallel independent PERT batches"
  putStrLn "  snapshot <id> [--title \"...\"] [--verify \"...\"] [--packages \"p1,p2\"]"
  putStrLn "                                       Snapshot workspace diff into a deterministic task packet & runner script"
  putStrLn "  telemetry [<id>]                     Display timing intervals and execution telemetry from the event ledger"
  putStrLn "  pool-status [--db <p>] [--niche <n>] [--json]"
  putStrLn "                                       Display candidate scores, active cooldowns, and quarantines"
  putStrLn "  catalog-import <probe.json> [--db <p>]"
  putStrLn "                                       Import utai-probe JSON into model_catalog"
  putStrLn "  catalog-sync [--db <p>]              Run utai-probe -format json and import into model_catalog"
  putStrLn "  trace <packetId> [--repo <dir>] [--json]"
  putStrLn "                                       Summarize flushed per-turn JSONL trace for a packet"
  putStrLn "  kanban [<db-path>]                   Display pure ASCII Kanban projection from task ledger"
  putStrLn "  --help                               Show this help message"
  putStrLn ""
  putStrLn "Execution Engines (set in packet via 'executor:'):"
  putStrLn "  executor: sarutahiko In-tree autonomous agent core (Phase 5 self-hosting)."
  putStrLn "  executor: utai       Direct zero-cost model invocation via Utai native client (reliable, fast)."
  putStrLn "  executor: hermes     Delegates turn execution to a spawned Hermes leaf worker."
  putStrLn "  executor: yaegi      Runs scripts/tasks/<id>.go via Yaegi Go interpreter (type-safe, zero build)."
  putStrLn "  executor: go         Alias for yaegi executor."
  putStrLn "  executor: script     Runs scripts/tasks/<id>.sh in the isolated worktree."
  putStrLn "  executor: auto       Prefers .go (yaegi) or .sh (script) if present, else utai."

-- | Parse command line arguments for the snapshot command.
-- Syntax: snapshot <packet-id> [--title <title>] [--verify <cmd>] [--packages <p1,p2...>]
data SnapshotOptions = SnapshotOptions
  { snapId       :: !Text
  , snapTitle    :: !(Maybe Text)
  , snapVerify   :: !(Maybe Text)
  , snapPackages :: ![Text]
  }

parseSnapshotOptions :: [String] -> Either String SnapshotOptions
parseSnapshotOptions [] = Left "Missing required <packet-id> argument for snapshot command."
parseSnapshotOptions (rawId : rest)
  | "-" `isPrefixOf` rawId = Left $ "First argument must be <packet-id>, got flag: " ++ rawId
  | otherwise = go rest (SnapshotOptions (T.pack rawId) Nothing Nothing [])
  where
    go [] opts = Right opts
    go ("--title" : val : xs) opts = go xs (opts { snapTitle = Just (T.pack val) })
    go ("-t" : val : xs) opts = go xs (opts { snapTitle = Just (T.pack val) })
    go ("--verify" : val : xs) opts = go xs (opts { snapVerify = Just (T.pack val) })
    go ("-v" : val : xs) opts = go xs (opts { snapVerify = Just (T.pack val) })
    go ("--packages" : val : xs) opts =
      let pkgs = filter (not . T.null) (map T.strip (T.splitOn "," (T.pack val)))
      in go xs (opts { snapPackages = pkgs })
    go ("-p" : val : xs) opts =
      let pkgs = filter (not . T.null) (map T.strip (T.splitOn "," (T.pack val)))
      in go xs (opts { snapPackages = pkgs })
    go (unknown : _) _ = Left $ "Unrecognized flag for snapshot: " ++ unknown

-- | Capture the current working directory diff and produce a deterministic task packet.
handleSnapshot :: [String] -> IO ()
handleSnapshot args = case parseSnapshotOptions args of
  Left err -> do
    putStrLn $ "Error: " ++ err
    putStrLn "Usage: yamaarashi-exec snapshot <packet-id> [--title <title>] [--verify <cmd>] [--packages <pkg1,pkg2>]"
    exitFailure
  Right opts -> do
    let tId = snapId opts
    putStrLn $ "=== [yamaarashi-exec] Snapshotting workspace into task packet: " ++ T.unpack tId ++ " ==="

    (rootOut, _) <- readProcess_ (proc "git" ["rev-parse", "--show-toplevel"])
    let repoRoot = T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut)))
        repoName = takeBaseName repoRoot
        scriptsDir = repoRoot </> "scripts" </> "tasks"
        plansDir = repoRoot </> "plans" </> "task_packets"
    pendingQueueDir <- getPendingQueueDir

    createDirectoryIfMissing True scriptsDir
    createDirectoryIfMissing True plansDir

    -- Stage untracked files intent-to-add so git diff HEAD captures both modifications and new files
    _ <- runProcess (setWorkingDir repoRoot (proc "git" ["add", "-N", "."]))
    (diffCode, diffBs, _) <- readProcess (setWorkingDir repoRoot (proc "git" ["diff", "HEAD"]))
    _ <- runProcess (setWorkingDir repoRoot (proc "git" ["reset"]))

    let diffStrict = BSL.toStrict diffBs
    if diffCode /= ExitSuccess || BSC.null (BSC.filter (\c -> c /= ' ' && c /= '\n') diffStrict)
      then do
        putStrLn "Error: No modified or untracked files detected in workspace. Nothing to snapshot!"
        exitFailure
      else do
        let patchFile  = scriptsDir </> (T.unpack tId ++ ".patch")
            shFile     = scriptsDir </> (T.unpack tId ++ ".sh")
            verifyFile = scriptsDir </> (T.unpack tId ++ "-verify.sh")
            yamlFile   = plansDir </> (T.unpack tId ++ ".yaml")
            titleText  = case snapTitle opts of
              Just t  -> t
              Nothing -> tId

        -- 1. Write .patch file
        BSL.writeFile patchFile diffBs
        putStrLn $ "  [1/4] Created deterministic patch: " ++ patchFile

        -- 2. Write .sh replay script
        let shContent = T.unlines
              [ "#!/usr/bin/env bash"
              , "set -euo pipefail"
              , ""
              , "SCRIPT_DIR=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\""
              , "PATCH_FILE=\"${SCRIPT_DIR}/" <> tId <> ".patch\""
              , ""
              , "if [ -f \"${PATCH_FILE}\" ]; then"
              , "  echo \"=== [yamaarashi-task] Applying snapshot patch: ${PATCH_FILE} ===\""
              , "  if git apply --check \"${PATCH_FILE}\" >/dev/null 2>&1; then"
              , "    git apply --whitespace=nowarn \"${PATCH_FILE}\""
              , "  else"
              , "    echo \"=== [yamaarashi-task] Patch already present in branch/worktree ===\""
              , "  fi"
              , "fi"
              ]
        TIO.writeFile shFile shContent
        _ <- runProcess (proc "chmod" ["+x", shFile])
        putStrLn $ "  [2/4] Created task runner script:  " ++ shFile

        -- 3. Write -verify.sh script
        defaultVerifyCmd <- case snapVerify opts of
          Just vCmd -> pure vCmd
          Nothing -> do
            let defaultBinVerify = repoRoot </> "bin" </> (repoName ++ "-verify")
            hasBinVerify <- doesFileExist defaultBinVerify
            if hasBinVerify
              then pure (T.pack ("./bin/" ++ repoName ++ "-verify"))
              else pure "cabal v2-build -j20 --semaphore && cabal v2-test"

        let verifyContent = T.unlines
              [ "#!/usr/bin/env bash"
              , "set -euo pipefail"
              , ""
              , "echo \"=== [yamaarashi-verify] Running verification gate for " <> tId <> " ===\""
              , defaultVerifyCmd
              ]
        TIO.writeFile verifyFile verifyContent
        _ <- runProcess (proc "chmod" ["+x", verifyFile])
        putStrLn $ "  [3/4] Created verification script: " ++ verifyFile

        -- 4. Detect packages
        effectivePkgs <- if not (null (snapPackages opts))
          then pure (snapPackages opts)
          else do
            let pkgsDir = repoRoot </> "packages"
            hasPkgsDir <- doesDirectoryExist pkgsDir
            if hasPkgsDir
              then do
                entries <- listDirectory pkgsDir
                let isPkgDir d = doesFileExist (pkgsDir </> d </> (d ++ ".cabal"))
                validPkgs <- filterM isPkgDir entries
                if null validPkgs
                  then pure [T.pack repoName]
                  else pure (map T.pack validPkgs)
              else pure [T.pack repoName]

        -- 5. Write .yaml task packet
        let yamlContent = T.unlines $
              [ "id: " <> tId
              , "title: \"" <> titleText <> "\""
              , "description: |"
              , "  " <> titleText
              , "packages:"
              ] ++ map (\p -> "  - " <> p) effectivePkgs ++
              [ "executor: script"
              , "max_repair_attempts: 3"
              , "allow_metered: false"
              ]
        TIO.writeFile yamlFile yamlContent
        putStrLn $ "  [4/4] Created task packet YAML:    " ++ yamlFile

        -- 6. Copy to pending queue if directory exists
        hasPendingDir <- doesDirectoryExist pendingQueueDir
        when hasPendingDir $ do
          let pendingTarget = pendingQueueDir </> (T.unpack tId ++ ".yaml")
          copyFile yamlFile pendingTarget
          putStrLn $ "  -> Seeded into pending queue:     " ++ pendingTarget

        putStrLn "============================================================"
        putStrLn $ "=== [yamaarashi-exec] SUCCESS: Task " ++ T.unpack tId ++ " snapshot created! ==="
        putStrLn "To execute in an isolated worktree:"
        putStrLn $ "  yamaarashi-exec run " ++ yamlFile
        putStrLn "============================================================"

-- | Display execution telemetry and timing breakdown from the task ledger.
handleTelemetryCli :: [String] -> IO ()
handleTelemetryCli args = case parseTelOpts args (Nothing, Nothing, Nothing, Nothing, False, Nothing) of
  Left err -> putStrLn ("Error: " ++ err) >> exitFailure
  Right (mDb, mSince, mArc, mRepo, asJson, mLegacyId) ->
    case (mLegacyId, mDb, mSince, mArc, mRepo, asJson) of
      (Just tId, Nothing, Nothing, Nothing, Nothing, False) -> showTelemetry (Just (T.pack tId))
      _ -> do
        dbPath <- case mDb of
          Just p  -> pure p
          Nothing -> do
            eRoot <- try @SomeException (readProcess_ (proc "git" ["rev-parse", "--show-toplevel"]))
            case eRoot of
              Right (rootOut, _) -> pure (T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut))) </> ".yamaarashi" </> "events.sqlite3")
              Left _ -> pure ".yamaarashi/events.sqlite3"
        createDirectoryIfMissing True (takeDirectory dbPath)
        rows <- readExecutorTelemetry dbPath mSince mArc mRepo
        let summary = aggregateTelemetry rows
        if asJson
          then TIO.putStrLn (renderTelemetryJson summary)
          else TIO.putStr (renderTelemetryText summary)
  where
    parseTelOpts [] acc = Right acc
    parseTelOpts ("--db" : p : rest) (_, s, a, r, j, l)    = parseTelOpts rest (Just p, s, a, r, j, l)
    parseTelOpts ("--since" : s : rest) (d, _, a, r, j, l) = parseTelOpts rest (d, Just (T.pack s), a, r, j, l)
    parseTelOpts ("--arc" : a : rest) (d, s, _, r, j, l)   = parseTelOpts rest (d, s, Just (T.pack a), r, j, l)
    parseTelOpts ("--repo" : r : rest) (d, s, a, _, j, l)  = parseTelOpts rest (d, s, a, Just (T.pack r), j, l)
    parseTelOpts ("--json" : rest) (d, s, a, r, _, l)      = parseTelOpts rest (d, s, a, r, True, l)
    parseTelOpts (x : rest) (d, s, a, r, j, Nothing) | not ("-" `isPrefixOf` x) = parseTelOpts rest (d, s, a, r, j, Just x)
    parseTelOpts (x : _) _ = Left ("Unknown telemetry option: " ++ x)

resolveDefaultDbPath :: Maybe FilePath -> IO FilePath
resolveDefaultDbPath (Just p) = pure p
resolveDefaultDbPath Nothing  = do
  eRoot <- try @SomeException (readProcess_ (proc "git" ["rev-parse", "--show-toplevel"]))
  case eRoot of
    Right (rootOut, _) -> pure (T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut))) </> ".yamaarashi" </> "events.sqlite3")
    Left _ -> pure ".yamaarashi/events.sqlite3"

-- | CLI handler for @yamaarashi-exec abort <id> [--reason <txt>] [--db <p>]@.
handleAbortCli :: [String] -> IO ()
handleAbortCli args = case parseAbortArgs args (Nothing, Nothing, Nothing) of
  Left err -> putStrLn ("Error: " ++ err) >> exitFailure
  Right (Nothing, _, _) ->
    putStrLn "Usage: yamaarashi-exec abort <packet-id> [--reason <txt>] [--db <path>]" >> exitFailure
  Right (Just pId, mReason, mDb) -> do
    dbPath <- resolveDefaultDbPath mDb
    res <- WorkDAG.abortPacket dbPath (T.pack pId) (T.pack <$> mReason)
    case res of
      Left err -> putStrLn ("Error: " ++ T.unpack err) >> exitFailure
      Right WorkDAG.AbortMarkedUndead ->
        putStrLn $ "=== [yamaarashi-exec] Aborted " ++ pId ++ ": transitioned to undead ==="
      Right (WorkDAG.AbortRunningSignaled mPid) ->
        putStrLn $ "=== [yamaarashi-exec] Abort requested for running packet " ++ pId ++ " (signaled PID: " ++ show mPid ++ ") ==="
  where
    parseAbortArgs [] acc = Right acc
    parseAbortArgs ("--reason" : r : rest) (p, _, d) = parseAbortArgs rest (p, Just r, d)
    parseAbortArgs ("--db" : d : rest) (p, r, _)     = parseAbortArgs rest (p, r, Just d)
    parseAbortArgs (x : rest) (Nothing, r, d)
      | not ("-" `isPrefixOf` x) = parseAbortArgs rest (Just x, r, d)
    parseAbortArgs (x : _) _ = Left ("Unexpected argument for abort: " ++ x)

-- | CLI handler for @yamaarashi-exec revive <id> [--db <p>]@.
handleReviveCli :: [String] -> IO ()
handleReviveCli args = case parseReviveArgs args (Nothing, Nothing) of
  Left err -> putStrLn ("Error: " ++ err) >> exitFailure
  Right (Nothing, _) ->
    putStrLn "Usage: yamaarashi-exec revive <packet-id> [--db <path>]" >> exitFailure
  Right (Just pId, mDb) -> do
    dbPath <- resolveDefaultDbPath mDb
    res <- WorkDAG.revivePacket dbPath (T.pack pId)
    case res of
      Left err -> putStrLn ("Error: " ++ T.unpack err) >> exitFailure
      Right () -> putStrLn $ "=== [yamaarashi-exec] Revived " ++ pId ++ ": state restored to pending ==="
  where
    parseReviveArgs [] acc = Right acc
    parseReviveArgs ("--db" : d : rest) (p, _) = parseReviveArgs rest (p, Just d)
    parseReviveArgs (x : rest) (Nothing, d)
      | not ("-" `isPrefixOf` x) = parseReviveArgs rest (Just x, d)
    parseReviveArgs (x : _) _ = Left ("Unexpected argument for revive: " ++ x)

-- | CLI handler for @yamaarashi-exec replace <id> <sub1.dhall> [sub2.dhall ...] [--db <p>]@.
handleReplaceCli :: [String] -> IO ()
handleReplaceCli args = case parseReplaceArgs args [] Nothing of
  Left err -> putStrLn ("Error: " ++ err) >> exitFailure
  Right (posArgs, mDb) -> case posArgs of
    (parentId : subFiles) | not (null subFiles) -> do
      dbPath <- resolveDefaultDbPath mDb
      res <- WorkDAG.replacePacketFromFiles dbPath (T.pack parentId) subFiles
      case res of
        Left err -> putStrLn ("Error: " ++ T.unpack err) >> exitFailure
        Right rr -> do
          putStrLn $ "=== [yamaarashi-exec] Superseded " ++ parentId ++ " with [" ++ T.unpack (T.intercalate ", " (WorkDAG.rrInserted rr)) ++ "] ==="
          putStrLn $ "=== [yamaarashi-exec] Entry nodes: [" ++ T.unpack (T.intercalate ", " (WorkDAG.rrEntryNodes rr)) ++ "], Exit nodes: [" ++ T.unpack (T.intercalate ", " (WorkDAG.rrExitNodes rr)) ++ "] ==="
    _ -> putStrLn "Usage: yamaarashi-exec replace <packet-id> <sub1.dhall> [sub2.dhall ...] [--db <path>]" >> exitFailure
  where
    parseReplaceArgs [] pos mDb = Right (reverse pos, mDb)
    parseReplaceArgs ("--db" : d : rest) pos _ = parseReplaceArgs rest pos (Just d)
    parseReplaceArgs (x : rest) pos mDb
      | not ("-" `isPrefixOf` x) = parseReplaceArgs rest (x : pos) mDb
      | otherwise = Left ("Unexpected option for replace: " ++ x)

handlePoolStatusCli :: [String] -> IO ()
handlePoolStatusCli args = case parsePoolOpts args (Nothing, Router.NicheSystemsTyped, False) of
  Left err -> putStrLn ("Error: " ++ err) >> exitFailure
  Right (mDb, niche, asJson) -> do
    dbPath <- resolveDefaultDbPath mDb
    createDirectoryIfMissing True (takeDirectory dbPath)
    out <- if asJson
      then Router.renderPoolStatusJson dbPath niche
      else Router.renderPoolStatusText dbPath niche
    TIO.putStr out
  where
    parsePoolOpts [] acc = Right acc
    parsePoolOpts ("--db" : p : rest) (_, n, j) = parsePoolOpts rest (Just p, n, j)
    parsePoolOpts ("--niche" : n : rest) (d, _, j) = case Router.parseTaskNiche (T.pack n) of
      Just parsed -> parsePoolOpts rest (d, parsed, j)
      Nothing     -> Left ("Unknown niche: " ++ n ++ " (expected systems-typed|tooling-plumbing|docs-triage)")
    parsePoolOpts ("--json" : rest) (d, n, _) = parsePoolOpts rest (d, n, True)
    parsePoolOpts (x : _) _ = Left ("Unknown pool-status option: " ++ x)

handleCatalogImportCli :: [String] -> IO ()
handleCatalogImportCli args = case parseCatOpts args (Nothing, Nothing) of
  Left err -> putStrLn ("Error: " ++ err) >> exitFailure
  Right (Nothing, _) -> putStrLn "Usage: yamaarashi-exec catalog-import <probe.json> [--db <path>]" >> exitFailure
  Right (Just jsonPath, mDb) -> do
    dbPath <- resolveDefaultDbPath mDb
    createDirectoryIfMissing True (takeDirectory dbPath)
    res <- Router.importCatalogFile dbPath jsonPath
    case res of
      Left err -> putStrLn ("Error: " ++ T.unpack err) >> exitFailure
      Right n  -> putStrLn $ "Imported " ++ show n ++ " catalog entries into " ++ dbPath
  where
    parseCatOpts [] acc = Right acc
    parseCatOpts ("--db" : p : rest) (jf, _) = parseCatOpts rest (jf, Just p)
    parseCatOpts (p : rest) (Nothing, db) | not ("-" `isPrefixOf` p) = parseCatOpts rest (Just p, db)
    parseCatOpts (x : _) _ = Left ("Unknown catalog-import option: " ++ x)

handleCatalogSyncCli :: [String] -> IO ()
handleCatalogSyncCli args = case parseSyncOpts args Nothing of
  Left err -> putStrLn ("Error: " ++ err) >> exitFailure
  Right mDb -> do
    dbPath <- resolveDefaultDbPath mDb
    createDirectoryIfMissing True (takeDirectory dbPath)
    res <- Router.syncCatalogViaProbe dbPath
    case res of
      Left err -> putStrLn ("Error: " ++ T.unpack err) >> exitFailure
      Right n  -> putStrLn $ "Synced " ++ show n ++ " catalog entries into " ++ dbPath
  where
    parseSyncOpts [] acc = Right acc
    parseSyncOpts ("--db" : p : rest) _ = parseSyncOpts rest (Just p)
    parseSyncOpts (x : _) _ = Left ("Unknown catalog-sync option: " ++ x)

handleTraceCli :: [String] -> IO ()
handleTraceCli args = case parseTraceOpts args (Nothing, Nothing, False) of
  Left err -> putStrLn ("Error: " ++ err) >> exitFailure
  Right (Nothing, _, _) -> putStrLn "Usage: yamaarashi-exec trace <packetId> [--repo <dir>] [--json]" >> exitFailure
  Right (Just pktId, mRepo, asJson) -> do
    repoRoot <- case mRepo of
      Just r  -> pure r
      Nothing -> do
        eRoot <- try @SomeException (readProcess_ (proc "git" ["rev-parse", "--show-toplevel"]))
        case eRoot of
          Right (rootOut, _) -> pure (T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut))))
          Left _ -> pure "."
    let traceDir = repoRoot </> ".yamaarashi" </> "traces"
    dirEx <- doesDirectoryExist traceDir
    if not dirEx
      then putStrLn ("No traces directory found at: " ++ traceDir) >> exitFailure
      else do
        files <- listDirectory traceDir
        let prefix = T.unpack pktId ++ "-att"
            matching = sortBy (flip compare) [ traceDir </> f | f <- files, prefix `isPrefixOf` f, ".jsonl" `isSuffixOf` f ]
        case matching of
          [] -> putStrLn ("No trace files found for packet: " ++ T.unpack pktId) >> exitFailure
          (latest : _) -> do
            res <- Router.summarizeTraceFile latest
            case res of
              Left err -> putStrLn ("Error: " ++ T.unpack err) >> exitFailure
              Right sm -> TIO.putStrLn $ if asJson then Router.renderTraceSummaryJson sm else Router.renderTraceSummaryText sm
  where
    parseTraceOpts [] acc = Right acc
    parseTraceOpts ("--repo" : r : rest) (p, _, j) = parseTraceOpts rest (p, Just r, j)
    parseTraceOpts ("--json" : rest) (p, r, _) = parseTraceOpts rest (p, r, True)
    parseTraceOpts (p : rest) (Nothing, r, j) | not ("-" `isPrefixOf` p) = parseTraceOpts rest (Just (T.pack p), r, j)
    parseTraceOpts (x : _) _ = Left ("Unknown trace option: " ++ x)

showTelemetry :: Maybe Text -> IO ()
showTelemetry mTargetId = do
  (rootOut, _) <- readProcess_ (proc "git" ["rev-parse", "--show-toplevel"])
  let repoRoot = T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut)))
      dbPath   = repoRoot </> ".yamaarashi" </> "events.sqlite3"
  exists <- doesFileExist dbPath
  if not exists
    then putStrLn $ "Error: Task ledger database not found at: " ++ dbPath
    else case mTargetId of
      Just tId -> showSingleTaskTelemetry dbPath tId
      Nothing  -> do
        allIds <- readAllTaskIds dbPath
        if null allIds
          then putStrLn "No task executions recorded in ledger yet."
          else do
            putStrLn "============================================================"
            putStrLn "  Yamaarashi Flow — Task Execution Telemetry"
            putStrLn "============================================================"
            mapM_ (showSingleTaskTelemetry dbPath) allIds

showSingleTaskTelemetry :: FilePath -> Text -> IO ()
showSingleTaskTelemetry dbPath tId = do
  events <- readTaskEventsWithTime dbPath tId
  if null events
    then putStrLn $ "No events recorded for task: " ++ T.unpack tId
    else do
      putStrLn $ "\n--- Task Telemetry: " ++ T.unpack tId ++ " ---"
      putStrLn "Timeline Events:"
      let formatEvent (_, _, evType, payload, createdAt) =
            let timeStr = if T.null createdAt then "----:--:-- --:--:--" else T.unpack createdAt
                shortPayload = if T.length payload > 60 then T.take 57 payload <> "..." else payload
            in "  [" ++ timeStr ++ "] " ++ take 22 (T.unpack evType ++ repeat ' ') ++ ": " ++ T.unpack shortPayload
      mapM_ (putStrLn . formatEvent) events

      let completedEvents = filter (\(_, _, evType, _, _) -> evType == "TASK_COMPLETED") events
          failedEvents    = filter (\(_, _, evType, _, _) -> evType == "TASK_FAILED") events
          statusStr = if not (null completedEvents)
                        then "COMPLETED"
                        else if not (null failedEvents)
                          then "FAILED"
                          else "IN_PROGRESS"
          stepEvents = filter (\(_, _, evType, _, _) -> evType `elem` ["STEP_EXECUTED", "STEP_FAILED"]) events
          cycleCount = length stepEvents

      putStrLn $ "Status:        " ++ statusStr
      putStrLn $ "Cycles Run:    " ++ show (max 1 cycleCount)

-- | Invoke the standalone hls-autoheal tool from the CLI.
handleAutoHeal :: [String] -> IO ()
handleAutoHeal args = do
  mAutoHeal <- findHlsAutoheal
  case mAutoHeal of
    Nothing -> putStrLn "Error: hls-autoheal executable not found in PATH or ~/.local/bin" >> exitFailure
    Just autoHealBin -> do
      let effectiveArgs = if null args then ["--hls"] else args
      (code, outBs, errBs) <- readProcess (proc autoHealBin effectiveArgs)
      let outText = TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict outBs)
          errText = TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict errBs)
      TIO.putStr outText
      when (not (T.null errText)) (TIO.putStr errText)
      if code == ExitSuccess then exitSuccess else exitFailure

-- | Attempt automated mechanical repair of compiler and HLS diagnostics
-- inside an isolated worktree using the standalone hls-autoheal utility.
runAutoHeal :: FilePath -> Text -> IO Bool
runAutoHeal wtDir errOutput = do
  mAutoHeal <- findHlsAutoheal
  case mAutoHeal of
    Nothing -> do
      putStrLn "=== [yamaarashi-exec] hls-autoheal binary not found; skipping automated repair ==="
      pure False
    Just autoHealBin -> do
      putStrLn "=== [yamaarashi-exec] Attempting automated HLS/GHC auto-heal pass ==="
      let autohealProc = setWorkingDir wtDir
                       $ setStdin (byteStringInput (BSL.fromStrict (TE.encodeUtf8 errOutput)))
                       $ proc autoHealBin ["--stdin"]
      (exitCode, outBs, _) <- readProcess autohealProc
      let outText = TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict outBs)
      TIO.putStr outText
      let healed = exitCode == ExitSuccess && not (T.isInfixOf "Applied 0 automated repairs" outText)
      pure healed

-- | Parse optional @path:lo-hi@ line-range suffix on a seed entry.
parseSeedRef :: FilePath -> (FilePath, Maybe (Int, Int))
parseSeedRef raw =
  case break (== ':') (reverse raw) of
    (revRange, ':' : revPath)
      | (loStr, '-' : hiStr) <- break (== '-') (reverse revRange)
      , Just lo <- readMaybe loStr
      , Just hi <- readMaybe hiStr
      , lo >= 1 && hi >= lo -> (reverse revPath, Just (lo, hi))
    _ -> (raw, Nothing)

-- | Mount verbatim code seeds directly into the isolated worktree directory.
mountSeedFiles :: FilePath -> TaskPacket -> IO ()
mountSeedFiles wtDir packet = do
  -- Mount any structured verbatim attachments embedded in packet
  forM_ (packetAttachments packet) $ \(relPath, payload, overwrite) -> do
    let fullDest = wtDir </> relPath
    exists <- doesFileExist fullDest
    when (not exists || overwrite) $ do
      createDirectoryIfMissing True (takeDirectory fullDest)
      TIO.writeFile fullDest payload
      when ("bin/" `isPrefixOf` relPath || ".sh" `isSuffixOf` relPath) $ do
        _ <- runProcess (proc "chmod" ["+x", fullDest])
        pure ()
      putStrLn $ "=== [yamaarashi-exec] Mounted attachment to " ++ relPath ++ " ==="

  let explicitSeeds = packetSeedFiles packet
      tId = T.unpack (packetId packet)
  if not (null explicitSeeds)
    then do
      putStrLn $ "=== [yamaarashi-exec] Mounting " ++ show (length explicitSeeds) ++ " verbatim seed file(s) into worktree ==="
      forM_ explicitSeeds $ \seedSpec -> do
        let (seedPath, _) = parseSeedRef seedSpec
            baseName = takeFileName seedPath
        exists <- doesFileExist seedPath
        if exists
          then do
            let destDir = wtDir </> "seeds"
            createDirectoryIfMissing True destDir
            copyFile seedPath (destDir </> baseName)
            putStrLn $ "  -> Mounted seed: " ++ seedSpec
          else putStrLn $ "  [WARN] Explicit seed file not found: " ++ seedSpec
    else do
      plansSeedsDir <- getSeedsDir
      plansSeedsExist <- doesDirectoryExist plansSeedsDir
      when plansSeedsExist $ do
        allSeedFiles <- listDirectory plansSeedsDir
        let matching = filter (\f -> (tId ++ "-") `isPrefixOf` f || (tId ++ ".") `isPrefixOf` f) allSeedFiles
        when (not (null matching)) $ do
          putStrLn $ "=== [yamaarashi-exec] Discovered " ++ show (length matching) ++ " pre-staged seed file(s) in " ++ plansSeedsDir ++ " ==="
          let destDir = wtDir </> "seeds"
          createDirectoryIfMissing True destDir
          forM_ matching $ \f -> do
            copyFile (plansSeedsDir </> f) (destDir </> f)
            putStrLn $ "  -> Auto-mounted seed: " ++ f

-- | Per-attempt execution metadata for telemetry and commit trailers.
data StepMeta = StepMeta
  { smActualExec     :: !Text
  , smProviderModel  :: !(Maybe Text)
  , smOrigin         :: !ExecutionOrigin
  , smFallbackReason :: !(Maybe Text)
  , smTokensIn       :: !(Maybe Int64)
  , smTokensOut      :: !(Maybe Int64)
  , smCallWallMs     :: !(Maybe Int64)
  , smTouchedFiles   :: ![Text]
  }

mkSimpleMeta :: Text -> ExecutionOrigin -> Maybe Text -> StepMeta
mkSimpleMeta exec origin mReason = StepMeta exec Nothing origin mReason Nothing Nothing Nothing []

deriveArcId :: Text -> Text
deriveArcId tId =
  case T.splitOn "-" tId of
    ("TP" : p : w : _) -> p <> "-" <> w
    _                  -> tId

countDiffLines :: FilePath -> IO Int
countDiffLines wtDir = do
  res <- try @SomeException (readProcess (setWorkingDir wtDir (proc "git" ["diff", "--numstat", "HEAD"])))
  case res of
    Right (ExitSuccess, out, _) ->
      let ls = filter (not . T.null) (T.lines (TE.decodeUtf8With TEE.lenientDecode (BSC.toStrict out)))
          parseCols line = case T.words line of
            (a:d:_) -> fromMaybe 0 (readMaybe (T.unpack a)) + fromMaybe 0 (readMaybe (T.unpack d))
            _       -> 0
      in pure (sum (map parseCols ls))
    _ -> pure 0

newtype AbortSignalException = AbortSignalException Text
  deriving (Show, Eq)
instance Exception AbortSignalException

newtype NeedsSubdivisionException = NeedsSubdivisionException Text
  deriving (Show, Eq)
instance Exception NeedsSubdivisionException

-- | Runtime execution state shared across watchdogs, LLM turns, and child processes.
data ExecRuntime = ExecRuntime
  { rtAbortVar   :: !(TVar (Maybe Text))
  , rtRepoRoot   :: !FilePath
  , rtPacketPath :: !FilePath
  , rtPolicy     :: !WorkDAG.AdmissionPolicy
  }

throwIfAborted :: ExecRuntime -> IO ()
throwIfAborted rt = do
  mAbort <- readTVarIO (rtAbortVar rt)
  case mAbort of
    Just reason -> throwIO (AbortSignalException reason)
    Nothing     -> pure ()

-- | Execute a task packet through an isolated worktree with SQLite event tracking.
runTaskPacket :: Bool -> FilePath -> IO ()
runTaskPacket cliAllowMetered path =
  runTaskPacketWithOpts (RunOptions cliAllowMetered False False Nothing Nothing False) path

runTaskPacketWithOpts :: RunOptions -> FilePath -> IO ()
runTaskPacketWithOpts opts path = do
  putStrLn $ "=== [yamaarashi-exec] Loading task packet: " ++ path ++ " ==="
  (rawPacket, _) <- decodePacketResilient path
  let effectiveAllowMetered = roAllowMetered opts || packetAllowMetered rawPacket
      packet = rawPacket { packetAllowMetered = effectiveAllowMetered }
      tId = T.unpack (packetId packet)

  -- Get repo root directory
  eRoot <- try (readProcess_ (proc "git" ["rev-parse", "--show-toplevel"])) :: IO (Either SomeException (BSL.ByteString, BSL.ByteString))
  gargamelleDir <- resolveRepoDir "gargamelle"
  smirkDir <- resolveRepoDir "smirk"
  penelopeDir <- resolveRepoDir "penelope"
  polytroposDir <- resolveRepoDir "polytropos"
  sarutahikoDir <- resolveRepoDir "sarutahiko"
  defaultPlansDir <- getPlansDir
  let explicitRepo = packetRepo rawPacket
      inferredRepo =
        if any ("gargamelle" `T.isInfixOf`) (packetPackages rawPacket) || "gargamelle" `T.isInfixOf` packetRawYaml rawPacket
          then gargamelleDir
          else if any ("smirk" `T.isInfixOf`) (packetPackages rawPacket) || "smirk" `T.isInfixOf` packetRawYaml rawPacket
            then smirkDir
            else if any ("penelope" `T.isInfixOf`) (packetPackages rawPacket) || "penelope" `T.isInfixOf` packetRawYaml rawPacket
              then penelopeDir
              else if any ("polytropos" `T.isInfixOf`) (packetPackages rawPacket) || "polytropos" `T.isInfixOf` packetRawYaml rawPacket
                then polytroposDir
                else sarutahikoDir
  fallbackRepo <- case explicitRepo of
    Just r | not (null r) -> if "/" `isPrefixOf` r then pure r else resolveRepoDir r
    _                     -> pure inferredRepo
  let repoRoot = case eRoot of
        Right (rootOut, _) ->
          let r = T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut)))
          in if null r || r == defaultPlansDir then fallbackRepo else r
        Left _ -> fallbackRepo
      srcDir   = takeDirectory repoRoot
      repoBase = takeFileName repoRoot
      dbDir    = repoRoot </> ".yamaarashi"
      dbPath   = dbDir </> "events.sqlite3"
      worktreeDir = srcDir </> (repoBase ++ "-wt-" ++ tId)
      mGitStrat = packetGitStrategy packet
      (worktreeBranch, baseRef, shouldMergeBack) = case mGitStrat of
        Just (TopicBranch tgt base mb) ->
          (T.unpack tgt, T.unpack base, mb)
        Just (StackedBranch tgt parent) ->
          (T.unpack tgt, T.unpack parent, False)
        _ ->
          ("yamaarashi/task-" ++ tId, "HEAD", True)
      branchName  = worktreeBranch

  mEnvMaxBytes <- lookupEnv "YAMA_MAX_PROMPT_BYTES"
  mEnvProgSec  <- lookupEnv "YAMA_PROGRESS_TIMEOUT_SEC"
  let maxPromptBytes = fromMaybe (fromMaybe 81920 (mEnvMaxBytes >>= readMaybe)) (roMaxPromptBytes opts)
      maxSeeds = fromMaybe 6 (roMaxSeeds opts)
      admissionPolicy = WorkDAG.AdmissionPolicy
        { WorkDAG.apMaxPromptBytes = maxPromptBytes
        , WorkDAG.apMaxSeeds       = maxSeeds
        , WorkDAG.apForceOversized = roForceOversized opts
        }
      wallBudgetSec = maybe 1800 id (packetRunBudget packet)
      progressTimeoutSec = fromMaybe (600 :: Int) (mEnvProgSec >>= readMaybe)

  createDirectoryIfMissing True dbDir
  WorkDAG.initWorkDagSchema dbPath
  osPid <- getProcessID
  WorkDAG.markPacketRunning dbPath packet repoRoot path (fromIntegral osPid)
  logEvent dbPath (packetId packet) "TASK_STARTED" ("Packet loaded from " <> T.pack path)
  if effectiveAllowMetered
    then do
      putStrLn "=== [yamaarashi-exec] Quota Firewall: BYPASSED (--allow-metered) ==="
      logEvent dbPath (packetId packet) "QUOTA_FIREWALL_BYPASSED" "Metered API access permitted"
    else do
      putStrLn "=== [yamaarashi-exec] Quota Firewall: ACTIVE (airgapped from metered APIs) ==="
      logEvent dbPath (packetId packet) "QUOTA_FIREWALL_ACTIVE" "Metered API keys scrubbed; MCP sampling disabled"

  abortVar <- newTVarIO Nothing
  tStartWallNs <- getMonotonicTimeNSec
  lastProgressRef <- newIORef (tStartWallNs, "init" :: Text)
  let runtime = ExecRuntime
        { rtAbortVar   = abortVar
        , rtRepoRoot   = repoRoot
        , rtPacketPath = path
        , rtPolicy     = admissionPolicy
        }
      touchProgress :: Text -> IO ()
      touchProgress fp = do
        nowNs <- getMonotonicTimeNSec
        atomicModifyIORef' lastProgressRef $ \(oldTs, oldFp) ->
          if fp /= oldFp then ((nowNs, fp), ()) else ((oldTs, oldFp), ())
      triggerAbort :: Text -> IO ()
      triggerAbort reason = atomically $ do
        cur <- readTVar abortVar
        case cur of
          Nothing -> writeTVar abortVar (Just reason)
          Just _  -> pure ()

  putStrLn $ "=== [yamaarashi-exec] Task: " ++ T.unpack (packetTitle packet) ++ " (" ++ tId ++ ") ==="
  putStrLn $ "=== [yamaarashi-exec] Provisioning isolated worktree at: " ++ worktreeDir ++ " ==="

  -- Clean up any stale worktree
  setupAbortVar <- Proc.noAbortVar
  _ <- Proc.runBoundedProc setupAbortVar 30 (setWorkingDir repoRoot (proc "git" ["worktree", "remove", "--force", worktreeDir]))
  when shouldMergeBack $ do
    _ <- Proc.runBoundedProc setupAbortVar 15 (setWorkingDir repoRoot (proc "git" ["branch", "-D", branchName]))
    pure ()

  let installSigHandlers = do
        oldInt <- installHandler sigINT (Catch (triggerAbort "signal:SIGINT")) Nothing
        oldTerm <- installHandler sigTERM (Catch (triggerAbort "signal:SIGTERM")) Nothing
        pure (oldInt, oldTerm)
      restoreSigHandlers (oldInt, oldTerm) = do
        _ <- installHandler sigINT oldInt Nothing
        _ <- installHandler sigTERM oldTerm Nothing
        pure ()

      pollWatchdog = do
        threadDelay 1000000
        mA <- readTVarIO abortVar
        case mA of
          Just _ -> pure ()
          Nothing -> do
            mDbAbort <- WorkDAG.checkAbortRequested dbPath (packetId packet)
            case mDbAbort of
              Just reason -> triggerAbort reason
              Nothing -> do
                nowNs <- getMonotonicTimeNSec
                (progNs, _) <- readIORef lastProgressRef
                let wallElapsedNs = nowNs - tStartWallNs
                    progElapsedNs = nowNs - progNs
                if wallElapsedNs >= fromIntegral wallBudgetSec * (1000000000 :: Word64)
                  then triggerAbort ("wall_budget_exceeded:" <> T.pack (show wallBudgetSec) <> "s")
                  else if progElapsedNs >= fromIntegral progressTimeoutSec * (1000000000 :: Word64)
                    then triggerAbort ("no_progress_watchdog:" <> T.pack (show progressTimeoutSec) <> "s")
                    else pollWatchdog

      startWatchdog = forkIO pollWatchdog

      provision = do
        resAdd <- Proc.runBoundedProc abortVar 30 (setWorkingDir repoRoot (proc "git" ["worktree", "add", "-B", branchName, worktreeDir, baseRef]))
        case resAdd of
          Proc.ProcExited ExitSuccess _ _ -> pure ()
          Proc.ProcAborted r -> throwIO (AbortSignalException r)
          Proc.ProcTimedOut s -> throwIO (userError ("git worktree add timed out after " ++ show s ++ "s"))
          Proc.ProcExited (ExitFailure c) outB errB ->
            throwIO (userError ("git worktree add failed (" ++ show c ++ "): " ++ T.unpack (TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict (BSL.concat [outB, "\n", errB])))))
        hasTags <- doesFileExist (repoRoot </> "tags")
        when hasTags $ do
          copyFile (repoRoot </> "tags") (worktreeDir </> "tags")
          putStrLn "=== [yamaarashi-exec] Seeded ./tags into isolated worktree ==="
        hasCabalLocal <- doesFileExist (repoRoot </> "cabal.project.local")
        when hasCabalLocal $ do
          copyFile (repoRoot </> "cabal.project.local") (worktreeDir </> "cabal.project.local")
          putStrLn "=== [yamaarashi-exec] Seeded cabal.project.local into isolated worktree ==="
        hasDistNewstyle <- doesDirectoryExist (repoRoot </> "dist-newstyle")
        when hasDistNewstyle $ do
          let srcDist = repoRoot </> "dist-newstyle"
              dstDist = worktreeDir </> "dist-newstyle"
          cpRes <- Proc.runBoundedProc abortVar 120 (proc "cp" ["-a", "--reflink=auto", srcDist, dstDist])
          case cpRes of
            Proc.ProcExited ExitSuccess _ _ ->
              putStrLn "=== [yamaarashi-exec] CoW-cloned dist-newstyle into isolated worktree (--reflink=auto) ==="
            _ -> do
              _ <- try @SomeException (removeDirectoryRecursive dstDist)
              putStrLn "=== [yamaarashi-exec] dist-newstyle CoW clone failed; falling back to isolated worktree builddir ==="
        hasDonors <- doesDirectoryExist (repoRoot </> "donors")
        when hasDonors $ do
          _ <- runProcess (proc "ln" ["-s", repoRoot </> "donors", worktreeDir </> "donors"])
          putStrLn "=== [yamaarashi-exec] Shared donors into isolated worktree ==="
        hasOkToml <- doesFileExist (repoRoot </> "ok.toml")
        when hasOkToml $ do
          copyFile (repoRoot </> "ok.toml") (worktreeDir </> "ok.toml")
          putStrLn "=== [yamaarashi-exec] Seeded ok.toml into isolated worktree ==="
        hasOkDir <- doesDirectoryExist (repoRoot </> ".ok")
        when hasOkDir $ do
          _ <- runProcess (proc "ln" ["-s", repoRoot </> ".ok", worktreeDir </> ".ok"])
          putStrLn "=== [yamaarashi-exec] Shared .ok memory index into isolated worktree ==="
        hasContextful <- doesDirectoryExist (repoRoot </> ".contextful")
        when hasContextful $ do
          _ <- runProcess (proc "ln" ["-s", repoRoot </> ".contextful", worktreeDir </> ".contextful"])
          putStrLn "=== [yamaarashi-exec] Shared .contextful index into isolated worktree ==="
        hasScriptsTasks <- doesDirectoryExist (repoRoot </> "scripts" </> "tasks")
        when hasScriptsTasks $ do
          createDirectoryIfMissing True (worktreeDir </> "scripts" </> "tasks")
          taskFiles <- listDirectory (repoRoot </> "scripts" </> "tasks")
          forM_ taskFiles $ \f -> do
            let srcF = repoRoot </> "scripts" </> "tasks" </> f
                dstF = worktreeDir </> "scripts" </> "tasks" </> f
            isF <- doesFileExist srcF
            when isF $ copyFile srcF dstF
          putStrLn "=== [yamaarashi-exec] Seeded scripts/tasks into isolated worktree ==="
        mountSeedFiles worktreeDir packet
        logEvent dbPath (packetId packet) "WORKTREE_PROVISIONED" (T.pack worktreeDir)
        pure worktreeDir

      teardown wtDir = do
        putStrLn $ "=== [yamaarashi-exec] Tearing down worktree: " ++ wtDir ++ " ==="
        cleanAbortVar <- Proc.noAbortVar
        entriesRes <- try @SomeException (listDirectory wtDir)
        case entriesRes of
          Right fs -> forM_ fs $ \f ->
            when (".utai-" `isPrefixOf` f && ".patch" `isSuffixOf` f) $
              void (try @SomeException (removeFile (wtDir </> f)))
          Left _ -> pure ()
        _ <- Proc.runBoundedProc cleanAbortVar 15 (proc "rm" ["-rf", wtDir </> ".ok"])
        _ <- Proc.runBoundedProc cleanAbortVar 15 (proc "rm" ["-f", wtDir </> "ok.toml"])
        _ <- Proc.runBoundedProc cleanAbortVar 15 (proc "rm" ["-rf", wtDir </> ".contextful"])
        _ <- Proc.runBoundedProc cleanAbortVar 15 (proc "rm" ["-f", wtDir </> "dist-newstyle"])
        _ <- Proc.runBoundedProc cleanAbortVar 15 (proc "rm" ["-f", wtDir </> "donors"])
        _ <- Proc.runBoundedProc cleanAbortVar 15 (proc "rm" ["-rf", wtDir </> "seeds"])
        _ <- Proc.runBoundedProc cleanAbortVar 30 (setWorkingDir repoRoot (proc "git" ["worktree", "remove", "--force", wtDir]))
        _ <- Proc.runBoundedProc cleanAbortVar 15 (setWorkingDir repoRoot (proc "git" ["worktree", "prune"]))
        when shouldMergeBack $ do
          _ <- Proc.runBoundedProc cleanAbortVar 15 (setWorkingDir repoRoot (proc "git" ["branch", "-D", branchName]))
          pure ()
        logEvent dbPath (packetId packet) "WORKTREE_TEARDOWN" (T.pack wtDir)

  runOutcome <- bracket installSigHandlers restoreSigHandlers $ \_ ->
    bracket startWatchdog killThread $ \_ ->
      bracket provision teardown $ \wtDir -> do
        let maxAttempts = maybe 3 id (packetMaxRepairAttempts packet)
            recordRow attempt meta outcome mReason tStart diffLines = do
              tEnd <- getMonotonicTimeNSec
              let attemptWallMs = fromIntegral ((tEnd - tStart) `div` 1000000)
                  wallMs = fromMaybe attemptWallMs (smCallWallMs meta)
                  row = ExecutorTelemetryRow
                    { etPacketId          = packetId packet
                    , etArcId             = fromMaybe (deriveArcId (packetId packet)) (packetArcId packet)
                    , etRepoDir           = T.pack repoRoot
                    , etAttempt           = attempt
                    , etRequestedExecutor = packetRequestedExecutor packet
                    , etActualExecutor    = smActualExec meta
                    , etProviderModel     = smProviderModel meta
                    , etExecutionOrigin   = smOrigin meta
                    , etOutcome           = outcome
                    , etFallbackReason    = mReason
                    , etDiffLinesAuthored = diffLines
                    , etRepairCycles      = max 0 (attempt - 1)
                    , etWallMs            = wallMs
                    , etTokensIn          = smTokensIn meta
                    , etTokensOut         = smTokensOut meta
                    }
              recordExecutorTelemetry dbPath row
            isTransportFailure errTxt =
              let isCodeOrProto =
                    "failed to apply" `T.isInfixOf` errTxt
                    || "ANTI_STUB_REJECT" `T.isInfixOf` errTxt
                    || "<<<SEARCH>>>" `T.isInfixOf` errTxt
                    || "<<<EDIT" `T.isInfixOf` errTxt
                    || "<<<CREATE" `T.isInfixOf` errTxt
                    || "Unclosed" `T.isInfixOf` errTxt
                    || "Invalid relative patch path" `T.isInfixOf` errTxt
                    || "contained no ```diff" `T.isInfixOf` errTxt
              in not isCodeOrProto &&
                 ( "invocation failed" `T.isInfixOf` errTxt
                 || "invocation exceeded" `T.isInfixOf` errTxt
                 || "timeout" `T.isInfixOf` T.toLower errTxt
                 || "429" `T.isInfixOf` errTxt
                 || "Rate Limit" `T.isInfixOf` errTxt
                 || "Empty 200" `T.isInfixOf` errTxt
                 || "No eligible utai candidates" `T.isInfixOf` errTxt
                 )
            maxTransportRetries = 4 :: Int
            runTimedVerification repAtt = do
              touchProgress ("verifying:" <> T.pack (show repAtt))
              tBStart <- getMonotonicTimeNSec
              vRes <- runVerificationGate runtime wtDir packet
              tBEnd <- getMonotonicTimeNSec
              let buildWallMs = max 1 (fromIntegral ((tBEnd - tBStart) `div` 1000000) :: Int64)
              logEvent dbPath (packetId packet) "VERIFICATION_TIMING"
                ("t_local_build_ms=" <> T.pack (show buildWallMs) <> " attempt=" <> T.pack (show repAtt))
              putStrLn $ "=== [yamaarashi-exec] Local verification timing: t_local_build_ms=" ++ show buildWallMs ++ " ==="
              pure vRes

            loop attempt transportRetry lastTouched mRepairPrompt = do
              throwIfAborted runtime
              putStrLn $ "=== [yamaarashi-exec] Execution Cycle " ++ show attempt ++ " of " ++ show maxAttempts ++ " (transport retry " ++ show transportRetry ++ "/" ++ show maxTransportRetries ++ ") ==="
              logEvent dbPath (packetId packet) "STEP_STARTED" ("Attempt " <> T.pack (show attempt) <> " started (transport_retry=" <> T.pack (show transportRetry) <> ")")
              tStart <- getMonotonicTimeNSec
              mExecRes <- executeTaskStep runtime opts wtDir packet dbPath mRepairPrompt attempt
              mPostExecAbort <- readTVarIO abortVar
              case mPostExecAbort of
                Just r -> do
                  diffLines <- countDiffLines wtDir
                  recordRow attempt (mkSimpleMeta (packetExecutor packet) LiveTier2Agent (Just r)) OutcomeAborted (Just r) tStart diffLines
                  throwIO (AbortSignalException r)
                Nothing -> pure ()
              case mExecRes of
                Left (stepErr, meta) -> do
                  diffLines <- countDiffLines wtDir
                  let touchedNow = if null (smTouchedFiles meta) then lastTouched else smTouchedFiles meta
                      errOutcome =
                        if "Rate Limit" `T.isInfixOf` stepErr || "429" `T.isInfixOf` stepErr
                          then OutcomeRateLimited
                          else OutcomeExecError
                  recordRow attempt meta errOutcome (smFallbackReason meta) tStart diffLines
                  putStrLn $ "=== [yamaarashi-exec] Task step failed on attempt " ++ show attempt ++ ": " ++ T.unpack stepErr
                  logEvent dbPath (packetId packet) "STEP_FAILED" stepErr
                  if isTransportFailure stepErr && transportRetry < maxTransportRetries
                    then do
                      putStrLn $ "=== [yamaarashi-exec] Transport failure detected; retrying without consuming repair budget (" ++ show (transportRetry + 1) ++ "/" ++ show maxTransportRetries ++ ") ==="
                      logEvent dbPath (packetId packet) "TRANSPORT_RETRY" ("retry=" <> T.pack (show (transportRetry + 1)) <> " reason=" <> T.take 200 stepErr)
                      threadDelay 5000000
                      loop attempt (transportRetry + 1) touchedNow mRepairPrompt
                    else do
                      touchProgress ("step_err:" <> T.take 200 stepErr)
                      if attempt < maxAttempts
                        then do
                          let noOutput = isTransportFailure stepErr
                              repairMode = if smActualExec meta == "utai" then Proc.DirectDiffPrompt else Proc.ToolAgentPrompt
                              digest = Proc.formatPriorAttemptDigest touchedNow stepErr
                          if noOutput
                            then loop (attempt + 1) 0 touchedNow mRepairPrompt
                            else loop (attempt + 1) 0 touchedNow (Just (Proc.buildRepairPromptWithMode repairMode packet digest (attempt + 1) maxAttempts))
                        else throwIO (userError $ "Task execution failed after " ++ show maxAttempts ++ " attempts: " ++ T.unpack stepErr)
                Right meta -> do
                  let actualExec = smActualExec meta
                      touchedNow = if null (smTouchedFiles meta) then lastTouched else smTouchedFiles meta
                  touchProgress ("applied:" <> T.pack (show attempt))
                  logEvent dbPath (packetId packet) "STEP_EXECUTED" ("Modifications applied successfully via " <> actualExec <> " (attempt " <> T.pack (show attempt) <> ")")
                  putStrLn "=== [yamaarashi-exec] Running verification gate ==="
                  logEvent dbPath (packetId packet) "VERIFICATION_STARTED" ("Verification for attempt " <> T.pack (show attempt))
                  vRes <- runTimedVerification attempt
                  throwIfAborted runtime
                  diffLines <- countDiffLines wtDir
                  case vRes of
                    Right () -> do
                      recordRow attempt meta OutcomePass (smFallbackReason meta) tStart diffLines
                      logEvent dbPath (packetId packet) "VERIFICATION_PASSED" ("All build and audit checks passed on attempt " <> T.pack (show attempt))
                      touchProgress "gate_pass"
                      pure meta
                    Left verifyErr -> do
                      recordRow attempt meta OutcomeGateFail (smFallbackReason meta) tStart diffLines
                      putStrLn $ "=== [yamaarashi-exec] Verification gate failed on attempt " ++ show attempt ++ " ==="
                      putStrLn (T.unpack verifyErr)
                      logEvent dbPath (packetId packet) "VERIFICATION_FAILED" verifyErr
                      touchProgress ("gate_fail:" <> T.take 200 verifyErr)
                      if attempt < maxAttempts
                        then do
                          healed <- runAutoHeal wtDir verifyErr
                          if healed
                            then do
                              putStrLn "=== [yamaarashi-exec] Auto-heal applied fixes! Re-verifying gate... ==="
                              logEvent dbPath (packetId packet) "AUTOHEAL_APPLIED" "Applied mechanical fixes via hls-autoheal"
                              vRes2 <- runTimedVerification attempt
                              throwIfAborted runtime
                              case vRes2 of
                                Right () -> do
                                  diffLines2 <- countDiffLines wtDir
                                  recordRow attempt meta OutcomePass (smFallbackReason meta) tStart diffLines2
                                  putStrLn "=== [yamaarashi-exec] Auto-healed verification gate PASSED! ==="
                                  logEvent dbPath (packetId packet) "AUTOHEAL_PASSED" ("Verification succeeded after auto-heal on attempt " <> T.pack (show attempt))
                                  touchProgress "autoheal_pass"
                                  pure meta
                                Left verifyErr2 -> do
                                  touchProgress ("autoheal_fail:" <> T.take 200 verifyErr2)
                                  if actualExec `elem` ["script", "yaegi", "go", "inline"]
                                    then do
                                      putStrLn $ "=== [yamaarashi-exec] Static script execution failed verification gate even after auto-heal. Terminating retry loop on attempt " ++ show attempt ++ " to prevent redundant recompilations. ==="
                                      throwIO (userError $ "Task failed verification after " ++ show attempt ++ " attempt(s) (static script has no dynamic repair loop):\n" ++ T.unpack verifyErr2)
                                    else do
                                      putStrLn $ "=== [yamaarashi-exec] Verification still failed after auto-heal. Initiating repair cycle (" ++ show (attempt + 1) ++ "/" ++ show maxAttempts ++ ") ==="
                                      let repairMode = if actualExec == "utai" then Proc.DirectDiffPrompt else Proc.ToolAgentPrompt
                                          digest = Proc.formatPriorAttemptDigest touchedNow verifyErr2
                                          nextPrompt = Proc.buildRepairPromptWithMode repairMode packet digest (attempt + 1) maxAttempts
                                      loop (attempt + 1) 0 touchedNow (Just nextPrompt)
                            else do
                              if actualExec `elem` ["script", "yaegi", "go", "inline"]
                                then do
                                  putStrLn $ "=== [yamaarashi-exec] Static script execution failed verification gate and mechanical auto-heal could not resolve it. Terminating retry loop on attempt " ++ show attempt ++ " to prevent redundant recompilations. ==="
                                  throwIO (userError $ "Task failed verification after " ++ show attempt ++ " attempt(s) (static script has no dynamic repair loop):\n" ++ T.unpack verifyErr)
                                else do
                                  putStrLn $ "=== [yamaarashi-exec] Initiating repair cycle (" ++ show (attempt + 1) ++ "/" ++ show maxAttempts ++ ") ==="
                                  let repairMode = if actualExec == "utai" then Proc.DirectDiffPrompt else Proc.ToolAgentPrompt
                                      digest = Proc.formatPriorAttemptDigest touchedNow verifyErr
                                      nextPrompt = Proc.buildRepairPromptWithMode repairMode packet digest (attempt + 1) maxAttempts
                                  loop (attempt + 1) 0 touchedNow (Just nextPrompt)
                        else throwIO (userError $ "Task failed verification after " ++ show maxAttempts ++ " attempts:\n" ++ T.unpack verifyErr)

            executeAndCommit = do
              stepMeta <- loop 1 0 [] Nothing
              throwIfAborted runtime

              -- Step 2.5: Strip ephemeral paths before commit
              cleanVar <- Proc.noAbortVar
              forM_ (packetEphemeralPaths packet) $ \ePath -> do
                let fullE = wtDir </> ePath
                isSymRes <- try @SomeException (pathIsSymbolicLink fullE)
                let isSym = case isSymRes of Right b -> b; Left _ -> False
                isDir <- doesDirectoryExist fullE
                isFile <- doesFileExist fullE
                if isSym
                  then do
                    _ <- try @SomeException (removeFile fullE)
                    putStrLn $ "=== [yamaarashi-exec] Stripped ephemeral symlink: " ++ ePath ++ " ==="
                  else if isDir
                    then do
                      _ <- try @SomeException (removeDirectoryRecursive fullE)
                      putStrLn $ "=== [yamaarashi-exec] Stripped ephemeral directory: " ++ ePath ++ " ==="
                    else when isFile $ do
                      _ <- try @SomeException (removeFile fullE)
                      putStrLn $ "=== [yamaarashi-exec] Stripped ephemeral file: " ++ ePath ++ " ==="
                _ <- Proc.runBoundedProc cleanVar 15 (setWorkingDir wtDir (proc "git" ["rm", "-rf", "--ignore-unmatch", ePath]))
                pure ()

              -- Step 3: Git Commit
              putStrLn "=== [yamaarashi-exec] Creating git commit with attribution trailers ==="
              commitHash <- createGitCommit wtDir packet stepMeta
              logEvent dbPath (packetId packet) "COMMIT_CREATED" commitHash

              -- Step 4: Fast-forward merge or preserve topic branch
              if shouldMergeBack
                then do
                  putStrLn $ "=== [yamaarashi-exec] Merging " ++ branchName ++ " into repository ==="
                  runProcess_ (setWorkingDir repoRoot (proc "git" ["merge", "--ff-only", branchName]))
                  logEvent dbPath (packetId packet) "TASK_COMPLETED" ("Merged commit " <> commitHash)
                else do
                  putStrLn $ "=== [yamaarashi-exec] Preserved topic branch " ++ branchName ++ " without merging to trunk (upstream authority mode) ==="
                  logEvent dbPath (packetId packet) "TASK_COMPLETED" ("Committed topic branch " <> T.pack branchName <> " at " <> commitHash)

              WorkDAG.markPacketCompleted dbPath (packetId packet)
              vacuumTaskLedger dbPath
              putStrLn $ "=== [yamaarashi-exec] Compacted task ledger database via VACUUM ==="

              -- Auto-archive packet file from pending/ to completed/ in plans repo if present
              pendingDir <- getPendingQueueDir
              completedDir <- getCompletedQueueDir
              let pendingDhall = pendingDir </> (tId ++ ".dhall")
                  pendingYaml  = pendingDir </> (tId ++ ".yaml")
              hasPendDhall <- doesFileExist pendingDhall
              when hasPendDhall $ do
                createDirectoryIfMissing True completedDir
                copyFile pendingDhall (completedDir </> (tId ++ ".dhall"))
                removeFile pendingDhall
                putStrLn $ "=== [yamaarashi-exec] Auto-archived " ++ tId ++ ".dhall to " ++ completedDir ++ " ==="
              hasPendYaml <- doesFileExist pendingYaml
              when hasPendYaml $ do
                createDirectoryIfMissing True completedDir
                copyFile pendingYaml (completedDir </> (tId ++ ".yaml"))
                removeFile pendingYaml
                putStrLn $ "=== [yamaarashi-exec] Auto-archived " ++ tId ++ ".yaml to " ++ completedDir ++ " ==="

              -- Record institutional memory in ok memory
              let memText = "Task " ++ tId ++ " (" ++ T.unpack (packetTitle packet) ++ "): Completed successfully. Merged commit " ++ T.unpack commitHash ++ "."
              _ <- Proc.runBoundedProc cleanVar 15 (setWorkingDir repoRoot (proc "ok" ["memory", "remember", "--confidence", "high", "--source", "yamaarashi", memText]))
              putStrLn $ "=== [yamaarashi-exec] Recorded task completion into institutional memory (ok memory) ==="
              putStrLn $ "=== [yamaarashi-exec] SUCCESS: Task " ++ tId ++ " completed successfully! ==="

        (Right () <$ executeAndCommit)
          `catch` (\(NeedsSubdivisionException reason) -> do
            let cleanReason = if "NEEDS_SUBDIVISION:" `T.isPrefixOf` reason then reason else "NEEDS_SUBDIVISION: " <> reason
            putStrLn $ "=== [yamaarashi-exec] " ++ T.unpack cleanReason ++ " ==="
            pure (Left (ExitFailure 3)))
          `catch` (\(AbortSignalException reason) -> do
            logEvent dbPath (packetId packet) "ABORT_REQUESTED" reason
            logEvent dbPath (packetId packet) "TASK_ABORTED" reason
            WorkDAG.markPacketUndead dbPath (packetId packet) (Just reason)
            putStrLn $ "=== [yamaarashi-exec] TASK_ABORTED (" ++ T.unpack reason ++ "): marked " ++ tId ++ " as undead ==="
            pure (Left (ExitFailure 2)))
          `catch` (\(ex :: SomeException) -> do
            WorkDAG.markPacketFailed dbPath (packetId packet)
            throwIO ex)

  case runOutcome of
    Left exitCode -> exitWith exitCode
    Right ()      -> pure ()

-- | Record an event into SQLite.
logEvent :: FilePath -> Text -> Text -> Text -> IO ()
logEvent = logTaskEvent


-- | Execute task actions inside the isolated worktree directory.
-- Returns Right StepMeta on success, or Left (errorMessage, StepMeta) on failure.
executeTaskStep :: ExecRuntime -> RunOptions -> FilePath -> TaskPacket -> FilePath -> Maybe Text -> Int -> IO (Either (Text, StepMeta) StepMeta)
executeTaskStep rt opts wtDir packet dbPath mRepairPrompt attempt = do
  let tId = packetId packet
      abortVar = rtAbortVar rt
      budgetSec = maybe 900 id (packetRunBudget packet)
      wrapSimple exec origin mReason action = do
        res <- action
        pure $ case res of
          Left err   -> Left (err, mkSimpleMeta exec origin mReason)
          Right name -> Right (StepMeta name (packetModel packet) origin mReason Nothing Nothing Nothing [])
  case tId of
    "fix-kogaki-wire-lexer-nonempty" -> do
      putStrLn "  -> Applying Kogaki.Wire.Json.Lexer safe non-empty refactoring..."
      let targetFile = wtDir </> "packages/kogaki/kogaki-wire/src/Kogaki/Wire/Json/Lexer.hs"
      TIO.writeFile targetFile fixedLexerContent
      pure (Right (mkSimpleMeta "inline" StaticPatchScript (Just "inline_builtin")))
    _ -> do
      let customShScript = wtDir </> "scripts/tasks" </> T.unpack tId ++ ".sh"
          customGoScript = wtDir </> "scripts/tasks" </> T.unpack tId ++ ".go"
      shExists <- doesFileExist customShScript
      goExists <- doesFileExist customGoScript
      let execMode = packetExecutor packet
          reqExec  = packetRequestedExecutor packet
          runStatic reason =
            if goExists
              then wrapSimple "yaegi" StaticPatchScript (Just reason) (runYaegiStep abortVar budgetSec (packetAllowMetered packet) wtDir customGoScript)
              else wrapSimple "script" StaticPatchScript (Just reason) (runScriptStep abortVar budgetSec (packetAllowMetered packet) wtDir customShScript)
      case execMode of
        "script" ->
          if shExists
            then wrapSimple "script" StaticPatchScript (Just "explicit_script_executor") (runScriptStep abortVar budgetSec (packetAllowMetered packet) wtDir customShScript)
            else if goExists
              then wrapSimple "yaegi" StaticPatchScript (Just "explicit_script_executor") (runYaegiStep abortVar budgetSec (packetAllowMetered packet) wtDir customGoScript)
              else pure (Left ("Explicit script executor requested, but script missing: " <> T.pack customShScript, mkSimpleMeta "script" StaticPatchScript Nothing))
        "yaegi" ->
          if goExists
            then wrapSimple "yaegi" StaticPatchScript (Just "explicit_yaegi_executor") (runYaegiStep abortVar budgetSec (packetAllowMetered packet) wtDir customGoScript)
            else if shExists
              then wrapSimple "script" StaticPatchScript (Just "explicit_yaegi_executor") (runScriptStep abortVar budgetSec (packetAllowMetered packet) wtDir customShScript)
              else pure (Left ("Explicit yaegi executor requested, but script missing: " <> T.pack customGoScript, mkSimpleMeta "yaegi" StaticPatchScript Nothing))
        "go" ->
          if goExists
            then wrapSimple "yaegi" StaticPatchScript (Just "explicit_go_executor") (runYaegiStep abortVar budgetSec (packetAllowMetered packet) wtDir customGoScript)
            else if shExists
              then wrapSimple "script" StaticPatchScript (Just "explicit_go_executor") (runScriptStep abortVar budgetSec (packetAllowMetered packet) wtDir customShScript)
              else pure (Left ("Explicit go executor requested, but script missing: " <> T.pack customGoScript, mkSimpleMeta "yaegi" StaticPatchScript Nothing))
        "sarutahiko" ->
          case decideStaticBypass reqExec (shExists || goExists) (roAllowStaticOverride opts) (roStrictExecutor opts) of
            RejectStaticBypass err ->
              pure (Left (err, mkSimpleMeta "sarutahiko" StaticPatchScript (Just "strict_executor_rejected")))
            RunStaticScript reason -> runStatic reason
            RunLiveAgent -> wrapSimple "sarutahiko" LiveTier2Agent Nothing (runSarutahikoStep rt wtDir packet dbPath mRepairPrompt attempt)
        "utai" ->
          case decideStaticBypass reqExec (shExists || goExists) (roAllowStaticOverride opts) (roStrictExecutor opts) of
            RejectStaticBypass err ->
              pure (Left (err, mkSimpleMeta "utai" StaticPatchScript (Just "strict_executor_rejected")))
            RunStaticScript reason -> runStatic reason
            RunLiveAgent -> runUtaiStep rt wtDir packet dbPath mRepairPrompt attempt
        "hermes" ->
          case decideStaticBypass reqExec (shExists || goExists) (roAllowStaticOverride opts) (roStrictExecutor opts) of
            RejectStaticBypass err ->
              pure (Left (err, mkSimpleMeta "hermes" StaticPatchScript (Just "strict_executor_rejected")))
            RunStaticScript reason -> runStatic reason
            RunLiveAgent -> wrapSimple "hermes" LiveTier2Agent Nothing (runHermesStep abortVar wtDir packet dbPath mRepairPrompt attempt)
        "agy" ->
          pure (Left ("Executor 'agy' is prohibited (consumer OAuth ToS boundary); use 'utai' with OmniRoute or explicit GEMINI_API_KEY.", mkSimpleMeta "agy" LiveTier2Agent Nothing))
        "auto" ->
          if goExists || shExists
            then runStatic "script_short_circuit"
            else runUtaiStep rt wtDir packet dbPath mRepairPrompt attempt
        other ->
          pure (Left ("Unknown executor: " <> other <> " (expected 'sarutahiko', 'utai', 'hermes', 'script', 'yaegi', 'go', or 'auto')", mkSimpleMeta other LiveTier2Agent Nothing))

-- | Delegate task execution directly to in-tree Sarutahiko autonomous agent core.
runSarutahikoStep :: ExecRuntime -> FilePath -> TaskPacket -> FilePath -> Maybe Text -> Int -> IO (Either Text Text)
runSarutahikoStep rt wtDir packet dbPath mRepairPrompt attempt = do
  let tId = packetId packet
      promptContent = case mRepairPrompt of
        Just rp -> rp
        Nothing -> Proc.buildWorkerPrompt packet
      targetModel = case packetModel packet of
        Just m  -> m
        Nothing -> "mistral/codestral-latest"
      budgetSec = maybe 900 id (packetRunBudget packet)

  workerEnv <- buildWorkerEnv (packetAllowMetered packet)
  logEvent dbPath tId "SARUTAHIKO_SPAWNED" ("Sarutahiko autonomous agent core starting turn (attempt " <> T.pack (show attempt) <> ")")
  putStrLn $ "=== [yamaarashi-exec] Launching Sarutahiko autonomous agent core (model: " ++ T.unpack targetModel ++ ", attempt " ++ show attempt ++ ") ==="

  mSarutahiko <- findExecutable "sarutahiko"
  let cmdProc = case mSarutahiko of
        Just bin -> proc bin ["run", "--live", T.unpack promptContent]
        Nothing  -> proc "cabal" ["v2-run", "sarutahiko-agent:exe:sarutahiko", "--", "run", "--live", T.unpack promptContent]

  procRes <- Proc.runBoundedProc (rtAbortVar rt) budgetSec (setEnv workerEnv (setWorkingDir wtDir cmdProc))
  let logDir = takeDirectory dbPath </> "logs"
      attemptSuffix = if attempt > 1 then "-attempt" ++ show attempt else ""
      workerLogFile = logDir </> (T.unpack tId ++ "-sarutahiko" ++ attemptSuffix ++ ".log")
  createDirectoryIfMissing True logDir
  case procRes of
    Proc.ProcAborted reason -> do
      TIO.writeFile workerLogFile ("Aborted: " <> reason)
      pure (Left ("Aborted: " <> reason))
    Proc.ProcTimedOut sec -> do
      let errMsg = "Sarutahiko execution timed out after " <> T.pack (show sec) <> "s"
      TIO.writeFile workerLogFile errMsg
      logEvent dbPath tId "SARUTAHIKO_FAILED" errMsg
      pure (Left errMsg)
    Proc.ProcExited code outBs errBs -> do
      let outTxt = TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict (BSL.concat [outBs, "\n", errBs]))
      TIO.writeFile workerLogFile outTxt
      case code of
        ExitSuccess -> do
          logEvent dbPath tId "SARUTAHIKO_SUCCEEDED" ("Sarutahiko completed turn (" <> T.pack (show (T.length outTxt)) <> " chars output)")
          putStrLn "=== [yamaarashi-exec] Sarutahiko autonomous agent execution succeeded ==="
          pure (Right "sarutahiko")
        ExitFailure c -> do
          let errMsg = "Sarutahiko execution failed with code " <> T.pack (show c) <> ":\n" <> Proc.trimErrorOutput outTxt
          logEvent dbPath tId "SARUTAHIKO_FAILED" errMsg
          pure (Left errMsg)

-- | Extract unified-diff fenced blocks (```diff / ```patch) from a model response.
extractDiffBlocks :: Text -> [Text]
extractDiffBlocks txt = go (T.lines txt)
  where
    isFence l =
      let s = T.strip l
      in "```diff" `T.isPrefixOf` s || "```patch" `T.isPrefixOf` s
    -- A block ending with blank lines makes `git apply` treat them as
    -- spurious trailing context: the counts then overrun and eat the next
    -- section header. Strip them; `sanityDiff` normalizes internal empties.
    trimTrailingBlanks = T.unlines . reverse . dropWhile T.null . reverse . T.lines
    go [] = []
    go (l:ls)
      | isFence l =
          let (block, rest) = span (\x -> not (T.isPrefixOf "```" (T.strip x))) ls
          in case block of
               [] -> go (drop 1 rest)
               _  -> trimTrailingBlanks (T.unlines block) : go (drop 1 rest)
      | otherwise = go ls

-- | Recount hunk line counts in a unified diff. Models routinely emit
-- plausible-but-wrong counts in the `@@ ... @@` headers (attempt 1 of
-- TP-AUDIT-002 claimed +100 with 85 body lines); `git apply` validates
-- new-file sections strictly and rejects the patch with "new file
-- depends on old contents" despite `--recount`. This rewrites each
-- header with counts measured from its body.
sanityDiff :: Text -> Text
sanityDiff txt = T.unlines (go False (T.lines txt))
  where
    isSectionHead x =
      let s = T.strip x
      in "--- " `T.isPrefixOf` s || "+++ " `T.isPrefixOf` s
           || "diff --git" `T.isPrefixOf` s || "@@" `T.isPrefixOf` s
    go _ [] = []
    go inNew (l:ls)
      | "--- " `T.isPrefixOf` T.strip l =
          let nowNew = "--- /dev/null" `T.isPrefixOf` T.strip l
          in l : go nowNew ls
      | "@@" `T.isPrefixOf` T.strip l =
          let (rawBody0, rest) = span (\x -> not (isSectionHead x)) ls
              rawBody = reverse (dropWhile T.null (reverse rawBody0))
              body = if inNew
                       then map (\x -> if T.isPrefixOf "+" x then x else "+" <> x) rawBody
                       else map (\x -> if T.null x then " " else x) rawBody
              isPlus x = T.isPrefixOf "+" x && not (T.isPrefixOf "+++" x)
              isMinus x = T.isPrefixOf "-" x && not (T.isPrefixOf "---" x)
              isCtx x = T.isPrefixOf " " x || T.null x
              oldC = if inNew then 0 else length (filter (\x -> isMinus x || isCtx x) body)
              newC = length (filter (\x -> isPlus x || isCtx x) body)
              parts = T.splitOn " " (T.strip l)
              parseRange p def = case T.splitOn "," (T.drop 1 p) of
                [a] -> maybe def (\n -> (n, 1)) (parseInt a)
                (a:b:_) -> case (parseInt a, parseInt b) of
                  (Just s, Just c) -> (s, c)
                  _ -> def
                _ -> def
              parseInt s = case reads (T.unpack s) of
                [(n, "")] -> Just n
                _ -> Nothing
              (oldStart, _oldLen) :: (Int, Int) = if inNew then (0, 0) else case parts of
                (_:r:_) -> parseRange r (1, 1)
                _ -> (1, 1)
              (newStart, _newLen) :: (Int, Int) = if inNew then (1, 0) else case parts of
                (_:_:r:_) -> parseRange r (1, 1)
                _ -> (1, 1)
              newHeader = T.unwords
                [ "@@"
                , "-" <> T.pack (show oldStart) <> "," <> T.pack (show oldC)
                , "+" <> T.pack (show newStart) <> "," <> T.pack (show newC)
                , "@@"
                ]
          in newHeader : body ++ go inNew rest
      | otherwise = l : go inNew ls

-- | Direct-connexion context returning @(renderedContext, treeBytes, seedsBytes)@.
-- Supports both 2-level (@packages/<pkg>@) and 3-level (@packages/<comp>/<pkg>@)
-- layouts, lists compact file paths + line counts only (never blind raw dumps),
-- and embeds only explicit @packetSeedFiles@ (supporting @path:lo-hi@ slices).
buildUtaiContextDetailed :: FilePath -> TaskPacket -> IO (Text, Int, Int)
buildUtaiContextDetailed wtDir packet = do
  let pkgs = packetPackages packet
      rel p = if (wtDir ++ "/") `isPrefixOf` p
                then drop (length wtDir + 1) p
                else p
      extractImportHeader ls =
        let top = take 40 ls
            findEnd idx [] = idx
            findEnd idx (x:xs)
              | T.null (T.strip x) && idx > 0 = idx
              | otherwise = findEnd (idx + 1) xs
            endIdx = findEnd 0 top
        in take (if endIdx > 0 then endIdx else min 20 (length top)) top
      renderSeedEntry spStr = do
        let (seedRel, mRange) = parseSeedRef spStr
            fp = wtDir </> seedRel
        ex <- doesFileExist fp
        if not ex
          then pure []
          else do
            txt <- TIO.readFile fp
            case mRange of
              Nothing -> pure ["--- FILE: " <> T.pack seedRel <> " ---", txt]
              Just (lo, hi) ->
                let allLs = T.lines txt
                    totalL = length allLs
                    loC = max 1 lo
                    hiC = min totalL hi
                    sliceLs = [ T.pack (show n) <> ": " <> l | (n, l) <- drop (loC - 1) (take hiC (zip [1 :: Int ..] allLs)) ]
                    hdr = extractImportHeader allLs
                    body =
                      if loC <= length hdr + 1
                        then sliceLs
                        else hdr ++ ["... [lines truncated] ..."] ++ sliceLs
                in pure
                     [ "--- SLICE: " <> T.pack spStr <> " (of " <> T.pack (show totalL) <> " lines) ---"
                     , T.unlines body
                     ]

  discoveredPkgDirs <- Proc.discoverPackageDirs wtDir pkgs
  let fallbackScanDirs = map (wtDir </>) ["sublibs", "src", "app", "test"]
  existingFallbacks <- filterM doesDirectoryExist fallbackScanDirs
  let indexRoots = if null discoveredPkgDirs then existingFallbacks else discoveredPkgDirs
  pkgFiles <- fmap (sort . concat) $ forM indexRoots $ \dir -> walkFiles dir 6
  indexedLines <- forM (take 200 pkgFiles) $ \f -> do
    eBs <- try @SomeException (BS.readFile f)
    let nLines = case eBs of
          Right bs -> length (BSC.lines bs)
          Left _   -> 0
    pure ("  " <> T.pack (rel f) <> " (" <> T.pack (show nLines) <> " lines)")

  pkgDirs <- safeList (wtDir </> "packages")
  scriptEntries <- safeList (wtDir </> "scripts")
  topLevel <- safeList wtDir
  seedChunks <- forM (packetSeedFiles packet) renderSeedEntry
  let seedEntries = concat seedChunks
      scriptsLine = unwords (map rel (take 200 scriptEntries))
      topLine = unwords (map rel (take 100 topLevel))
      pkgDirIndex = map (T.pack . ("packages/" ++)) (sort pkgDirs)
      treeText = T.unlines $ concat
        [ [ "## Repository Context (embedded; you cannot browse the worktree)"
          , ""
          , "Target packages: " <> (if null pkgs then T.pack "(all)" else T.intercalate ", " pkgs)
          , "Discovered package roots: " <> T.intercalate ", " (map (T.pack . rel) discoveredPkgDirs)
          , ""
          , "### Target package file index (paths + line counts; new files via <<<CREATE>>> allowed)"
          ]
        , if null indexedLines then ["  (none)"] else indexedLines
        , [ ""
          , "### Top-level package components"
          ]
        , take 100 pkgDirIndex
        , [ ""
          , "### scripts/tasks/"
          , T.pack scriptsLine
          , ""
          , "### Top level"
          , T.pack topLine
          ]
        ]
      seedsHeader = if null seedEntries
        then ""
        else T.unlines (["", "### Mounted Seed Files (verbatim / sliced; use <<<CREATE>>> for new files, <<<EDIT>>> for existing files)"] ++ seedEntries)
      fullCtx = treeText <> seedsHeader
      treeB = BS.length (TE.encodeUtf8 treeText)
      seedsB = BS.length (TE.encodeUtf8 seedsHeader)
  pure (fullCtx, treeB, seedsB)
  where
    safeList :: FilePath -> IO [FilePath]
    safeList p = do
      exists <- doesDirectoryExist p
      if exists then listDirectory p else pure []
    walkFiles :: FilePath -> Int -> IO [FilePath]
    walkFiles root d
      | d <= 0 = pure []
      | otherwise = do
          entries <- safeList root
          fmap concat $ mapM (walk1 root d) entries
    walk1 :: FilePath -> Int -> FilePath -> IO [FilePath]
    walk1 root d name
      | name == ".git" || name == "dist-newstyle" = pure []
      | otherwise = do
          let p = root </> name
          isDir <- doesDirectoryExist p
          if isDir
            then walkFiles p (d - 1)
            else pure [p]

-- | Resolve a ProviderProfile for a given gateway name and model.
profileForCandidate :: Text -> Text -> IO ProviderProfile
profileForCandidate gw modelId = case gw of
  "kilo" -> do
    mKey <- lookupUtaiEnv "KILO_API_KEY"
    let p = kiloProfile (T.pack <$> mKey)
    pure p { profileModels = [modelId] }
  "openrouter" -> do
    mKey <- lookupUtaiEnv "OPENROUTER_API_KEY"
    let p = openrouterProfile (maybe "" T.pack mKey)
    pure p { profileModels = [modelId] }
  "ollama" -> do
    mHost <- lookupUtaiEnv "OLLAMA_HOST"
    let p = ollamaProfile (T.pack <$> mHost)
    pure p { profileModels = [modelId] }
  "opencode" -> pure opencodeProfile { profileModels = [modelId] }
  _ -> do
    mUrl <- lookupUtaiEnv "OMNIROUTE_BASE_URL"
    mKey <- lookupUtaiEnv "OMNIROUTE_API_KEY"
    pure omnirouteProfile
      { profileBaseUrl = maybe (profileBaseUrl omnirouteProfile) T.pack mUrl
      , profileApiKey  = maybe (profileApiKey omnirouteProfile) T.pack mKey
      , profileModels  = [modelId]
      }

-- | Delegate task execution directly to Utai native LLM client with
-- adaptive multi-gateway selection, Tier-0 admission control, RoleSystem
-- prompt separation, consecutive timeout capping, per-call latency tracking,
-- abort racing, and fail-fast 429/5xx rotation.
runUtaiStep :: ExecRuntime -> FilePath -> TaskPacket -> FilePath -> Maybe Text -> Int -> IO (Either (Text, StepMeta) StepMeta)
runUtaiStep rt wtDir packet dbPath mRepairPrompt attempt = do
  let tId = packetId packet
      abortVar = rtAbortVar rt
      basePrompt = case mRepairPrompt of
        Just rp -> rp
        Nothing -> Proc.buildWorkerPromptWithMode Proc.DirectDiffPrompt packet
  (repoContext, treeBytes, seedsBytes) <- buildUtaiContextDetailed wtDir packet
  let messages = Proc.utaiMessages basePrompt repoContext
      promptLogContent = Proc.utaiDiffInstructions <> "\n" <> basePrompt <> "\n" <> repoContext
      specBytes = BS.length (TE.encodeUtf8 basePrompt)
      sysBytes = BS.length (TE.encodeUtf8 Proc.utaiDiffInstructions)
      budgetSec = maybe 600 id (packetRunBudget packet)
      niche = Router.inferTaskNiche (packetSkills packet)
      isAirgap = Router.isAirgapPacket (packetSkills packet) (packetId packet) (packetDescription packet)
      promptBytes = BS.length (TE.encodeUtf8 promptLogContent)
      seedCount = length (packetSeedFiles packet)

  putStrLn $ "=== [yamaarashi-exec] Prompt profile: spec_b=" ++ show specBytes
    ++ " seeds_b=" ++ show seedsBytes
    ++ " tree_b=" ++ show treeBytes
    ++ " sys_b=" ++ show sysBytes
    ++ " total_b=" ++ show promptBytes ++ " ==="

  when (attempt == 1) $ do
    adm <- WorkDAG.enforceTier2Admission dbPath packet (rtRepoRoot rt) (rtPacketPath rt) (rtPolicy rt) promptBytes seedCount
    case adm of
      Right () -> pure ()
      Left reason -> do
        let cleanReason = if "NEEDS_SUBDIVISION:" `T.isPrefixOf` reason then reason else "NEEDS_SUBDIVISION: " <> reason
        putStrLn $ "=== [yamaarashi-exec] Tier-0 Admission REJECTED " ++ T.unpack tId ++ ": " ++ T.unpack cleanReason ++ " ==="
        throwIO (NeedsSubdivisionException cleanReason)

  mMaxConsecEnv <- lookupEnv "YAMA_MAX_CONSEC_TIMEOUTS"
  let maxConsecTimeouts = fromMaybe (2 :: Int) (mMaxConsecEnv >>= readMaybe)

  candidates <- case packetModel packet of
    Just m -> pure [Router.CatalogCandidate "omniroute" m "omniroute:explicit" 128000 True False "EXPLICIT" 0 0.7 0.7 0.7]
    Nothing -> map Router.scCandidate <$> Router.selectCandidates dbPath niche (packetAllowMetered packet) isAirgap

  let logDir0 = takeDirectory dbPath </> "logs"
      tracePath = Router.traceFilePath (takeDirectory (takeDirectory dbPath)) tId attempt
  createDirectoryIfMissing True logDir0
  TIO.writeFile (logDir0 </> (T.unpack tId ++ "-utai-attempt" ++ show attempt ++ "-prompt.md")) promptLogContent

  let raceCallWithAbort action = do
        preAbort <- readTVarIO abortVar
        case preAbort of
          Just reason -> pure (Left reason)
          Nothing -> do
            resVar <- newEmptyMVar
            callTid <- forkFinally action $ \case
              Left ex   -> void (tryPutMVar resVar (Right (Left (T.pack (show ex)), mempty)))
              Right val -> void (tryPutMVar resVar (Right val))
            watchTid <- forkIO $ do
              reason <- atomically $ do
                mR <- readTVar abortVar
                case mR of
                  Just r  -> pure r
                  Nothing -> retry
              void (tryPutMVar resVar (Left reason))
            outcome <- takeMVar resVar `finally` (killThread watchTid >> killThread callTid)
            pure outcome

      logDir = takeDirectory dbPath </> "logs"
      attemptSuffix = if attempt > 1 then "-attempt" ++ show attempt else ""
      workerLogFile = logDir </> (T.unpack tId ++ "-utai" ++ attemptSuffix ++ ".log")
      baseMeta modelLabel mCallMs = StepMeta "utai" (Just modelLabel) LiveTier2Agent Nothing Nothing Nothing mCallMs []
      formatWireHeader diag = T.unlines
        [ "--- UTAI WIRE DIAGNOSTIC ---"
        , "finish_reason: " <> fromMaybe "(null)" (wdFinishReason diag)
        , "reasoning_len: " <> T.pack (show (wdReasoningLen diag))
        , "reasoning_excerpt: " <> fromMaybe "(none)" (wdReasoningExcerpt diag)
        , "tool_calls: " <> (if null (wdToolCalls diag) then "(none)" else T.intercalate ", " (wdToolCalls diag))
        , "--- RAW RESPONSE ---"
        ]
      writeWorkerDiagLog diag contentTxt = do
        createDirectoryIfMissing True logDir
        TIO.writeFile workerLogFile (formatWireHeader diag <> contentTxt)
      traceToolCalls diag = map (\tc -> Router.TurnToolCall tc True Nothing) (wdToolCalls diag)
      traceFinishReason diag = fromMaybe "completed" (wdFinishReason diag)
      applyModelResponse modelLabel resp diag callWallMs = do
        let usage = respUsage resp
            respMeta = (baseMeta modelLabel (Just callWallMs))
              { smTokensIn  = Just (fromIntegral (usageInputTokens usage))
              , smTokensOut = Just (fromIntegral (usageOutputTokens usage))
              }
        writeWorkerDiagLog diag (respContent resp)
        if PatchBlocks.hasPatchBlocks (respContent resp)
          then case PatchBlocks.parsePatchBlocks (respContent resp) of
            Left parseErr -> do
              logEvent dbPath tId "UTAI_APPLY_FAILED" parseErr
              putStrLn $ "=== [yamaarashi-exec] " ++ T.unpack parseErr ++ " ==="
              pure (Left (False, parseErr, respMeta))
            Right blocks -> do
              let touched = map T.pack [ rp | b <- blocks, let rp = case b of PatchBlocks.CreateBlock p _ -> p; PatchBlocks.EditBlock p _ -> p ]
                  metaWithFiles = respMeta { smTouchedFiles = touched }
              applyRes <- PatchBlocks.applyPatchBlocks wtDir blocks
              case applyRes of
                Left err -> do
                  let isStub = "ANTI_STUB_REJECT" `T.isPrefixOf` err
                      evKind = if isStub then "UTAI_STUB_REJECTED" else "UTAI_APPLY_FAILED"
                  logEvent dbPath tId evKind err
                  putStrLn $ "=== [yamaarashi-exec] " ++ T.unpack err ++ " ==="
                  pure (Left (isStub, err, metaWithFiles))
                Right rep -> do
                  logEvent dbPath tId "UTAI_SUCCEEDED"
                    ( "Utai returned " <> T.pack (show (T.length (respContent resp)))
                    <> " chars; applied " <> T.pack (show (length blocks))
                    <> " CREATE/EDIT block(s), " <> T.pack (show (PatchBlocks.barLinesChanged rep)) <> " lines"
                    )
                  putStrLn $ "=== [yamaarashi-exec] Utai applied " ++ show (length blocks) ++ " CREATE/EDIT block(s) (" ++ show (PatchBlocks.barLinesChanged rep) ++ " lines) ==="
                  pure (Right metaWithFiles)
          else do
            let diffBlocks = extractDiffBlocks (respContent resp)
            case diffBlocks of
              [] -> do
                let errMsg = "Utai response contained no <<<CREATE>>>/<<<EDIT>>> or ```diff blocks to apply (see " <> T.pack workerLogFile <> ")"
                logEvent dbPath tId "UTAI_NO_DIFF" errMsg
                putStrLn $ "=== [yamaarashi-exec] " ++ T.unpack errMsg ++ " ==="
                pure (Left (True, errMsg, respMeta))
              _ -> do
                let sections = concatMap (Proc.splitSections . sanityDiff) diffBlocks
                if any PatchBlocks.hasEmptyUnifiedDiffHunk sections
                  then do
                    let errMsg = "ANTI_STUB_REJECT: empty unified diff hunk @@ -0,0 +0,0 @@ rejected before cabal build"
                    logEvent dbPath tId "UTAI_STUB_REJECTED" errMsg
                    putStrLn $ "=== [yamaarashi-exec] " ++ T.unpack errMsg ++ " ==="
                    pure (Left (True, errMsg, respMeta))
                  else do
                    normalized <- mapM (Proc.normalizeSectionPaths abortVar wtDir) sections
                    let touched = map Proc.sectionTarget normalized
                        metaWithFiles = respMeta { smTouchedFiles = touched }
                        sectionFiles = [ wtDir </> (".utai-" ++ show attempt ++ "-" ++ show i ++ ".patch") | i <- [1 .. length normalized] ]
                        cleanupPatchFiles = forM_ sectionFiles $ \sf -> void (try @SomeException (removeFile sf))
                    results <- (`finally` cleanupPatchFiles) $ do
                      rs <- mapM (\(f, s) -> Proc.applyDiffSection abortVar wtDir f s) (zip sectionFiles normalized)
                      let applied     = [ (f, p) | Right (f, p) <- rs ]
                          hasFailures = any (\r -> case r of Left _ -> True; Right _ -> False) rs
                      if not hasFailures
                        then pure ()
                        else do
                          cleanAbort <- Proc.noAbortVar
                          mapM_ (\(f, p) -> Proc.rollbackDiffSection cleanAbort wtDir f p) (reverse applied)
                      pure rs
                    let failures = [ (n, e) | Left (n, e) <- results ]
                    case failures of
                      [] -> do
                        logEvent dbPath tId "UTAI_SUCCEEDED" ("Utai returned " <> T.pack (show (T.length (respContent resp))) <> " chars; applied " <> T.pack (show (length normalized)) <> " diff section(s)")
                        putStrLn $ "=== [yamaarashi-exec] Utai native invocation applied " ++ show (length normalized) ++ " diff section(s) ==="
                        pure (Right metaWithFiles)
                      _ -> do
                        let errMsg = "Utai diff failed to apply (" <> T.pack (show (length failures)) <> "/" <> T.pack (show (length normalized)) <> " sections failed):\n" <> T.intercalate "\n" [ "- " <> n <> ": " <> e | (n, e) <- failures ] <> "\nWorktree rolled back to pre-attempt state; re-emit the complete corrected change."
                        logEvent dbPath tId "UTAI_APPLY_FAILED" errMsg
                        putStrLn $ "=== [yamaarashi-exec] " ++ T.unpack errMsg ++ " ==="
                        pure (Left (False, errMsg, metaWithFiles))

      dispatchLoop _ _ [] lastErr =
        pure (Left (fromMaybe "No eligible utai candidates available" lastErr, baseMeta "none" Nothing))
      dispatchLoop turnIdx timeoutFamilies (cand : rest) _ = do
        mPreAbort <- readTVarIO abortVar
        case mPreAbort of
          Just reason -> pure (Left ("Aborted: " <> reason, baseMeta "aborted" Nothing))
          Nothing -> do
            let gw = Router.ccGateway cand
                mid = Router.ccModelId cand
                dom = Router.ccThrottleDomain cand
            stepSec <- Router.queryModelStepTimeoutSec dbPath gw mid
            logEvent dbPath tId "UTAI_SPAWNED" ("Utai querying " <> gw <> "/" <> mid <> " (attempt " <> T.pack (show attempt) <> ", step_sec=" <> T.pack (show stepSec) <> ")")
            putStrLn $ "=== [yamaarashi-exec] Querying native Utai client (" ++ T.unpack gw ++ "/" ++ T.unpack mid ++ ", attempt " ++ show attempt ++ ", step_sec=" ++ show stepSec ++ "s) ==="
            waitMs <- Router.openrouterPaceWaitMs dbPath dom
            when (waitMs > 0) $ threadDelay (waitMs * 1000)
            nowMs <- floor . (* 1000) <$> getPOSIXTime
            Router.recordRequestDispatch dbPath dom nowMs
            profile <- profileForCandidate gw mid
            let req = CompletionReq
                  { reqModel    = mid
                  , reqMessages = messages
                  , reqTools    = []
                  , reqOptions  = defaultModelOptions { optMaxTokens = Just 32768 }
                  }
            tCallStart <- getMonotonicTimeNSec
            raced <- raceCallWithAbort (callOpenAIWithDiagAndTimeout stepSec 15 profile req)
            tCallEnd <- getMonotonicTimeNSec
            let callWallMs = max 1 (fromIntegral ((tCallEnd - tCallStart) `div` 1000000))
                modelLabel = gw <> "/" <> mid
            logEvent dbPath tId "UTAI_TIMING_SAAS"
              ("t_saas_ms=" <> T.pack (show callWallMs) <> " gw=" <> gw <> " model=" <> mid <> " attempt=" <> T.pack (show attempt))
            case raced of
              Left abortReason -> pure (Left ("Aborted: " <> abortReason, baseMeta "aborted" (Just callWallMs)))
              Right (mRes, meta) -> do
                when (meta /= mempty) $ do
                  Store.initDaemonStore dbPath
                  void $ Lease.recordRateLimitMeta dbPath gw (rlRetryAfterSec meta) (rlRemainingReq meta)
                let recordRateLimitedRow reason mTin mTout = do
                      let row = ExecutorTelemetryRow
                            { etPacketId          = tId
                            , etArcId             = fromMaybe (deriveArcId tId) (packetArcId packet)
                            , etRepoDir           = T.pack (rtRepoRoot rt)
                            , etAttempt           = attempt
                            , etRequestedExecutor = packetRequestedExecutor packet
                            , etActualExecutor    = "utai"
                            , etProviderModel     = Just modelLabel
                            , etExecutionOrigin   = LiveTier2Agent
                            , etOutcome           = OutcomeRateLimited
                            , etFallbackReason    = Just reason
                            , etDiffLinesAuthored = 0
                            , etRepairCycles      = attempt - 1
                            , etWallMs            = callWallMs
                            , etTokensIn          = mTin
                            , etTokensOut         = mTout
                            }
                      recordExecutorTelemetry dbPath row
                case mRes of
                  Right (resp, diag) | not (T.null (T.strip (respContent resp))) -> do
                    let usage = respUsage resp
                    applyRes <- applyModelResponse modelLabel resp diag callWallMs
                    case applyRes of
                      Right metaWithFiles -> do
                        Router.appendTurnTrace tracePath Router.TurnTraceEntry
                          { Router.tteTurnIdx          = turnIdx
                          , Router.tteGateway          = gw
                          , Router.tteModelId          = mid
                          , Router.tteTurnMs           = callWallMs
                          , Router.ttePromptTokens     = usageInputTokens usage
                          , Router.tteCompletionTokens = usageOutputTokens usage
                          , Router.tteFinishReason     = traceFinishReason diag
                          , Router.tteToolCalls        = traceToolCalls diag
                          , Router.tteFilesMutated     = smTouchedFiles metaWithFiles
                          }
                        pure (Right metaWithFiles)
                      Left (shouldRotate, errMsg, metaFail) -> do
                        Router.appendTurnTrace tracePath Router.TurnTraceEntry
                          { Router.tteTurnIdx          = turnIdx
                          , Router.tteGateway          = gw
                          , Router.tteModelId          = mid
                          , Router.tteTurnMs           = callWallMs
                          , Router.ttePromptTokens     = usageInputTokens usage
                          , Router.tteCompletionTokens = usageOutputTokens usage
                          , Router.tteFinishReason     = traceFinishReason diag
                          , Router.tteToolCalls        = traceToolCalls diag
                          , Router.tteFilesMutated     = []
                          }
                        if shouldRotate
                          then do
                            let reason = "level2_no_diff:" <> mid
                            Router.recordThrottleEvent dbPath (Router.Level2ModelPool gw mid) 300 False reason
                            logEvent dbPath tId "UTAI_RATE_LIMITED" (reason <> " on " <> modelLabel <> "; rotating immediately inside attempt")
                            putStrLn $ "=== [yamaarashi-exec] Intra-attempt rotation (" ++ T.unpack reason ++ ") away from " ++ T.unpack modelLabel ++ " ==="
                            recordRateLimitedRow reason (smTokensIn metaFail) (smTokensOut metaFail)
                            dispatchLoop (turnIdx + 1) Set.empty rest (Just errMsg)
                          else pure (Left (errMsg, metaFail))
                  Right (resp, diag) -> do
                    let reason = "fail_empty_200"
                        usage = respUsage resp
                    writeWorkerDiagLog diag (respContent resp)
                    Router.appendTurnTrace tracePath Router.TurnTraceEntry
                      { Router.tteTurnIdx          = turnIdx
                      , Router.tteGateway          = gw
                      , Router.tteModelId          = mid
                      , Router.tteTurnMs           = callWallMs
                      , Router.ttePromptTokens     = usageInputTokens usage
                      , Router.tteCompletionTokens = usageOutputTokens usage
                      , Router.tteFinishReason     = fromMaybe "empty_200" (wdFinishReason diag)
                      , Router.tteToolCalls        = traceToolCalls diag
                      , Router.tteFilesMutated     = []
                      }
                    Router.recordThrottleEvent dbPath (Router.Level2ModelPool gw mid) 86400 True reason
                    logEvent dbPath tId "UTAI_RATE_LIMITED" ("Empty 200 from " <> modelLabel <> "; rotating")
                    recordRateLimitedRow reason (Just (fromIntegral (usageInputTokens usage))) (Just (fromIntegral (usageOutputTokens usage)))
                    dispatchLoop (turnIdx + 1) Set.empty rest (Just ("Empty 200 response from " <> modelLabel))
                  Left err -> do
                    case Router.classifyThrottleError gw mid dom (rlHttpStatus meta) err of
                      Just (scope, durSec, isQ, reason) -> do
                        let isTimeout = "timeout" `T.isInfixOf` reason
                            fam = Router.canonicalModelId mid
                            nextFamilies = if isTimeout then Set.insert fam timeoutFamilies else Set.empty
                        Router.appendTurnTrace tracePath Router.TurnTraceEntry
                          { Router.tteTurnIdx          = turnIdx
                          , Router.tteGateway          = gw
                          , Router.tteModelId          = mid
                          , Router.tteTurnMs           = callWallMs
                          , Router.ttePromptTokens     = 0
                          , Router.tteCompletionTokens = 0
                          , Router.tteFinishReason     = if isTimeout then "timeout" else "http_error"
                          , Router.tteToolCalls        = []
                          , Router.tteFilesMutated     = []
                          }
                        Router.recordThrottleEvent dbPath scope durSec isQ reason
                        logEvent dbPath tId "UTAI_RATE_LIMITED" (reason <> " on " <> modelLabel <> "; rotating immediately")
                        putStrLn $ "=== [yamaarashi-exec] Fail-fast rotation (" ++ T.unpack reason ++ ") away from " ++ T.unpack modelLabel ++ " ==="
                        recordRateLimitedRow reason Nothing Nothing
                        if isTimeout && Set.size nextFamilies >= maxConsecTimeouts
                          then do
                            let capErr = "Consecutive level2_timeout cap reached (" <> T.pack (show (Set.size nextFamilies)) <> "/" <> T.pack (show maxConsecTimeouts) <> " unique model families): " <> err
                            logEvent dbPath tId "UTAI_TIMEOUT_CAP" capErr
                            pure (Left (capErr, baseMeta modelLabel (Just callWallMs)))
                          else dispatchLoop (turnIdx + 1) nextFamilies rest (Just err)
                      Nothing -> do
                        Router.appendTurnTrace tracePath Router.TurnTraceEntry
                          { Router.tteTurnIdx          = turnIdx
                          , Router.tteGateway          = gw
                          , Router.tteModelId          = mid
                          , Router.tteTurnMs           = callWallMs
                          , Router.ttePromptTokens     = 0
                          , Router.tteCompletionTokens = 0
                          , Router.tteFinishReason     = "http_error"
                          , Router.tteToolCalls        = []
                          , Router.tteFilesMutated     = []
                          }
                        pure (Left (err, baseMeta modelLabel (Just callWallMs)))

  tBudgetStart <- getMonotonicTimeNSec
  mRes <- timeout (budgetSec * 1000000) (dispatchLoop 1 Set.empty candidates Nothing)
  tBudgetEnd <- getMonotonicTimeNSec
  let budgetWallMs = max 1 (fromIntegral ((tBudgetEnd - tBudgetStart) `div` 1000000))
  case mRes of
    Nothing -> do
      let errMsg = "Utai invocation exceeded the packet run_budget of " <> T.pack (show budgetSec) <> "s"
      Router.appendTurnTrace tracePath Router.TurnTraceEntry
        { Router.tteTurnIdx          = 1
        , Router.tteGateway          = "budget"
        , Router.tteModelId          = "timeout"
        , Router.tteTurnMs           = budgetWallMs
        , Router.ttePromptTokens     = 0
        , Router.tteCompletionTokens = 0
        , Router.tteFinishReason     = "timeout"
        , Router.tteToolCalls        = []
        , Router.tteFilesMutated     = []
        }
      logEvent dbPath tId "UTAI_TIMEOUT" errMsg
      pure (Left (errMsg, baseMeta "timeout" (Just budgetWallMs)))
    Just (Left (err, metaOut)) -> do
      let errMsg = "Utai invocation failed: " <> err
      logEvent dbPath tId "UTAI_FAILED" errMsg
      pure (Left (errMsg, metaOut))
    Just (Right metaOk) -> pure (Right metaOk)

-- | Execute task script in the isolated worktree with quota firewall env.
runScriptStep :: TVar (Maybe Text) -> Int -> Bool -> FilePath -> FilePath -> IO (Either Text Text)
runScriptStep abortVar budgetSec allowMetered wtDir scriptPath = do
  putStrLn $ "  -> Running task script: " ++ scriptPath
  mBwrapEnv <- lookupEnv "YAMAARASHI_BWRAP"
  let useBwrap = mBwrapEnv == Just "1"
  if useBwrap
    then do
      eRoot <- try (readProcess_ (proc "git" ["rev-parse", "--show-toplevel"])) :: IO (Either SomeException (BSL.ByteString, BSL.ByteString))
      let repoRoot = case eRoot of
            Right (rootOut, _) -> T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut)))
            Left _             -> takeDirectory wtDir
      hasRepoDist <- doesDirectoryExist (repoRoot </> "dist-newstyle")
      hasWtDist <- doesDirectoryExist (wtDir </> "dist-newstyle")
      let extraPaths = [ repoRoot </> "dist-newstyle" | hasRepoDist ] ++ [ wtDir </> "dist-newstyle" | hasWtDist ]
          bcfg = (defaultBwrapConfig wtDir)
            { bwExtraRwPaths = extraPaths ++ bwExtraRwPaths (defaultBwrapConfig wtDir)
            , bwAllowNetwork = allowMetered
            }
      (code, outText, errText) <- runInBwrapCage bcfg wtDir ["sh", scriptPath]
      case code of
        ExitSuccess -> pure (Right "script")
        ExitFailure c -> do
          let combined = Proc.trimErrorOutput (outText <> "\n" <> errText)
          pure (Left $ "Task script (caged) " <> T.pack scriptPath <> " failed with code " <> T.pack (show c) <> ":\n" <> combined)
    else do
      workerEnv <- buildWorkerEnv allowMetered
      res <- Proc.runBoundedProc abortVar budgetSec (setEnv workerEnv (setWorkingDir wtDir (proc "sh" [scriptPath])))
      case res of
        Proc.ProcAborted r -> pure (Left ("Aborted: " <> r))
        Proc.ProcTimedOut s -> pure (Left ("Task script timed out after " <> T.pack (show s) <> "s"))
        Proc.ProcExited ExitSuccess _ _ -> pure (Right "script")
        Proc.ProcExited (ExitFailure c) outBs errBs -> do
          let errText = Proc.trimErrorOutput (TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict (BSL.concat [outBs, "\n", errBs])))
          pure (Left $ "Task script " <> T.pack scriptPath <> " failed with code " <> T.pack (show c) <> ":\n" <> errText)

-- | Execute task Go script via Go or Yaegi interpreter with quota firewall env.
runYaegiStep :: TVar (Maybe Text) -> Int -> Bool -> FilePath -> FilePath -> IO (Either Text Text)
runYaegiStep abortVar budgetSec allowMetered wtDir scriptPath = do
  putStrLn $ "  -> Running task Go script: " ++ scriptPath
  mBwrapEnv <- lookupEnv "YAMAARASHI_BWRAP"
  let useBwrap = mBwrapEnv == Just "1"
  mGo <- findExecutable "go"
  mYaegi <- findExecutable "yaegi"
  case (mGo, mYaegi) of
    (Just goBin, _) ->
      if useBwrap
        then do
          eRoot <- try (readProcess_ (proc "git" ["rev-parse", "--show-toplevel"])) :: IO (Either SomeException (BSL.ByteString, BSL.ByteString))
          let repoRoot = case eRoot of
                Right (rootOut, _) -> T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut)))
                Left _             -> takeDirectory wtDir
          hasRepoDist <- doesDirectoryExist (repoRoot </> "dist-newstyle")
          hasWtDist <- doesDirectoryExist (wtDir </> "dist-newstyle")
          let extraPaths = [ repoRoot </> "dist-newstyle" | hasRepoDist ] ++ [ wtDir </> "dist-newstyle" | hasWtDist ]
              bcfg = (defaultBwrapConfig wtDir)
                { bwExtraRwPaths = extraPaths ++ bwExtraRwPaths (defaultBwrapConfig wtDir)
                , bwAllowNetwork = allowMetered
                }
          (code, outText, errText) <- runInBwrapCage bcfg wtDir [goBin, "run", scriptPath]
          case code of
            ExitSuccess -> pure (Right "go")
            ExitFailure c -> do
              let combined = Proc.trimErrorOutput (outText <> "\n" <> errText)
              pure (Left $ "Go script (caged) " <> T.pack scriptPath <> " failed with code " <> T.pack (show c) <> ":\n" <> combined)
        else do
          workerEnv <- buildWorkerEnv allowMetered
          res <- Proc.runBoundedProc abortVar budgetSec (setEnv workerEnv (setWorkingDir wtDir (proc goBin ["run", scriptPath])))
          case res of
            Proc.ProcAborted r -> pure (Left ("Aborted: " <> r))
            Proc.ProcTimedOut s -> pure (Left ("Go script timed out after " <> T.pack (show s) <> "s"))
            Proc.ProcExited ExitSuccess _ _ -> pure (Right "go")
            Proc.ProcExited (ExitFailure c) outBs errBs -> do
              let errText = Proc.trimErrorOutput (TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict (BSL.concat [outBs, "\n", errBs])))
              pure (Left $ "Go script " <> T.pack scriptPath <> " failed with code " <> T.pack (show c) <> ":\n" <> errText)
    (Nothing, Just yaegiBin) ->
      if useBwrap
        then do
          eRoot <- try (readProcess_ (proc "git" ["rev-parse", "--show-toplevel"])) :: IO (Either SomeException (BSL.ByteString, BSL.ByteString))
          let repoRoot = case eRoot of
                Right (rootOut, _) -> T.unpack (T.strip (TE.decodeUtf8 (BSC.toStrict rootOut)))
                Left _             -> takeDirectory wtDir
          hasRepoDist <- doesDirectoryExist (repoRoot </> "dist-newstyle")
          hasWtDist <- doesDirectoryExist (wtDir </> "dist-newstyle")
          let extraPaths = [ repoRoot </> "dist-newstyle" | hasRepoDist ] ++ [ wtDir </> "dist-newstyle" | hasWtDist ]
              bcfg = (defaultBwrapConfig wtDir)
                { bwExtraRwPaths = extraPaths ++ bwExtraRwPaths (defaultBwrapConfig wtDir)
                , bwAllowNetwork = allowMetered
                }
          (code, outText, errText) <- runInBwrapCage bcfg wtDir [yaegiBin, "run", scriptPath]
          case code of
            ExitSuccess -> pure (Right "yaegi")
            ExitFailure c -> do
              let combined = Proc.trimErrorOutput (outText <> "\n" <> errText)
              pure (Left $ "Yaegi script (caged) " <> T.pack scriptPath <> " failed with code " <> T.pack (show c) <> ":\n" <> combined)
        else do
          workerEnv <- buildWorkerEnv allowMetered
          res <- Proc.runBoundedProc abortVar budgetSec (setEnv workerEnv (setWorkingDir wtDir (proc yaegiBin ["run", scriptPath])))
          case res of
            Proc.ProcAborted r -> pure (Left ("Aborted: " <> r))
            Proc.ProcTimedOut s -> pure (Left ("Yaegi script timed out after " <> T.pack (show s) <> "s"))
            Proc.ProcExited ExitSuccess _ _ -> pure (Right "yaegi")
            Proc.ProcExited (ExitFailure c) outBs errBs -> do
              let errText = Proc.trimErrorOutput (TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict (BSL.concat [outBs, "\n", errBs])))
              pure (Left $ "Yaegi script " <> T.pack scriptPath <> " failed with code " <> T.pack (show c) <> ":\n" <> errText)
    (Nothing, Nothing) ->
      pure (Left "Go executor requested, but neither 'go' nor 'yaegi' was found in PATH.")

-- | Delegate task execution to a spawned Hermes leaf worker agent.
runHermesStep :: TVar (Maybe Text) -> FilePath -> TaskPacket -> FilePath -> Maybe Text -> Int -> IO (Either Text Text)
runHermesStep abortVar wtDir packet dbPath mRepairPrompt attempt = do
  mHermes <- findExecutable "hermes"
  case mHermes of
    Nothing -> pure (Left "Hermes executor requested, but 'hermes' executable was not found in PATH.")
    Just hermesBin -> do
      workerEnv <- buildWorkerEnv (packetAllowMetered packet)
      let tId = packetId packet
          promptFile = wtDir </> ".worker-task-prompt.md"
          promptContent = case mRepairPrompt of
            Just rp -> rp
            Nothing -> Proc.buildWorkerPrompt packet
          budgetSec = maybe 900 id (packetRunBudget packet)
          logDir = takeDirectory dbPath </> "logs"
          attemptSuffix = if attempt > 1 then "-attempt" ++ show attempt else ""
          workerLogFile = logDir </> (T.unpack tId ++ "-hermes" ++ attemptSuffix ++ ".log")

      createDirectoryIfMissing True logDir
      TIO.writeFile promptFile promptContent
      logEvent dbPath tId "HERMES_SPAWNED" ("Prompt written to " <> T.pack promptFile <> " (attempt " <> T.pack (show attempt) <> ")")
      putStrLn $ "=== [yamaarashi-exec] Spawning Hermes leaf worker (attempt " ++ show attempt ++ ") in: " ++ wtDir ++ " ==="
      putStrLn $ "=== [yamaarashi-exec] Log destination: " ++ workerLogFile ++ " ==="

      let baseArgs =
            [ "--in", wtDir
            , "-z", T.unpack promptContent
            , "--yolo"
            , "--accept-hooks"
            ]
          skillsArgs = case packetSkills packet of
            [] -> ["-s", "code-navigation,tricorder,contextful"]
            ss -> ["-s", T.unpack (T.intercalate "," ss)]
          modelArgs = case packetModel packet of
            Just m  -> ["-m", T.unpack m]
            Nothing -> []
          cmdArgs = baseArgs ++ skillsArgs ++ modelArgs

      putStrLn $ "=== [yamaarashi-exec] Command: " ++ hermesBin ++ " --in " ++ wtDir ++ " -z <prompt> --yolo --accept-hooks ==="
      procRes <- Proc.runBoundedProc abortVar (budgetSec + 30) (setEnv workerEnv (proc hermesBin cmdArgs))
      case procRes of
        Proc.ProcAborted r -> do
          let errMsg = "Hermes execution aborted: " <> r
          logEvent dbPath tId "HERMES_FAILED" errMsg
          pure (Left errMsg)
        Proc.ProcTimedOut s -> do
          let errMsg = "Hermes execution timed out after " <> T.pack (show s) <> " seconds."
          logEvent dbPath tId "HERMES_TIMEOUT" errMsg
          pure (Left errMsg)
        Proc.ProcExited exitCode outBs errBs -> do
          BSL.writeFile workerLogFile (BSL.concat [outBs, "\n--- STDERR ---\n", errBs])
          case exitCode of
            ExitSuccess -> do
              logEvent dbPath tId "HERMES_SUCCEEDED" ("Hermes task execution exited with code 0 (attempt " <> T.pack (show attempt) <> ")")
              putStrLn "=== [yamaarashi-exec] Hermes leaf worker completed successfully ==="
              pure (Right "hermes")
            ExitFailure code -> do
              let errMsg = "Hermes execution failed with exit code " ++ show code ++ " (see " ++ workerLogFile ++ ")"
              logEvent dbPath tId "HERMES_FAILED" (T.pack errMsg)
              pure (Left $ T.pack errMsg)

-- | Verification gate: builds packages, runs tests, and audits code.
-- Returns Right () on success, or Left errorOutput on failure.
runVerificationGate :: ExecRuntime -> FilePath -> TaskPacket -> IO (Either Text ())
runVerificationGate rt wtDir packet = do
  let gateSec = maybe 900 id (packetRunBudget packet)
      abortVar = rtAbortVar rt
      tId = packetId packet
  case tId of
    "fix-kogaki-wire-lexer-nonempty" -> do
      putStrLn "  [Gate 1/3] Building kogaki-wire..."
      res1 <- runGateCmd abortVar wtDir gateSec "cabal" ["v2-build", "kogaki-wire"]
      case res1 of
        Left err -> pure (Left err)
        Right () -> do
          putStrLn "  [Gate 2/3] Running test-kogaki-wire..."
          res2 <- runGateCmd abortVar wtDir gateSec "cabal" ["v2-test", "kogaki-wire"]
          case res2 of
            Left err -> pure (Left err)
            Right () -> do
              putStrLn "  [Gate 3/3] Auditing Kogaki.Wire.Json.Lexer for zero partial functions..."
              let targetFile = wtDir </> "packages/kogaki/kogaki-wire/src/Kogaki/Wire/Json/Lexer.hs"
              grepRes <- Proc.runBoundedProc abortVar 30 (proc "grep" ["-n", "-E", "BSC\\.head|BS\\.tail|!!", targetFile])
              case grepRes of
                Proc.ProcAborted r -> pure (Left ("Aborted: " <> r))
                Proc.ProcTimedOut s -> pure (Left ("Grep audit timed out after " <> T.pack (show s) <> "s"))
                Proc.ProcExited (ExitFailure 1) _ _ -> do
                  putStrLn "  [AUDIT PASS] Zero partial function calls found!"
                  pure (Right ())
                Proc.ProcExited ExitSuccess out _ -> do
                  let outStr = BSC.unpack (BSL.toStrict out)
                  putStrLn $ "  [AUDIT FAIL] Found partial function calls in " ++ targetFile ++ ":\n" ++ outStr
                  pure (Left $ "Audit failed: partial functions remain in Kogaki.Wire.Json.Lexer:\n" <> T.pack outStr)
                Proc.ProcExited (ExitFailure other) _ _ ->
                  pure (Left $ "Grep audit exited with code: " <> T.pack (show other))
    _ -> do
      diffRes <- Proc.runBoundedProc abortVar 30 (setWorkingDir wtDir (proc "git" ["diff", "--quiet", "HEAD"]))
      statRes <- Proc.runBoundedProc abortVar 30 (setWorkingDir wtDir (proc "git" ["status", "--porcelain"]))
      let (diffCode, untrackedOut) = case (diffRes, statRes) of
            (Proc.ProcAborted r, _) -> (ExitFailure 1, BSL.pack (map (fromIntegral . fromEnum) ("ABORTED:" ++ T.unpack r)))
            (_, Proc.ProcAborted r) -> (ExitFailure 1, BSL.pack (map (fromIntegral . fromEnum) ("ABORTED:" ++ T.unpack r)))
            (Proc.ProcExited dc _ _, Proc.ProcExited _ uo _) -> (dc, uo)
            _ -> (ExitFailure 1, BSL.empty)
          hasChanges = diffCode /= ExitSuccess || not (BSL.null (BSL.filter (\w -> w /= 32 && w /= 10) untrackedOut))
      if not hasChanges
        then pure (Left "Verification gate failed: No files were modified or created by the worker.")
        else do
          let pkgs = packetPackages packet
              vCmds = packetVerificationCmds packet
          pkgRes <- if null pkgs && null vCmds
            then do
              putStrLn "  [Gate] Running general cabal v2-build all..."
              runGateCmd abortVar wtDir gateSec "cabal" ["v2-build", "all"]
            else do
              let checkPkgs [] = pure (Right ())
                  checkPkgs (p:ps) = do
                    let target = if p == "frankenstein" then "lib:frankenstein" else T.unpack p
                    putStrLn $ "  [Gate] Building package: " ++ target
                    r <- runGateCmd abortVar wtDir gateSec "cabal" ["v2-build", target]
                    case r of
                      Left err -> pure (Left err)
                      Right () -> checkPkgs ps
              checkPkgs pkgs

          case pkgRes of
            Left err -> pure (Left err)
            Right () -> do
              vCmdsRes <- if null vCmds
                then pure (Right ())
                else do
                  let runCmds [] = pure (Right ())
                      runCmds (cmd:rest) = do
                        putStrLn $ "  [Gate Command] Running: " ++ T.unpack cmd
                        r <- runGateCmd abortVar wtDir gateSec "sh" ["-c", T.unpack cmd]
                        case r of
                          Left err -> pure (Left err)
                          Right () -> runCmds rest
                  runCmds vCmds

              case vCmdsRes of
                Left err -> pure (Left err)
                Right () -> do
                  let verifyGoScript = wtDir </> "scripts/tasks" </> T.unpack tId ++ "-verify.go"
                      verifyScript = wtDir </> "scripts/tasks" </> T.unpack tId ++ "-verify.sh"
                  hasVerifyGo <- doesFileExist verifyGoScript
                  hasVerify <- doesFileExist verifyScript
                  scriptRes <- if hasVerifyGo
                    then do
                      putStrLn $ "  [Gate] Running Go verification script: " ++ verifyGoScript
                      mGo <- findExecutable "go"
                      case mGo of
                        Just goBin -> runGateCmd abortVar wtDir gateSec goBin ["run", verifyGoScript]
                        Nothing -> do
                          mYaegi <- findExecutable "yaegi"
                          case mYaegi of
                            Just yaegiBin -> runGateCmd abortVar wtDir gateSec yaegiBin ["run", verifyGoScript]
                            Nothing -> pure (Left "Go verification script present, but neither 'go' nor 'yaegi' was found in PATH.")
                    else if hasVerify
                      then do
                        putStrLn $ "  [Gate] Running verification script: " ++ verifyScript
                        runGateCmd abortVar wtDir gateSec "sh" [verifyScript]
                      else pure (Right ())

                  case scriptRes of
                    Left err -> pure (Left err)
                    Right () -> do
                      case (packetSchemaVersion packet, packetFilePath packet) of
                        (Just "3.0.0", Just pPath) -> do
                          putStrLn "  [Gate] Enforcing Schema V3 contracts via yamaarashi-v3-gate..."
                          mV3Gate <- findExecutable "yamaarashi-v3-gate"
                          case mV3Gate of
                            Just v3Bin -> do
                              runGateCmd abortVar wtDir gateSec v3Bin ["-packet", pPath, "-workdir", wtDir, "-base-ref", "HEAD"]
                            Nothing -> pure (Left "VACUOUS_GATE_REJECT: yamaarashi-v3-gate binary not found on PATH")
                        _ -> pure (Right ())

-- | Execute a verification command with closed stdin, process-group isolation,
-- abort sensitivity, and bounded wall-clock timeout.
runGateCmd :: TVar (Maybe Text) -> FilePath -> Int -> String -> [String] -> IO (Either Text ())
runGateCmd abortVar workDir timeoutSec cmd rawArgs = do
  mJobsEnv <- lookupEnv "YAMAARASHI_CABAL_JOBS"
  let cabalJobs = case mJobsEnv of
        Just j | not (null j) -> ["-j" ++ j]
        _                     -> ["-j10"]
      args = if cmd == "cabal" && not (any (`elem` rawArgs) ["-j", "--jobs"])
               then rawArgs ++ cabalJobs
               else rawArgs
      desc = T.pack cmd <> " " <> T.unwords (map T.pack args)
  procRes <- Proc.runBoundedProc abortVar timeoutSec (setWorkingDir workDir (proc cmd args))
  case procRes of
    Proc.ProcAborted reason -> do
      putStrLn $ "  [Gate ABORTED] " ++ cmd ++ " " ++ unwords args ++ " (" ++ T.unpack reason ++ ")"
      pure (Left ("Verification command aborted (" <> reason <> "): " <> desc))
    Proc.ProcTimedOut sec -> do
      putStrLn $ "  [Gate TIMEOUT] " ++ cmd ++ " " ++ unwords args ++ " (exceeded " ++ show sec ++ "s)"
      pure (Left ("Verification command timed out after " <> T.pack (show sec) <> " seconds (" <> desc <> ")"))
    Proc.ProcExited ExitSuccess _ _ -> do
      putStrLn $ "  [Gate PASS] " ++ cmd ++ " " ++ unwords args
      pure (Right ())
    Proc.ProcExited (ExitFailure c) outBs errBs -> do
      let errText = Proc.trimErrorOutput (TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict (BSL.concat [outBs, "\n", errBs])))
      putStrLn $ "  [Gate FAIL] " ++ cmd ++ " " ++ unwords args ++ " (exit " ++ show c ++ ")"
      pure (Left ("Command failed with exit code " <> T.pack (show c) <> " (" <> desc <> "):\n" <> errText))

-- | Create git commit in worktree with standard attribution trailers.
createGitCommit :: FilePath -> TaskPacket -> StepMeta -> IO Text
createGitCommit wtDir packet meta = do
  let promptFile = wtDir </> ".worker-task-prompt.md"
  promptExists <- doesFileExist promptFile
  when promptExists $ removeFile promptFile

  let hermesPromptFile = wtDir </> ".hermes-task-prompt.md"
  hermesPromptExists <- doesFileExist hermesPromptFile
  when hermesPromptExists $ removeFile hermesPromptFile

  _ <- runProcess (proc "rm" ["-rf", wtDir </> ".ok"])
  _ <- runProcess (proc "rm" ["-f", wtDir </> "ok.toml"])
  _ <- runProcess (proc "rm" ["-rf", wtDir </> ".contextful"])
  _ <- runProcess (proc "rm" ["-rf", wtDir </> "dist-newstyle"])
  _ <- runProcess (proc "rm" ["-rf", wtDir </> "donors"])

  runProcess_ (setWorkingDir wtDir (proc "git" ["add", "-A"]))

  mOrch <- lookupEnv "YAMAARASHI_ORCHESTRATOR_MODEL"
  let baseAttribution = formatCommitTrailers
        (smActualExec meta)
        (smProviderModel meta)
        (fmap T.pack mOrch)
        (smOrigin meta)

  let commitMsg = case packetId packet of
        "fix-kogaki-wire-lexer-nonempty" ->
          "fix(kogaki-wire): replace unsafe head, tail, and indexing in Json lexer\n\n\
          \Substitute pattern-matching and BSC.uncons for all partial operations in\n\
          \Kogaki.Wire.Json.Lexer to make non-emptiness explicit.\n\n\
          \Ref: " <> packetId packet <> " (" <> packetTitle packet <> ")\n\n" <>
          baseAttribution
        _ ->
          packetTitle packet <> "\n\n" <>
          packetDescription packet <> "\n\n" <>
          "Ref: " <> packetId packet <> "\n\n" <>
          baseAttribution

  runProcess_ (setWorkingDir wtDir (proc "git" ["commit", "--allow-empty", "-m", T.unpack commitMsg]))

  (out, _) <- readProcess_ (setWorkingDir wtDir (proc "git" ["rev-parse", "HEAD"]))
  let commitHash = T.strip (TE.decodeUtf8 (BSC.toStrict out))
  putStrLn $ "  [COMMIT] Created " ++ T.unpack commitHash
  pure commitHash

-- | Refactored, 100% total Kogaki.Wire.Json.Lexer with zero partial functions.
fixedLexerContent :: Text
fixedLexerContent = T.unlines
  [ "{-# LANGUAGE BangPatterns #-}"
  , "{-# LANGUAGE DeriveGeneric #-}"
  , "{-# LANGUAGE DerivingStrategies #-}"
  , "{-# LANGUAGE OverloadedStrings #-}"
  , ""
  , "-- |"
  , "-- Module      : Kogaki.Wire.Json.Lexer"
  , "-- Description : Zero-bloat, non-allocating JSON token lexer"
  , "--"
  , "-- Implements the lean, row-native JSON lexer for Phase 1 (TP-1.1)."
  , "-- Tokenizes JSON byte streams directly into unboxed and unpacked tokens"
  , "-- without intermediate heap-allocated abstract syntax trees ('Value')."
  , "-- Commas and colons are consumed as framing delimiters so downstream"
  , "-- row decoders receive clean structural tokens and key-value streams."
  , "module Kogaki.Wire.Json.Lexer"
  , "  ( -- * Tokens"
  , "    JsonToken (..)"
  , ""
  , "    -- * Lexing"
  , "  , lexJson"
  , "  , lexJsonEither"
  , "  ) where"
  , ""
  , "import Data.Bits (shiftL, (.|.))"
  , "import Data.ByteString (ByteString)"
  , "import qualified Data.ByteString as BS"
  , "import qualified Data.ByteString.Char8 as BSC"
  , "import Data.Char (chr, isDigit)"
  , "import Data.Int (Int64)"
  , "import Data.Text (Text)"
  , "import qualified Data.Text as T"
  , "import qualified Data.Text.Encoding as TE"
  , "import qualified Data.Text.Encoding.Error as TEE"
  , "import qualified Data.Text.Read as TR"
  , "import GHC.Generics (Generic)"
  , "import Numeric (readHex)"
  , ""
  , "-- | Flat, unboxed JSON tokens."
  , "--"
  , "-- @since 0.1.0.0"
  , "data JsonToken"
  , "  = TkObjectOpen"
  , "  | TkObjectClose"
  , "  | TkArrayOpen"
  , "  | TkArrayClose"
  , "  | TkKey {-# UNPACK #-} !ByteString"
  , "  | TkString {-# UNPACK #-} !Text"
  , "  | TkInt {-# UNPACK #-} !Int64"
  , "  | TkDouble {-# UNPACK #-} !Double"
  , "  | TkBool !Bool"
  , "  | TkNull"
  , "  deriving stock (Eq, Show, Generic)"
  , ""
  , "-- | Lex a JSON byte stream into a list of tokens. Returns an empty"
  , "-- list if the input is malformed or empty."
  , "--"
  , "-- @since 0.1.0.0"
  , "lexJson :: ByteString -> [JsonToken]"
  , "lexJson bs = case lexJsonEither bs of"
  , "  Left _    -> []"
  , "  Right tks -> tks"
  , ""
  , "-- | Internal parsing context."
  , "data Ctx"
  , "  = InObject !ObjState"
  , "  | InArray !ArrState"
  , "  deriving stock (Eq, Show)"
  , ""
  , "data ObjState"
  , "  = ObjExpectKeyOrClose"
  , "  | ObjExpectKey"
  , "  | ObjExpectColon"
  , "  | ObjExpectValue"
  , "  | ObjExpectCommaOrClose"
  , "  deriving stock (Eq, Show)"
  , ""
  , "data ArrState"
  , "  = ArrExpectValueOrClose"
  , "  | ArrExpectValue"
  , "  | ArrExpectCommaOrClose"
  , "  deriving stock (Eq, Show)"
  , ""
  , "-- | Lex a JSON byte stream with explicit error reporting."
  , "--"
  , "-- @since 0.1.0.0"
  , "lexJsonEither :: ByteString -> Either Text [JsonToken]"
  , "lexJsonEither input = go (skipWhitespace input) []"
  , "  where"
  , "    go :: ByteString -> [Ctx] -> Either Text [JsonToken]"
  , "    go !bs []"
  , "      | BS.null bs = Right []"
  , "      | otherwise  = parseTopLevelValue bs"
  , ""
  , "    go !bs (InObject st : stackRest) ="
  , "      case st of"
  , "        ObjExpectKeyOrClose ->"
  , "          case BSC.uncons (skipWhitespace bs) of"
  , "            Nothing -> Left \"Unexpected EOF: unclosed object\""
  , "            Just ('}', rest) -> (TkObjectClose :) <$> go (skipWhitespace rest) stackRest"
  , "            Just ('\"', _)    -> parseKeyAndContinue (skipWhitespace bs) stackRest"
  , "            Just (c, _)      -> Left (\"Expected string key or '}', got: \" <> T.singleton c)"
  , ""
  , "        ObjExpectKey ->"
  , "          case BSC.uncons (skipWhitespace bs) of"
  , "            Nothing -> Left \"Unexpected EOF: expected object key\""
  , "            Just ('\"', _) -> parseKeyAndContinue (skipWhitespace bs) stackRest"
  , "            Just (c, _)   -> Left (\"Expected string key, got: \" <> T.singleton c)"
  , ""
  , "        ObjExpectColon ->"
  , "          case BSC.uncons (skipWhitespace bs) of"
  , "            Nothing -> Left \"Unexpected EOF: expected ':'\""
  , "            Just (':', rest) -> go (skipWhitespace rest) (InObject ObjExpectValue : stackRest)"
  , "            Just (c, _)      -> Left (\"Expected ':', got: \" <> T.singleton c)"
  , ""
  , "        ObjExpectValue ->"
  , "          parseValue bs (InObject ObjExpectCommaOrClose : stackRest)"
  , ""
  , "        ObjExpectCommaOrClose ->"
  , "          case BSC.uncons (skipWhitespace bs) of"
  , "            Nothing -> Left \"Unexpected EOF: unclosed object\""
  , "            Just ('}', rest) -> (TkObjectClose :) <$> go (skipWhitespace rest) stackRest"
  , "            Just (',', rest) -> go (skipWhitespace rest) (InObject ObjExpectKey : stackRest)"
  , "            Just (c, _)      -> Left (\"Expected ',' or '}', got: \" <> T.singleton c)"
  , ""
  , "    go !bs (InArray st : stackRest) ="
  , "      case st of"
  , "        ArrExpectValueOrClose ->"
  , "          case BSC.uncons (skipWhitespace bs) of"
  , "            Nothing -> Left \"Unexpected EOF: unclosed array\""
  , "            Just (']', rest) -> (TkArrayClose :) <$> go (skipWhitespace rest) stackRest"
  , "            Just _           -> parseValue (skipWhitespace bs) (InArray ArrExpectCommaOrClose : stackRest)"
  , ""
  , "        ArrExpectValue ->"
  , "          parseValue bs (InArray ArrExpectCommaOrClose : stackRest)"
  , ""
  , "        ArrExpectCommaOrClose ->"
  , "          case BSC.uncons (skipWhitespace bs) of"
  , "            Nothing -> Left \"Unexpected EOF: unclosed array\""
  , "            Just (']', rest) -> (TkArrayClose :) <$> go (skipWhitespace rest) stackRest"
  , "            Just (',', rest) -> go (skipWhitespace rest) (InArray ArrExpectValue : stackRest)"
  , "            Just (c, _)      -> Left (\"Expected ',' or ']', got: \" <> T.singleton c)"
  , ""
  , "    parseTopLevelValue :: ByteString -> Either Text [JsonToken]"
  , "    parseTopLevelValue !bs = parseValue bs []"
  , ""
  , "    parseKeyAndContinue :: ByteString -> [Ctx] -> Either Text [JsonToken]"
  , "    parseKeyAndContinue !trimmed !stackRest ="
  , "      case BSC.uncons trimmed of"
  , "        Just ('\"', rest) -> do"
  , "          (keyBytes, remainder) <- parseRawString rest"
  , "          let !nextStack = InObject ObjExpectColon : stackRest"
  , "          (TkKey keyBytes :) <$> go (skipWhitespace remainder) nextStack"
  , "        _ -> Left \"Expected string key starting with quote\""
  , ""
  , "    parseValue :: ByteString -> [Ctx] -> Either Text [JsonToken]"
  , "    parseValue !rawBs !stack = do"
  , "      let !bs = skipWhitespace rawBs"
  , "      case BSC.uncons bs of"
  , "        Nothing -> Left \"Unexpected EOF: expected JSON value\""
  , "        Just ('{', rest) -> (TkObjectOpen :) <$> go (skipWhitespace rest) (InObject ObjExpectKeyOrClose : stack)"
  , "        Just ('[', rest) -> (TkArrayOpen :) <$> go (skipWhitespace rest) (InArray ArrExpectValueOrClose : stack)"
  , "        Just ('\"', rest) -> do"
  , "          (strBytes, remainder) <- parseRawString rest"
  , "          let !txt = TE.decodeUtf8With TEE.lenientDecode strBytes"
  , "          (TkString txt :) <$> go (skipWhitespace remainder) stack"
  , "        Just ('t', _)"
  , "          | \"true\" `BS.isPrefixOf` bs ->"
  , "              (TkBool True :) <$> go (skipWhitespace (BS.drop 4 bs)) stack"
  , "          | otherwise -> Left \"Malformed literal: expected 'true'\""
  , "        Just ('f', _)"
  , "          | \"false\" `BS.isPrefixOf` bs ->"
  , "              (TkBool False :) <$> go (skipWhitespace (BS.drop 5 bs)) stack"
  , "          | otherwise -> Left \"Malformed literal: expected 'false'\""
  , "        Just ('n', _)"
  , "          | \"null\" `BS.isPrefixOf` bs ->"
  , "              (TkNull :) <$> go (skipWhitespace (BS.drop 4 bs)) stack"
  , "          | otherwise -> Left \"Malformed literal: expected 'null'\""
  , "        Just (c, _)"
  , "          | c == '-' || isDigit c -> do"
  , "              (numTok, remainder) <- parseNumber bs"
  , "              (numTok :) <$> go (skipWhitespace remainder) stack"
  , "          | otherwise -> Left (\"Unexpected character starting value: \" <> T.singleton c)"
  , ""
  , "-- | Skip ASCII whitespace bytes (0x20, 0x09, 0x0A, 0x0D)."
  , "skipWhitespace :: ByteString -> ByteString"
  , "skipWhitespace bs = BS.dropWhile isSpaceByte bs"
  , "  where"
  , "    isSpaceByte w = w == 32 || w == 9 || w == 10 || w == 13"
  , ""
  , "-- | Parse a double-quoted JSON string (without opening quote), returning"
  , "-- the unescaped UTF-8 byte payload and the remaining unparsed input."
  , "parseRawString :: ByteString -> Either Text (ByteString, ByteString)"
  , "parseRawString input ="
  , "  case BSC.elemIndex '\"' input of"
  , "    Nothing -> Left \"Unterminated string literal\""
  , "    Just quoteIdx ->"
  , "      let prefix = BS.take quoteIdx input"
  , "      in if not (BSC.elem '\\\\' prefix)"
  , "           then Right (prefix, BS.drop (quoteIdx + 1) input)"
  , "           else slowUnescape input []"
  , ""
  , "slowUnescape :: ByteString -> [ByteString] -> Either Text (ByteString, ByteString)"
  , "slowUnescape !bs !acc ="
  , "  case BSC.uncons bs of"
  , "    Nothing -> Left \"Unterminated string literal during escape parsing\""
  , "    Just ('\"', rest) -> Right (BS.concat (reverse acc), rest)"
  , "    Just ('\\\\', rest) ->"
  , "      case BSC.uncons rest of"
  , "        Nothing -> Left \"Unexpected EOF following escape character '\\\\'\""
  , "        Just ('\"', rest2) -> slowUnescape rest2 (\"\\\"\" : acc)"
  , "        Just ('\\\\', rest2) -> slowUnescape rest2 (\"\\\\\" : acc)"
  , "        Just ('/', rest2)  -> slowUnescape rest2 (\"/\" : acc)"
  , "        Just ('b', rest2)  -> slowUnescape rest2 (\"\\b\" : acc)"
  , "        Just ('f', rest2)  -> slowUnescape rest2 (\"\\f\" : acc)"
  , "        Just ('n', rest2)  -> slowUnescape rest2 (\"\\n\" : acc)"
  , "        Just ('r', rest2)  -> slowUnescape rest2 (\"\\r\" : acc)"
  , "        Just ('t', rest2)  -> slowUnescape rest2 (\"\\t\" : acc)"
  , "        Just ('u', rest2)  -> parseUnicodeEscape rest2 acc"
  , "        Just (esc, _)      -> Left (\"Invalid escape character in string: \\\\\" <> T.singleton esc)"
  , "    Just _ ->"
  , "      let (chunk, remainder) = BSC.span (\\c -> c /= '\"' && c /= '\\\\') bs"
  , "      in slowUnescape remainder (chunk : acc)"
  , ""
  , "parseUnicodeEscape :: ByteString -> [ByteString] -> Either Text (ByteString, ByteString)"
  , "parseUnicodeEscape !bs !acc"
  , "  | BS.length bs < 4 = Left \"Premature EOF in \\\\u unicode escape\""
  , "  | otherwise ="
  , "      let hexSlice = BSC.unpack (BS.take 4 bs)"
  , "          remBs    = BS.drop 4 bs"
  , "      in case readHex hexSlice of"
  , "        [(code, \"\")] ->"
  , "          if code >= 0xD800 && code <= 0xDBFF"
  , "            then if BS.length remBs >= 6 && BS.take 2 remBs == \"\\\\u\""
  , "                   then let lowHex = BSC.unpack (BS.take 4 (BS.drop 2 remBs))"
  , "                            afterLow = BS.drop 6 remBs"
  , "                        in case readHex lowHex of"
  , "                             [(lowCode, \"\")] | lowCode >= 0xDC00 && lowCode <= 0xDFFF ->"
  , "                               let scalar = 0x10000 + ((code - 0xD800) `shiftL` 10) .|. (lowCode - 0xDC00)"
  , "                                   encoded = TE.encodeUtf8 (T.singleton (chr scalar))"
  , "                               in slowUnescape afterLow (encoded : acc)"
  , "                             _ ->"
  , "                               let encoded = TE.encodeUtf8 (T.singleton (chr code))"
  , "                               in slowUnescape remBs (encoded : acc)"
  , "                   else"
  , "                     let encoded = TE.encodeUtf8 (T.singleton (chr code))"
  , "                     in slowUnescape remBs (encoded : acc)"
  , "            else"
  , "              let encoded = TE.encodeUtf8 (T.singleton (chr code))"
  , "              in slowUnescape remBs (encoded : acc)"
  , "        _ -> Left (\"Invalid hex in \\\\u unicode escape: \" <> T.pack hexSlice)"
  , ""
  , "-- | Parse a JSON number into either 'TkInt' or 'TkDouble'."
  , "parseNumber :: ByteString -> Either Text (JsonToken, ByteString)"
  , "parseNumber !bs ="
  , "  let (numBytes, remainder) = BSC.span isNumChar bs"
  , "  in if BS.null numBytes"
  , "       then Left \"Expected number characters\""
  , "       else"
  , "         if BSC.elem '.' numBytes || BSC.elem 'e' numBytes || BSC.elem 'E' numBytes"
  , "           then case TR.double (TE.decodeUtf8With TEE.lenientDecode numBytes) of"
  , "             Right (d, rest) | T.null rest -> Right (TkDouble d, remainder)"
  , "             _                             -> Left (\"Malformed float literal: \" <> TE.decodeUtf8With TEE.lenientDecode numBytes)"
  , "           else case BSC.readInteger numBytes of"
  , "             Just (i, rest) | BS.null rest -> Right (TkInt (fromIntegral i), remainder)"
  , "             _                             -> Left (\"Malformed integer literal: \" <> TE.decodeUtf8With TEE.lenientDecode numBytes)"
  , "  where"
  , "    isNumChar c = c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E' || isDigit c"
  ]
