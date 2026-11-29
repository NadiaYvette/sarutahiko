{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}

-- | Module: Yamaarashi.Sandbox.Bwrap
-- Description: Bubblewrap read-only host cage, systemd scope slice limits, and dynamic MPL governor
module Yamaarashi.Sandbox.Bwrap
  ( BwrapConfig (..)
  , defaultBwrapConfig
  , ResourceSnapshot (..)
  , AdmissionDecision (..)
  , buildBwrapArgs
  , buildSystemdScopeArgs
  , buildSystemdScopeWrapper
  , queryResourceGovernor
  , decideAdmission
  , resolveBwrapConfig
  , runInBwrapCage
  ) where

import Control.Exception (SomeException, try)
import Control.Monad (filterM)
import Data.Aeson
  ( FromJSON (..)
  , ToJSON (..)
  , eitherDecodeStrict'
  , object
  , withObject
  , (.!=)
  , (.:?)
  , (.=)
  )
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import GHC.Generics (Generic)
import System.Directory
  ( createDirectoryIfMissing
  , doesDirectoryExist
  , doesFileExist
  , findExecutable
  , getHomeDirectory
  )
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import qualified System.Process as Process
import Yamaarashi.Daemon.PowerAndWAL
  ( BatteryState (..)
  , PowerPolicy (..)
  , determinePowerPolicy
  )
import Yamaarashi.Sandbox.Airgap (scrubEnvironment)

-- | Configuration for bubblewrap host isolation cage.
data BwrapConfig = BwrapConfig
  { bwWorktreeDir     :: !FilePath
  , bwTmpDir          :: !FilePath
  , bwExtraRwPaths    :: ![FilePath]
  , bwMaskedPaths     :: ![FilePath]
  , bwMemoryHigh      :: !Text
  , bwMemorySwapMax   :: !Text
  , bwAllowedCpus     :: !(Maybe Text)
  , bwUseSystemdSlice :: !Bool
  , bwAllowNetwork    :: !Bool
  } deriving stock (Eq, Show, Generic)

-- | Sensible defaults for bubblewrap cage.
defaultBwrapConfig :: FilePath -> BwrapConfig
defaultBwrapConfig wtDir = BwrapConfig
  { bwWorktreeDir     = wtDir
  , bwTmpDir          = "/var/tmp/nadiverse-build"
  , bwExtraRwPaths    = ["~/.cabal", "~/.cache/cabal"]
  , bwMaskedPaths     = ["~/.gemini", "~/.config/kioku", "~/.ssh", "~/.gnupg"]
  , bwMemoryHigh      = "36G"
  , bwMemorySwapMax   = "0"
  , bwAllowedCpus     = Nothing
  , bwUseSystemdSlice = False
  , bwAllowNetwork    = False
  }

-- | Snapshot decoded from nadiverse-resource-gov --json.
data ResourceSnapshot = ResourceSnapshot
  { rsMpl            :: !Int
  , rsPauseSpawning  :: !Bool
  , rsPauseReason    :: !Text
  , rsMemAvailableKb :: !Int64
  , rsPswpoutDelta   :: !Int64
  , rsPsiSomeAvg10   :: !Double
  , rsPsiFullAvg10   :: !Double
  , rsAllowedCpus    :: !Text
  } deriving stock (Eq, Show, Generic)

instance FromJSON ResourceSnapshot where
  parseJSON = withObject "ResourceSnapshot" $ \o -> ResourceSnapshot
    <$> o .:? "mpl" .!= 1
    <*> o .:? "pauseSpawning" .!= False
    <*> o .:? "pauseReason" .!= ""
    <*> o .:? "memAvailableKb" .!= 0
    <*> o .:? "pswpoutDelta" .!= 0
    <*> o .:? "psiSomeAvg10" .!= 0.0
    <*> o .:? "psiFullAvg10" .!= 0.0
    <*> o .:? "allowedCpus" .!= ""

