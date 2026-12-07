{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- |
-- Module      : Yamaarashi.Flow.Process
-- Description : Bounded POSIX process-group execution and safe diff application
--
-- Runs child subprocesses with closed stdin, OS process-group isolation
-- ('setCreateGroup True'), finite step timeouts, and cooperative abort
-- signals ('SIGTERM' -> 3s grace -> 'SIGKILL' across the full @-pgid@).
module Yamaarashi.Flow.Process
  ( BoundedProcResult (..)
  , noAbortVar
  , terminateProcessGroup
  , runBoundedProc
  , trimErrorOutput
  , splitSections
  , sectionTarget
  , normalizeSectionPaths
  , applyDiffSection
  , rollbackDiffSection
  , PromptMode (..)
  , utaiDiffInstructions
  , utaiMessages
  , buildWorkerPrompt
  , buildWorkerPromptWithMode
  , buildRepairPrompt
  , buildRepairPromptWithMode
  , trimDigestBytes
  , formatPriorAttemptDigest
  , discoverPackageDirs
  ) where

import Control.Concurrent
  ( MVar
  , forkFinally
  , forkIO
  , killThread
  , newEmptyMVar
  , takeMVar
  , threadDelay
  , tryPutMVar
  )
import Control.Concurrent.STM
  ( TVar
  , atomically
  , newTVarIO
  , readTVar
  , readTVarIO
  , retry
  )
import Control.Exception (SomeException, bracket, mask, onException, try)
import Control.Monad (forM, void)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BSL
import Data.List (isSuffixOf, nub)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TEE
import qualified Data.Text.IO as TIO
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.Exit (ExitCode (..))
import System.FilePath (takeFileName, (</>))
import System.Posix.Signals
  ( nullSignal
  , sigKILL
  , sigTERM
  , signalProcessGroup
  )
import System.Posix.Types (CPid (..))
import System.Process.Typed
  ( Process
  , ProcessConfig
  , byteStringOutput
  , closed
  , getExitCode
  , getPid
  , getStderr
  , getStdout
  , proc
  , setCreateGroup
  , setStderr
  , setStdin
  , setStdout
  , setWorkingDir
  , startProcess
  , stopProcess
  , waitExitCode
  )
import System.Timeout (timeout)
import Utai (Message (..), Role (..))
import Yamaarashi.Flow.PacketCodec (TaskPacket (..))

-- | Outcome of running a bounded child process group.
data BoundedProcResult
  = ProcExited !ExitCode !BSL.ByteString !BSL.ByteString
  | ProcTimedOut !Int
  | ProcAborted !Text
  deriving (Eq, Show)

-- | Convenience helper constructing an inactive abort signal 'TVar'.
noAbortVar :: IO (TVar (Maybe Text))
noAbortVar = newTVarIO Nothing

-- | Send @SIGTERM@ to an entire OS process group, wait up to 3 seconds for all
-- processes in the group to vanish, and escalate to @SIGKILL@ if any remain.
terminateProcessGroup :: Maybe CPid -> IO ()
terminateProcessGroup Nothing = pure ()
terminateProcessGroup (Just (CPid cpid))
  | cpid <= 1 = pure ()
  | otherwise = do
      let pgid = fromIntegral cpid
      _ <- try @SomeException (signalProcessGroup sigTERM pgid)
      let waitGone 0 = do
            _ <- try @SomeException (signalProcessGroup sigKILL pgid)
            pure ()
          waitGone n = do
            alive <- try @SomeException (signalProcessGroup nullSignal pgid)
            case alive of
              Left _  -> pure ()
              Right _ -> threadDelay 100000 >> waitGone (n - 1)
      waitGone (30 :: Int)

-- | Ensure cleanup even if an async exception arrives while waiting.
cleanupProcessHandle :: Process stdin stdout stderr -> IO ()
cleanupProcessHandle p = do
  mPid <- getPid p
  mEc <- getExitCode p
  case mEc of
    Just _  -> pure ()
    Nothing -> do
      terminateProcessGroup mPid
      _ <- try @SomeException (stopProcess p)
      pure ()

-- | Execute any external command in its own OS process group with closed @stdin@,
-- captured @stdout@/@stderr@, a finite @timeoutSec@ wall clock limit, and
-- immediate racing against @abortVar@.
runBoundedProc
  :: TVar (Maybe Text)
  -> Int
  -> ProcessConfig stdin stdoutIgnored stderrIgnored
  -> IO BoundedProcResult
runBoundedProc abortVar timeoutSec rawCfg = do
  preAbort <- readTVarIO abortVar
  case preAbort of
    Just reason -> pure (ProcAborted reason)
    Nothing -> do
      let boundedSec = max 1 timeoutSec
          cfg = setCreateGroup True
              $ setStdin closed
              $ setStdout byteStringOutput
              $ setStderr byteStringOutput
              $ rawCfg
      doneMVar <- newEmptyMVar :: IO (MVarOutcome)
      bracket (startProcess cfg) cleanupProcessHandle $ \p -> mask $ \restore -> do
        exitTid <- forkFinally (waitExitCode p) $ \case
          Left _   -> void (tryPutMVar doneMVar OutPipeOrError)
          Right ec -> void (tryPutMVar doneMVar (OutExited ec))
        abortTid <- forkIO $ do
          reason <- atomically $ do
            mR <- readTVar abortVar
            case mR of
              Just r  -> pure r
              Nothing -> retry
          void (tryPutMVar doneMVar (OutAborted reason))
        timeoutTid <- forkIO $ do
          threadDelay (boundedSec * 1000000)
          void (tryPutMVar doneMVar (OutTimedOut boundedSec))
        let killWatchers = do
              killThread abortTid
              killThread timeoutTid
              killThread exitTid
        restore (takeMVar doneMVar) `onException` (killWatchers >> cleanupProcessHandle p) >>= \case
          OutExited ec -> do
            killWatchers
            mStreams <- timeout 2000000 $ atomically ((,) <$> getStdout p <*> getStderr p)
            case mStreams of
              Just (outBs, errBs) -> pure (ProcExited ec outBs errBs)
              Nothing -> do
                mPid <- getPid p
                terminateProcessGroup mPid
                pure (ProcExited ec BSL.empty BSL.empty)
          OutPipeOrError -> do
            killWatchers
            mPid <- getPid p
            terminateProcessGroup mPid
            pure (ProcExited (ExitFailure 1) BSL.empty "Process wait failed")
          OutAborted reason -> do
            killWatchers
            mPid <- getPid p
            terminateProcessGroup mPid
            _ <- timeout 1000000 (waitExitCode p)
            pure (ProcAborted reason)
          OutTimedOut sec -> do
            killWatchers
            mPid <- getPid p
            terminateProcessGroup mPid
            _ <- timeout 1000000 (waitExitCode p)
            pure (ProcTimedOut sec)

data Outcome
  = OutExited !ExitCode
  | OutPipeOrError
  | OutAborted !Text
  | OutTimedOut !Int

type MVarOutcome = MVar Outcome

-- | Trim excessively long error outputs to avoid blowing up prompt budgets.
trimErrorOutput :: Text -> Text
trimErrorOutput txt =
  let lns = T.lines txt
  in if length lns > 200
       then T.unlines
         ( take 40 lns
         ++ ["\n... [truncated " <> T.pack (show (length lns - 200)) <> " lines of build output] ...\n"]
         ++ drop (length lns - 160) lns
         )
       else txt

-- | Split a sanitized diff block into per-file sections.
splitSections :: Text -> [Text]
splitSections txt = go (T.lines txt)
  where
    isStart l = "--- " `T.isPrefixOf` l || "diff --git " `T.isPrefixOf` l
    go [] = []
    go (l:ls)
      | isStart l =
          let (raw, more) = span (not . isStart) ls
              body = reverse (dropWhile T.null (reverse raw))
          in T.unlines (l : body) : go more
      | otherwise = go ls

-- | Target path of a diff section, for error messages.
sectionTarget :: Text -> Text
sectionTarget txt = go (T.lines txt)
  where
    go [] = "<unknown file>"
    go (l:rest)
      | "+++ " `T.isPrefixOf` l =
          let p = T.strip (T.drop 4 l)
              p1 = if "a/" `T.isPrefixOf` p || "b/" `T.isPrefixOf` p then T.drop 2 p else p
          in if T.null p1 then go rest else p1
      | otherwise = go rest

-- | Normalize shortened diff paths to matching files inside the worktree.
normalizeSectionPaths :: TVar (Maybe Text) -> FilePath -> Text -> IO Text
normalizeSectionPaths abortVar wtDir section = do
  let ls = T.lines section
      target = sectionTarget section
      isNewFile = any (T.isPrefixOf "--- /dev/null") ls
  if target == "<unknown file>" || isNewFile
    then pure section
    else do
      exists <- doesFileExist (wtDir </> T.unpack target)
      if exists
        then pure section
        else do
          candidates <- findBySuffix wtDir target
          case candidates of
            [cand]   -> pure (rewritePaths target cand section)
            (cand:_) -> pure (rewritePaths target cand section)
            _        -> pure section
  where
    findBySuffix root suffix = do
      res <- runBoundedProc abortVar 30
        (proc "find" [root, "(", "-name", ".git", "-o", "-name", "dist-newstyle", ")", "-prune", "-o", "-type", "f", "-name", takeFileName (T.unpack suffix), "-print"])
      let outBs = case res of
            ProcExited _ o _ -> o
            _                -> BSL.empty
          out = TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict outBs)
          normRoot = reverse $ dropWhile (== '/') $ reverse root
          prefix = T.pack (normRoot ++ "/")
          rawCands = [ T.strip (T.drop (T.length prefix) l) | l <- T.lines out, T.isPrefixOf prefix l ]
          exactSuffix = if "/" `T.isPrefixOf` suffix then suffix else "/" <> suffix
          filtered = filter (\c -> T.isSuffixOf exactSuffix ("/" <> c)) rawCands
      pure (if null filtered then rawCands else filtered)
    rewritePaths old new txt = T.unlines (map rewrite (T.lines txt))
      where
        rewrite l
          | "--- " `T.isPrefixOf` l = rewriteOne "--- " l
          | "+++ " `T.isPrefixOf` l = rewriteOne "+++ " l
          | otherwise = l
        rewriteOne marker l =
          let p = T.strip (T.drop 4 l)
              (prefix, stripped) = if "a/" `T.isPrefixOf` p || "b/" `T.isPrefixOf` p
                                    then (T.take 2 p, T.drop 2 p) else ("", p)
          in if stripped == old then marker <> prefix <> new else l

