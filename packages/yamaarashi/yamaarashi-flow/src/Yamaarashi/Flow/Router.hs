{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Module      : Yamaarashi.Flow.Router
-- Description : Two-level throttle-aware adaptive multi-gateway router for utai
--
-- Implements:
--   * SQLite @model_catalog@ and @throttle_leases@ tables
--   * @utai-probe@ JSON catalog import & sync
--   * Level-1 (@gateway_account@) vs Level-2 (@model_pool@) throttle classification
--   * 3-niche prior-smoothed UCB-lite candidate selection with airgap & pacing
--   * @pool-status@ inspection
module Yamaarashi.Flow.Router
  ( -- * Types
    TaskNiche (..)
  , ThrottleScope (..)
  , CatalogCandidate (..)
  , ThrottleLease (..)
  , ScoredCandidate (..)
  , ModelTelemetryStats (..)

    -- * Schema & Catalog Sync
  , initRouterTables
  , importCatalogFile
  , importCatalogBytes
  , syncCatalogViaProbe

    -- * Niche & Airgap Classification
  , inferTaskNiche
  , parseTaskNiche
  , nicheToText
  , isAirgapPacket

    -- * Throttle Leases & Pacing
  , classifyThrottleError
  , recordThrottleEvent
  , recordRequestDispatch
  , openrouterPaceWaitMs
  , listThrottleLeases

    -- * UCB-Lite Scoring & Candidate Selection
  , scoreCandidate
  , selectCandidates
  , ensureFallbackAnchor
  , canonicalModelId
  , computeStepTimeoutSec
  , queryModelStepTimeoutSec

    -- * Pool Status CLI Rendering
  , renderPoolStatusText
  , renderPoolStatusJson

    -- * Per-Turn JSONL Tracing & Diagnosis
  , TurnToolCall (..)
  , TurnTraceEntry (..)
  , TraceSummary (..)
  , traceFilePath
  , appendTurnTrace
  , classifyTraceEntries
  , summarizeTraceFile
  , renderTraceSummaryText
  , renderTraceSummaryJson
  ) where

import Control.Exception (SomeException, bracket, try)
import Data.Aeson ((.:), (.:?), (.=))
import qualified Data.Aeson as Aeson
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString.Lazy as BSL
import Data.Int (Int64)
import Data.List (partition, sort, sortBy)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..), comparing)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TEE
import Data.Time.Clock.POSIX (getPOSIXTime)
import qualified Database.SQLite3 as SQLite
import System.Directory (createDirectoryIfMissing, doesFileExist, findExecutable)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (..), hFlush, withFile)
import System.Process.Typed (proc, readProcess)

-- | Task skill niche for prior-smoothed UCB routing.
data TaskNiche
  = NicheSystemsTyped
  | NicheToolingPlumbing
  | NicheDocsTriage
  deriving stock (Eq, Show)

nicheToText :: TaskNiche -> Text
nicheToText NicheSystemsTyped    = "systems-typed"
nicheToText NicheToolingPlumbing = "tooling-plumbing"
nicheToText NicheDocsTriage      = "docs-triage"

parseTaskNiche :: Text -> Maybe TaskNiche
parseTaskNiche t = case T.toLower (T.strip t) of
  "systems-typed"    -> Just NicheSystemsTyped
  "tooling-plumbing" -> Just NicheToolingPlumbing
  "docs-triage"      -> Just NicheDocsTriage
  _                  -> Nothing

-- | Map packet skills to one of the 3 routing niches.
inferTaskNiche :: [Text] -> TaskNiche
inferTaskNiche skills =
  let ls = map T.toLower skills
      hasAny kws = any (\s -> any (`T.isInfixOf` s) kws) ls
  in if hasAny ["docs", "markdown", "triage", "prose"]
       then NicheDocsTriage
       else if hasAny ["cli", "go-", "sqlite", "shake", "tooling", "plumbing", "shell"]
         then NicheToolingPlumbing
         else NicheSystemsTyped

-- | Detect whether a packet requires airgap privacy (excludes @logs_for_training@).
isAirgapPacket :: [Text] -> Text -> Text -> Bool
isAirgapPacket skills pId desc =
  let hasSkill = any (\s -> "airgap" `T.isInfixOf` T.toLower s) skills
      hasMeta  = "airgap" `T.isInfixOf` T.toLower pId || "airgap-strict" `T.isInfixOf` T.toLower desc
  in hasSkill || hasMeta

-- | Two-level throttle lease scope.
data ThrottleScope
  = Level1GatewayAccount !Text
  | Level2ModelPool !Text !Text
  | Level2CanonicalModel !Text
  deriving stock (Eq, Show)

scopePair :: ThrottleScope -> (Text, Text)
scopePair (Level1GatewayAccount dom) = ("gateway_account", dom)
scopePair (Level2ModelPool gw mid)   = ("model_pool", gw <> ":" <> mid)
scopePair (Level2CanonicalModel mid) = ("canonical_model_pool", "canonical:" <> canonicalModelId mid)

data CatalogCandidate = CatalogCandidate
  { ccGateway         :: !Text
  , ccModelId         :: !Text
  , ccThrottleDomain  :: !Text
  , ccContextLength   :: !Int
  , ccIsFree          :: !Bool
  , ccLogsForTraining :: !Bool
  , ccLastProbeStatus :: !Text
  , ccP50LatencyMs    :: !Int
  , ccPriorSystems    :: !Double
  , ccPriorTooling    :: !Double
  , ccPriorDocs       :: !Double
  } deriving stock (Eq, Show)

