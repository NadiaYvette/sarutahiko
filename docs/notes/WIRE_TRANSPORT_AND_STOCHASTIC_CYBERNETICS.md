# Wire Transport Modernisation & Stochastic Cybernetics Roadmap

**Status:** ARCHITECTURE ROADMAP NOTE (Queued — Post-Round 1)
**Scope:** `kogaki-wire`, `sarutahiko-mcp`, `sarutahiko-acp`, `utai`, `yamaarashi-flow`, `sarutahiko-agent`
**Theory Reference:** `docs/GARGAMELLE_THEORY_TEXTBOOK.md` (Ch. 2, Ch. 4, Ch. 5, Appendix A)

---

## 1. Purpose & Motivation

Two structural limitations surfaced during Round-1 execution of `ARC-GARG-THEORY-001`
and live `yamaarashi-exec` runs against `frankenstein`:

1. **Wire & Transport Bloat vs. Host Constraints:** Internal Nadiverse daemons
   (`yamaarashi`, `tengri-savdag`, `hashigakari`, future `telix` workers) should not
   inherit HTTP+JSON/REST overhead or TCP head-of-line (HOL) blocking. At the same
   time, mainstream coding-agent hosts (Antigravity CLI, Claude Code, Codex CLI)
   speak **MCP (JSON-RPC 2.0)** at the host-to-tool boundary and **ACP** inbound.
2. **Rigid Deterministic Steering on Stochastic Channels:** `CyberneticLoop` and
   `yamaarashi-exec` currently steer free-tier LLM gateways using static constants
   (`ccMaxTurns = 16`, `ccMaxStallRepeats = 2`, `180s` `T_step`, `600s` `T_progress`),
   whereas live `utai` telemetry exhibits heavy-tailed latencies, transient `429`
   bursts, and non-stationary endpoint timeouts.

This note defines two orthogonal, queued implementation tracks:
- **Track W (Wire & Transport Stack):** A narrow-waist binary internal mesh paired
  with clean edge adapters for Antigravity and peer REPLs.
- **Track S (Stochastic Cybernetics):** A `FinStoch` Bayesian bandit and optimal-
  stopping policy layer over `utai` / `CyberneticLoop`, preserving a strict
  anti-Gettier boundary against `WitnessGrade`.

---

## 2. Track W: Narrow-Waist Binary Mesh & Host Edge Adapters

### 2.1 Package Boundary (`kogaki-wire` vs. `sarutahiko-*`)

Keep transport/codec plumbing strictly separated from agent protocol state machines:

- **`kogaki-wire` (domain-agnostic):** Owns binary framing, transport bindings
  (`AF_UNIX` `SOCK_SEQPACKET`, QUIC, Linux SCTP), and codec adapters (Thrift Binary
  & Compact, CBOR, JSON-RPC edge bridge, and destination-passing `polytropos`
  `SmallArray#` codecs). Zero dependency on LLM, task-packet, or agent types.
- **`sarutahiko-mcp` & `sarutahiko-acp` (domain-specific):** Own agent message ADTs,
  `CyberneticLoop` / WorkDAG RPC schemas, and host-specific adapters consuming
  `kogaki-wire`:
  - `sarutahiko-mcp`: Antigravity / host $\to$ Nadiverse daemons.
  - `sarutahiko-acp`: External editors / `sarutahiko-tui` $\to$ Antigravity (`agy acp`).

### 2.2 Binary Wire Encoding (Thrift Compact + `polytropos` Codec)

- **Primary binary framing:** Apache Thrift **Compact Protocol** (zigzag + varint
  encoding, delta field IDs, and built-in `TMessage` headers carrying
  `(methodName, CALL | REPLY | EXCEPTION | ONEWAY, seqid :: Int32)`—eliminating
  hand-rolled request/reply tagging).
- **MCP-over-Thrift mapping:** Encode core MCP/WorkDAG operations as a typed Thrift
  `union`, carrying tool payloads as typed `binary` (Thrift Compact / CBOR) inside
  the mesh and projecting to JSON only at the external host edge.
