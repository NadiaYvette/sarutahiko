{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Utai.Wire
-- Description : Strictly zero-Aeson wire codecs for LLM protocols
--
-- Implements serialization and deserialization for OpenAI-compatible
-- Chat Completions API and SSE streaming deltas per LLM_SUBSTRATE_DESIGN.md.
module Utai.Wire
  ( -- * Wire Diagnostics
    WireDiag (..)

    -- * Encoders
  , encodeChatCompletionReq
  , encodeMessage
  , encodeRole

    -- * Decoders
  , decodeChatCompletionResp
  , decodeChatCompletionWithDiag
  , parseSseStreamChunk
  ) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import Data.List (tails)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE

import Kogaki.Wire.Json.Decode (extractObjectFields)
import Kogaki.Wire.Json.Lexer (JsonToken (..), lexJsonEither)
import Sarutahiko.Effect.ModelAPI

-- | Raw wire diagnostics extracted from an OpenAI-compatible response payload.
data WireDiag = WireDiag
  { wdFinishReason     :: !(Maybe Text)
  , wdReasoningExcerpt :: !(Maybe Text)
  , wdReasoningLen     :: !Int
  , wdToolCalls        :: ![Text]
  } deriving (Eq, Show)

-- | Canonically encode a 'CompletionReq' to OpenAI-compatible JSON bytes.
encodeChatCompletionReq :: CompletionReq -> ByteString
encodeChatCompletionReq req =
  "{"
  <> "\"model\":\"" <> escapeJsonText (reqModel req) <> "\""
  <> ",\"messages\":[" <> BS.intercalate "," (map encodeMessage (reqMessages req)) <> "]"
  <> (if null (reqTools req) then ",\"tool_choice\":\"none\"" else "")
  <> case optTemperature (reqOptions req) of
       Nothing -> ""
       Just t  -> ",\"temperature\":" <> BSC.pack (show t)
  <> case optMaxTokens (reqOptions req) of
       Nothing -> ""
       Just m  -> ",\"max_tokens\":" <> BSC.pack (show m)
  <> "}"

-- | Encode a single 'Message'.
encodeMessage :: Message -> ByteString
encodeMessage msg =
  "{\"role\":\"" <> encodeRole (msgRole msg) <> "\",\"content\":\"" <> escapeJsonText (msgContent msg) <> "\"}"

-- | Encode a 'Role' string.
encodeRole :: Role -> ByteString
encodeRole RoleSystem    = "system"
encodeRole RoleUser      = "user"
encodeRole RoleAssistant = "assistant"
encodeRole RoleTool      = "tool"

-- | Escape characters in 'Text' for JSON string literals.
escapeJsonText :: Text -> ByteString
escapeJsonText = TE.encodeUtf8 . T.concatMap escapeChar
  where
    escapeChar '"'  = "\\\""
    escapeChar '\\' = "\\\\"
    escapeChar '\n' = "\\n"
    escapeChar '\r' = "\\r"
    escapeChar '\t' = "\\t"
    escapeChar c    = T.singleton c

-- | Decode an OpenAI-compatible completion response JSON.
decodeChatCompletionResp :: ByteString -> Either Text CompletionResp
decodeChatCompletionResp = fmap fst . decodeChatCompletionWithDiag

-- | Decode both 'CompletionResp' and raw wire diagnostics (@finish_reason@,
-- @reasoning@/@reasoning_content@, and any returned @tool_calls@).
decodeChatCompletionWithDiag :: ByteString -> Either Text (CompletionResp, WireDiag)
decodeChatCompletionWithDiag bs = do
  tokens <- lexJsonEither bs
  obj <- extractObjectFields tokens
  choiceObj <- case Map.lookup "choices" obj of
    Just (TkArrayOpen : TkObjectOpen : rest) -> extractObjectFields (TkObjectOpen : rest)
    _ -> Right Map.empty
  msgObj <- case Map.lookup "message" choiceObj of
    Just msgTokens -> extractObjectFields msgTokens
    _              -> Right Map.empty

  let content = case Map.lookup "content" msgObj of
        Just [TkString t] -> t
        _                 -> ""
      rawFinishReason = case Map.lookup "finish_reason" choiceObj of
        Just [TkString fr] -> Just fr
        _                  -> Nothing
      rawReasoning = case Map.lookup "reasoning" msgObj of
        Just [TkString r] | not (T.null r) -> Just r
        _ -> case Map.lookup "reasoning_content" msgObj of
          Just [TkString r] | not (T.null r) -> Just r
          _ -> Nothing
      toolCallsNames = case Map.lookup "tool_calls" msgObj of
        Just tcToks ->
          let names = [ nm | (TkKey "name" : TkString nm : _) <- tails tcToks ]
          in if not (null names)
               then names
               else ["unparsed_tool_call" | length tcToks > 2]
        Nothing -> []

  -- Extract usage
  usage <- case Map.lookup "usage" obj of
    Just uTokens -> do
      uObj <- extractObjectFields uTokens
      let getInt k = case Map.lookup k uObj of
            Just [TkInt n] -> fromIntegral n
            _              -> 0
          getIntFrom m k = case Map.lookup k m of
            Just [TkInt n] -> fromIntegral n
            _              -> 0

      promptTokensDetails <- case Map.lookup "prompt_tokens_details" uObj of
        Just ptdTokens -> case extractObjectFields ptdTokens of
          Right pObj -> pure pObj
          Left _     -> pure Map.empty
        Nothing -> pure Map.empty

      compTokensDetails <- case Map.lookup "completion_tokens_details" uObj of
        Just ctdTokens -> case extractObjectFields ctdTokens of
          Right cObj -> pure cObj
          Left _     -> pure Map.empty
        Nothing -> pure Map.empty

      Right Usage
        { usageInputTokens      = getInt "prompt_tokens"
        , usageOutputTokens     = getInt "completion_tokens"
        , usageCacheReadTokens  = getIntFrom promptTokensDetails "cached_tokens"
        , usageCacheWriteTokens = getIntFrom promptTokensDetails "cache_write_tokens"
        , usageReasoningTokens  = getIntFrom compTokensDetails "reasoning_tokens"
        }
    Nothing -> Right mempty

  let stopReason = case rawFinishReason of
        Just "length"     -> StopMaxTokens
        Just "tool_calls" -> StopToolUse
        _                 -> StopCompleted
      diag = WireDiag
        { wdFinishReason     = rawFinishReason
        , wdReasoningExcerpt = T.take 300 <$> rawReasoning
        , wdReasoningLen     = maybe 0 T.length rawReasoning
        , wdToolCalls        = toolCallsNames
        }
      resp = CompletionResp
        { respContent    = content
        , respToolCalls  = []
        , respStopReason = stopReason
        , respUsage      = usage
        }
  Right (resp, diag)

-- | Parse a single SSE stream chunk payload (e.g. data: {...} or [DONE]).
parseSseStreamChunk :: ByteString -> Either Text (Maybe StreamEvent)
parseSseStreamChunk bs
  | bs == "[DONE]" || bs == "\"[DONE]\"" = Right (Just (EventDone mempty StopCompleted))
  | BS.null (BSC.strip bs) = Right Nothing
  | otherwise = do
      tokens <- lexJsonEither bs
      obj <- extractObjectFields tokens
      case Map.lookup "choices" obj of
        Just (TkArrayOpen : TkObjectOpen : rest) -> do
          choiceObj <- extractObjectFields (TkObjectOpen : rest)
          case Map.lookup "delta" choiceObj of
            Just deltaTokens -> do
              deltaObj <- extractObjectFields deltaTokens
              case Map.lookup "content" deltaObj of
                Just [TkString t] -> Right (Just (TextDelta t))
                _                 -> Right Nothing
            _ -> Right Nothing
        _ -> Right Nothing
