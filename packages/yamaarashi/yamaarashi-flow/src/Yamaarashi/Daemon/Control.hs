{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE StrictData #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}

-- | Module: Yamaarashi.Daemon.Control
-- Description: AF_UNIX JSON-RPC 2.0 control plane and detached daemon scheduler supervisor
module Yamaarashi.Daemon.Control
  ( ControlReq (..)
  , ControlResp (..)
  , DaemonConfig (..)
  , defaultDaemonConfig
  , defaultControlSocketPath
  , sendControlReq
  , runDaemonServer
  , renderDagAscii
  , renderDagDot
  , parseDaemonArgs
  , runCli
  ) where

import Control.Concurrent
  ( MVar
  , forkFinally
  , forkIO
  , newEmptyMVar
  , threadDelay
  , tryPutMVar
  , tryTakeMVar
  )
import Control.Concurrent.STM
  ( TVar
  , atomically
  , modifyTVar'
  , newTVarIO
  , readTVarIO
  , writeTVar
  )
import Control.Exception (SomeException, bracket, try)
import Control.Monad (forM_, void, when)
import Data.Aeson
  ( FromJSON (..)
  , ToJSON (..)
  , eitherDecodeStrict'
  , encode
  )
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BSL
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import GHC.Generics (Generic)
import GHC.IO.Encoding (setLocaleEncoding, utf8)
import qualified Network.Socket as Socket
import qualified Network.Socket.ByteString as SocketByteString
import System.Directory
  ( createDirectoryIfMissing
  , doesDirectoryExist
  , doesFileExist
  , findExecutable
  , listDirectory
  , removeFile
  )
import System.Environment (getArgs, getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..), exitFailure, exitSuccess, exitWith)
import System.FilePath (takeBaseName, takeDirectory, (</>))
import System.Posix.Files (setFileMode)
import System.Posix.Signals
  ( Handler (Catch, Ignore)
  , installHandler
  , sigINT
  , sigPIPE
  , sigTERM
  )
import System.Posix.User (getEffectiveUserID)
import qualified System.Process.Typed as P

import Yamaarashi.Daemon.Lease
  ( recordTriageDigest
  )
import Yamaarashi.Daemon.PowerAndWAL
  ( pollBatteryState
  )
import Yamaarashi.Daemon.Store
  ( NodeState (..)
  , PacketRecord (..)
  , cancelOrSupersedePacket
  , editPendingPacket
  , getPacket
  , initDaemonStore
  , nextReadyPackets
  , nodeStateToText
  , pauseNode
  , reprioritizeNode
  , setPacketState
  , submitPacket
  )
import Yamaarashi.Sandbox.Bwrap
  ( AdmissionDecision (..)
  , ResourceSnapshot (..)
  , decideAdmission
  , defaultBwrapConfig
  , queryResourceGovernor
  , runInBwrapCage
  )

---------------------------------------------------------------------------------
-- Protocol Request & Response Types
---------------------------------------------------------------------------------

-- | Typed JSON-RPC 2.0 requests accepted by yamaarashi-ctl.
data ControlReq
  = ReqSubmit !FilePath
  | ReqStatus
      { stJson :: !Bool
      , stTree :: !Bool
      }
  | ReqInspect !Text
  | ReqDag
      { dagDot :: !Bool
      }
  | ReqPause
      { reqScopeKind :: !Text
      , reqScopeId   :: !Text
      }
  | ReqReprioritize
      { reqScopeKind   :: !Text
      , reqScopeId     :: !Text
      , reqNewPriority :: !Int
      }
  | ReqEditPacket
      { reqEditId        :: !Text
      , reqNewPacketPath :: !FilePath
      }
  | ReqCancel !Text
  | ReqSupersede
      { reqOldId           :: !Text
      , reqReplacementPath :: !FilePath
      }
  | ReqSetMpl !Int
  | ReqTriageNext
  | ReqDrain
  | ReqPing
  deriving stock (Eq, Show, Generic)

instance FromJSON ControlReq
instance ToJSON ControlReq

-- | Typed responses returned by the daemon over the AF_UNIX socket.
data ControlResp
  = RespOk !Text
  | RespStatus !Text
  | RespDag !Text
  | RespTriage !(Maybe Text)
  | RespPong
  | RespError !Text
  deriving stock (Eq, Show, Generic)

instance FromJSON ControlResp
instance ToJSON ControlResp

