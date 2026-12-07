{-# LANGUAGE OverloadedStrings #-}

module ContextSpec (contextTests) where

import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.FilePath ((</>))
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertEqual, testCase)
import Yamaarashi.Flow.Context

contextTests :: TestTree
contextTests =
  testGroup
    "Yamaarashi.Flow.Context"
    [ testCase "parseSeedSpec parses line slices and full paths" $ do
        assertEqual "slice" (SeedSlice "src/Foo.hs" 10 80) (parseSeedSpec "src/Foo.hs:10-80")
        assertEqual "full" (SeedFull "src/Foo.hs") (parseSeedSpec "src/Foo.hs")
        assertEqual "invalid range" (SeedFull "src/Foo.hs:80-10") (parseSeedSpec "src/Foo.hs:80-10")
    , testCase "parseLocalProjectPaths handles multi-line stanzas, comments, quotes, URLs" $ do
        let txt =
              T.unlines
                [ "-- header comment"
                , "packages:"
                , "  ../polytropos/polytropos-core"
                , "  -- skipped"
                , "  \"../my dir/pkg\""
                , "  https://example.com/foo.tar.gz"
                , ""
                , "package unrelated"
                , "  tests: True"
                , ""
                , "optional-packages: ../smirk/smirk, ../penelope/penelope-core"
                ]
        assertEqual
          "paths"
          ["../polytropos/polytropos-core", "../my dir/pkg", "../smirk/smirk", "../penelope/penelope-core"]
          (parseLocalProjectPaths txt)
    , testCase "extractHsApiSummary keeps headers and top-level signatures only" $ do
        let src =
              T.unlines
                [ "module Foo (Bar(..), runBar) where"
                , "import Data.Text"
                , "data Bar = Bar Int"
                , "runBar :: Bar -> Int"
                , "runBar (Bar n) = helper n"
                , "  where"
                , "    helper :: Int -> Int"
                , "    helper x = x + 1"
                ]
            summary = extractHsApiSummary "Foo.hs" src
        assertBool "module" ("module Foo" `T.isInfixOf` summary)
        assertBool "data" ("data Bar = Bar Int" `T.isInfixOf` summary)
        assertBool "sig" ("runBar :: Bar -> Int" `T.isInfixOf` summary)
        assertBool "no local sig" (not ("helper :: Int -> Int" `T.isInfixOf` summary))
    , testCase "discoverCabalSourceDirs stops at next stanza field" $ do
        let tmp = "/tmp/yama-ctx-spec-discover"
        removePathForcibly tmp
        createDirectoryIfMissing True tmp
        TIO.writeFile
          (tmp </> "demo.cabal")
          ( T.unlines
              [ "library"
              , "  hs-source-dirs:"
              , "    src"
              , "    gen"
              , "  exposed-modules:"
              , "    Demo.Core"
              ]
          )
        dirs <- discoverCabalSourceDirs tmp
        removePathForcibly tmp
        assertEqual "dirs" [tmp </> "gen", tmp </> "src"] dirs
    , testCase "buildSiblingApiCrib summarizes sibling .hs and caps bytes" $ do
        let tmp = "/tmp/yama-ctx-spec-crib"
        removePathForcibly tmp
        createDirectoryIfMissing True (tmp </> "sib" </> "src")
        createDirectoryIfMissing True (tmp </> "sib" </> "dist-newstyle")
        TIO.writeFile (tmp </> "cabal.project.local") "packages:\n  sib\n"
        TIO.writeFile (tmp </> "sib" </> "src" </> "Sib.hs") "module Sib where\ndata Tok = Tok\n"
        TIO.writeFile (tmp </> "sib" </> "dist-newstyle" </> "Gen.hs") "module Gen where\ndata Ignore = Ignore\n"
        crib <- buildSiblingApiCrib tmp 6144
        removePathForcibly tmp
        assertBool "contains Sib" ("data Tok = Tok" `T.isInfixOf` crib)
        assertBool "skips dist-newstyle" (not ("Ignore" `T.isInfixOf` crib))
        assertBool "relative header" ("-- sib/src/Sib.hs" `T.isInfixOf` crib)
    ]