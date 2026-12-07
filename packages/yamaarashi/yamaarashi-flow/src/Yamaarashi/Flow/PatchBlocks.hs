{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- |
-- Module      : Yamaarashi.Flow.PatchBlocks
-- Description : Structured CREATE/EDIT search-replace block protocol and anti-stubbing gate
--
-- Parses, validates, atomically applies, and rolls back structured
-- @<<<CREATE path>>>@ and @<<<EDIT path>>>@ (@<<<SEARCH>>>@/@<<<REPLACE>>>@)
-- worker outputs so Tier-2 direct-synthesis models do not depend on brittle
-- unified diff hunk line numbers.
module Yamaarashi.Flow.PatchBlocks
  ( EditHunk (..)
  , PatchBlock (..)
  , BlockApplyReport (..)
  , hasPatchBlocks
  , parsePatchBlocks
  , hasEmptyUnifiedDiffHunk
  , validatePatchBlocks
  , applySearchReplace
  , applyPatchBlocks
  ) where

import Control.Exception (SomeException, onException, try)
import Control.Monad (forM, forM_, void, when)
import qualified Data.ByteString as BS
import qualified Data.List as L
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Directory (createDirectoryIfMissing, doesFileExist, removeFile)
import System.FilePath (splitDirectories, takeDirectory, (</>))

-- | Single exact substring replacement inside an @<<<EDIT>>>@ block.
data EditHunk = EditHunk
  { ehSearch  :: !Text
  , ehReplace :: !Text
  } deriving stock (Eq, Show)

-- | File mutation directive extracted from model output.
data PatchBlock
  = CreateBlock !FilePath !Text
  | EditBlock !FilePath ![EditHunk]
  deriving stock (Eq, Show)

-- | Summary of an atomic block application batch.
data BlockApplyReport = BlockApplyReport
  { barTouchedFiles :: ![FilePath]
  , barLinesChanged :: !Int
  } deriving stock (Eq, Show)

-- | Detect whether model output contains structured @<<<CREATE@ or @<<<EDIT@ blocks.
hasPatchBlocks :: Text -> Bool
hasPatchBlocks txt =
  any isBlockOpener (T.lines txt)
  where
    isBlockOpener raw =
      let l = T.strip raw
      in ("<<<CREATE " `T.isPrefixOf` l || "<<<EDIT " `T.isPrefixOf` l)
         && ">>>" `T.isSuffixOf` l

-- | Parse @<<<CREATE path>>>@ and @<<<EDIT path>>>@ blocks from raw text.
parsePatchBlocks :: Text -> Either Text [PatchBlock]
parsePatchBlocks raw = go (T.lines raw) []
  where
    stripPrefixSuffix pref suf line =
      let s = T.strip line
      in if pref `T.isPrefixOf` s && suf `T.isSuffixOf` s
           then Just (T.strip (T.drop (T.length pref) (T.dropEnd (T.length suf) s)))
           else Nothing

    parseCreateHeader = stripPrefixSuffix "<<<CREATE " ">>>"
    parseEditHeader   = stripPrefixSuffix "<<<EDIT " ">>>"
    isEnd l           = T.strip l == "<<<END>>>"
    isSearch l        = T.strip l == "<<<SEARCH>>>"
    isReplace l       = T.strip l == "<<<REPLACE>>>"

    sanitizePath pTxt =
      let stripped = T.strip pTxt
          noAb = if "a/" `T.isPrefixOf` stripped || "b/" `T.isPrefixOf` stripped
                   then T.drop 2 stripped
                   else stripped
          fp = T.unpack noAb
          segs = splitDirectories fp
      in if T.null noAb || "/" `T.isPrefixOf` noAb || ".." `elem` segs
           then Left ("Invalid relative patch path: " <> pTxt)
           else Right fp

    go [] [] = Left "No <<<CREATE>>> or <<<EDIT>>> blocks found in model output"
    go [] acc = Right (reverse acc)
    go (l:ls) acc = case parseCreateHeader l of
      Just rawPath -> do
        fp <- sanitizePath rawPath
        (body, rest) <- takeUntilEnd fp ls []
        go rest (CreateBlock fp (stripOuterCodeFence body) : acc)
      Nothing -> case parseEditHeader l of
        Just rawPath -> do
          fp <- sanitizePath rawPath
          (hunks, rest) <- parseEditHunks fp ls []
          if null hunks
            then Left ("<<<EDIT " <> T.pack fp <> ">>> contains no <<<SEARCH>>>/<<<REPLACE>>> sections")
            else go rest (EditBlock fp hunks : acc)
        Nothing -> go ls acc

    takeUntilEnd fp [] _ = Left ("Unclosed block for " <> T.pack fp <> " (missing <<<END>>>)")
    takeUntilEnd fp (l:ls) acc
      | isEnd l   = Right (T.unlines (reverse acc), ls)
      | otherwise = takeUntilEnd fp ls (l : acc)

    stripOuterCodeFence txt =
      let ls = T.lines txt
      in case ls of
           (firstL : rest)
             | "```" `T.isPrefixOf` T.strip firstL
             , not (null rest)
             , T.strip (last rest) == "```" -> T.unlines (init rest)
           _ -> txt

    parseEditHunks _ [] acc = Right (reverse acc, [])
    parseEditHunks fp (l:ls) acc
      | isSearch l = do
          (searchBody, afterSearch) <- takeUntilReplace fp ls []
          (replaceBody, afterEnd)  <- takeUntilEnd fp afterSearch []
          parseEditHunks fp afterEnd (EditHunk searchBody replaceBody : acc)
      | isEnd l = parseEditHunks fp ls acc
      | T.null (T.strip l) = parseEditHunks fp ls acc
      | Just _ <- parseCreateHeader l = Right (reverse acc, l:ls)
      | Just _ <- parseEditHeader l   = Right (reverse acc, l:ls)
      | otherwise = Right (reverse acc, ls)

    takeUntilReplace fp [] _ = Left ("Unclosed <<<SEARCH>>> in <<<EDIT " <> T.pack fp <> ">>> (missing <<<REPLACE>>>)")
    takeUntilReplace fp (l:ls) acc
      | isReplace l = Right (T.unlines (reverse acc), ls)
      | otherwise   = takeUntilReplace fp ls (l : acc)

-- | Check whether a unified diff section contains empty stub hunks such as @@@ -0,0 +0,0 @@@.
hasEmptyUnifiedDiffHunk :: Text -> Bool
hasEmptyUnifiedDiffHunk txt =
  any (\l -> T.strip l == "@@ -0,0 +0,0 @@") (T.lines txt)

-- | Lower-bound anti-stubbing check run before invoking @cabal@.
-- Rejects new Haskell library modules under @src/@ with fewer than 15
-- implementation lines or placeholder @undefined@/stub bodies.
validatePatchBlocks :: [PatchBlock] -> Either Text ()
validatePatchBlocks [] = Left "ANTI_STUB_REJECT: empty patch block list"
validatePatchBlocks blocks = forM_ blocks $ \blk -> case blk of
  EditBlock _ hunks ->
    forM_ hunks $ \h ->
      when (T.null (ehSearch h)) $
        Left "ANTI_STUB_REJECT: empty <<<SEARCH>>> pattern in <<<EDIT>>> block"
  CreateBlock relPath body ->
    when (isSrcHaskell relPath) $ do
      let codeLines = extractCodeLines body
      when (length codeLines < 15) $
        Left
          ( "ANTI_STUB_REJECT: new Haskell module "
          <> T.pack relPath
          <> " has only "
          <> T.pack (show (length codeLines))
          <> " non-blank/non-comment implementation lines (minimum 15 required)"
          )
      case findPlaceholderBody codeLines of
        Just badLine ->
          Left
            ( "ANTI_STUB_REJECT: placeholder stub body in "
            <> T.pack relPath
            <> ": "
            <> T.take 120 badLine
            )
        Nothing -> pure ()
  where
    isSrcHaskell fp =
      ".hs" `L.isSuffixOf` fp && ("src/" `L.isPrefixOf` fp || "/src/" `L.isInfixOf` fp)

    extractCodeLines txt =
      go False (T.lines txt) []
      where
        go _ [] acc = reverse acc
        go inBlock (raw:rest) acc =
          let s = T.strip raw
              stripLineComment t = fst (T.breakOn "--" t)
          in if inBlock
               then if "-}" `T.isInfixOf` s
                      then go False rest acc
                      else go True rest acc
               else if "{-#" `T.isPrefixOf` s
                 then go False rest acc
                 else if "{-" `T.isPrefixOf` s
                   then go (not ("-}" `T.isInfixOf` s)) rest acc
                   else
                     let codeOnly = T.strip (stripLineComment s)
                     in if T.null codeOnly
                          then go False rest acc
                          else go False rest (codeOnly : acc)

    findPlaceholderBody = L.find isStubLine
    isStubLine l =
      let lower = T.toLower l
      in "= undefined" `T.isInfixOf` lower
         || "=undefined" `T.isInfixOf` lower
         || "= error \"stub" `T.isInfixOf` lower
         || "= error \"todo" `T.isInfixOf` lower
         || "= error \"not implemented" `T.isInfixOf` lower

-- | Apply ordered exact-match substring replacements to file text, failing if any
-- @SEARCH@ section matches 0 times or more than once.
applySearchReplace :: FilePath -> Text -> [EditHunk] -> Either Text Text
applySearchReplace relPath initial = foldMText initial
  where
    dropTrail t = fromMaybe t (T.stripSuffix "\n" t)

    foldMText txt [] = Right txt
    foldMText txt (EditHunk s r : rest) =
      let trimmedS = dropTrail s
          trimmedR = dropTrail r
          matchesExact = T.breakOnAll s txt
          (needle, repl, hits) =
            if length matchesExact == 1
              then (s, r, matchesExact)
              else (trimmedS, trimmedR, T.breakOnAll trimmedS txt)
      in if T.null needle
           then Left ("Empty <<<SEARCH>>> block for " <> T.pack relPath)
           else case hits of
             [] ->
               Left
                 ( "<<<SEARCH>>> pattern not found in "
                 <> T.pack relPath
                 <> " (first 120 chars: "
                 <> T.take 120 (T.filter (/= '\r') needle)
                 <> ")"
                 )
             [(before, afterMatched)] ->
               let remainder = T.drop (T.length needle) afterMatched
               in foldMText (before <> repl <> remainder) rest
             manyHits ->
               Left
                 ( "Ambiguous <<<SEARCH>>> match ("
                 <> T.pack (show (length manyHits))
                 <> " occurrences) in "
                 <> T.pack relPath
                 <> "; include more surrounding context."
                 )

-- | Atomically validate, apply, and rollback on failure across a batch of 'PatchBlock's.
applyPatchBlocks :: FilePath -> [PatchBlock] -> IO (Either Text BlockApplyReport)
applyPatchBlocks wtDir blocks = case validatePatchBlocks blocks of
  Left err -> pure (Left err)
  Right () -> do
    let relPaths = L.nub [blockPath b | b <- blocks]
    snapshots <- forM relPaths $ \rp -> do
      let full = wtDir </> rp
      ex <- doesFileExist full
      if ex
        then do
          rawBs <- BS.readFile full
          pure (rp, Just rawBs)
        else pure (rp, Nothing)
    let snapMap = Map.fromList snapshots
        restoreAll = forM_ snapshots $ \(rp, mBs) -> do
          let full = wtDir </> rp
          case mBs of
            Just bs -> createDirectoryIfMissing True (takeDirectory full) >> BS.writeFile full bs
            Nothing -> void (try @SomeException (removeFile full))

        applyAll = flip onException restoreAll $ go Map.empty 0 blocks

        go curTexts totalLines [] = do
          forM_ (Map.toList curTexts) $ \(rp, txt) -> do
            let full = wtDir </> rp
            createDirectoryIfMissing True (takeDirectory full)
            TIO.writeFile full txt
          pure (Right (BlockApplyReport relPaths totalLines))
        go curTexts totalLines (blk : rest) = case blk of
          CreateBlock rp body ->
            let linesCount = max 1 (length (T.lines body))
            in go (Map.insert rp body curTexts) (totalLines + linesCount) rest
          EditBlock rp hunks -> do
            baseTxt <- case Map.lookup rp curTexts of
              Just t -> pure (Right t)
              Nothing -> case Map.lookup rp snapMap of
                Just (Just _) -> Right <$> TIO.readFile (wtDir </> rp)
                _ -> pure (Left ("Target file does not exist for <<<EDIT " <> T.pack rp <> ">>>"))
            case baseTxt of
              Left err -> pure (Left err)
              Right txt -> case applySearchReplace rp txt hunks of
                Left err -> pure (Left err)
                Right updated ->
                  let deltaLines = max 1 (sum [length (T.lines (ehReplace h)) | h <- hunks])
                  in go (Map.insert rp updated curTexts) (totalLines + deltaLines) rest

    res <- applyAll
    case res of
      Left err -> restoreAll >> pure (Left err)
      Right r  -> pure (Right r)
  where
    blockPath (CreateBlock rp _) = rp
    blockPath (EditBlock rp _)   = rp