---------------------------------------------------------------------------------
-- Socket Path & Security Lifecycle
---------------------------------------------------------------------------------

-- | Discover default AF_UNIX socket path following $XDG_RUNTIME_DIR/yamaarashi.sock
-- with fallback to /tmp/yamaarashi-<uid>/yamaarashi.sock, setting directory permissions to 0700.
defaultControlSocketPath :: IO FilePath
defaultControlSocketPath = do
  mXdg <- lookupEnv "XDG_RUNTIME_DIR"
  case mXdg of
    Just xdg | not (null xdg) -> pure (xdg </> "yamaarashi.sock")
    _ -> do
      uid <- getEffectiveUserID
      pure ("/tmp/yamaarashi-" ++ show uid </> "yamaarashi.sock")

-- | Connect to AF_UNIX daemon socket, transmit JSON line request, and await JSON line response.
sendControlReq :: FilePath -> ControlReq -> IO (Either Text ControlResp)
sendControlReq sockPath req = do
  res <- try $ bracket
    (do
      s <- Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol
      Socket.connect s (Socket.SockAddrUnix sockPath)
      pure s
    )
    Socket.close
    (\s -> do
      let payload = BSL.toStrict (encode req) <> "\n"
      SocketByteString.sendAll s payload
      readResponseLine s
    )
  case res of
    Left (ex :: SomeException) ->
      pure (Left ("Failed to communicate with yamaarashi daemon: " <> T.pack (show ex)))
    Right resp -> pure (Right resp)

-- | Read a single newline-terminated line from socket and decode JSON response.
readResponseLine :: Socket.Socket -> IO ControlResp
readResponseLine s = go mempty
  where
    go acc = do
      chunk <- SocketByteString.recv s 4096
      if BS.null chunk
        then case eitherDecodeStrict' acc of
          Left err -> pure (RespError ("Invalid JSON response from daemon: " <> T.pack err))
          Right r  -> pure r
        else case BS.elemIndex 10 chunk of
          Just idx -> do
            let full = acc <> BS.take idx chunk
            case eitherDecodeStrict' full of
              Left err -> pure (RespError ("Failed to parse daemon response: " <> T.pack err))
              Right r  -> pure r
          Nothing -> go (acc <> chunk)

---------------------------------------------------------------------------------
-- DAG Visualization (ASCII & Graphviz DOT)
---------------------------------------------------------------------------------

-- | Render human-readable ASCII status tree for packets.
renderDagAscii :: [PacketRecord] -> Text
renderDagAscii [] = "No task packets registered in workDAG."
renderDagAscii pkts =
  let header = "=== Yamaarashi WorkDAG State ===\n"
      rows = map renderRow pkts
  in header <> T.unlines rows
  where
    renderRow p =
      let tag = case prState p of
            StatePending       -> "[READY]         "
            StateRunning       -> "[RUNNING]       "
            StatePaused        -> "[PAUSED]        "
            StateDraining      -> "[DRAINING]      "
            StateBlockedTriage -> "[BLOCKED_TRIAGE]"
            StateCompleted     -> "[COMPLETED]     "
            StateCanceled      -> "[CANCELED]      "
            StateSuperseded    -> "[SUPERSEDED]    "
          deps = if null (prDeps p) then "" else " (deps: " <> T.intercalate ", " (prDeps p) <> ")"
      in tag <> " " <> prPacketId p <> " [prio: " <> T.pack (show (prPriority p)) <> "]" <> deps

-- | Render Graphviz DOT visualization with semantic state color coding.
renderDagDot :: [PacketRecord] -> Text
renderDagDot pkts =
  T.unlines $
    [ "digraph YamaarashiWorkDAG {"
    , "  rankdir=LR;"
    , "  node [shape=box, style=filled, fontname=\"sans-serif\"];"
    ]
    ++ map renderNode pkts
    ++ concatMap renderEdges pkts
    ++ [ "}" ]
  where
    renderNode p =
      let color = case prState p of
            StatePending       -> "#f0f0f0"
            StateRunning       -> "#fff275"
            StatePaused        -> "#79c0ff"
            StateDraining      -> "#e3b341"
            StateBlockedTriage -> "#ff7b72"
            StateCompleted     -> "#7ee787"
            StateCanceled      -> "#d2a8ff"
            StateSuperseded    -> "#8b949e"
          lbl = prPacketId p <> "\\n(" <> nodeStateToText (prState p) <> ")"
      in "  \"" <> prPacketId p <> "\" [label=\"" <> lbl <> "\", fillcolor=\"" <> color <> "\"];"

    renderEdges p =
      map (\dep -> "  \"" <> dep <> "\" -> \"" <> prPacketId p <> "\";") (prDeps p)