data ThrottleLease = ThrottleLease
  { tlScopeKind             :: !Text
  , tlScopeKey              :: !Text
  , tlCooldownUntilEpoch    :: !Int64
  , tlQuarantinedUntilEpoch :: !Int64
  , tlConsecutiveFailures   :: !Int
  , tlLastRequestEpochMs    :: !Int64
  , tlLastReason            :: !Text
  } deriving stock (Eq, Show)

data ModelTelemetryStats = ModelTelemetryStats
  { mtsAttempts  :: !Int
  , mtsPasses    :: !Int
  , mtsValidTurn :: !Int
  } deriving stock (Eq, Show)

data ScoredCandidate = ScoredCandidate
  { scCandidate :: !CatalogCandidate
  , scScore     :: !Double
  , scAttempts  :: !Int
  } deriving stock (Eq, Show)

withDb :: FilePath -> (SQLite.Database -> IO a) -> IO a
withDb dbPath action =
  bracket (SQLite.open (T.pack dbPath)) SQLite.close $ \db -> do
    SQLite.exec db "PRAGMA busy_timeout=10000;"
    action db

nowEpochSec :: IO Int64
nowEpochSec = floor <$> getPOSIXTime

nowEpochMs :: IO Int64
nowEpochMs = floor . (* 1000) <$> getPOSIXTime

-- | Initialize @model_catalog@ and @throttle_leases@ tables idempotently.
initRouterTables :: FilePath -> IO ()
initRouterTables dbPath = withDb dbPath $ \db -> do
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS model_catalog (\
    \  gateway TEXT NOT NULL,\
    \  model_id TEXT NOT NULL,\
    \  throttle_domain TEXT NOT NULL,\
    \  context_length INT NOT NULL DEFAULT 0,\
    \  is_free INT NOT NULL DEFAULT 1,\
    \  logs_for_training INT NOT NULL DEFAULT 0,\
    \  last_probe_status TEXT NOT NULL,\
    \  p50_latency_ms INT NOT NULL DEFAULT 0,\
    \  prior_systems REAL NOT NULL DEFAULT 0.5,\
    \  prior_tooling REAL NOT NULL DEFAULT 0.5,\
    \  prior_docs REAL NOT NULL DEFAULT 0.5,\
    \  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,\
    \  PRIMARY KEY(gateway, model_id)\
    \);"
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS throttle_leases (\
    \  scope_kind TEXT NOT NULL,\
    \  scope_key TEXT NOT NULL,\
    \  cooldown_until_epoch INT NOT NULL DEFAULT 0,\
    \  quarantined_until_epoch INT NOT NULL DEFAULT 0,\
    \  consecutive_failures INT NOT NULL DEFAULT 0,\
    \  last_request_epoch_ms INT NOT NULL DEFAULT 0,\
    \  last_reason TEXT NOT NULL DEFAULT '',\
    \  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,\
    \  PRIMARY KEY(scope_kind, scope_key)\
    \);"

-- | JSON row decoded from @utai-probe -format json@.
data ProbeResultRow = ProbeResultRow
  { prGateway         :: !Text
  , prModelId         :: !Text
  , prThrottleDomain  :: !Text
  , prContextLength   :: !Int
  , prIsFree          :: !Bool
  , prLogsForTraining :: !Bool
  , prStatus          :: !Text
  , prLatencyMs       :: !Int
  , prPriorSystems    :: !Double
  , prPriorTooling    :: !Double
  , prPriorDocs       :: !Double
  } deriving stock (Eq, Show)

instance Aeson.FromJSON ProbeResultRow where
  parseJSON = Aeson.withObject "ProbeResultRow" $ \v -> do
    gw   <- v .: "gateway"
    mid  <- v .: "model_id"
    dom  <- fromMaybe (gw <> ":default") <$> v .:? "throttle_domain"
    ctx  <- fromMaybe 0 <$> v .:? "context_length"
    free <- fromMaybe True <$> v .:? "is_free"
    lft  <- fromMaybe False <$> v .:? "logs_for_training"
    st   <- fromMaybe "CATALOG_ONLY" <$> v .:? "status"
    lat  <- fromMaybe 0 <$> v .:? "latency_ms"
    mPriors <- v .:? "niche_priors"
    let lookupPrior k defVal = case mPriors of
          Just (Aeson.Object obj) -> case KM.lookup k obj of
            Just (Aeson.Number n) -> realToFrac n
            _                     -> defVal
          _ -> defVal
    pure ProbeResultRow
      { prGateway         = gw
      , prModelId         = mid
      , prThrottleDomain  = dom
      , prContextLength   = ctx
      , prIsFree          = free
      , prLogsForTraining = lft
      , prStatus          = st
      , prLatencyMs       = lat
      , prPriorSystems    = lookupPrior "systems-typed" 0.5
      , prPriorTooling    = lookupPrior "tooling-plumbing" 0.5
      , prPriorDocs       = lookupPrior "docs-triage" 0.5
      }

newtype ProbeReport = ProbeReport [ProbeResultRow]

instance Aeson.FromJSON ProbeReport where
  parseJSON = Aeson.withObject "ProbeReport" $ \v ->
    ProbeReport <$> (fromMaybe [] <$> v .:? "results")

-- | Import a @utai-probe -format json@ file into @model_catalog@.
importCatalogFile :: FilePath -> FilePath -> IO (Either Text Int)
importCatalogFile dbPath jsonPath = do
  ex <- doesFileExist jsonPath
  if not ex
    then pure (Left ("Catalog JSON file not found: " <> T.pack jsonPath))
    else BSL.readFile jsonPath >>= importCatalogBytes dbPath

