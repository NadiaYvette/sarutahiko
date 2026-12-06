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
import Control.Monad (void)
import qualified Data.ByteString.Lazy as BSL
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TEE
import qualified Data.Text.IO as TIO
import System.Directory (doesFileExist)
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
