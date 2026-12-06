## Chapter 5: Coalgebras, Cybernetic Routing, and Geodesic Diameter

Chapters 1–4 assembled the static and single-step architecture of
`gargamelle` and `sarutahiko`:
- **Ch. 1:** Partial commands with restriction guards, coherent
  `TheoryState`, atomic multi-error batches, and honest `NonEmpty`
  obstructions.
- **Ch. 2:** A virtual equipment of $Q$-weighted, 3-story stratified
  $(M, N, K, R)$ spans with companions ($f_!$), conjoints ($f^*$),
  anti-Gettier `WitnessGrade` monotonicity, and extensional collapse $V$.
- **Ch. 3:** Grothendieck institutions grounded in categorical databases
  ($\mathcal{C}$-sets) and regular/coherent logic, unifying `I_Liquid`
  with `I_EmpiricalContract` via comorphisms.
- **Ch. 4:** Polynomial functors ($\mathbf{Poly}$), dependent lenses
  $(\phi_1, \phi^\#)$, and an overcomplete state-dependent tactic frame
  rendering compact position-scoped MCP manifests.

One final piece closes the loop from *one step* to a **running autonomous
system**: **coalgebras** (dynamical systems over $\mathbf{Poly}$),
**bisimulation**, **3-tier cybernetic routing**, and the **Omniscient-
Oracle Geodesic Diameter test** proving empirically that our repertoire
can solve real polyglot tasks within a small turn budget.

---

### 5.1 Algebras Build Values; Coalgebras Run Interactive Systems

In functional programming, an **algebra** for a functor $F$ is a map
$F(A) \to A$ that *folds* structure down into a value (e.g., evaluating
an AST). A **coalgebra** flips the arrow: $S \to F(S)$ *unfolds*
observable behavior from an internal hidden state $S$.

Inside $\mathbf{Poly}$, a state machine with internal state $S$ and
state-dependent interface $p(y) = \sum_{i \in p(1)} y^{p[i]}$ is simply
a **dependent lens** from the state monomial $S y^S$ to $p$:

$$S y^S \;\xrightarrow{\;(\mathrm{readout},\; \mathrm{update})\;}\; p$$

- **Forward on positions (`coReadout :: S -> p(1)`):** inspects hidden
  state $s \in S$ and emits the current observable `DriverPosition`
  (e.g., `PosH1Conflict`, `PosHeterogeneousH1`, `PosSynthesisBlocked`,
  `PosReady`).
- **Backward on directions (`coUpdate :: S -> p[readout(s)] -> S`):**
  takes any legal tactic $d \in p[\mathrm{readout}(s)]$ returned by the
  environment (a solver, `utai`, or a human) and steps internal state
  $s \mapsto s'$.

```text
  +---------------------------------------------------+
  |       Coalgebra (Cybernetic Controller S)         |
  |   TheoryState + Routing Budget + Trace History    |
  +---------------------------------------------------+
       |                                         ^
  coReadout  | DriverPosition i in p(1)                | TacticAction d
  (forward)  | + position-scoped MCP manifest          | in p[i] (backward)
       v                                         |
  +---------------------------------------------------+
  |  Environment Policy (Tier-0 / Tier-2 / Tier-1)    |
  +---------------------------------------------------+
```

This single lens captures an entire persistent `yamaarashi` daemon session:
the internal state $S$ is never exposed raw to the LLM; only the
structured `DriverPosition` and its admissible direction fiber $p[i]$
cross the wire.

---

### 5.2 Bisimulation: Observational Equivalence for Replay & Verification

When are two coalgebraic controller states $s_1, s_2 \in S$ (or two
different implementations of a backend) **indistinguishable**?
By **bisimulation**: a relation $R \subseteq S_1 \times S_2$ such that
whenever $(s_1, s_2) \in R$:
1. **Same observation:** $\mathrm{readout}_1(s_1) = \mathrm{readout}_2(s_2) = i$.
2. **Closed under every legal move:** for every admissible direction
   $d \in p[i]$, stepping both states yields related successors
   $(\mathrm{update}_1(s_1, d),\; \mathrm{update}_2(s_2, d)) \in R$.

In `sarutahiko`, bisimulation gives an executable invariant for
**deterministic trace replay** (and `hashigakari` SQLite event logs):
replaying a recorded `[TacticAction]` trace from `initCyberState` must
produce the **exact same sequence of `DriverPosition`s and `WitnessGrade`s**
as the original run—no hidden mutable drift, no silent nondeterminism.

---

### 5.3 Three-Tier Cybernetic Routing (Protecting Quota & Halting Fast)

Not every `DriverPosition` deserves an LLM call—and not every failure is
repairable by editing source code! A cybernetic controller classifies
every observable position into **four routing dispositions**:

| Routing Tier | Triggered By | Action Taken | Token Cost |
| :--- | :--- | :--- | :--- |
| **`RouteTier0Local`** | `PosReady`, `AutoRowRepairable` H1, fast `CSet` / pre-Z3 checks | Execute deterministic local resolution or synthesize immediately | **0 tokens** |
| **`RouteTier2Utai`** | `PosH1Conflict`, `PosHeterogeneousH1`, `PosSynthesisBlocked`, `PosCommandRejected` (within budget) | Emit compact position-scoped MCP manifest to `utai` free endpoints; auto-checkpoint before mutations | **0 paid quota** |
| **`RouteEnvBroken`** | Solver/toolchain pre-flight failure (e.g., `Cabal-7107 unknown package`, missing API key) | **Abort immediately** with structured environment diagnosis; never burn repair cycles asking an LLM to patch code for a broken build env | **0 tokens** |
| **`RouteTier1Escalate`** | Tier-2 turn budget exhausted, irreducible `ArchitecturalContradiction`, or repeated identical `DriverPosition` stall loop | Escalate full trace + `NonEmpty` obstructions + `WitnessGrade` to Tier-1 orchestrator / human | **Bounded** |

#### Stall Detection via Position Fingerprinting

A classic autonomous-agent failure mode is **oscillation**: proposing an
axiom, hitting a rejection, rolling back, and proposing the exact same
axiom for 16 turns. Because `DriverPosition` is a structured finite ADT,
the coalgebra state `CyberState` tracks a small **stall counter**: if the
same failure position recurs `maxStallRepeats` times (default `2`) without
shrinking the obstruction set, the router automatically promotes from
`RouteTier2Utai` to `RouteTier1Escalate` rather than thrashing.

---

### 5.4 The Omniscient-Oracle Geodesic Diameter Harness

How do we *prove*—without burning a single LLM token—that our Round-1
repertoire $\mathcal{R}$ (Chapters 1–4) is **expressively sufficient** and
compact enough for Tier-2 models to drive?

We define a deterministic **Omniscient Oracle** policy:
$$\pi_{\text{oracle}} : \text{DriverPosition} \to \text{Maybe TacticAction}$$
For a suite of realistic multi-language compiler benchmarks $\Delta$
(combining `I_Liquid` stalks, `PosH1Conflict`, `PosHeterogeneousH1`
missing C FFI symbols, `PosSynthesisBlocked` needing `TermSketch` + fuel,
and speculative rollback recovery), we run the coalgebra under
$\pi_{\text{oracle}}$ and record:
1. **Geodesic Diameter $L_{\mathcal{R}}(\Delta)$:** exact number of tactic
   turns to reach a verified `PosReady` / synthesized solution.
2. **Turn-Budget Margin:** assert $L_{\mathcal{R}}(\Delta) \le \text{budget}$
   (e.g., $\le 6$ turns, leaving huge headroom under `maxTurns = 16`).
3. **Replay Bisimulation:** assert replaying the recorded `[TacticAction]`
   trace from scratch yields identical `(DriverPosition, WitnessGrade)` at
   every step.
4. **Anti-Gettier Honesty:** assert any scenario crossing an
   `I_EmpiricalContract` edge finishes with `WitnessGrade == AdroitEmpirical`
   (never laundered to `SmtValidated` or `FormallyProved`).

If even an omniscient policy cannot solve a benchmark $\Delta$ in
$\le 6$ turns, the fault lies in our **tactic frame** (missing macro or
sensor), *not* in the Tier-2 LLM—turning agent prompt-engineering guesswork
into a crisp, repeatable engineering metric.

---

### 5.5 Round-1 Architecture Summary & Round-2 Horizon

All five chapters now snap together as one single stack:

```text
+--------------------------------------------------------------------+
| Ch. 5: CyberneticLoop Coalgebra (S y^S -> p) & 3-Tier Router       |
|   Tier-0 Local | Tier-2 Utai (MCP) | EnvBroken Abort | Tier-1 Esc  |
+--------------------------------------------------------------------+
             ^  Dependent Lens (phi_1, phi#)  v
+--------------------------------------------------------------------+
| Ch. 4: Poly Tactic Frame (DriverPosition, TacticAction, TermSketch)|
+--------------------------------------------------------------------+
             v  Restriction-Guarded Commands  v
+--------------------------------------------------------------------+
| Ch. 1: TheoryDriver (Coherent TheoryState, Seq Batch, Checkpoints) |
+------------------------------------+-------------------------------+
| Ch. 2: Virtual Equipment (Q-Spans, | Ch. 3: Grothendieck I#        |
| 3-Story (M,N,K,R), f_!, f*, V)     | (C-Sets, Coherent, Empirical) |
+------------------------------------+-------------------------------+
```

**Round-2 Roadmap (Next Arcs):**
1. **Pre-Z3 Fast Solvers:** Wire `fourier-motzkin` (exact rational Farkas
   certificates) and `pykinos` DBM/Octagon domains beneath `collapseToRel`
   ($V$) so 90% of arithmetic obligations discharge in microseconds before
   touching Z3.
2. **`penelope` + `pykinos` SoA Backing:** Swap `Map`-based `CSet` tables
   onto `pykinos` cache-aligned Structure-of-Arrays stores and connect
   `PolyContract` directly to `penelope`'s `BranchCont` runtime.
3. **Candidate Novel Theorems (Formalized in Agda/Lean4):** Decidable
   confluence for $r$-region DPOI hypergraph rewriting, $Q$-graded
   poly-refinement collapse $V$, and multi-exit modular-law pruning.

---

### 5.6 Everyday-Word Technical Glossary (Chapter 5 Additions)

| Term | Origin | Meaning in `sarutahiko` / `gargamelle` |
| :--- | :--- | :--- |
| **Coalgebra ($S y^S \to p$)** | Universal coalgebra / $\mathbf{Poly}$ | A stateful machine whose forward map exposes `DriverPosition` and whose backward map steps state on an admissible `TacticAction`. |
| **Bisimulation** | Concurrency / coalgebra | Behavioral equivalence: two states produce the same observations and stay equivalent after every legal move (basis for trace replay). |
| **3-Tier Cybernetic Routing** | Control theory / `yamaarashi` | Dispatching each `DriverPosition` to Tier-0 local, Tier-2 `utai`, immediate `EnvBroken` abort, or Tier-1 escalation. |
| **Stall Fingerprint** | Bounded search control | Detecting repeated identical failure positions so an agent escalates instead of thrashing through its turn budget. |
| **Omniscient-Oracle Harness** | Synthesis benchmarking | Zero-LLM deterministic oracle measuring true geodesic diameter $L_{\mathcal{R}}(\Delta)$ of the tactic frame. |

---

### 5.7 Self-Check Exercises (With Worked Solutions)

1. **Algebra vs. Coalgebra:** In `gargamelle`, why is `evalCoherent` an
   *algebraic* fold over a formula AST, whereas `CyberneticLoop` is a
   *coalgebra*?
   - *Solution:* `evalCoherent` consumes a finite syntax tree bottom-up
     to produce a result (`F(A) -> A`). `CyberneticLoop` holds an opaque
     evolving state `CyberState` and unfolds an interactive stream of
     `(DriverPosition, TacticAction)` steps (`S y^S -> p`).
2. **Why `RouteEnvBroken` must bypass Tier-2:** In a real run, Cabal
   returned `Cabal-7107: unknown package: polytropos`. What happens if a
   router treats that as `RouteTier2Utai` instead of `RouteEnvBroken`?
   - *Solution:* Tier-2 burns all repair cycles editing Haskell files to
     fix a missing workspace/environment dependency it cannot cure.
     Classifying solver/env failures as `RouteEnvBroken` halts in 0 LLM
     turns with a direct actionable diagnosis.
3. **Bisimulation Replay Check:** Suppose a recorded trace
   `[t1, t2, t3]` succeeds online, but replaying `[t1, t2, t3]` from
   `initCyberState` lands on a different `DriverPosition` at step 2. What
   does that violate?
   - *Solution:* It violates bisimulation / determinism—indicating hidden
     state outside `CyberState` (such as an unrecorded mutation, map
     nondeterminism, or untracked ambient side effect).
4. **Interpreting Geodesic Diameter:** If the Omniscient Oracle solves
   benchmark $\Delta$ in 3 turns (`L = 3`), while Tier-2 `utai` fails in
   16 turns, what does that isolate?
   - *Solution:* It proves the **tactic frame is sufficient** ($3 \ll 16$)
     and isolates the bottleneck cleanly to Tier-2 model selection, prompt
     formatting, or MCP schema clarity rather than missing kernel power.