instance ToJSON ResourceSnapshot where
  toJSON rs = object
    [ "mpl"            .= rsMpl rs
    , "pauseSpawning"  .= rsPauseSpawning rs
    , "pauseReason"    .= rsPauseReason rs
    , "memAvailableKb" .= rsMemAvailableKb rs
    , "pswpoutDelta"   .= rsPswpoutDelta rs
    , "psiSomeAvg10"   .= rsPsiSomeAvg10 rs
    , "psiFullAvg10"   .= rsPsiFullAvg10 rs
    , "allowedCpus"    .= rsAllowedCpus rs
    ]

-- | Decision on whether to admit, defer, or halt a new sandbox execution slot.
data AdmissionDecision
  = AdmitSlot
      { adEffectiveMpl :: !Int
      , adAllowedCpus  :: !Text
      , adTmpDir       :: !FilePath
      }
  | DeferSpawn !Text
  | HardCheckpoint !Text
  deriving stock (Eq, Show, Generic)

-- | Evaluate admission against host governor report and battery telemetry.
decideAdmission :: Int -> BatteryState -> ResourceSnapshot -> Int -> AdmissionDecision
decideAdmission userCap batState snap activeWorkers =
  case determinePowerPolicy batState of
    PolicyHardCheckpoint ->
      HardCheckpoint "BAT0 <= 7% discharging: hard checkpoint required"
    PolicySoftThrottle ->
      DeferSpawn "BAT0 <= 15% discharging: soft throttle active, pause new spawns"
    PolicyNormal ->
      if rsPauseSpawning snap
        then DeferSpawn ("Governor pause: " <> rsPauseReason snap)
        else
          let effMpl = max 1 (min userCap (rsMpl snap))
          in if activeWorkers >= effMpl
               then DeferSpawn ("Active workers (" <> T.pack (show activeWorkers) <> ") >= effective MPL (" <> T.pack (show effMpl) <> ")")
               else AdmitSlot effMpl (rsAllowedCpus snap) "/var/tmp/nadiverse-build"

-- | Pure argument builder for bubblewrap.
buildBwrapArgs :: BwrapConfig -> FilePath -> [String] -> [String]
buildBwrapArgs cfg workDir cmd =
  let baseArgs =
        [ "--ro-bind", "/", "/"
        , "--dev", "/dev"
        , "--proc", "/proc"
        , "--tmpfs", "/tmp"
        , "--die-with-parent"
        ]
      maskArgs = concatMap (\p -> ["--tmpfs", p]) (bwMaskedPaths cfg)
      rwArgs = concatMap (\p -> ["--bind", p, p]) (bwExtraRwPaths cfg)
      wtArgs =
        [ "--bind", bwWorktreeDir cfg, bwWorktreeDir cfg
        , "--bind", bwTmpDir cfg, bwTmpDir cfg
        , "--chdir", workDir
        , "--setenv", "TMPDIR", bwTmpDir cfg
        ]
      netArgs = if bwAllowNetwork cfg then [] else ["--unshare-net"]
  in baseArgs ++ maskArgs ++ rwArgs ++ wtArgs ++ netArgs ++ ["--"] ++ cmd

-- | Pure argument builder wrapping bwrap invocation in systemd-run --scope.
buildSystemdScopeArgs :: BwrapConfig -> FilePath -> [String] -> [String]
buildSystemdScopeArgs cfg workDir cmd =
  let bwrapArgs = buildBwrapArgs cfg workDir cmd
      baseScope =
        [ "--user"
        , "--scope"
        , "--quiet"
        , "--slice=builds.slice"
        , "-p"
        , "MemoryHigh=" ++ T.unpack (bwMemoryHigh cfg)
        , "-p"
        , "MemorySwapMax=" ++ T.unpack (bwMemorySwapMax cfg)
        ]
      cpuArgs = case bwAllowedCpus cfg of
        Just cpus | not (T.null cpus) -> ["-p", "AllowedCPUs=" ++ T.unpack cpus]
        _                             -> []
  in baseScope ++ cpuArgs ++ ["--", "bwrap"] ++ bwrapArgs