-- | Import raw @utai-probe -format json@ bytes into @model_catalog@.
importCatalogBytes :: FilePath -> BSL.ByteString -> IO (Either Text Int)
importCatalogBytes dbPath bs =
  case Aeson.eitherDecode bs of
    Left err -> pure (Left ("Failed to parse utai-probe JSON: " <> T.pack err))
    Right (ProbeReport rows) -> do
      initRouterTables dbPath
      nowS <- nowEpochSec
      withDb dbPath $ \db -> mapM_ (upsertRow db nowS) rows
      pure (Right (length rows))
  where
    upsertRow db nowS r = do
      stmt <- SQLite.prepare db
        "INSERT INTO model_catalog (\
        \  gateway, model_id, throttle_domain, context_length, is_free,\
        \  logs_for_training, last_probe_status, p50_latency_ms,\
        \  prior_systems, prior_tooling, prior_docs, updated_at\
        \) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, CURRENT_TIMESTAMP)\
        \ON CONFLICT(gateway, model_id) DO UPDATE SET\
        \  throttle_domain = excluded.throttle_domain,\
        \  context_length = excluded.context_length,\
        \  is_free = excluded.is_free,\
        \  logs_for_training = excluded.logs_for_training,\
        \  last_probe_status = excluded.last_probe_status,\
        \  p50_latency_ms = excluded.p50_latency_ms,\
        \  prior_systems = excluded.prior_systems,\
        \  prior_tooling = excluded.prior_tooling,\
        \  prior_docs = excluded.prior_docs,\
        \  updated_at = CURRENT_TIMESTAMP;"
      SQLite.bind stmt
        [ SQLite.SQLText (prGateway r)
        , SQLite.SQLText (prModelId r)
        , SQLite.SQLText (prThrottleDomain r)
        , SQLite.SQLInteger (fromIntegral (prContextLength r))
        , SQLite.SQLInteger (if prIsFree r then 1 else 0)
        , SQLite.SQLInteger (if prLogsForTraining r then 1 else 0)
        , SQLite.SQLText (prStatus r)
        , SQLite.SQLInteger (fromIntegral (prLatencyMs r))
        , SQLite.SQLFloat (prPriorSystems r)
        , SQLite.SQLFloat (prPriorTooling r)
        , SQLite.SQLFloat (prPriorDocs r)
        ]
      _ <- SQLite.step stmt
      SQLite.finalize stmt
      whenQuarantine r db nowS

    whenQuarantine r db nowS
      | prStatus r `elem` ["QUARANTINE_UNAVAILABLE", "FAIL_EMPTY_200", "QUARANTINE_CREDITS"] = do
          let (sk, key) = scopePair (Level2ModelPool (prGateway r) (prModelId r))
          upsertLeaseDb db sk key 0 (nowS + 86400) 1 ("probe:" <> prStatus r)
      | prStatus r == "PASS_TOOL" = do
          let (sk, key) = scopePair (Level2ModelPool (prGateway r) (prModelId r))
          stmt <- SQLite.prepare db
            "DELETE FROM throttle_leases WHERE scope_kind = ? AND scope_key = ?\
            \ AND (last_reason = 'http_unavailable_401' OR last_reason LIKE 'probe:%');"
          SQLite.bind stmt [SQLite.SQLText sk, SQLite.SQLText key]
          _ <- SQLite.step stmt
          SQLite.finalize stmt
      | otherwise = pure ()

-- | Invoke @utai-probe -format json@ and import its output into @model_catalog@.
syncCatalogViaProbe :: FilePath -> IO (Either Text Int)
syncCatalogViaProbe dbPath = do
  mBin <- findExecutable "utai-probe"
  let p = case mBin of
        Just bin -> proc bin ["-format", "json"]
        Nothing  -> proc "go" ["run", "./tools/utai-probe", "-format", "json"]
  eRes <- try @SomeException (readProcess p)
  case eRes of
    Left ex -> pure (Left ("Failed to run utai-probe: " <> T.pack (show ex)))
    Right (ExitFailure c, _, errBs) ->
      pure (Left ("utai-probe exited with " <> T.pack (show c) <> ": " <> TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict errBs)))
    Right (ExitSuccess, outBs, _) ->
      importCatalogBytes dbPath outBs

