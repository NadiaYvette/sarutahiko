# STATE.md — Current Operational Frontier & Immediate Task Queue

Status: LIVING · Updated at every turn/milestone boundary before session reset.  
Audience: Human maintainers and AI coding assistants (Antigravity, Hermes, Claude Code, Aider).  
Reset Rule: Fresh sessions read `PLAN.md` for roadmap invariants and this file for ground truth.

---

## 1. Operational Metadata

* **Timestamp:** 2026-12-01T00:22:00+01:00
* **Git Branch:** `master`
* **HEAD Commit:** `9995953` (*Q02 Micro-Seal & Utai Kilo.ai Free Gateway: Fix systemd-run srBin Invocation, Optional Auth Header, Heterogeneous Fallback Model Selection, and Reasoning Token Accounting*)
* **Toolchain:** GHC 9.12.2 / Cabal 3.18.1.0, `GHC2024`, zero warnings (`-Wall -Werror`)
* **Worktree Health:** Clean

---

## 2. Recent Completed Actions

1. **Executed Task Packet `TP-YAMA-Q02-007` (`9995953`):**
   - **Systemd-run Binary Hotfix (`Control.hs`):** Extracted pure helper `wrapWithSystemd :: Bool -> Maybe FilePath -> Text -> FilePath -> [String] -> (FilePath, [String])` (exported for tests), correcting the invocation so `srBin` (e.g. `"/usr/bin/systemd-run"`) is executed with `buildSystemdScopeWrapper` arguments rather than treating `"--user"` as the executable.
   - **Kilo.ai Free Gateway & Wire Codec Expansion (`Utai`):**
     * Added and exported `kiloProfile :: Maybe Text -> ProviderProfile` targeting `https://api.kilo.ai/api/gateway` with `particle-ai/particle-1:free`.
     * In `Utai.Client`: omitted `Authorization` header when `profileApiKey` is empty, passed `"--noproxy", "*"` to `curl` to bypass ambient proxies, and dynamically rewrote `reqModel` to fallback profile primary models in `callOpenAIWithFallbackMeta`.
     * In `Utai.Wire`: parsed `completion_tokens_details.reasoning_tokens` and `prompt_tokens_details.{cached_tokens,cache_write_tokens}` into `Usage`.
     * In `app/Main.hs`: appended `kiloProfile Nothing` to `fallbackProfiles` in `runUtaiStep`.
   - **Verification:** Unit tests added in `utai` (`prop_wire_kilo_response_decoding`) and `yamaarashi-flow` (`prop_control_wrap_with_systemd`), verified via `yamaarashi-v3-gate` with 100% frozen gate and anti-stub passes, merged to `master`, and reinstalled `~/.local/bin/{yamaarashi,yamaarashi-exec}`.

1. **Executed Task Packet `TP-YAMA-Q02-006` (`8e304bb`):**
   - **FK-Safe Arc Upsert (`Store.hs`):** In `submitPacket`, auto-upserts parent campaign and arc records using `INSERT OR IGNORE` inside `BEGIN IMMEDIATE TRANSACTION;` so packets with explicit or custom `arcId` values succeed unconditionally under SQLite `PRAGMA foreign_keys=ON;`.
   - **Systemd Cgroup Scope Wrapper (`Bwrap.hs`):** Implemented and exported `buildSystemdScopeWrapper :: BwrapConfig -> [String] -> [String]` wrapping commands with `--user --scope --quiet --slice=builds.slice -p MemoryHigh=... -p MemorySwapMax=0` and cgroup v2 `AllowedCPUs` constraint without blocking repository worktree access.
   - **Campaign Matrix Leaf Materialization & Fast Wake (`Control.hs`):**
     * In `ReqSubmit` (`loadCampaignMatrix` branch): materialized unfolded leaf packets into `<repoRoot>/.yamaarashi/campaign-packets/<matrixId>/<ulpId>.{dhall,yaml}` and populated `prPacketPath` and `prRepoDir` in `PacketRecord`.
     * Threaded `cpus` and `tmpDir` from `AdmitSlot` into `spawnWorkerSlot`, propagating `TMPDIR = tmpDir` and wrapping `yamaarashi-exec` workers with `buildSystemdScopeWrapper` via `systemd-run` when not `dcNoSystemd`.
     * Fixed `ReqCancel` race in `forkFinally`: checks `prState` for `StateCanceled` / `StateSuperseded` to preserve terminal canceled status with zero triage digest created.
     * Replaced polling delay with `void (timeout 2000000 (takeMVar wakeSignal))` in `schedulerDispatchLoop` for instantaneous wake on packet submit, drain, reprioritize, or set-mpl.
     * Bracketed `socketListenerLoop` fork with `killThread` in `runDaemonServer` to prevent leaked accept threads on shutdown.
   - **Utai-to-Lease Feedback Loop & Bubblewrap Jail (`app/Main.hs`):**
     * In `runUtaiStep`: switched to `callOpenAIWithFallbackMeta`, ensuring `Store.initDaemonStore` and persisting rate-limit telemetry into `provider_leases` via `Lease.recordRateLimitMeta`.
     * In `runScriptStep` / `runYaegiStep`: wrapped script execution inside `Bwrap.runInBwrapCage` bound to worktree directory when `YAMAARASHI_BWRAP=1` is set.
     * Made lease table self-healing and idempotent across `Lease.hs` (`recordRateLimitMeta`, `setManualResumeAt`, `listLeases`).
   - **Regression Test Coverage:**
     * `yamaarashi/test/Spec.hs`: added `prop_store_custom_arc_fk_safe` and `prop_bwrap_systemd_scope_wrapper`.
     * `yamaarashi-flow/test/Spec.hs`: verified explicit `arcId` submission, and added `prop_control_cancel_preserves_canceled` with 5 property tests.
   - **Verification & Reinstallation:** Verified 100% pass across `cabal v2-build --ghc-options=-Werror`, `cabal v2-test utai yamaarashi yamaarashi-flow` (80/80 tests passing), and `yamaarashi-v3-gate` with frozen gate and anti-stub checks passing cleanly. Fast-forward merged to `master`, archived packet to `plans/tier2-yamaarashi/completed/TP-YAMA-Q02-006.dhall`, and reinstalled `~/.local/bin/{yamaarashi,yamaarashi-exec}`.

1. **Implemented Kagami-Ita (鏡板) Token Accounting Substrate & Parallelised Test Suites (`638f705`):**
   - Implemented `Sarutahiko.Observability.TokenLedger`: turn token breakdown, cumulative counters, cache hit ratio calculation, and budget alarms.
   - Implemented `Sarutahiko.Observability.Transcript`: JSONL streaming ingestion from `transcript.jsonl` logs.
   - Implemented `Sarutahiko.Observability.KagamiIta`: operational health diagnosis and circuit breaker state evaluation (`BreakerClosed` vs `BreakerTripped`).
   - Added comprehensive Tasty/Hedgehog test suite (`test-sarutahiko-observability`) passing 100% (9/9 tests).
   - Added `docs/notes/KAGAMI_ITA_TOKEN_LEDGER_DESIGN.md` documenting forensic token audit and quota remediation rules.
   - Added `-threaded -rtsopts -with-rtsopts=-N` across all test suites in `sarutahiko`, `kogaki`, and `yamaarashi`.
