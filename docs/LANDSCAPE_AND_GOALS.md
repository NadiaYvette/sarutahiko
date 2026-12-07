# Nadiverse Research Landscape, Prior Art & Master Goal Ledger

**Status:** Living Reference & Goal Register
**Updated:** 2026-12-07
**Companion Docs:**
- `sarutahiko/docs/GARGAMELLE_THEORY_TEXTBOOK.md` (Ch. 1–5 + Appendix A Proof Debt Ledger)
- `sarutahiko/docs/notes/WIRE_TRANSPORT_AND_STOCHASTIC_CYBERNETICS.md` (Track W & Track S)

---

## 1. Prior Art & Attribution Register

Explicit mapping between external research programmes and our Nadiverse stack—recording
both **what we acknowledge/adopt** and **where our synthesis diverges**.

| Cluster | Key Works & Authors | What We Acknowledge / Adopt | What Is Distinct in Our Stack |
| :--- | :--- | :--- | :--- |
| **Vericoding & Correctness-by-Construction (CbC)** | Shaowei Lin, *AI-assisted Coding: Correct by Construction, Not by Generation* (Topos Institute, May 2024); Lin et al., *Refine yourself a code for great good!* (2025) & *A benchmark for vericoding* (2025); Dijkstra/Morgan CbC + LLM refinement literature | Framing LLM-driven formal synthesis as specification-first **vericoding** rather than post-hoc vibe coding; incremental refinement rules; Dafny/Verus/Lean benchmark baselines. | Multi-tier quota-aware orchestrator (`yamaarashi` + `utai`) paired with sheaf cohomology ($H^1$) escalation and anti-Gettier `WitnessGrade` pomoids. |
| **Typed Holes & Live Contextualisation** | Cyrus Omar, Andrew Blinn, Xiang Li, June Hyung Kim (Hazel Lab): *Statically Contextualizing LLMs with Typed Holes* (OOPSLA 2024), *Grove* commutative editor calculus (POPL 2025), *Incremental Bidirectional Typing* (OOPSLA 2025), *Bidirectional Type Slicing* (POPL 2027) | Typed-hole contextual prompts (`TermSketch`), minimal bidirectional type slices for slashing context size in `Yamaarashi.Flow.Context`, commutative AST editing (`gpatch` / `ast-grep`). | `Poly` state-dependent MCP manifests dynamically swapping admissible tools per `DriverPosition` (`notifications/tools/list_changed` / `subscriptions/listen`). |
| **Type-Constrained Decoding** | Niels Mündler, Jingxuan He, Hao Wang, Koushik Sen, Dawn Song, Martin Vechev, *Type-Constrained Code Generation with Language Models* (PLDI 2025) | Prefix-automaton token masking during decoding—directly applicable when steering local `ollama` / open-weight models in `utai`. | Complementary to our structural `<<<CREATE>>>`/`<<<EDIT>>>` + `ast-grep` edit boundaries for remote black-box gateways. |
| **Refinement-Type Synthesis** | Nadia Polikarpova, Ivan Kuraj, Armando Solar-Lezama, *Synquid* (PLDI 2016); Ranjit Jhala et al., Liquid Haskell | Liquid refinement types, qualifier bases, and deductive synthesis (`LiquidHyperdoctrine` + Galois separator in `gargamelle`). | Lifting Liquid refinement synthesis onto cellular sheaves and Grothendieck $C$-set comorphisms bridging Haskell/SMT with empirical C/Cabal models. |
| **Proof-Carrying Agent Semantics** | Dan Ghica, *Code in the Age of Agents: From Black Boxes to Proofs* | Moving agent workflows from opaque diffs to compositional proof artifacts; contrast with single-language managed ecosystems (Cangjie/CLR). | Polyglot `OrganIR` / MLIR lowering (`frankenstein` + `organ-bank`) + Perceus reference counting + $(m, n, k, r)$ virtual equipments. |
| **Categorical Probability & Cybernetics** | Tobias Fritz (Markov categories); Matteo Capucci, Bruno Gavranović, Jules Hedges, Eigil Rischel (`Para(Optic)` / Bellman optics); Toby St Clere Smithe (Bayesian lenses); Shaowei Lin (control-as-inference, 2025) | `FinStoch` Bayesian bandit routing + 1-step optimal stopping (`Track S`) and compositional Bayesian lenses over fixed-point particle filters (`libsmc`). | Strict anti-Gettier firewall: probabilities steer routing/timeouts only and never promote `WitnessGrade`. |

---

## 2. Consolidated Master Goal Ledger

Statuses: **`ACTIVE`** (in flight now) · **`NEXT`** (immediate sequel) · **`QUEUED`** (designed & ready) · **`DEFERRED`** (explicitly parked) · **`DONE`**