- **Evaluation of `wireform-*` (`iand675/wireform-`):**
  - Uses annotation-driven Template Haskell (`wireform-derive`) atop a SIMD/FFI
    builder core (`wireform-core`) rather than `GHC.Generics`, avoiding generic
    representation overhead.
  - Because `wireform-*` is currently in active pre-release development with
    shifting APIs, isolate all `wireform-thrift` / `wireform-core` imports behind
    `kogaki-wire` interfaces so clean-room Hackage releases of core packages remain
    unaffected.
  - Pair nominal `wireform-derive` records with a `kogaki-wire` destination-passing
    codec targeting `polytropos` open `Record`/`Variant` `SmallArray#` slots directly.

### 2.3 Transport Matrix (Aligned to Linux 6.18 / Fedora 43)

Do not force one transport onto all three latency/network regimes:

| Deployment Regime | Native Transport | Rationale & Kernel Support |
| :--- | :--- | :--- |
| **Same host (local IPC)** (`yamaarashi`, `tengri-savdag`, `hashigakari`) | **`AF_UNIX` `SOCK_SEQPACKET`** (future: `io_uring` + `memfd` ring) | Zero packet loss on loopback; preserves native message boundaries without length-prefix framing, zero IP/CRC32c overhead, supports `SO_PEERCRED` auth and `SCM_RIGHTS` FD passing (`CONFIG_UNIX=y`, `CONFIG_IO_URING=y`, `CONFIG_MEMFD_CREATE=y`). |
| **Cross-machine / Internet / NAT** (remote `utai` & build offload) | **QUIC** (Hackage `quic`, Kazu Yamamoto) | UDP-based, traverses consumer NATs/firewalls that drop IP proto 132, provides independent streams with zero cross-stream HOL blocking, TLS 1.3, and connection migration. |
| **Controlled LAN / WireGuard / `telix` cluster** | **Linux Kernel SCTP** (1-to-1 / 1-to-many `SOCK_SEQPACKET`) | True in-kernel per-stream ordering (zero cross-stream HOL blocking), native message boundaries, partial reliability (RFC 3758), and multi-homing failover (`CONFIG_IP_SCTP=m`, `CONFIG_INET_SCTP_DIAG=m`). |

**Implementation notes for SCTP:**
- Do **not** depend on the unmaintained 2016 `socket-sctp` Hackage package (`0.3.0.0`).
- Write a ~150-line `hsc2hs` FFI binding directly against Linux `<netinet/sctp.h>` /
  `libsctp` (`SCTP_INITMSG`, `sctp_sendmsg`, `sctp_recvmsg`, `SCTP_SNDINFO`) inside
  `kogaki-wire`.
- Note Fedora's default `/etc/modprobe.d/sctp-blacklist.conf` blocks auto-loading
  `sctp` until explicitly overridden on hosts opting into cluster SCTP.

### 2.4 Host REPL & Antigravity Edge Integration (Three Pathways)

All three pathways keep internal daemons on binary `SOCK_SEQPACKET` + Thrift Compact:

1. **Pathway 1 — Thin Local `stdio` / `unix://` MCP Adapter (`sarutahiko-mcp`):**
   - Exposes `$XDG_RUNTIME_DIR/yamaarashi.sock` (or a thin `stdio` bridge) to
     Antigravity CLI with zero HTTP/TCP overhead.
   - Aligns with the **MCP `2026-07-28` stateless specification**:
     * Uses explicit server-minted handles (`packetId` / `positionHandle`) as tool
       arguments rather than connection-pinned sessions.
     * Supports `subscriptions/listen` (`toolsListChanged`) and legacy
       `notifications/tools/list_changed` so Chapter 4's `Poly` state machine
       dynamically refreshes admissible tactics when `DriverPosition` shifts.
     * Maps long-running `yamaarashi-exec` builds and WorkDAG interventions onto
       the `io.modelcontextprotocol/tasks` extension (`tasks/get`, `tasks/update`)
       and `InputRequiredResult` where interactive approval is needed.
2. **Pathway 2 — Antigravity Plugin + Native Binary CLI + `hooks.json`:**
   - Bundles `.antigravity-plugin/plugin.json`, `SKILL.md`, a native CLI binary
     (`yamaarashi-ctl` / `tengri`) speaking `AF_UNIX` `SOCK_SEQPACKET` + Thrift
     Compact directly, and deterministic `hooks.json` lifecycle hooks (`PreToolUse`,
     `PostToolUse`, `Stop`) for zero-token `tricorder` / `WorkDAG` / `kioku` checks.
   - Portable identically across Antigravity, Claude Code, Codex CLI, OpenCode, and
     interactive `zsh`.
