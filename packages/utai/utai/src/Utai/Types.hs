{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Utai.Types
-- Description : Core types, provider profiles, and re-exports for utai
--
-- Re-exports the neutral 'ModelAPI' signature and row types from
-- 'Sarutahiko.Effect.ModelAPI' and provides zero-token local provider profiles
-- matching workspace configuration per LLM_SUBSTRATE_DESIGN.md §6.1.
module Utai.Types
  ( -- * Re-exported Domain Types
    module Sarutahiko.Effect.ModelAPI

    -- * Provider Profiles
  , ProviderProfile (..)
  , omnirouteProfile
  , opencodeProfile
  , kaggleProfile
  , aiStudioProfile
  , kiloProfile
  , openrouterProfile
  , ollamaProfile

    -- * Rate Limiting & Passive Leases
  , RateLimitMeta (..)
  ) where

import Control.Applicative ((<|>))
import Data.Text (Text)
import GHC.Generics (Generic)

import Sarutahiko.Effect.ModelAPI

-- | Passive rate limit metadata extracted from HTTP response headers.
data RateLimitMeta = RateLimitMeta
  { rlRetryAfterSec :: !(Maybe Int)
  , rlRemainingReq  :: !(Maybe Int)
  , rlResetHeader   :: !(Maybe Text)
  , rlHttpStatus    :: !(Maybe Int)
  } deriving stock (Eq, Show, Generic)

instance Semigroup RateLimitMeta where
  r1 <> r2 = RateLimitMeta
    { rlRetryAfterSec = rlRetryAfterSec r2 <|> rlRetryAfterSec r1
    , rlRemainingReq  = rlRemainingReq r2 <|> rlRemainingReq r1
    , rlResetHeader   = rlResetHeader r2 <|> rlResetHeader r1
    , rlHttpStatus    = rlHttpStatus r2 <|> rlHttpStatus r1
    }

instance Monoid RateLimitMeta where
  mempty = RateLimitMeta Nothing Nothing Nothing Nothing

-- | Provider profile configuration.
data ProviderProfile = ProviderProfile
  { profileName    :: !Text
  , profileBaseUrl :: !Text
  , profileApiKey  :: !Text
  , profileModels  :: ![Text]
  } deriving stock (Eq, Show, Generic)

-- | OmniRoute dynamic gateway at http://localhost:20128/v1
-- Supports auto-routing and local free fleet.
omnirouteProfile :: ProviderProfile
omnirouteProfile = ProviderProfile
  { profileName    = "omniroute"
  , profileBaseUrl = "http://localhost:20128/v1"
  , profileApiKey  = "sk-nadia-master"
  , profileModels  =
      [ "gemini/gemini-3.8-flash"
      , "nvidia/nvidia/nemotron-3-super-120b-a12b"
      , "mistral/codestral-latest"
      ]
  }

-- | OpenCode standalone local provider at http://127.0.0.1:20129/v1
opencodeProfile :: ProviderProfile
opencodeProfile = ProviderProfile
  { profileName    = "opencode"
  , profileBaseUrl = "http://127.0.0.1:20129/v1"
  , profileApiKey  = "sk-opencode-local"
  , profileModels  =
      [ "opencode/space-bunny-free"
      , "opencode/ling-3.0-flash-fin-free"
      , "opencode/nemotron-3.5-lightning-free"
      ]
  }

-- | Google AI Studio direct provider (OpenAI-compatible endpoint)
-- Reading GEMINI_API_KEY with base URL https://generativelanguage.googleapis.com/v1beta/openai
aiStudioProfile :: Text -> ProviderProfile
aiStudioProfile apiKey = ProviderProfile
  { profileName    = "ai-studio"
  , profileBaseUrl = "https://generativelanguage.googleapis.com/v1beta/openai"
  , profileApiKey  = apiKey
  , profileModels  =
      [ "gemini-3.8-flash"
      ]
  }

-- | Kaggle Cloud GPU gateway at http://127.0.0.1:20130/v1
kaggleProfile :: ProviderProfile
kaggleProfile = ProviderProfile
  { profileName    = "kaggle"
  , profileBaseUrl = "http://127.0.0.1:20130/v1"
  , profileApiKey  = "sk-kaggle-local"
  , profileModels  =
      [ "gemma4:A12B"
      ]
  }

-- | Kilo.ai gateway targeting https://ai-gateway.kilo.ai/api/v1
kiloProfile :: Maybe Text -> ProviderProfile
kiloProfile mKey = ProviderProfile
  { profileName    = "kilo"
  , profileBaseUrl = "https://ai-gateway.kilo.ai/api/v1"
  , profileApiKey  = maybe "" id mKey
  , profileModels  =
      [ "nvidia/nemotron-3-ultra-550b-a55b:free"
      ]
  }

-- | OpenRouter gateway targeting https://openrouter.ai/api/v1
openrouterProfile :: Text -> ProviderProfile
openrouterProfile apiKey = ProviderProfile
  { profileName    = "openrouter"
  , profileBaseUrl = "https://openrouter.ai/api/v1"
  , profileApiKey  = apiKey
  , profileModels  = []
  }

-- | Local Ollama OpenAI-compatible endpoint
ollamaProfile :: Maybe Text -> ProviderProfile
ollamaProfile mHost = ProviderProfile
  { profileName    = "ollama"
  , profileBaseUrl = maybe "http://127.0.0.1:11434/v1" (<> "/v1") mHost
  , profileApiKey  = ""
  , profileModels  = []
  }