### A. Autonomous Runner & Structural Editing (`sarutahiko` / `yamaarashi` / `gachi`)
| ID | Goal | Status | Tracking Artifact |
| :--- | :--- | :--- | :--- |
| `G01` | Runner hardening: Tier-0 gate, `WorkDAG` `abort`/`revive`/`replace`, `T_step`/`T_progress` watchdogs, `DirectDiffPrompt` `RoleSystem`, `CREATE`/`EDIT` blocks, `--reflink=auto` `dist-newstyle` | **`DONE`** | `7eab87c`, `9286275`, `d49f388`, `e815943` |
| `G02` | `UTAI_NO_DIFF` intra-attempt rotation, canonical-model timeout leases across gateways, raw `finish_reason`/`reasoning`/`tool_calls` logging | **`ACTIVE`** | `TP-YAMA-PROTO-002.dhall` |
| `G03` | Zero-quota Tier-2 dogfooding of `Yamaarashi.Flow.Context` + `Yamaarashi.Flow.Subdivide` + CLI wiring + live `subdivide` on `TP-FRANK-Q03-007` | **`NEXT`** | `TP-YAMA-CTX-001`, `TP-YAMA-SUBDIV-001` |
| `G04` | Bounded automatic subdivision loop (`--auto-subdivide`, `maxSplitDepth=2`, `minByteReduction>=30%`) | **`QUEUED`** | `TP-YAMA-AUTOSPLIT-001` |
| `G05` | Live daemon control plane (`pause`/`resume`/`abort`/`revive`/`replace`/`tail`) over `AF_UNIX` `SOCK_SEQPACKET` + MCP `2026-07-28` + Antigravity plugin/`hooks.json` | **`QUEUED`** | `TP-YAMA-DAEMON-CTL-001` (`Q-WIRE-1`) |
| `G06` | Write-capable in-process Rust `ast-grep-edit-mcp` (`ast-grep-core` + `ast-grep-config` + `ast-grep-outline` with `dry_run` diff preview) for Antigravity & `yamaarashi` | **`QUEUED`** | Interim polyglot AST editing until `smirk` |
| `G07` | Canonical `RepoLayout` / `WorkspaceGraph` discovery API in `gachi-schema` (2-level, 3-level, `sublibs/`, `.cabal`/`Cargo.toml`/`go.work`) | **`QUEUED`** | Unifies `yamaarashi`, `gachi`, `nadiverse-release` |

### B. Compiler, Verification & Theory Core (`gargamelle` / `frankenstein` / `polytropos` / `penelope`)
| ID | Goal | Status | Tracking Artifact |
| :--- | :--- | :--- | :--- |
| `G08` | Round-1 Deductive Core (`ARC-GARG-THEORY-001` Ch. 1–5 + Appendix A Proof Debt Ledger) | **`DONE`** | `gargamelle` + `sarutahiko-agent` |
| `G09` | Clear Round-1 `CodeGap` #1–#6 (`Equipment.hs` `restrictContract`/sorts, `CSet.hs` dense `sigmaMigrate`, non-vacuous `Grothendieck.hs` `coExtractModel`, `CyberneticLoop` H1 re-check, `TermSketch` persistence) | **`QUEUED`** | Textbook Appendix A §A.2 |
| `G10` | Unblock Ingolstadt `frankenstein` Q03 wave (`TP-FRANK-Q03-007`–`010`: `polytropos` open ADT IR, `OrganIR`/MLIR lowering, Perceus) | **`NEXT`** | Unblocked by `G03` |
| `G11` | Discharge Open Seam Lemmas `S1`–`S5` in Agda `2.8.0` / Lean 4 (finite cores first); keep `n >= 3` strictly to scoped probes `H1`–`H3` | **`DEFERRED`** | Textbook Appendix A §A.3–A.4 |
| `G12` | Upstream GHC MR (`nadia.chambers/interactive-source-plugin-001`: `parsedStmtAction` / `parsedDeclsAction` for interactive `polytropos` in `ghci`) | **`QUEUED`** | Rebase on current GHC `master` & submit MR |

### C. Transport Modernisation & Stochastic Cybernetics (Track W & Track S)
| ID | Goal | Status | Tracking Artifact |
| :--- | :--- | :--- | :--- |
| `G13` | `kogaki-wire`: `AF_UNIX` `SOCK_SEQPACKET` + Thrift Compact (evaluating `wireform-*` + `polytropos` zero-boxing codec), QUIC (`quic`), thin `hsc2hs` Linux `libsctp` for `telix` cluster | **`QUEUED`** | `WIRE_TRANSPORT_AND_STOCHASTIC_CYBERNETICS.md` §2 |
| `G14` | `FinStoch` Bayesian bandit router (`Beta`/`Dirichlet` + `dunning-t-digest`) & 1-step optimal stopping in `utai` / `CyberneticLoop`, graduating to `libsmc` FFI regime-switching filters | **`QUEUED`** | `WIRE_TRANSPORT_AND_STOCHASTIC_CYBERNETICS.md` §3 |
| `G15` | Publish/normalise `smc` (multi-forge remotes + Haskell bindings) and `fourier-motzkin` (keep name, Hackage polish for `frankenstein` inequality entailment) | **`QUEUED`** | Supports `G10` and `G14` |

### D. Ecosystem Hygiene, Hackage Releases & Community (`tessera` / Multi-Forge)
| ID | Goal | Status | Tracking Artifact |
| :--- | :--- | :--- | :--- |
| `G16` | Resolve `tessera` Issue #1 (`Sergi-us`): add standalone root `README.md`, remove stale SourceHut refs, publish anonymous HTTPS mirror table, reply on GitHub | **`ACTIVE`** | `github.com/NadiaYvette/tessera/issues/1` |
| `G17` | Hackage Milestone R1 snapshot: `bwrap` `/user/nyc` co-installability check (`61` pkgs) + release train for `penelope-*` `0.1.1.0`, `smirk-*` `0.1.1.0`, `polytropos` façade, and `gargamelle` (once `proarrow-equipment` git dep is dropped) | **`ACTIVE`** | `nadiverse-release.go` + `nadiverse-inbox.go` |
| `G18` | Multi-forge automation with `gcli` (`github` + `framagit` + `disroot`) + `rad` + GitCode script for repo creation, releases, and daily issue digest | **`QUEUED`** | Replaces manual web click-through |