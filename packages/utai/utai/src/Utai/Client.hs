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
  , callOpenAIWithTimeout
  , callOpenAIWithFallback
  , callOpenAIWithFallbackMeta

    -- * Effectful Carrier
  , runModelAPIOpenAI
  ) where

import Control.Exception (SomeException, catch, finally)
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
import System.Process.Typed (byteStringInput, proc, readProcess, setStdin)
import Text.Read (readMaybe)

import Sarutahiko.Effect.ModelAPI
import Sarutahiko.Effect.Stepper (unfoldStepper)
import Utai.Capability ()
import Utai.Types
import Utai.Wire (decodeChatCompletionResp, encodeChatCompletionReq)

-- | Call an OpenAI-compatible endpoint with default 60s timeout and 10s connect timeout.
callOpenAI :: ProviderProfile -> CompletionReq -> IO (Either Text CompletionResp)
callOpenAI = callOpenAIWithTimeout 60 10

-- | Call an OpenAI-compatible endpoint returning both the parsed response and rate limit metadata.
callOpenAIWithMeta :: ProviderProfile -> CompletionReq -> IO (Either Text CompletionResp, RateLimitMeta)
callOpenAIWithMeta = callOpenAIWithMetaAndTimeout 60 10

-- | Call an OpenAI-compatible endpoint with explicit max execution and connect timeouts, capturing headers.
callOpenAIWithMetaAndTimeout :: Int -> Int -> ProviderProfile -> CompletionReq -> IO (Either Text CompletionResp, RateLimitMeta)
callOpenAIWithMetaAndTimeout maxSec connectSec profile req = do
  tmpDir <- getTemporaryDirectory
  (headerFile, headerHandle) <- openBinaryTempFile tmpDir "utai-headers.txt"
  hClose headerHandle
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
        , "--data-binary", "@-"
        ]
      p = setStdin (byteStringInput (BSL.fromStrict bodyBytes)) (proc "curl" args)

  res <- (do
    (code, outBs, errBs) <- readProcess p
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
            case decodeChatCompletionResp outStrict of
              Left parseErr ->
                pure (Left ("Failed to parse completion JSON (" <> parseErr <> "): " <> outTxt), meta)
              Right resp ->
                pure (Right resp, meta)
    ) `finally` (removeFile headerFile `catch` (\(_ :: SomeException) -> pure ()))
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