-- | Pure argument builder wrapping any command invocation in systemd-run --scope.
buildSystemdScopeWrapper :: BwrapConfig -> [String] -> [String]
buildSystemdScopeWrapper cfg cmd =
  let baseScope =
        [ "--user"
        , "--scope"
        , "--quiet"
        , "--slice=builds.slice"
        , "-p"
        , "MemoryHigh=" ++ T.unpack (bwMemoryHigh cfg)
        , "-p"
        , "MemorySwapMax=" ++ T.unpack (bwMemorySwapMax cfg)
        ]
      cpuArgs = case bwAllowedCpus cfg of
        Just cpus | not (T.null cpus) -> ["-p", "AllowedCPUs=" ++ T.unpack cpus]
        _                             -> []
  in baseScope ++ cpuArgs ++ ["--"] ++ cmd

-- | Query nadiverse-resource-gov for host resource snapshot.
queryResourceGovernor :: Maybe Text -> IO (Either Text ResourceSnapshot)
queryResourceGovernor mMode = do
  mBin <- findExecutable "nadiverse-resource-gov"
  binPath <- case mBin of
    Just p  -> pure p
    Nothing -> do
      home <- getHomeDirectory
      let fallback = home </> ".local" </> "bin" </> "nadiverse-resource-gov"
      ex <- doesFileExist fallback
      pure (if ex then fallback else "nadiverse-resource-gov")

  let modeArg = case mMode of
        Just m  -> ["--mode=" ++ T.unpack m, "--json"]
        Nothing -> ["--json"]
  res <- try (Process.readProcessWithExitCode binPath modeArg "") :: IO (Either SomeException (ExitCode, String, String))
  case res of
    Left ex -> pure (Left ("Failed to execute nadiverse-resource-gov: " <> T.pack (show ex)))
    Right (ExitFailure rc, _, err) ->
      pure (Left ("nadiverse-resource-gov failed with exit code " <> T.pack (show rc) <> ": " <> T.pack err))
    Right (ExitSuccess, out, _) ->
      case eitherDecodeStrict' (TE.encodeUtf8 (T.pack out)) of
        Left err   -> pure (Left ("Failed to parse governor JSON: " <> T.pack err))
        Right snap -> pure (Right snap)

-- | Resolve ~ to HOME and filter out paths that do not physically exist on the host.
resolveBwrapConfig :: BwrapConfig -> IO BwrapConfig
resolveBwrapConfig cfg = do
  home <- getHomeDirectory
  let expand ('~':'/':rest) = home </> rest
      expand "~"           = home
      expand p             = p
      filterExisting paths = filterM (\p -> do
        d <- doesDirectoryExist p
        f <- doesFileExist p
        pure (d || f)
        ) (map expand paths)
  masked <- filterExisting (bwMaskedPaths cfg)
  extraRw <- filterExisting (bwExtraRwPaths cfg)
  pure cfg
    { bwWorktreeDir  = expand (bwWorktreeDir cfg)
    , bwTmpDir       = expand (bwTmpDir cfg)
    , bwMaskedPaths  = masked
    , bwExtraRwPaths = extraRw
    }

-- | Execute a command inside the bubblewrap host cage.
runInBwrapCage :: BwrapConfig -> FilePath -> [String] -> IO (ExitCode, Text, Text)
runInBwrapCage rawCfg workDir cmd = do
  cfg <- resolveBwrapConfig rawCfg
  createDirectoryIfMissing True (bwTmpDir cfg)
  mBwrap <- findExecutable "bwrap"
  case mBwrap of
    Nothing ->
      pure (ExitFailure 127, "", "bwrap: executable not found on PATH or host")
    Just _ -> do
      let (prog, args) = if bwUseSystemdSlice cfg
            then ("systemd-run", buildSystemdScopeArgs cfg workDir cmd)
            else ("bwrap", buildBwrapArgs cfg workDir cmd)
      rawEnv <- getEnvironment
      let cleanEnv = scrubEnvironment (bwWorktreeDir cfg) rawEnv
          procSpec = (Process.proc prog args)
            { Process.env = Just cleanEnv
            , Process.cwd = Just workDir
            }
      (rc, sout, serr) <- Process.readCreateProcessWithExitCode procSpec ""
      pure (rc, T.pack sout, T.pack serr)