-- | Apply one per-file diff section safely using bounded subprocesses.
-- Critically, GNU @patch@ receives @-i \<patchFile\>@ with closed @stdin@
-- so malformed patches fail immediately instead of blocking on fd 0.
applyDiffSection
  :: TVar (Maybe Text)
  -> FilePath
  -> FilePath
  -> Text
  -> IO (Either (Text, Text) (FilePath, (FilePath, Maybe FilePath)))
applyDiffSection abortVar wtDir patchFile section = do
  TIO.writeFile patchFile section
  let hasAbPrefix = any (\l -> "--- a/" `T.isPrefixOf` l || "+++ b/" `T.isPrefixOf` l) (T.lines section)
      appliers :: [(FilePath, Maybe FilePath)]
      appliers = if hasAbPrefix
        then [("git", Nothing), ("git", Just "-p0"), ("patch", Just "-p1"), ("patch", Just "-p0")]
        else [("git", Just "-p0"), ("git", Nothing), ("patch", Just "-p0"), ("patch", Just "-p1")]
  go appliers []
  where
    applierArgs (tool, lvl) = case tool of
      "patch" -> ["-s", "--batch", "--fuzz=3"] ++ maybe [] (\a -> [a]) lvl ++ ["-i", patchFile]
      _       -> ["apply", "--recount", "--whitespace=nowarn"] ++ maybe [] (\a -> [a]) lvl ++ [patchFile]
    go [] errs = pure (Left (sectionTarget section, T.pack (unlines (reverse errs))))
    go ((tool, lvl):rest) errs = do
      let args = applierArgs (tool, lvl)
          toolTag = tool <> " " <> maybe "default" id lvl
      procRes <- runBoundedProc abortVar 30 (setWorkingDir wtDir (proc tool args))
      case procRes of
        ProcAborted reason -> do
          whenPatchRollback tool lvl
          pure (Left (sectionTarget section, "Aborted while applying diff: " <> reason))
        ProcTimedOut sec -> do
          whenPatchRollback tool lvl
          go rest ((toolTag <> " [timeout after " <> show sec <> "s]") : errs)
        ProcExited ExitSuccess _ _ ->
          pure (Right (patchFile, (tool, lvl)))
        ProcExited (ExitFailure c) outBs errBs -> do
          whenPatchRollback tool lvl
          let msg = trimErrorOutput (TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict (BSL.concat [outBs, "\n", errBs])))
          go rest ((toolTag <> " [exit " <> show c <> "]: " <> T.unpack msg) : errs)
    whenPatchRollback "patch" lvl = rollbackDiffSection abortVar wtDir patchFile ("patch", lvl)
    whenPatchRollback _       _   = pure ()