-- | Classify an HTTP / transport / empty-200 failure into Level-1 or Level-2 throttle lease.
-- Returns @(scope, durationSec, isQuarantine, structuredReason)@.
classifyThrottleError :: Text -> Text -> Text -> Maybe Int -> Text -> Maybe (ThrottleScope, Int64, Bool, Text)
classifyThrottleError gw modelId domain mStatus errTxt =
  let lower = T.toLower errTxt
      isEmpty200 = "empty" `T.isInfixOf` lower && ("200" `T.isInfixOf` lower || "content" `T.isInfixOf` lower || "no ```diff" `T.isInfixOf` lower)
      isNoDiff   = "utai_no_diff" `T.isInfixOf` lower || "utai_stub_rejected" `T.isInfixOf` lower || "anti_stub_reject" `T.isInfixOf` lower || "no <<<create>>>" `T.isInfixOf` lower
      isCreds    = mStatus == Just 402 || "402" `T.isInfixOf` lower || "credits" `T.isInfixOf` lower
      isUnavail  = mStatus `elem` [Just 400, Just 401, Just 403, Just 404]
      is429      = mStatus == Just 429 || "429" `T.isInfixOf` lower || "rate limit" `T.isInfixOf` lower || "too many requests" `T.isInfixOf` lower
      is5xx      = mStatus `elem` [Just 503, Just 529] || "503" `T.isInfixOf` lower || "529" `T.isInfixOf` lower || "overloaded" `T.isInfixOf` lower
      isTimeout  = "timed out" `T.isInfixOf` lower || "timeout" `T.isInfixOf` lower || "exit code 28" `T.isInfixOf` lower
      isOpenRouterAcct = "openrouter" `T.isPrefixOf` domain && ("free-models-per-" `T.isInfixOf` lower || "account" `T.isInfixOf` lower || "per-min" `T.isInfixOf` lower || "per-day" `T.isInfixOf` lower)
      isKiloAcct = "kilo" `T.isPrefixOf` domain && ("ip" `T.isInfixOf` lower || "retry-after" `T.isInfixOf` lower || "account" `T.isInfixOf` lower || is429)
  in if isCreds
       then Just (Level1GatewayAccount domain, 86400, True, "http_402_credits")
       else if isUnavail
         then Just (Level2ModelPool gw modelId, 86400, True, "http_unavailable_" <> maybe "4xx" (T.pack . show) mStatus)
         else if isEmpty200
           then Just (Level2ModelPool gw modelId, 86400, True, "fail_empty_200")
           else if isNoDiff
             then Just (Level2ModelPool gw modelId, 300, False, "level2_no_diff:" <> modelId)
             else if is429 && (isOpenRouterAcct || isKiloAcct)
             then
               let dur = if "per-day" `T.isInfixOf` lower then 3600 else 60
               in Just (Level1GatewayAccount domain, dur, False, "level1_gateway_429:" <> domain)
             else if is429
               then Just (Level2ModelPool gw modelId, 300, False, "level2_model_429:" <> modelId)
               else if is5xx
                 then Just (Level2ModelPool gw modelId, 60, False, "level2_upstream_5xx:" <> modelId)
                 else if isTimeout
                   then Just (Level2ModelPool gw modelId, 600, False, "level2_timeout:" <> modelId)
                   else Nothing

upsertLeaseDb :: SQLite.Database -> Text -> Text -> Int64 -> Int64 -> Int -> Text -> IO ()
upsertLeaseDb db scopeKind scopeKey cooldownUntil quarantinedUntil failures reason = do
  stmt <- SQLite.prepare db
    "INSERT INTO throttle_leases (\
    \  scope_kind, scope_key, cooldown_until_epoch, quarantined_until_epoch,\
    \  consecutive_failures, last_request_epoch_ms, last_reason, updated_at\
    \) VALUES (?, ?, ?, ?, ?, 0, ?, CURRENT_TIMESTAMP)\
    \ON CONFLICT(scope_kind, scope_key) DO UPDATE SET\
    \  cooldown_until_epoch = MAX(throttle_leases.cooldown_until_epoch, excluded.cooldown_until_epoch),\
    \  quarantined_until_epoch = MAX(throttle_leases.quarantined_until_epoch, excluded.quarantined_until_epoch),\
    \  consecutive_failures = throttle_leases.consecutive_failures + excluded.consecutive_failures,\
    \  last_reason = excluded.last_reason,\
    \  updated_at = CURRENT_TIMESTAMP;"
  SQLite.bind stmt
    [ SQLite.SQLText scopeKind
    , SQLite.SQLText scopeKey
    , SQLite.SQLInteger cooldownUntil
    , SQLite.SQLInteger quarantinedUntil
    , SQLite.SQLInteger (fromIntegral failures)
    , SQLite.SQLText reason
    ]
  _ <- SQLite.step stmt
  SQLite.finalize stmt

-- | Record a Level-1 or Level-2 throttle cooldown or quarantine into @throttle_leases@.
-- When recording a @level2_timeout@ on 'Level2ModelPool', also records a
-- @canonical_model_pool@ lease so all gateway aliases of the same canonical model
-- are cooled down across subsequent retries.
recordThrottleEvent :: FilePath -> ThrottleScope -> Int64 -> Bool -> Text -> IO ()
recordThrottleEvent dbPath scope durationSec isQuarantine reason = do
  initRouterTables dbPath
  nowS <- nowEpochSec
  let (sk, key) = scopePair scope
      untilEpoch = nowS + max 1 durationSec
      cd = if isQuarantine then 0 else untilEpoch
      qr = if isQuarantine then untilEpoch else 0
  withDb dbPath $ \db -> do
    upsertLeaseDb db sk key cd qr 1 reason
    case scope of
      Level2ModelPool _gw mid
        | "level2_timeout" `T.isPrefixOf` reason ->
            let (csk, ckey) = scopePair (Level2CanonicalModel mid)
            in upsertLeaseDb db csk ckey cd qr 1 reason
      _ -> pure ()

-- | Record dispatch timestamp for client-side pacing (e.g. 3.5s on @openrouter:free@).
recordRequestDispatch :: FilePath -> Text -> Int64 -> IO ()
recordRequestDispatch dbPath domain epochMs = do
  initRouterTables dbPath
  withDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "INSERT INTO throttle_leases (\
      \  scope_kind, scope_key, cooldown_until_epoch, quarantined_until_epoch,\
      \  consecutive_failures, last_request_epoch_ms, last_reason, updated_at\
      \) VALUES ('gateway_account', ?, 0, 0, 0, ?, 'dispatch', CURRENT_TIMESTAMP)\
      \ON CONFLICT(scope_kind, scope_key) DO UPDATE SET\
      \  last_request_epoch_ms = excluded.last_request_epoch_ms,\
      \  updated_at = CURRENT_TIMESTAMP;"
    SQLite.bind stmt [SQLite.SQLText domain, SQLite.SQLInteger epochMs]
    _ <- SQLite.step stmt
    SQLite.finalize stmt