2. **Executed Wave 2 Autonomous Synthesis Packets (`TP-META-005`: `TP-005A`..`TP-005D`):**
   - **`TP-005A` (`5d8c826`):** Implemented `Yamaarashi.Synthesis.Synquid` bidirectional liquid synthesis engine polymorphic over Polytropos rows and Penelope algebraic effects. Top-down goal-directed synthesis (`synthesizeGoal`, `synthesizeScalarGoal`, `synthesizeSpineApp`), abductive branch generation with institutional morphisms, variant exhaustion via `absurdVariantF`, and Penelope effect bind. Verified with 13 Hedgehog unit tests passing 100% in `yamaarashi-test`.
   - **`TP-005B` (`fd8e9d6`):** Implemented `Sarutahiko.Controller.TheoryDriver` DSL and bidirectional Liquid profunctor pipeline (`narrowProfunctorPipeline`, `executeTheoryCommandsAndSynthesize`). Verified with unit tests passing 100% in `test-sarutahiko-agent`.
   - **`TP-005C` (`3b3d316`):** Implemented `Sarutahiko.Orchestrator.CoEvolutionLoop` 7-phase Mealy state machine (`stepCoEvolutionMachine`, `runCoEvolutionLoop`) mediating between deductive Gargamelle cycles, H1 sheaf conflict escalations, Active Ambiguity Oracle queries, and Wake-Sleep library crystallization. Auto-row-repair automatically resolves repairable conflicts without invoking LLM oracle. Verified with unit tests passing 100% in `test-sarutahiko-agent`.
   - **`TP-005D` (`fb7ef87`):** Implemented `Yamaarashi.Scheduler.ConcurrentZ3Pool` warm streaming Z3 pool, two-tier checkpoint stack leases, STM `SharedSeparatorBus` for real-time cross-stalk measure sharing, and LPT work-stealing priority scheduler. Drop-in concurrent replacement `stepConcurrentCoEvolutionMachine` verified end-to-end over 2-vertex sheaf with mock LLM oracle. All 17 tests passed in `test-sarutahiko-agent`.
2. **Committed Canonical Task & Context Documentation (`5a9d44d`):**
   - Added `docs/notes/TASK_PACKET_BEST_PRACTICES.md` establishing fail-fast toolchain verification gates, minimal buildable skeletons, and verifiable task packets.
   - Added `docs/transcripts/AI_Coding_Context_Management_SOTA.md` documenting context management SOTA, REPL-neutral integration via MCP sampling, and the revised Yamaarashi selective orchestration design.
3. **Archived Pre-Pivot Yamaarashi Skeletons (`d8521eb`):**
   - Captured all uncommitted WIP stubs under `packages/yamaarashi*`, experiment `.cabal` changes, and `cabal.project` modifications to isolated archive branch `archive/yamaarashi-pre-pivot-skeletons`.
   - Created clean working branch `nadia.chambers/yamaarashi-redesign` at `5a9d44d`.
4. **Executed Phase 1.5 Packet 01 — `hashigakari-sqlite` [TASK-012] (`a91f7f3`):**
   - Implemented `packages/hashigakari/hashigakari-sqlite`:
     * Existential row stepper wrapping `direct-sqlite`'s `sqlite3_step` (`stepRow`).
     * Production interpreter for `EventStore` GADT appending `large-anon` rows to `events` table with stream replay and tail folds.
     * Production interpreter for `TaskQueue` GADT with atomic transaction leases (`claimTaskSqlite`) and backoff retry on `ErrorBusy`.
     * Open tagless capability typeclass instances for `MonadEventStore` and `MonadTaskQueue` under the Façade Pattern (`Hashigakari.Sqlite.Capability`).
   - Implemented in-memory STM carrier in `packages/sarutahiko/sarutahiko-effect-testkit` (`Sarutahiko.Effect.Testkit.STM`) for zero-IO testing.
   - Added comprehensive Tasty/Hedgehog test suite in `test/Spec.hs` verifying all 4 properties (EventStore parity, TaskQueue parity, concurrency/atomic leases, and stream replay) passing 100% with zero warnings under `-Wall -Werror`.
   - Upgraded `yamaarashi-exec` with bounded iterative repair loops ($K=3$), Hermes `-z` oneshot non-interactive execution, and 180s hard timeouts on verification gates.

---

## 3. Active Blockers & Known Hazards

* **Model Downgrade / Free Fleet Churn:** Dynamic auto-routing via OmniRoute may silently fall back from high-tier models to under-parameterized endpoints. Capability checking remains mandatory.
* **Hermes One-Shot Flag:** Use `hermes --in <dir> -z <prompt> --accept-hooks --yolo` for headless CLI execution; avoids TUI Node.js deadlock and bypasses interactive TTY requirements.

---

## 4. Immediate Workqueue: Yamaarashi Design Reconciliation Decisions

The following sequential decisions must be resolved to reconcile the revised Yamaarashi design with `YAMAARASHI_DESIGN.md`, `NIH_PLAN.md`, `AGENTIC_TASK_MANAGEMENT_DESIGN.md`, and `PLAN.md`:

### [DECISION-001] Core Identity & Layering Split
* **Topic:** Streaming kernel vs. Selective workflow orchestrator; status of Porcupine.
* **Resolution:** **RESOLVED (BLESSED)**
  1. **Package Family Layout:**
     - `packages/yamaarashi`: Neutral element streaming kernel (`Stream (Of a) m r`) and concurrency strategies.
     - `packages/yamaarashi-conduit`: Byte boundary framing (stdio JSON-RPC, line framing), process pipes, and inter-task IPC with bracketed resource cleanup.
     - `packages/yamaarashi-streamly`: In-process fused hot-loops for element/row-typed transforms.
     - `packages/yamaarashi-flow`: Free Selective + `alga` task graph orchestrator with memoization, early cutoff, and record caching (built on *Build Systems à la Carte* principles to avoid external Shake bloat).
     - `packages/yamaarashi-spec`: Spec AST, `Control.Selective.Over` VirtualTree walker, and recursive unfolding (`recursion-schemes` `ana`/`hylo`).
  2. **Arrows Deprecated:** Porcupine `ArrowFlow` and Kernmantle are officially superseded by Selective + Alga. Eliminates `OverloadedLabels` conflicts with `large-anon`.
  3. **Warts Safeguarded:**
     - Macro-DAG is strictly Selective (static); dynamic agentic fix/retry loops live inside leaf task runners (monadic/state machine).
     - Two-pass execution: Pass 1 calculates static `VirtualTree` via `Control.Selective.Over` using pure descriptors; Pass 2 executes and provisions resources.

### [DECISION-002] Effect Neutrality Architecture
* **Topic:** Tagless-final capability typeclasses vs. GADT signatures.
* **Resolution:** **RESOLVED (BLESSED)**
  1. **Standard Façade Pattern Adopted:**
     - **Base Vocabulary (Reified GADTs):** Domain operations (`Worktree`, `TaskQueue`, `Sampling`, etc.) remain defined as neutral first-order/higher-order GADTs in `packages/sarutahiko-effect-signatures`. This preserves `kagami-ita` tracing/replay, introspectability, and dual-interpreter parity testing (`sarutahiko-effect-testkit`) per `PLAN.md` Invariant 5.
     - **Consumer Façade (Tagless-Final Typeclasses):** High-level orchestrators (`yamaarashi-flow`, etc.) define and expose lightweight, open capability typeclasses (`MonadWorktree`, `MonadTaskQueue`, etc.). Orchestrator logic is written purely in terms of these typeclasses with zero dependency on `effectful` or `polysemy`.
     - **Adapter Modules:** Thin adapter packages/modules (`yamaarashi-adapter-effectful`, `yamaarashi-adapter-polysemy`) bind `Eff es` and `Sem r` to the typeclasses by forwarding method calls to the underlying GADTs.
  2. **Repo-Wide Migration Directive:**
     - The Façade Pattern becomes the project-wide effect neutrality standard.
     - Eventual sweeps will be scheduled across the repository to retrofit existing packages where GADTs or tagless-final classes were used to the exclusion of the other.