-- | Reverse-apply a previously applied section using bounded subprocesses.
rollbackDiffSection
  :: TVar (Maybe Text)
  -> FilePath
  -> FilePath
  -> (FilePath, Maybe FilePath)
  -> IO ()
rollbackDiffSection abortVar wtDir patchFile (tool, lvl) = do
  let args = case tool of
        "patch" -> ["-R", "-s", "--batch"] ++ maybe [] (\a -> [a]) lvl ++ ["-i", patchFile]
        _       -> ["apply", "-R", "--recount", "--whitespace=nowarn"] ++ maybe [] (\a -> [a]) lvl ++ [patchFile]
  _ <- runBoundedProc abortVar 30 (setWorkingDir wtDir (proc tool args))
  _ <- runBoundedProc abortVar 30 (proc "find" [wtDir, "-name", ".git", "-prune", "-o", "-name", "*.rej", "-delete"])
  _ <- runBoundedProc abortVar 30 (proc "find" [wtDir, "-name", ".git", "-prune", "-o", "-name", "*.orig", "-delete"])
  pure ()

-- | Prompt execution capability mode distinguishing tool-equipped agent runs
-- from stateless direct unified-diff calls.
data PromptMode
  = ToolAgentPrompt
  | DirectDiffPrompt
  deriving (Eq, Show)

