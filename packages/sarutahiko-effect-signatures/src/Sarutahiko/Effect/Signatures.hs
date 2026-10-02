{-# LANGUAGE GADTs #-}
module Sarutahiko.Effect.Signatures where

-- | Effect signatures for resources that can be acquired and released.
data Resource es where
  ReadFile  :: FilePath -> Resource es (Either IOError String)
  WriteFile :: FilePath -> String -> Resource es (Either IOError ())
  -- Add more as needed: network, DB, etc.

-- | Logging effect.
data Log es where
  LogMsg :: String -> Log es ()

-- | Streaming DB effect (for Hashigakari).
data StreamingDB es where
  BeginTransaction :: StreamingDB es ()
  Commit           :: StreamingDB es ()
  Rollback         :: StreamingDB es ()
  Query            :: String -> StreamingDB es [String] -- simplified

-- | Model effect (for LLM calls).
data Model es where
  Generate :: String -> Model es String -- prompt -> response

-- | Tools effect (for external tool invocations).
data Tools es where
  RunTool :: String -> [String] -> Tools es (Either String String) -- tool name, args -> output or error

-- | MCP effect (for message passing).
data MCP es where
  SendMessage :: String -> String -> MCP es () -- target, message
  ReceiveMessage :: MCP es (String, String) -- (from, message)

-- Helper type classes for effect membership (if using polysemy/effectful style)
class Member e r where
  inj :: e es a -> r es a
  prj :: r es a -> Maybe (e es a)

-- Instances would be defined in the interpreter packages.