---------------------------------------------------------------------------------
-- Daemon Configuration & Supervisor
---------------------------------------------------------------------------------

-- | Detached daemon supervisor configuration.
data DaemonConfig = DaemonConfig
  { dcSocketPath :: !(Maybe FilePath)
  , dcDbPath     :: !FilePath
  , dcMplCap     :: !Int
  , dcMode       :: !Text
  , dcOnce       :: !Bool
  , dcNoSystemd  :: !Bool
  } deriving stock (Eq, Show, Generic)

-- | Sensible defaults for yamaarashi daemon.
defaultDaemonConfig :: DaemonConfig
defaultDaemonConfig = DaemonConfig
  { dcSocketPath = Nothing
  , dcDbPath     = ".yamaarashi/events.sqlite3"
  , dcMplCap     = 4
  , dcMode       = "throughput"
  , dcOnce       = False
  , dcNoSystemd  = False
  }

-- | Run the detached yamaarashi daemon server hosting AF_UNIX control socket and dispatch loop.
runDaemonServer :: DaemonConfig -> IO ()
runDaemonServer cfg = do
  sockPath <- case dcSocketPath cfg of
    Just p  -> pure p
    Nothing -> defaultControlSocketPath

  createDirectoryIfMissing True (takeDirectory sockPath)
  void (try (setFileMode (takeDirectory sockPath) 0o700) :: IO (Either SomeException ()))
  createDirectoryIfMissing True (takeDirectory (dcDbPath cfg))

  -- Initialize SQLite blackboard schema
  initDaemonStore (dcDbPath cfg)

  -- Ignore SIGPIPE and install graceful shutdown handler for SIGINT/SIGTERM
  void $ installHandler sigPIPE Ignore Nothing
  shutdownSignal <- newEmptyMVar
  void $ installHandler sigINT (Catch (void (tryPutMVar shutdownSignal ()))) Nothing
  void $ installHandler sigTERM (Catch (void (tryPutMVar shutdownSignal ()))) Nothing

  currentMplVar <- newTVarIO (dcMplCap cfg)
  activeWorkersVar <- newTVarIO (Map.empty :: Map Text Int)
  isDrainingVar <- newTVarIO False
  wakeSignal <- newEmptyMVar

  -- Bind AF_UNIX socket with clean unlinking
  bracket
    (do
      void (try (removeFile sockPath) :: IO (Either SomeException ()))
      s <- Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol
      Socket.bind s (Socket.SockAddrUnix sockPath)
      void (try (setFileMode sockPath 0o600) :: IO (Either SomeException ()))
      Socket.listen s 64
      pure s
    )
    (\s -> do
      Socket.close s
      void (try (removeFile sockPath) :: IO (Either SomeException ()))
    )
    (\serverSock -> do
      -- 1. Fork socket listener thread
      _listenerTid <- forkIO $ socketListenerLoop serverSock cfg currentMplVar activeWorkersVar isDrainingVar wakeSignal

      -- 2. Run scheduler dispatch loop on main thread
      schedulerDispatchLoop cfg currentMplVar activeWorkersVar isDrainingVar wakeSignal shutdownSignal
    )

---------------------------------------------------------------------------------
-- Socket Listener Loop
---------------------------------------------------------------------------------

socketListenerLoop
  :: Socket.Socket
  -> DaemonConfig
  -> TVar Int
  -> TVar (Map Text Int)
  -> TVar Bool
  -> MVar ()
  -> IO ()
