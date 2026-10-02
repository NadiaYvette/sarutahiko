{-# LANGUAGE GADTs #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE DeriveFunctor #-}
{-# LANGUAGE DeriveFoldable #-}
{-# LANGUAGE DeriveTraversable #-}
module Yamaarashi.Flow where

import Data.Hashable (Hashable)
import Data.HashMap.Strict (HashMap)
import qualified Data.HashMap.Strict as HM
import Data.ByteString (ByteString)
import Data.Word (Word64)
import Data.Bits (xor)
import Data.List (foldl')
import qualified Data.ByteString.Char8 as B8
import Crypto.Hash (SHA256, hash) -- We'll use cryptonite if available, otherwise simple hash

-- For portability, we'll use a simple hash if cryptonite not available
-- In practice, you'd want cryptonite for real hashing

-- | A cache key derived from task inputs (e.g., model, prompt, sampling params).
-- We'll use the hash of the serialized inputs as the key.
newtype CacheKey = CacheKey { unCacheKey :: ByteString }
  deriving (Eq, Ord)

instance Hashable CacheKey where
  hashWithSalt s (CacheKey bs) = s `xor` fromIntegral (B8.foldl' ( w -> b * 31 + fromIntegral w) 0 bs)

-- | A simple tag for invalidation (could be a hash of model, sampling, prompt).
newtype InvalidationTag = InvalidationTag { unInvalidationTag :: ByteString }
  deriving (Eq, Ord, Show)

-- | Flow DAG with caching and invalidation.
data Flow es a where
  Pure :: a -> Flow es a
  Bind :: Flow es b -> (b -> Flow es a) -> Flow es a
  -- | A task that produces a value, keyed by cache key and associated tag.
  Task :: CacheKey -> InvalidationTag -> Flow es a -> Flow es a
  -- | Read from cache if tag matches; otherwise compute and store.
  Cached :: CacheKey -> InvalidationTag -> Flow es a -> Flow es a
  -- | Sequence: run first flow, then second (like Bind but without value passing)
  Seq :: Flow es a -> Flow es b -> Flow es b
  -- | Parallel: run two flows concurrently (simplified)
  Par :: Flow es a -> Flow es b -> Flow es (a, b)

-- | Run a flow, returning result, updated effects, and updated cache.
-- The cache maps CacheKey -> (InvalidationTag, a)
runFlow :: Flow es a -> es -> HashMap CacheKey (InvalidationTag, a) -> (a, es, HashMap CacheKey (InvalidationTag, a))
runFlow (Pure a) _ cache = (a, undefined, cache)
runFlow (Bind m f) es cache =
  let (b, es', cache') = runFlow m es cache
      (a, es'', cache'') = runFlow (f b) es' cache'
  in (a, es'', cache'')
runFlow (Seq m1 m2) es cache =
  let (_, es', cache') = runFlow m1 es cache
      (a, es'', cache'') = runFlow m2 es' cache'
  in (a, es'', cache'')
runFlow (Par m1 m2) es cache =
  let (a, es', cache') = runFlow m1 es cache
      (b, es'', cache'') = runFlow m2 es' cache'
  in ((a, b), es'', cache'')
runFlow (Task key tag m) es cache =
  runFlow m es cache
runFlow (Cached key tag m) es cache =
  case HM.lookup key cache of
    Just (tag', a) | tag' == tag -> (a, undefined, cache) -- cache hit
    _ ->
      let (b, es', cache') = runFlow m es cache
          cache'' = HM.insert key (tag, b) cache'
      in (b, es', cache'')

-- | Helper to create a cache key from a string (e.g., serialized inputs).
makeCacheKey :: String -> CacheKey
makeCacheKey str = CacheKey (B8.pack str)

-- | Helper to create an invalidation tag from e.g., model hash, sampling params, prompt hash.
makeInvalidationTag :: String -> InvalidationTag
makeInvalidationTag str = InvalidationTag (B8.pack str)

-- | Helper to compute a simple hash of a string (for demonstration)
simpleHash :: String -> ByteString
simpleHash str = B8.pack (show (hashString str))

hashString :: String -> Int
hashString = foldl' (\c -> \ch -> c * 31 + fromEnum ch) 0

-- | Example: create a task that reads a file (would need Resource effect)
-- readFileTask :: FilePath -> Flow es String
-- readFileTask fp = Task (makeCacheKey ("readFile:" ++ fp)) (makeInvalidationTag "") (Pure undefined)
-- In real implementation, this would interpret the Resource effect

-- | Example: a task that generates text from a prompt
-- generateTask :: String -> Flow es String
-- generateTask prompt = Task (makeCacheKey ("generate:" ++ prompt)) (makeInvalidationTag prompt) (Pure undefined)
