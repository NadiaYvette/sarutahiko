{-# LANGUAGE LambdaCase #-}
module Yamaarashi.Harness where

import Yamaarashi
import Yamaarashi.Flow
import Data.Hashable (Hashable)
import Data.HashMap.Strict (HashMap)
import qualified Data.HashMap.Strict as HM
import Control.Monad.State.Strict
import Control.Monad.Reader
import Control.Monad.Writer.Strict
import Control.Monad.Except

-- | A simple effect carrier using Reader r, State s, Writer w, Except e.
type Eff r s w e a = ReaderT r (StateT s (WriterT w (Except e))) a

runEff :: Eff r s w e a -> r -> s -> (Either e (a, s, w))
runEff m r s = runExcept $ runWriterT $ flip evalStateT s $ runReaderT m r

-- | Dummy effect signatures for demonstration.
data DummyEffect = DummyEffect deriving Show

-- | Interpret a Flow using the Eff carrier.
runFlowEff :: (Hashable key, Show key) => Flow key a -> Eff r s w e a -> r -> s -> HashMap key a -> (Either e (a, s, w, HashMap key a))
runFlowEff flow eff r s cache =
  let (a, _, cache') = runFlow flow undefined cache
  in case runEff eff r s of
       Left e -> (Left e, s, undefined, cache')
       Right (res, s', w) -> (Right (res, s', w, cache'), s', w, cache')