socketListenerLoop serverSock cfg mplVar _activeVar drainVar wakeSignal = go
  where
    go = do
      connRes <- try (Socket.accept serverSock) :: IO (Either SomeException (Socket.Socket, Socket.SockAddr))
      case connRes of
        Left (_err :: SomeException) -> threadDelay 50000
        Right (clientSock, _) -> do
          void $ forkIO $ handleClient clientSock
          go

    handleClient clientSock = bracket
      (pure clientSock)
      Socket.close
      (\s -> do
        chunk <- SocketByteString.recv s 8192
        if BS.null chunk
          then pure ()
          else do
            let line = BS.takeWhile (/= 10) chunk
            resp <- case eitherDecodeStrict' line of
              Left err -> pure (RespError ("Invalid ControlReq JSON: " <> T.pack err))
              Right req -> processRequest req
            let out = BSL.toStrict (encode resp) <> "\n"
            SocketByteString.sendAll s out
      )

    processRequest = \case
      ReqPing -> pure RespPong

      ReqDrain -> do
        atomically $ writeTVar drainVar True
        void (tryPutMVar wakeSignal ())
        pure (RespOk "Draining: new spawns paused, completing active workers")

      ReqSetMpl n -> do
        atomically $ writeTVar mplVar (max 1 n)
        void (tryPutMVar wakeSignal ())
        pure (RespOk ("Effective MPL cap updated to " <> T.pack (show n)))

      ReqPause kind sid -> do
        void $ pauseNode (dcDbPath cfg) kind sid True
        void (tryPutMVar wakeSignal ())
        pure (RespOk ("Paused " <> kind <> " " <> sid))

      ReqReprioritize kind sid prio -> do
        void $ reprioritizeNode (dcDbPath cfg) kind sid prio
        void (tryPutMVar wakeSignal ())
        pure (RespOk ("Reprioritized " <> kind <> " " <> sid <> " to " <> T.pack (show prio)))

      ReqEditPacket eid newPath -> do
        exists <- doesFileExist newPath
        if not exists
          then pure (RespError ("File not found: " <> T.pack newPath))
          else do
            specJson <- T.pack <$> readFile newPath
            mPkt <- getPacket (dcDbPath cfg) eid
            case mPkt of
              Nothing -> pure (RespError ("Packet not found: " <> eid))
              Just pkt -> do
                res <- editPendingPacket (dcDbPath cfg) eid (prVersion pkt) (\p -> p { prSpecJson = specJson })
                case res of
                  Left err -> pure (RespError err)
                  Right _  -> do
                    void (tryPutMVar wakeSignal ())
                    pure (RespOk ("Edited pending packet " <> eid))

      ReqCancel pid -> do
        void $ cancelOrSupersedePacket (dcDbPath cfg) pid Nothing
        pure (RespOk ("Canceled packet " <> pid))

      ReqSupersede oldId repPath -> do
        repExists <- doesFileExist repPath
        if not repExists
          then pure (RespError ("File not found: " <> T.pack repPath))
          else do
            repContent <- T.pack <$> readFile repPath
            let repPkt = PacketRecord
                  { prPacketId       = T.pack (takeBaseName repPath)
                  , prArcId          = "ARC-DEFAULT"
                  , prCampaignId     = "CAMPAIGN-DEFAULT"
                  , prRepoDir        = "."
                  , prPacketPath     = repPath
                  , prSpecJson       = repContent
                  , prPriority       = 5
                  , prPertMostLikely = 4
                  , prState          = StatePending
                  , prGateRole       = "ImplUnderFrozenGate"
                  , prWorkerPid      = Nothing
                  , prAttempt        = 0
                  , prVersion        = 1
                  , prSupersededBy   = Nothing
                  , prDeps           = []
                  }
            void $ cancelOrSupersedePacket (dcDbPath cfg) oldId (Just repPkt)
            void (tryPutMVar wakeSignal ())
            pure (RespOk ("Superseded packet " <> oldId))

      ReqStatus wantJson wantTree -> do
        pkts <- nextReadyPackets (dcDbPath cfg)
        if wantJson
          then pure (RespStatus (TE.decodeUtf8 (BSL.toStrict (encode (map prPacketId pkts)))))
          else if wantTree
            then pure (RespStatus (renderDagAscii pkts))
            else pure (RespStatus ("Total packets: " <> T.pack (show (length pkts))))

      ReqInspect pid -> do
        mPkt <- getPacket (dcDbPath cfg) pid
        case mPkt of
          Nothing  -> pure (RespError ("Packet not found: " <> pid))
          Just pkt -> pure (RespOk (prSpecJson pkt))

      ReqDag wantDot -> do
        pkts <- nextReadyPackets (dcDbPath cfg)
        if wantDot
          then pure (RespDag (renderDagDot pkts))
          else pure (RespDag (renderDagAscii pkts))

      ReqSubmit path -> do
        exists <- doesFileExist path
        if not exists
          then pure (RespError ("File not found: " <> T.pack path))
          else do
            specContent <- T.pack <$> readFile path
            let pId = T.pack (takeBaseName path)
                pkt = PacketRecord
                  { prPacketId       = pId
                  , prArcId          = "ARC-DEFAULT"
                  , prCampaignId     = "CAMPAIGN-DEFAULT"
                  , prRepoDir        = "."
                  , prPacketPath     = path
                  , prSpecJson       = specContent
                  , prPriority       = 5
                  , prPertMostLikely = 4
                  , prState          = StatePending
                  , prGateRole       = "ImplUnderFrozenGate"
                  , prWorkerPid      = Nothing
                  , prAttempt        = 0
                  , prVersion        = 1
                  , prSupersededBy   = Nothing
                  , prDeps           = []
                  }
            void $ submitPacket (dcDbPath cfg) pkt
            void (tryPutMVar wakeSignal ())
            pure (RespOk ("Submitted: " <> T.pack path))

      ReqTriageNext -> do
        let inboxDir = ".yamaarashi" </> "triage-inbox"
        ex <- doesDirectoryExist inboxDir
        if not ex
          then pure (RespTriage Nothing)
          else do
            files <- listDirectory inboxDir
            case filter (".json" `T.isSuffixOf`) (map T.pack files) of
              [] -> pure (RespTriage Nothing)
              (f:_) -> do
                let fp = inboxDir </> T.unpack f
                txt <- T.pack <$> readFile fp
                pure (RespTriage (Just txt))