-- | Compute remaining ms to wait before dispatching on @openrouter:free@ (min 3500ms spacing).
openrouterPaceWaitMs :: FilePath -> Text -> IO Int
openrouterPaceWaitMs dbPath domain
  | domain /= "openrouter:free" = pure 0
  | otherwise = do
      initRouterTables dbPath
      nowMs <- nowEpochMs
      lastMs <- withDb dbPath $ \db -> do
        stmt <- SQLite.prepare db
          "SELECT last_request_epoch_ms FROM throttle_leases WHERE scope_kind = 'gateway_account' AND scope_key = ?;"
        SQLite.bind stmt [SQLite.SQLText domain]
        res <- SQLite.step stmt
        val <- case res of
          SQLite.Row -> SQLite.columnInt64 stmt 0
          SQLite.Done -> pure 0
        SQLite.finalize stmt
        pure val
      let elapsed = nowMs - lastMs
          minGap  = 3500
      pure $ if lastMs > 0 && elapsed < minGap then fromIntegral (minGap - elapsed) else 0

-- | Read all throttle leases from SQLite.
listThrottleLeases :: FilePath -> IO [ThrottleLease]
listThrottleLeases dbPath = do
  initRouterTables dbPath
  withDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "SELECT scope_kind, scope_key, cooldown_until_epoch, quarantined_until_epoch,\
      \ consecutive_failures, last_request_epoch_ms, last_reason\
      \ FROM throttle_leases ORDER BY scope_kind ASC, scope_key ASC;"
    rows <- collect stmt []
    SQLite.finalize stmt
    pure rows
  where
    collect stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Done -> pure (reverse acc)
        SQLite.Row -> do
          r <- ThrottleLease
            <$> SQLite.columnText stmt 0
            <*> SQLite.columnText stmt 1
            <*> SQLite.columnInt64 stmt 2
            <*> SQLite.columnInt64 stmt 3
            <*> (fromIntegral <$> SQLite.columnInt64 stmt 4)
            <*> SQLite.columnInt64 stmt 5
            <*> SQLite.columnText stmt 6
          collect stmt (r : acc)

-- | Read all catalog candidates from SQLite.
readCatalogCandidates :: FilePath -> IO [CatalogCandidate]
readCatalogCandidates dbPath = do
  initRouterTables dbPath
  withDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "SELECT gateway, model_id, throttle_domain, context_length, is_free,\
      \ logs_for_training, last_probe_status, p50_latency_ms,\
      \ prior_systems, prior_tooling, prior_docs\
      \ FROM model_catalog;"
    rows <- collect stmt []
    SQLite.finalize stmt
    pure rows
  where
    collect stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Done -> pure (reverse acc)
        SQLite.Row -> do
          r <- CatalogCandidate
            <$> SQLite.columnText stmt 0
            <*> SQLite.columnText stmt 1
            <*> SQLite.columnText stmt 2
            <*> (fromIntegral <$> SQLite.columnInt64 stmt 3)
            <*> ((/= 0) <$> SQLite.columnInt64 stmt 4)
            <*> ((/= 0) <$> SQLite.columnInt64 stmt 5)
            <*> SQLite.columnText stmt 6
            <*> (fromIntegral <$> SQLite.columnInt64 stmt 7)
            <*> SQLite.columnDouble stmt 8
            <*> SQLite.columnDouble stmt 9
            <*> SQLite.columnDouble stmt 10
          collect stmt (r : acc)

-- | Normalize a model identifier to its canonical upstream family by stripping
-- leading gateway prefixes such as @kilo/@, @openrouter/@, or @ollama/@.
canonicalModelId :: Text -> Text
canonicalModelId raw =
  let t = T.toLower (T.strip raw)
      prefixes = ["kilo/", "openrouter/", "ollama/", "omniroute/", "opencode/"]
      stripOne x = case filter (`T.isPrefixOf` x) prefixes of
        (p:_) -> T.drop (T.length p) x
        []    -> x
  in stripOne t

-- | Compute dynamic @T_step@ HTTP timeout (seconds) from observed successful
-- @callWallMs@ latencies. Local Ollama keeps a >= 600s floor; remote SaaS
-- clamps @round(2.5 * p90_sec)@ to @[60, 240]@ (defaulting to 120s when < 3 samples).
computeStepTimeoutSec :: Text -> [Int] -> Int
computeStepTimeoutSec gw wallMsSamples =
  let valid = sort [w | w <- wallMsSamples, w > 0]
      n = length valid
      isLocal = T.toLower gw == "ollama" || "ollama/" `T.isPrefixOf` T.toLower gw
      p90Sec =
        if n == 0
          then 120.0
          else
            let idx = min (n - 1) ((9 * n - 1) `div` 10)
                p90Ms = valid !! idx
            in fromIntegral p90Ms / 1000.0 :: Double
      scaled = round (2.5 * p90Sec) :: Int
  in if isLocal
       then if n < 3 then 600 else max 600 (min 1800 scaled)
       else if n < 3 then 120 else max 60 (min 240 scaled)

-- | Query recent successful HTTP response latencies for @(gateway, modelId)@
-- from @executor_telemetry@ and compute its dynamic @T_step@ timeout in seconds.
queryModelStepTimeoutSec :: FilePath -> Text -> Text -> IO Int
queryModelStepTimeoutSec dbPath gw modelId = do
  let key = gw <> "/" <> modelId
  eSamples <- try @SomeException $ withDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "SELECT wall_ms FROM executor_telemetry \
      \WHERE actual_executor = 'utai' AND provider_model = ? \
      \AND outcome IN ('pass', 'gate_fail') AND wall_ms > 0 \
      \ORDER BY id DESC LIMIT 20;"
    SQLite.bind stmt [SQLite.SQLText key]
    rows <- collectInts stmt []
    SQLite.finalize stmt
    pure rows
  pure $ case eSamples of
    Left _   -> computeStepTimeoutSec gw []
    Right xs -> computeStepTimeoutSec gw xs
  where
    collectInts stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Done -> pure (reverse acc)
        SQLite.Row -> do
          v <- fromIntegral <$> SQLite.columnInt64 stmt 0
          collectInts stmt (v : acc)