### [DECISION-003] Queue & Event Persistence Substrate
* **Topic:** Keiro/Kiroku vs. pure PostgreSQL reactor vs. in-memory/SQLite carrier.
* **Resolution:** **RESOLVED (BLESSED)**
  1. **Canonical Engine Re-Affirmed (`hashigakari`):**
     - Corrected goal drift in `AGENTIC_TASK_MANAGEMENT_DESIGN.md`. Restored `hashigakari` as the row-native, effect-governed replacement for `persistent`.
     - The **Event Store** is an append-only event log table of `large-anon` records.
     - The **Task Queue** is managed natively through event transitions and atomic transaction leases without mandatory external message brokers.
     - Projections (Kanban board, task readiness, session context, metrics) are pure reducers (folds) over the event stream.
  2. **Façade Pattern Carriers:**
     - Capabilities defined as GADTs (`EventStore`, `TaskQueue`) in `sarutahiko-effect-signatures` and tagless-final typeclasses (`MonadEventStore`, `MonadTaskQueue`) in `yamaarashi-flow`.
     - **Tier 0:** In-memory STM carrier for instant, zero-IO property testing (`sarutahiko-effect-testkit`).
     - **Tier 1:** `hashigakari-sqlite` embedded carrier for hermetic CI, local CLI, and the Phase 1.5 Hokora vertical slice (zero external daemons).
     - **Tier 2:** `hashigakari-hasql` for scaled multi-worker PostgreSQL deployments.
     - **Tier 3:** Optional `keiro`/`pgmq-hs` bridge adapter if arena interop is needed.
  3. **Hashigakari Backend Expansion Roadmap:**
     - Added MongoDB, MySQL, and Redis compatibility/feature-parity targets.
     - Placed ODBC on the protocol roadmap for enterprise/cross-engine connectivity.

### [DECISION-004] Wire Codecs & Serialization Invariants
* **Topic:** Strict Kogaki zero-transitive-bloat doctrine vs. Aeson.
* **Resolution:** **RESOLVED (BLESSED)**
  1. **Strict Zero-Aeson Doctrine Re-Affirmed:**
     - References to `aeson` in `AI_Coding_Context_Management_SOTA.md` were drift. The strict zero-transitive-bloat invariant (`PLAN.md` Invariant 3) holds across all packages.
     - All wire serialization, task packets, event records, and JSON-RPC messages use `kogaki-core` and `kogaki-wire` over `large-anon` / `sarutahiko-records`.
  2. **Dhall Evaluator Reuse & Row-Typed Bridge (`sarutahiko-format-dhall`):**
     - Per `REUSE_REGISTER.md` §2.13, we reuse the mature Dhall evaluator and bridge the marshalling boundary into `large-anon` rows.
     - Provides an effect-based row-typed interface (`evalDhallRow`) mapping Dhall's typed records directly to `large-anon` rows without rewriting the evaluator.
     - Dhall serves as the canonical typed configuration format for human-authored and generated task/pipeline specifications.

### [DECISION-005] LLM Invocation & REPL Boundary
* **Topic:** MCP Sampling (`sampling/createMessage`) vs. direct model API clients.
* **Resolution:** **RESOLVED (BLESSED)**
  1. **Canonical Substrate Retained (`utai` / `sarutahiko-model`):**
     - `utai` remains the canonical LLM substrate per `LLM_SUBSTRATE_DESIGN.md` (Noh naming: 謡, the chant).
     - Provides the neutral `ModelAPI` GADT effect signature in `sarutahiko-effect-signatures` / `utai`, canonical request renderer for cache/replay simulation, and direct row-typed wire codecs over `kogaki-wire`.
     - Direct backends: `utai-openai`, `utai-anthropic`, `utai-local` (CLI execution via `Process` effect), and `utai-mock` (deterministic testkit for Phase 1.5 Hokora).
  2. **MCP Sampling as an Additional ModelAPI Backend (`utai-mcp`):**
     - MCP Sampling (`sampling/createMessage`) is integrated as an additional execution backend alongside direct provider transports, rather than replacing `utai`.
     - When embedded in an MCP host (Hermes, Claude Code, etc.), `ModelAPI` can route generation requests through MCP sampling to leverage the host's configured models, API keys, and token budgets.
     - When running standalone (headless daemon, CLI, hermetic tests), `utai` runs directly via its provider backends or mock carrier. Zero REPL lock-in.

### [DECISION-006] Spec Extraction & Task Subdivision Package Structure
* **Topic:** Spec extraction package location, granularity oracle, and library reuse.
* **Resolution:** **RESOLVED (BLESSED)**
  1. **Package Scope & Placement (`packages/yamaarashi-spec`):**
     - Sits within the Yamaarashi package family as `packages/yamaarashi-spec`.
     - Models the specification AST, runs `Control.Selective.Over` for static `VirtualTree` resource over-approximation, and pairs code targets with verification harnesses.
  2. **Library Admissions (`REUSE_REGISTER.md`):**
     - `selective`: ADOPTED for selective workflow construction and ahead-of-time static dependency analysis.
     - `algebraic-graphs` (`alga`): ADOPTED for pure algebraic representation and scheduling of task DAGs.
     - `recursion-schemes`: ADOPTED for corecursive task unfolding (`ana`/`hylo`) and hierarchical decomposition with `IsPrimitive` granularity scoring.
  3. **Decomposition Strategy:**
     - Deterministic rule engines first (zero-token cross-target sweeps, toolchain matrices, test splits).
     - Fallback to LLM planner via `utai` / MCP sampling only for novel, exploratory synthesis tasks.

### [DECISION-007] The Layered Split: Utai Substrate Scope vs. Sarutahiko Agent Core
* **Topic:** Division of responsibilities between `packages/utai` (LLM substrate) and `packages/sarutahiko/sarutahiko-agent` (Agent core).
* **Resolution:** **RESOLVED (BLESSED)**
  1. **Layered Split Adopted:**
     - **Utai Scope (`packages/utai`):**
       * Strictly the pure model substrate (the Noh chant: 謡, *vox calculi*).
       * Focuses on absorbing API provider differences behind `ModelAPI` GADT and `MonadModelAPI`:
         - OpenAI-compatible wire codecs & SSE chunk parser (`kogaki-wire`).
         - Anthropic Messages API (`utai-anthropic`) with content blocks and ephemeral prompt-cache breakpoints (`cache_control`).
         - Gemini streaming deltas & local runner adapters (`utai-local` via `Process` effect).
         - MCP Sampling transport bridge (`utai-mcp`).
         - Token counting and embedding models (`ModelAPI.Embed`).
       * Houses pure, abstract LM program primitives (`Utai.Turn` / `Utai.Program`) taking `MonadModelAPI m` and an abstract tool dispatcher `(ToolCall -> m Text)` with zero concrete dependencies on SQLite, POSIX supervision, or MCP servers.
     - **Agent Core Scope (`packages/sarutahiko/sarutahiko-agent`):**
       * Sits above `utai`, `hashigakari`, and `sarutahiko-mcp` as the top-level orchestrator (the guiding kami: 猿田彦).
       * Owns multi-turn conversation loops, the extensible-record tool registry (`large-anon`), user consent/safety allowlists (`sarutahiko-hooks`), plugin sandboxes (`sarutahiko-plugins`), and session event sourcing (`sarutahiko-session`).

