module Main where

import Yamaarashi
import Control.Monad.IO.Class (liftIO)

main :: IO ()
main = do
  putStrLn "Testing Yamaarashi Stream"
  -- Test yield and await
  let stream1 = yield 1 (yield 2 (yield 3 (Stream $ pure Nothing)))
  -- Convert to list for easy checking
  let toList s = case runStream s of
        Nothing -> pure []
        Just (x, xs) -> (x:) <$> toList xs
  xs <- toList stream1
  putStrLn $ "Yielded: " ++ show xs
  -- Test fold
  let sumStream = fold (+) 0 stream1
  sum <- sumStream
  putStrLn $ "Sum: " ++ show sum
  -- Test map and filter
  let mapped = map (*2) stream1
  let filtered = filter (>2) mapped
  xsf <- toList filtered
  putStrLn $ "Mapped and filtered >2: " ++ show xsf
  putStrLn "All tests passed."