-- | Read per-model empirical telemetry from @executor_telemetry@ (if table exists).
readModelTelemetryMap :: FilePath -> IO (Map.Map Text ModelTelemetryStats)
readModelTelemetryMap dbPath = do
  eRes <- try @SomeException $ withDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "SELECT COALESCE(provider_model, ''), outcome FROM executor_telemetry WHERE actual_executor = 'utai';"
    rows <- collect stmt Map.empty
    SQLite.finalize stmt
    pure rows
  pure $ case eRes of
    Left _  -> Map.empty
    Right m -> m
  where
    collect stmt acc = do
      res <- SQLite.step stmt
      case res of
        SQLite.Done -> pure acc
        SQLite.Row -> do
          mid <- SQLite.columnText stmt 0
          out <- SQLite.columnText stmt 1
          let isPass  = out == "pass"
              isValid = out `elem` ["pass", "gate_fail", "apply_fail"]
              delta   = ModelTelemetryStats 1 (if isPass then 1 else 0) (if isValid then 1 else 0)
              merge a b = ModelTelemetryStats
                (mtsAttempts a + mtsAttempts b)
                (mtsPasses a + mtsPasses b)
                (mtsValidTurn a + mtsValidTurn b)
          collect stmt (Map.insertWith merge mid delta acc)

-- | Prior-smoothed UCB-lite candidate scorer.
-- Combines cold-start niche prior, empirical gate-pass (0.55) + valid-turn (0.25),
-- exploration bonus (0.15), and latency penalty (up to 0.25).
scoreCandidate :: Int -> TaskNiche -> CatalogCandidate -> Maybe ModelTelemetryStats -> Double
scoreCandidate totalPulls niche cand mStats =
  let prior = case niche of
        NicheSystemsTyped    -> ccPriorSystems cand
        NicheToolingPlumbing -> ccPriorTooling cand
        NicheDocsTriage      -> ccPriorDocs cand
      priorW = 3.0 :: Double
      (nPulls, passes, valids) = case mStats of
        Nothing -> (0, 0, 0)
        Just st -> (mtsAttempts st, mtsPasses st, mtsValidTurn st)
      denom = fromIntegral nPulls + priorW
      passRate  = (fromIntegral passes + priorW * prior) / denom
      validRate = (fromIntegral valids + priorW * prior) / denom
      ucbBonus  = 0.15 * sqrt (log (fromIntegral (max 1 totalPulls) + 2.0) / (fromIntegral nPulls + 1.0))
      latPen    = min 0.25 (fromIntegral (max 0 (ccP50LatencyMs cand)) / 20000.0)
  in 0.55 * passRate + 0.25 * validRate + ucbBonus - latPen

-- | Ensure local Ollama fallback anchor is present when remote gateways are leased.
ensureFallbackAnchor :: [CatalogCandidate] -> [CatalogCandidate]
ensureFallbackAnchor cs =
  if any (\c -> ccGateway c == "ollama") cs
    then cs
    else cs ++ [CatalogCandidate "ollama" "qwen2.5-coder:14b" "ollama:local" 32768 True False "CATALOG_ONLY" 500 0.55 0.55 0.55]

isMetaRouterAlias :: Text -> Bool
isMetaRouterAlias m =
  "auto/" `T.isPrefixOf` m
  || m `elem` ["auto", "openrouter/free", "kilo-auto/free"]

-- | Select eligible candidates ordered by descending UCB-lite score.
selectCandidates :: FilePath -> TaskNiche -> Bool -> Bool -> IO [ScoredCandidate]
selectCandidates dbPath niche allowMetered isAirgap = do
  initRouterTables dbPath
  nowS <- nowEpochSec
  rawCands <- ensureFallbackAnchor <$> readCatalogCandidates dbPath
  leases <- listThrottleLeases dbPath
  tMap <- readModelTelemetryMap dbPath
  let leaseMap = Map.fromList [ ((tlScopeKind l, tlScopeKey l), l) | l <- leases ]
      isLeased sk key = case Map.lookup (sk, key) leaseMap of
        Nothing -> False
        Just l  -> tlCooldownUntilEpoch l > nowS || tlQuarantinedUntilEpoch l > nowS
      eligible c =
        not (isMetaRouterAlias (ccModelId c))
        && (allowMetered || ccIsFree c)
        && (not isAirgap || not (ccLogsForTraining c))
        && not (ccLastProbeStatus c `elem` ["QUARANTINE_UNAVAILABLE", "FAIL_EMPTY_200", "QUARANTINE_CREDITS", "FAIL_TRANSPORT"])
        && not (isLeased "gateway_account" (ccThrottleDomain c))
        && not (isLeased "model_pool" (ccGateway c <> ":" <> ccModelId c))
        && not (isLeased "canonical_model_pool" ("canonical:" <> canonicalModelId (ccModelId c)))
      pool = filter eligible rawCands
      totalPulls = sum [ mtsAttempts st | st <- Map.elems tMap ]
      scored =
        [ let st = Map.lookup (ccModelId c) tMap
              sc = scoreCandidate totalPulls niche c st
              att = maybe 0 mtsAttempts st
          in ScoredCandidate c sc att
        | c <- pool
        ]
      cmpScored = comparing (Down . scScore) <> comparing (ccModelId . scCandidate)
  pure $ case niche of
    NicheSystemsTyped ->
      let (primary, fallback) = partition (\s -> ccPriorSystems (scCandidate s) >= 0.50) scored
      in sortBy cmpScored primary ++ sortBy cmpScored fallback
    _ -> sortBy cmpScored scored