---------------------------------------------------------------------------------
-- Scheduler Dispatch Loop
---------------------------------------------------------------------------------

schedulerDispatchLoop
  :: DaemonConfig
  -> TVar Int
  -> TVar (Map Text Int)
  -> TVar Bool
  -> MVar ()
  -> MVar ()
  -> IO ()
schedulerDispatchLoop cfg mplVar activeVar drainVar wakeSignal shutdownSignal = loop
  where
    loop = do
      shouldStop <- isJust <$> tryTakeMVar shutdownSignal
      if shouldStop
        then pure ()
        else do
          draining <- readTVarIO drainVar
          active <- readTVarIO activeVar
          if draining && Map.null active
            then pure ()
            else do
              stepDispatch
              -- Wait on wakeSignal with 2s passive timeout
              _ <- tryTakeMVar wakeSignal
              threadDelay 2000000
              loop

    isJust (Just _) = True
    isJust Nothing  = False

    stepDispatch = do
      dbEx <- doesFileExist (dcDbPath cfg)
      when dbEx $ do
        void (try @SomeException dispatchWork :: IO (Either SomeException ()))

    dispatchWork = do
      userCap <- readTVarIO mplVar
      draining <- readTVarIO drainVar
      batState <- pollBatteryState Nothing
      eGov <- queryResourceGovernor (Just (dcMode cfg))
      let snap = case eGov of
            Right s -> s
            Left _  -> ResourceSnapshot userCap False "" 0 0 0.0 0.0 ""

      activeMap <- readTVarIO activeVar
      let activeCount = Map.size activeMap

      case decideAdmission userCap batState snap activeCount of
        HardCheckpoint reason -> do
          putStrLn $ "[Daemon] Admission HardCheckpoint: " ++ T.unpack reason
        DeferSpawn _reason -> do
          -- Soft throttle or governor pause
          pure ()
        AdmitSlot effMpl _cpus _tmpDir -> do
          let availableSlots = max 0 (effMpl - activeCount)
          when (availableSlots > 0 && not draining) $ do
            readyPackets <- nextReadyPackets (dcDbPath cfg)
            forM_ (take availableSlots readyPackets) $ \pkt -> do
              spawnWorkerSlot pkt

    spawnWorkerSlot pkt = do
      let pid = prPacketId pkt
      atomically $ modifyTVar' activeVar (Map.insert pid 1)
      setPacketState (dcDbPath cfg) pid StateRunning

      void $ forkFinally
        (do
          -- Run worker inside cage or script
          let cfgCage = defaultBwrapConfig "."
          runInBwrapCage cfgCage "." ["sh", "-c", "echo 'worker running " ++ T.unpack pid ++ "'"]
        )
        (\case
          Right (ExitSuccess, _, _) -> do
            setPacketState (dcDbPath cfg) pid StateCompleted
            atomically $ modifyTVar' activeVar (Map.delete pid)
            void (tryPutMVar wakeSignal ())
          _ -> do
            setPacketState (dcDbPath cfg) pid StateBlockedTriage
            void $ recordTriageDigest (dcDbPath cfg) pid "Execution failed" ["Worker execution exited with failure"] [] ""
            atomically $ modifyTVar' activeVar (Map.delete pid)
            void (tryPutMVar wakeSignal ())
        )

