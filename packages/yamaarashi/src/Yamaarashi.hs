{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE LambdaCase #-}
module Yamaarashi where

import Prelude hiding (map, filter)
import Control.Applicative
import Control.Monad (void)
import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.Async (async, waitCatch)
import Control.Exception (SomeException)

-- | Stream type: producer of values in a monad.
newtype Stream m a = Stream { runStream :: m (Maybe (a, Stream m a)) }

-- | Produce a value and continue with the given stream.
yield :: Monad m => a -> Stream m a -> Stream m a
yield a rest = Stream $ pure (Just (a, rest))

-- | Request a value from the stream; returns Nothing if empty.
await :: Monad m => Stream m a -> m (Maybe a)
await (Stream m) = m >>= \case
    Nothing -> pure Nothing
    Just (a, _) -> pure (Just a)

-- | Left fold over the stream.
fold :: Monad m => (b -> a -> b) -> b -> Stream m a -> m b
fold f z (Stream m) = m >>= \case
    Nothing -> pure z
    Just (a, rest) -> fold f (f z a) rest

-- | Concatenate two streams.
append :: Monad m => Stream m a -> Stream m a -> Stream m a
append (Stream m1) (Stream m2) = Stream $ do
    mv <- m1
    case mv of
        Nothing -> m2
        Just (a, rest) -> pure (Just (a, append rest (Stream m2)))

-- | Map a function over the stream.
map :: Monad m => (a -> b) -> Stream m a -> Stream m b
map f (Stream m) = Stream $ do
    mv <- m
    case mv of
        Nothing -> pure Nothing
        Just (a, rest) -> pure (Just (f a, map f rest))

-- | Filter the stream.
filter :: Monad m => (a -> Bool) -> Stream m a -> Stream m a
filter p (Stream m) = Stream $ do
    mv <- m
    case mv of
        Nothing -> pure Nothing
        Just (a, rest) -> if p a
            then pure (Just (a, filter p rest))
            else runStream (filter p rest)

-- | Zip two streams together.
zipWith :: Monad m => (a -> b -> c) -> Stream m a -> Stream m b -> Stream m c
zipWith f (Stream m1) (Stream m2) = Stream $ do
    mv1 <- m1
    mv2 <- m2
    case (mv1, mv2) of
        (Nothing, _) -> pure Nothing
        (_, Nothing) -> pure Nothing
        (Just (a, rest1), Just (b, rest2)) -> pure (Just (f a b, zipWith f rest1 rest2))

-- | Take n elements from the stream.
take :: Monad m => Int -> Stream m a -> Stream m a
take n _ | n <= 0 = Stream $ pure Nothing
take n (Stream m) = Stream $ do
    mv <- m
    case mv of
        Nothing -> pure Nothing
        Just (a, rest) -> pure (Just (a, take (n-1) rest))

-- | Drop n elements from the stream.
drop :: Monad m => Int -> Stream m a -> Stream m a
drop n s | n <= 0 = s
drop n (Stream m) = Stream $ do
    mv <- m
    case mv of
        Nothing -> pure Nothing
        Just (_, rest) -> drop (n-1) rest

-- | Concurrency strategy wrappers.
newtype Serial m a = Serial { unSerial :: m a }
newtype Async m a = Async { unAsync :: m a }
newtype Interleaved m a = Interleaved { unInterleaved :: m a }
newtype Parallel m a = Parallel { unParallel :: m a }

runSerial :: Monad m => Serial m a -> m a
runSerial (Serial ma) = ma

runAsync :: Monad m => Async m a -> m a
runAsync (Async ma) = ma

runInterleaved :: Monad m => Interleaved m a -> m a
runInterleaved (Interleaved ma) = ma

runParallel :: Monad m => Parallel m a -> m ()
runParallel (Parallel ma) = void ma

-- | Semigroup instance for streams (append).
instance Monad m => Semigroup (Stream m a) where
    (<>) = append

-- | Monoid instance for streams (empty stream).
instance Monad m => Monoid (Stream m a) where
    mempty = Stream $ pure Nothing
    mappend = (<>)

