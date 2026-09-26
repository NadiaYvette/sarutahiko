{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE UndecidableInstances #-}

module Sarutahiko.MCP.Server
  ( serveMcp
  , ToolDef(..)
  , ToolHandler
  , emptyServerState
  ) where

import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (encodeUtf8, decodeUtf8)
import Data.Functor.Identity (Identity)
import Data.Record.Anon (KnownFields, AllFields, Record, (:>), RNil, recVal)
import Control.Monad.IOClass (MonadIO, liftIO)
import Control.Monad.Trans.State (StateT, evalStateT, get, put)
import Control.Monad (unless, when)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Sarutahiko.MCP.Types (ToolDef(..), ToolHandler, McpServerState(..), emptyServerState)
import Sarutahiko.JsonRpc.Types (JsonRpcId(..), JsonRpcRequest(..), JsonRpcResponse(..), JsonRpcError(..), encodeJsonRpcResponse, encodeJsonRpcError, parseJsonRpcId)
import Sarutahiko.JsonRpc.Error (errInvalidRequest, errMethodNotFound, errInvalidParams, errServerNotInitialized, errParseError)
import Sarutahiko.JsonRpc.Dispatch (Dispatcher, MethodHandler, emptyDispatcher, registerMethod, dispatchPayload)
import Sarutahiko.Schema (SchemaNode, SchemaObject, SchemaString, validateJsonBytes)
import Kogaki.Wire.Json.Decode (FromJsonField, ToJsonField, decodeJsonRow, encodeJsonRow)
import Data.ByteString (ByteString)

-- | The echo tool's input schema.
echoInputSchema :: SchemaNode
echoInputSchema = SchemaObject (fromList [ ("msg", SchemaString Nothing) ]) ["msg"]

-- | The echo tool's handler.
echoHandler :: (MonadIO m) => Record Identity '[ "msg" >: Text ] -> m (Record Identity '[ "content" >: [ '[ "type" >: Text, "text" >: Text ] ] ])
echoHandler inp = do
  let msg = recVal inp :: Text
      contentItem = Record $ [ "type" >: ("text" :: Text), "text" >: msg ] :. RNil
      output = Record $ ("content" >: [contentItem]) :. RNil
  pure output

-- | Server state.
data McpServerState = McpServerState
  { serverInitialized  :: !Bool
  , registeredTools    :: !(Map Text (ToolDef, ToolHandler (StateT McpServerState IO)))
  } deriving stock (Eq, Show)

-- | Initial state: not initialized, no tools.
emptyServerState :: McpServerState
emptyServerState = McpServerState False mempty

-- | The monad for the server: StateT over IO.
type McpServerM = StateT McpServerState IO

-- | Run the MCP server: read JSON-RPC requests from stdin, write responses to stdout.
serveMcp :: IO ()
serveMcp = do
  -- Initialize the state with the echo tool.
  let initState = emptyServerState
      echoDef = ToolDef "echo" "Echo input" echoInputSchema
      echoHandler' :: Record Identity '[ "msg" >: Text ] -> StateT McpServerState IO (Record Identity '[ "content" >: [ '[ "type" >: Text, "text" >: Text ] ] ])
      echoHandler' = echoHandler
      stateWithEcho = initState { registeredTools = Map.insert "echo" (echoDef, echoHandler') (registeredTools initState) }
  evalStateT loop stateWithEcho
  where
    loop :: McpServerM ()
    loop = do
      liftIO $ BS.getLine >>= \case
        "" -> pure () -- empty line, maybe end of input? We'll just continue.
        lineBS -> do
          mResponse <- processRequest lineBS
          case mResponse of
            Nothing -> pure () -- notification, no response
            Just responseBS -> liftIO $ BS.putStrLn responseBS
      loop

-- | Process a single JSON-RPC request line and return a response line (if any).
processRequest :: ByteString -> McpServerM (Maybe ByteString)
processRequest inputBS = do
  state <- get
  -- Build the dispatcher from the current state.
  let
    -- Built-in methods.
    builtInDispatcher :: Dispatcher McpServerM
    builtInDispatcher =
      foldr registerMethod emptyDispatcher
        [ ("initialize", handleInitialize)
        , ("notifications/initialized", handleNotificationInitialized)
        , ("tools/list", handleToolsList)
        , ("ping", handlePing)
        ]
    -- Tool methods: only available after initialized.
    toolDispatcher :: Dispatcher McpServerM
    toolDispatcher =
      foldr (\(name, (def, handler)) reg ->
              registerMethod name (toolHandler def handler) reg
            ) builtInDispatcher
            (Map.toList (registeredTools state))
  -- Dispatch the input.
  dispatchPayload toolDispatcher inputBS

-- | Handler for a tool call, given its ToolDef and handler.
toolHandler :: (KnownFields inp, AllFields inp FromJsonField, KnownFields out, AllFields out ToJsonField, MonadIO m)
            => ToolDef
            -> ToolHandler m
            -> MethodHandler m
toolHandler ToolDef{toolInputSchema} handler mParams = do
  state <- get
  unless (serverInitialized state) $
    pure $ Left (errServerNotInitialized "Server not initialized")
  -- Validate input against the schema if params are provided.
  case mParams of
    Nothing ->
      -- No params: treat as empty object.
      validateJsonBytes toolInputSchema "{}"
    Just paramsBS ->
      validateJsonBytes toolInputSchema paramsBS
    >>= \case
      Left err -> do
        -- Validation failed.
        pure $ Left (errInvalidParams (T.pack (show err)))
      Right () -> do
        -- Decode the params into a row.
        case decodeJsonRow @inp mParams of
          Nothing ->
            pure $ Left (errInvalidParams "Failed to decode parameters")
          Just inpRec -> do
            -- Call the handler.
            outRec <- handler inpRec
            -- Encode the output.
            let resultBS = encodeJsonRow outRec
            pure $ Right resultBS

-- | Handler for the initialize request.
handleInitialize :: MonadIO m => MethodHandler m
handleInitialize mParams = do
  state <- get
  when (serverInitialized state) $
    pure $ Left (errInvalidRequest "Server already initialized")
  -- We could check the params for protocol version, but we ignore for now.
  put $ state { serverInitialized = True }
  -- Return the initialize result.
  let resultBS = encodeJsonRow (('protocolVersion' :: Text, ("2024-11-05" :: Text)) :. ('capabilities' :: Text, (RNil :: Record '[])) :. RNil)
  pure $ Right resultBS

-- | Handler for the notifications/initialized notification.
handleNotificationInitialized :: MonadIO m => MethodHandler m
handleNotificationInitialized _ = do
  state <- get
  unless (serverInitialized state) $
    pure $ Left (errInvalidRequest "Server not initialized before notifications/initialized")
  put $ state { serverInitialized = True }
  -- Return a dummy response (will be ignored for notifications).
  pure $ Right (encodeJsonRow ([] :: Record '[]'))

-- | Handler for the ping request.
handlePing :: MonadIO m => MethodHandler m
handlePing _ = do
  -- Return an empty object as the pong.
  pure $ Right (encodeJsonRow ([] :: Record '[]'))

-- | Handler for the tools/list request.
handleToolsList :: MonadIO m => MethodHandler m
handleToolsList _ = do
  state <- get
  unless (serverInitialized state) $
    pure $ Left (errServerNotInitialized "Server not initialized")
  let tools = Map.toList (registeredTools state)
      toolList = [ encodeJsonRow (("name" >: toolName) :. ("description" >: toolDescription) :. ("inputSchema" >: (RNil :: Record '[])) :. RNil)
                 | (ToolDef{..}, _) <- tools ]
      resultBS = encodeJsonRow (("tools" >: toolList) :. RNil)
  pure $ Right resultBS

-- | Handler for the tools/call request.
handleToolsCall :: (KnownFields inp, AllFields inp FromJsonField, KnownFields out, AllFields out ToJsonField, MonadIO m)
                => ToolDef
                -> ToolHandler m
                -> MethodHandler m
handleToolsCall ToolDef{toolInputSchema} handler mParams = do
  state <- get
  unless (serverInitialized state) $
    pure $ Left (errServerNotInitialized "Server not initialized")
  -- Validate input against the schema if params are provided.
  case mParams of
    Nothing ->
      -- No params: treat as empty object.
      validateJsonBytes toolInputSchema "{}"
    Just paramsBS ->
      validateJsonBytes toolInputSchema paramsBS
    >>= \case
      Left err -> do
        -- Validation failed.
        pure $ Left (errInvalidParams (T.pack (show err)))
      Right () -> do
        -- Decode the params into a row.
        case decodeJsonRow @inp mParams of
          Nothing ->
            pure $ Left (errInvalidParams "Failed to decode parameters")
          Just inpRec -> do
            -- Call the handler.
            outRec <- handler inpRec
            -- Encode the output.
            let resultBS = encodeJsonRow outRec
            pure $ Right resultBS
