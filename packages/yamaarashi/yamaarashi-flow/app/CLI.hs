module Main (main) where

import qualified Yamaarashi.Daemon.Control as Ctl

main :: IO ()
main = Ctl.runCli
