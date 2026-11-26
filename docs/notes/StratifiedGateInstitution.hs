{-# LANGUAGE AllowAmbiguousTypes #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}

-- | Prototype: StratifiedGateInstitution (Q01 — Sosa's AAA + Stratified Institutions)
--
-- Demonstrates:
--   1. Diaconescu's Stratified Institution with exact p-morphism world projection.
--   2. A strict 2-axis modal budget: one closed-neighborhood counterfactual modality
--      (SBoxN / SDiaN) + one 5-level EvidenceGrade preorder (zero modality sprawl).
--   3. Sosa's AAA classification (Accuracy, Adroitness, Aptness) catching Gettier
--      passes (vacuous skips, _ -> "0" stubs, and narrow -p tunnel-vision tests).
--
-- Run directly:
--   runghc -Wall StratifiedGate.hs
module Main (main) where

import Data.List (intercalate)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set

--------------------------------------------------------------------------------
-- 1. Categorical Framework: Diaconescu's Stratified Institution
--------------------------------------------------------------------------------

class StratifiedInst inst where
  type Sig    inst
  type SigMor inst
  type Sen    inst
  type Mod    inst
  type World  inst

  -- | Sentence translation functor Sen(sigma) : Sen(Sig1) -> Sen(Sig2)
  mapSen      :: SigMor inst -> Sen inst -> Sen inst
  -- | Model reduct functor Mod(sigma) : Mod(Sig2) -> Mod(Sig1)
  reductMod   :: SigMor inst -> Mod inst -> Mod inst
  -- | Stratified world projection [[sigma]]_M' : [[M']] -> [[M'|_sigma]]
  reductWorld :: SigMor inst -> Mod inst -> World inst -> World inst
  -- | Enumerate all internal worlds [[M]] of a model
  worldsOf    :: Mod inst -> [World inst]
  -- | Stratified satisfaction relation: M |=^w phi
  satAt       :: Mod inst -> World inst -> Sen inst -> Bool

-- | Mechanically verify Diaconescu's Stratified Satisfaction Condition across
-- every world w' in [[M']]:
--   M' |=^{w'} Sen(sigma)(phi)  <==>  Mod(sigma)(M') |=^{[[sigma]](w')} phi
verifyStratifiedSatCond
  :: forall inst. StratifiedInst inst
  => SigMor inst
  -> Mod inst
  -> Sen inst
  -> Bool
