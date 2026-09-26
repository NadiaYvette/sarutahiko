{-# LANGUAGE OverloadedStrings #-}

module Main where

import Test.Hspec
import Sarutahiko.MCP.Server (processRequest, emptyServerState)
import qualified Data.ByteString as BS
import Control.Monad.State (evalStateT)

main :: IO ()
main = hspec $ do
  describe "MCP Server State Guard" $ do
    it "returns error for tools/list before initialization" $ do
      let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{}}"
          response = evalStateT (processRequest (BS.pack request)) emptyServerState
      response `shouldReturn` Just (BS.pack "{\"error\":{\"code\":-32600,\"message\":\"Server not initialized\"},\"id\":null,\"jsonrpc\":\"2.0\"}")
    it "returns error for tools/call before initialization" $ do
      let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"msg\":\"hello\"}}}"
          response = evalStateT (processRequest (BS.pack request)) emptyServerState
      response `shouldReturn` Just (BS.pack "{\"error\":{\"code\":-32600,\"message\":\"Server not initialized\"},\"id\":null,\"jsonrpc\":\"2.0\"}")
    it "returns success for initialize request" $ do
      let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{}}}"
          response = evalStateT (processRequest (BS.pack request)) emptyServerState
      response `shouldSatisfy` (\case
        Just bs -> bs `BS.isPrefixOf` "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":"
        Nothing -> False)
    it "returns error for initialize after already initialized" $ do
      let initRequest = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{}}}"
          secondInit = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{}}}"
          stateAfterInit = evalStateT (processRequest (BS.pack initRequest)) emptyServerState
          -- We need to get the new state after the first request.
          -- For simplicity, we'll just run the two requests sequentially in the same state.
          -- We'll use a helper that runs two requests.
      pendingWith "Need to implement state chaining in test"
