# STYLE

**The engineering discipline for Conduit.**

This is a direct descendant of TigerBeetle's [TIGER_STYLE](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md), adapted for a macOS-native user-mode proxy daemon. It keeps the parts that matter for daily-driver reliability, observability, and security; it drops the parts that only make sense for a zero-dependency financial database (static allocation everywhere, 70-line function limits, no external libraries).

If you're reading this because you're reviewing a PR, the quick version is at the bottom: [Review-time checklist](#review-time-checklist).

## Why this document exists

Conduit is a **menu-bar tool people rely on every working day**. It authenticates to corporate Kerberos/NTLM proxies, evaluates PAC, resolves DNS, tunnels TLS, and fails over between upstreams — on network paths that flap between Wi-Fi, VPN, captive portals, and tunnels.

That product shape imposes a discipline:

- **Unbounded growth is a bug.** A leaky cache or queue over 30 days of daily use manifests as "why did my Mac fan spin up?"
- **Silent failures are user-hostile.** If the proxy quietly falls through to DIRECT, the user trusts a broken tool.
- **System side effects are dangerous.** Mutating `/etc/resolver`, DNS, proxy settings, or login items in the wrong state leaves the machine wedged.
- **Credentials are radioactive.** A leaked `Proxy-Authorization` header is a corporate-security incident.

STYLE encodes the habits that keep those failure modes out.

## Relationship to other documents

- **[`AGENTS.md`](../AGENTS.md)** — short, actionable contract for human and AI contributors (NEVER / ASK / ALWAYS). Carries the judgment layer. References this doc.
- **`STYLE.md`** (this file) — the full discipline, with rationale and examples.
- **[`ROADMAP.md`](../ROADMAP.md)** — execution queue and status.
- **[`planning.md`](./planning.md)** — implementation rationale and acceptance criteria; historical inspiration is retained in the [April research archive](./archive/planning-research-2026-04.md).
- **[`docs/architecture.md`](./architecture.md)** — target module graph.

## Principles

### 1. Bound what grows

Every pool, queue, cache, and buffer that **grows over time, or whose size comes from input Conduit does not trust**, has a **fixed capacity**, defined in config or as a named constant with its reason. The bound says what happens at the limit (reject, evict or spill) and emits a `RuntimeEvent` when it applies. The runtime runs for weeks without memory growth. Unbounded growth is a bug.

**Validate, don't cap, what a trusted local source replaces.** A value rebuilt whole on each read of a trusted local source, such as an SCDynamicStore reading, takes its size from the source, and the next read replaces it. Validate it at the boundary (rule 4). This trades a little memory for availability: a cap would limit only what Conduit keeps after parsing, which the source already bounds, and it adds a failure, because a truncated reading can drop the entry that matters and a refused one leaves Conduit blind while the source is healthy. Network peers, local listener clients, PAC and DoH servers, upstream responses and user-writable files are untrusted. Root-owned system state is trusted. Configuration files are user-writable and keep their resource ceilings, and anything that keeps entries from earlier reads grows and keeps its cap. See [decision 0046](decisions/0046-bound-what-grows.md).

**Transport and display limits are separate.** A frame cap or a Settings row count applies where that limit is, to what crosses it, not to the data underneath.

**Already applied:**

- `RuntimeEventLog` — fixed-capacity ring buffer, oldest-evicted-on-overflow.
- `ConnectionPool` — `maxConnections` cap per upstream.
- Inbound connections — `inboundConnectionMaxLimit` hard reject + `inboundConnectionWarnThreshold` warning.
- Tunnel sessions — `maxTunnelSessions`.
- Request body replay — non-CONNECT HTTP bodies stay in memory up to `maxBufferedBodyBytes` (16 MB default) and then spill to bounded temp files up to `maxSpooledBodyBytes` (256 MB default) so direct/proxied routes and multi-leg 407 auth can replay without unbounded RAM.
- DNS response cache — 2048 entries, LRU.

**Still needed (pending audit):** PAC evaluation queue bound, pending-auth handshake bound per source IP, any new collection introduced post-audit.

**Rule of thumb:** if you write `var x: [T] = []` and `append` to it in a loop that reads from the network, a timer, or another unbounded source, you need a cap. If the collection is rebuilt from scratch on each read of a trusted local source, validate it instead.

### 2. Assert invariants, not just happy paths

After every state mutation (config reload, connection open/close, auth handshake, failover), assert internal state is consistent.

- `precondition()` for bugs (internal logic errors; crash is correct).
- `throws` for user errors (bad config, unreachable host).
- Assertion failures emit a structured `RuntimeEvent` with correlation IDs — not silent crashes, not anonymous `fatalError`.

**Example (invariant):** `ConnectionPool` should satisfy `active.count + idle.count ≤ capacity` after every mutation. Add a `precondition` in the mutating method, not just in tests.

**Example (user error):** a malformed PAC URL is caught by `ConfigValidation` at parse time and thrown, not asserted.

### 3. Structured events before log lines

Every runtime behaviour emits a `RuntimeEvent` **first**. Log lines are *derived from* events, never the other way around.

Events are the contract with:

- The UI (menu bar traffic lights, event inspector).
- `pmctl` / `pm-proxy --status-interval` NDJSON streams.
- The `pm-sim` agent harness (assertions from events, not log grep).
- The chaos demo (live event visualization).

**Rationale:** log lines are ephemeral, human-shaped, format-churning. Events are typed, machine-consumable, test-assertable. If behaviour exists only as a log line, the UI and the test harness can't observe it.

**Rule of thumb:** if you reach for `logger.info(...)` to record a decision, you should first emit a `RuntimeEvent`, then (optionally) derive the log line from it.

### 4. Validate at the boundary, trust inside

Validation lives at module boundaries; the internals trust their inputs.

- **Config boundary:** `ConfigValidation.swift` + per-section validators. After parse, `ProxyConfig` is valid.
- **Network boundary:** NIO handlers validate bytes, hostnames, ports, lengths. After a handler, structured types are valid.
- **Process boundary:** `pm-proxy` entry-point validates CLI flags; `RuntimeEnvironment` is the only ambient state injected.

Inside `ProxyKernel`, data is already valid. Assertions catch *bugs* (we violated our own invariant), not *user errors* (they gave us bad input).

**Rule of thumb:** if you're about to write a defensive nil-check inside Core, ask whether the boundary should have rejected the nil.

### 5. Functions fit on a screen

**100 lines max** (TigerBeetle uses 70; we're not a state machine at that granularity).

Long functions are a signal to name the sub-steps and extract. `ProxyOrchestrator.startProxy` is the standing example of a function that outgrew the rule; the module split breaks it into named lifecycle sub-steps.

**Rule of thumb:** if you need to scroll to see the start of the function from the end, the function is too long. Extract.

### 6. No silent failures

Every error is either:

- **Recovered** — with a structured event explaining how (e.g., "NTLM fallback after Kerberos TGT expired"), or
- **Surfaced** — with a structured event explaining why (e.g., "upstream A marked unhealthy after 5 consecutive probe failures").

"Catch and continue" without an event is banned. Swallowing a `try?` on a user-visible code path is a review failure.

**Example:** when a CONNECT tunnel fails through upstream A, we emit `failover.attempt` → try upstream B → emit `failover.success` or `failover.exhausted`. The user sees a traffic light change; the agent harness asserts on the event kind; nobody has to grep logs.

### 7. Explicit resource lifetime

Every connection, auth context, DNS session, tunnel session has:

- A **defined start** (construction emits an event; correlation ID assigned).
- A **lifecycle** (state transitions emit events).
- A **cleanup** (close/release is idempotent; emits an event).

Leaks are assertion failures. A counter of "live sessions" that never returns to zero during `pm-sim` teardown is a bug.

**Rule of thumb:** if you `init` something in `ProxyOrchestrator`, search for where it's `deinit`'d before merging. If the cleanup path isn't obvious, the lifecycle isn't explicit enough.

### 8. Side effects gated behind protocols

System proxy, env variables, `/etc/resolver`, login items, helper daemons, Keychain — **none of these are called directly from `ProxyKernel`**. All live in `PlatformMac` behind narrow protocols, with fakes in `PlatformFakes.swift` for tests and `pm-proxy`'s headless mode.

**Current abstractions:**

- `ProxyAuthenticator` (protocol) — authenticator strategies.
- `PrivilegeClient` (protocol) — helper daemon IPC.
- `RuntimeEnvironment` — persistence paths (file locations only).
- `CredentialProvider` and `SecretStore` — Keychain access.
- `PacEvaluator` — PAC resolver (CFNetwork-backed, Safari-parity).
- `RuntimeReconcilerHost` — system proxy, env, `/etc/resolver` and login-item surfaces driven by config changes.
- `UserNotifying` — user notifications.
- `VPNStatusObserving`, `NetworkPathObserving` and `TunnelResolverApplying` — VPN, path and tunnel-resolver effects.

**Rationale:** `pm-proxy --state-dir /tmp/... --port 0` must be a pure function of its arguments. No ambient process state; no machine state mutations; no Keychain prompts. This is what makes the binary safe for CI, agents, and fault-injection testing.

### 9. Security is a first-class review axis

Every auth, credential, or privilege-escalation change is reviewed for:

- **Credential handling.** Credentials never cross `ProxyKernel` boundaries as `String`; use `SecretBytes` — an opaque wrapper that forbids `description`/`debugDescription`, zeroes on `deinit`, is `Sendable` but not `Codable`.
- **Log sanitization.** `Authorization` / `Proxy-Authorization` / `Cookie` / `Set-Cookie` / bearer tokens are masked in *every* log sink (in-app ring buffer, stderr, file, NDJSON).
- **PAC evaluation.** CPU- and memory-bounded. No access to process globals or file system from the PAC context. The PAC engine swaps JavaScriptCore for `CFNetworkExecuteProxyAutoConfigurationURL` (Safari-parity, OS-patched).
- **Tunnel credentials.** Never embed plaintext passwords; rotatable without daemon restart.
- **Helper IPC.** Unix socket restricted to `root:staff` with `getpeereid` peer validation; every privileged call emits an `auth.privilege_request` event for audit.
- **SNI validation.** `SNIParser` validates hostnames per-label (RFC 952). Property test covers random garbage → no false positives.

When any of the above changes, [`docs/threat-model.md`](./threat-model.md) gets updated in the same PR.

### 10. Deterministic where possible

- `pm-sim` scenarios must be **reproducible for a given seed**.
- `ProxyOrchestrator` decisions should be pure functions of `(config, snapshot, wall-clock)`.
- Hidden non-determinism (ambient env vars, global singletons, untracked clock access) is a bug.

**Rule of thumb:** if a test sometimes passes and sometimes fails on the same commit, the code under test has a non-determinism bug, not a flaky test.

**Scope:** we don't aim for TigerBeetle-level deterministic simulation of the entire runtime — we're not a financial database. We aim for deterministic scenarios under `pm-sim` and deterministic unit tests under `swift test`.

### 11. Liveness comes from events, not from clocks

State that grants authority — an upstream is healthy, the VPN is connected, a host is reachable direct, the runtime owns a system setting — changes on evidence. A clock may bound how long we wait for evidence; it is never the evidence.

- **Slowness is not loss.** An inconclusive observation (a timeout, a missing reply, a late callback) leaves liveness and authority state where it was. The exception is a timeout that *is* the measurement: an upstream connect that misses `upstreamConnectTimeout` is a failed connect. A health check that timed out because the machine was busy is not a dead upstream.
- **A restart is unproven.** After a launch, wake, helper restart or runtime restart, authority-granting state starts unknown and is earned by an observation. "Unknown" is never read as "granted"; where a gate must default open to avoid a worse failure, the comment says why and names what proves it (as `SplitDNSVPNGate` does).
- **Revocation takes effect at once.** An event that takes authority away — a path removed, a tunnel gone, a config that no longer names the upstream — applies when it arrives, not on the next tick. The one accepted delay is a short, named, configurable hysteresis on a noisy signal, as the VPN flap windows (`vpnFlapMinVisibleSeconds`, `vpnFlapGraceSeconds`) are: it holds the last verdict and emits when it commits.
- **Windows are backstops.** A window whose expiry changes authority exists to catch an event that never came. It is long, named (a config field or a `static let` with its rationale), and emits a `RuntimeEvent` when it fires; better still, it asks for evidence (a probe, a sweep, a reconcile) instead of deciding. A window that decides on its own whether something is alive is a design bug, however well tuned. A timeout that only bounds one operation, and a rate limit on a report or a repair, are not authority and need none of this.
- **Stale results are dropped, with an event.** A control-plane result computed under an older routing or operation generation is discarded and reported (`health.result_superseded`, `connectivity.probe_superseded`, `vpn.observation_stale`, `lifecycle.superseded`), never applied. The fence belongs to the owner of the state, not to one call site. Connected sockets are the exception: no request carries a generation, and a socket is judged by its path (`SocketPathChecking`), never by when it was routed.

**Rationale:** authority from polling plus a time window fails twice. It fails closed on healthy work when the machine is slow, and fails open for the length of the window after a real loss; no tuning removes both. Conduit has learnt this one fix at a time: stranded sockets are judged by their path, not by the routing stamp they were dialled under (#158, then #162), the breaker absorbs synchronized failure bursts (`docs/design-vpn-flap-resilience.md`, Phase 5), and health and probe results are fenced by routing generation (#155). overalls reached the same rules from the other direction ([ADR-0140](https://github.com/ghuntley/overalls/blob/trunk/docs/architecture/decisions/0140-event-driven-liveness-and-single-writer-views.md)).

**Rule of thumb:** if a timer's firing changes what is routed, trusted or owned, ask which event it is standing in for, and whether that event can be delivered instead.

The windows in `Sources/` today, with a verdict for each, are in [`liveness-audit.md`](./liveness-audit.md).

## How this differs from TIGER_STYLE

STYLE is TIGER_STYLE minus the parts that are over-engineering for a desktop proxy. The historical rationale is in the [April research archive](./archive/planning-research-2026-04.md#57-ghostty--tigerbeetle-architectural-fact-check).

| TIGER_STYLE rule | STYLE position |
|---|---|
| Bounded everything | 🟡 Narrowed to what grows or takes its size from untrusted input (rule 1, decision 0046). |
| Assert invariants | ✅ Adopted (rule 2). |
| Zero dependencies | ⛔ Rejected. We ship on SwiftNIO + Apple frameworks. That's fine. |
| 70-line function limit | 🟡 Relaxed to 100 (rule 5). |
| Zero dynamic allocation post-init | ⛔ Rejected. We're a user-mode daemon, not an LSM-tree. |
| Deterministic simulation of the whole runtime | 🟡 Scoped to `pm-sim` and tests (rule 10). |
| Structured events / no silent failures | ✅ Adopted (rules 3, 6). |
| Explicit resource lifetime | ✅ Adopted (rule 7). |
| Safety > performance > developer experience | ✅ Same priority order. |

## Review-time checklist

For reviewers (human or AI). When reviewing a PR, walk this list:

- [ ] **Bounds.** Every new collection/cache/queue/buffer that grows over time or takes its size from untrusted input has a cap from config or a `precondition`-backed invariant, and an event at the limit. A snapshot of a trusted local source is validated instead. (Rule 1)
- [ ] **Invariants.** Mutations assert post-conditions. Crashes are `precondition` with context; user errors `throws`. (Rule 2)
- [ ] **Events first.** Every routing / auth / failover / health / config decision emits a `RuntimeEvent`. Log lines derive from events. (Rule 3)
- [ ] **Boundary validation.** New external input is validated at the module boundary, not defensively inside Core. (Rule 4)
- [ ] **Function size.** No function > 100 lines. (Rule 5)
- [ ] **No silent catches.** Every `catch` either recovers-with-event or surfaces-with-event. `try?` on user-visible paths is justified. (Rule 6)
- [ ] **Lifetimes.** Every `init` has a matching `deinit` / `close` / `release`. Cleanup is idempotent. (Rule 7)
- [ ] **Side-effect gating.** New system calls go through a protocol, not directly. `ProxyKernel` imports no Apple frameworks beyond SwiftNIO + Foundation. (Rule 8)
- [ ] **Security.** Credentials use `SecretBytes` (once available); `Authorization` / `Proxy-Authorization` are masked in logs; PAC evaluation is sandboxed. (Rule 9)
- [ ] **Determinism.** Tests don't depend on wall-clock or ambient state; `pm-sim` scenarios are reproducible. (Rule 10)
- [ ] **Liveness.** A timeout, missing reply or late callback does not flip health, VPN or ownership state unless the timeout is the measurement. Authority starts unknown after a restart. A new window whose expiry changes authority is a named backstop that emits when it fires. Async control-plane results check the generation they started under. (Rule 11)

If a PR can't check a box, the PR includes a one-line rationale (in the description or an inline comment). That's the audit trail.