-- | Render @pool-status@ as human-readable text.
renderPoolStatusText :: FilePath -> TaskNiche -> IO Text
renderPoolStatusText dbPath niche = do
  nowS <- nowEpochSec
  cands <- selectCandidates dbPath niche True False
  leases <- listThrottleLeases dbPath
  let activeLeases = filter (\l -> tlCooldownUntilEpoch l > nowS || tlQuarantinedUntilEpoch l > nowS) leases
      hdr = [ "=== Yamaarashi Utai Pool Status (niche: " <> nicheToText niche <> ") ==="
            , "Eligible Candidates (" <> T.pack (show (length cands)) <> "):"
            ]
      candLines =
        [ "  - " <> ccGateway (scCandidate s) <> "/" <> ccModelId (scCandidate s)
          <> " [" <> ccThrottleDomain (scCandidate s) <> "]"
          <> " score=" <> T.pack (show (fromIntegral (round (scScore s * 1000) :: Int) / 1000.0 :: Double))
          <> " attempts=" <> T.pack (show (scAttempts s))
          <> " status=" <> ccLastProbeStatus (scCandidate s)
        | s <- cands
        ]
      leaseLines =
        if null activeLeases
          then ["Active Cooldowns/Quarantines: (none)"]
          else "Active Cooldowns/Quarantines:" :
            [ "  - " <> tlScopeKind l <> ":" <> tlScopeKey l
              <> " cooldown_rem=" <> T.pack (show (max 0 (tlCooldownUntilEpoch l - nowS))) <> "s"
              <> " quarantine_rem=" <> T.pack (show (max 0 (tlQuarantinedUntilEpoch l - nowS))) <> "s"
              <> " reason=" <> tlLastReason l
            | l <- activeLeases
            ]
  pure $ T.unlines (hdr ++ candLines ++ [""] ++ leaseLines)

-- | Render @pool-status@ as JSON.
renderPoolStatusJson :: FilePath -> TaskNiche -> IO Text
renderPoolStatusJson dbPath niche = do
  nowS <- nowEpochSec
  cands <- selectCandidates dbPath niche True False
  leases <- listThrottleLeases dbPath
  let activeLeases = filter (\l -> tlCooldownUntilEpoch l > nowS || tlQuarantinedUntilEpoch l > nowS) leases
      payload = Aeson.object
        [ "niche" .= nicheToText niche
        , "candidates" .=
            [ Aeson.object
                [ "gateway" .= ccGateway (scCandidate s)
                , "model_id" .= ccModelId (scCandidate s)
                , "throttle_domain" .= ccThrottleDomain (scCandidate s)
                , "score" .= scScore s
                , "attempts" .= scAttempts s
                , "is_free" .= ccIsFree (scCandidate s)
                , "logs_for_training" .= ccLogsForTraining (scCandidate s)
                , "probe_status" .= ccLastProbeStatus (scCandidate s)
                ]
            | s <- cands
            ]
        , "active_leases" .=
            [ Aeson.object
                [ "scope_kind" .= tlScopeKind l
                , "scope_key" .= tlScopeKey l
                , "cooldown_remaining_sec" .= max 0 (tlCooldownUntilEpoch l - nowS)
                , "quarantine_remaining_sec" .= max 0 (tlQuarantinedUntilEpoch l - nowS)
                , "reason" .= tlLastReason l
                ]
            | l <- activeLeases
            ]
        ]
  pure $ TE.decodeUtf8 (BSL.toStrict (Aeson.encode payload))

-- | Per-tool-call diagnostic record in a turn trace.
data TurnToolCall = TurnToolCall
  { ttcName      :: !Text
  , ttcOk        :: !Bool
  , ttcErrorKind :: !(Maybe Text)
  } deriving stock (Eq, Show)

instance Aeson.ToJSON TurnToolCall where
  toJSON tc = Aeson.object
    [ "name"       .= ttcName tc
    , "ok"         .= ttcOk tc
    , "error_kind" .= ttcErrorKind tc
    ]

instance Aeson.FromJSON TurnToolCall where
  parseJSON = Aeson.withObject "TurnToolCall" $ \v ->
    TurnToolCall
      <$> v .: "name"
      <*> v .: "ok"
      <*> v .:? "error_kind"

-- | Single flushed JSONL turn trace entry.
data TurnTraceEntry = TurnTraceEntry
  { tteTurnIdx          :: !Int
  , tteGateway          :: !Text
  , tteModelId          :: !Text
  , tteTurnMs           :: !Int64
  , ttePromptTokens     :: !Int
  , tteCompletionTokens :: !Int
  , tteFinishReason     :: !Text
  , tteToolCalls        :: ![TurnToolCall]
  , tteFilesMutated     :: ![Text]
  } deriving stock (Eq, Show)

instance Aeson.ToJSON TurnTraceEntry where
  toJSON e = Aeson.object
    [ "turn_idx"          .= tteTurnIdx e
    , "gateway"           .= tteGateway e
    , "model_id"          .= tteModelId e
    , "turn_ms"           .= tteTurnMs e
    , "prompt_tokens"     .= ttePromptTokens e
    , "completion_tokens" .= tteCompletionTokens e
    , "finish_reason"     .= tteFinishReason e
    , "tool_calls"        .= tteToolCalls e
    , "files_mutated"     .= tteFilesMutated e
    ]

