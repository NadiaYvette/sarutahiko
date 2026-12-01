{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Module: Yamaarashi.Daemon.Lease
-- Description: Passive provider quota lease tracking, systemd-run timer formatting, and triage batching
module Yamaarashi.Daemon.Lease
  ( LeaseState (..)
  , ParkPlan (..)
  , recordRateLimitMeta
  , setManualResumeAt
  , recordTriageDigest
  , planGracefulPark
  , renderSystemdWakeupArgs
  , armOneShotWakeup
  , listLeases
  , computeNextMidnightPT
  ) where

import Data.Aeson (encode, object, (.=))
import qualified Data.ByteString.Lazy as BSL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time.Calendar (addDays)
import Data.Time.Clock
  ( UTCTime (..)
  , getCurrentTime
  , secondsToDiffTime
  )
import Data.Time.Clock.POSIX (posixSecondsToUTCTime, utcTimeToPOSIXSeconds)
import Data.Time.Format (defaultTimeLocale, formatTime)
import qualified Database.SQLite3 as SQLite
import System.Directory (createDirectoryIfMissing)
import System.Exit (ExitCode)
import System.FilePath (takeDirectory, (</>))
import qualified System.Process as Process
import Yamaarashi.Daemon.Store
  ( NodeState (..)
  , PacketRecord (..)
  , setPacketState
  , withStoreDb
  )

-- | Passive lease state captured from provider headers or operator commands.
data LeaseState = LeaseState
  { lsProvider          :: !Text
  , lsRemainingReq      :: !Int
  , lsResetEpoch        :: !Int64
  , lsBackoffUntilEpoch :: !Int64
  , lsUpdatedAt         :: !Text
  } deriving stock (Eq, Show)

-- | Coast-to-stop park plan determined from blackboard ready items and active provider leases.
data ParkPlan
  = KeepRunning
  | ParkUntil !UTCTime
  | IdleShutdown
  deriving stock (Eq, Show)

-- | Compute next Pacific Time midnight (08:00 UTC).
-- AI Studio resets daily quota at midnight PT (UTC-8).
computeNextMidnightPT :: UTCTime -> UTCTime
computeNextMidnightPT (UTCTime day diff) =
  let eightHours = secondsToDiffTime (8 * 3600)
  in if diff < eightHours
       then UTCTime day eightHours
       else UTCTime (addDays 1 day) eightHours

-- | Record passive rate limit metadata into the persistent SQLite lease table (zero polling).
recordRateLimitMeta
  :: FilePath
  -> Text
  -> Maybe Int    -- ^ Optional Retry-After duration in seconds
  -> Maybe Int    -- ^ Optional x-ratelimit-remaining count
  -> IO LeaseState
recordRateLimitMeta dbPath provider mRetryAfter mRemaining = withStoreDb dbPath $ \db -> do
  nowUtc <- getCurrentTime
  let nowEpoch = floor (utcTimeToPOSIXSeconds nowUtc) :: Int64
      remReq = maybe 0 id mRemaining

      (resetEp, backoffEp) = case mRetryAfter of
        Just s | s > 0 ->
          let ep = nowEpoch + fromIntegral s
          in (ep, ep)
        _ ->
          if (provider == "ai_studio" || provider == "ai-studio" || provider == "gemini") && mRemaining == Just 0
            then
              let nextPT = computeNextMidnightPT nowUtc
                  ep = floor (utcTimeToPOSIXSeconds nextPT)
              in (ep, ep)
            else (nowEpoch, nowEpoch)

  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS provider_leases (\
    \  provider TEXT PRIMARY KEY,\
    \  remaining_req INT NOT NULL DEFAULT 0,\
    \  reset_epoch INT NOT NULL DEFAULT 0,\
    \  backoff_until_epoch INT NOT NULL DEFAULT 0,\
    \  updated_at TEXT DEFAULT CURRENT_TIMESTAMP\
    \);"

  stmt <- SQLite.prepare db
    "INSERT INTO provider_leases (provider, remaining_req, reset_epoch, backoff_until_epoch, updated_at) \
    \VALUES (?, ?, ?, ?, CURRENT_TIMESTAMP) \
    \ON CONFLICT(provider) DO UPDATE SET \
    \  remaining_req = excluded.remaining_req, \
    \  reset_epoch = excluded.reset_epoch, \
    \  backoff_until_epoch = excluded.backoff_until_epoch, \
    \  updated_at = CURRENT_TIMESTAMP;"
  SQLite.bind stmt
    [ SQLite.SQLText provider
    , SQLite.SQLInteger (fromIntegral remReq)
    , SQLite.SQLInteger resetEp
    , SQLite.SQLInteger backoffEp
    ]
  _ <- SQLite.step stmt
  SQLite.finalize stmt

  let ts = T.pack (formatTime defaultTimeLocale "%Y-%m-%d %H:%M:%S" nowUtc)
  pure LeaseState
    { lsProvider          = provider
    , lsRemainingReq      = remReq
    , lsResetEpoch        = resetEp
    , lsBackoffUntilEpoch = backoffEp
    , lsUpdatedAt         = ts
    }

-- | Set an explicit operator resume timestamp.
setManualResumeAt :: FilePath -> Text -> UTCTime -> IO ()
setManualResumeAt dbPath provider resumeUtc = withStoreDb dbPath $ \db -> do
  let resumeEpoch = floor (utcTimeToPOSIXSeconds resumeUtc) :: Int64
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS provider_leases (\
    \  provider TEXT PRIMARY KEY,\
    \  remaining_req INT NOT NULL DEFAULT 0,\
    \  reset_epoch INT NOT NULL DEFAULT 0,\
    \  backoff_until_epoch INT NOT NULL DEFAULT 0,\
    \  updated_at TEXT DEFAULT CURRENT_TIMESTAMP\
    \);"

  stmt <- SQLite.prepare db
    "INSERT INTO provider_leases (provider, remaining_req, reset_epoch, backoff_until_epoch, updated_at) \
    \VALUES (?, 1, ?, ?, CURRENT_TIMESTAMP) \
    \ON CONFLICT(provider) DO UPDATE SET \
    \  backoff_until_epoch = excluded.backoff_until_epoch, \
    \  reset_epoch = excluded.reset_epoch, \
    \  updated_at = CURRENT_TIMESTAMP;"
  SQLite.bind stmt
    [ SQLite.SQLText provider
    , SQLite.SQLInteger resumeEpoch
    , SQLite.SQLInteger resumeEpoch
    ]
  _ <- SQLite.step stmt
  SQLite.finalize stmt

-- | Batches a failed packet digest into .yamaarashi/triage-inbox/<packetId>.json and marks the packet StateBlockedTriage.
recordTriageDigest
  :: FilePath       -- ^ Database path
  -> Text           -- ^ Packet ID
  -> Text           -- ^ Failing verification gate
  -> [Text]         -- ^ Last 30 lines of stderr
  -> [FilePath]     -- ^ Touched files
  -> Text           -- ^ Mutant survival / coverage summary
  -> IO FilePath
recordTriageDigest dbPath pId gate stderrLines touched mutantSum = do
  let repoRoot = takeDirectory (takeDirectory dbPath)
      inboxDir = repoRoot </> ".yamaarashi" </> "triage-inbox"
      jsonPath = inboxDir </> (T.unpack pId ++ ".json")

  createDirectoryIfMissing True inboxDir

  let digestVal = object
        [ "packetId"      .= pId
        , "failingGate"   .= gate
        , "lastStderr"    .= stderrLines
        , "touchedFiles"  .= touched
        , "mutantSummary" .= mutantSum
        ]
  BSL.writeFile jsonPath (encode digestVal)

  setPacketState dbPath pId StateBlockedTriage
  pure jsonPath

-- | Plan coast-to-stop parking state from candidate ready packets and active provider leases.
planGracefulPark :: [PacketRecord] -> [LeaseState] -> UTCTime -> ParkPlan
planGracefulPark readyPackets leases nowUtc
  | null readyPackets = IdleShutdown
  | otherwise =
      let nowEpoch = floor (utcTimeToPOSIXSeconds nowUtc) :: Int64
          backedOff = filter (\l -> lsBackoffUntilEpoch l > nowEpoch) leases
      in if null backedOff
           then KeepRunning
           else
             let earliestWakeup = minimum (map lsBackoffUntilEpoch backedOff)
                 wakeUtc = posixSecondsToUTCTime (fromIntegral earliestWakeup)
             in ParkUntil wakeUtc

-- | Build exact systemd-run --user argument vector with zero polling.
renderSystemdWakeupArgs :: Text -> UTCTime -> [String]
renderSystemdWakeupArgs unitPrefix utc =
  let tsStr = formatTime defaultTimeLocale "%s" utc
      calStr = formatTime defaultTimeLocale "%Y-%m-%d %H:%M:%S UTC" utc
      unitName = if T.null unitPrefix
                   then "yamaarashi-resume-" ++ tsStr
                   else T.unpack unitPrefix ++ "-" ++ tsStr
  in [ "--user"
     , "--unit=" ++ unitName
     , "--on-calendar=" ++ calStr
     , "--"
     , "yamaarashi"
     , "daemon"
     , "--once"
     ]

-- | Arm a one-shot systemd timer.
armOneShotWakeup :: Text -> UTCTime -> IO ExitCode
armOneShotWakeup unitPrefix utc =
  Process.rawSystem "systemd-run" (renderSystemdWakeupArgs unitPrefix utc)

-- | List all active leases in the database.
listLeases :: FilePath -> IO [LeaseState]
listLeases dbPath = withStoreDb dbPath $ \db -> do
  SQLite.exec db
    "CREATE TABLE IF NOT EXISTS provider_leases (\
    \  provider TEXT PRIMARY KEY,\
    \  remaining_req INT NOT NULL DEFAULT 0,\
    \  reset_epoch INT NOT NULL DEFAULT 0,\
    \  backoff_until_epoch INT NOT NULL DEFAULT 0,\
    \  updated_at TEXT DEFAULT CURRENT_TIMESTAMP\
    \);"
  stmt <- SQLite.prepare db
    "SELECT provider, remaining_req, reset_epoch, backoff_until_epoch, updated_at FROM provider_leases;"
  go stmt []
  where
    go stmt acc = SQLite.step stmt >>= \case
      SQLite.Row -> do
        p    <- SQLite.column stmt 0 >>= extractText
        remR <- SQLite.column stmt 1 >>= extractInt
        rEp  <- SQLite.column stmt 2 >>= extractInt64
        bEp  <- SQLite.column stmt 3 >>= extractInt64
        upd  <- SQLite.column stmt 4 >>= extractText
        let l = LeaseState p remR rEp bEp upd
        go stmt (l : acc)
      SQLite.Done -> do
        SQLite.finalize stmt
        pure (reverse acc)

extractText :: SQLite.SQLData -> IO Text
extractText = \case
  SQLite.SQLText t -> pure t
  _                -> pure ""

extractInt :: SQLite.SQLData -> IO Int
extractInt = \case
  SQLite.SQLInteger n -> pure (fromIntegral n)
  _                   -> pure 0

extractInt64 :: SQLite.SQLData -> IO Int64
extractInt64 = \case
  SQLite.SQLInteger n -> pure n
  _                   -> pure 0
