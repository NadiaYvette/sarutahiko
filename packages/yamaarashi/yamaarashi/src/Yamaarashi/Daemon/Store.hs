{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Module: Yamaarashi.Daemon.Store
-- Description: ACID SQLite WAL 3-tier campaign/arc/packet store with optimistic concurrency
module Yamaarashi.Daemon.Store
  ( NodeState (..)
  , nodeStateToText
  , textToNodeState
  , CampaignRecord (..)
  , ArcRecord (..)
  , PacketRecord (..)
  , withStoreDb
  , initDaemonStore
  , submitCampaignMatrix
  , submitPacket
  , editPendingPacket
  , cancelOrSupersedePacket
  , reprioritizeNode
  , pauseNode
  , nextReadyPackets
  , listAllPackets
  , setPacketPid
  , getPacket
  , setPacketState
  , listAuditLog
  ) where

import Control.Exception (bracket)
import Control.Monad (forM_, void)
import Data.Aeson (eitherDecodeStrict', encode)
import qualified Data.ByteString.Lazy as BSL
import Data.Int (Int64)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Database.SQLite3 as SQLite
import System.Directory (createDirectoryIfMissing)
import System.FilePath (takeDirectory)
import Yamaarashi.WorkDAG.Ingest
  ( PacketNode (..)
  , PacketStatus (..)
  , WorkDagState (..)
  , detectCycles
  )

-- | State of any node (campaign, arc, packet) in the 3-tier blackboard.
data NodeState
  = StatePending
  | StateRunning
  | StatePaused
  | StateDraining
  | StateBlockedTriage
  | StateUndead
  | StateFailed
  | StateCompleted
  | StateCanceled
  | StateSuperseded
  deriving stock (Eq, Ord, Show, Read, Enum, Bounded)

nodeStateToText :: NodeState -> Text
nodeStateToText = \case
  StatePending       -> "pending"
  StateRunning       -> "running"
  StatePaused        -> "paused"
  StateDraining      -> "draining"
  StateBlockedTriage -> "blocked_triage"
  StateUndead        -> "undead"
  StateFailed        -> "failed"
  StateCompleted     -> "completed"
  StateCanceled      -> "canceled"
  StateSuperseded    -> "superseded"

textToNodeState :: Text -> NodeState
textToNodeState = \case
  "pending"        -> StatePending
  "running"        -> StateRunning
  "paused"         -> StatePaused
  "draining"       -> StateDraining
  "blocked_triage" -> StateBlockedTriage
  "undead"         -> StateUndead
  "failed"         -> StateFailed
  "completed"      -> StateCompleted
  "canceled"       -> StateCanceled
  "superseded"     -> StateSuperseded
  _                -> StatePending

-- | Top-level campaign record in the 3-tier matrix.
data CampaignRecord = CampaignRecord
  { crCampaignId :: !Text
  , crTitle      :: !Text
  , crPriority   :: !Int
  , crState      :: !NodeState
  , crVersion    :: !Int
  , crCreatedAt  :: !Text
  , crUpdatedAt  :: !Text
  } deriving stock (Eq, Show)

-- | Intermediate arc record in a campaign.
data ArcRecord = ArcRecord
  { arArcId      :: !Text
  , arCampaignId :: !Text
  , arTitle      :: !Text
  , arPriority   :: !Int
  , arState      :: !NodeState
  , arDependsOn  :: ![Text]
  , arVersion    :: !Int
  } deriving stock (Eq, Show)

-- | Concrete task packet row bound to an arc and campaign.
data PacketRecord = PacketRecord
  { prPacketId       :: !Text
  , prArcId          :: !Text
  , prCampaignId     :: !Text
  , prRepoDir        :: !Text
  , prPacketPath     :: !FilePath
  , prSpecJson       :: !Text
  , prPriority       :: !Int
  , prPertMostLikely :: !Int
  , prState          :: !NodeState
  , prGateRole       :: !Text
  , prWorkerPid      :: !(Maybe Int)
  , prAttempt        :: !Int
  , prVersion        :: !Int
  , prSupersededBy   :: !(Maybe Text)
  , prDeps           :: ![Text]
  } deriving stock (Eq, Show)

-- | Open a SQLite connection configured with busy timeout and foreign keys.
withStoreDb :: FilePath -> (SQLite.Database -> IO a) -> IO a
withStoreDb dbPath action = do
  createDirectoryIfMissing True (takeDirectory dbPath)
  bracket (SQLite.open (T.pack dbPath)) SQLite.close $ \db -> do
    SQLite.exec db "PRAGMA busy_timeout=10000;"
    SQLite.exec db "PRAGMA foreign_keys=ON;"
    action db

-- | Initialize the 3-tier blackboard schema.
initDaemonStore :: FilePath -> IO ()
initDaemonStore dbPath = withStoreDb dbPath $ \db -> do
  SQLite.exec db "PRAGMA journal_mode=WAL;"
  SQLite.exec db "PRAGMA synchronous=NORMAL;"
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS campaigns (\
    \  campaign_id TEXT PRIMARY KEY,\
    \  title TEXT NOT NULL,\
    \  priority INT NOT NULL DEFAULT 0,\
    \  state TEXT NOT NULL DEFAULT 'pending',\
    \  version INT NOT NULL DEFAULT 1,\
    \  created_at TEXT DEFAULT CURRENT_TIMESTAMP,\
    \  updated_at TEXT DEFAULT CURRENT_TIMESTAMP\
    \);"
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS arcs (\
    \  arc_id TEXT PRIMARY KEY,\
    \  campaign_id TEXT REFERENCES campaigns(campaign_id),\
    \  title TEXT NOT NULL,\
    \  priority INT NOT NULL DEFAULT 0,\
    \  state TEXT NOT NULL DEFAULT 'pending',\
    \  depends_on_json TEXT NOT NULL DEFAULT '[]',\
    \  version INT NOT NULL DEFAULT 1\
    \);"
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS packets (\
    \  packet_id TEXT PRIMARY KEY,\
    \  arc_id TEXT REFERENCES arcs(arc_id),\
    \  campaign_id TEXT REFERENCES campaigns(campaign_id),\
    \  repo_dir TEXT NOT NULL,\
    \  packet_path TEXT NOT NULL,\
    \  spec_json TEXT NOT NULL DEFAULT '{}',\
    \  priority INT NOT NULL DEFAULT 0,\
    \  pert_most_likely INT NOT NULL DEFAULT 1,\
    \  state TEXT NOT NULL DEFAULT 'pending',\
    \  gate_role TEXT NOT NULL DEFAULT 'ImplUnderFrozenGate',\
    \  worker_pid INT,\
    \  attempt INT NOT NULL DEFAULT 0,\
    \  version INT NOT NULL DEFAULT 1,\
    \  superseded_by TEXT\
    \);"
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS packet_deps (\
    \  packet_id TEXT NOT NULL REFERENCES packets(packet_id) ON DELETE CASCADE,\
    \  dep_id TEXT NOT NULL,\
    \  PRIMARY KEY(packet_id, dep_id)\
    \);"
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS audit_log (\
    \  id INTEGER PRIMARY KEY AUTOINCREMENT,\
    \  entity_kind TEXT NOT NULL,\
    \  entity_id TEXT NOT NULL,\
    \  action TEXT NOT NULL,\
    \  detail TEXT NOT NULL,\
    \  created_at DATETIME DEFAULT CURRENT_TIMESTAMP\
    \);"
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS provider_leases (\
    \  provider TEXT PRIMARY KEY,\
    \  remaining_req INT NOT NULL DEFAULT 0,\
    \  reset_epoch INT NOT NULL DEFAULT 0,\
    \  backoff_until_epoch INT NOT NULL DEFAULT 0,\
    \  updated_at TEXT DEFAULT CURRENT_TIMESTAMP\
    \);"
  SQLite.exec db
    "INSERT OR IGNORE INTO campaigns (campaign_id, title, priority, state, version) \
    \VALUES ('CAMPAIGN-DEFAULT', 'Default Campaign', 0, 'pending', 1);"
  SQLite.exec db
    "INSERT OR IGNORE INTO arcs (arc_id, campaign_id, title, priority, state, depends_on_json, version) \
    \VALUES ('ARC-DEFAULT', 'CAMPAIGN-DEFAULT', 'Default Arc', 0, 'pending', '[]', 1);"

-- | Submit a campaign and its constituent arcs transactionally.
submitCampaignMatrix :: FilePath -> CampaignRecord -> [ArcRecord] -> IO (Either Text ())
submitCampaignMatrix dbPath camp arcs = withStoreDb dbPath $ \db -> do
  SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
  stmtC <- SQLite.prepare db
    "INSERT OR REPLACE INTO campaigns (campaign_id, title, priority, state, version) VALUES (?, ?, ?, ?, ?);"
  SQLite.bind stmtC
    [ SQLite.SQLText (crCampaignId camp)
    , SQLite.SQLText (crTitle camp)
    , SQLite.SQLInteger (fromIntegral (crPriority camp))
    , SQLite.SQLText (nodeStateToText (crState camp))
    , SQLite.SQLInteger (fromIntegral (crVersion camp))
    ]
  _ <- SQLite.step stmtC
  SQLite.finalize stmtC

  stmtA <- SQLite.prepare db
    "INSERT OR REPLACE INTO arcs (arc_id, campaign_id, title, priority, state, depends_on_json, version) VALUES (?, ?, ?, ?, ?, ?, ?);"
  forM_ arcs $ \arc -> do
    SQLite.reset stmtA
    let depsJson = TE.decodeUtf8 (BSL.toStrict (encode (arDependsOn arc)))
    SQLite.bind stmtA
      [ SQLite.SQLText (arArcId arc)
      , SQLite.SQLText (arCampaignId arc)
      , SQLite.SQLText (arTitle arc)
      , SQLite.SQLInteger (fromIntegral (arPriority arc))
      , SQLite.SQLText (nodeStateToText (arState arc))
      , SQLite.SQLText depsJson
      , SQLite.SQLInteger (fromIntegral (arVersion arc))
      ]
    void (SQLite.step stmtA)
  SQLite.finalize stmtA

  logAudit db "campaign" (crCampaignId camp) "submitCampaignMatrix" ("Registered " <> T.pack (show (length arcs)) <> " arcs")
  SQLite.exec db "COMMIT;"
  pure (Right ())

-- | Register a task packet and its dependency edges.
submitPacket :: FilePath -> PacketRecord -> IO (Either Text ())
submitPacket dbPath pkt = withStoreDb dbPath $ \db -> do
  SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
  stmtC <- SQLite.prepare db
    "INSERT OR IGNORE INTO campaigns (campaign_id, title, priority, state, version) VALUES (?, ?, 0, 'pending', 1);"
  SQLite.bind stmtC
    [ SQLite.SQLText (prCampaignId pkt)
    , SQLite.SQLText ("Auto Campaign " <> prCampaignId pkt)
    ]
  _ <- SQLite.step stmtC
  SQLite.finalize stmtC

  stmtA <- SQLite.prepare db
    "INSERT OR IGNORE INTO arcs (arc_id, campaign_id, title, priority, state, depends_on_json, version) VALUES (?, ?, ?, 0, 'pending', '[]', 1);"
  SQLite.bind stmtA
    [ SQLite.SQLText (prArcId pkt)
    , SQLite.SQLText (prCampaignId pkt)
    , SQLite.SQLText ("Auto Arc " <> prArcId pkt)
    ]
  _ <- SQLite.step stmtA
  SQLite.finalize stmtA

  stmtP <- SQLite.prepare db
    "INSERT OR REPLACE INTO packets (packet_id, arc_id, campaign_id, repo_dir, packet_path, spec_json, priority, pert_most_likely, state, gate_role, worker_pid, attempt, version, superseded_by) \
    \VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
  SQLite.bind stmtP
    [ SQLite.SQLText (prPacketId pkt)
    , SQLite.SQLText (prArcId pkt)
    , SQLite.SQLText (prCampaignId pkt)
    , SQLite.SQLText (prRepoDir pkt)
    , SQLite.SQLText (T.pack (prPacketPath pkt))
    , SQLite.SQLText (prSpecJson pkt)
    , SQLite.SQLInteger (fromIntegral (prPriority pkt))
    , SQLite.SQLInteger (fromIntegral (prPertMostLikely pkt))
    , SQLite.SQLText (nodeStateToText (prState pkt))
    , SQLite.SQLText (prGateRole pkt)
    , maybe SQLite.SQLNull (SQLite.SQLInteger . fromIntegral) (prWorkerPid pkt)
    , SQLite.SQLInteger (fromIntegral (prAttempt pkt))
    , SQLite.SQLInteger (fromIntegral (prVersion pkt))
    , maybe SQLite.SQLNull SQLite.SQLText (prSupersededBy pkt)
    ]
  _ <- SQLite.step stmtP
  SQLite.finalize stmtP

  stmtDel <- SQLite.prepare db "DELETE FROM packet_deps WHERE packet_id = ?;"
  SQLite.bind stmtDel [SQLite.SQLText (prPacketId pkt)]
  _ <- SQLite.step stmtDel
  SQLite.finalize stmtDel

  stmtDep <- SQLite.prepare db "INSERT OR REPLACE INTO packet_deps (packet_id, dep_id) VALUES (?, ?);"
  forM_ (prDeps pkt) $ \dep -> do
    SQLite.reset stmtDep
    SQLite.bind stmtDep [SQLite.SQLText (prPacketId pkt), SQLite.SQLText dep]
    void (SQLite.step stmtDep)
  SQLite.finalize stmtDep

  logAudit db "packet" (prPacketId pkt) "submitPacket" ("Submitted packet with " <> T.pack (show (length (prDeps pkt))) <> " dependencies")
  SQLite.exec db "COMMIT;"
  pure (Right ())

-- | Edit a pending packet in place with optimistic locking and cycle validation.
-- Fails closed with Left "ERR_IMMUTABLE_RUNNING" if the packet is currently StateRunning.
-- Fails closed with Left "ERR_VERSION_MISMATCH" if expected version does not match.
editPendingPacket :: FilePath -> Text -> Int -> (PacketRecord -> PacketRecord) -> IO (Either Text PacketRecord)
editPendingPacket dbPath pId expectedVersion modifyFn = withStoreDb dbPath $ \db -> do
  SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
  mCurrent <- fetchPacketRaw db pId
  case mCurrent of
    Nothing -> do
      SQLite.exec db "ROLLBACK;"
      pure (Left "ERR_NOT_FOUND")
    Just current
      | prState current == StateRunning -> do
          SQLite.exec db "ROLLBACK;"
          pure (Left "ERR_IMMUTABLE_RUNNING")
      | prVersion current /= expectedVersion -> do
          SQLite.exec db "ROLLBACK;"
          pure (Left ("ERR_VERSION_MISMATCH: expected " <> T.pack (show expectedVersion) <> ", got " <> T.pack (show (prVersion current))))
      | otherwise -> do
          let modified = modifyFn current
              newVersion = prVersion current + 1
              finalRecord = modified { prVersion = newVersion }

          -- Build in-memory graph snapshot to validate that no cycle is introduced
          allPackets <- fetchAllPacketsRaw db
          let nodeMap0 = Map.fromList
                [ (prPacketId p, PacketNode (prPacketId p) (prRepoDir p) (prPacketPath p) (prDeps p) (case prState p of { StatePending -> StatusPending; StateCompleted -> StatusCompleted; _ -> StatusPending }) "")
                | p <- allPackets
                ]
              updatedNode = PacketNode pId (prRepoDir finalRecord) (prPacketPath finalRecord) (prDeps finalRecord) StatusPending ""
              nodeMap = Map.insert pId updatedNode nodeMap0
              cycles = detectCycles (WorkDagState nodeMap)

          if not (null cycles)
            then do
              SQLite.exec db "ROLLBACK;"
              pure (Left ("ERR_CYCLE: introduced cycle: " <> T.pack (show cycles)))
            else do
              stmtU <- SQLite.prepare db
                "UPDATE packets SET repo_dir = ?, packet_path = ?, spec_json = ?, priority = ?, pert_most_likely = ?, state = ?, gate_role = ?, worker_pid = ?, attempt = ?, version = ?, superseded_by = ? WHERE packet_id = ?;"
              SQLite.bind stmtU
                [ SQLite.SQLText (prRepoDir finalRecord)
                , SQLite.SQLText (T.pack (prPacketPath finalRecord))
                , SQLite.SQLText (prSpecJson finalRecord)
                , SQLite.SQLInteger (fromIntegral (prPriority finalRecord))
                , SQLite.SQLInteger (fromIntegral (prPertMostLikely finalRecord))
                , SQLite.SQLText (nodeStateToText (prState finalRecord))
                , SQLite.SQLText (prGateRole finalRecord)
                , maybe SQLite.SQLNull (SQLite.SQLInteger . fromIntegral) (prWorkerPid finalRecord)
                , SQLite.SQLInteger (fromIntegral (prAttempt finalRecord))
                , SQLite.SQLInteger (fromIntegral newVersion)
                , maybe SQLite.SQLNull SQLite.SQLText (prSupersededBy finalRecord)
                , SQLite.SQLText pId
                ]
              _ <- SQLite.step stmtU
              SQLite.finalize stmtU

              stmtDel <- SQLite.prepare db "DELETE FROM packet_deps WHERE packet_id = ?;"
              SQLite.bind stmtDel [SQLite.SQLText pId]
              _ <- SQLite.step stmtDel
              SQLite.finalize stmtDel

              stmtDep <- SQLite.prepare db "INSERT OR REPLACE INTO packet_deps (packet_id, dep_id) VALUES (?, ?);"
              forM_ (prDeps finalRecord) $ \dep -> do
                SQLite.reset stmtDep
                SQLite.bind stmtDep [SQLite.SQLText pId, SQLite.SQLText dep]
                void (SQLite.step stmtDep)
              SQLite.finalize stmtDep

              logAudit db "packet" pId "editPendingPacket" ("Updated version to " <> T.pack (show newVersion))
              SQLite.exec db "COMMIT;"
              pure (Right finalRecord)

-- | Cancel a packet or supersede it with a replacement packet row.
-- Returns Just workerPid if the packet was running so the caller can send PGID signals.
cancelOrSupersedePacket :: FilePath -> Text -> Maybe PacketRecord -> IO (Either Text (Maybe Int))
cancelOrSupersedePacket dbPath pId mReplacement = withStoreDb dbPath $ \db -> do
  SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
  mCurrent <- fetchPacketRaw db pId
  case mCurrent of
    Nothing -> do
      SQLite.exec db "ROLLBACK;"
      pure (Left "ERR_NOT_FOUND")
    Just current -> do
      let pid = prWorkerPid current
      case mReplacement of
        Just replacement -> do
          stmtU <- SQLite.prepare db "UPDATE packets SET state = 'superseded', superseded_by = ? WHERE packet_id = ?;"
          SQLite.bind stmtU [SQLite.SQLText (prPacketId replacement), SQLite.SQLText pId]
          _ <- SQLite.step stmtU
          SQLite.finalize stmtU

          stmtIns <- SQLite.prepare db
            "INSERT OR REPLACE INTO packets (packet_id, arc_id, campaign_id, repo_dir, packet_path, spec_json, priority, pert_most_likely, state, gate_role, worker_pid, attempt, version, superseded_by) \
            \VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
          SQLite.bind stmtIns
            [ SQLite.SQLText (prPacketId replacement)
            , SQLite.SQLText (prArcId replacement)
            , SQLite.SQLText (prCampaignId replacement)
            , SQLite.SQLText (prRepoDir replacement)
            , SQLite.SQLText (T.pack (prPacketPath replacement))
            , SQLite.SQLText (prSpecJson replacement)
            , SQLite.SQLInteger (fromIntegral (prPriority replacement))
            , SQLite.SQLInteger (fromIntegral (prPertMostLikely replacement))
            , SQLite.SQLText (nodeStateToText (prState replacement))
            , SQLite.SQLText (prGateRole replacement)
            , maybe SQLite.SQLNull (SQLite.SQLInteger . fromIntegral) (prWorkerPid replacement)
            , SQLite.SQLInteger (fromIntegral (prAttempt replacement))
            , SQLite.SQLInteger (fromIntegral (prVersion replacement))
            , maybe SQLite.SQLNull SQLite.SQLText (prSupersededBy replacement)
            ]
          _ <- SQLite.step stmtIns
          SQLite.finalize stmtIns

          stmtDep <- SQLite.prepare db "INSERT OR REPLACE INTO packet_deps (packet_id, dep_id) VALUES (?, ?);"
          forM_ (prDeps replacement) $ \dep -> do
            SQLite.reset stmtDep
            SQLite.bind stmtDep [SQLite.SQLText (prPacketId replacement), SQLite.SQLText dep]
            void (SQLite.step stmtDep)
          SQLite.finalize stmtDep

          logAudit db "packet" pId "supersedePacket" ("Superseded by " <> prPacketId replacement)
        Nothing -> do
          stmtU <- SQLite.prepare db "UPDATE packets SET state = 'canceled' WHERE packet_id = ?;"
          SQLite.bind stmtU [SQLite.SQLText pId]
          _ <- SQLite.step stmtU
          SQLite.finalize stmtU
          logAudit db "packet" pId "cancelPacket" "Marked state as canceled"

      SQLite.exec db "COMMIT;"
      pure (Right pid)

-- | Adjust priority of a campaign, arc, or packet node and audit the change.
reprioritizeNode :: FilePath -> Text -> Text -> Int -> IO (Either Text ())
reprioritizeNode dbPath entityKind entityId newPrio = withStoreDb dbPath $ \db -> do
  let table = case entityKind of
        "campaign" -> "campaigns"
        "arc"      -> "arcs"
        _          -> "packets"
      idCol = case entityKind of
        "campaign" -> "campaign_id"
        "arc"      -> "arc_id"
        _          -> "packet_id"
      sql = "UPDATE " <> table <> " SET priority = ? WHERE " <> idCol <> " = ?;"
  stmt <- SQLite.prepare db sql
  SQLite.bind stmt [SQLite.SQLInteger (fromIntegral newPrio), SQLite.SQLText entityId]
  _ <- SQLite.step stmt
  SQLite.finalize stmt
  logAudit db entityKind entityId "reprioritizeNode" ("New priority: " <> T.pack (show newPrio))
  pure (Right ())

-- | Pause or unpause a campaign, arc, or packet node.
pauseNode :: FilePath -> Text -> Text -> Bool -> IO (Either Text ())
pauseNode dbPath entityKind entityId shouldPause = withStoreDb dbPath $ \db -> do
  let targetState = if shouldPause then "paused" else "pending"
      table = case entityKind of
        "campaign" -> "campaigns"
        "arc"      -> "arcs"
        _          -> "packets"
      idCol = case entityKind of
        "campaign" -> "campaign_id"
        "arc"      -> "arc_id"
        _          -> "packet_id"
      sql = "UPDATE " <> table <> " SET state = ? WHERE " <> idCol <> " = ?;"
  stmt <- SQLite.prepare db sql
  SQLite.bind stmt [SQLite.SQLText targetState, SQLite.SQLText entityId]
  _ <- SQLite.step stmt
  SQLite.finalize stmt
  logAudit db entityKind entityId "pauseNode" ("Set state to " <> targetState)
  pure (Right ())

-- | Returns pending packets whose campaign and arc are active (not paused/draining/canceled/superseded),
-- whose arc-level dependencies have no incomplete packets,
-- and whose dependency packets are all completed, ordered ascending by:
-- (campaignPriority, arcPriority, packetPriority, pertMostLikely, packetId) matching Schema V3 (P0 highest).
nextReadyPackets :: FilePath -> IO [PacketRecord]
nextReadyPackets dbPath = withStoreDb dbPath $ \db -> do
  allPackets <- fetchAllPacketsRaw db
  campMap <- fetchAllCampaignsRaw db
  arcMap  <- fetchAllArcsRaw db

  let packetStateMap = Map.fromList [(prPacketId p, prState p) | p <- allPackets]
      arcPacketsMap = Map.fromListWith (++) [(prArcId p, [p]) | p <- allPackets]

      isCampaignActive cId = case Map.lookup cId campMap of
        Just c  -> crState c `notElem` [StatePaused, StateDraining, StateCanceled, StateSuperseded]
        Nothing -> True

      isArcActive aId = case Map.lookup aId arcMap of
        Just a  -> arState a `notElem` [StatePaused, StateDraining, StateCanceled, StateSuperseded]
        Nothing -> True

      isArcDepSatisfied depArcId =
        let pktsInDepArc = Map.findWithDefault [] depArcId arcPacketsMap
        in all (\p -> prState p == StateCompleted) pktsInDepArc

      areArcDepsSatisfied aId = case Map.lookup aId arcMap of
        Just a  -> all isArcDepSatisfied (arDependsOn a)
        Nothing -> True

      areDepsCompleted deps = all (\d -> Map.lookup d packetStateMap == Just StateCompleted) deps

      isReady p =
        prState p == StatePending
          && isCampaignActive (prCampaignId p)
          && isArcActive (prArcId p)
          && areArcDepsSatisfied (prArcId p)
          && areDepsCompleted (prDeps p)

      readyCandidates = filter isReady allPackets

      keyFor p =
        let cPrio = maybe 0 crPriority (Map.lookup (prCampaignId p) campMap)
            aPrio = maybe 0 arPriority (Map.lookup (prArcId p) arcMap)
        in (cPrio, aPrio, prPriority p, prPertMostLikely p, prPacketId p)

  pure (sortOn keyFor readyCandidates)

-- | Fetch all task packet records from the store.
listAllPackets :: FilePath -> IO [PacketRecord]
listAllPackets dbPath = withStoreDb dbPath fetchAllPacketsRaw

-- | Set or clear the worker OS PID for a packet.
setPacketPid :: FilePath -> Text -> Maybe Int -> IO ()
setPacketPid dbPath pId mPid = withStoreDb dbPath $ \db -> do
  stmt <- SQLite.prepare db "UPDATE packets SET worker_pid = ? WHERE packet_id = ?;"
  case mPid of
    Just pid -> SQLite.bind stmt [SQLite.SQLInteger (fromIntegral pid), SQLite.SQLText pId]
    Nothing  -> SQLite.bind stmt [SQLite.SQLNull, SQLite.SQLText pId]
  _ <- SQLite.step stmt
  SQLite.finalize stmt
  logAudit db "packet" pId "setPacketPid" ("PID: " <> T.pack (show mPid))

-- | Fetch single packet by ID.
getPacket :: FilePath -> Text -> IO (Maybe PacketRecord)
getPacket dbPath pId = withStoreDb dbPath $ \db -> fetchPacketRaw db pId

-- | Direct state update helper for execution cycle transitions.
setPacketState :: FilePath -> Text -> NodeState -> IO ()
setPacketState dbPath pId newState = withStoreDb dbPath $ \db -> do
  stmt <- SQLite.prepare db "UPDATE packets SET state = ? WHERE packet_id = ?;"
  SQLite.bind stmt [SQLite.SQLText (nodeStateToText newState), SQLite.SQLText pId]
  _ <- SQLite.step stmt
  SQLite.finalize stmt
  logAudit db "packet" pId "setPacketState" ("New state: " <> nodeStateToText newState)

-- | List audit log entries for diagnostic review.
listAuditLog :: FilePath -> IO [(Int64, Text, Text, Text, Text, Text)]
listAuditLog dbPath = withStoreDb dbPath $ \db -> do
  stmt <- SQLite.prepare db "SELECT id, entity_kind, entity_id, action, detail, created_at FROM audit_log ORDER BY id ASC;"
  go stmt []
  where
    go stmt acc = SQLite.step stmt >>= \case
      SQLite.Row -> do
        i   <- SQLite.column stmt 0 >>= extractInt64
        k   <- SQLite.column stmt 1 >>= extractText
        eid <- SQLite.column stmt 2 >>= extractText
        act <- SQLite.column stmt 3 >>= extractText
        det <- SQLite.column stmt 4 >>= extractText
        ts  <- SQLite.column stmt 5 >>= extractText
        go stmt ((i, k, eid, act, det, ts) : acc)
      SQLite.Done -> do
        SQLite.finalize stmt
        pure (reverse acc)

--------------------------------------------------------------------------------
-- Internal SQLite helpers
--------------------------------------------------------------------------------

logAudit :: SQLite.Database -> Text -> Text -> Text -> Text -> IO ()
logAudit db kind eid action detail = do
  stmt <- SQLite.prepare db
    "INSERT INTO audit_log (entity_kind, entity_id, action, detail) VALUES (?, ?, ?, ?);"
  SQLite.bind stmt
    [ SQLite.SQLText kind
    , SQLite.SQLText eid
    , SQLite.SQLText action
    , SQLite.SQLText detail
    ]
  _ <- SQLite.step stmt
  SQLite.finalize stmt

fetchPacketRaw :: SQLite.Database -> Text -> IO (Maybe PacketRecord)
fetchPacketRaw db pId = do
  stmt <- SQLite.prepare db
    "SELECT packet_id, arc_id, campaign_id, repo_dir, packet_path, spec_json, priority, pert_most_likely, state, gate_role, worker_pid, attempt, version, superseded_by \
    \FROM packets WHERE packet_id = ?;"
  SQLite.bind stmt [SQLite.SQLText pId]
  res <- SQLite.step stmt >>= \case
    SQLite.Row -> do
      pid   <- SQLite.column stmt 0 >>= extractText
      aid   <- SQLite.column stmt 1 >>= extractText
      cid   <- SQLite.column stmt 2 >>= extractText
      rdir  <- SQLite.column stmt 3 >>= extractText
      ppath <- SQLite.column stmt 4 >>= extractText
      sjson <- SQLite.column stmt 5 >>= extractText
      prio  <- SQLite.column stmt 6 >>= extractInt
      pert  <- SQLite.column stmt 7 >>= extractInt
      stTxt <- SQLite.column stmt 8 >>= extractText
      role  <- SQLite.column stmt 9 >>= extractText
      wpid  <- SQLite.column stmt 10 >>= extractMaybeInt
      att   <- SQLite.column stmt 11 >>= extractInt
      ver   <- SQLite.column stmt 12 >>= extractInt
      sup   <- SQLite.column stmt 13 >>= extractMaybeText
      pure (Just (pid, aid, cid, rdir, T.unpack ppath, sjson, prio, pert, textToNodeState stTxt, role, wpid, att, ver, sup))
    SQLite.Done -> pure Nothing
  SQLite.finalize stmt

  case res of
    Nothing -> pure Nothing
    Just (pid, aid, cid, rdir, ppath, sjson, prio, pert, st, role, wpid, att, ver, sup) -> do
      deps <- fetchPacketDeps db pId
      pure $ Just PacketRecord
        { prPacketId       = pid
        , prArcId          = aid
        , prCampaignId     = cid
        , prRepoDir        = rdir
        , prPacketPath     = ppath
        , prSpecJson       = sjson
        , prPriority       = prio
        , prPertMostLikely = pert
        , prState          = st
        , prGateRole       = role
        , prWorkerPid      = wpid
        , prAttempt        = att
        , prVersion        = ver
        , prSupersededBy   = sup
        , prDeps           = deps
        }

fetchAllPacketsRaw :: SQLite.Database -> IO [PacketRecord]
fetchAllPacketsRaw db = do
  stmt <- SQLite.prepare db
    "SELECT packet_id, arc_id, campaign_id, repo_dir, packet_path, spec_json, priority, pert_most_likely, state, gate_role, worker_pid, attempt, version, superseded_by \
    \FROM packets;"
  rawRows <- fetchRows stmt []
  SQLite.finalize stmt
  mapM hydrate rawRows
  where
    fetchRows stmt acc = SQLite.step stmt >>= \case
      SQLite.Row -> do
        pid   <- SQLite.column stmt 0 >>= extractText
        aid   <- SQLite.column stmt 1 >>= extractText
        cid   <- SQLite.column stmt 2 >>= extractText
        rdir  <- SQLite.column stmt 3 >>= extractText
        ppath <- SQLite.column stmt 4 >>= extractText
        sjson <- SQLite.column stmt 5 >>= extractText
        prio  <- SQLite.column stmt 6 >>= extractInt
        pert  <- SQLite.column stmt 7 >>= extractInt
        stTxt <- SQLite.column stmt 8 >>= extractText
        role  <- SQLite.column stmt 9 >>= extractText
        wpid  <- SQLite.column stmt 10 >>= extractMaybeInt
        att   <- SQLite.column stmt 11 >>= extractInt
        ver   <- SQLite.column stmt 12 >>= extractInt
        sup   <- SQLite.column stmt 13 >>= extractMaybeText
        fetchRows stmt ((pid, aid, cid, rdir, T.unpack ppath, sjson, prio, pert, textToNodeState stTxt, role, wpid, att, ver, sup) : acc)
      SQLite.Done -> pure (reverse acc)

    hydrate (pid, aid, cid, rdir, ppath, sjson, prio, pert, st, role, wpid, att, ver, sup) = do
      deps <- fetchPacketDeps db pid
      pure PacketRecord
        { prPacketId       = pid
        , prArcId          = aid
        , prCampaignId     = cid
        , prRepoDir        = rdir
        , prPacketPath     = ppath
        , prSpecJson       = sjson
        , prPriority       = prio
        , prPertMostLikely = pert
        , prState          = st
        , prGateRole       = role
        , prWorkerPid      = wpid
        , prAttempt        = att
        , prVersion        = ver
        , prSupersededBy   = sup
        , prDeps           = deps
        }

fetchPacketDeps :: SQLite.Database -> Text -> IO [Text]
fetchPacketDeps db pId = do
  stmt <- SQLite.prepare db "SELECT dep_id FROM packet_deps WHERE packet_id = ?;"
  SQLite.bind stmt [SQLite.SQLText pId]
  go stmt []
  where
    go stmt acc = SQLite.step stmt >>= \case
      SQLite.Row -> do
        d <- SQLite.column stmt 0 >>= extractText
        go stmt (d : acc)
      SQLite.Done -> do
        SQLite.finalize stmt
        pure (reverse acc)

fetchAllCampaignsRaw :: SQLite.Database -> IO (Map Text CampaignRecord)
fetchAllCampaignsRaw db = do
  stmt <- SQLite.prepare db "SELECT campaign_id, title, priority, state, version, created_at, updated_at FROM campaigns;"
  rows <- go stmt []
  SQLite.finalize stmt
  pure (Map.fromList [(crCampaignId c, c) | c <- rows])
  where
    go stmt acc = SQLite.step stmt >>= \case
      SQLite.Row -> do
        cid  <- SQLite.column stmt 0 >>= extractText
        tit  <- SQLite.column stmt 1 >>= extractText
        prio <- SQLite.column stmt 2 >>= extractInt
        st   <- SQLite.column stmt 3 >>= extractText
        ver  <- SQLite.column stmt 4 >>= extractInt
        ca   <- SQLite.column stmt 5 >>= extractText
        ua   <- SQLite.column stmt 6 >>= extractText
        let c = CampaignRecord cid tit prio (textToNodeState st) ver ca ua
        go stmt (c : acc)
      SQLite.Done -> pure acc

fetchAllArcsRaw :: SQLite.Database -> IO (Map Text ArcRecord)
fetchAllArcsRaw db = do
  stmt <- SQLite.prepare db "SELECT arc_id, campaign_id, title, priority, state, depends_on_json, version FROM arcs;"
  rows <- go stmt []
  SQLite.finalize stmt
  pure (Map.fromList [(arArcId a, a) | a <- rows])
  where
    go stmt acc = SQLite.step stmt >>= \case
      SQLite.Row -> do
        aid   <- SQLite.column stmt 0 >>= extractText
        cid   <- SQLite.column stmt 1 >>= extractText
        tit   <- SQLite.column stmt 2 >>= extractText
        prio  <- SQLite.column stmt 3 >>= extractInt
        st    <- SQLite.column stmt 4 >>= extractText
        djson <- SQLite.column stmt 5 >>= extractText
        ver   <- SQLite.column stmt 6 >>= extractInt
        let deps = case eitherDecodeStrict' (TE.encodeUtf8 djson) of
              Right ds -> ds
              Left _   -> []
            a = ArcRecord aid cid tit prio (textToNodeState st) deps ver
        go stmt (a : acc)
      SQLite.Done -> pure acc

extractText :: SQLite.SQLData -> IO Text
extractText = \case
  SQLite.SQLText t -> pure t
  _                -> pure ""

extractMaybeText :: SQLite.SQLData -> IO (Maybe Text)
extractMaybeText = \case
  SQLite.SQLText t -> pure (Just t)
  _                -> pure Nothing

extractInt :: SQLite.SQLData -> IO Int
extractInt = \case
  SQLite.SQLInteger n -> pure (fromIntegral n)
  _                   -> pure 0

extractInt64 :: SQLite.SQLData -> IO Int64
extractInt64 = \case
  SQLite.SQLInteger n -> pure n
  _                   -> pure 0

extractMaybeInt :: SQLite.SQLData -> IO (Maybe Int)
extractMaybeInt = \case
  SQLite.SQLInteger n -> pure (Just (fromIntegral n))
  _                   -> pure Nothing