instance Aeson.FromJSON TurnTraceEntry where
  parseJSON = Aeson.withObject "TurnTraceEntry" $ \v ->
    TurnTraceEntry
      <$> v .: "turn_idx"
      <*> v .: "gateway"
      <*> v .: "model_id"
      <*> v .: "turn_ms"
      <*> (fromMaybe 0 <$> v .:? "prompt_tokens")
      <*> (fromMaybe 0 <$> v .:? "completion_tokens")
      <*> v .: "finish_reason"
      <*> (fromMaybe [] <$> v .:? "tool_calls")
      <*> (fromMaybe [] <$> v .:? "files_mutated")

data TraceSummary = TraceSummary
  { trsTurnCount          :: !Int
  , trsTotalPromptTokens  :: !Int
  , trsTotalCompTokens    :: !Int
  , trsToolCallErrorRate  :: !Double
  , trsUnknownToolNames   :: ![Text]
  , trsTurnsToFirstEdit   :: !(Maybe Int)
  , trsClassification     :: !Text
  } deriving stock (Eq, Show)

instance Aeson.ToJSON TraceSummary where
  toJSON s = Aeson.object
    [ "turn_count"           .= trsTurnCount s
    , "total_prompt_tokens"  .= trsTotalPromptTokens s
    , "total_completion_tokens" .= trsTotalCompTokens s
    , "tool_call_error_rate" .= trsToolCallErrorRate s
    , "unknown_tool_names"   .= trsUnknownToolNames s
    , "turns_to_first_edit"  .= trsTurnsToFirstEdit s
    , "classification"       .= trsClassification s
    ]

traceFilePath :: FilePath -> Text -> Int -> FilePath
traceFilePath repoDir pktId att =
  repoDir </> ".yamaarashi" </> "traces" </> (T.unpack pktId ++ "-att" ++ show att ++ ".jsonl")

appendTurnTrace :: FilePath -> TurnTraceEntry -> IO ()
appendTurnTrace path entry = do
  createDirectoryIfMissing True (takeDirectory path)
  withFile path AppendMode $ \h -> do
    BSL.hPut h (Aeson.encode entry <> "\n")
    hFlush h

classifyTraceEntries :: [TurnTraceEntry] -> Text
classifyTraceEntries [] = "turn1_http_stall"
classifyTraceEntries entries =
  let allTools = concatMap tteToolCalls entries
      badTools = filter (not . ttcOk) allTools
      hasFriction = any (\tc -> ttcErrorKind tc `elem` [Just "unknown_tool", Just "invalid_args"]) badTools
      lastFin = tteFinishReason (last entries)
      anyMutated = any (not . null . tteFilesMutated) entries
  in if hasFriction && (length badTools * 2 >= max 1 (length allTools))
       then "mcp_tool_friction"
       else if length entries == 1 && lastFin `elem` ["timeout", "http_error", "rate_limited"] && not anyMutated
         then "turn1_http_stall"
         else if lastFin == "timeout" && anyMutated
           then "timeout_mid_edit"
           else if lastFin == "completed"
             then "completed"
             else "compile_nonconvergence"

summarizeTraceFile :: FilePath -> IO (Either Text TraceSummary)
summarizeTraceFile path = do
  ex <- doesFileExist path
  if not ex
    then pure (Left ("Trace file not found: " <> T.pack path))
    else do
      raw <- BSL.readFile path
      let ls = filter (not . BSL.null) (BSL.split 10 raw)
          entries = [ e | Right e <- map Aeson.eitherDecode ls ]
          allTools = concatMap tteToolCalls entries
          totalTools = length allTools
          errTools = filter (not . ttcOk) allTools
          errRate = if totalTools == 0 then 0.0 else fromIntegral (length errTools) / fromIntegral totalTools
          unkNames = [ ttcName tc | tc <- errTools, ttcErrorKind tc == Just "unknown_tool" ]
          firstEdit = case [ tteTurnIdx e | e <- entries, not (null (tteFilesMutated e)) ] of
            (i:_) -> Just i
            []    -> Nothing
      pure $ Right TraceSummary
        { trsTurnCount         = length entries
        , trsTotalPromptTokens = sum (map ttePromptTokens entries)
        , trsTotalCompTokens   = sum (map tteCompletionTokens entries)
        , trsToolCallErrorRate = errRate
        , trsUnknownToolNames  = unkNames
        , trsTurnsToFirstEdit  = firstEdit
        , trsClassification    = classifyTraceEntries entries
        }

renderTraceSummaryText :: TraceSummary -> Text
renderTraceSummaryText s = T.unlines
  [ "=== Yamaarashi Utai Trace Summary ==="
  , "  Classification      : " <> trsClassification s
  , "  Turns               : " <> T.pack (show (trsTurnCount s))
  , "  Tokens (in / out)   : " <> T.pack (show (trsTotalPromptTokens s)) <> " / " <> T.pack (show (trsTotalCompTokens s))
  , "  Tool Call Error Rate: " <> T.pack (show (trsToolCallErrorRate s))
  , "  Turns to First Edit : " <> maybe "none" (T.pack . show) (trsTurnsToFirstEdit s)
  , "  Unknown Tools       : " <> if null (trsUnknownToolNames s) then "(none)" else T.intercalate ", " (trsUnknownToolNames s)
  ]

renderTraceSummaryJson :: TraceSummary -> Text
renderTraceSummaryJson = TE.decodeUtf8 . BSL.toStrict . Aeson.encode