---

## 5. Recent Completed Actions (Design Reconciliation & Bootstrap Phase)

1. **Reconciled `REUSE_REGISTER.md`:**
   - Admitted `selective` (§2.25), `algebraic-graphs` / `alga` (§2.26), and `recursion-schemes` (§2.27).
   - Updated Porcupine / Kernmantle (§2.12) to record its superseding by Selective + Alga.
2. **Overhauled `YAMAARASHI_DESIGN.md`:**
   - Codified the two-pass Selective Applicative workflow orchestrator, Build Systems à la Carte scheduler, streaming mixture (`yamaarashi-conduit`, `yamaarashi-streamly`), `yamaarashi-spec`, and the 4 wart safeguards.
3. **Reconciled `AGENTIC_TASK_MANAGEMENT_DESIGN.md`:**
   - Corrected goal drift: restored `hashigakari` as the canonical row-native persistence engine, incorporated the Façade Pattern, Selective workflow DAG, and `utai` + MCP sampling.
4. **Synchronized `NIH_PLAN.md` & `PLAN.md`:**
   - Updated §3.5 and §3.6 layering contracts, Phase 4 package entries, and Invariants 4 & 5 to codify Selective workflow DAGs and the Façade Pattern.
5. **Established Bootstrap Task Packets Series (`b54027b`):**
   - Added `yamaarashi-01-skeletons.yaml` through `yamaarashi-05-dogfood-harness.yaml`.
   - Cleaned obsolete packets and preserved `fix-kogaki-wire-lexer-nonempty.yaml`.
6. **Executed Packet 01 — Yamaarashi Package Skeletons [TASK-003]:**
   - Created minimal cabal packages and stub exposed modules for `yamaarashi`, `yamaarashi-conduit`, `yamaarashi-streamly`, `yamaarashi-flow`, and `yamaarashi-spec`.
   - Registered all 5 packages in `cabal.project`.
   - Verified clean toolchain build under GHC 9.12.2 / GHC2024 via `cabal v2-build packages/yamaarashi*` with zero errors and zero warnings (`-Wall -Werror`).
7. **Executed Packet 02 — Yamaarashi Streaming Kernel & Boundary Adapters [TASK-004]:**
   - Implemented church-encoded (CPS) free-monad streaming kernel `Stream (Of a) m r` with O(1) left-associated binds via Codensity, core combinators (`yield`, `await`, `inspect`, `next`, `fold`, `fold_`, `foldM`, `map`, `filter`, `take`, `drop`, `toList_`, etc.), existential `unfoldStepper` unrolling, and typed concurrency strategy wrappers (`Serial`, `Async`, `Interleaved`, `Parallel`) in `packages/yamaarashi`.
   - Implemented boundary framing adapters (`streamToConduit`, `conduitToStream`, `linesConduit`, `jsonRpcFraming`, `bracketResource`, `bracketStream`) in `packages/yamaarashi-conduit`.
   - Implemented fused in-process hot-loop embedding (`toStreamly`, `fromStreamly`, `foldRows`, `foldRowsM`) over `streamly-core` in `packages/yamaarashi-streamly`.
   - Added Tasty/Hedgehog property test suite in `packages/yamaarashi/test/Spec.hs` verifying stream composition, folds, short-circuiting, and parity with `drainStepper` (all 8 properties passed with 100 iterations each).
   - Verified clean build and zero warnings (`-Wall -Werror`) across all packages.
8. **Executed Packet 03 — Yamaarashi Selective Flow & Build Systems à la Carte Scheduler [TASK-005]:**
   - Implemented Selective workflow AST, `TaskNode`, and `TaskGraph` over `algebraic-graphs` (`alga`) in `packages/yamaarashi-flow/src/Yamaarashi/Flow/Types.hs`.
   - Implemented clean-slate *Build Systems à la Carte* execution scheduler with topological ordering, memoization at `$_` locations, and early cutoff in `packages/yamaarashi-flow/src/Yamaarashi/Flow/Scheduler.hs`.
   - Defined canonical `Worktree` and `TaskQueue` GADT effect signatures in `packages/sarutahiko-effect-signatures`.
   - Defined open tagless capability typeclasses (`MonadWorktree`, `MonadTaskQueue`) in `packages/yamaarashi-flow/src/Yamaarashi/Flow/Capability.hs` under the project-wide Façade Pattern.
   - Added Tasty/Hedgehog test suite in `packages/yamaarashi-flow/test/Spec.hs` verifying mid-run resumption (A & B skipped from cache, only C executed), early cutoff (identical output hash prunes downstream nodes), cascading changes, and cycle rejection (all 4 tests passing with 100 iterations each).
    - Verified clean compilation across all packages with zero warnings.
9. **Executed Packet 04 — Yamaarashi Spec Extraction & Task Subdivision [TASK-006]:**
   - Implemented specification AST, inert resource descriptors, and `VirtualTree` in `packages/yamaarashi-spec/src/Yamaarashi/Spec/Types.hs`.
   - Implemented Pass 1 ahead-of-time static analysis via `Control.Selective.Over` in `packages/yamaarashi-spec/src/Yamaarashi/Spec/VirtualTree.hs`, computing strict union over-approximations across conditional branches with zero IO.
   - Implemented corecursive task subdivision via `recursion-schemes` (`hylo`) with `IsPrimitive` granularity scoring and task packet serialization in `packages/yamaarashi-spec/src/Yamaarashi/Spec/Subdivide.hs`.
   - Added Tasty/Hedgehog property test suite in `packages/yamaarashi-spec/test/Spec.hs` (3/3 property tests passing with 100 runs each).
   - Verified all 15 property tests across `yamaarashi`, `yamaarashi-flow`, and `yamaarashi-spec` pass with zero warnings under `-Wall -Werror`.