-- | Direct-connexion protocol for the Utai executor sent in 'RoleSystem'.
utaiDiffInstructions :: Text
utaiDiffInstructions = T.unlines
  [ ""
  , "Begin your response immediately with `<<<CREATE` or `<<<EDIT` — do NOT write planning prose or attempt to inspect files."
  , ""
  , "## Direct-Connexion Output Protocol (Utai)"
  , ""
  , "You are invoked as a direct (stateless) model call: you have NO file-editing"
  , "or shell tools. Express your entire implementation using structured CREATE/EDIT"
  , "blocks (zero line-number math required):"
  , ""
  , "For ANY NEW file (e.g. new source or test module specified in the task):"
  , "    <<<CREATE path/to/NewFile.hs>>>"
  , "    -- full file contents"
  , "    <<<END>>>"
  , ""
  , "For ANY EXISTING file (using exact unique substring matching):"
  , "    <<<EDIT path/to/ExistingFile.hs>>>"
  , "    <<<SEARCH>>>"
  , "    exact existing lines from the seed file"
  , "    <<<REPLACE>>>"
  , "    replacement lines"
  , "    <<<END>>>"
  , ""
  , "Rules:"
  , "1. Paths MUST be relative to the repository root (no leading `/` or `..`)."
  , "   You MAY emit multiple <<<SEARCH>>>/<<<REPLACE>>>/<<<END>>> sections under"
  , "   one <<<EDIT path>>> header."
  , "2. Work within existing packages named in the spec; creating new Haskell"
  , "   modules or standalone *Spec.hs files via <<<CREATE>>> when specified is"
  , "   expected and encouraged."
  , "3. Every new Haskell module under src/ MUST be a complete, compiling module"
  , "   (>= 15 non-blank implementation lines, zero undefined/stub bodies)."
  , "4. Legacy fallback: unified ```diff blocks remain accepted if no <<<CREATE>>>"
  , "   or <<<EDIT>>> markers are present, but <<<CREATE>>>/<<<EDIT>>> is strongly preferred."
  , "5. Do NOT narrate tool usage or propose shell commands — only structured"
  , "   <<<CREATE>>>/<<<EDIT>>> blocks (or ```diff blocks) are applied."
  , ""
  ]