3. **Pathway 3 — Direct In-Process Binary Clients (Zero JSON-RPC):**
   - For environments supporting native code plugins (OpenCode startup plugins,
     Antigravity Python SDK tool functions), invoke the Thrift / `SOCK_SEQPACKET` /
     QUIC client directly in-process with zero JSON-RPC translation.

### 2.5 Queued Implementation Order (Track W)

| Queue ID | Target | Deliverable |
| :--- | :--- | :--- |
| **`Q-WIRE-1`** | `kogaki-wire`, `yamaarashi-flow`, `sarutahiko-mcp` | `AF_UNIX` `SOCK_SEQPACKET` + Thrift Compact daemon control plane (`status`, `pause`, `resume`, `abort`, `revive`, `replace`, `tail`), thin `stdio`/`unix://` MCP adapter, and `.antigravity-plugin` + `hooks.json` bundle (pairs with `TP-YAMA-DAEMON-CTL-001`). |
| **`Q-WIRE-2`** | `kogaki-wire` | QUIC transport binding (Hackage `quic`) carrying identical Thrift Compact frames for remote `utai` / build offload across NATs. |
| **`Q-WIRE-3`** | `kogaki-wire`, `telix` | Minimal `hsc2hs` Linux `libsctp` binding (`SCTP_SNDINFO` / multi-stream) for LAN / WireGuard / `telix` cluster RPC + `polytropos` zero-boxing Thrift codec. |

---

## 3. Track S: Stochastic Cybernetics & `FinStoch` Bandit Router

### 3.1 Categorical Grounding (Extending Chapters 2, 4 & 5)

Three constructions from categorical probability and categorical cybernetics extend
our Round-1 architecture cleanly without altering its existing interfaces:

1. **Markov Categories (Fritz; Perrone):**
   A symmetric monoidal category with copy ($\Delta$) and discard ($!$) where discard
   is natural (distributions normalise to 1) and copy commutes *iff* a morphism is
   deterministic. This inserts a clean middle discipline between Chapter 2's LNL
   ports:
   $$\text{Linear (`PortLinear`)} \;\subset\; \text{Stochastic / Markov} \;\subset\; \text{Deterministic (`PortNonlinear`)}$$
   Bayesian inversion plays the exact contravariant backward role that **conjoints
   ($f^*$)** play in our Chapter 2 virtual equipment.
2. **Bayesian Lenses / Optics (Smithe; Braithwaite–Hedges):**
   Generalise Chapter 4's `Gargamelle.Category.Poly.DependentLens` from exact state
   maps to belief-updating channels:
   - **Forward channel:** $c : X \to \mathcal{D}(Y)$ (stochastic observation/outcome).
   - **Backward inversion:** $c^\dagger : \mathcal{D}(X) \times Y \to \mathcal{D}(X)$
     (Bayesian posterior update given an observed outcome $y \in Y$).
3. **`Para(Optic)` & Bellman Optics (Capucci–Gavranović–Hedges–Rischel):**
   Separates policy parameters (`Para`) from environment dynamics (`Optic`) and
   evaluates policies over Chapter 2's **`GradedCost`** Lawvere cost quantale.

### 3.2 `FinStoch` Bandit Router & Optimal Stopping in `utai` / `CyberneticLoop`

Replace static rotation lists and arbitrary retry constants with a small, persisted
`FinStoch` Bayesian belief state in `events.sqlite3`:

- **Arm space:** Each candidate arm is indexed by `(gateway, model_id, prompt_bucket)`
  where `prompt_bucket ∈ {Small <= 20KB, Medium <= 50KB, Large <= 80KB}`.
- **Conjugate belief state (per arm):**
  - Success/progress rate: $\mathrm{Beta}(\alpha_{\text{ok}}, \beta_{\text{fail}})$
    with exponential decay factor $\gamma \in (0.90, 0.99)$ to handle non-stationary
    free-tier gateway degradation.
  - Failure-mode Dirichlet counts: `(ok_diff, no_diff, http_429, timeout_180s)`.
  - Latency quantiles: `dunning-t-digest` sketch over actual per-call `callWallMs`
    (fixed by `TP-YAMA-BOOT-001`) so heavy-tailed `180s` timeouts never distort
    median latency estimates.