10. **Executed Packet 05 — Standalone Yamaarashi Runner & First Dogfood Milestone [TASK-007]:**
    - Delivered standalone CLI executable `yamaarashi-exec` in `packages/yamaarashi-flow/app/Main.hs` supporting `run <packet.yaml>`.
    - Registered `typed-process` in `docs/registers/REUSE_REGISTER.md` §2.28 and integrated strongly typed process supervision for git worktree isolation.
    - Connected SQLite event store ledger recording task lifecycle events (`TASK_STARTED`, `WORKTREE_PROVISIONED`, `STEP_STARTED`, `STEP_EXECUTED`, `VERIFICATION_STARTED`, `VERIFICATION_PASSED`, `COMMIT_CREATED`, `TASK_COMPLETED`, `WORKTREE_TEARDOWN`) into `.yamaarashi/events.sqlite3`.
    - Successfully executed the dogfood target `docs/task_packets/fix-kogaki-wire-lexer-nonempty.yaml` through `yamaarashi-exec`:
      1. Spawned isolated worktree at `/home/nyc/src/sarutahiko-wt-fix-kogaki-wire-lexer-nonempty` on branch `yamaarashi/task-fix-kogaki-wire-lexer-nonempty`.
      2. Applied safe, non-empty refactoring to `Kogaki.Wire.Json.Lexer.hs` via `BSC.uncons`.
      3. Passed all 3 verification gates: clean compilation under `-Wall -Werror`, all 14 `test-kogaki-wire` invariant tests passing, and grep audit verifying zero calls to `BSC.head`, `BS.tail`, or `!!` remain.
      4. Generated commit `661e832` with proper attribution trailers and fast-forward merged it into HEAD.
      5. Bracketed cleanup cleanly unmounted and destroyed the isolated worktree directory and temporary branch.
    - Verified all test suites across `kogaki-wire`, `yamaarashi`, `yamaarashi-flow`, and `yamaarashi-spec` pass 100% with zero warnings.
    - **Yamaarashi Orchestrator Bootstrap Series (Packets 01–05) is now COMPLETE!**
11. **Adapted Roadmap Task Packets for Yamaarashi Execution [TASK-008]:**
    - Audited, rewritten, and structured the entire sequence of roadmap task packets in `docs/task_packets/` conforming to `TASK_PACKET_BEST_PRACTICES.md` and the 6 blessed design decisions:
      * `phase1.5-01-hashigakari-sqlite.yaml`: Embedded SQLite carrier for `EventStore` and `TaskQueue` under the Façade Pattern (DECISION-002, DECISION-003), replacing legacy `setup-keiro-state.yaml`.
      * `phase1.5-02-utai-mock.yaml`: LLM substrate `utai` with `ModelAPI` GADT and `utai-mock` deterministic replay carrier for Hokora slice testing (DECISION-005).
      * `phase1.5-03-hokora-slice.yaml`: Phase 1.5 autonomous turn vertical slice proving the skinny spine protocol (`HOKORA_SPEC.md`).
      * `refactor-logical-string.yaml`: Structured `LogicalString` and UTF-8 codecs conforming to `KOGAKI_DESIGN.md` §3.
      * `phase2-agent-core.yaml`: Full agent core ReAct turn loop, tool registry, and session persistence.
      * `phase3-surfaces-codeintel.yaml`: TUI, Gateway, ACP surfaces, and ctags-compatible tag extractor.
12. **Reorganized Repository into Component-Grouped Monorepo Structure [TASK-009-PREP]:**
    - Grouped all packages under `packages/` into their canonical Noh component families under Pattern A (`packages/<component>/<full-package-name>`):
      * `packages/kogaki/`: `kogaki-core`, `kogaki-wire`
      * `packages/yamaarashi/`: `yamaarashi`, `yamaarashi-conduit`, `yamaarashi-streamly`, `yamaarashi-flow`, `yamaarashi-spec`
      * `packages/sarutahiko/`: `sarutahiko-fields`, `sarutahiko-records`, `sarutahiko-schema`, `sarutahiko-process`, `sarutahiko-jsonrpc`, `sarutahiko-mcp`, `sarutahiko-effect-signatures`, `sarutahiko-effect-effectful`, `sarutahiko-effect-polysemy`, `sarutahiko-effect-testkit`
      * Preserved `packages/spikes/handlers-as-records`
    - Updated `cabal.project` to reference the new component-nested package paths.
    - Updated `packages/yamaarashi/yamaarashi-flow/app/Main.hs` paths for `kogaki-wire` verification.
    - Updated all task packets (`phase1.5-01-hashigakari-sqlite.yaml`, `phase1.5-02-utai-mock.yaml`, `phase1.5-03-hokora-slice.yaml`, `phase2-agent-core.yaml`, `phase3-surfaces-codeintel.yaml`, `phase4-data-protocol.yaml`, `refactor-logical-string.yaml`) to use package names in `packages:` and component paths in actions.
    - Verified full compilation with `cabal v2-build all` and 100% test passes across all 6 suites (`kogaki-wire`, `sarutahiko-mcp`, `sarutahiko-jsonrpc`, `yamaarashi-spec`, `yamaarashi-flow`, `yamaarashi`).
13. **Executed Pre-Phase 1.5 Sweep 01 — Effect Framework Neutrality via Façade Pattern [TASK-009] (`0a169e5`):**
    - Promoted full subprocess lifecycle GADT (`Process m`) to `packages/sarutahiko/sarutahiko-effect-signatures` with zero concrete effect library dependencies (DECISION-002).
    - Implemented tagless-final capability typeclass `MonadProcess` and bracketed runner `withSupervisedChild` in `packages/sarutahiko/sarutahiko-process/src/Sarutahiko/Process/Capability.hs`.
    - Implemented pure POSIX supervisor and environment hygiene in `packages/sarutahiko/sarutahiko-process/src/Sarutahiko/Process/Supervisor.hs`.
    - Purged direct `effectful-core` dependencies from `sarutahiko-process` and `sarutahiko-mcp`.
    - Implemented dual-interpreter instances for `Eff es` and `Sem r` in `sarutahiko-effect-effectful` and `sarutahiko-effect-polysemy`.
    - Verified dual-interpreter parity in `sarutahiko-effect-testkit` (Clock, Resource, Process, Log parity tests all 100% passing).
    - Executed cleanly via `yamaarashi-exec run docs/task_packets/sweep-01-effect-facade.yaml` with zero warnings under `-Wall -Werror`.
14. **Executed Pre-Phase 1.5 Sweep 02 — Type-Level Non-Emptiness via `mono-traversable` [TASK-010] (`fad81ac`):**
    - Registered `mono-traversable` in `docs/registers/REUSE_REGISTER.md` §2.29 for sequence polymorphism and non-emptiness guarantees (`NonNull`).
    - Added `mono-traversable >= 1.0.17` to `packages/kogaki/kogaki-wire`, `packages/sarutahiko/sarutahiko-jsonrpc`, and `packages/sarutahiko/sarutahiko-mcp`.
    - Enforced `NonNull Text` for JSON-RPC `reqMethod` and `rawReqMethod` with `IsString (NonNull Text)` instance.
    - Added `dispatchBatch` and `dispatchTypedBatch` for structural non-emptiness in JSON-RPC batching, returning spec-compliant `-32600 Invalid Request` on empty batches or empty methods without partial matches.
    - Enforced `SseFieldLabel` (`NonNull ByteString`) and `renderDataLine` in `Kogaki.Wire.SSE.Parser`, eliminating all partial operations (`BSC.head`, `BS.tail`).
    - Executed via `yamaarashi-exec`, passed all verification checks, and verified all 3 test suites (`test-kogaki-wire`, `test-jsonrpc`, `test-mcp`) passing 100% with zero warnings under `-Wall -Werror`.
