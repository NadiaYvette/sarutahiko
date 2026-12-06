{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Utai.Env
-- Description : XDG Base Directory environment file loader for Utai credentials & gateways
--
-- Resolves configuration variables from process environment first, falling back to:
--   1. @$XDG_CONFIG_HOME\/utai\/env@ (defaulting to @$HOME\/.config\/utai\/env@)
--   2. @$XDG_CONFIG_DIRS\/utai\/env@ (colon-separated; default @\/etc\/xdg@)
module Utai.Env
  ( lookupUtaiEnv
  , utaiEnvSearchPaths
  , parseUtaiEnvFile
  , lookupUtaiEnvFromFiles
  ) where

import Data.Char (isSpace)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Directory (doesFileExist)
import System.Environment (lookupEnv)

-- | Return ordered candidate @utai\/env@ file paths per XDG Base Directory spec.
utaiEnvSearchPaths :: IO [FilePath]
utaiEnvSearchPaths = do
  mXdgHome <- lookupEnv "XDG_CONFIG_HOME"
  mHome    <- lookupEnv "HOME"
  mXdgDirs <- lookupEnv "XDG_CONFIG_DIRS"
  let homeCfg = case filter (not . null) [maybe "" id mXdgHome] of
        (d : _) -> [d <> "/utai/env"]
        []      -> case mHome of
          Just h | not (null h) -> [h <> "/.config/utai/env"]
          _                     -> []
      sysDirs = case mXdgDirs of
        Just ds | not (null ds) -> splitColons ds
        _                       -> ["/etc/xdg"]
      sysCfgs = [d <> "/utai/env" | d <- sysDirs, not (null d)]
  pure (homeCfg <> sysCfgs)
  where
    splitColons :: String -> [String]
    splitColons [] = []
    splitColons s =
      let (h, t) = break (== ':') s
      in h : case t of
           []     -> []
           (_:t') -> splitColons t'

-- | Parse POSIX @KEY=VALUE@ or @export KEY=VALUE@ assignments from env file contents.
parseUtaiEnvFile :: T.Text -> Map String String
parseUtaiEnvFile = foldl' step Map.empty . T.lines
  where
    step acc rawLine =
      let line = T.strip rawLine
      in if T.null line || "#" `T.isPrefixOf` line
           then acc
           else
             let body = case T.stripPrefix "export " line of
                   Just rest -> T.stripStart rest
                   Nothing   -> line
             in case T.breakOn "=" body of
                  (kTxt, rest)
                    | not (T.null rest)
                    , let k = T.unpack (T.strip kTxt)
                    , validEnvKey k ->
                        let vTxt = stripQuotes (T.strip (T.drop 1 rest))
                        in Map.insert k (T.unpack vTxt) acc
                  _ -> acc

    validEnvKey :: String -> Bool
    validEnvKey [] = False
    validEnvKey cs = all (\c -> c == '_' || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) cs

    stripQuotes :: T.Text -> T.Text
    stripQuotes t
      | T.length t >= 2 && "\"" `T.isPrefixOf` t && "\"" `T.isSuffixOf` t =
          T.drop 1 (T.dropEnd 1 t)
      | T.length t >= 2 && "'" `T.isPrefixOf` t && "'" `T.isSuffixOf` t =
          T.drop 1 (T.dropEnd 1 t)
      | otherwise = T.strip (T.takeWhile (/= '#') t)

-- | Look up @key@ from a list of env files (first existing definition wins).
lookupUtaiEnvFromFiles :: [FilePath] -> String -> IO (Maybe String)
lookupUtaiEnvFromFiles [] _ = pure Nothing
lookupUtaiEnvFromFiles (p : ps) key = do
  exists <- doesFileExist p
  if not exists
    then lookupUtaiEnvFromFiles ps key
    else do
      txt <- TIO.readFile p
      case Map.lookup key (parseUtaiEnvFile txt) of
        Just v | not (all isSpace v) -> pure (Just v)
        _                            -> lookupUtaiEnvFromFiles ps key

-- | Look up a Utai configuration variable: process environment first, then XDG @utai\/env@ files.
lookupUtaiEnv :: String -> IO (Maybe String)
lookupUtaiEnv key = do
  mEnv <- lookupEnv key
  case mEnv of
    Just v | not (all isSpace v) -> pure (Just v)
    _ -> do
      paths <- utaiEnvSearchPaths
      lookupUtaiEnvFromFiles paths key
