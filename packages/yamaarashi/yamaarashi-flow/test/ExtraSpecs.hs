{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : ExtraSpecs
-- Description : Modular test registry imported by Spec.hs
--
-- Standalone test modules (e.g., ContextSpec, SubdivideSpec, ProtoSpec)
-- register their Tasty 'TestTree's here with a single import + list entry
-- so task packets never need to patch monolithic Spec.hs.
module ExtraSpecs
  ( extraSpecs
  ) where

import Control.Exception (finally)
import Control.Monad (when)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BSL
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import System.Directory
  ( createDirectoryIfMissing
  , doesFileExist
  , getTemporaryDirectory
  , removeDirectoryRecursive
  , removeFile
  )
import System.FilePath ((</>))
import System.IO (hClose, openTempFile)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.Hedgehog (testProperty)
import Hedgehog (Property, assert, evalIO, property, withTests, (===))
import qualified Yamaarashi.Flow.PacketCodec as PacketCodec
import qualified Yamaarashi.Flow.PatchBlocks as PatchBlocks
import qualified Yamaarashi.Flow.Process as Proc
import qualified Yamaarashi.Flow.Router as Router
import ContextSpec (contextTests)

withSystemTempDirectory :: FilePath -> (FilePath -> IO a) -> IO a
withSystemTempDirectory prefix action = do
  tmp <- getTemporaryDirectory
  let dir = tmp </> ("yama-extra-" ++ prefix)
  createDirectoryIfMissing True dir
  finally (action dir) (removeDirectoryRecursive dir)

-- | Extension test groups appended to the root @yamaarashi-flow-test@ tree.
extraSpecs :: [TestTree]
extraSpecs =
  [ testGroup "TP-YAMA-PROTO-001 Protocol, Budgets & Discovery"
      [ testProperty "Repair prompt retains spec & guaranteeContract while DirectDiffPrompt omits packetRawYaml" prop_repair_retains_spec_direct_omits_yaml
      , testProperty "PatchBlocks applies CREATE/EDIT, rejects ambiguous/stubbing/empty-hunk, and rolls back atomically" prop_patch_blocks_and_rollback
      , testProperty "Router canonical model_id timeout dedup, 300s 429 cooldown, and dynamic T_step bounds" prop_router_dedup_cooldown_and_tstep
      , testProperty "3-level package discovery locates packages/yamaarashi/yamaarashi-flow" prop_three_level_package_discovery
      ]
  , testGroup "TP-YAMA-PROTO-002 Canonical Leases & No-Diff Classification"
      [ testProperty "level2_no_diff classifies UTAI_NO_DIFF/STUB with 300s cooldown and RoleSystem opens with block rule" prop_nodiff_classification_and_system_rule
      , testProperty "level2_timeout on kilo/X cools down BOTH kilo/X and openrouter/X via canonical_model_pool" prop_canonical_timeout_lease_cross_gateway
      ]
  , testGroup "TP-YAMA-CTX-001 Add Yamaarashi.Flow.Context (cabal hs-source-dirs discovery, slice seeds, sibling API crib) and ContextSpec" [contextTests]
  ]

mkProtoTestPacket :: PacketCodec.TaskPacket
mkProtoTestPacket = PacketCodec.TaskPacket
  { PacketCodec.packetId = "PKT-PROTO-TEST"
  , PacketCodec.packetTitle = "Proto Verification"
  , PacketCodec.packetDescription = "REQUIRED_API_SPEC_MARKER: export fooBar :: Int -> Int"
  , PacketCodec.packetPackages = ["yamaarashi-flow"]
  , PacketCodec.packetExecutor = "utai"
  , PacketCodec.packetRequestedExecutor = "utai"
  , PacketCodec.packetModel = Nothing
  , PacketCodec.packetSkills = []
  , PacketCodec.packetMaxTurns = Just 4
  , PacketCodec.packetRunBudget = Just 600
  , PacketCodec.packetMaxRepairAttempts = Just 3
  , PacketCodec.packetAllowMetered = False
  , PacketCodec.packetSeedFiles = []
  , PacketCodec.packetRepo = Just "/tmp/repo"
  , PacketCodec.packetRawYaml = "RAW_YAML_DUPLICATE_MARKER"
  , PacketCodec.packetGitStrategy = Nothing
  , PacketCodec.packetEphemeralPaths = []
  , PacketCodec.packetSchemaVersion = Nothing
  , PacketCodec.packetFilePath = Nothing
  , PacketCodec.packetAttachments = []
  , PacketCodec.packetVerificationCmds = ["cabal v2-test yamaarashi-flow"]
  , PacketCodec.packetPriority = 1
  , PacketCodec.packetPertMostLikely = 1
  , PacketCodec.packetDependsOn = []
  , PacketCodec.packetArcId = Just "ARC-PROTO"
  , PacketCodec.packetAssumeContract = ["Assumed invariant"]
  , PacketCodec.packetGuaranteeContract = ["GUARANTEE_CONTRACT_MARKER: deterministic output"]
  }

prop_repair_retains_spec_direct_omits_yaml :: Property
prop_repair_retains_spec_direct_omits_yaml = withTests 1 $ property $ do
  let pkt = mkProtoTestPacket
      direct = Proc.buildWorkerPromptWithMode Proc.DirectDiffPrompt pkt
      longErr = T.replicate 250 "compile error line; "
      repair = Proc.buildRepairPromptWithMode Proc.DirectDiffPrompt pkt longErr 2 3
  assert ("REQUIRED_API_SPEC_MARKER" `T.isInfixOf` direct)
  assert ("GUARANTEE_CONTRACT_MARKER" `T.isInfixOf` direct)
  assert (not ("RAW_YAML_DUPLICATE_MARKER" `T.isInfixOf` direct))
  assert ("REQUIRED_API_SPEC_MARKER" `T.isInfixOf` repair)
  assert ("GUARANTEE_CONTRACT_MARKER" `T.isInfixOf` repair)
  assert (not ("RAW_YAML_DUPLICATE_MARKER" `T.isInfixOf` repair))
  assert ("...[truncated]..." `T.isInfixOf` repair)
  let digest = Proc.formatPriorAttemptDigest ["src/Foo.hs"] longErr
  assert (BS.length (TE.encodeUtf8 digest) <= 1536)

prop_patch_blocks_and_rollback :: Property
prop_patch_blocks_and_rollback = withTests 1 $ property $ evalIO $
  withSystemTempDirectory "yama-patchblocks" $ \tmpDir -> do
    createDirectoryIfMissing True (tmpDir </> "src/Pkg")
    TIO.writeFile (tmpDir </> "src/Pkg/Existing.hs") $ T.unlines
      [ "module Pkg.Existing where"
      , "val :: Int"
      , "val = 1"
      , "dup :: Int"
      , "dup = 0"
      , "dup2 :: Int"
      , "dup2 = 0"
      ]
    -- Good CREATE + EDIT batch
    let validOutput = T.unlines
          [ "<<<CREATE src/Pkg/NewMod.hs>>>"
          , "module Pkg.NewMod (fn1, fn2, fn3) where"
          , "import Data.Text (Text)"
          , "fn1 :: Int -> Int"
          , "fn1 x = x + 1"
          , "fn2 :: Int -> Int"
          , "fn2 x = x + 2"
          , "fn3 :: Int -> Int"
          , "fn3 x = x + 3"
          , "fn4 :: Int -> Int"
          , "fn4 x = x + 4"
          , "fn5 :: Int -> Int"
          , "fn5 x = x + 5"
          , "fn6 :: Int -> Int"
          , "fn6 x = x + 6"
          , "fn7 :: Text -> Text"
          , "fn7 t = t"
          , "<<<END>>>"
          , "<<<EDIT src/Pkg/Existing.hs>>>"
          , "<<<SEARCH>>>"
          , "val :: Int"
          , "val = 1"
          , "<<<REPLACE>>>"
          , "val :: Int"
          , "val = 42"
          , "<<<END>>>"
          ]
    blks <- either (error . T.unpack) pure (PatchBlocks.parsePatchBlocks validOutput)
    res <- PatchBlocks.applyPatchBlocks tmpDir blks
    case res of
      Left err -> error ("Expected valid batch to apply, got: " ++ T.unpack err)
      Right rep -> do
        when (length (PatchBlocks.barTouchedFiles rep) /= 2) $ error "Expected 2 touched files"
        editedTxt <- TIO.readFile (tmpDir </> "src/Pkg/Existing.hs")
        when (not ("val = 42" `T.isInfixOf` editedTxt)) $ error "Expected EDIT replacement"

    -- Ambiguous match + atomic rollback must leave Existing.hs at val = 42 and remove RollbackNew.hs
    let partialBadOutput = T.unlines
          [ "<<<CREATE src/Pkg/RollbackNew.hs>>>"
          , "module Pkg.RollbackNew where"
          , "a1 :: Int -> Int\na1 x = x"
          , "a2 :: Int -> Int\na2 x = x"
          , "a3 :: Int -> Int\na3 x = x"
          , "a4 :: Int -> Int\na4 x = x"
          , "a5 :: Int -> Int\na5 x = x"
          , "a6 :: Int -> Int\na6 x = x"
          , "a7 :: Int -> Int\na7 x = x"
          , "a8 :: Int -> Int\na8 x = x"
          , "<<<END>>>"
          , "<<<EDIT src/Pkg/Existing.hs>>>"
          , "<<<SEARCH>>>"
          , "= 0"
          , "<<<REPLACE>>>"
          , "= 99"
          , "<<<END>>>"
          ]
    badBlks <- either (error . T.unpack) pure (PatchBlocks.parsePatchBlocks partialBadOutput)
    resBad <- PatchBlocks.applyPatchBlocks tmpDir badBlks
    case resBad of
      Right _ -> error "Expected ambiguous <<<SEARCH>>> failure"
      Left err -> when (not ("Ambiguous" `T.isInfixOf` err)) $ error ("Expected Ambiguous message: " ++ T.unpack err)
    rbExists <- doesFileExist (tmpDir </> "src/Pkg/RollbackNew.hs")
    when rbExists $ error "Atomic rollback failed to delete created file"

    -- Anti-stubbing checks: < 15 lines and @@ -0,0 +0,0 @@
    let stubOut = T.unlines
          [ "<<<CREATE src/Pkg/Stub.hs>>>"
          , "module Pkg.Stub where"
          , "x = 1"
          , "<<<END>>>"
          ]
    stubBlks <- either (error . T.unpack) pure (PatchBlocks.parsePatchBlocks stubOut)
    resStub <- PatchBlocks.applyPatchBlocks tmpDir stubBlks
    case resStub of
      Left err | "ANTI_STUB_REJECT" `T.isPrefixOf` err -> pure ()
      other -> error ("Expected ANTI_STUB_REJECT for short module, got: " ++ show other)
    when (not (PatchBlocks.hasEmptyUnifiedDiffHunk "--- /dev/null\n+++ b/Foo.hs\n@@ -0,0 +0,0 @@\n")) $
      error "Expected hasEmptyUnifiedDiffHunk True"

prop_router_dedup_cooldown_and_tstep :: Property
prop_router_dedup_cooldown_and_tstep = withTests 1 $ property $ do
  Router.canonicalModelId "kilo/nvidia/nemotron-3-ultra-550b-a55b:free"
    === Router.canonicalModelId "openrouter/nvidia/nemotron-3-ultra-550b-a55b:free"
  case Router.classifyThrottleError "openrouter" "m1" "openrouter:x" (Just 429) "429 rate limited" of
    Just (Router.Level2ModelPool "openrouter" "m1", dur, False, _) ->
      assert (dur >= 300)
    other -> annotateShowFail other
  Router.computeStepTimeoutSec "ollama" [10000, 12000, 15000] === 600
  Router.computeStepTimeoutSec "openrouter" [10000, 12000] === 120
  Router.computeStepTimeoutSec "openrouter" [5000, 6000, 8000] === 60
  Router.computeStepTimeoutSec "openrouter" [40000, 60000, 120000] === 240
  Router.computeStepTimeoutSec "openrouter" [40000, 50000, 60000] === 150
  where
    annotateShowFail v = error ("Unexpected throttle classification: " ++ show v)

prop_three_level_package_discovery :: Property
prop_three_level_package_discovery = withTests 1 $ property $ evalIO $ do
  withSystemTempDirectory "yama-pkg-disc" $ \tmpDir -> do
    let pkgDir = tmpDir </> "packages/yamaarashi/yamaarashi-flow"
    createDirectoryIfMissing True (pkgDir </> "src")
    TIO.writeFile (pkgDir </> "yamaarashi-flow.cabal") "name: yamaarashi-flow\n"
    found <- Proc.discoverPackageDirs tmpDir ["yamaarashi-flow"]
    when (found /= [pkgDir]) $ error ("Expected [" ++ pkgDir ++ "], got " ++ show found)

prop_nodiff_classification_and_system_rule :: Property
prop_nodiff_classification_and_system_rule = withTests 1 $ property $ do
  case Router.classifyThrottleError "openrouter" "m1" "openrouter:free" (Just 200) "UTAI_NO_DIFF: zero blocks" of
    Just (Router.Level2ModelPool "openrouter" "m1", dur, False, reason) -> do
      dur === 300
      assert ("level2_no_diff:" `T.isPrefixOf` reason)
    other -> error ("Expected level2_no_diff classification, got: " ++ show other)
  assert ("Begin your response immediately with" `T.isInfixOf` Proc.utaiDiffInstructions)

prop_canonical_timeout_lease_cross_gateway :: Property
prop_canonical_timeout_lease_cross_gateway = withTests 1 $ property $ evalIO $ do
  tmpDir <- getTemporaryDirectory
  (dbPath, h) <- openTempFile tmpDir "yama-canon-lease.sqlite3"
  hClose h
  flip finally (removeFile dbPath) $ do
    let catJson = BSL.fromStrict $ TE.encodeUtf8 $ T.unlines
          [ "{\"schema_version\":\"0.1.0\",\"results\":["
          , "  {\"gateway\":\"kilo\",\"model_id\":\"nvidia/nemotron-3.5-super-vl:free\",\"throttle_domain\":\"kilo:account\",\"context_length\":128000,\"is_free\":true,\"logs_for_training\":false,\"status\":\"PASS_TOOL\",\"latency_ms\":500,\"niche_priors\":{\"systems-typed\":0.7,\"tooling-plumbing\":0.7,\"docs-triage\":0.7}},"
          , "  {\"gateway\":\"openrouter\",\"model_id\":\"nvidia/nemotron-3.5-super-vl:free\",\"throttle_domain\":\"openrouter:free\",\"context_length\":128000,\"is_free\":true,\"logs_for_training\":false,\"status\":\"PASS_TOOL\",\"latency_ms\":600,\"niche_priors\":{\"systems-typed\":0.7,\"tooling-plumbing\":0.7,\"docs-triage\":0.7}},"
          , "  {\"gateway\":\"openrouter\",\"model_id\":\"baidu/ernie-5.5-flash-preview:free\",\"throttle_domain\":\"openrouter:free\",\"context_length\":128000,\"is_free\":true,\"logs_for_training\":false,\"status\":\"PASS_TOOL\",\"latency_ms\":700,\"niche_priors\":{\"systems-typed\":0.65,\"tooling-plumbing\":0.65,\"docs-triage\":0.65}}"
          , "]}"
          ]
    _ <- Router.importCatalogBytes dbPath catJson
    Router.recordThrottleEvent dbPath (Router.Level2ModelPool "kilo" "nvidia/nemotron-3.5-super-vl:free") 600 False "level2_timeout:nvidia/nemotron-3.5-super-vl:free"
    cands <- Router.selectCandidates dbPath Router.NicheSystemsTyped False False
    let gwIds = [ Router.ccGateway (Router.scCandidate s) <> "/" <> Router.ccModelId (Router.scCandidate s) | s <- cands ]
    when ("kilo/nvidia/nemotron-3.5-super-vl:free" `elem` gwIds) $
      error ("Expected kilo alias excluded, got: " ++ show gwIds)
    when ("openrouter/nvidia/nemotron-3.5-super-vl:free" `elem` gwIds) $
      error ("Expected openrouter alias excluded via canonical_model_pool, got: " ++ show gwIds)
    when (not ("openrouter/baidu/ernie-5.5-flash-preview:free" `elem` gwIds)) $
      error ("Expected ernie-5.5 to remain eligible, got: " ++ show gwIds)