verifyStratifiedSatCond sigma m' phi =
  let mRed = reductMod @inst sigma m'
      phi' = mapSen @inst sigma phi
  in all
       (\w' ->
          satAt @inst m' w' phi'
            == satAt @inst mRed (reductWorld @inst sigma m' w') phi)
       (worldsOf @inst m')

--------------------------------------------------------------------------------
-- 2. Concrete Stratified Gate Institution (2-Axis Modal Budget)
--------------------------------------------------------------------------------

data GateInst

type SymName = String

newtype GateSig = GateSig { gsSymbols :: Set SymName }
  deriving stock (Eq, Show)

-- | Signature inclusion sigma : Sigma_1 -> Sigma_2 (Sigma_1 subseteq Sigma_2).
data GateSigMor = GateSigMor
  { gsmSource :: !GateSig
  , gsmTarget :: !GateSig
  } deriving stock (Eq, Show)

data MutantId = MutantId
  { midTargetSym :: !SymName
  , midLabel     :: !String
  } deriving stock (Eq, Ord, Show)

data GateWorld
  = WActual
  | WMutant !MutantId
  deriving stock (Eq, Ord, Show)

-- | A program model over a signature: behavior of each symbol in the actual
-- world plus a finite set of single-fault counterfactual mutants.
-- Here each symbol maps Int -> Either String Int (Right = value, Left = diagnostic).
type SymImpl = Int -> Either String Int

data GateModel = GateModel
  { gmSig     :: !GateSig
  , gmActual  :: !(Map SymName SymImpl)
  , gmMutants :: !(Map MutantId (Map SymName SymImpl))
  }

-- | Minimal sentence language: behavioral probes, must-fail negative checks,
-- Boolean connectives, and ONE closed-neighborhood modality (SBoxN / SDiaN)
-- evaluated over N(Actual) = {Actual} U Mutants(M).
data GateSen
  = STrue
  | SProbeValue !SymName !Int !Int     -- ^ Positive differential check: f(in) == Right expected
  | SNegativeDiag !SymName !Int !String -- ^ Negative must-fail check: f(in) == Left tag
  | SNot !GateSen
  | SAnd !GateSen !GateSen
  | SBoxN !GateSen                     -- ^ Necessary across closed neighborhood N(Actual)
  | SDiaN !GateSen                     -- ^ Possible somewhere in closed neighborhood N(Actual)
  deriving stock (Eq, Show)

evalAtom :: Map SymName SymImpl -> GateSen -> Bool
evalAtom env sen = case sen of
  STrue -> True
  SProbeValue sym inp expected ->
    case Map.lookup sym env of
      Just fn -> fn inp == Right expected
      Nothing -> False
  SNegativeDiag sym inp expectedTag ->
    case Map.lookup sym env of
      Just fn -> fn inp == Left expectedTag
      Nothing -> False
  SNot p -> not (evalAtom env p)
  SAnd p q -> evalAtom env p && evalAtom env q
  SBoxN _ -> False -- handled at stratified world level
  SDiaN _ -> False

lookupWorldEnv :: GateModel -> GateWorld -> Map SymName SymImpl
lookupWorldEnv m WActual = gmActual m
lookupWorldEnv m (WMutant mid) =
  Map.findWithDefault (gmActual m) mid (gmMutants m)

instance StratifiedInst GateInst where
  type Sig    GateInst = GateSig
  type SigMor GateInst = GateSigMor
  type Sen    GateInst = GateSen
  type Mod    GateInst = GateModel
  type World  GateInst = GateWorld

  -- Inclusion of signatures keeps sentence syntax unchanged.
  mapSen _ = id

  -- Model reduct restricts symbols to Sigma_1 and drops out-of-scope mutants.
  reductMod (GateSigMor (GateSig s1) _) m =
    let restrictEnv = Map.filterWithKey (\k _ -> Set.member k s1)
        inScopeMut mid _ = Set.member (midTargetSym mid) s1
    in GateModel
         { gmSig     = GateSig s1
         , gmActual  = restrictEnv (gmActual m)
         , gmMutants = Map.map restrictEnv (Map.filterWithKey inScopeMut (gmMutants m))
         }

  -- Exact p-morphism world projection: out-of-scope mutants project onto WActual!
  reductWorld (GateSigMor (GateSig s1) _) _ WActual = WActual
  reductWorld (GateSigMor (GateSig s1) _) _ w@(WMutant mid)
    | Set.member (midTargetSym mid) s1 = w
    | otherwise                        = WActual

  worldsOf m = WActual : map WMutant (Map.keys (gmMutants m))

  satAt m w sen = case sen of
    SNot p   -> not (satAt @GateInst m w p)
    SAnd p q -> satAt @GateInst m w p && satAt @GateInst m w q
    -- Closed neighborhood N(w) = worldsOf m (star frame centered on WActual)
    SBoxN p  -> all (\w' -> satAt @GateInst m w' p) (worldsOf @GateInst m)
    SDiaN p  -> any (\w' -> satAt @GateInst m w' p) (worldsOf @GateInst m)
    atom     -> evalAtom (lookupWorldEnv m w) atom

--------------------------------------------------------------------------------
-- 3. Sosa's AAA Epistemic Classifier & 5-Level Evidence Grade
--------------------------------------------------------------------------------

data EvidenceGrade
  = Unverified
  | EmpiricalOnly    -- ^ Passed actual world, adroitness NOT established (Gettier risk)
  | AdroitEmpirical  -- ^ Passed actual world AND killed >= threshold mutants + tamper-free
  | SmtValidated     -- ^ Translation-validated in Z3 (per-pass)
  | FormallyProved   -- ^ Machine-checked (Rocq / Lean 4)
  deriving stock (Eq, Ord, Show)

data EpistemicVerdict
  = GateTampered !String
  | Refuted      !String               -- ^ Fails Accuracy at WActual
  | GettierPass  !Double !Int !Int     -- ^ Passes WActual, fails Adroitness (killRatio, killed, total)
  | AptPass      !Double !Int !Int     -- ^ Passes Accuracy BECAUSE OF Adroitness
  deriving stock (Eq, Show)

data GateSpec = GateSpec
  { gsName        :: !String
  , gsFormula     :: !GateSen          -- ^ Behavioral + negative gate formula Pass_G
  , gsMinKillRate :: !Double           -- ^ Required Sosa Adroitness floor (e.g. 0.75)
  , gsTampered    :: !Bool             -- ^ From yamaarashi-v3-gate GATE_TAMPER_REJECT
  }

evaluateGateAAA :: GateSpec -> GateModel -> (EpistemicVerdict, EvidenceGrade)
evaluateGateAAA gate model
  | gsTampered gate =
      (GateTampered (gsName gate <> " was modified by ImplUnderFrozenGate"), Unverified)
  | not actualPasses =
      (Refuted (gsName gate <> " failed on actual implementation"), Unverified)
  | totalMuts == 0 =
      (GettierPass 0.0 0 0, EmpiricalOnly)
  | not nonVacuous || killRate < gsMinKillRate gate =
      (GettierPass killRate killed totalMuts, EmpiricalOnly)
  | otherwise =
      (AptPass killRate killed totalMuts, AdroitEmpirical)
  where
    passG        = gsFormula gate
    actualPasses = satAt @GateInst model WActual passG
    -- Qualitative modal contrast: Pass_G /\ <>_N (~Pass_G)
    nonVacuous   = satAt @GateInst model WActual (SAnd passG (SDiaN (SNot passG)))
    mutWorlds    = map WMutant (Map.keys (gmMutants model))
    totalMuts    = length mutWorlds
    killed       = length (filter (\mw -> not (satAt @GateInst model mw passG)) mutWorlds)
    killRate     = fromIntegral killed / fromIntegral totalMuts

--------------------------------------------------------------------------------
-- 4. Worked Example: Replaying Frankenstein's Stub/Narrow/Frozen Gates
--------------------------------------------------------------------------------

mkDemoModel :: GateModel
mkDemoModel =
  let sig = GateSig (Set.fromList ["emit_tree", "pmwa_check"])
      actual = Map.fromList
        [ ("emit_tree",  \n -> Right (n * 3 + 1))
        , ("pmwa_check", \w -> if w > 32 then Left "PMWA-ARG-NARROWING" else Right w)
        ]
      muts = Map.fromList
        [ ( MutantId "emit_tree" "stub-returns-0"
          , Map.insert "emit_tree" (const (Right 0)) actual
          )
        , ( MutantId "emit_tree" "off-by-one"
          , Map.insert "emit_tree" (\n -> Right (n * 3)) actual
          )
        , ( MutantId "pmwa_check" "drop-narrowing-guard"
          , Map.insert "pmwa_check" Right actual
          )
        , ( MutantId "pmwa_check" "wrong-error-tag"
          , Map.insert "pmwa_check" (\w -> if w > 32 then Left "GENERIC-ERR" else Right w) actual
          )
        ]
  in GateModel sig actual muts

main :: IO ()
main = do
  let model = mkDemoModel
      -- 1. Vacuous gate (like `if [ -x ./bin/frankenstein-verify ]` when absent)
      vacuousGate = GateSpec
        { gsName        = "Vacuous-Skip-Gate"
        , gsFormula     = STrue
        , gsMinKillRate = 0.75
        , gsTampered    = False
        }
      -- 2. Narrow -p tunnel-vision gate (only probes emit_tree, blind to pmwa_check)
      narrowGate = GateSpec
        { gsName        = "Narrow-Filter-Gate (-p emit_tree)"
        , gsFormula     = SProbeValue "emit_tree" 7 22
        , gsMinKillRate = 0.75
        , gsTampered    = False
        }
      -- 3. Frozen GP-INGOLSTADT-001 style gate (real parity + must-fail PMWA check)
      frozenGP001 = GateSpec
        { gsName        = "Frozen-GP001 (Parity + Negative PMWA)"
        , gsFormula     = SAnd (SProbeValue "emit_tree" 7 22)
                               (SNegativeDiag "pmwa_check" 64 "PMWA-ARG-NARROWING")
        , gsMinKillRate = 0.75
        , gsTampered    = False
        }

  putStrLn "=== 1. Sosa AAA Gate Epistemology Evaluation ==="
  mapM_
    (\g -> do
       let (verdict, grade) = evaluateGateAAA g model
       putStrLn $ intercalate " | "
         [ gsName g
         , "verdict=" <> show verdict
         , "grade=" <> show grade
         ])
    [vacuousGate, narrowGate, frozenGP001]

  putStrLn "\n=== 2. Stratified Satisfaction Condition (p-morphism check) ==="
  let sigmaNarrow = GateSigMor
        { gsmSource = GateSig (Set.singleton "emit_tree")
        , gsmTarget = gmSig model
        }
      phiBase  = SProbeValue "emit_tree" 7 22
      phiModal = SAnd phiBase (SDiaN (SNot phiBase))
  putStrLn $ "Base sentence satisfies Stratified Sat Cond:  "
    <> show (verifyStratifiedSatCond @GateInst sigmaNarrow model phiBase)
  putStrLn $ "Modal contrast satisfies Stratified Sat Cond: "
    <> show (verifyStratifiedSatCond @GateInst sigmaNarrow model phiModal)