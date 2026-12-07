{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Yamaarashi.Flow.Context
-- Description : Repository context discovery and seed rendering utilities
-- Copyright   : (c) Nadia Yvette Chambers, 2025
-- License     : BSD-3-Clause
-- Maintainer  : nadia.yvette.chambers@ik.me
-- Stability   : experimental
--
-- Provides utilities for discovering Cabal source directories, parsing seed
-- specifications, rendering file slices, extracting Haskell API summaries,
-- and building sibling API cribs from @cabal.project.local@ sibling packages.
module Yamaarashi.Flow.Context
  ( -- * Repository layout
    RepoLayout (..)
    -- * Cabal source directory discovery
  , discoverCabalSourceDirs
    -- * Seed specifications
  , SeedSpec (..)
  , parseSeedSpec
  , renderSeedSlice
    -- * cabal.project.local parsing
  , parseLocalProjectPaths
    -- * Haskell API extraction
  , extractHsApiSummary
  , buildSiblingApiCrib
  ) where

import Control.Monad (filterM, forM)
import Data.Char (isSpace, ord, toLower)
import Data.List (isSuffixOf)
import Data.Maybe (mapMaybe)
import qualified Data.Set as Set
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>), makeRelative, takeExtension)
import Text.Read (readMaybe)

-- | Repository layout descriptor aligning with future @gachi-schema@ provider.
data RepoLayout = RepoLayout
  { rlSourceDirs :: [FilePath]
  , rlTestDirs :: [FilePath]
  }
  deriving (Eq, Show)

-- | Seed specification: either a full file or a line slice (1-indexed, inclusive).
data SeedSpec
  = SeedFull FilePath
  | SeedSlice FilePath Int Int
  deriving (Eq, Show)

-- | Parse a seed specification string.
--
-- * @"path/to/File.hs:10-80"@ -> @SeedSlice "path/to/File.hs" 10 80@
-- * Anything else -> @SeedFull@ with the entire string as the path.
parseSeedSpec :: T.Text -> SeedSpec
parseSeedSpec txt =
  case T.splitOn ":" txt of
    [path, range] | not (T.null path) && T.count "-" range == 1 ->
      case T.splitOn "-" range of
        [loStr, hiStr] ->
          case (readMaybe (T.unpack loStr), readMaybe (T.unpack hiStr)) of
            (Just lo, Just hi) | lo > 0 && hi >= lo ->
              SeedSlice (T.unpack path) lo hi
            _ -> SeedFull (T.unpack txt)
        _ -> SeedFull (T.unpack txt)
    _ -> SeedFull (T.unpack txt)

-- | Maximum header lines to include when rendering a slice.
maxHeaderLines :: Int
maxHeaderLines = 40