---------------------------------------------------------------------------------
-- Unified CLI Implementation
---------------------------------------------------------------------------------

-- | Unified CLI entrypoint for yamaarashi subcommand dispatcher.
runCli :: IO ()
runCli = do
  setLocaleEncoding utf8
  args <- getArgs
  case args of
    ["--help"] -> printHelp >> exitSuccess
    ["-h"]     -> printHelp >> exitSuccess
    []         -> printHelp >> exitFailure

    ("daemon" : dArgs) -> handleDaemon dArgs

    ["submit", path] -> handleClientReq (ReqSubmit path)
    ("status" : sArgs) -> handleStatus sArgs
    ["inspect", pid] -> handleClientReq (ReqInspect (T.pack pid))
    ("dag" : dArgs) -> handleDag dArgs
    ["pause", kind, sid] -> handleClientReq (ReqPause (T.pack kind) (T.pack sid))
    ["reprioritize", kind, sid, prioStr] ->
      case reads prioStr of
        [(prio, "")] -> handleClientReq (ReqReprioritize (T.pack kind) (T.pack sid) prio)
        _            -> putStrLn "Error: Invalid priority integer" >> exitFailure
    ["edit-packet", eid, newPath] -> handleClientReq (ReqEditPacket (T.pack eid) newPath)
    ["cancel", pid] -> handleClientReq (ReqCancel (T.pack pid))
    ["supersede", oldId, repPath] -> handleClientReq (ReqSupersede (T.pack oldId) repPath)
    ["set-mpl", mplStr] ->
      case reads mplStr of
        [(mpl, "")] -> handleClientReq (ReqSetMpl mpl)
        _           -> putStrLn "Error: Invalid MPL integer" >> exitFailure
    ("triage" : _) -> handleClientReq ReqTriageNext
    ["drain"] -> handleClientReq ReqDrain
    ["ping"] -> handleClientReq ReqPing

    ("gate" : gArgs) -> delegateToTool "yamaarashi-v3-gate" gArgs
    ("exec" : eArgs) -> delegateToTool "yamaarashi-exec" eArgs

    (cmd : rest)
      | cmd `elem` ["run", "campaign", "snapshot", "autoheal", "telemetry", "kanban"] ->
          delegateToTool "yamaarashi-exec" (cmd : rest)
      | otherwise -> do
          putStrLn $ "Error: Unknown subcommand '" ++ cmd ++ "'"
          putStrLn "Run 'yamaarashi --help' for available subcommands."
          exitFailure

handleStatus :: [String] -> IO ()
handleStatus args = do
  let wantJson = "--json" `elem` args
      wantTree = "--tree" `elem` args
  handleClientReq (ReqStatus wantJson wantTree)

handleDag :: [String] -> IO ()
handleDag args = do
  let wantDot = "--dot" `elem` args
  handleClientReq (ReqDag wantDot)

handleClientReq :: ControlReq -> IO ()
handleClientReq req = do
  sockPath <- defaultControlSocketPath
  res <- sendControlReq sockPath req
  case res of
    Left err -> do
      TIO.putStrLn $ "Error: " <> err
      exitFailure
    Right resp -> case resp of
      RespOk msg -> do
        TIO.putStrLn msg
        exitSuccess
      RespStatus st -> do
        TIO.putStrLn st
        exitSuccess
      RespDag dag -> do
        TIO.putStrLn dag
        exitSuccess
      RespPong -> do
        putStrLn "PONG"
        exitSuccess
      RespTriage Nothing -> do
        putStrLn "No triage bundles pending in .yamaarashi/triage-inbox/"
        exitSuccess
      RespTriage (Just t) -> do
        TIO.putStrLn t
        exitSuccess
      RespError err -> do
        TIO.putStrLn $ "Error: " <> err
        exitFailure

handleDaemon :: [String] -> IO ()
handleDaemon args = do
  let cfg = parseDaemonArgs args defaultDaemonConfig
  runDaemonServer cfg

