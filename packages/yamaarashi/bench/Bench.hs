module Main where
import Criterion.Main
import Yamaarashi
main = defaultMain [
    bench "yield/await/fold" $ nfIO $ do
      let s = fold (+) 0 (yield 1 (yield 2 (yield 3 (Stream $ pure Nothing))))
      fold (+) 0 s >>= print
  ]
