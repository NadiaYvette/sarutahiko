{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}

module Sarutahiko.MCP.Capabilities
  ( -- * Capabilities structure
    ServerCapabilities(..)
  , ClientCapabilities(..)
  , defaultServerCapabilities
  , defaultClientCapabilities
  ) where

import Data.Text (Text)
import Data.Map.Strict (Map)
import Sarutahiko.Records.Envelope (WireEnvelope(..), RowKind(..))
import Sarutahiko.Fields.Datum (SchemaVersion)
import Data.Functor.Identity (Identity)
import Data.Monoid (mempty)

-- | Server capabilities as defined in the MCP spec.
data ServerCapabilities = ServerCapabilities
  { _tools          :: !(WireEnvelope ())
  , _resources      :: !(WireEnvelope ())
  , _prompts        :: !(WireEnvelope ())
  , _logging        :: !(WireEnvelope ())
  } deriving stock (Eq, Show)

-- | Client capabilities as defined in the MCP spec.
data ClientCapabilities = ClientCapabilities
  { _roots          :: !(WireEnvelope ())
  , _sampling       :: !(WireEnvelope ())
  } deriving stock (Eq, Show)

-- | Default server capabilities: all empty.
defaultServerCapabilities :: ServerCapabilities
defaultServerCapabilities =
  ServerCapabilities
    (mkWireEnvelope RowKindEvent 0 0 mempty mempty mempty)
    (mkWireEnvelope RowKindEvent 0 0 mempty mempty mempty)
    (mkWireEnvelope RowKindEvent 0 0 mempty mempty mempty)
    (mkWireEnvelope RowKindEvent 0 0 mempty mempty mempty)

-- | Default client capabilities: all empty.
defaultClientCapabilities :: ClientCapabilities
defaultClientCapabilities =
  ClientCapabilities
    (mkWireEnvelope RowKindEvent 0 0 mempty mempty mempty)
    (mkWireEnvelope RowKindEvent 0 0 mempty mempty mempty)