15. **Executed Pre-Phase 1.5 Sweep 03 — `LogicalString` and UTF-8 Codecs [TASK-011] (`1b7ce19`):**
    - Introduced canonical `LogicalString` newtype over `Text` in `packages/kogaki/kogaki-core/src/Kogaki/Core/String.hs` with total boundary conversions (`fromByteString`, `fromByteStringLenient`, `toByteString`, `fromText`, `toText`) and `MonoTraversable` instance.
    - Updated `Kogaki.Wire.Json.Decode` with row-native `FromJsonField` and `ToJsonField` instances for `LogicalString` and `NonNull LogicalString`.
    - Integrated `tokenLogicalString` in `Kogaki.Wire.Json.Lexer` and `sseDataLogical` / `mkSseEventLogical` in `Kogaki.Wire.SSE.Parser`.
    - Enforced zero partial functions across `kogaki-core` and `kogaki-wire`.
    - Added Hedgehog property test suite in `packages/kogaki/kogaki-core/test/Spec.hs` (6/6 tests passing with 100 runs each).
    - Executed cleanly via `yamaarashi-exec run docs/task_packets/refactor-logical-string.yaml` in isolated git worktree with SQLite event tracking, passed verification gates, and fast-forward merged to HEAD.
16. **Integrated First-Class Hermes Agent Delegation in `yamaarashi-exec`:**
    - Extended `TaskPacket` envelope and parser in `packages/yamaarashi/yamaarashi-flow/app/Main.hs` with `executor` (`hermes`, `script`, `auto`), `model`, `skills`, `max_turns`, and `run_budget` fields adhering to Zero-Aeson parsing.
    - Added automated seeding of `./tags` into isolated worktree on provision to grant spawned leaf workers instant, zero-token symbol lookups.
    - Implemented `runHermesStep` delegating turn execution headlessly (`hermes chat --in <wtDir> --query-file ... --oneshot --yolo --accept-hooks`) with full access to code intelligence tools (`tags`, `tricorder`, `contextful`).
    - Integrated structured markdown prompt synthesis (`buildHermesPrompt`) embedding task invariants, ground rules, and verbatim YAML blueprints.
    - Updated git commit creator with Linux kernel-style `Assisted-by` attribution reflecting Hermes / OmniRoute models alongside Antigravity architecture attribution.
    - Verified compilation and test suite (`yamaarashi-flow-test`) passing 100% with zero warnings under `-Wall -Werror`.
17. **Executed Phase 1.5 Packet 02 — `utai-mock` & Native Utai LLM Client [TASK-013] (`b283c4b`):**
    - Implemented `packages/sarutahiko/sarutahiko-effect-signatures`:
      * `Sarutahiko.Effect.ModelAPI`: Neutral GADT covering `Complete`, `Stream`, `Embed`, and `Count`.
    - Implemented `packages/utai/utai`:
      * `Utai.Types`: Domain re-exports and zero-token local provider profiles (`omnirouteProfile`, `opencodeProfile`, `kaggleProfile`).
      * `Utai.Capability`: Open tagless capability typeclass `MonadModelAPI` under the Façade Pattern.
      * `Utai.Wire`: Strictly zero-Aeson wire codecs for OpenAI-compatible completions and SSE streaming.
      * `Utai.Mock`: Deterministic mock interpreter and fixture store enforcing laws L1–L4.
      * `Utai.Client`: Direct in-tree zero-cost OpenAI-compatible live client with fail-closed connect/execution timeouts and fallback cascades.
    - Integrated native `executor: utai` into `yamaarashi-exec`, eliminating subprocess wrapper deadlocks and enabling native in-tree zero-cost task execution.
    - Added `--allow-empty` to `yamaarashi-exec` commit step for clean milestone recording.
    - Executed `docs/task_packets/phase1.5-02-utai-mock.yaml` through `yamaarashi-exec`:
      1. Isolated worktree provisioned and seeded with `./tags`.
      2. Native `Utai` client queried `mistral/codestral-latest` via local OmniRoute with zero external token burn.
      3. Passed verification gate (`cabal v2-build utai` and `scripts/tasks/phase1.5-02-utai-mock-verify.sh`).
      4. Generated commit `b283c4b` with attribution trailers and fast-forward merged to HEAD.
      5. Bracketed cleanup destroyed worktree and temporary branch.
18. **Executed Phase 1.5 Packet 03 — Hokora Autonomous Turn Vertical Slice [TASK-014] (`7af5470` / `23983d4`):**
    - Implemented `packages/hokora/hokora`:
      * `Hokora.Types`: Spine v0.2 payload schemas (`SessionOpenedPayload`, `MessagePayload`, `ToolInvokedPayload`, `ToolObservedPayload`, `SessionClosedPayload`), strictly zero-Aeson encoders/decoders over `kogaki-wire`, `TurnResult`, `SessionContext`, and deterministic `fnv1a64Hex` hashing.
      * `Hokora.Reducer`: Pure fold over the event stream hydrating `SessionContext` with fail-closed filtering over unknown events and computing deterministic prompt-cache prefix hash per `HOKORA_SPEC.md` §4 Step 6.
      * `Hokora.Turn`: Autonomous single-turn ReAct program in `Eff es` and tagless capability typeclasses (`MonadModelAPI`, `MonadEventStore`), with in-process conforming MCP server integration (`mkStandardEchoServer`, `dispatchMcpServer`).
      * `app/Main.hs`: CLI executable `hokora-run` executing end-to-end autonomous turn with real SQLite event logging and summary reporting.
      * `test/Spec.hs`: Tasty/Hedgehog test suite verifying 4 properties (turn without tools, turn with MCP tools, reducer replay parity, and prefix hash stability) passing 100% (100 runs each).
    - Thesis measurement: Hokora delivered in **664 lines core / 891 total lines** (well within budget ≤2,000 lines).
    - Executed cleanly via `yamaarashi-exec run docs/task_packets/phase1.5-03-hokora-slice.yaml` using native zero-cost `utai` executor, passed verification gates, and fast-forward merged to HEAD.
    - **Phase 1.5 (Skinny Spine Proof) is now COMPLETE!**
19. **Executed Phase 2 — Agent Core (`sarutahiko-session`, `sarutahiko-hooks`, `sarutahiko-plugins`, `sarutahiko-agent`) [TASK-015] (`eb16222` / `04ab7f8`):**
    - Implemented full 4-package Tier 2 agent core per `NIH_PLAN.md` §2 and DECISION-007 (The Layered Split):
      * `packages/sarutahiko/sarutahiko-session`: Session persistence (`utaibon` 謡本) backed by `hashigakari-sqlite`, conversation-tail reducer guaranteeing strict prompt-cache prefix preservation, and deterministic `fnv1a64Hex` hashing. (3 Hedgehog properties passing 100%).
      * `packages/sarutahiko/sarutahiko-hooks`: Subprocess hook supervisor with fail-closed `sigKILL` hard deadline enforcement, safe mode consent checking, and pre-approved command execution. (4 Hedgehog properties passing 100%).
      * `packages/sarutahiko/sarutahiko-plugins`: Manifest validation against capability allowlists and kill-lists. (4 Hedgehog properties passing 100%).
      * `packages/sarutahiko/sarutahiko-agent`: Dynamic extensible-record tool registry (`ToolRegistry`), bounded ReAct turn program ($N \le 10$), multi-turn conversation loop, and standalone CLI executable `sarutahiko`. (5 Hedgehog properties passing 100%).
    - Authored comprehensive verification script `scripts/tasks/phase2-agent-core-verify.sh` auditing all 4 packages, all 16 property tests, and CLI execution.
    - Executed cleanly via `cabal v2-run yamaarashi-flow:exe:yamaarashi-exec -- run docs/task_packets/phase2-agent-core.yaml` using zero-cost native `utai` executor with local OmniRoute (`mistral/codestral-latest`).
    - Passed all verification gates, generated commit `04ab7f8` with attribution trailers, and fast-forward merged to `master`.
    - **Phase 2 (Agent Core) is now COMPLETE!**