- **Arm selection (Thompson Sampling / UCB over `GradedCost`):**
  Sample $\hat{p}_a \sim \mathrm{Beta}(\alpha_a, \beta_a)$ and expected wall/quota
  cost $\hat{c}_a$, selecting:
  $$a^* \;=\; \arg\min_{a} \frac{\hat{c}_a}{\max(\hat{p}_a, \varepsilon)}$$
  This automatically stops slamming into two consecutive `180s` timeouts on a
  degraded endpoint while still probing recovering endpoints occasionally.
- **1-Step Optimal Stopping (`retry` vs. `subdivide` vs. `escalate`):**
  At each `DriverPosition`, compare:
  1. Expected cost of one more Tier-2 sample on $a^*$: $\hat{c}_{a^*} / \hat{p}_{a^*}$.
  2. Known cost of deterministic Stage-0 `subdivide` (`TP-YAMA-SUBDIV-CORE-001`)
     plus executing smaller `Small`-bucket children.
  3. Known cost of `RouteTier1Escalate` (Tier-1 quota cost).
  Take the minimum-expected-cost disposition, replacing ad-hoc `maxStallRepeats = 2`
  heuristics with a transparent cost-benefit decision rule.

### 3.3 Compositional `libsmc` Control Loops (`telix` & Systems Horizon)

`libsmc` (`~/src/smc`) already implements zero-dependency Q16.16 fixed-point
particle filters and myopic/MPC controllers for five non-Gaussian systems domains
(`rtt`, `diskio`, `cpufreq`, `pagefault`, `psi`). Under the Bayesian-optic lens:
- Each `struct smc_state` is a finite empirical measure $\sum_{i=1}^N w_i \delta_{x_i}$
  implementing an approximate Bayesian lens $c^\dagger$.
- Composing modular Bayesian lenses lets `telix` couple `psi` memory pressure,
  anticipatory `pagefault` stride prefaulting, and `cpufreq` thermal throttling
  without suffering high-dimensional joint particle degeneracy.

### 3.4 Tractability Cliffs & The Anti-Gettier Firewall

| Hazard | Explicit Architectural Guardrail |
| :--- | :--- |
| **Measure-theory cliff (`BorelStoch` / Giry monad)** | Never formalise Radon–Nikodym disintegrations in Haskell. Restrict `utai` to **`FinStoch`** (conjugate Beta/Dirichlet tables + `dunning-t-digest`) and continuous systems to finite empirical particle measures (`libsmc`). |
| **POMDP complexity cliff (PSPACE-hard)** | Never attempt infinite-horizon POMDP planning. Restrict `utai` to contextual bandits + 1-step optimal stopping, and `telix`/`libsmc` to myopic or short-horizon ($H \le 3$) MPC. |
| **Anti-Gettier Firewall (Soundness Invariant)** | **Probability NEVER enters `WitnessGrade`.** A candidate arm with posterior $\hat{p} = 0.99$ still emits `Unverified` code until GHC, Z3, or `evalCoherent` deterministically certifies it. Stochastic inference steers *resource allocation and routing policy only*. |

### 3.5 Queued Implementation Order (Track S)

| Queue ID | Target | Deliverable |
| :--- | :--- | :--- |
| **`Q-STOCH-1`** | `utai`, `yamaarashi-flow` | Persist per-`(gateway, model, prompt_bucket)` Beta/Dirichlet + `dunning-t-digest` posteriors in `events.sqlite3`; replace static rotation with Thompson-sampling selection over `callWallMs` and `GradedCost`. |
| **`Q-STOCH-2`** | `sarutahiko-agent` (`CyberneticLoop`) | Add 1-step optimal-stopping router (`retry` vs. `subdivide` vs. `RouteTier1Escalate`) with replayable PRNG seed logging so Chapter 5 bisimulation replay remains 100% deterministic. |
| **`Q-STOCH-3`** | `gargamelle-core`, `smc` / `telix` | Define `Gargamelle.Category.Markov` (`FinStoch` discrete kernels + Bayesian lens wrapper) and prototype a 2-filter composed `psi` + `pagefault` controller interface. |