-- | Construct the two-message Utai request separating the diff protocol
-- ('RoleSystem') from the packet specification and repository context ('RoleUser').
utaiMessages :: Text -> Text -> [Message]
utaiMessages directPrompt repoContext =
  [ Message RoleSystem utaiDiffInstructions
  , Message RoleUser (directPrompt <> "\n" <> repoContext)
  ]

-- | Truncate UTF-8 text safely so its encoded byte length does not exceed @maxB@.
trimDigestBytes :: Int -> Text -> Text
trimDigestBytes maxB txt
  | maxB <= 0 = T.empty
  | BS.length (TE.encodeUtf8 txt) <= maxB = txt
  | otherwise =
      let suffix = "\n...[truncated]..."
          target = max 0 (maxB - BS.length (TE.encodeUtf8 suffix))
          takePrefix t
            | T.null t = T.empty
            | BS.length (TE.encodeUtf8 t) <= target = t
            | otherwise = takePrefix (T.dropEnd (max 1 (T.length t `div` 8)) t)
      in takePrefix txt <> suffix

-- | Format touched file names and a compact diagnostic within a 1536-byte cap.
formatPriorAttemptDigest :: [Text] -> Text -> Text
formatPriorAttemptDigest touched diag =
  let header = if null touched
        then "Touched files: (none)"
        else "Touched files: " <> T.intercalate ", " touched
      combined = header <> "\n\n" <> diag
  in trimDigestBytes 1536 combined

-- | Render guarantee contracts cleanly for prompt sections.
renderGuaranteeSection :: TaskPacket -> [Text]
renderGuaranteeSection pkt =
  let gs = packetGuaranteeContract pkt
  in if null gs
       then []
       else ["", "## Guarantee Contract"] ++ map ("- " <>) gs

-- | Discover package directories across both 2-level (@packages/<pkg>@) and
-- 3-level (@packages/<component>/<pkg>@) layouts, matching @targetPackages@
-- (or returning all discovered packages when @targetPackages@ is empty).
discoverPackageDirs :: FilePath -> [Text] -> IO [FilePath]
discoverPackageDirs wtDir targetPkgs = do
  let pkgRoot = wtDir </> "packages"
  hasPkgRoot <- doesDirectoryExist pkgRoot
  topEntries <- if hasPkgRoot then listDirectory pkgRoot else pure []
  let pkgTargets = map T.unpack targetPkgs
      matchesTarget dirPath =
        null pkgTargets || takeFileName dirPath `elem` pkgTargets
  candidates <- fmap concat $ forM topEntries $ \compOrPkg -> do
    let lvl2 = pkgRoot </> compOrPkg
    isDir2 <- doesDirectoryExist lvl2
    if not isDir2
      then pure []
      else do
        subEntries <- listDirectory lvl2
        let hasCabal2 = any (".cabal" `isSuffixOf`) subEntries
        lvl3Dirs <- fmap concat $ forM subEntries $ \sub -> do
          let lvl3 = lvl2 </> sub
          isDir3 <- doesDirectoryExist lvl3
          if not isDir3
            then pure []
            else do
              sub3 <- listDirectory lvl3
              pure [lvl3 | any (".cabal" `isSuffixOf`) sub3]
        pure $ [lvl2 | hasCabal2] ++ lvl3Dirs
  let filtered = filter matchesTarget candidates
  pure (nub filtered)

-- | Construct worker prompt using default 'ToolAgentPrompt' mode.
buildWorkerPrompt :: TaskPacket -> Text
buildWorkerPrompt = buildWorkerPromptWithMode ToolAgentPrompt

