      # Gargamelle Theory & Architecture Monograph

      > **Audience:** Working compiler engineers, functional programmers, and
      > mathematicians encountering *cellular sheaves*, *restriction categories*, and
      > *Grothendieck institutions* in a practical program-synthesis engine. Every
      > concept is defined from first principles before connecting to Haskell code.

      ---

      ## Chapter 1: Restriction Categories, Cellular Sheaves, State Coherence, and Observational Adequacy

      ### 1.1 Why Total Functions and Groupoids Fail Software Engineering

      When programmers first encounter category theory, they usually meet **Set**
      (total functions) and **Groupoids** (categories where every morphism
      $f : A \to B$ has a total two-sided inverse $f^{-1} : B \to A$). Neither fits
      an interactive compiler or deductive synthesis driver cleanly:

      1. **Commands are partial, not total.** Applying a rewrite rule
         `ProposeDPORewriteLaw vid rule` or retracting an axiom only makes sense when
         `vid` exists and the rule's preconditions hold. Turning a partial command
         into a total function by making it a silent no-op (returning the unchanged
         state when `vid` is missing) conceals defects and breaks equational reasoning.
      2. **Edits are locally reversible, not globally invertible.** A groupoid demands
         that every edit be lossless. Yet deleting dead code, collapsing an e-class,
         or normalizing a type genuinely discards information. What an agent *actually*
         needs is **transactional recoverability**: the ability to undo a failed
         exploratory step (e.g., retracting an over-strong axiom or rolling back to a
         checkpoint) without pretending every refactor is a bijection.

      The clean categorical answer—introduced by Robin Cockett and Stephen Lack—is a
      **restriction category**.

      ---

      ### 1.2 Restriction Categories, Partial Inverses, and Guarded Computation

      A **restriction category** is a category $\mathbf{C}$ equipped with an operation
      assigning to every morphism $f : A \to B$ an endomorphism $\bar{f} : A \to A$
      called its **restriction idempotent**. Read $\bar{f}$ operationally as:
      *"check whether $f$'s precondition holds on the input in $A$; if so, return the
      input unchanged; if not, fail."*

      The restriction operator obeys four axioms (for all $f : A \to B$,
      $g : A \to C$, $h : B \to D$):

      1. **(R.1) Domain guard:** $f \circ \bar{f} = f$
         *(Checking $f$'s precondition before running $f$ does not change $f$.)*
      2. **(R.2) Commuting guards:** $\bar{f} \circ \bar{g} = \bar{g} \circ \bar{f}$
         *(Checking two preconditions on the same state yields the same valid domain
         regardless of order.)*
      3. **(R.3) Guard composition:** $\overline{g \circ \bar{f}} = \bar{g} \circ \bar{f}$
         *(The domain of "$g$ after checking $f$'s guard" is the intersection of their
         domains.)*
      4. **(R.4) Pullback of guards:** $\bar{h} \circ f = f \circ \overline{h \circ f}$
         *(Running $f$ and then checking $h$'s guard on the output is equivalent to
         checking upfront that $h \circ f$ will succeed, then running $f$.)*

      A morphism $f$ is **total** iff $\bar{f} = \mathrm{id}_A$.

      #### Partial Isomorphisms (Generalizing Groupoids)

      Inside a restriction category, a morphism $f : A \to B$ is a **partial
      isomorphism** if there exists a morphism $f^\circ : B \to A$ (its *partial
      inverse*) such that:

      $$f^\circ \circ f = \bar{f} \qquad \text{and} \qquad f \circ f^\circ = \overline{f^\circ}$$

      Compare this directly with a groupoid:
      - In a **groupoid**, $f^{-1} \circ f = \mathrm{id}_A$ everywhere (total, lossless).
      - In a **restriction category**, $f^\circ \circ f = \bar{f}$ means: *"wherever
        $f$ is defined and succeeds, $f^\circ$ undoes it exactly; wherever $f$ is
        outside its domain, the failure propagates cleanly rather than silently
        succeeding."*
      - An **inverse category** is a restriction category where *every* morphism is a
        partial isomorphism. Real `TheoryCommand`s live one step wider: a
        **restriction category with a distinguished inverse subcategory** (reversible
        pairs like `StrengthenStalkAxiom` / `RetractStalkAxiom` and checkpoint
        save/restore live in the inverse subcategory, while irreversible destructive
        commands still obey (R.1)–(R.4) and remain recoverable via checkpoints).

      #### Three Layers of Guarded Computation (Liquid Types, Hoare Triples, Restriction Categories)

      | Layer | Formalism | What Is Guarded | Example |
      | :--- | :--- | :--- | :--- |
      | **Object / Data Level** | Liquid / Refinement Types | Valid runtime **values** | $\{v : \mathrm{Int} \mid v > 0\}$ |
      | **Program / Execution Level** | Hoare Triples $\{P\}\,c\,\{Q\}$ | Valid program **execution states** | $\{x > 0\}\ \text{div}(y, x)\ \{\dots\}$ |
      | **Meta / Driver Level** | Restriction Categories ($\bar{f}$) | Valid **driver/compiler commands** | `RetractStalkAxiom vid axId` requires `vid` and `axId` to exist in `TheoryState` |

      #### Concrete Haskell Realization

```haskell
-- Single-command restriction step (checks all preconditions of a command):
type TheoryStep = TheoryState -> Either (NonEmpty CommandRejection) TheoryState

-- Restriction idempotent: checks domain preconditions without mutating state.
restrict :: TheoryStep -> TheoryStep
restrict f s = case f s of
  Left errs -> Left errs
  Right _   -> Right s
```

      For multi-command batches, accumulating rejections in a `Seq CommandRejection`
      while carrying the latest valid `TheoryState` (and rolling back atomically if
      any rejection occurred) preserves multi-error diagnostics instead of losing
      state on the first failure.

      ---

      ### 1.3 Cellular Sheaves on Graphs: Stalks, Sections, and Cohomology ($H^0, H^1, H^n$)

      `gargamelle` uses **cellular sheaves** (Curry; Ghrist), which live on an
      ordinary **discrete graph** (a 1-dimensional cell complex $G = (V, E)$) rather
      than point-set topological manifolds.

      Vertices $v \in V$ are **scale-invariant**: a vertex may represent a single
      function, a source module, or an entire package/subsystem. On the `I_Liquid`
      layer, cellular sheaves generalize Synquid into **compositional,
      cross-component synthesis**.

      #### The Four Components of a Cellular Sheaf $\mathcal{F}$ on $G = (V, E)$

      1. **Vertex stalk $\mathcal{F}(v)$:** The local specification/data record at
         vertex $v$ (signature, refinement axioms, candidate implementations).
      2. **Edge stalk $\mathcal{F}(e)$:** The shared **interface space** on wire
         $e = (u, v)$.
      3. **Sheaf restriction maps $\rho_{u \to e} : \mathcal{F}(u) \to \mathcal{F}(e)$
         and $\rho_{v \to e} : \mathcal{F}(v) \to \mathcal{F}(e)$:** Projections from
         each endpoint's internal state onto the shared edge interface.
      4. **Global section ($H^0$):** A choice $x = (x_v)_{v \in V}$ such that every
         edge agrees: $\forall e = (u, v) \in E,\ \rho_{u \to e}(x_u) = \rho_{v \to e}(x_v)$.

      #### Cohomology: Abelian $\ker/\mathrm{im}$ vs. Lattice Stalks

      - **Abelian / linear stalks (exact classical match):** When stalks are abelian
        groups (e.g., integer Perceus refcount conservation $\mathbb{Z}$), define
        $(d^0 x)_e = \rho_{v \to e}(x_v) - \rho_{u \to e}(x_u)$. On a 1D graph
        ($C^2 = 0$), $H^0 = \ker(d^0)$ (global sections) and
        $H^1 = C^1 / \mathrm{im}(d^0)$ (irreducible edge mismatches).
      - **Lattice / logical stalks (Tarski–Laplacian analogue):** `LiquidPred`
        forms a Heyting lattice without subtraction. Restriction maps are monotone
        Galois connections ($\rho_{v \to e} \dashv \rho^*_{e \to v}$), and global
        consistency is the greatest fixed point of the Tarski Laplacian; collapse
        to $\bot$ (`PFalse`) or irreducible cycle disagreement yields a lattice
        $H^1$ obstruction (`H1QualifierConflict`).
      - **Higher cohomology ($H^n$, $n \ge 2$):** On a 1D graph $H^n = 0$ for
        $n \ge 2$. Promoting to a 2D complex adds faces representing 3-way
        coherence laws, where $H^2$ detects pairwise-consistent diagrams whose
        faces fail to commute.

      ---

      ### 1.4 State Coherence: One Fibered Object, Never Two Unsynced Maps

      Storing `LiquidCellularSheaf` and `Map VertexId (EClassId, RBase, AbductiveEGraph)`
      as separate maps invites projection desynchronization (`DeclareVertexStalk`
      or `StrengthenStalkAxiom` updating only the sheaf while synthesis reads stale
      e-graphs). `TheoryState` enforces coherence by construction:
      1. **Domain bijection:** $\mathrm{dom}(\mathrm{sheafVertices}) = \mathrm{dom}(\mathrm{tsVertexGraphs})$.
      2. **Atomic axiom propagation:** Updating `tsVertexAxioms` updates both
         `svSig` and `egSig` atomically.
      3. **Checkpoint trail:** `SaveCheckpoint` / `RollbackToCheckpoint` provides
         transactional recovery.

      ---

      ### 1.5 Logic Foundations, Galois Collisions, and Observational Adequacy

      - **$\models$ vs. $\implies$:** $\implies$ is an object-level connective;
        $\models$ (`entails`) is a meta-level preorder ($P \models Q$ iff
        $P \land \neg Q$ is `unsat`).
      - **Non-vacuous forward entailment:** Testing
        $(P_{\text{in}} \land P_{\text{pre}}) \models P_{\text{pre}}$ is a tautology.
        Sound forward checking tests $P_{\text{in}} \models P_{\text{pre}}$ BEFORE
        conjoining, over the full multi-variable context.
      - **`LiquidModel` and Galois Collisions:** A `LiquidModel` is one concrete
        variable valuation. Two distinct models $(M_1, M_2)$ needing different
        outputs yet sharing identical truth values on all predicates in the current
        `QualifierBasis` form a Galois collision; `synthesizeSeparator` invents a
        new predicate separating them. Passing two empty models (`dummyCollision`)
        is unsolvable.
      - **Observational Adequacy:** Ban failure sentinels (`TVar "unresolvable_stalk_..."`)
        inside `SynthesizedGlobalProgram`, enforce lexical validity on `SymName`,
        and make empty failures unrepresentable via `NonEmpty` lists on
        `EscalateH1ToLLM`, `SynthesisBlocked`, and `CommandRejected`.

      ---

      ### 1.6 QOI Design Note: Fast Pre-Z3 Entailment Filtering (Future `pykinos` + `penelope` Sweep)

      Before invoking Z3, future `pykinos` fast paths can discharge common
      entailments in nanoseconds: (1) hash-consed conjunction flattening, (2) a
      per-vertex $k \times k$ qualifier implication bitmatrix, and (3) Difference-Bound
      Matrices (DBMs) / Miné Octagons ($O(n^3)$ on contiguous arrays, avoiding raw
      Fourier–Motzkin's doubly-exponential worst case).

      ---

      ### 1.7 Everyday-Word Technical Glossary

      | Term | Mathematical Origin | Meaning in `gargamelle` |
      | :--- | :--- | :--- |
      | **Stalk** ($\mathcal{F}(v)$) | Sheaf theory | Local specification/data record at vertex $v$ (or wire $e$). |
      | **Section / Global Section** ($H^0$) | Sheaf theory | Assignment at every vertex agreeing on every connecting edge. |
      | **Sheaf Restriction** ($\rho_{v \to e}$) | Sheaf theory | Projecting a component's internal state onto its edge interface. |
      | **Restriction Idempotent** ($\bar{f}$) | Restriction categories | Precondition guard checking whether a partial command is legal without mutating state. |
      | **Strengthening** | Logic / verification | Adding a constraint ($P \leadsto P \land Q$), narrowing valid states. |
      | **Retracting** | Belief revision / provers | Removing a previously asserted axiom ($P \land Q \leadsto P$). |
      | **Obstruction** ($H^1$ / `VertexObstruction`) | Algebraic topology | Concrete witness proving why local specs fail to glue or synthesize. |
      | **Galois Collision** | Concept analysis / Synquid | Two witness models needing different outputs yet indistinguishable under the current `QualifierBasis`. |

---

## Chapter 2: Polycategories, Double Categories, and Proarrow Equipments

Chapter 1 repaired a single-layer driver: partial commands obey restriction
axioms, vertex state stays coherent, and failures emit honest witnesses. Yet
one deeper architectural defect remains: in `TheoryDriver.hs`, **structural
edits** (`TheoryCommand`) and **behavioral specifications**
(`LiquidSymbolicStep`, e-graph rewrite laws, module interfaces) still live in
disconnected silos.

This chapter builds the two categorical engines that unify them—and connects
`gargamelle` directly to `penelope`:
1. **Polycategories** (and `penelope`'s $(m, n, k, r)$-ary extension) for
   multi-input, multi-output, multi-exit, scoped composition.
2. **Double Categories and Proarrow Equipments** for cleanly separating
   *vertical edits* from *horizontal contracts*, linked by *verification
   squares* (`OrganWitness`) and canonical transport (*companions* and
   *conjoints*).

---

### 2.1 From Categories to Multicategories to Polycategories

An ordinary category assumes every transformation has **one** input and **one**
output. Real systems—threads, page-table mappings (`PTE : page`), compilers,
and algebraic effects—rarely fit a $1 \to 1$ pipe without artificial tuple
packing. Category theory generalizes the arity of arrows in two decisive steps:

| Structure | Morphism Shape | Composition Rule ("Cut") | Systems Analogy |
| :--- | :--- | :--- | :--- |
| **Category** | $A \longrightarrow B$ ($1 \to 1$) | Chain output of $f$ into input of $g$ | Single-argument pure functions |
| **Multicategory (Operad)** | $A_1, \dots, A_m \longrightarrow B$ ($m \to 1$) | Plug output of $f$ into one of $g$'s $m$ input slots | Curried / multi-argument functions, syntax trees |
| **Polycategory** *(Szabo; Cockett & Seely)* | $A_1, \dots, A_m \longrightarrow B_1, \dots, B_n$ ($m \to n$) | Wire **exactly one** output of $f$ into **exactly one** input of $g$ | Sequent calculus, $M:N$ concurrency, multi-port dataflow |

#### The Essential Difference Between Multicategories and Polycategories

Why did Szabo (1975) and Cockett & Seely (1997) introduce **polycategories**
instead of just using multicategories with tuple outputs?

1. **No forced tensor product:** In a monoidal category you simulate $m \to n$
   by boxing inputs into $A_1 \otimes \dots \otimes A_m$ and outputs into
   $B_1 \otimes \dots \otimes B_n$. In a polycategory, the left-hand list
   $(A_1, \dots, A_m)$ represents **simultaneous inputs** (conjunction / $\otimes$)
   while the right-hand list $(B_1, \dots, B_n)$ represents **independent
   outputs or continuations** (classically disjunction / linear *par* $\bindnasrepma$),
   with **zero intermediate tuple allocation**.
2. **The Single-Wire Cut Rule (Why Polycategories Stay Acyclic):**
   Given $f : \Gamma_1 \to \Delta_1, X, \Delta_2$ and
   $g : \Gamma_2, X, \Gamma_3 \to \Delta_3$, polycategorical composition
   ("cut along $X$") produces:
   $$g \circ_X f \;:\; \Gamma_2, \Gamma_1, \Gamma_3 \;\longrightarrow\; \Delta_1, \Delta_3, \Delta_2$$
   Notice the critical restriction: **you may connect only ONE wire $X$ between
   $f$ and $g$ at a time.** If you allowed wiring *two* outputs of $f$ into
   *two* inputs of $g$ simultaneously, you could immediately tie feedback loops
   (cycles) and break **cut elimination** (deterministic evaluation and
   proof normalization). That single-wire rule is what separates a well-behaved
   polycategory from an arbitrary cyclic wiring diagram (a *PROP* or *traced
   monoidal category*).

#### Tandem Exposition: `penelope`'s $(m, n, k, r)$-ary Polycategorical Effects

`penelope` pushes the polycategorical core directly into practical functional
programming and compiler IRs by factoring an effectful computation's interface
into **four orthogonal port counts** $(m, n, k, r)$—all indexed in $O(1)$ over
`polytropos` `Rep` structures with zero intermediate ADT allocation:

$$\underbrace{A_1, \dots, A_m}_{\text{$m$ conjunctive inputs}} \;\xrightarrow{\;\;r \text{ scoped regions}\;\;}\; \underbrace{B_1, \dots, B_n}_{\text{$n$ conjunctive outputs}} \;\Big\vert{}\; \underbrace{E_1, \dots, E_k}_{\text{$k$ disjunctive exits}}$$

1. **$m$ conjunctive inputs:** Multiple values/resources enter simultaneously
   in flat slots—no currying overhead, no boxed tuple arguments.
2. **$n$ conjunctive outputs:** Multiple results exit simultaneously on the
   normal path (e.g., returning `(newState, result, metrics)` directly in
   registers/slots without allocating a 3-tuple).
3. **$k$ disjunctive exits:** Control can leave through *any one* of $k$
   distinct exit continuations (normal return, typed error, early loop break,
   yield). In `penelope`, handlers dispatch over these $k$ exits via a direct
   jump table of `BranchCont` continuations rather than nested `Either`
   pattern-match cascades.
   *(Logically: $n$ outputs are multiplicative conjunction $\otimes$, whereas $k$
   exits are additive/multiplicative disjunction $\oplus / \bindnasrepma$.)*
4. **$r$ higher-order scoped regions:** Operations that accept $r$ delimited
   subcomputations running inside a controlled lexical scope—such as loops,
   transactional sagas, `EHandle` effect handlers, or Perceus arena checkpoints.
   `penelope` elaborates higher-order regions in a single pass into a
   first-order hypergraph whose topology (regions and multi-exit branches) can
   be inspected statically before execution.

> **Ergonomic Bridge — How "State" Works in `penelope` (Without a State Monad):**
> In an ordinary monadic library (`mtl`, `effectful`), a stateful computation
> `a -> State s b` hides `s` inside a single-input/single-output wrapper
> `a -> (s -> (b, s))`. In `penelope`, you have two native, zero-overhead
> choices:
> 1. **Direct $(m, n)$ port threading (pure/local state):** Make the state an
>    explicit input port and output port—a $(2, 2, 1, 0)$-ary morphism
>    `(s, a) -> (s, b)`. Composing stateful steps is just polycategorical cut
>    along the `s` wire—zero closure allocation, zero monad transformers.
> 2. **Scoped region handler ($r = 1$, modular state):** Expose `get : () -> (s)`
>    and `put : (s) -> ()` as first-order effect operations, and run the
>    subcomputation inside a `runState` scoped region ($r = 1$) whose handler
>    threads the current `s` slot across `BranchCont` resumptions.

In `gargamelle`, multi-stalk contracts mirror this exact $(m, n, k, r)$ shape:
a cross-module contract can consume $m$ upstream stalk interfaces, guarantee
$n$ downstream stalk outputs, declare $k$ explicit failure/obstruction exits
(instead of burying errors in sentinel strings), and bracket $r$ nested proof
scopes.

---

### 2.2 Double Categories: Vertical Edits vs. Horizontal Contracts

Why did `TheoryDriver.hs` suffer from split-brain state? Because a compiler
constantly performs **two fundamentally different kinds of arrows** on the same
objects (signatures/stalks), and cramming both into a single 1-category loses
the distinction:

1. **Vertical arrows ($f : A \to A'$)** — *structural morphisms / edits*:
   renaming symbols, migrating a closed ADT to `polytropos` rows, splitting a
   module, strengthening or retracting an axiom. They live in our Chapter 1
   **restriction category** (guarded, locally undoable, not globally invertible).
2. **Horizontal proarrows ($P : A \nrightarrow B$)** — *behavioral contracts /
   relations*: a `LiquidSymbolicStep`, an Alive2 refinement relation, a DPO
   rewrite span, or an $(m, n)$-ary polycategorical contract relating input
   stalks $A$ to output stalks $B$. Horizontal arrows do *not* represent
   deterministic edits—they represent *specifications* that implementations must
   satisfy.

A **double category** $\mathbb{D}$ puts both arrow types in the same structure
and connects them with **2-cells (squares)**:

```text
          P  (old contract / spec)
     A  =========================>  B
     |                              |
   f |          alpha               | g    (vertical structural edits)
     |     (OrganWitness 2-cell)    |
     v                              v
     A' =========================>  B'
          Q  (new contract / spec)
```

Read this square $\alpha$ directly as a compiler engineering theorem:
> *"When the input signature is refactored vertically by $f : A \to A'$ and the
> output signature by $g : B \to B'$, the new horizontal contract
> $Q : A' \nrightarrow B'$ soundly refines/implements the old contract
> $P : A \nrightarrow B$, as certified by witness $\alpha$."*

In `gargamelle` and `frankenstein`, the 2-cell $\alpha$ is literally a typed
**`OrganWitness`** (graded `AdroitEmpirical`, `SmtValidated` via Z3, or
`FormallyProved` via Rocq/Iris)!

#### Two Ways to Glue Squares — and the Interchange Law

Because squares are 2-dimensional, you can paste them together in two
directions:

1. **Horizontal pasting ($\alpha \odot \beta$):** Glue module $A \nrightarrow B$
   to module $B \nrightarrow C$ along their shared boundary $B$, producing a
   verified pipeline $A \nrightarrow C$.
2. **Vertical pasting ($\alpha' \circ \alpha$):** Chain refactor step 1
   ($A \to A'$) with refactor step 2 ($A' \to A''$), composing the verification
   witnesses across multiple compiler passes or agent turns.

The **Interchange Law** requires that gluing a $2 \times 2$ grid of squares
horizontally first and then vertically yields the exact same composite square
as gluing vertically first and then horizontally:

$$(\alpha' \odot \beta') \circ (\alpha \odot \beta) \;=\; (\alpha' \circ \alpha) \odot (\beta' \circ \beta)$$

**Systems translation of the Interchange Law:**
*"Refactoring module 1 and module 2 separately and then linking them must
satisfy the exact same global contract as linking them first and refactoring
the combined program."*
When an engineering pipeline violates interchange—for example, because a
vertical edit silently drops an axiom from one module's e-graph—separate
compilation breaks.

---

### 2.3 Proarrow Equipments, Companions, and Conjoints

A plain double category lets you *state* squares, but it does not automatically
tell you how to **transport** a horizontal contract $P$ when an agent performs
a vertical edit $f : A \to A'$. That missing superpower is what turns a double
category into a **proarrow equipment** (also called a *framed bicategory*,
Shulman 2008).

#### Concrete Warm-Up: Graphs of Functions as Relations

Before looking at the general definition, think of sets, functions (vertical),
and binary relations (horizontal). Every ordinary function $f : A \to A'$ gives
rise to **two** canonical relations:

1. **The graph of $f$ (its *companion* $f_! : A \nrightarrow A'$):**
   $$a \sim_{f_!} a' \iff f(a) = a'$$
   *(Forward push: takes an element of $A$ and hands you its image under $f$.)*
2. **The converse graph of $f$ (its *conjoint* $f^* : A' \nrightarrow A$):**
   $$a' \sim_{f^*} a \iff f(a) = a'$$
   *(Backward pull: asks which elements of $A$ map to $a'$ under $f$.)*

Notice that $f$ does **not** have to be invertible! Even a non-invertible,
information-losing function like `f(x) = x mod 2` has *both* a companion
relation $f_!$ and a conjoint relation $f^*$!

#### Formal Definition of Companions and Conjoints in a Double Category

In a double category $\mathbb{D}$, a horizontal proarrow $f_! : A \nrightarrow A'$
is a **companion** of the vertical morphism $f : A \to A'$ if it comes equipped
with two canonical 2-cells (a *binding* $\eta$ and a *unbinding* $\varepsilon$):

```text
   A ===id_A===> A                 A ===f_!===> A'
   |             |                 |             |
 id|    eta      | f             f |    eps      | id
   v             v                 v             v
   A ===f_!===> A'                 A'===id_A'==> A'
```

satisfying the two **triangle identities**:
- Vertical paste of $\eta$ over $\varepsilon$ equals the identity 2-cell on $f$.
- Horizontal paste of $\eta$ beside $\varepsilon$ equals the identity 2-cell on $f_!$.

Dually, $f^* : A' \nrightarrow A$ is a **conjoint** of $f : A \to A'$ if it
satisfies the mirror-image squares going from $A'$ back to $A$.

A double category $\mathbb{D}$ is a **(proarrow) equipment** iff **every**
vertical morphism $f : A \to A'$ has both a companion $f_!$ and a conjoint
$f^*$.

#### The Payoff: Canonical Restriction / Transport (Killing Split-Brain State)

Suppose an agent has a horizontal contract $Q : A' \nrightarrow B'$ on the
target signatures, and performs vertical refactors $f : A \to A'$ and
$g : B \to B'$. Inside an equipment, we **canonically** construct the
**restricted (pulled-back) contract** $Q(f, g) : A \nrightarrow B$ by pasting
the companion on the left and the conjoint on the right:

$$Q(f, g) \;:=\; g^* \odot Q \odot f_! \;:\; A \;\xrightarrow{\;f_!\;}\; A' \;\xrightarrow{\;Q\;}\; B' \;\xrightarrow{\;g^*\;}\; B$$

And symmetrically, given an old contract $P : A \nrightarrow B$ and vertical
edits $f, g$, pushing forward computes the exact transported goal on $(A', B')$!

Look at what this buys `gargamelle`'s `TheoryDriver`:
1. **Transport is forced by the algebra:** You can no longer update a vertical
   vertex signature (`svSig`) while forgetting to transport its horizontal
   contract (`LiquidSymbolicStep`) or e-graph goal (`egSig`). Every vertical
   edit carries a companion/conjoint pair that defines how contracts move
   across it.
2. **Bidirectional narrowing becomes a theorem, not ad-hoc code:** In Chapter 1,
   `narrowProfunctorPipeline` manually ran a `forwardPass` and a `backwardPass`.
   In a proarrow equipment, forward push is literally composition with the
   companion $f_!$, and backward pull is composition with the conjoint $f^*$—and
   the triangle identities guarantee they never fall out of sync.
3. **Works on irreversible edits:** Because $f_!$ and $f^*$ exist for *any*
   vertical morphism (even lossy ones), we gain full bidirectional contract
   transport without demanding that refactors be invertible groupoid arrows.

---

### 2.4 Why We Build Our Own `Gargamelle.Category.Equipment` Kernel

Why roll our own lightweight categorical kernel instead of depending on
type-level Haskell libraries such as `proarrow` (or the unpublished
`proarrow-equipment`)?

| Engineering Requirement | Type-Level Library (`proarrow`) | Custom Explicit Kernel (`Gargamelle.Category.Equipment`) |
| :--- | :--- | :--- |
| **Objects & arrows** | GHC types and `Type -> Type -> Type` profunctors | First-class runtime ASTs, signatures, `LiquidPred`s, Z3 queries |
| **Serialization over MCP** | Cannot easily inspect or serialize arbitrary higher-kinded Haskell functions | Trivial JSON / Dhall / SQLite serialization for `yamaarashi-exec` & `utai` |
| **2-Cells (`OrganWitness`)** | Proof terms erased at runtime | Concrete, hash-verified certificates (`AdroitEmpirical`, `SmtValidated`, `FormallyProved`) |
| **Law verification** | Checked only via GHC type families (hard to debug errors) | Direct QuickCheck/Hedgehog suites testing Interchange, Restriction (R.1–R.4), and Companion/Conjoint triangles |
| **$(m, n, k, r)$ Polycategories** | Binary $1 \to 1$ profunctors only | Native multi-port contracts aligned 1-to-1 with `penelope` |

---

### 2.5 Everyday-Word Technical Glossary (Chapter 2 Additions)

| Term | Mathematical Origin | Meaning in `gargamelle` / `penelope` |
| :--- | :--- | :--- |
| **Polycategory** | Sequent calculus / Cockett & Seely | Morphisms with $m$ simultaneous inputs and $n$ independent outputs, composed by wiring **one** matching port at a time (preventing cycles). |
| **$(m, n, k, r)$-ary** | `penelope` effect calculus | $m$ input ports, $n$ output ports, $k$ disjunctive exit branches (`BranchCont`), $r$ higher-order scoped regions. |
| **Proarrow (Horizontal Arrow)** | Double categories / profunctors | A specification, contract, or rewrite relation $P : A \nrightarrow B$ (distinct from a vertical edit $f : A \to A'$). |
| **2-Cell (Square)** | Double categories | A verification witness (`OrganWitness`) certifying that a new horizontal contract $Q$ soundly refines an old contract $P$ under vertical edits $(f, g)$. |
| **Interchange Law** | Double categories / 2-categories | Horizontal-then-vertical pasting equals vertical-then-horizontal pasting (separate compilation commutes with refactoring). |
| **Companion ($f_!$)** | Proarrow equipments (Shulman) | The canonical *forward* horizontal contract induced by a vertical edit $f : A \to A'$ (generalizes the graph of a function). |
| **Conjoint ($f^*$)** | Proarrow equipments (Shulman) | The canonical *backward* horizontal contract induced by a vertical edit $f : A \to A'$ (generalizes the converse relation of a function—exists even when $f$ is not invertible!). |
| **Equipment Restriction** $Q(f, g)$ | Proarrow equipments | Pulling a contract $Q$ on $(A', B')$ back along vertical edits $(f, g)$ via $g^* \odot Q \odot f_!$. *(Notice this is a third use of the word "restriction", distinct from sheaf restriction $\rho_{v \to e}$ and restriction-category guards $\bar{f}$!)* |

---

### 2.6 Self-Check Exercises (With Worked Solutions)

1. **Polycategory single-wire cut:** Why does a polycategory forbid connecting
   *two* outputs of $f : A \to X, Y$ simultaneously to *two* inputs of
   $g : X, Y \to B$?
   - *Solution:* Allowing multi-wire cuts between the same pair of morphisms
     introduces cycles into the cut graph (e.g., wiring $f$ to $g$ and $g$ back
     to $f$ on another wire), which breaks cut elimination and allows
     non-terminating deadlocks without an explicit trace/fixpoint operator.
2. **Conjoint vs. inverse:** Suppose $f : \mathbb{Z} \to \mathbb{Z}$ is the
   non-invertible projection $f(x) = x \bmod 2$ (forgetting everything except
   parity). Does $f$ have a groupoid inverse $f^{-1}$? Does it have a conjoint
   relation $f^*$?
   - *Solution:* $f$ has **no** groupoid inverse because $f(0) = f(2) = 0$.
     It **does** have a conjoint relation $f^* : \{0, 1\} \nrightarrow \mathbb{Z}$
     relating $0$ to all even integers and $1$ to all odd integers. Pulling a
     postcondition back along $f^*$ simply pulls back the predicate on parity
     to the corresponding precondition on $\mathbb{Z}$!
3. **Reading a verification square:** In a double category square with top
   $P : A \nrightarrow B$, bottom $Q : A' \nrightarrow B'$, vertical edits
   $f : A \to A'$ and $g : B \to B'$, and 2-cell $\alpha$, what does
   **vertical composition** of two squares $\alpha_1$ (on $f_1, g_1$) and
   $\alpha_2$ (on $f_2, g_2$) mean in a multi-pass compiler?
   - *Solution:* It certifies that if pass 1 preserves the contract with witness
     $\alpha_1$ and pass 2 preserves the resulting contract with witness
     $\alpha_2$, then the composite pass $(f_2 \circ f_1, g_2 \circ g_1)$
     preserves the original contract $P$ with composite witness
     $\alpha_2 \circ \alpha_1$ (whose evidence grade is the meet/minimum of the
     two grades, e.g., $\min(\mathrm{SmtValidated}, \mathrm{FormallyProved}) = \mathrm{SmtValidated}$).
4. **Spotting the three "restrictions":** Match each notation to its meaning:
   (a) $\bar{f}$, (b) $\rho_{v \to e}$, (c) $Q(f, g) = g^* \odot Q \odot f_!$.
   - *Solution:* (a) Restriction-category precondition guard on a partial
     command; (b) cellular-sheaf projection of a vertex stalk onto an incident
     edge interface; (c) equipment pullback of a horizontal contract $Q$ along
     vertical edits $(f, g)$.

---

## Chapter 3: Grothendieck Institutions via Categorical Databases and Coherent Logic

Chapters 1 and 2 built a coherent, restriction-guarded `TheoryDriver` backed
by a virtual equipment of $Q$-weighted $(M, N, K, R)$ spans—yet everything
still assumed one single fixed logic (`I_Liquid`). Real compiler repositories
like `frankenstein` are inherently **polyglot**: Haskell core modules,
algebraic-effect IRs (`OrganIR` / `penelope`), C11 runtime memory code
(`runtime/kk_runtime.c`), `.cabal` dependency manifests, Shake build rules,
and Go verification scripts all interact across module boundaries.

Trying to cram a `.cabal` file or a C11 symbol table into `LiquidPred` is a
category error. Conversely, leaving build manifests and C shims "outside the
logic" creates blind spots where local formal proofs pass while the final
binary fails to link.

This chapter resolves both halves of that tension using three interlocking
constructions:
1. **Categorical Databases ($C$-sets):** representing structured repository
   data—including labelled hypergraphs—as functors $\mathcal{C} \to \mathbf{Set}$
   backed by flat integer-indexed tables (mirroring `pykinos` SoA layouts).
2. **Regular and Coherent Logic:** the exact logical fragments matching our
   Chapter 2 Story-1 conjunctive bundles ($\wedge, \exists, =$) and Story-2
   disjunctive exits ($\bot, \vee$).
3. **Goguen–Burstall Institutions, Comorphisms, and the Grothendieck
   Construction $\mathcal{I}^\sharp$:** flattening multiple languages and
   logics—from `I_Liquid` to `I_EmpiricalContract`—into **one** heterogeneous
   cellular sheaf.

---

### 3.1 Categorical Databases ($C$-Sets) and Labelled Hypergraphs

#### Schemas as Small Categories, Instances as Functors

In Spivak's *categorical database* framework, a **database schema** is simply
a small category $\mathcal{C}$:
- **Objects** of $\mathcal{C}$ are **table names** (entity types).
- **Arrows** $f : A \to B$ in $\mathcal{C}$ are **foreign-key columns**
  pointing from table $A$ to table $B$.
- **Path equations** $g \circ f = h$ are **data-integrity constraints**.

A **database instance** (a **$\mathcal{C}$-set**) is a functor
$I : \mathcal{C} \to \mathbf{Set}$:
- For each table $A \in \mathrm{Ob}(\mathcal{C})$, $I(A)$ is a finite set of
  **row IDs** (e.g., `0, 1, 2, ...` in a dense `pykinos` array).
- For each foreign-key arrow $f : A \to B$, $I(f) : I(A) \to I(B)$ is a
  function mapping each row of table $A$ to its referenced row in table $B$.

*Concrete 2-table example (a C runtime symbol schema):*

```text
   Schema C_Sym:
[Symbol] --defined_in--> [Unit]
   |
   +--linkage--> [Linkage]    (e.g. Global | Static)
```

An instance $I : \mathcal{C}_{\text{Sym}} \to \mathbf{Set}$ is literally a
pair of flat tables:
- `Unit`: `{ 0: "kk_runtime.c", 1: "shim_ghc_prim.c" }`
- `Symbol`: `{ 0: ("kk_str_concat", defined_in=0, linkage=Global), 1: ("append_impl", defined_in=1, linkage=Static) }`

#### Labelled Hypergraphs Are Just 3-Table $C$-Sets

Chapter 2 noted that Zanasi's free hypergraph categories (`FTerm`) represent
string diagrams as cospans of labelled directed hypergraphs. As a categorical
database, a multi-sorted labelled hypergraph is simply a $\mathcal{C}$-set
over the tiny schema $\mathcal{C}_{\text{Hyp}}$:

```text
     [InPort] --edge--> [HyperEdge] <--edge-- [OutPort]
  |                    |                    |
 node                 op                   node
  v                    v                    v
[Node]               [Op]                 [Node]
  |
color
  v
     [Color]
```

Every hypergraph homomorphism is just a **natural transformation** between
$\mathcal{C}_{\text{Hyp}}$-sets—and because every table is a flat array of
row IDs with integer foreign-key columns, a $\mathcal{C}$-set maps 1-to-1
onto a **`pykinos` Structure-of-Arrays (SoA)** store with zero pointer chasing.

#### Data Migration: The Adjoint Triple $\Sigma_F \dashv \Delta_F \dashv \Pi_F$

Suppose we have a **schema mapping** (a functor) $F : \mathcal{C} \to \mathcal{D}$
translating every table and foreign key of schema $\mathcal{C}$ into schema
$\mathcal{D}$. Every such functor induces **three** canonical data-migration
functors between instances $\mathbf{Set}^{\mathcal{C}}$ and $\mathbf{Set}^{\mathcal{D}}$:

1. **Pullback / Projection $\Delta_F : \mathbf{Set}^{\mathcal{D}} \to \mathbf{Set}^{\mathcal{C}}$:**
   Defined simply by precomposition: $(\Delta_F J)(A) = J(F(A))$. Given a
   large $\mathcal{D}$-database $J$, $\Delta_F(J)$ **forgets** extra tables
   and columns and extracts the smaller $\mathcal{C}$-view inside it.
   *(Notice the direction: $F$ goes $\mathcal{C} \to \mathcal{D}$, while
   $\Delta_F$ pulls models **back** $\mathbf{Set}^{\mathcal{D}} \to \mathbf{Set}^{\mathcal{C}}$!)*
2. **Left Pushforward $\Sigma_F : \mathbf{Set}^{\mathcal{C}} \to \mathbf{Set}^{\mathcal{D}}$
   (Left adjoint, $\Sigma_F \dashv \Delta_F$):**
   Pushes rows forward by taking unions/colimits (in database terms, the
   **chase** / existential migration: copying rows into $\mathcal{D}$ and
   generating fresh Skolem IDs for any new target columns not specified by $\mathcal{C}$).
3. **Right Pushforward $\Pi_F : \mathbf{Set}^{\mathcal{C}} \to \mathbf{Set}^{\mathcal{D}}$
   (Right adjoint, $\Delta_F \dashv \Pi_F$):**
   Pushes rows forward by taking joins/limits (universal combinations of
   matching rows—exact database inner joins!).

Notice how $\Sigma_F \dashv \Delta_F \dashv \Pi_F$ echoes Chapter 2's
companion/conjoint transport and Cnossen–Lenz–Linskens's 6-functor formalism:
pullback $\Delta_F$ is contravariant reindexing, while $\Sigma_F$ and $\Pi_F$
are its existential and universal pushforwards.

---

### 3.2 Regular and Coherent Logic

What language should we use to state constraints ("sentences") over a
$\mathcal{C}$-set database? Full first-order logic with arbitrary negation
and universal quantification is neither preserved by schema migrations nor
necessary for most compiler contracts. Two clean fragments sit right at the
sweet spot—and match Chapter 2's 3-story stratification directly:

| Logical Fragment | Allowed Connectives | Sequent Shape | Matches in `gargamelle` / `penelope` |
| :--- | :--- | :--- | :--- |
| **Regular Logic** | $\top,\ \wedge,\ \exists,\ =$ | $\varphi(\vec{x}) \vdash_{\vec{x}} \exists \vec{y}.\ \psi(\vec{x}, \vec{y})$ | Story 1 ($M$ inputs $\to$ $N$ outputs), database Select-Project-Join queries, uniqueness & foreign-key laws |
| **Coherent Logic** | Regular + $\bot,\ \vee$ | $\varphi(\vec{x}) \vdash_{\vec{x}} \bigvee_{\ell=1}^{K} \exists \vec{y}_\ell.\ \psi_\ell(\vec{x}, \vec{y}_\ell)$ | Story 2 ($K$ disjunctive exit doors / `BranchCont`), case splits, explicit `NonEmpty` error exits |

#### Concrete Compiler Contracts in Regular & Coherent Logic

1. **Duplicate global C symbol check (Regular + $\bot$, i.e. coherent):**
   $$\mathrm{Sym}(s_1) \wedge \mathrm{Sym}(s_2) \wedge \mathrm{name}(s_1) = \mathrm{name}(s_2) \wedge \mathrm{isGlobal}(s_1) \wedge \mathrm{isGlobal}(s_2) \;\vdash\; s_1 = s_2$$
   *(If two rows in the C symbol table share a name and are both non-static
   globals, they must be the exact same symbol row—otherwise emit a concrete
   `CoherentCounterexample` naming `(s1, s2)`!)*
2. **FFI resolution with explicit fallback exit (Coherent, $K = 2$):**
   $$\mathrm{FFIImport}(i) \;\vdash_i\; (\exists s.\ \mathrm{CExport}(s) \wedge \mathrm{symName}(i) = \mathrm{symName}(s)) \;\vee\; \mathrm{ShimProvided}(i)$$
   *(Every Haskell FFI import must either resolve to an exported C runtime
   symbol OR be satisfied by a self-host shim.)*

Crucially, evaluating a coherent sequent against a finite $\mathcal{C}$-set
is **decidable and constructive**: if the sequent fails, evaluation returns
the **exact witness assignment** $\vec{x}$ that satisfied the premise $\varphi$
while failing every disjunct $\psi_\ell$—giving observational adequacy (Ch. 1)
automatically.

---

### 3.3 Goguen–Burstall Institutions (Seen Through $C$-Sets)

You already know **universal algebra**: a signature $\Sigma$ declares sorts
and operation names, equations state laws, and algebras interpret them.
Goguen and Burstall abstracted universal algebra into **institutions** so
that *any* logical system—Liquid types, separation logic, equational e-graphs,
or coherent database constraints—obeys one uniform interface.

An **institution** $\mathcal{I} = (\mathbf{Sign}, \mathbf{Sen}, \mathbf{Mod}, \models)$
consists of four pieces:
1. **$\mathbf{Sign}$ (category of signatures):** e.g., database schemas
   $\mathcal{C}$ and schema mappings $F : \mathcal{C} \to \mathcal{D}$.
2. **$\mathbf{Sen} : \mathbf{Sign} \to \mathbf{Set}$ (covariant sentence
   functor):** assigns each signature $\Sigma$ its set of sentences
   (e.g., coherent sequents over $\Sigma$), and each morphism
   $\sigma : \Sigma \to \Sigma'$ a forward translation
   $\mathbf{Sen}(\sigma) : \mathbf{Sen}(\Sigma) \to \mathbf{Sen}(\Sigma')$.
3. **$\mathbf{Mod} : \mathbf{Sign}^{\mathrm{op}} \to \mathbf{Cat}$
   (contravariant model functor):** assigns each signature $\Sigma$ its
   category of models (e.g., $\mathbf{Set}^\Sigma$), and each morphism
   $\sigma : \Sigma \to \Sigma'$ a backward **reduct** functor
   $\mathbf{Mod}(\sigma) : \mathbf{Mod}(\Sigma') \to \mathbf{Mod}(\Sigma)$
   (literally our pullback migration $\Delta_\sigma$!).
4. **$\models_\Sigma \subseteq |\mathbf{Mod}(\Sigma)| \times \mathbf{Sen}(\Sigma)$
   (satisfaction relation):** tells whether model $M$ satisfies sentence $\varphi$.

#### The Satisfaction Condition ("Truth Is Invariant Under Change of Notation")

For every signature morphism $\sigma : \Sigma \to \Sigma'$, every target
model $M' \in \mathbf{Mod}(\Sigma')$, and every source sentence
$\varphi \in \mathbf{Sen}(\Sigma)$:

$$M' \models_{\Sigma'} \mathbf{Sen}(\sigma)(\varphi) \quad\Longleftrightarrow\quad \mathbf{Mod}(\sigma)(M') \models_\Sigma \varphi$$

Read this concretely on a $C$-set database:
- **Left side:** Translate the query $\varphi$ forward into the bigger schema
  $\Sigma'$ (renaming tables/columns via $\sigma$) and run it on the full
  repository database $M'$.
- **Right side:** Project the full repository database $M'$ backward onto
  the smaller schema $\Sigma$ via $\Delta_\sigma(M')$ and run the original
  query $\varphi$ there.
- **Satisfaction Condition:** Both sides give the **exact same answer** (and
  matching counterexamples)! That is why local verification inside a small
  module remains valid when embedded into a larger workspace.

---

### 3.4 Institution Comorphisms and the Grothendieck Institution $\mathcal{I}^\sharp$

A signature morphism $\sigma : \Sigma \to \Sigma'$ stays *inside one
institution*. How do we connect **two different languages / logics**—for
example, a Haskell module in `I_Liquid` calling into `runtime/kk_runtime.c`
in `I_EmpiricalContract`?

#### Institution Comorphisms

An **institution comorphism** $\rho = (\Phi, \alpha, \beta) : \mathcal{I} \to \mathcal{I}'$
bridges a source institution $\mathcal{I}$ to a target institution $\mathcal{I}'$:
- **$\Phi : \mathbf{Sign} \to \mathbf{Sign}'$** translates source signatures
  forward into target signatures (e.g., projecting a Haskell module's FFI
  signatures into a C symbol-table schema).
- **$\alpha_\Sigma : \mathbf{Sen}(\Sigma) \to \mathbf{Sen}'(\Phi(\Sigma))$**
  translates source obligations forward into target sentences.
- **$\beta_\Sigma : \mathbf{Mod}'(\Phi(\Sigma)) \to \mathbf{Mod}(\Sigma)$**
  extracts a source-level view from a target model (coming **back**!).

obeying the **Comorphism Satisfaction Condition**:
$$M' \models'_{\Phi(\Sigma)} \alpha_\Sigma(\varphi) \quad\Longleftrightarrow\quad \beta_\Sigma(M') \models_\Sigma \varphi$$

*(Terminology note: an institution **comorphism** pushes signatures and
sentences forward $\mathcal{I} \to \mathcal{I}'$ and pulls models back; an
institution **morphism** goes the opposite way on sentences. Comorphisms are
the standard workhorse—as in Hets and Diaconescu—for encoding specialized
logics into target checkers and building Grothendieck institutions.)*

#### The Grothendieck Construction $\mathcal{I}^\sharp$

Given an indexed diagram of institutions $\mathcal{I}_i$ ($i \in \mathbf{Ind}$)
connected by comorphisms $\rho : \mathcal{I}_i \to \mathcal{I}_j$, the
**Grothendieck institution $\mathcal{I}^\sharp$** flattens the entire
polyglot diagram into **one single institution**:
- **Signatures of $\mathcal{I}^\sharp$:** pairs $(i, \Sigma)$ picking *which*
  institution $i$ and *which* signature $\Sigma \in \mathbf{Sign}_i$.
- **Morphisms of $\mathcal{I}^\sharp$:** pairs
  $(\rho, \sigma) : (i, \Sigma) \to (j, \Sigma')$ combining a comorphism
  $\rho : \mathcal{I}_i \to \mathcal{I}_j$ with a target signature morphism
  $\sigma : \Phi_\rho(\Sigma) \to \Sigma'$.
- **Sentences, Models, and $\models$:** evaluated at index $i$ and
  transported across $(\rho, \sigma)$ using $\alpha_\rho / \mathbf{Sen}_j(\sigma)$
  and $\beta_\rho / \mathbf{Mod}_j(\sigma)$.

---

### 3.5 Unifying Formal and "Non-Formal" Files: The 5-Institution Spectrum

Inside $\mathcal{I}^\sharp$, "formal" vs. "non-formal" disappears—replaced
by a single spectrum of institutions graded by Chapter 2's `WitnessGrade`:

| Institution Index | Covers | Native Models & Sentences | Typical `WitnessGrade` |
| :--- | :--- | :--- | :--- |
| **`I_Liquid`** | Pure Haskell / Koka cores | `LiquidModel`, `LiquidPred`, Z3 `QF_AUFLIA` | `SmtValidated` |
| **`I_Effects`** | `OrganIR`, `penelope` stacks | `polytropos` rows, handler restoration laws | `SmtValidated` |
| **`I_Ownership`** | Perceus RC, C11 runtime, Rust MIR | Separation / fractional ownership invariants | `SmtValidated` / `FormallyProved` |
| **`I_Equational`** | `Opt.EGraph`, MLIR lowering | Guarded DPOI / Alive2 refinement rules | `SmtValidated` |
| **`I_EmpiricalContract`** | `.cabal`, C shims, Shake rules, Go verifiers | **$C$-set symbol/dep databases + Coherent Logic** | `AdroitEmpirical` |

#### Worked Cross-Language $H^1$ Obstruction in `frankenstein`

Place two vertices in a **Grothendieck cellular sheaf** over $\mathcal{I}^\sharp$:
- Vertex $u$ (`MlirEmit.hs`) lives in **`I_Liquid`**, declaring an FFI call
  `kk_str_concat` (arity 2).
- Vertex $v$ (`runtime/kk_runtime.c`) lives in **`I_EmpiricalContract`**,
  represented as a $C$-set of exported C symbols and arities.
- Edge $e : u \to v$ carries `liquidToEmpiricalComorphism` projecting $u$'s
  FFI requirements onto $v$'s `CExport` table.

If `kk_str_concat` is missing from `runtime/kk_runtime.c` (or exported twice
with conflicting linkage across two C files), evaluating the translated
coherent sequent fails with a concrete `CoherentCounterexample`—surfacing as
a genuine **`HeterogeneousH1` obstruction** on edge $e$ with witness grade
`AdroitEmpirical`. The exact same sheaf driver now governs both Z3 liquid
refinements and C/Cabal link invariants!

---

### 3.6 Everyday-Word Technical Glossary (Chapter 3 Additions)

| Term | Mathematical Origin | Meaning in `gargamelle` |
| :--- | :--- | :--- |
| **$\mathcal{C}$-Set (Categorical Database)** | Spivak / AlgebraicJulia | A functor $\mathcal{C} \to \mathbf{Set}$: flat integer-indexed tables with foreign-key columns (maps 1-to-1 to `pykinos` SoA). |
| **Pullback Migration ($\Delta_F$)** | Kan extensions / databases | Projecting a target database back along $F : \mathcal{C} \to \mathcal{D}$ via precomposition; acts as the institution **reduct** $\mathbf{Mod}(F)$. |
| **Pushforward Migrations ($\Sigma_F, \Pi_F$)** | Left/Right Kan extensions | Existential union/chase ($\Sigma_F \dashv \Delta_F$) and universal inner join ($\Delta_F \dashv \Pi_F$). |
| **Regular / Coherent Logic** | Categorical logic | Regular = $\top, \wedge, \exists, =$ (conjunctive queries); Coherent adds $\bot, \vee$ (disjunctive exits / case splits). |
| **Institution** | Goguen & Burstall | Abstract logic $(\mathbf{Sign}, \mathbf{Sen}, \mathbf{Mod}, \models)$ satisfying invariance of truth under signature change. |
| **Reduct ($\mathbf{Mod}(\sigma)$)** | Model theory / institutions | Forgetting extra symbols/tables from a larger model $M'$ to view it as a model of a smaller signature $\Sigma$. |
| **Comorphism ($\Phi, \alpha, \beta$)** | Institution theory (Hets) | A bridge between two *different* logics translating signatures & sentences forward and pulling models backward. |
| **Grothendieck Institution ($\mathcal{I}^\sharp$)** | Diaconescu / Mossakowski | Flattening a diagram of institutions and comorphisms into a single heterogeneous institution. |

---

### 3.7 Self-Check Exercises (With Worked Solutions)

1. **Why $\mathbf{Mod}$ is contravariant:** Suppose $\sigma : \Sigma_{\text{Small}} \hookrightarrow \Sigma_{\text{Big}}$
   adds a new table `BuildFlag` to a database schema. Why does $\mathbf{Mod}(\sigma)$
   go *backward* from $\mathbf{Mod}(\Sigma_{\text{Big}})$ to $\mathbf{Mod}(\Sigma_{\text{Small}})$?
   - *Solution:* Given a full database populating all tables of $\Sigma_{\text{Big}}$,
     you can always **forget** the `BuildFlag` table to get a valid
     $\Sigma_{\text{Small}}$-database ($\Delta_\sigma$). Going the other way
     would require inventing rows for `BuildFlag` out of thin air.
2. **Checking the Satisfaction Condition:** Let $\varphi$ be the coherent
   sequent "no duplicate global symbol names" in $\Sigma_{\text{Small}}$.
   If we embed $\Sigma_{\text{Small}}$ into $\Sigma_{\text{Big}}$ (which also
   tracks `.cabal` flags), what does the Satisfaction Condition guarantee?
   - *Solution:* Checking translated $\mathbf{Sen}(\sigma)(\varphi)$ on the
     full repo database $M'$ yields `True` (or the same colliding symbol
     pair) iff checking $\varphi$ on the projected C-symbol tables
     $\Delta_\sigma(M')$ yields `True`. Adding unrelated tables can never
     falsely hide or fabricate a duplicate-symbol violation.
3. **Regular vs. Coherent:** Why is the duplicate-symbol check expressible
   in regular logic (with equality), whereas "every FFI import is satisfied
   by `kk_runtime.c` OR `shim_ghc_prim.c`" needs coherent logic?
   - *Solution:* Uniqueness ($s_1 = s_2$) uses only $\wedge$ and $=$. Choosing
     between two alternative providers uses $\vee$ (a $K = 2$ disjunctive
     exit), which leaves regular logic and enters coherent logic.
4. **Comorphism direction:** In `liquidToEmpiricalComorphism : I_Liquid -> I_EmpiricalContract`,
   which direction does an FFI symbol requirement travel, and which direction
   does the C symbol-table model travel?
   - *Solution:* Signatures ($\Phi$) and FFI obligations ($\alpha$) travel
     **forward** from `I_Liquid` to `I_EmpiricalContract`; the extracted
     empirical symbol view ($\beta$) comes **backward** from
     `I_EmpiricalContract` to `I_Liquid` to validate the Haskell vertex.

---

## Chapter 4: Polynomial Functors ($\mathbf{Poly}$), Dependent Lenses, and Overcomplete Tactic Frames

Chapters 1–3 assembled a complete, multi-language formal kernel: partial
commands with restriction guards (Ch. 1), a virtual equipment of $Q$-weighted
$(M, N, K, R)$ spans (Ch. 2), and Grothendieck institutions backed by
$C$-set databases and coherent logic (Ch. 3).

Now we face the **agent-interface problem** that motivated this entire arc:
- Expose too *narrow* a repertoire (the original 5 monotone commands of
  `TheoryDriver.hs`), and a Tier-2 model gets trapped inside a small
  algebraic subspace or needs 40 micro-steps to express a routine refactor
  (exceeding `maxTurns = 16`).
- Expose a *giant flat* MCP tool list with 50 always-on tools, and prompt
  bloat + ambiguous schemas cause Turn-1 timeouts and tool-selection thrashing.

Category theory's exact cure—developed by David Spivak, Nelson Niu, and
David Jaz Myers at the Topos Institute—is the category **$\mathbf{Poly}$**
of **polynomial functors and dependent lenses**, paired with the design
discipline of **overcomplete tactic frames**.

---

### 4.1 From Haskell ADTs to Interactive Interfaces: Positions and Directions

Every Haskell programmer already knows polynomial functors under a
different name: **algebraic data types (ADTs)**. Consider a simple tree
type parameterized by a hole type `y`:

```haskell
data TreeF y
  = Leaf Int          -- Int choices, 0 recursive slots  -> Int * y^0
  | Unary Bool y      -- Bool choices, 1 recursive slot -> Bool * y^1
  | Branch y y        -- 1 choice, 2 recursive slots    -> 1 * y^2
```

Written algebraically as a functor $p : \mathbf{Set} \to \mathbf{Set}$,
this is literally a sum of powers of $y$:
$$p(y) \;=\; \sum_{i \in p(1)} y^{p[i]}$$
- **$p(1)$ is the set of *positions*** (all constructor tags together with
  their non-recursive payload data—what you get when you plug the 1-element
  set `()` into `y`).
- **For each position $i \in p(1)$, $p[i]$ is the set of *directions* at $i$**
  (the exact set of slots/fields available inside constructor $i$: `0` slots
  at `Leaf`, `1` slot at `Unary`, `2` slots at `Branch`).

#### The Dynamic Shift (Spivak & Niu): Polynomials as State-Dependent Protocols

Now reinterpret that exact same formula as an **interactive interface**
between a formal engine (`TheoryDriver`) and an external agent (`utai` or
a human):
- **Positions $p(1)$ = Observable Situations (Outputs / Screens):**
  The distinct, witness-carrying states the driver can show to the agent
  right now (e.g., `PosReady`, `PosH1Conflict`, `PosHeterogeneousH1`,
  `PosSynthesisBlocked`, `PosCommandRejected`).
- **Directions $p[i]$ = Legal Moves in Situation $i$ (Inputs / Buttons):**
  The exact menu of commands that *make sense* when the driver is showing
  position $i$.

Compare two extremes in $\mathbf{Poly}$:

| Interface Shape | Formula in $\mathbf{Poly}$ | Engineering Meaning |
| :--- | :--- | :--- |
| **Flat static MCP tool list** (Monomial) | $O \cdot y^I$ | Every one of the $I$ tools is advertised in every state $O$, even when nonsensical |
| **State-dependent MCP protocol** (General polynomial) | $\sum_{i \in O} y^{I_i}$ | Each observable obstruction $i$ advertises *only* the tailored legal directions $I_i$ |
| **Closed state machine** (Internal state $S$) | $S \cdot y^S$ | Position = current state $s \in S$; Direction = next state $s' \in S$ |

Look at what happens in `gargamelle` when `TheoryDriver` uses a genuine
polynomial interface instead of a monomial:
- At `PosHeterogeneousH1` (missing C symbol in `runtime/kk_runtime.c`),
  $p[i]$ exposes `inspect_cset`, `repair_empirical_symbol`,
  `assert_empirical_sentence`, and `backtrack`—while hiding irrelevant
  `Liquid` quantifier commands.
- At `PosSynthesisBlocked` (set-cover extraction stalled on vertex `v`),
  $p[i]$ exposes `propose_term_sketch`, `add_qualifier`,
  `inject_boundary_witness`, `increase_fuel`, and `retract_axiom`.

This shrinks Turn-1 prompt size *and* eliminates impossible tool calls
structurally.

---

### 4.2 Dependent Lenses: Morphisms in $\mathbf{Poly}$

How do we connect a tiny, trusted internal kernel interface $p$ to a rich,
agent-friendly MCP interface $q$? By a **morphism in $\mathbf{Poly}$**,
called a **dependent lens** $\phi = (\phi_1, \phi^\#) : p \to q$:

1. **Forward map on positions ($\phi_1 : p(1) \to q(1)$):**
   Takes an internal kernel position $i \in p(1)$ and projects/formats it
   into an external observation $\phi_1(i) \in q(1)$ shown to the agent.
2. **Backward map on directions ($\phi^\#_i : q[\phi_1(i)] \to p[i]$):**
   Given the internal position $i$ and *any* legal external move
   $d \in q[\phi_1(i)]$ chosen by the agent in response to $\phi_1(i)$,
   compiles $d$ **backward** into a legal internal kernel move
   $\phi^\#_i(d) \in p[i]$.

```text
 Internal Kernel p                        External MCP Tactic Frame q
   +-----------------------+                +---------------------------------+
   |  Position i in p(1)   | --- phi_1 ---> |  Observation phi_1(i) in q(1)   |
   |  (full TheoryState)   |    (forward)   |  (DriverPosition + witnesses)   |
   +-----------------------+                +---------------------------------+
         ^                                             |
         |                                             | Agent picks
    phi#_i(d)  |  (backward: compile tactic                  | d in q[phi_1(i)]
   in p[i]     |   into kernel commands)                     v
   +-----------------------+                +---------------------------------+
   |  Kernel step(s)       | <-- phi#_i --- |  Chosen TacticAction d          |
   +-----------------------+                +---------------------------------+
```

#### Ordinary Haskell Lenses Are Just Monomials in $\mathbf{Poly}$

If you have ever used `lens` in Haskell, a concrete lens
`(get :: S -> A, set :: S -> B -> T)` is simply a morphism in $\mathbf{Poly}$
between two monomials:
$$S y^T \;\longrightarrow\; A y^B$$
- Forward on positions: $\phi_1 = \mathrm{get} : S \to A$.
- Backward on directions: $\phi^\#_s = \mathrm{set}(s, -) : B \to T$.

Notice also the familiar contravariance! Just as companions/conjoints
(Ch. 2) and schema migrations $\Delta_F$ (Ch. 3) push views forward and
pull actions/models backward, composing two dependent lenses
$p \xrightarrow{\phi} q \xrightarrow{\psi} r$ composes forward maps left-to-right
and backward maps right-to-left:
$$(\psi \circ \phi)_1(i) = \psi_1(\phi_1(i)) \qquad\text{and}\qquad (\psi \circ \phi)^\#_i(e) = \phi^\#_i\!\left(\psi^\#_{\phi_1(i)}(e)\right)$$

#### Preview of Chapter 5: State Machines Are Lenses $S y^S \to p$

A **coalgebra** (interactive state machine with internal state $S$ and
external interface $p$) is literally a dependent lens $S y^S \to p$:
- **Forward (`readout`):** $\mathrm{out} : S \to p(1)$ (show current position).
- **Backward (`update`):** $\mathrm{upd}_s : p[\mathrm{out}(s)] \to S$ (apply
  the chosen direction to advance state $s$).
Chapter 5 uses this exact lens to turn the `yamaarashi` daemon into a
persistent coalgebraic controller.

---

### 4.3 Overcomplete Tactic Frames vs. Minimal Bases

Why should the external polynomial $q_{\text{MCP}}$ be *larger and more
redundant* than the internal kernel polynomial $p_{\text{kernel}}$?

In linear algebra and signal processing:
- A **basis** is minimal and orthogonal: every vector has a unique
  representation, with zero redundancy. Great for proving kernel theorems!
- A **frame** is **overcomplete**: it intentionally includes overlapping,
  redundant generators so that any target in the design space has a
  **short, sparse, resilient** decomposition.

Interactive theorem provers (Rocq, Lean, Agda) succeeded precisely because
they separate a **tiny orthogonal kernel** from an **overcomplete tactic
frame** (`refine`, `rewrite`, `lia`, `destruct`, `assert`, `exact`).
`gargamelle` applies the exact same split via a dependent lens
$\phi : p_{\text{kernel}}^* \to q_{\text{frame}}$:

| Frame Family | Examples in `Sarutahiko.Controller.TacticFrame` | Role |
| :--- | :--- | :--- |
| **Read-Only Sensors** (Restriction idempotents) | `TacInspectStalk`, `TacInspectCSet`, `TacInspectObstructions` | Improve observational adequacy without mutating state |
| **Atomic Kernel Moves** | `StrengthenStalkAxiom`, `RetractStalkAxiom`, `AddQualifier`, `ProposeDPORewriteLaw` | Full fine-grained reachability & partial-inverse backtracking |
| **Direct Structural Bridges** | `TacProposeTermSketch` (`SynTerm` with typed `SketchHole`s) | Escape blind set-cover search: agent gives the AST spine, Z3/e-graph discharges only the holes |
| **Compound 1-Turn Macros** | `TacStrengthenWithRollbackGuard`, `TacResolveH1ByAxiom`, `TacRepairEmpiricalSymbol` | Collapse common 3–5 turn idioms into 1 atomic turn |

#### Geodesic Diameter $L_{\mathcal{R}}(\Delta)$ and Soundness by Compilation

For any benchmark task diff $\Delta$, let $L_{\mathcal{R}}(\Delta)$ be the
**geodesic diameter**—the length of the *shortest* valid sequence of moves
in repertoire $\mathcal{R}$ reaching $\Delta$:
- **Soundness Guarantee:** Because $\phi^\#_i : q_{\text{frame}}[\phi_1(i)] \to p_{\text{kernel}}^*[i]$
  compiles every high-level tactic and macro down into a finite word of
  restriction-checked kernel commands (Chapter 1), adding overlapping
  tactics **cannot introduce unsoundness**—every synthesized artifact still
  passes through the exact same kernel checks and `WitnessGrade` pomoid.
- **Diameter Guarantee:** Adding compound macros and `TermSketch` bridges
  monotonically shrinks $L_{\mathcal{R}}(\Delta)$ from $O(\text{AST size})$
  down to $O(\text{hard proof obligations}) \le \text{maxTurns}$, bringing
  real `frankenstein` tasks comfortably within a Tier-2 model's turn budget.

---

### 4.4 Everyday-Word Technical Glossary (Chapter 4 Additions)

| Term | Mathematical Origin | Meaning in `gargamelle` / `sarutahiko` |
| :--- | :--- | :--- |
| **Position ($i \in p(1)$)** | Polynomial functors ($\mathbf{Poly}$) | An observable state/diagnosis presented by the driver (`DriverPosition`) carrying concrete obstruction witnesses. |
| **Direction ($d \in p[i]$)** | Polynomial functors ($\mathbf{Poly}$) | A legal command or tactic admissible specifically at position $i$. |
| **Dependent Lens ($\phi_1, \phi^\#$)** | Morphisms in $\mathbf{Poly}$ | Bidirectional interface adapter: translates positions forward ($\phi_1$) and compiles chosen tactics backward ($\phi^\#_i$). |
| **Tactic Frame** | Hilbert-space frames / proof assistants | An intentionally overcomplete, overlapping set of agent-facing tactics that compile down to a small orthogonal trusted kernel. |
| **Term Sketch (`TermSketch`)** | Program synthesis (Solar-Lezama) | A partial AST spine with typed `SketchHole`s allowing the agent to guide structure while Z3/e-graph discharges the holes. |
| **Geodesic Diameter ($L_{\mathcal{R}}(\Delta)$)** | Metric geometry / agent control | Length of the shortest valid command sequence in repertoire $\mathcal{R}$ solving task $\Delta$ (must fit within `maxTurns`). |

---

### 4.5 Self-Check Exercises (With Worked Solutions)

1. **Monomial vs. Polynomial MCP:** Why is a flat static MCP tool schema
   represented by a monomial $O \cdot y^I$, and what happens when we move
   to $\sum_{i \in O} y^{I_i}$?
   - *Solution:* In $O \cdot y^I$, the exponent $I$ does not depend on the
     position $i \in O$, so every tool is exposed in every state regardless
     of relevance. In $\sum_{i \in O} y^{I_i}$, each position $i$ carries
     its own tailored direction set $I_i$, shrinking prompt size and making
     out-of-context tactics unrepresentable/inadmissible.
2. **Tracing Dependent Lens Composition:** Suppose $\phi : p \to q$ wraps
   kernel commands in high-level tactics, and $\psi : q \to r$ renders
   tactics as JSON MCP calls. Trace what happens when a Tier-2 model sends
   a JSON call $e \in r[\psi_1(\phi_1(i))]$.
   - *Solution:* First $\psi^\#_{\phi_1(i)}(e)$ parses/decodes the JSON
     into a typed `TacticAction` $d \in q[\phi_1(i)]$; then $\phi^\#_i(d)$
     compiles $d$ into a sequence of kernel `TheoryCommand`s in $p[i]$.
3. **Why `TermSketch` breaks confinement:** Suppose a vertex requires a
   3-branch `case` expression whose inner branches are trivial for Z3, but
   whose branching spine isn't reachable within e-graph saturation fuel `3`.
   How does `TacProposeTermSketch` solve this without sacrificing soundness?
   - *Solution:* The agent supplies the 3-branch spine with 3 typed
     `SketchHole`s in 1 turn; the kernel verifies each hole's local
     pre/post obligation via Z3/e-graph and assembles the verified `SynTerm`
     only if every hole discharges cleanly.
4. **Soundness of overcomplete frames:** Why can adding 10 overlapping
   compound macros to `TacticAction` never weaken `WitnessGrade` or bypass
   Chapter 1's restriction guards?
   - *Solution:* Because the backward lens map $\phi^\#_i$ compiles every
     macro strictly into kernel `TheoryCommand` words executed through
     `applyTheoryCommands` and `Gargamelle.Category.Equipment`, where
     restriction guards and `WitnessGrade` meet ($\min$) are enforced.

---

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
