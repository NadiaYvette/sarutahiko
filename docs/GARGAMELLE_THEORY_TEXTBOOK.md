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
      