-- | Construct structured prompt markdown tailored for agentic tools or direct diff synthesis.
buildWorkerPromptWithMode :: PromptMode -> TaskPacket -> Text
buildWorkerPromptWithMode mode packet =
  let headerLines =
        [ "# Autonomous Task Packet: " <> packetTitle packet
        , ""
        , "## Packet Identifier"
        , packetId packet
        , ""
        , "## Target Packages"
        , if null (packetPackages packet)
            then "All repository packages"
            else T.intercalate ", " (packetPackages packet)
        , ""
        , "## Task Specification"
        , packetDescription packet
        ]
      blueprintLines = case mode of
        DirectDiffPrompt -> renderGuaranteeSection packet
        ToolAgentPrompt  ->
          renderGuaranteeSection packet ++
          [ ""
          , "## Task Packet Blueprint"
          , "```yaml"
          , packetRawYaml packet
          , "```"
          ]
      invariantsLines =
        [ ""
        , "## Operational Invariants & Ground Rules"
        , "1. Strict Worktree Isolation: Target paths are evaluated inside an isolated git worktree branch."
        , "2. GHC2024 & Zero Warnings: All Haskell code MUST compile cleanly with -Wall -Werror."
        , "   Avoid unused imports, incomplete patterns, or partial functions (no head, tail, fromJust, !!)."
        , "3. Strict Quality Gates (Zero Hints / Zero Breakages):"
        , "   - HLint: Must pass with 0 hints/warnings (avoid redundant lambdas, un-eta-reduced wrappers, unused pragmas)."
        , "   - Tagref: Must pass 100% resolve. Every [ref:<name>] must match an existing anchor; DO NOT duplicate [tag:<name>] anchors."
        , "   - Comment Density: CLOC comments must remain >= 25.0%. Include comprehensive Haddock headers on all exposed modules."
        , "   - Total Functions: Strictly total. Use pattern-matching, Data.Maybe, or uncons rather than partial operations."
        ]
      baseLines = headerLines ++ blueprintLines ++ invariantsLines
      modeLines = case mode of
        ToolAgentPrompt ->
          [ "4. Zero-Token Progressive Code Navigation:"
          , "   - Use tags to jump to symbol definitions instantly (<15 tokens): `grep -w \"^<Symbol>\" tags`"
          , "   - Use `ok memory search <query>` to retrieve institutional facts, constraints, and past bug remedies in <50 tokens."
          , "   - Use `kioku recall <query> --namespace-wide yamaarashi` to query cross-session architectural memory."
          , "   - Use `cxf search <query>` to query local SQLite FTS5 BM25 ranked context packs from Contextful."
          , "   - Use `tricorder status --json` or `status(wait: true)` to get JSON compiler diagnostics in <50 tokens."
          , "   - Never dump whole 500-line source modules; view targeted slices with start/end lines."
          , "5. Non-Interactive Execution: You are running non-interactively in batch print mode."
          , "   Apply required file edits directly using file tools (view_file, replace_file_content, write_to_file)."
          , "   When running commands with run_command, always set WaitMsBeforeAsync to 10000 so commands execute synchronously."
          , "   Never idle waiting for notifications."
          , "6. Verification Pre-requisite: Before finishing, verify that your implementation builds"
          , "   and passes tests via `cabal v2-build -j20 --semaphore` and verification scripts."
          , "7. Institutional Learning: If you discover an invariant or non-obvious bug fix, record it with `ok memory remember \"<lesson>\"` so future workers inherit the knowledge."
          , "8. Conclude cleanly: Once code is in place and verified, output your summary and exit."
          ]
        DirectDiffPrompt ->
          let gateList = if null (packetVerificationCmds packet)
                then ["cabal v2-build / cabal v2-test"]
                else packetVerificationCmds packet
          in [ "4. Verification Contract: The runner executes the following verification gates after applying your changes:"
             , "   " <> T.intercalate " ; " gateList
             , "5. Structured Block Synthesis: Emit `<<<CREATE path>>>...<<<END>>>` for new files and `<<<EDIT path>>>` (`<<<SEARCH>>>`...`<<<REPLACE>>>`...`<<<END>>>`) for existing files as instructed in the system prompt."
             ]
  in T.unlines (baseLines ++ modeLines)

-- | Construct repair prompt using default 'ToolAgentPrompt' mode.
buildRepairPrompt :: TaskPacket -> Text -> Int -> Int -> Text
buildRepairPrompt = buildRepairPromptWithMode ToolAgentPrompt

