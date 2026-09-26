{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}

module Sarutahiko.MCP.Types
  ( ToolDef(..)
  , ToolHandler
  , McpServerState(..)
  , emptyServerState
  ) where

import Control.Monad.IO.Class (MonadIO)
import Data.Text (Text)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Sarutahiko.Schema (SchemaNode)
import Sarutahiko.Records.Envelope (WireEnvelope(..), RowKind(..))
import Sarutahiko.Fields.Datum (SchemaVersion)
import Kogaki.Wire.Json.Decode (FromJsonField, ToJsonField, decodeJsonRow, encodeJsonRow)
import Sarutahiko.Records (Record)
import Data.Record.Anon (KnownFields, AllFields)
import Data.Functor.Identity (Identity)
import Data.Monoid (mempty)

-- | Description of a tool offered by the MCP server.
data ToolDef = ToolDef
  { toolName        :: !Text
  , toolDescription :: !Text
  , toolInputSchema :: !SchemaNode
  } deriving stock (Eq, Show)

-- | Handler for a tool call. Takes the decoded input row and returns an output row.
type ToolHandler m = forall inp out m. (KnownFields inp, AllFields inp FromJsonField, KnownFields out, AllFields out ToJsonField, MonadIO m)
                    => Record Identity inp
                    -> m (Record Identity out)

-- | Server‑side mutable state.
data McpServerState = McpServerState
  { serverInitialized  :: !Bool
  , clientCapabilities :: !(WireEnvelope (Record Identity '[]))
  } deriving stock (Eq, Show)

-- | Initial state: not initialized, empty capabilities.
emptyServerState :: McpServerState
emptyServerState = McpServerState False emptyCapabilities

-- | An empty WireEnvelope for a record payload.
emptyCapabilities :: WireEnvelope (Record Identity '[])
emptyCapabilities = mkWireEnvelope RowKindEvent 0 0 RNil mempty mempty
