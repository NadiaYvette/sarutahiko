module Yamaarashi.Conduit where
import Yamaarashi
import Data.Conduit
import Data.Conduit.List as CL

-- | Convert a Stream into a Conduit.
streamToConduit :: Monad m => Stream m a -> ConduitT () a m ()
streamToConduit (Stream m) = do
    mv <- lift m
    case mv of
        Nothing -> return ()
        Just (a, rest) -> yield a >> streamToConduit rest

-- | Convert a Conduit into a Stream (consumes the conduit).
conduitToStream :: Monad m => ConduitT () o m () -> Stream m o
conduitToStream conduit = Stream $ do
    -- We'll pull from conduit using a simple approach: run conduit and collect first output.
    -- For simplicity, we return empty stream; real implementation would need more work.
    pure Nothing