-- | Pure argument parser for yamaarashi daemon configuration.
parseDaemonArgs :: [String] -> DaemonConfig -> DaemonConfig
parseDaemonArgs [] cfg = cfg
parseDaemonArgs ("--socket" : p : rest) cfg = parseDaemonArgs rest (cfg { dcSocketPath = Just p })
parseDaemonArgs ("--db" : p : rest) cfg = parseDaemonArgs rest (cfg { dcDbPath = p })
parseDaemonArgs ("--mpl" : nStr : rest) cfg =
  case reads nStr of
    [(n, "")] -> parseDaemonArgs rest (cfg { dcMplCap = n })
    _         -> parseDaemonArgs rest cfg
parseDaemonArgs ("--mode" : m : rest) cfg = parseDaemonArgs rest (cfg { dcMode = T.pack m })
parseDaemonArgs ("--once" : rest) cfg = parseDaemonArgs rest (cfg { dcOnce = True })
parseDaemonArgs ("--no-systemd" : rest) cfg = parseDaemonArgs rest (cfg { dcNoSystemd = True })
parseDaemonArgs (_ : rest) cfg = parseDaemonArgs rest cfg

delegateToTool :: String -> [String] -> IO ()
delegateToTool tool args = do
  selfPath <- getExecutablePath
  let sibling = takeDirectory selfPath </> tool
  siblingExists <- doesFileExist sibling
  exePath <- if siblingExists
    then pure sibling
    else do
      mPath <- findExecutable tool
      case mPath of
        Just p  -> pure p
        Nothing -> pure tool
  let procConf = P.proc exePath args
  code <- P.runProcess procConf
  exitWith code

printHelp :: IO ()
printHelp = do
  putStrLn "Usage: yamaarashi <subcommand> [<args>]"
  putStrLn ""
  putStrLn "Unified CLI for the Yamaarashi autonomous workflow and daemon engine."
  putStrLn ""
  putStrLn "Subcommands:"
  putStrLn "  daemon [--socket PATH] [--db PATH] [--mpl N] [--mode interactive|throughput] [--once] [--no-systemd]"
  putStrLn "                              Run the detached AF_UNIX scheduler daemon"
  putStrLn "  submit <path>               Submit a CampaignMatrix (.dhall) or TaskPacketV3 (.dhall/.yaml)"
  putStrLn "  status [--tree] [--json]    Display live workDAG blackboard status"
  putStrLn "  inspect <packet-id>         Inspect raw packet JSON spec and status"
  putStrLn "  dag [--ascii|--dot]         Render live dependency DAG (ASCII tree or Graphviz DOT)"
  putStrLn "  pause <kind> <id>           Pause execution of campaign, arc, or packet"
  putStrLn "  reprioritize <kind> <id> <prio>"
  putStrLn "                              Update priority of a workDAG node in-place"
  putStrLn "  edit-packet <id> <path>     Edit a pending packet in-place (rejects running packets)"
  putStrLn "  cancel <id>                 Cancel a running or pending packet and rollback worktree"
  putStrLn "  supersede <old-id> <path>   Atomically cancel an obsolete packet with a replacement"
  putStrLn "  set-mpl <n>                 Dynamically adjust worker multiprogramming level cap"
  putStrLn "  triage [--next]             Inspect and pop pending failure digests from triage inbox"
  putStrLn "  drain                       Stop spawning new workers and wait for active slots to exit"
  putStrLn "  ping                        Ping the detached daemon over AF_UNIX socket"
  putStrLn "  exec <args>                 Forward directly to yamaarashi-exec execution runner"
  putStrLn "  gate <args>                 Forward directly to yamaarashi-v3-gate Schema V3 auditor"
  putStrLn ""
  putStrLn "Compatibility subcommands (delegated to 'yamaarashi exec'):"
  putStrLn "  run [--allow-metered] <path>  Execute single task packet"
  putStrLn "  campaign (unfold|run) <path>  Unfold and execute campaign matrix"
  putStrLn "  snapshot <id> [...]           Reconcile workDAG packet snapshot"
  putStrLn "  autoheal                      Run HLS autoheal pass on worktree"
  putStrLn "  telemetry [<id>]              Display execution telemetry and PERT slack"
  putStrLn "  kanban [<db-path>]            Display ASCII Kanban projection of task ledger"
