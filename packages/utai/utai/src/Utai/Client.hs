{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}

-- |
-- Module      : Utai.Client
-- Description : Production OpenAI-compatible carrier with hard fail-closed timeouts
--
-- Direct, zero-dependency model invocation calling local endpoints (OmniRoute,
-- OpenCode) via curl and typed-process per LLM_SUBSTRATE_DESIGN.md §6.1.
-- Eliminates subprocess agent wrappers (Hermes) and provides strict OS-level
-- connection and execution timeouts with deterministic fallback cascades.
module Utai.Client
  ( -- * Endpoint Dispatch
    callOpenAI
  , callOpenAIWithMeta
  , callOpenAIWithMetaAndTimeout
  , callOpenAIWithDiagAndTimeout
  , callOpenAIWithTimeout
  , callOpenAIWithFallback
  , callOpenAIWithFallbackMeta

    -- * Effectful Carrier
  , runModelAPIOpenAI
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (atomically)
import Control.Exception (SomeException, bracket, catch, finally, onException, try)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BSL
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TEE
import Effectful
import Effectful.Dispatch.Dynamic (interpret)
import System.Directory (getTemporaryDirectory, removeFile)
import System.Exit (ExitCode (..))
import System.IO (hClose, openBinaryTempFile)
import System.Posix.Signals (nullSignal, sigKILL, sigTERM, signalProcessGroup)
import System.Posix.Types (CPid (..))
import System.Process.Typed
  ( Process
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
  , startProcess
  , stopProcess
  , waitExitCode
  )
import System.Timeout (timeout)
import Text.Read (readMaybe)

import Sarutahiko.Effect.ModelAPI
import Sarutahiko.Effect.Stepper (unfoldStepper)
import Utai.Capability ()
import Utai.Types
import Utai.Wire (WireDiag (..), decodeChatCompletionWithDiag, encodeChatCompletionReq)

-- | Call an OpenAI-compatible endpoint with default 60s timeout and 10s connect timeout.
callOpenAI :: ProviderProfile -> CompletionReq -> IO (Either Text CompletionResp)
callOpenAI = callOpenAIWithTimeout 60 10

-- | Call an OpenAI-compatible endpoint returning both the parsed response and rate limit metadata.
callOpenAIWithMeta :: ProviderProfile -> CompletionReq -> IO (Either Text CompletionResp, RateLimitMeta)
callOpenAIWithMeta = callOpenAIWithMetaAndTimeout 60 10

-- | Terminate a child process group cleanly (SIGTERM -> brief wait -> SIGKILL).
killCurlGroup :: Process stdin stdout stderr -> IO ()
killCurlGroup procH = do
  mPid <- getPid procH
  case mPid of
    Nothing -> pure ()
    Just (CPid cpid) -> do
      let pgid = fromIntegral cpid
      _ <- try @SomeException (signalProcessGroup sigTERM pgid)
      let waitGone 0 = do
            _ <- try @SomeException (signalProcessGroup sigKILL pgid)
            pure ()
          waitGone n = do
            mEc <- getExitCode procH
            case mEc of
              Just _  -> pure ()
              Nothing -> do
                alive <- try @SomeException (signalProcessGroup nullSignal pgid)
                case alive of
                  Left _  -> pure ()
                  Right _ -> threadDelay 100000 >> waitGone (n - 1)
      waitGone (20 :: Int)
  _ <- try @SomeException (stopProcess procH)
  pure ()

-- | Call an OpenAI-compatible endpoint with explicit max execution and connect timeouts, capturing headers.
callOpenAIWithMetaAndTimeout :: Int -> Int -> ProviderProfile -> CompletionReq -> IO (Either Text CompletionResp, RateLimitMeta)
callOpenAIWithMetaAndTimeout maxSec connectSec profile req = do
  (eRes, meta) <- callOpenAIWithDiagAndTimeout maxSec connectSec profile req
  pure (fmap fst eRes, meta)

-- | Call an OpenAI-compatible endpoint capturing both 'CompletionResp', raw 'WireDiag', and rate limit headers.
callOpenAIWithDiagAndTimeout :: Int -> Int -> ProviderProfile -> CompletionReq -> IO (Either Text (CompletionResp, WireDiag), RateLimitMeta)
callOpenAIWithDiagAndTimeout maxSec connectSec profile req = do
  tmpDir <- getTemporaryDirectory
  (headerFile, headerHandle) <- openBinaryTempFile tmpDir "utai-headers.txt"
  hClose headerHandle
  (reqFile, reqHandle) <- openBinaryTempFile tmpDir "utai-req.json"
  hClose reqHandle
  let url = T.unpack (profileBaseUrl profile <> "/chat/completions")
      authArgs =
        if T.null (profileApiKey profile)
          then []
          else ["-H", "Authorization: Bearer " <> T.unpack (profileApiKey profile)]
      bodyBytes = encodeChatCompletionReq req
      args =
        [ "-s"
        , "-S"
        , "--noproxy", "*"
        , "-D", headerFile
        , "--connect-timeout", show connectSec
        , "--max-time", show maxSec
        , "-X", "POST"
        , url
        ]
        ++ authArgs
        ++
        [ "-H", "Content-Type: application/json"
        , "--data-binary", "@" <> reqFile
        ]
      p = setCreateGroup True
        $ setStdin closed
        $ setStdout byteStringOutput
        $ setStderr byteStringOutput
        $ proc "curl" args
      outerBudgetSec = max 1 (maxSec + 15)

  res <- (do
    BS.writeFile reqFile bodyBytes
    mProcRes <- timeout (outerBudgetSec * 1000000) $
      bracket (startProcess p) stopProcess $ \procH ->
        (do
          code <- waitExitCode procH
          (outBs, errBs) <- atomically ((,) <$> getStdout procH <*> getStderr procH)
          pure (code, outBs, errBs)
        ) `onException` killCurlGroup procH
    case mProcRes of
      Nothing ->
        pure (Left ("curl process timed out after " <> T.pack (show outerBudgetSec) <> "s (outer Haskell timeout)"), mempty)
      Just (code, outBs, errBs) -> do
        headerText <- (TE.decodeUtf8With TEE.lenientDecode <$> BS.readFile headerFile) `catch` (\(_ :: SomeException) -> pure "")
        let headerLines = T.lines headerText
            meta = parseRateLimitHeaders headerLines
            mStatus = rlHttpStatus meta
        case code of
          ExitFailure c -> do
            let errTxt = TE.decodeUtf8With TEE.lenientDecode (BSL.toStrict errBs)
            pure (Left ("curl failed with exit code " <> T.pack (show c) <> ": " <> errTxt), meta)
          ExitSuccess -> do
            let outStrict = BSL.toStrict outBs
                outTxt = TE.decodeUtf8With TEE.lenientDecode outStrict
            case mStatus of
              Just st | st >= 400 ->
                pure (Left ("HTTP " <> T.pack (show st) <> ": " <> outTxt), meta)
              _ ->
                case decodeChatCompletionWithDiag outStrict of
                  Left parseErr ->
                    pure (Left ("Failed to parse completion JSON (" <> parseErr <> "): " <> outTxt), meta)
                  Right (resp, diag) ->
                    pure (Right (resp, diag), meta)
    ) `finally` do
      removeFile headerFile `catch` (\(_ :: SomeException) -> pure ())
      removeFile reqFile `catch` (\(_ :: SomeException) -> pure ())
  pure res

-- | Parse HTTP response headers for passive quota and rate limit lease tracking.
parseRateLimitHeaders :: [Text] -> RateLimitMeta
parseRateLimitHeaders ls = foldl' parseHeaderLine mempty ls
  where
    parseHeaderLine acc line =
      let lower = T.toLower (T.strip line)
      in if "http/" `T.isPrefixOf` lower
           then
             case T.words lower of
               (_proto : codeTxt : _) ->
                 case readMaybe (T.unpack codeTxt) of
                   Just st -> acc { rlHttpStatus = Just st }
                   Nothing -> acc
               _ -> acc
           else if "retry-after:" `T.isPrefixOf` lower
           then
             let val = T.strip (T.drop (T.length "retry-after:") line)
             in acc { rlRetryAfterSec = readMaybe (T.unpack val) }
           else if "x-ratelimit-remaining-requests:" `T.isPrefixOf` lower || "x-ratelimit-remaining:" `T.isPrefixOf` lower
             then
               let colonIdx = case T.findIndex (== ':') line of
                     Just i -> i + 1
                     Nothing -> 0
                   val = T.strip (T.drop colonIdx line)
               in acc { rlRemainingReq = readMaybe (T.unpack val) }
             else if "x-ratelimit-reset:" `T.isPrefixOf` lower || "x-ratelimit-reset-requests:" `T.isPrefixOf` lower
               then
                 let colonIdx = case T.findIndex (== ':') line of
                       Just i -> i + 1
                       Nothing -> 0
                     val = T.strip (T.drop colonIdx line)
                 in acc { rlResetHeader = Just val }
               else acc

-- | Call an OpenAI-compatible endpoint with explicit max execution and connect timeouts.
callOpenAIWithTimeout :: Int -> Int -> ProviderProfile -> CompletionReq -> IO (Either Text CompletionResp)
callOpenAIWithTimeout maxSec connectSec profile req = fst <$> callOpenAIWithMetaAndTimeout maxSec connectSec profile req

-- | Call with deterministic fallback cascades across multiple provider profiles, capturing rate limit metadata.
callOpenAIWithFallbackMeta :: [ProviderProfile] -> CompletionReq -> IO (Either Text CompletionResp, RateLimitMeta)
callOpenAIWithFallbackMeta profiles req = go mempty profiles
  where
    go lastMeta [] = pure (Left "All provider profiles exhausted in fallback chain.", lastMeta)
    go lastMeta (p:ps) = do
      let reqForProfile =
            if reqModel req `elem` profileModels p
              then req
              else case profileModels p of
                (m:_) -> req { reqModel = m }
                []    -> req
      (res, meta) <- callOpenAIWithMeta p reqForProfile
      let currentMeta = if meta == mempty then lastMeta else meta
      case res of
        Right resp -> pure (Right resp, currentMeta)
        Left _err  -> go currentMeta ps

-- | Call with deterministic fallback cascades across multiple provider profiles.
callOpenAIWithFallback :: [ProviderProfile] -> CompletionReq -> IO (Either Text CompletionResp)
callOpenAIWithFallback ps req = fst <$> callOpenAIWithFallbackMeta ps req

-- | Production Effectful carrier interpreting 'ModelAPI' over OpenAI-compatible endpoints.
runModelAPIOpenAI :: (IOE :> es) => ProviderProfile -> Eff (ModelAPI : es) a -> Eff es a
runModelAPIOpenAI profile = interpret $ \_ -> \case
  Complete req -> do
    res <- liftIO $ callOpenAI profile req
    case res of
      Left err   -> pure $ CompletionResp "" [] (StopError err) mempty
      Right resp -> pure resp
  Stream req -> do
    res <- liftIO $ callOpenAI profile req
    case res of
      Left err -> pure $ unfoldStepper [EventStart, EventError err]
      Right resp ->
        let events = [EventStart, TextDelta (respContent resp), EventDone (respUsage resp) (respStopReason resp)]
        in pure (unfoldStepper events)
  Embed _ ->
    pure $ EmbedResp [] mempty
  Count msgs -> do
    let totalChars = sum [ T.length (msgContent m) | m <- msgs ]
    pure $ TokenCount (max 1 (totalChars `div` 4))