-- | Render a seed slice from a file relative to a root directory.
--
-- For @SeedSlice rel lo hi@: includes the module\/import header (up to 40 lines)
-- plus the requested line range @[lo..hi]@ (1-indexed, inclusive).
--
-- For @SeedFull rel@: returns the full file text if @<= maxBytes@ UTF-8 bytes,
-- otherwise returns the header plus an explicit truncation notice.
renderSeedSlice :: FilePath -> Int -> SeedSpec -> IO (Either T.Text T.Text)
renderSeedSlice root maxBytes spec = do
  let relPath = case spec of
        SeedFull p -> p
        SeedSlice p _ _ -> p
      absPath = root </> relPath
  exists <- doesFileExist absPath
  if not exists
    then pure $ Left ("Seed file not found: " <> T.pack relPath)
    else do
      content <- TIO.readFile absPath
      let lines_ = T.lines content
          totalLines = length lines_
          byteLen = utf8ByteLen content
      case spec of
        SeedFull _ ->
          if byteLen <= maxBytes
            then pure $ Right content
            else do
              let header = take maxHeaderLines lines_
                  notice =
                    T.pack $
                      "-- [TRUNCATED: "
                        ++ show byteLen
                        ++ " bytes, showing first "
                        ++ show (length header)
                        ++ " lines]"
              pure . Right . T.unlines $ header ++ ["", notice]
        SeedSlice _ lo hi -> do
          let lo' = max 1 lo
              hi' = min totalLines hi
              headerEnd = min maxHeaderLines (lo' - 1)
              header = take headerEnd lines_
              slice =
                if lo' > hi'
                  then []
                  else take (hi' - lo' + 1) (drop (lo' - 1) lines_)
              notice =
                T.pack $
                  "-- [SLICE: lines "
                    ++ show lo'
                    ++ "-"
                    ++ show hi'
                    ++ " of "
                    ++ show totalLines
                    ++ "]"
              rendered =
                if null header
                  then T.unlines (notice : slice)
                  else T.unlines (header ++ ["", notice] ++ slice)
          pure $ Right rendered

-- | Discover Haskell source directories from @.cabal@ files in the repository root.
--
-- Scans all @.cabal@ files for @hs-source-dirs:@ fields (supporting inline and
-- indented multi-line values), deduplicates results, and falls back to existing
-- conventional directories (@["packages", "sublibs", "src", "app", "runtime", "tools"]@)
-- when no @hs-source-dirs:@ entries are found.
discoverCabalSourceDirs :: FilePath -> IO [FilePath]
discoverCabalSourceDirs root = do
  rootExists <- doesDirectoryExist root
  if not rootExists
    then pure []
    else do
      entries <- listDirectory root
      let cabalFiles = filter ((".cabal" `isSuffixOf`) . map toLower) entries
      dirsFromCabal <- concat <$> mapM (parseCabalSourceDirs root) cabalFiles
      let uniqueDirs = Set.toList (Set.fromList dirsFromCabal)
      if not (null uniqueDirs)
        then pure uniqueDirs
        else
          filterM
            doesDirectoryExist
            [root </> d | d <- ["packages", "sublibs", "src", "app", "runtime", "tools"]]
  where
    parseCabalSourceDirs :: FilePath -> FilePath -> IO [FilePath]
    parseCabalSourceDirs rootDir cabalFile = do
      let absPath = rootDir </> cabalFile
      exists <- doesFileExist absPath
      if not exists
        then pure []
        else do
          content <- TIO.readFile absPath
          let vals = extractFieldTokens ["hs-source-dirs:"] (T.lines content)
          pure $ map ((rootDir </>) . T.unpack) vals

-- | Parse local project paths from @cabal.project.local@ content.
--
-- Extracts filesystem entries under @packages:@ and @optional-packages:@
-- stanzas, supporting inline, comma-separated, and indented multi-line values,
-- while ignoring comments (@--@) and remote URLs.
parseLocalProjectPaths :: T.Text -> [FilePath]
parseLocalProjectPaths content =
  map T.unpack
    . filter isLocalPath
    $ extractFieldTokens ["packages:", "optional-packages:"] (T.lines content)
  where
    isLocalPath p =
      not (T.null p)
        && not ("--" `T.isPrefixOf` p)
        && not ("http://" `T.isPrefixOf` p)
        && not ("https://" `T.isPrefixOf` p)
        && not ("git@" `T.isPrefixOf` p)

-- | Extract a compact Haskell API summary from source text.
--
-- Keeps top-level declaration headers for @module@, @data@, @newtype@, @type@,
-- @class@, @pattern@, and top-level type signatures (@foo :: ...@).
extractHsApiSummary :: FilePath -> T.Text -> T.Text
extractHsApiSummary _path content = T.unlines (mapMaybe keepLine (T.lines content))
  where
    keepLine line
      | T.null line = Nothing
      | isSpace (T.head line) = Nothing
      | "--" `T.isPrefixOf` line = Nothing
      | any
          (`T.isPrefixOf` line)
          ["module ", "data ", "newtype ", "type ", "class ", "pattern "] =
          Just (T.stripEnd line)
      | " :: " `T.isInfixOf` line
          && not (any (`T.isPrefixOf` line) ["import ", "instance ", "foreign "]) =
          Just (T.stripEnd line)
      | otherwise = Nothing

-- | Build a sibling API crib from local packages declared in @cabal.project.local@.
--
-- Summarizes @.hs@ files under each sibling directory, strictly capping total
-- output to @maxCribBytes@ UTF-8 bytes.
buildSiblingApiCrib :: FilePath -> Int -> IO T.Text
buildSiblingApiCrib root maxCribBytes = do
  let localPath = root </> "cabal.project.local"
  exists <- doesFileExist localPath
  if not exists
    then pure ""
    else do
      content <- TIO.readFile localPath
      let siblingDirs = parseLocalProjectPaths content
      summaries <- mapM (summarizeDir root) siblingDirs
      let combined = T.unlines (filter (not . T.null) summaries)
      pure $ takeUtf8Bytes maxCribBytes combined
  where
    summarizeDir :: FilePath -> FilePath -> IO T.Text
    summarizeDir rootDir relDir = do
      let absDir = rootDir </> relDir
      exists <- doesDirectoryExist absDir
      if not exists
        then pure ""
        else do
          hsFiles <- findHsFiles absDir
          summaries <- mapM (summarizeFile absDir relDir) hsFiles
          pure $ T.unlines (filter (not . T.null) summaries)

    findHsFiles :: FilePath -> IO [FilePath]
    findHsFiles dir = do
      entries <- listDirectory dir
      paths <- forM entries $ \entry -> do
        if shouldSkipDir entry
          then pure []
          else do
            let path = dir </> entry
            isDir <- doesDirectoryExist path
            if isDir
              then findHsFiles path
              else
                if takeExtension entry == ".hs"
                  then pure [path]
                  else pure []
      pure (concat paths)

    shouldSkipDir :: FilePath -> Bool
    shouldSkipDir name =
      case name of
        '.' : _ -> True
        "dist-newstyle" -> True
        "_build" -> True
        "node_modules" -> True
        _ -> False

    summarizeFile :: FilePath -> FilePath -> FilePath -> IO T.Text
    summarizeFile absDir relDir absFile = do
      content <- TIO.readFile absFile
      let relFile = relDir </> makeRelative absDir absFile
          summary = extractHsApiSummary absFile content
      if T.null summary
        then pure ""
        else pure $ T.unlines ["-- " <> T.pack relFile, T.stripEnd summary]

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------

-- | Extract tokens from indentation-delimited Cabal fields matching any of the
-- given lowercase prefixes (each including the trailing @':'@).
extractFieldTokens :: [T.Text] -> [T.Text] -> [T.Text]
extractFieldTokens prefixes = go
  where
    go [] = []
    go (l : ls) =
      let cleaned = stripLineComment l
          (leadSpace, body) = T.span (\c -> c == ' ' || c == '\t') cleaned
          indent = T.length leadSpace
          bodyLower = T.toLower body
       in case matchPrefix prefixes bodyLower body of
            Nothing -> go ls
            Just rest ->
              let (contLines, remaining) = spanCont indent ls
                  allChunks = rest : map (T.strip . stripLineComment) contLines
               in concatMap splitCabalTokens allChunks ++ go remaining

    matchPrefix [] _ _ = Nothing
    matchPrefix (p : ps) lower orig
      | p `T.isPrefixOf` lower = Just (T.strip (T.drop (T.length p) orig))
      | otherwise = matchPrefix ps lower orig

    spanCont _ [] = ([], [])
    spanCont fieldIndent (x : xs) =
      let cleaned = stripLineComment x
          (leadSpace, body) = T.span (\c -> c == ' ' || c == '\t') cleaned
       in if T.null (T.strip body) || T.length leadSpace > fieldIndent
            then let (more, rest) = spanCont fieldIndent xs in (x : more, rest)
            else ([], x : xs)

stripLineComment :: T.Text -> T.Text
stripLineComment = fst . T.breakOn "--"

-- | Split a Cabal field value into tokens, separating on whitespace and commas
-- while respecting double-quoted strings with backslash escapes.
splitCabalTokens :: T.Text -> [T.Text]
splitCabalTokens = go . T.unpack
  where
    go [] = []
    go (c : cs)
      | isSpace c || c == ',' = go cs
      | c == '"' =
          let (tok, rest) = readQuoted cs
           in T.pack tok : go rest
      | otherwise =
          let (tok, rest) = break (\ch -> isSpace ch || ch == ',') (c : cs)
           in T.pack tok : go rest

    readQuoted [] = ("", [])
    readQuoted ('\\' : ch : cs) =
      let (tok, rest) = readQuoted cs
       in (ch : tok, rest)
    readQuoted ('"' : cs) = ("", cs)
    readQuoted (ch : cs) =
      let (tok, rest) = readQuoted cs
       in (ch : tok, rest)

utf8ByteLen :: T.Text -> Int
utf8ByteLen = T.foldl' (\acc c -> acc + charUtf8Len c) 0

takeUtf8Bytes :: Int -> T.Text -> T.Text
takeUtf8Bytes limit = T.pack . go limit . T.unpack
  where
    go _ [] = []
    go remBytes (c : cs)
      | w <= remBytes = c : go (remBytes - w) cs
      | otherwise = []
      where
        w = charUtf8Len c

charUtf8Len :: Char -> Int
charUtf8Len c
  | n < 0x80 = 1
  | n < 0x800 = 2
  | n < 0x10000 = 3
  | otherwise = 4
  where
    n = ord c