{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Yamaarashi.Flow.Ledger
-- Description : Typed SQLite event store and pure Kanban projection
--
-- Manages task lifecycle event persistence without external sqlite3 CLI
-- subprocess calls, and computes pure Kanban board state projections
-- per AGENTIC_TASK_MANAGEMENT_DESIGN.md and TP-ATM-0.6.
--
-- === Intellectual Lineage & Attribution
-- * Hashigakari / Keiki (Nadeem Bitar) — event-sourcing transducers
-- * Build Systems à la Carte (Andrey Mokhov) — scheduler state projections
-- See @NOTICE.md@ at the repository root.
module Yamaarashi.Flow.Ledger
  ( -- * Database Lifecycle
    initTaskLedger
  , logTaskEvent
  , readTaskEvents
  , readAllTaskEvents
  , readTaskEventsWithTime
  , readAllTaskIds
  , withTaskDatabase
  , vacuumTaskLedger

    -- * Pure Kanban Projection
  , KanbanColumn (..)
  , KanbanCard (..)
  , KanbanBoard (..)
  , projectKanban
  , renderKanbanAscii

    -- * Executor Telemetry & Anti-Bypass Guard
  , ExecutionOrigin (..)
  , originToText
  , originFromText
  , TelemetryOutcome (..)
  , outcomeToText
  , outcomeFromText
  , ExecutorTelemetryRow (..)
  , OriginBreakdown (..)
  , TelemetryStats (..)
  , ArcTelemetrySummary (..)
  , TelemetrySummary (..)
  , recordExecutorTelemetry
  , readExecutorTelemetry
  , aggregateTelemetry
  , renderTelemetryText
  , renderTelemetryJson
  , StaticBypassDecision (..)
  , decideStaticBypass
  , formatCommitTrailers
  ) where

import Control.Exception (bracket)
import Data.Aeson (ToJSON (..), object, (.=))
import qualified Data.Aeson as Aeson
import qualified Data.ByteString.Lazy as BSL
import Data.Int (Int64)
import Data.List (sortBy)
import qualified Data.Map.Strict as Map
import Data.Maybe (mapMaybe)
import Data.Ord (Down (..), comparing)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Database.SQLite3 as SQLite

-- | Columns of the agentic Kanban board.
data KanbanColumn
  = ColBacklog
  | ColReady
  | ColInProgress
  | ColVerifying
  | ColDone
  | ColFailed
  deriving stock (Eq, Ord, Show)

-- | State of a single task packet on the board.
data KanbanCard = KanbanCard
  { kcTaskId    :: !Text
  , kcColumn    :: !KanbanColumn
  , kcAttempts  :: !Int
  , kcLastEvent :: !Text
  } deriving stock (Eq, Show)

-- | The projected Kanban board state.
newtype KanbanBoard = KanbanBoard
  { kbCards :: Map.Map Text KanbanCard
  } deriving stock (Eq, Show)

-- | Execute an action with an opened SQLite database connection configured
-- with a 10s busy timeout so concurrent watchdogs never fail with SQLITE_BUSY.
withTaskDatabase :: FilePath -> (SQLite.Database -> IO a) -> IO a
withTaskDatabase dbPath action =
  bracket (SQLite.open (T.pack dbPath)) SQLite.close $ \db -> do
    SQLite.exec db "PRAGMA busy_timeout=10000;"
    action db

-- | Initialize the task_events and executor_telemetry schemas in SQLite.
initTaskLedger :: FilePath -> IO ()
initTaskLedger dbPath = withTaskDatabase dbPath $ \db -> do
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS task_events (\
    \  id INTEGER PRIMARY KEY AUTOINCREMENT,\
    \  task_id TEXT NOT NULL,\
    \  event_type TEXT NOT NULL,\
    \  payload TEXT NOT NULL,\
    \  created_at DATETIME DEFAULT CURRENT_TIMESTAMP\
    \);"
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS executor_telemetry (\
    \  id INTEGER PRIMARY KEY AUTOINCREMENT,\
    \  packet_id TEXT NOT NULL,\
    \  arc_id TEXT NOT NULL,\
    \  repo_dir TEXT NOT NULL,\
    \  attempt INTEGER NOT NULL,\
    \  requested_executor TEXT NOT NULL,\
    \  actual_executor TEXT NOT NULL,\
    \  provider_model TEXT,\
    \  execution_origin TEXT NOT NULL,\
    \  outcome TEXT NOT NULL,\
    \  fallback_reason TEXT,\
    \  diff_lines_authored INTEGER NOT NULL DEFAULT 0,\
    \  repair_cycles INTEGER NOT NULL DEFAULT 0,\
    \  wall_ms INTEGER NOT NULL DEFAULT 0,\
    \  tokens_in INTEGER,\
    \  tokens_out INTEGER,\
    \  created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP\
    \);"

-- | Append a task event into the SQLite store.
logTaskEvent :: FilePath -> Text -> Text -> Text -> IO ()
logTaskEvent dbPath tId evType payload = withTaskDatabase dbPath $ \db -> do
  stmt <- SQLite.prepare db "INSERT INTO task_events (task_id, event_type, payload) VALUES (?, ?, ?);"
  SQLite.bind stmt
    [ SQLite.SQLText tId
    , SQLite.SQLText evType
    , SQLite.SQLText payload
    ]
  _ <- SQLite.step stmt
  SQLite.finalize stmt

-- | Read all events for a given task from SQLite in order.
readTaskEvents :: FilePath -> Text -> IO [(Int64, Text, Text, Text)]
readTaskEvents dbPath tId = withTaskDatabase dbPath $ \db -> do
  stmt <- SQLite.prepare db "SELECT id, task_id, event_type, payload FROM task_events WHERE task_id = ? ORDER BY id ASC;"
  SQLite.bind stmt [SQLite.SQLText tId]
  rows <- collectRows stmt []
  SQLite.finalize stmt
  pure rows
  where
    collectRows stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Row -> do
          rowId <- SQLite.column stmt 0 >>= \case
            SQLite.SQLInteger n -> pure n
            _                   -> pure 0
          taskId <- SQLite.column stmt 1 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          evType <- SQLite.column stmt 2 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          payload <- SQLite.column stmt 3 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          collectRows stmt ((rowId, taskId, evType, payload) : acc)
        SQLite.Done -> pure (reverse acc)

-- | Read all events across all tasks from SQLite in chronological order.
readAllTaskEvents :: FilePath -> IO [(Int64, Text, Text, Text)]
readAllTaskEvents dbPath = withTaskDatabase dbPath $ \db -> do
  stmt <- SQLite.prepare db "SELECT id, task_id, event_type, payload FROM task_events ORDER BY id ASC;"
  rows <- collectRows stmt []
  SQLite.finalize stmt
  pure rows
  where
    collectRows stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Row -> do
          rowId <- SQLite.column stmt 0 >>= \case
            SQLite.SQLInteger n -> pure n
            _                   -> pure 0
          taskId <- SQLite.column stmt 1 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          evType <- SQLite.column stmt 2 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          payload <- SQLite.column stmt 3 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          collectRows stmt ((rowId, taskId, evType, payload) : acc)
        SQLite.Done -> pure (reverse acc)

-- | Read all events for a given task from SQLite with timestamp.
readTaskEventsWithTime :: FilePath -> Text -> IO [(Int64, Text, Text, Text, Text)]
readTaskEventsWithTime dbPath tId = withTaskDatabase dbPath $ \db -> do
  stmt <- SQLite.prepare db "SELECT id, task_id, event_type, payload, COALESCE(created_at, '') FROM task_events WHERE task_id = ? ORDER BY id ASC;"
  SQLite.bind stmt [SQLite.SQLText tId]
  rows <- collectRows stmt []
  SQLite.finalize stmt
  pure rows
  where
    collectRows stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Row -> do
          rowId <- SQLite.column stmt 0 >>= \case
            SQLite.SQLInteger n -> pure n
            _                   -> pure 0
          taskId <- SQLite.column stmt 1 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          evType <- SQLite.column stmt 2 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          payload <- SQLite.column stmt 3 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          createdAt <- SQLite.column stmt 4 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          collectRows stmt ((rowId, taskId, evType, payload, createdAt) : acc)
        SQLite.Done -> pure (reverse acc)

-- | Read all distinct task IDs recorded in the ledger.
readAllTaskIds :: FilePath -> IO [Text]
readAllTaskIds dbPath = withTaskDatabase dbPath $ \db -> do
  stmt <- SQLite.prepare db "SELECT DISTINCT task_id FROM task_events ORDER BY id ASC;"
  rows <- collectRows stmt []
  SQLite.finalize stmt
  pure rows
  where
    collectRows stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Row -> do
          tId <- SQLite.column stmt 0 >>= \case
            SQLite.SQLText t -> pure t
            _                -> pure ""
          collectRows stmt (tId : acc)
        SQLite.Done -> pure (reverse acc)

-- | Project an event stream into a Kanban board state.
projectKanban :: [(Text, Text, Text)] -> KanbanBoard
projectKanban events = KanbanBoard (foldl stepEvent Map.empty events)
  where
    stepEvent acc (tId, evType, _payload) =
      let prevCard = Map.findWithDefault (KanbanCard tId ColBacklog 0 "") tId acc
          newCard = applyEvent evType prevCard
      in Map.insert tId newCard acc

    applyEvent evType card = case evType of
      "TASK_ENQUEUED"        -> card { kcColumn = ColReady, kcLastEvent = evType }
      "TASK_STARTED"         -> card { kcColumn = ColReady, kcLastEvent = evType }
      "WORKTREE_PROVISIONED" -> card { kcColumn = ColReady, kcLastEvent = evType }
      "STEP_STARTED"         -> card { kcColumn = ColInProgress, kcAttempts = kcAttempts card + 1, kcLastEvent = evType }
      "STEP_EXECUTED"        -> card { kcColumn = ColInProgress, kcLastEvent = evType }
      "VERIFICATION_STARTED" -> card { kcColumn = ColVerifying, kcLastEvent = evType }
      "VERIFICATION_PASSED"  -> card { kcColumn = ColDone, kcLastEvent = evType }
      "COMMIT_CREATED"       -> card { kcColumn = ColDone, kcLastEvent = evType }
      "TASK_COMPLETED"       -> card { kcColumn = ColDone, kcLastEvent = evType }
      "STEP_FAILED"          -> card { kcColumn = ColFailed, kcLastEvent = evType }
      "VERIFICATION_FAILED"  -> card { kcColumn = ColFailed, kcLastEvent = evType }
      _                      -> card { kcLastEvent = evType }

-- | Vacuum the SQLite task ledger database to reclaim unused disk space.
vacuumTaskLedger :: FilePath -> IO ()
vacuumTaskLedger path =
  bracket (SQLite.open (T.pack path)) SQLite.close $ \db -> do
    SQLite.exec db "VACUUM;"

-- | Render a pure Kanban board into human-readable ASCII layout.
renderKanbanAscii :: KanbanBoard -> Text
renderKanbanAscii (KanbanBoard cardMap) =
  let cards = Map.elems cardMap
      byCol col = filter (\c -> kcColumn c == col) cards
      renderCol title col =
        let cs = byCol col
            hdr = "=== " <> title <> " (" <> T.pack (show (length cs)) <> ") ==="
            items = if null cs
                      then ["  (empty)"]
                      else map (\c -> "  * " <> kcTaskId c <> " [attempts: " <> T.pack (show (kcAttempts c)) <> ", last: " <> kcLastEvent c <> "]") cs
        in T.unlines (hdr : items)
  in T.intercalate "\n"
       [ renderCol "BACKLOG" ColBacklog
       , renderCol "READY" ColReady
       , renderCol "IN PROGRESS" ColInProgress
       , renderCol "VERIFYING" ColVerifying
       , renderCol "DONE" ColDone
       , renderCol "FAILED" ColFailed
       ]

-- | Execution origin classification for telemetry and git trailers.
data ExecutionOrigin
  = LiveTier2Agent
  | StaticPatchScript
  | Tier1Fallback
  | Tier1TriageRepair
  deriving stock (Eq, Ord, Show)

originToText :: ExecutionOrigin -> Text
originToText LiveTier2Agent    = "live_tier2_agent"
originToText StaticPatchScript = "static_patch_script"
originToText Tier1Fallback     = "tier1_fallback"
originToText Tier1TriageRepair = "tier1_triage_repair"

originFromText :: Text -> ExecutionOrigin
originFromText "live_tier2_agent"    = LiveTier2Agent
originFromText "static_patch_script" = StaticPatchScript
originFromText "tier1_fallback"      = Tier1Fallback
originFromText "tier1_triage_repair" = Tier1TriageRepair
originFromText _                     = LiveTier2Agent

-- | Helper for pattern-exhaustive origin serialization.
originLabel :: ExecutionOrigin -> Text
originLabel = originToText

-- | Outcome of a single execution attempt.
data TelemetryOutcome
  = OutcomePass
  | OutcomeGateFail
  | OutcomeExecError
  | OutcomeRateLimited
  | OutcomeAborted
  deriving stock (Eq, Ord, Show)

outcomeToText :: TelemetryOutcome -> Text
outcomeToText OutcomePass        = "pass"
outcomeToText OutcomeGateFail    = "gate_fail"
outcomeToText OutcomeExecError   = "exec_error"
outcomeToText OutcomeRateLimited = "rate_limited"
outcomeToText OutcomeAborted     = "aborted"

outcomeFromText :: Text -> TelemetryOutcome
outcomeFromText "pass"         = OutcomePass
outcomeFromText "gate_fail"    = OutcomeGateFail
outcomeFromText "exec_error"   = OutcomeExecError
outcomeFromText "rate_limited" = OutcomeRateLimited
outcomeFromText "aborted"      = OutcomeAborted
outcomeFromText _              = OutcomeExecError

-- | One row in the @executor_telemetry@ table.
data ExecutorTelemetryRow = ExecutorTelemetryRow
  { etPacketId          :: !Text
  , etArcId             :: !Text
  , etRepoDir           :: !Text
  , etAttempt           :: !Int
  , etRequestedExecutor :: !Text
  , etActualExecutor    :: !Text
  , etProviderModel     :: !(Maybe Text)
  , etExecutionOrigin   :: !ExecutionOrigin
  , etOutcome           :: !TelemetryOutcome
  , etFallbackReason    :: !(Maybe Text)
  , etDiffLinesAuthored :: !Int
  , etRepairCycles      :: !Int
  , etWallMs            :: !Int64
  , etTokensIn          :: !(Maybe Int64)
  , etTokensOut         :: !(Maybe Int64)
  } deriving stock (Eq, Show)

data OriginBreakdown = OriginBreakdown
  { obLiveTier2Agent    :: !Int
  , obStaticPatchScript :: !Int
  , obTier1Fallback     :: !Int
  , obTier1TriageRepair :: !Int
  } deriving stock (Eq, Show)

instance ToJSON OriginBreakdown where
  toJSON ob = object
    [ "live_tier2_agent"    .= obLiveTier2Agent ob
    , "static_patch_script" .= obStaticPatchScript ob
    , "tier1_fallback"      .= obTier1Fallback ob
    , "tier1_triage_repair" .= obTier1TriageRepair ob
    ]

data TelemetryStats = TelemetryStats
  { tsTotalAttempts     :: !Int
  , tsPacketsCompleted  :: !Int
  , tsOrigins           :: !OriginBreakdown
  , tsLiveTier2RatePct  :: !Double
  , tsAttemptSharePct   :: !Double
  , tsCompletionRatePct :: !Double
  , tsStaticBypassPct   :: !Double
  , tsDiffLinesAuthored :: !Int
  , tsTotalWallMs       :: !Int64
  , tsMedianWallMs      :: !Int64
  , tsTokensIn          :: !Int64
  , tsTokensOut         :: !Int64
  , tsTopFallbackReasons :: ![(Text, Int)]
  } deriving stock (Eq, Show)

instance ToJSON TelemetryStats where
  toJSON ts = object
    [ "total_attempts"       .= tsTotalAttempts ts
    , "packets_completed"    .= tsPacketsCompleted ts
    , "origins"              .= tsOrigins ts
    , "live_tier2_rate_pct"  .= tsLiveTier2RatePct ts
    , "attempt_share_pct"    .= tsAttemptSharePct ts
    , "completion_rate_pct"  .= tsCompletionRatePct ts
    , "static_bypass_pct"    .= tsStaticBypassPct ts
    , "diff_lines_authored"  .= tsDiffLinesAuthored ts
    , "total_wall_ms"        .= tsTotalWallMs ts
    , "median_wall_ms"       .= tsMedianWallMs ts
    , "tokens_in"            .= tsTokensIn ts
    , "tokens_out"           .= tsTokensOut ts
    , "top_fallback_reasons" .= [ object ["reason" .= r, "count" .= c] | (r, c) <- tsTopFallbackReasons ts ]
    ]

data ArcTelemetrySummary = ArcTelemetrySummary
  { atsArcId :: !Text
  , atsStats :: !TelemetryStats
  } deriving stock (Eq, Show)

instance ToJSON ArcTelemetrySummary where
  toJSON a = object
    [ "arc_id" .= atsArcId a
    , "stats"  .= atsStats a
    ]

data TelemetrySummary = TelemetrySummary
  { tsumOverall :: !TelemetryStats
  , tsumByArc   :: ![ArcTelemetrySummary]
  } deriving stock (Eq, Show)

instance ToJSON TelemetrySummary where
  toJSON s = object
    [ "overall" .= tsumOverall s
    , "by_arc"  .= tsumByArc s
    ]

-- | Insert a single telemetry row into @executor_telemetry@.
recordExecutorTelemetry :: FilePath -> ExecutorTelemetryRow -> IO ()
recordExecutorTelemetry dbPath row = do
  initTaskLedger dbPath
  withTaskDatabase dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "INSERT INTO executor_telemetry \
      \(packet_id, arc_id, repo_dir, attempt, requested_executor, actual_executor, \
      \provider_model, execution_origin, outcome, fallback_reason, \
      \diff_lines_authored, repair_cycles, wall_ms, tokens_in, tokens_out) \
      \VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
    SQLite.bind stmt
      [ SQLite.SQLText (etPacketId row)
      , SQLite.SQLText (etArcId row)
      , SQLite.SQLText (etRepoDir row)
      , SQLite.SQLInteger (fromIntegral (etAttempt row))
      , SQLite.SQLText (etRequestedExecutor row)
      , SQLite.SQLText (etActualExecutor row)
      , maybe SQLite.SQLNull SQLite.SQLText (etProviderModel row)
      , SQLite.SQLText (originLabel (etExecutionOrigin row))
      , SQLite.SQLText (outcomeToText (etOutcome row))
      , maybe SQLite.SQLNull SQLite.SQLText (etFallbackReason row)
      , SQLite.SQLInteger (fromIntegral (etDiffLinesAuthored row))
      , SQLite.SQLInteger (fromIntegral (etRepairCycles row))
      , SQLite.SQLInteger (etWallMs row)
      , maybe SQLite.SQLNull SQLite.SQLInteger (etTokensIn row)
      , maybe SQLite.SQLNull SQLite.SQLInteger (etTokensOut row)
      ]
    _ <- SQLite.step stmt
    SQLite.finalize stmt

-- | Read telemetry rows with optional @since@ (\"24h\", \"7d\", \"30d\", or ISO timestamp), @arc@, and @repo@ filters.
readExecutorTelemetry :: FilePath -> Maybe Text -> Maybe Text -> Maybe Text -> IO [ExecutorTelemetryRow]
readExecutorTelemetry dbPath mSince mArc mRepo = do
  initTaskLedger dbPath
  withTaskDatabase dbPath $ \db -> do
    let (sinceClause, sinceParam) = case mSince of
          Nothing -> ("1=1", [])
          Just s  -> case sinceSqlExpr s of
            Just expr -> ("created_at >= " <> expr, [])
            Nothing   -> ("created_at >= ?", [SQLite.SQLText s])
        (arcClause, arcParam) = case mArc of
          Nothing -> ("1=1", [])
          Just a  -> ("arc_id = ?", [SQLite.SQLText a])
        (repoClause, repoParam) = case mRepo of
          Nothing -> ("1=1", [])
          Just r  -> ("(repo_dir = ? OR repo_dir LIKE ?)", [SQLite.SQLText r, SQLite.SQLText ("%/" <> r)])
        sql = "SELECT packet_id, arc_id, repo_dir, attempt, requested_executor, actual_executor, \
              \provider_model, execution_origin, outcome, fallback_reason, \
              \diff_lines_authored, repair_cycles, wall_ms, tokens_in, tokens_out \
              \FROM executor_telemetry WHERE "
              <> sinceClause <> " AND " <> arcClause <> " AND " <> repoClause <> " ORDER BY id ASC;"
    stmt <- SQLite.prepare db sql
    let params = sinceParam ++ arcParam ++ repoParam
    unless (null params) $ SQLite.bind stmt params
    rows <- collectRows stmt []
    SQLite.finalize stmt
    pure rows
  where
    unless True _  = pure ()
    unless False a = a

    sinceSqlExpr s = case T.strip s of
      "24h" -> Just "datetime('now', '-24 hours')"
      "7d"  -> Just "datetime('now', '-7 days')"
      "30d" -> Just "datetime('now', '-30 days')"
      _     -> Nothing

    colText stmt idx = SQLite.column stmt idx >>= \case
      SQLite.SQLText t -> pure t
      _                -> pure ""

    colMaybeText stmt idx = SQLite.column stmt idx >>= \case
      SQLite.SQLText t -> pure (Just t)
      _                -> pure Nothing

    colInt stmt idx = SQLite.column stmt idx >>= \case
      SQLite.SQLInteger n -> pure (fromIntegral n)
      _                   -> pure 0

    colInt64 stmt idx = SQLite.column stmt idx >>= \case
      SQLite.SQLInteger n -> pure n
      _                   -> pure 0

    colMaybeInt64 stmt idx = SQLite.column stmt idx >>= \case
      SQLite.SQLInteger n -> pure (Just n)
      _                   -> pure Nothing

    collectRows stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Done -> pure (reverse acc)
        SQLite.Row -> do
          r <- ExecutorTelemetryRow
            <$> colText stmt 0
            <*> colText stmt 1
            <*> colText stmt 2
            <*> colInt stmt 3
            <*> colText stmt 4
            <*> colText stmt 5
            <*> colMaybeText stmt 6
            <*> (originFromText <$> colText stmt 7)
            <*> (outcomeFromText <$> colText stmt 8)
            <*> colMaybeText stmt 9
            <*> colInt stmt 10
            <*> colInt stmt 11
            <*> colInt64 stmt 12
            <*> colMaybeInt64 stmt 13
            <*> colMaybeInt64 stmt 14
          collectRows stmt (r : acc)

-- | Aggregate telemetry rows into overall and per-arc summaries.
aggregateTelemetry :: [ExecutorTelemetryRow] -> TelemetrySummary
aggregateTelemetry rows =
  let overall = computeStats rows
      grouped = Map.toAscList $ foldl (\m r -> Map.insertWith (++) (etArcId r) [r] m) Map.empty rows
      byArc   = [ ArcTelemetrySummary arc (computeStats rs) | (arc, rs) <- grouped ]
  in TelemetrySummary overall byArc
  where
    computeStats rs =
      let totalAtt = length rs
          completedSet = Map.fromList [ (etPacketId r, ()) | r <- rs, etOutcome r == OutcomePass ]
          completedCnt = Map.size completedSet
          cntOrigin o = length [ () | r <- rs, etExecutionOrigin r == o ]
          liveCnt = cntOrigin LiveTier2Agent
          statCnt = cntOrigin StaticPatchScript
          t1FbCnt = cntOrigin Tier1Fallback
          t1TrCnt = cntOrigin Tier1TriageRepair
          pct n = if totalAtt == 0 then 0.0 else fromIntegral (n * 100) / fromIntegral totalAtt
          compPct = if totalAtt == 0 || completedCnt == 0
                      then 0.0
                      else fromIntegral (completedCnt * 100) / fromIntegral totalAtt
          diffSum = sum (map etDiffLinesAuthored rs)
          walls   = sortBy compare (map etWallMs rs)
          totalW  = sum walls
          medW    = if null walls then 0 else walls !! (length walls `div` 2)
          tokIn   = sum (mapMaybe etTokensIn rs)
          tokOut  = sum (mapMaybe etTokensOut rs)
          reasons = Map.toList $ foldl (\m r -> case etFallbackReason r of
                                                Just fb -> Map.insertWith (+) fb 1 m
                                                Nothing -> m) Map.empty rs
          topReasons = sortBy (comparing (Down . snd) <> comparing fst) reasons
      in TelemetryStats
           { tsTotalAttempts      = totalAtt
           , tsPacketsCompleted   = completedCnt
           , tsOrigins            = OriginBreakdown liveCnt statCnt t1FbCnt t1TrCnt
           , tsLiveTier2RatePct   = pct liveCnt
           , tsAttemptSharePct    = pct liveCnt
           , tsCompletionRatePct  = compPct
           , tsStaticBypassPct    = pct statCnt
           , tsDiffLinesAuthored  = diffSum
           , tsTotalWallMs        = totalW
           , tsMedianWallMs       = medW
           , tsTokensIn           = tokIn
           , tsTokensOut          = tokOut
           , tsTopFallbackReasons = topReasons
           }

-- | Render telemetry summary in human-readable form.
renderTelemetryText :: TelemetrySummary -> Text
renderTelemetryText (TelemetrySummary overall byArc) =
  T.unlines $
    [ "=== Yamaarashi Executor Telemetry Report ==="
    ] ++ renderStats "OVERALL" overall
      ++ if null byArc
           then ["(no matching telemetry rows recorded yet)"]
           else concatMap (\a -> "" : renderStats ("ARC: " <> atsArcId a) (atsStats a)) byArc
  where
    renderStats hdr s =
      let ob = tsOrigins s
      in [ hdr
         , "  Packets Completed : " <> T.pack (show (tsPacketsCompleted s)) <> " (attempts: " <> T.pack (show (tsTotalAttempts s)) <> ", completion_rate: " <> T.pack (show (tsCompletionRatePct s)) <> "%)"
         , "  live_tier2_agent  : " <> T.pack (show (obLiveTier2Agent ob)) <> " (attempt_share: " <> T.pack (show (tsAttemptSharePct s)) <> "%)"
         , "  static_patch_script: " <> T.pack (show (obStaticPatchScript ob)) <> " (" <> T.pack (show (tsStaticBypassPct s)) <> "%)"
         , "  tier1_fallback    : " <> T.pack (show (obTier1Fallback ob))
         , "  tier1_triage_repair: " <> T.pack (show (obTier1TriageRepair ob))
         , "  Diff Lines Authored: " <> T.pack (show (tsDiffLinesAuthored s))
         , "  Wall Time (ms)    : total=" <> T.pack (show (tsTotalWallMs s)) <> ", median=" <> T.pack (show (tsMedianWallMs s))
         , "  Tokens            : in=" <> T.pack (show (tsTokensIn s)) <> ", out=" <> T.pack (show (tsTokensOut s))
         ] ++ if null (tsTopFallbackReasons s)
                then []
                else "  Top Fallback Reasons:" : [ "    - " <> r <> ": " <> T.pack (show c) | (r, c) <- tsTopFallbackReasons s ]

-- | Render telemetry summary as JSON.
renderTelemetryJson :: TelemetrySummary -> Text
renderTelemetryJson = TE.decodeUtf8 . BSL.toStrict . Aeson.encode

-- | Anti-bypass decision for static script dispatch.
data StaticBypassDecision
  = RunLiveAgent
  | RunStaticScript !Text
    -- ^ Carry fallback_reason (@script_short_circuit@ or @operator_static_override@)
  | RejectStaticBypass !Text
    -- ^ Fail closed with @ERR_STATIC_BYPASS_REJECTED@
  deriving stock (Eq, Show)

-- | Decide whether a task attempt may use a static @scripts/tasks/<ID>.sh/.patch@
-- or must dispatch to a live Tier-2 agent.
decideStaticBypass
  :: Text  -- ^ requested executor (@utai@, @hermes@, @sarutahiko@, @auto@, @script@, ...)
  -> Bool  -- ^ static script or patch exists
  -> Bool  -- ^ @--allow-static-override@ CLI flag
  -> Bool  -- ^ @--strict-executor@ CLI flag
  -> StaticBypassDecision
decideStaticBypass reqExec hasStatic allowOverride strictExec =
  let norm = T.toLower (T.strip reqExec)
      isLiveExplicit = norm `elem` ["utai", "hermes", "sarutahiko"]
  in if not hasStatic
       then RunLiveAgent
       else if isLiveExplicit
              then if allowOverride
                     then RunStaticScript "operator_static_override"
                     else if strictExec
                            then RejectStaticBypass "ERR_STATIC_BYPASS_REJECTED: explicit live executor requested with static script present"
                            else RunLiveAgent
              else if norm `elem` ["auto", "script", "yaegi", "go"]
                     then RunStaticScript "script_short_circuit"
                     else RunLiveAgent

-- | Format dynamic git commit trailers without any hardcoded stale model strings.
formatCommitTrailers
  :: Text            -- ^ actual executor (@utai@, @script@, @sarutahiko@, etc.)
  -> Maybe Text      -- ^ resolved worker/provider model
  -> Maybe Text      -- ^ orchestrator label from @YAMAARASHI_ORCHESTRATOR_MODEL@
  -> ExecutionOrigin -- ^ execution origin enum
  -> Text
formatCommitTrailers actualExec mModel mOrchEnv origin =
  let orch = case mOrchEnv of
               Just o | not (T.null (T.strip o)) -> T.strip o
               _                                  -> "Antigravity (Tier-1 Orchestrator)"
      workerLabel = case T.toLower (T.strip actualExec) of
        "utai" -> case mModel of
          Just m | not (T.null (T.strip m)) -> "Utai (" <> T.strip m <> ")"
          _                                 -> "Utai (Tier-2 Agent)"
        "sarutahiko" -> case mModel of
          Just m | not (T.null (T.strip m)) -> "Sarutahiko (" <> T.strip m <> ")"
          _                                 -> "Sarutahiko Agent"
        "hermes" -> case mModel of
          Just m | not (T.null (T.strip m)) -> "Hermes (" <> T.strip m <> ")"
          _                                 -> "Hermes Agent"
        "script" -> "Yamaarashi Static Script Runner"
        "yaegi"  -> "Yamaarashi Yaegi Script Runner"
        "inline" -> "Yamaarashi Inline Runner"
        other    -> case mModel of
          Just m | not (T.null (T.strip m)) -> other <> " (" <> T.strip m <> ")"
          _                                 -> other
  in T.unlines
       [ "Assisted-by: " <> workerLabel
       , "Orchestrated-by: " <> orch
       , "Execution-Origin: " <> originLabel origin
       ]
