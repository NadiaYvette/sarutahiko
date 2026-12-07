{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE StrictData #-}

-- |
-- Module      : Yamaarashi.Flow.WorkDAG
-- Description : WorkDAG lifecycle commands (abort, revive, replace), Kahn cycle check, & Tier-0 admission gate
--
-- Provides ACID SQLite WorkDAG transitions usable by humans and any Tier-1
-- orchestrator: orderly abort (@undead@), revival (@pending@), atomic
-- boundary-preserving sub-DAG splicing (@superseded@ + Kahn verification),
-- and Tier-0 pre-flight prompt/seed admission control.
module Yamaarashi.Flow.WorkDAG
  ( -- * Tier-0 Admission Control
    AdmissionPolicy (..)
  , AdmissionDecision (..)
  , defaultAdmissionPolicy
  , formatNeedsSubdivision
  , checkTier2Admission
  , enforceTier2Admission

    -- * Schema & Runner State Lifecycle
  , initWorkDagSchema
  , ensurePacketRow
  , markPacketRunning
  , markPacketCompleted
  , markPacketFailed
  , markPacketUndead
  , checkAbortRequested

    -- * WorkDAG Operators (abort / revive / replace)
  , AbortOutcome (..)
  , ReplacementPacket (..)
  , ReplaceResult (..)
  , kahnCheckAcyclic
  , computeSubDagBoundaries
  , abortPacket
  , revivePacket
  , replacePacket
  , replacePacketFromFiles
  ) where

import Control.Exception (SomeException, onException, try)
import Control.Monad (forM_, unless, void)
import qualified Data.Aeson as Aeson
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import qualified Database.SQLite3 as SQLite
import qualified Dhall.Import
import qualified Dhall.JSON
import System.Directory (doesFileExist)
import System.Posix.Signals (sigTERM, signalProcessGroup)

import qualified Yamaarashi.Daemon.Store as Store
import qualified Yamaarashi.Flow.Ledger as Ledger
import Yamaarashi.Flow.PacketCodec
  ( TaskPacket (..)
  , decodePacketResilient
  , isDhallFile
  )

--------------------------------------------------------------------------------
-- Tier-0 Admission Control
--------------------------------------------------------------------------------

-- | Sizing thresholds enforced before dispatching a non-scripted Tier-2 LLM turn.
data AdmissionPolicy = AdmissionPolicy
  { apMaxPromptBytes :: !Int
  , apMaxSeeds       :: !Int
  , apForceOversized :: !Bool
  } deriving stock (Eq, Show)

-- | Default Tier-0 sizing limits (80 KiB prompt, 6 seed files).
defaultAdmissionPolicy :: AdmissionPolicy
defaultAdmissionPolicy = AdmissionPolicy
  { apMaxPromptBytes = 81920
  , apMaxSeeds       = 6
  , apForceOversized = False
  }

-- | Pure Tier-0 admission result.
data AdmissionDecision
  = AdmissionApproved
  | AdmissionNeedsSubdivision !Text
  deriving stock (Eq, Show)

-- | Format a single @NEEDS_SUBDIVISION:@ banner without duplicate prefixing.
formatNeedsSubdivision :: Int -> Int -> Int -> Int -> Text
formatNeedsSubdivision promptBytes maxBytes seedCount maxSeeds =
  "NEEDS_SUBDIVISION: prompt_bytes="
    <> T.pack (show promptBytes)
    <> " (max="
    <> T.pack (show maxBytes)
    <> "), seeds="
    <> T.pack (show seedCount)
    <> " (max="
    <> T.pack (show maxSeeds)
    <> "). Subdivide packet and splice via `yamaarashi-exec replace` or pass --force-oversized."

-- | Pure sizing gate rejecting oversized Tier-2 packets in 0 LLM turns.
checkTier2Admission :: AdmissionPolicy -> Int -> Int -> AdmissionDecision
checkTier2Admission policy promptBytes seedCount
  | apForceOversized policy = AdmissionApproved
  | promptBytes > apMaxPromptBytes policy || seedCount > apMaxSeeds policy =
      AdmissionNeedsSubdivision
        (formatNeedsSubdivision promptBytes (apMaxPromptBytes policy) seedCount (apMaxSeeds policy))
  | otherwise = AdmissionApproved

-- | Enforce Tier-0 admission control and persist @NEEDS_SUBDIVISION@ +
-- @state = 'undead'@ if rejected.
enforceTier2Admission
  :: FilePath
  -> TaskPacket
  -> FilePath
  -> FilePath
  -> AdmissionPolicy
  -> Int
  -> Int
  -> IO (Either Text ())
enforceTier2Admission dbPath pkt repoRoot packetPath policy promptBytes seedCount =
  case checkTier2Admission policy promptBytes seedCount of
    AdmissionApproved -> pure (Right ())
    AdmissionNeedsSubdivision reason -> do
      initWorkDagSchema dbPath
      ensurePacketRow dbPath pkt repoRoot packetPath
      Store.withStoreDb dbPath $ \db -> do
        SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
        flip onException (void (try @SomeException (SQLite.exec db "ROLLBACK;"))) $ do
          stmt <- SQLite.prepare db
            "UPDATE packets SET state = 'undead', worker_pid = NULL, abort_reason = ? WHERE packet_id = ?;"
          SQLite.bind stmt [SQLite.SQLText reason, SQLite.SQLText (packetId pkt)]
          _ <- SQLite.step stmt
          SQLite.finalize stmt
          logEventConn db (packetId pkt) "NEEDS_SUBDIVISION" reason
          SQLite.exec db "COMMIT;"
      pure (Left reason)

--------------------------------------------------------------------------------
-- Schema & Runner State Lifecycle
--------------------------------------------------------------------------------

-- | Ensure WorkDAG, task ledger, and abort columns exist idempotently.
initWorkDagSchema :: FilePath -> IO ()
initWorkDagSchema dbPath = do
  Store.initDaemonStore dbPath
  Ledger.initTaskLedger dbPath
  Store.withStoreDb dbPath $ \db -> do
    cols <- fetchPacketColumns db
    unless ("abort_requested" `Set.member` cols) $
      SQLite.exec db "ALTER TABLE packets ADD COLUMN abort_requested INT NOT NULL DEFAULT 0;"
    unless ("abort_reason" `Set.member` cols) $
      SQLite.exec db "ALTER TABLE packets ADD COLUMN abort_reason TEXT;"
    unless ("superseded_by" `Set.member` cols) $
      SQLite.exec db "ALTER TABLE packets ADD COLUMN superseded_by TEXT;"

fetchPacketColumns :: SQLite.Database -> IO (Set.Set Text)
fetchPacketColumns db = do
  stmt <- SQLite.prepare db "PRAGMA table_info(packets);"
  cols <- go stmt Set.empty
  SQLite.finalize stmt
  pure cols
  where
    go s acc = SQLite.step s >>= \case
      SQLite.Row -> do
        name <- SQLite.column s 1 >>= colText
        go s (Set.insert name acc)
      SQLite.Done -> pure acc

-- | Ensure a packet row exists in @packets@ before updating runtime state.
ensurePacketRow :: FilePath -> TaskPacket -> FilePath -> FilePath -> IO ()
ensurePacketRow dbPath pkt repoRoot pktPath = do
  initWorkDagSchema dbPath
  let arcId  = fromMaybe "ARC-DEFAULT" (packetArcId pkt)
      campId = "CAMPAIGN-DEFAULT"
  Store.withStoreDb dbPath $ \db -> do
    SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
    flip onException (void (try @SomeException (SQLite.exec db "ROLLBACK;"))) $ do
      ensureParentCampaignAndArc db campId arcId
      stmt <- SQLite.prepare db
        "INSERT OR IGNORE INTO packets \
        \(packet_id, arc_id, campaign_id, repo_dir, packet_path, spec_json, priority, pert_most_likely, state, gate_role, attempt, version, abort_requested) \
        \VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'pending', 'ImplUnderFrozenGate', 0, 1, 0);"
      SQLite.bind stmt
        [ SQLite.SQLText (packetId pkt)
        , SQLite.SQLText arcId
        , SQLite.SQLText campId
        , SQLite.SQLText (T.pack repoRoot)
        , SQLite.SQLText (T.pack pktPath)
        , SQLite.SQLText (packetRawYaml pkt)
        , SQLite.SQLInteger (fromIntegral (packetPriority pkt))
        , SQLite.SQLInteger (fromIntegral (packetPertMostLikely pkt))
        ]
      _ <- SQLite.step stmt
      SQLite.finalize stmt
      forM_ (packetDependsOn pkt) $ \dep -> do
        stmtD <- SQLite.prepare db "INSERT OR IGNORE INTO packet_deps (packet_id, dep_id) VALUES (?, ?);"
        SQLite.bind stmtD [SQLite.SQLText (packetId pkt), SQLite.SQLText dep]
        _ <- SQLite.step stmtD
        SQLite.finalize stmtD
      SQLite.exec db "COMMIT;"

-- | Record that a runner process owns the packet in @running@ state.
markPacketRunning :: FilePath -> TaskPacket -> FilePath -> FilePath -> Int -> IO ()
markPacketRunning dbPath pkt repoRoot pktPath osPid = do
  ensurePacketRow dbPath pkt repoRoot pktPath
  Store.withStoreDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "UPDATE packets SET state = 'running', worker_pid = ?, abort_requested = 0, abort_reason = NULL, attempt = attempt + 1 WHERE packet_id = ?;"
    SQLite.bind stmt [SQLite.SQLInteger (fromIntegral osPid), SQLite.SQLText (packetId pkt)]
    _ <- SQLite.step stmt
    SQLite.finalize stmt

-- | Mark a packet @completed@ and clear its active OS PID.
markPacketCompleted :: FilePath -> Text -> IO ()
markPacketCompleted dbPath pId = do
  initWorkDagSchema dbPath
  Store.withStoreDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "UPDATE packets SET state = 'completed', worker_pid = NULL, abort_requested = 0 WHERE packet_id = ?;"
    SQLite.bind stmt [SQLite.SQLText pId]
    _ <- SQLite.step stmt
    SQLite.finalize stmt

-- | Mark a packet @failed@ and clear its active OS PID.
markPacketFailed :: FilePath -> Text -> IO ()
markPacketFailed dbPath pId = do
  initWorkDagSchema dbPath
  Store.withStoreDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "UPDATE packets SET state = 'failed', worker_pid = NULL WHERE packet_id = ?;"
    SQLite.bind stmt [SQLite.SQLText pId]
    _ <- SQLite.step stmt
    SQLite.finalize stmt

-- | Mark a packet @undead@ (aborted or requiring subdivision) so downstream
-- dependents remain safely blocked without misclassifying as failed.
markPacketUndead :: FilePath -> Text -> Maybe Text -> IO ()
markPacketUndead dbPath pId mReason = do
  initWorkDagSchema dbPath
  Store.withStoreDb dbPath $ \db -> do
    stmt <- SQLite.prepare db
      "UPDATE packets SET state = 'undead', worker_pid = NULL, abort_reason = ? WHERE packet_id = ?;"
    SQLite.bind stmt [maybe SQLite.SQLNull SQLite.SQLText mReason, SQLite.SQLText pId]
    _ <- SQLite.step stmt
    SQLite.finalize stmt

-- | Poll whether an external orchestrator or human requested abort via SQLite.
checkAbortRequested :: FilePath -> Text -> IO (Maybe Text)
checkAbortRequested dbPath pId = do
  initWorkDagSchema dbPath
  Store.withStoreDb dbPath $ \db -> do
    stmt <- SQLite.prepare db "SELECT abort_requested, abort_reason FROM packets WHERE packet_id = ?;"
    SQLite.bind stmt [SQLite.SQLText pId]
    res <- SQLite.step stmt >>= \case
      SQLite.Row -> do
        req <- SQLite.column stmt 0 >>= colInt
        mReason <- SQLite.column stmt 1 >>= colMaybeText
        pure $ if req /= 0 then Just (fromMaybe "sql_abort_requested" mReason) else Nothing
      SQLite.Done -> pure Nothing
    SQLite.finalize stmt
    pure res

--------------------------------------------------------------------------------
-- Pure DAG Analysis (Kahn Topological Cycle Check & Boundaries)
--------------------------------------------------------------------------------

-- | Verify acyclicity using Kahn's algorithm. Edges are @(packetId, depId)@
-- representing prerequisite edges @depId -> packetId@.
-- Returns @Left remainingCyclicNodes@ on cycle, or @Right topoOrder@ if acyclic.
kahnCheckAcyclic :: [Text] -> [(Text, Text)] -> Either [Text] [Text]
kahnCheckAcyclic nodeIds rawEdges =
  let edges = Set.toList (Set.fromList rawEdges)
      selfLoops = [ p | (p, d) <- edges, p == d ]
  in if not (null selfLoops)
       then Left selfLoops
       else
         let allNodes = Set.fromList (nodeIds ++ concat [[p, d] | (p, d) <- edges])
             inDeg0 = Map.fromSet (const (0 :: Int)) allNodes
             inDegs = foldl' (\m (p, _) -> Map.adjust (+ 1) p m) inDeg0 edges
             adj    = foldl' (\m (p, d) -> Map.insertWith (++) d [p] m) Map.empty edges
             roots  = Set.fromList [ n | (n, deg) <- Map.toList inDegs, deg == 0 ]
         in go allNodes adj inDegs roots []
  where
    go allNodes adj inDegs q acc = case Set.minView q of
      Nothing ->
        let visited = reverse acc
        in if length visited == Set.size allNodes
             then Right visited
             else Left (Set.toList (allNodes `Set.difference` Set.fromList visited))
      Just (u, qRest) ->
        let neighbors = Map.findWithDefault [] u adj
            step (degMap, nextQ) v =
              let newDeg = Map.findWithDefault 0 v degMap - 1
                  degMap' = Map.insert v newDeg degMap
                  nextQ'  = if newDeg == 0 then Set.insert v nextQ else nextQ
              in (degMap', nextQ')
            (inDegs', q') = foldl' step (inDegs, qRest) neighbors
        in go allNodes adj inDegs' q' (u : acc)

-- | Replacement packet descriptor prior to atomic WorkDAG splicing.
data ReplacementPacket = ReplacementPacket
  { rpId             :: !Text
  , rpArcId          :: !Text
  , rpCampaignId     :: !Text
  , rpRepoDir        :: !Text
  , rpPacketPath     :: !FilePath
  , rpSpecJson       :: !Text
  , rpPriority       :: !Int
  , rpPertMostLikely :: !Int
  , rpDependsOn      :: ![Text]
  } deriving stock (Eq, Show)

-- | Compute the entry nodes (no internal deps) and exit nodes (no internal
-- dependents) of a replacement sub-DAG after rejecting duplicates or cycles.
computeSubDagBoundaries :: [ReplacementPacket] -> Either Text ([Text], [Text])
computeSubDagBoundaries subs
  | null subs = Left "replace requires at least one replacement sub-packet."
  | otherwise =
      let ids = map rpId subs
          subSet = Set.fromList ids
          hasEmptyId = any T.null ids
      in if hasEmptyId
           then Left "Replacement packet has an empty ID."
           else if length ids /= Set.size subSet
             then Left "Duplicate packet IDs among replacement sub-packets."
             else
               let internalEdges =
                     [ (rpId s, d)
                     | s <- subs
                     , d <- rpDependsOn s
                     , d `Set.member` subSet
                     ]
               in case kahnCheckAcyclic ids internalEdges of
                    Left cyc ->
                      Left ("Cycle inside replacement sub-packets: " <> T.intercalate ", " cyc)
                    Right _ ->
                      let entryNodes =
                            [ rpId s
                            | s <- subs
                            , all (`Set.notMember` subSet) (rpDependsOn s)
                            ]
                          internalDeps = Set.fromList (map snd internalEdges)
                          exitNodes =
                            [ rpId s
                            | s <- subs
                            , rpId s `Set.notMember` internalDeps
                            ]
                      in if null entryNodes || null exitNodes
                           then Left "Replacement sub-DAG must have non-empty entry and exit nodes."
                           else Right (entryNodes, exitNodes)

--------------------------------------------------------------------------------
-- WorkDAG Operators (abort / revive / replace)
--------------------------------------------------------------------------------

-- | Outcome reported by 'abortPacket'.
data AbortOutcome
  = AbortMarkedUndead
  | AbortRunningSignaled !(Maybe Int)
  deriving stock (Eq, Show)

-- | Summary returned by 'replacePacket'.
data ReplaceResult = ReplaceResult
  { rrParentId   :: !Text
  , rrEntryNodes :: ![Text]
  , rrExitNodes  :: ![Text]
  , rrInserted   :: ![Text]
  } deriving stock (Eq, Show)

-- | Request an orderly abort for @packetId@.
-- Pending\/failed packets transition immediately to @undead@; running packets
-- receive @abort_requested = 1@ and @SIGTERM@ to their recorded PGID so the
-- active runner cleans up its worktree and transitions cleanly to @undead@.
abortPacket :: FilePath -> Text -> Maybe Text -> IO (Either Text AbortOutcome)
abortPacket dbPath pId mReason = do
  initWorkDagSchema dbPath
  let reasonTxt = fromMaybe "Operator requested abort" mReason
  outcome <- Store.withStoreDb dbPath $ \db -> do
    SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
    flip onException (void (try @SomeException (SQLite.exec db "ROLLBACK;"))) $ do
      mRow <- fetchStateAndPid db pId
      case mRow of
        Nothing -> do
          SQLite.exec db "ROLLBACK;"
          pure (Left ("Packet not found: " <> pId))
        Just (st, mPid)
          | st `elem` ["completed", "superseded"] -> do
              SQLite.exec db "ROLLBACK;"
              pure (Left ("Cannot abort packet " <> pId <> " in terminal state '" <> st <> "'"))
          | st == "running" -> do
              stmt <- SQLite.prepare db
                "UPDATE packets SET abort_requested = 1, abort_reason = ? WHERE packet_id = ?;"
              SQLite.bind stmt [SQLite.SQLText reasonTxt, SQLite.SQLText pId]
              _ <- SQLite.step stmt
              SQLite.finalize stmt
              logEventConn db pId "ABORT_REQUESTED" reasonTxt
              SQLite.exec db "COMMIT;"
              pure (Right (AbortRunningSignaled mPid))
          | otherwise -> do
              stmt <- SQLite.prepare db
                "UPDATE packets SET state = 'undead', abort_requested = 1, abort_reason = ?, worker_pid = NULL, version = version + 1 WHERE packet_id = ?;"
              SQLite.bind stmt [SQLite.SQLText reasonTxt, SQLite.SQLText pId]
              _ <- SQLite.step stmt
              SQLite.finalize stmt
              logEventConn db pId "ABORT_REQUESTED" reasonTxt
              SQLite.exec db "COMMIT;"
              pure (Right AbortMarkedUndead)
  case outcome of
    Right (AbortRunningSignaled (Just pid)) | pid > 1 ->
      void (try @SomeException (signalProcessGroup sigTERM (fromIntegral pid)))
    _ -> pure ()
  pure outcome

-- | Revive an @undead@ or @failed@ packet back into @pending@ state.
revivePacket :: FilePath -> Text -> IO (Either Text ())
revivePacket dbPath pId = do
  initWorkDagSchema dbPath
  Store.withStoreDb dbPath $ \db -> do
    SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
    flip onException (void (try @SomeException (SQLite.exec db "ROLLBACK;"))) $ do
      mRow <- fetchStateAndPid db pId
      case mRow of
        Nothing -> do
          SQLite.exec db "ROLLBACK;"
          pure (Left ("Packet not found: " <> pId))
        Just (st, _)
          | st `notElem` ["undead", "failed"] -> do
              SQLite.exec db "ROLLBACK;"
              pure (Left ("Cannot revive packet " <> pId <> " in state '" <> st <> "' (must be 'undead' or 'failed')"))
          | otherwise -> do
              stmt <- SQLite.prepare db
                "UPDATE packets SET state = 'pending', abort_requested = 0, abort_reason = NULL, worker_pid = NULL, version = version + 1 WHERE packet_id = ?;"
              SQLite.bind stmt [SQLite.SQLText pId]
              _ <- SQLite.step stmt
              SQLite.finalize stmt
              logEventConn db pId "TASK_REVIVED" ("Revived from state '" <> st <> "' to 'pending'")
              SQLite.exec db "COMMIT;"
              pure (Right ())

-- | Strictly parse Dhall replacement sub-packet files, verify non-empty
-- @verificationCmds@, and atomically splice them in place of @parentId@.
replacePacketFromFiles :: FilePath -> Text -> [FilePath] -> IO (Either Text ReplaceResult)
replacePacketFromFiles _ _ [] =
  pure (Left "replace requires at least one replacement .dhall packet file.")
replacePacketFromFiles dbPath parentId files = do
  parsed <- mapM parseOne files
  case sequence parsed of
    Left err   -> pure (Left err)
    Right reps -> replacePacket dbPath parentId reps
  where
    parseOne fp = do
      exists <- doesFileExist fp
      if not exists
        then pure (Left ("Replacement packet file not found: " <> T.pack fp))
        else if not (isDhallFile fp)
          then pure (Left ("Replacement packet must be a .dhall file: " <> T.pack fp))
          else do
            txt <- TIO.readFile fp
            eVal <- try @SomeException
              (Dhall.JSON.codeToValue Dhall.JSON.defaultConversion Dhall.JSON.ForbidWithinJSON Dhall.Import.RejectRemoteImports (Just fp) txt)
            case eVal of
              Left ex ->
                pure (Left ("Dhall parse error in " <> T.pack fp <> ": " <> T.pack (show ex)))
              Right (Aeson.Object _) -> do
                (pkt, _) <- decodePacketResilient fp
                if null (packetVerificationCmds pkt)
                  then pure (Left ("Replacement packet " <> packetId pkt <> " has empty verificationCmds."))
                  else pure $ Right ReplacementPacket
                    { rpId             = packetId pkt
                    , rpArcId          = fromMaybe "" (packetArcId pkt)
                    , rpCampaignId     = "CAMPAIGN-DEFAULT"
                    , rpRepoDir        = maybe "" T.pack (packetRepo pkt)
                    , rpPacketPath     = fp
                    , rpSpecJson       = packetRawYaml pkt
                    , rpPriority       = packetPriority pkt
                    , rpPertMostLikely = packetPertMostLikely pkt
                    , rpDependsOn      = packetDependsOn pkt
                    }
              Right other ->
                pure (Left ("Expected Dhall record in " <> T.pack fp <> ", got " <> T.pack (show other)))

-- | Atomically replace @parentId@ (which must be @undead@, @pending@, or @failed@)
-- with the sub-DAG @[sub1..subk]@, rewiring incoming and outgoing edges and
-- running Kahn's cycle check before committing.
replacePacket :: FilePath -> Text -> [ReplacementPacket] -> IO (Either Text ReplaceResult)
replacePacket dbPath parentId subs =
  case computeSubDagBoundaries subs of
    Left err -> pure (Left err)
    Right (entryNodes, exitNodes) -> do
      initWorkDagSchema dbPath
      Store.withStoreDb dbPath $ \db -> do
        SQLite.exec db "BEGIN IMMEDIATE TRANSACTION;"
        flip onException (void (try @SomeException (SQLite.exec db "ROLLBACK;"))) $ do
          mParent <- fetchParentInfo db parentId
          case mParent of
            Nothing -> do
              SQLite.exec db "ROLLBACK;"
              pure (Left ("Parent packet not found: " <> parentId))
            Just (pState, pArcId, pCampId)
              | pState `notElem` ["undead", "pending", "failed"] -> do
                  SQLite.exec db "ROLLBACK;"
                  pure (Left ("Cannot replace packet " <> parentId <> " in state '" <> pState <> "' (must be 'undead', 'pending', or 'failed')"))
              | any ((== parentId) . rpId) subs -> do
                  SQLite.exec db "ROLLBACK;"
                  pure (Left ("Replacement packet ID cannot equal parent packet ID: " <> parentId))
              | otherwise -> do
                  existingIds <- fetchAllPacketIds db
                  let conflicts = filter (`Set.member` existingIds) (map rpId subs)
                  if not (null conflicts)
                    then do
                      SQLite.exec db "ROLLBACK;"
                      pure (Left ("Replacement packet ID(s) already exist: " <> T.intercalate ", " conflicts))
                    else do
                      incomingDeps <- fetchIncomingDeps db parentId
                      outgoingDeps <- fetchOutgoingDependents db parentId

                      -- 1. Insert replacement sub-packets as pending
                      forM_ subs $ \sub -> do
                        let aid = if T.null (rpArcId sub) then pArcId else rpArcId sub
                            cid = if T.null (rpCampaignId sub) then pCampId else rpCampaignId sub
                        ensureParentCampaignAndArc db cid aid
                        stmtIns <- SQLite.prepare db
                          "INSERT INTO packets \
                          \(packet_id, arc_id, campaign_id, repo_dir, packet_path, spec_json, priority, pert_most_likely, state, gate_role, attempt, version, abort_requested) \
                          \VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'pending', 'ImplUnderFrozenGate', 0, 1, 0);"
                        SQLite.bind stmtIns
                          [ SQLite.SQLText (rpId sub)
                          , SQLite.SQLText aid
                          , SQLite.SQLText cid
                          , SQLite.SQLText (rpRepoDir sub)
                          , SQLite.SQLText (T.pack (rpPacketPath sub))
                          , SQLite.SQLText (rpSpecJson sub)
                          , SQLite.SQLInteger (fromIntegral (rpPriority sub))
                          , SQLite.SQLInteger (fromIntegral (rpPertMostLikely sub))
                          ]
                        _ <- SQLite.step stmtIns
                        SQLite.finalize stmtIns

                        -- Preserve declared dependencies among sub-packets (and external deps)
                        forM_ (filter (/= parentId) (rpDependsOn sub)) $ \dep ->
                          insertDepEdge db (rpId sub) dep

                      -- 2. Rewire incoming edges (u -> parentId) onto (u -> e) for every entry node e
                      forM_ entryNodes $ \eNode ->
                        forM_ incomingDeps $ \u ->
                          insertDepEdge db eNode u

                      -- 3. Rewire outgoing edges (parentId -> v) onto (x -> v) for every exit node x
                      forM_ outgoingDeps $ \v -> do
                        stmtDel <- SQLite.prepare db "DELETE FROM packet_deps WHERE packet_id = ? AND dep_id = ?;"
                        SQLite.bind stmtDel [SQLite.SQLText v, SQLite.SQLText parentId]
                        _ <- SQLite.step stmtDel
                        SQLite.finalize stmtDel
                        forM_ exitNodes $ \xNode ->
                          insertDepEdge db v xNode

                      -- 4. Verify full spliced WorkDAG is acyclic via Kahn's algorithm before commit
                      allIdsAfter <- Set.toList <$> fetchAllPacketIds db
                      allEdgesAfter <- fetchAllDepEdges db
                      case kahnCheckAcyclic allIdsAfter allEdgesAfter of
                        Left cyc -> do
                          SQLite.exec db "ROLLBACK;"
                          pure (Left ("Cycle detected in spliced WorkDAG: " <> T.intercalate ", " cyc))
                        Right _ -> do
                          let supTxt = T.intercalate "," exitNodes
                          stmtSup <- SQLite.prepare db
                            "UPDATE packets SET state = 'superseded', superseded_by = ?, worker_pid = NULL, abort_requested = 0, version = version + 1 WHERE packet_id = ?;"
                          SQLite.bind stmtSup [SQLite.SQLText supTxt, SQLite.SQLText parentId]
                          _ <- SQLite.step stmtSup
                          SQLite.finalize stmtSup

                          logEventConn db parentId "TASK_SUPERSEDED"
                            ("Superseded by [" <> T.intercalate ", " (map rpId subs) <> "] (exits: " <> supTxt <> ")")
                          SQLite.exec db "COMMIT;"
                          pure $ Right ReplaceResult
                            { rrParentId   = parentId
                            , rrEntryNodes = entryNodes
                            , rrExitNodes  = exitNodes
                            , rrInserted   = map rpId subs
                            }

--------------------------------------------------------------------------------
-- Internal SQLite Helpers
--------------------------------------------------------------------------------

ensureParentCampaignAndArc :: SQLite.Database -> Text -> Text -> IO ()
ensureParentCampaignAndArc db campId arcId = do
  stmtC <- SQLite.prepare db
    "INSERT OR IGNORE INTO campaigns (campaign_id, title, priority, state, version) VALUES (?, ?, 0, 'pending', 1);"
  SQLite.bind stmtC [SQLite.SQLText campId, SQLite.SQLText ("Auto Campaign " <> campId)]
  _ <- SQLite.step stmtC
  SQLite.finalize stmtC
  stmtA <- SQLite.prepare db
    "INSERT OR IGNORE INTO arcs (arc_id, campaign_id, title, priority, state, depends_on_json, version) VALUES (?, ?, ?, 0, 'pending', '[]', 1);"
  SQLite.bind stmtA [SQLite.SQLText arcId, SQLite.SQLText campId, SQLite.SQLText ("Auto Arc " <> arcId)]
  _ <- SQLite.step stmtA
  SQLite.finalize stmtA

insertDepEdge :: SQLite.Database -> Text -> Text -> IO ()
insertDepEdge db pktId depId = do
  stmt <- SQLite.prepare db "INSERT OR IGNORE INTO packet_deps (packet_id, dep_id) VALUES (?, ?);"
  SQLite.bind stmt [SQLite.SQLText pktId, SQLite.SQLText depId]
  _ <- SQLite.step stmt
  SQLite.finalize stmt

logEventConn :: SQLite.Database -> Text -> Text -> Text -> IO ()
logEventConn db tId evType payload = do
  stmt <- SQLite.prepare db "INSERT INTO task_events (task_id, event_type, payload) VALUES (?, ?, ?);"
  SQLite.bind stmt [SQLite.SQLText tId, SQLite.SQLText evType, SQLite.SQLText payload]
  _ <- SQLite.step stmt
  SQLite.finalize stmt

fetchStateAndPid :: SQLite.Database -> Text -> IO (Maybe (Text, Maybe Int))
fetchStateAndPid db pId = do
  stmt <- SQLite.prepare db "SELECT state, worker_pid FROM packets WHERE packet_id = ?;"
  SQLite.bind stmt [SQLite.SQLText pId]
  res <- SQLite.step stmt >>= \case
    SQLite.Row -> do
      st <- SQLite.column stmt 0 >>= colText
      pid <- SQLite.column stmt 1 >>= colMaybeInt
      pure (Just (st, pid))
    SQLite.Done -> pure Nothing
  SQLite.finalize stmt
  pure res

fetchParentInfo :: SQLite.Database -> Text -> IO (Maybe (Text, Text, Text))
fetchParentInfo db pId = do
  stmt <- SQLite.prepare db "SELECT state, COALESCE(arc_id, 'ARC-DEFAULT'), COALESCE(campaign_id, 'CAMPAIGN-DEFAULT') FROM packets WHERE packet_id = ?;"
  SQLite.bind stmt [SQLite.SQLText pId]
  res <- SQLite.step stmt >>= \case
    SQLite.Row -> do
      st  <- SQLite.column stmt 0 >>= colText
      aid <- SQLite.column stmt 1 >>= colText
      cid <- SQLite.column stmt 2 >>= colText
      pure (Just (st, aid, cid))
    SQLite.Done -> pure Nothing
  SQLite.finalize stmt
  pure res

fetchAllPacketIds :: SQLite.Database -> IO (Set.Set Text)
fetchAllPacketIds db = do
  stmt <- SQLite.prepare db "SELECT packet_id FROM packets;"
  ids <- go stmt Set.empty
  SQLite.finalize stmt
  pure ids
  where
    go s acc = SQLite.step s >>= \case
      SQLite.Row -> do
        p <- SQLite.column s 0 >>= colText
        go s (Set.insert p acc)
      SQLite.Done -> pure acc

fetchIncomingDeps :: SQLite.Database -> Text -> IO [Text]
fetchIncomingDeps db pId = do
  stmt <- SQLite.prepare db "SELECT dep_id FROM packet_deps WHERE packet_id = ?;"
  SQLite.bind stmt [SQLite.SQLText pId]
  deps <- go stmt []
  SQLite.finalize stmt
  pure deps
  where
    go s acc = SQLite.step s >>= \case
      SQLite.Row -> do
        d <- SQLite.column s 0 >>= colText
        go s (d : acc)
      SQLite.Done -> pure (reverse acc)

fetchOutgoingDependents :: SQLite.Database -> Text -> IO [Text]
fetchOutgoingDependents db pId = do
  stmt <- SQLite.prepare db "SELECT packet_id FROM packet_deps WHERE dep_id = ?;"
  SQLite.bind stmt [SQLite.SQLText pId]
  outs <- go stmt []
  SQLite.finalize stmt
  pure outs
  where
    go s acc = SQLite.step s >>= \case
      SQLite.Row -> do
        v <- SQLite.column s 0 >>= colText
        go s (v : acc)
      SQLite.Done -> pure (reverse acc)

fetchAllDepEdges :: SQLite.Database -> IO [(Text, Text)]
fetchAllDepEdges db = do
  stmt <- SQLite.prepare db "SELECT packet_id, dep_id FROM packet_deps;"
  edges <- go stmt []
  SQLite.finalize stmt
  pure edges
  where
    go s acc = SQLite.step s >>= \case
      SQLite.Row -> do
        p <- SQLite.column s 0 >>= colText
        d <- SQLite.column s 1 >>= colText
        go s ((p, d) : acc)
      SQLite.Done -> pure (reverse acc)

colText :: SQLite.SQLData -> IO Text
colText = \case
  SQLite.SQLText t -> pure t
  _                -> pure ""

colMaybeText :: SQLite.SQLData -> IO (Maybe Text)
colMaybeText = \case
  SQLite.SQLText t -> pure (Just t)
  _                -> pure Nothing

colInt :: SQLite.SQLData -> IO Int
colInt = \case
  SQLite.SQLInteger n -> pure (fromIntegral n)
  _                   -> pure 0

colMaybeInt :: SQLite.SQLData -> IO (Maybe Int)
colMaybeInt = \case
  SQLite.SQLInteger n -> pure (Just (fromIntegral n))
  _                   -> pure Nothing