20. **Migrated Forked Dependencies to Zero-Friction `source-repository-package` (`70e2574`):**
    - Pushed maintainer fork branch `nadia.chambers/large-records-interfaces-001` (with `beam-large-anon` and interop extensions) to `git@github.com:NadiaYvette/large-records.git` with tag `v0.4.0-nadia`.
    - Migrated `sarutahiko/cabal.project` from fragile local relative paths (`../large-records-interfaces`) to declarative `source-repository-package` with tag `v0.4.0-nadia`.
    - Dropped obsolete unmodified sibling references (`../effectful`, `../polysemy`).
    - Added gitignored `cabal.project.local` pattern with `cabal.project.local.example` for zero-impact local multi-repo co-development.
    - Verified all test suites, builds, and CLI executions pass 100% cleanly without local sibling dependencies.
21. **Executed Repository-Wide Intellectual Credit, Derivation & Multi-Licensing Audit:**
    - Established explicit derivation principle per `DOC_STRATEGY.md` §9: intellectual credit is granted by choice, not mere legal obligation. Even where clean-room re-implementation or absence of patch deltas removes statutory copyleft requirements, synthesis and re-expression of conceptual architectures are treated as genuine intellectual derivations.
    - Authored canonical root `NOTICE.md` detailing conceptual genealogy across all subsystems (streaming, workflows, parsing, extensible records, databases, effects, agent core, model substrates, and tooling).
    - Authored root `CREDITS.md` honoring individuals (Nadeem Bitar, Nous Research, Edsko de Vries, Andrey Mokhov, Michael Snoyman, Harendra Kumar, Michael Thompson, Bryan O'Sullivan, Nikita Volkov, Travis Whitaker, Sandy Maguire, Ertugrul Söylemez, Dominik Peteler, Edward Kmett, Anthony Cowley, Yves Parès, Tom Nielsen, Andreas Herrmann, Alexander Vieth) and research lineages.
    - Populated `LICENSES/` with canonical license texts (`BSD-3-Clause`, `BSD-2-Clause`, `MIT`, `Apache-2.0`, `AGPL-3.0`, `SQLite-Blessing`) and retained Apache-2.0 §4(d) notices (`NOTICE-streamly.txt`, `NOTICE-beam.txt`, `NOTICE-hermes.txt`).
    - Created living ledger `docs/registers/ATTRIBUTION_REGISTER.md` cataloging package derivations, upstream licenses, URLs, and code touchpoints; registered in `docs/INDEX.md` and `AGENTS.md`.
    - Added missing `LICENSE` files to `kogaki-wire`, `sarutahiko-process`, `sarutahiko-jsonrpc`, `sarutahiko-schema`, and `spikes/handlers-as-records`.
    - Enriched all 26 package `.cabal` files with detailed descriptions, intellectual lineage, and pointers to `NOTICE.md`.
    - Audited top-level module Haddock headers across all core packages with explicit conceptual attribution.
    - Verified entire repository builds warning-free (`cabal v2-build all`) and all property and conformance test suites pass 100%.
22. **Incorporated Compiler Audit on Kernmantle vs. Large-Records, Relocated Audits, and Preserved Tutoring Transcript:**
    - Committed tutoring dialogue archive `docs/transcripts/AI-Assisted Codebase Tutoring Strategies.md` detailing GHC Arrow desugaring (`GHC.Rename.Arrow`, `GHC.Tc.Gen.Arrow`, `GHC.HsToCore.Arrows`), `IsLabel` constraint mechanics, and TC plugin interactions.
    - Relocated loose audit documents `docs/extensible_record_effects_audit.md` and `docs/mono_traversable_nonempty_audit.md` into `docs/audits/`.
    - Updated `docs/notes/YAMAARASHI_DESIGN.md` §2.4 and `docs/registers/REUSE_REGISTER.md` §2.12 with findings from the compiler audit:
      * Clarified the TC plugin collision misconception: neither `kernmantle` nor `vinyl` uses a TC plugin; rather, the collision is asymmetric, caused by `large-records`' TC plugin prematurely intercepting unresolved `alpha` unification variables during GHC's delayed arrow tuple unification (`GHC.Tc.Gen.Arrow`).
      * Documented the 6 retrospective coexistence strategies (the Airlock let-binding pattern, in-line `TypeApplications`, proxy funneling, polite plugin yield on unresolved variables, porting `kernmantle` onto `large-anon`, and GHC arrow typechecker eager type propagation).
      * Confirmed that while coexistence answers turned up retrospectively, deeper categorical, architectural, and ergonomic concerns conclusively justify superseding arrows (categorical opacity preventing static over-approximation via `Control.Selective.Over`, escaping skolems in nested tuple environments, ergonomic degradation, and clean alignment of `selective` + `alga` with *Build Systems à la Carte*).
    - Updated `docs/INDEX.md` inventory table registering the relocated audit reports and new tutoring transcript.
23. **Executed Phase 3 — Surfaces & Code Intelligence (`sarutahiko-tui`, `sarutahiko-gateway`, `sarutahiko-acp`, `sarutahiko-tags`) [TASK-016] (`029e790` / `5e403b9`):**
    - Implemented full 4-package Tier 3 surfaces and code intelligence per `NIH_PLAN.md` §4:
      * `packages/sarutahiko/sarutahiko-tui`: Terminal UI with extensible record state (`TuiState`), declarative layout, streaming token rendering, keypress cancellation, and JSON-RPC 2.0 communication with agent core. (6 Hedgehog properties passing 100%).
      * `packages/sarutahiko/sarutahiko-gateway`: Multi-platform chat gateway (Telegram, Discord, Slack, Webhook) via `GatewayEffect`, bracketed streaming, and tagless capabilities. (4 Hedgehog properties passing 100%).
      * `packages/sarutahiko/sarutahiko-acp`: Agent Client Protocol stdio JSON-RPC adapter for Zed/editor integration with initialization handshake and tool dispatch. (4 Hedgehog properties passing 100%).
      * `packages/sarutahiko/sarutahiko-tags`: Fast scope-stack symbol tag extractor for Haskell and C emitting Vi/Ex and Universal Ctags JSON Lines format, with standalone CLI executable `sarutahiko-tags`. (4 Hedgehog properties passing 100%).
    - Authored comprehensive verification script `scripts/tasks/phase3-surfaces-codeintel-verify.sh` auditing all 4 packages, all 18 property tests, ctags CLI execution (Vi & JSON Lines), zero-Aeson compliance, and zero partial functions.
    - Updated `docs/registers/ATTRIBUTION_REGISTER.md` recording intellectual provenance for Brick, Telega, Discord-haskell, Slack-web, Zed ACP, and Universal Ctags lineages.
    - Configured task packet `docs/task_packets/phase3-surfaces-codeintel.yaml` targeting native zero-cost `utai` executor with local OmniRoute (`mistral/codestral-latest`).
    - Executed cleanly via `cabal v2-run yamaarashi-flow:exe:yamaarashi-exec -- run docs/task_packets/phase3-surfaces-codeintel.yaml`.
    - Passed all verification gates (100% PASS), generated commit `5e403b9` with attribution trailers, and fast-forward merged to `master`.
    - **Phase 3 (Surfaces & Code Intelligence) is now COMPLETE!**
24. **Executed Phase 4 — Data Protocols (`hashigakari-core`, `hashigakari-syntax`, `hashigakari-hasql`, `sarutahiko-format-dhall`) [TASK-017] (`1668a12` / `724309b`):**
    - Implemented full 4-package Tier 4 data protocol layer per `NIH_PLAN.md` §4, `HASHIGAKARI_DESIGN.md`, DECISION-003, and DECISION-004:
      * `packages/hashigakari/hashigakari-core`: Row-typed relational query AST (`Select`, `Projection`, `Where`, `Join`, `Table`, `Filter`, `OrderBy`, `Limit`, `Offset`), column descriptors (`Column`), typed expressions (`Expr`), and RFC 7396 TriState patch algebra (`Patch`, diff, apply). (4 Hedgehog properties passing 100%).
      * `packages/hashigakari/hashigakari-syntax`: Dialect-indexed SQL compilation supporting PostgreSQL, SQLite, and MySQL; type-level capability ceilings (`Supports` type family enforcing dialect features like `JSONB`, `WindowFunctions`, `PositionalPlaceholders`); minimal TriState UPDATE statement generation. (5 Hedgehog properties passing 100%).
      * `packages/hashigakari/hashigakari-hasql`: Scaled PostgreSQL execution backend, thread-safe connection pool with bracketed leases (`withHasqlPool`), existential `Stepper IO (Record Identity r)` streaming cursors, `HasqlEffect` GADT, and `MonadHasql` capability typeclass with pure mock interpreter. (4 Hedgehog properties passing 100%).
      * `packages/sarutahiko/sarutahiko-format-dhall`: Total, dependency-light Dhall record parser and evaluator bridging typed Dhall records directly into `large-anon` rows (`evalDhallRow`, `evalDhallRowText`, `renderDhallRow`) without intermediate Aeson ASTs. (4 Hedgehog properties passing 100%).
    - Authored comprehensive verification script `scripts/tasks/phase4-data-protocol-verify.sh` auditing all 4 packages, all 17 property tests, strict Zero-Aeson compliance, and zero partial functions.
    - Updated `docs/registers/ATTRIBUTION_REGISTER.md`, `NOTICE.md`, and `CREDITS.md` recording intellectual provenance for Beam, Rel8, Hasql, SQLite, and Dhall lineages.
    - Configured task packet `docs/task_packets/phase4-data-protocol.yaml` targeting native zero-cost `utai` executor with local OmniRoute (`mistral/codestral-latest`).
    - Executed cleanly via `cabal v2-run yamaarashi-flow:exe:yamaarashi-exec -- run docs/task_packets/phase4-data-protocol.yaml`.
    - Passed all verification gates (100% PASS), generated commit `724309b` with attribution trailers, and fast-forward merged to `master`.
    - **Phase 4 (Data Protocols) is now COMPLETE!**
25. **Executed Phase 5 — Self-Hosting Agent Core & Native Workflow Orchestration (`sarutahiko-agent`, `yamaarashi-flow`, `hashigakari-core`, `hashigakari-sqlite`) [TASK-018] (`f1642c0` / `1a49d93`):**
    - Implemented live ModelAPI carrier and substrate in `packages/sarutahiko/sarutahiko-agent`:
      * `Sarutahiko.Agent.Live`: Production OpenAI-compatible streaming carrier with multi-profile fallback across OmniRoute (`mistral/codestral-latest` at `http://localhost:20128/v1`) and OpenCode (`http://127.0.0.1:20129/v1`), token accounting, streaming response metrics, and prefix hash stability.
      * `Sarutahiko.Agent.Tools`: Autonomous coding tool suite (`readFileTool`, `writeFileTool`, `replaceFileTool`, `runCommandTool`, `checkBuildTool`) registered in `codingAgentRegistry`, with zero-allocation parameter parser (`parseFieldString`) built directly on `kogaki-wire` and `large-anon` without `aeson`.
      * CLI executable `sarutahiko` updated with `--live` and `--mock` execution flags.
      * 7 Hedgehog properties passing 100%.
    - Implemented native task ledger and Kanban state projection in `packages/yamaarashi/yamaarashi-flow`:
      * `Yamaarashi.Flow.Ledger`: Typed SQLite task event store (`initTaskLedger`, `logTaskEvent`, `readTaskEvents`) using prepared statements and parameterized bindings, completely eliminating external `sqlite3` CLI shell-outs.
      * Pure Kanban board state projection (`projectKanban`) folding task lifecycle events into columns (`ColBacklog`, `ColReady`, `ColInProgress`, `ColVerifying`, `ColDone`, `ColFailed`) with attempt tracking.
      * CLI runner `yamaarashi-exec`: Native support for `executor: sarutahiko` driving worktree sandbox execution directly through in-tree agent core with iterative repair loops ($K \le 3$) and git attribution trailers.
      * 6 Hedgehog properties passing 100%.
    - Authored comprehensive verification script `scripts/tasks/phase5-self-hosting-orchestration-verify.sh` auditing all 4 packages, all 21 property tests, CLI execution, strict Zero-Aeson compliance, and zero partial functions.
    - Updated `docs/registers/ATTRIBUTION_REGISTER.md` and `NOTICE.md` recording intellectual provenance for Hermes coding tools, Utai live streaming client, and direct SQLite task ledgers.
    - Authored task packet `docs/task_packets/phase5-self-hosting-orchestration.yaml` (`0271fd3`).
    - Executed cleanly via `cabal v2-run yamaarashi-flow:exe:yamaarashi-exec -- run docs/task_packets/phase5-self-hosting-orchestration.yaml`.
    - Passed all verification gates (100% PASS), generated commit `1a49d93` with attribution trailers, and fast-forward merged to `master`.
    - **Phase 5 (Self-Hosting & Full Native Orchestration) is now COMPLETE!**

---

## 6. Immediate Workqueue (The Frontier)

> [!NOTE] Phase 5 COMPLETE & Self-Hosting Agent Engine Operational
> All four Phase 5 packages (`sarutahiko-agent`, `yamaarashi-flow`, `hashigakari-core`, `hashigakari-sqlite`) are COMPLETE and VERIFIED with 21/21 Hedgehog property tests passing.
> The autonomous agent core is now capable of self-hosting worktree execution, tool execution, direct-sqlite event persistence, and pure Kanban lifecycle projections.
> Operational frontier is advanced to Phase 6 (`phase6-production-hardening-ecosystem`).

### [TASK-019] Plan and Execute Phase 6: Production Hardening & Ecosystem Integration
* **Objective:** Complete end-to-end integration across all subsystems:
  - Wire full multi-dialect database backends in `hashigakari-syntax` and `hashigakari-hasql`.
  - Connect `sarutahiko-tui` and `sarutahiko-gateway` directly to the live `sarutahiko-agent` core.
  - Stress-test long-horizon autonomous task loops with worktree cleanup and token budgets.
* **Target Packages:**
  - `sarutahiko-agent`
  - `sarutahiko-tui`
  - `sarutahiko-gateway`
  - `yamaarashi-flow`
  - `hashigakari-syntax`
* **Verification Command:** `cabal v2-test all`