-- | Construct structured prompt markdown for repairing a failed verification attempt.
-- Always retains @packetDescription@ and @packetGuaranteeContract@ alongside a
-- <= 1536-byte prior-attempt digest so stateless @utai@ retries never lose the spec.
buildRepairPromptWithMode :: PromptMode -> TaskPacket -> Text -> Int -> Int -> Text
buildRepairPromptWithMode mode packet errorOutput attempt maxAtt =
  let isApplyFail = "failed to apply" `T.isInfixOf` errorOutput || "<<<SEARCH>>>" `T.isInfixOf` errorOutput || "ANTI_STUB_REJECT" `T.isInfixOf` errorOutput
      digest = trimDigestBytes 1536 errorOutput
      ctxLine = case (mode, isApplyFail) of
        (DirectDiffPrompt, True) ->
          "The previous attempt's blocks/diff failed validation or could not be applied cleanly. The worktree was rolled back — emit complete <<<CREATE>>>/<<<EDIT>>> blocks satisfying the full specification below."
        (DirectDiffPrompt, False) ->
          "The previous implementation attempt left compilation or verification errors. Review the prior attempt digest and emit updated <<<CREATE>>>/<<<EDIT>>> blocks satisfying the full specification below."
        (_, True) ->
          "The previous attempt's diff failed to apply. The runner rolled the worktree back to its pre-attempt state — your next response must contain the COMPLETE corrected diff, not just the failing file."
        (_, False) ->
          "The previous implementation attempt left verification or compilation errors. Work from the verbatim files provided below to emit a complete corrected change."
      guarantees =
        if null (packetGuaranteeContract packet)
          then ["- Satisfy all compilation, -Wall, and verification commands cleanly."]
          else map ("- " <>) (packetGuaranteeContract packet)
      specSections =
        [ ""
        , "## Task Specification"
        , packetDescription packet
        , ""
        , "## Guarantee Contract"
        ] ++ guarantees
      directives = case (mode, isApplyFail) of
        (DirectDiffPrompt, True) ->
          [ "1. Fix why the block/diff or anti-stubbing check failed while fulfilling EVERY requirement in Task Specification & Guarantee Contract above."
          , "2. Use `<<<CREATE relative/path>>>` ... `<<<END>>>` for new files and `<<<EDIT relative/path>>>` (`<<<SEARCH>>>` ... `<<<REPLACE>>>` ... `<<<END>>>`) for existing files (exact substring match)."
          , "3. Ensure new src/ .hs modules have >= 15 real implementation lines and zero stub/undefined bodies."
          ]
        (DirectDiffPrompt, False) ->
          [ "1. Diagnose and fix the compilation, type mismatch, import, or test errors shown in the digest while satisfying Task Specification & Guarantee Contract above."
          , "2. Strict Quality Gates: keep GHC2024 -Wall clean, zero HLint hints, unique Tagref anchors, and CLOC comments >= 25%."
          , "3. Emit complete updated `<<<CREATE>>>` / `<<<EDIT>>>` blocks (or valid unified diff if using fallback)."
          ]
        (ToolAgentPrompt, True) ->
          [ "1. Diagnose why the diff could not be applied and repair the patch format."
          , "2. Headers: EXISTING files use `--- a/<path>` / `+++ b/<path>`; NEW files use `--- /dev/null` / `+++ b/<path>`."
          , "3. Conclude cleanly once corrected."
          ]
        (ToolAgentPrompt, False) ->
          [ "1. Diagnose and fix the specific compilation, type mismatch, import, or test failure errors shown above."
          , "2. DO NOT delete or recreate files from scratch unless necessary — apply targeted edits to the existing codebase."
          , "3. Strict Quality Gates: fix HLint suggestions, keep Tagref anchors unique, and maintain CLOC comments >= 25%."
          , "4. Zero-Token Progressive Code Navigation: use `grep -w \"^<Symbol>\" tags` and test via `cabal v2-build` / `cabal v2-test`."
          , "5. Conclude cleanly once code is in place and verified."
          ]
  in T.unlines $
       [ "# Autonomous Task Repair: " <> packetTitle packet <> " (Attempt " <> T.pack (show attempt) <> "/" <> T.pack (show maxAtt) <> ")"
       , ""
       , "## Packet Identifier"
       , packetId packet
       , ""
       , "## Context"
       , ctxLine
       ]
       ++ specSections
       ++ [ ""
          , "## Prior Attempt Digest"
          , "```"
          , digest
          , "```"
          , ""
          , "## Repair Directives"
          ]
       ++ directives
