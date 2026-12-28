# 0056: Check that channel handlers stay on their event loop

- Date: 2026-12-08
- Decision: accepted (owner, 2026-12-08, #363)
- Implementation: partial
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

A channel handler's mutable state belongs to its channel's event loop. In `ProxyKernel`, 20 handlers are declared `@unchecked Sendable`, and 24 `nonisolated(unsafe)` bindings carry a `ChannelHandlerContext` into closures. Both tell the compiler that the author will hop back to the right loop. Twice the author did not: cc3a4d3, the pool's streamed finish, and #352, `DirectHTTPResponseForwarder`, which failed the sanitizer soak unnoticed for two weeks.

The owner rejected three ways out:
- a single event loop, because it costs throughput and lets one slow step stall every connection;
- a pool that never reuses a connection across loops, because each new connection costs an authentication handshake (0055);
- locks or copies to make crossings safe.

The owner asked for crossings that are guaranteed to be handed back, and for the intent written down, so that the migration can be steered when a unit runs into trouble.

Observed in a prototype on Swift 6.4.2 and NIO 2.101.0:

- With `DirectHTTPResponseForwarder` not `Sendable` and the #352 hop removed, the build succeeds with a warning: "capture of 'self' with non-Sendable type … in a '@Sendable' closure". NIO's `whenComplete` is `@preconcurrency`, so neither `-warnings-as-errors` nor `-Werror SendableClosureCaptures` makes it an error.
- With `assumeIsolated()` kept and the hop removed, `pm-sim direct-response-loop-confinement` traps in 3 of 3 debug and 3 of 3 release runs. The check runs when the callback is attached, not when a race happens.
- Removing every marker in `ProxyKernel` gives 19 errors and 122 warnings across 11 files. No needed NIO API is missing.

## Decision

- Channel handlers in `ProxyKernel` are not `Sendable`, and no `nonisolated(unsafe)` binding carries a context or a handler.
- A callback that touches handler state is `hop(to:)` its loop, then `assumeIsolated()`. State carried off the loop goes in `NIOLoopBound` or `NIOLoopBoundBox`. A handler is built on the loop that runs it (`addHandler(building:)`).
- `scripts/check-handler-isolation.py` fails CI on an `@unchecked Sendable` handler, on a `nonisolated(unsafe)` context binding, and, given a clean build log, on a kernel `Sendable` capture warning. Its allowlists hold the handlers not yet converted. They only shrink, and the last unit deletes them.
- Where 0055 puts both channels of a relay on one loop, the crossing is removed rather than checked. The upgrade splice becomes synchronous in one loop turn.
- The migration runs in the units, and under the steering rules, of [`design-loop-confined-handlers.md`](../design-loop-confined-handlers.md). Its Intent section is part of this decision.

## Alternatives

- **One event loop.** Removes every crossing. Rejected by the owner: throughput is capped at one core, and a slow step stalls everything.
- **A pool per loop, with no reuse across loops.** Rejected by the owner: it adds handshakes, and it does not touch handler state anyway.
- **Rely on the TSan soak.** Rejected: it catches a race only when a run happens to hit it, a week later, and it was red for weeks while a real race hid in it.
- **Promote the warning in the compiler.** Not possible on this toolchain: `@preconcurrency` keeps it a warning under every flag tried.
- **`@preconcurrency import NIOCore` and `@unchecked Sendable` as they are today.** This is the state that produced both races.

## Consequences

- A capture that crosses loops fails CI, and a missed hop traps on its first run, in release builds too. Neither depends on timing.
- `assumeIsolated()` and `NIOLoopBound.value` add one thread-ID comparison per use, and trap off-loop in release builds too.
- A trap ends the app, and the app is not relaunched: only the helper is a LaunchDaemon. Until Conduit is opened again, the system proxy and DNS point at `127.0.0.1` ports that nothing serves, so the Mac has no network. The helper's resolver key goes with its owner, but the proxy setting stays. So a trap must be unreachable, not merely likely to be caught. The gate requires every `assumeIsolated()` in `ProxyKernel` to follow a `.hop(to:)` directly, which puts the callback on the right loop before the check. An exception is counted in `UNHOPPED_ASSUMES` and reviewed. `NIOLoopBound.value` is read only inside `eventLoop.execute` on its loop.
- About eight PRs of migration. The upgrade splice and the pool's exchange handler lose code: the paused relay and its buffer, and the handler built on one thread and run on another.
- Build-log mode needs a clean build, so CI pays for one. A canary, `Support/HandlerIsolationCanary.swift`, is a capture the gate must see warned in every log. Its warning goes missing on an incremental build, or when a toolchain stops reporting the capture, and the gate then fails instead of passing everything.

## Invariants and verification

- No `ProxyKernel` type that conforms to a NIO channel handler protocol is `@unchecked Sendable`, outside the allowlist. `scripts/check-handler-isolation.py` checks it, and `scripts/test-handler-isolation.py` proves the check fails on the pre-#352 code.
- A clean build reports no `Sendable` capture warning in `ProxyKernel`. The same script checks it with `--build-log`.
- A hop missing from a converted path traps. `pm-sim direct-response-loop-confinement` traps with the #352 hop removed.
- No `assumeIsolated()` in `ProxyKernel` lacks a `.hop(to:)` directly before it, outside `UNHOPPED_ASSUMES`. The canary's warning is in every CI build log. Both are checked by the same script, and its fixtures cover a missing hop and a log with no canary.
- Disproved by a ThreadSanitizer report whose stacks are a converted handler's state on two loops.

## Implementation evidence

Unit 1 landed in #358 (c11ba1bd and the gate commits), with the canary in
[`HandlerIsolationCanary.swift`](../../Sources/ProxyKernel/Support/HandlerIsolationCanary.swift).

- [`LoopConfinedHandler.swift`](../../Sources/ProxyKernel/Support/LoopConfinedHandler.swift) adds `addHandler(building:)`.
- `DirectHTTPResponseForwarder` in [`HTTPProxyHandler.swift`](../../Sources/ProxyKernel/Proxy/HTTPProxyHandler.swift) is converted.
- [`DirectResponseLoopConfinementScenarios.swift`](../../Sources/pm-sim/DirectResponseLoopConfinementScenarios.swift) drives it.
- [`check-handler-isolation.py`](../../scripts/check-handler-isolation.py) and [`test-handler-isolation.py`](../../scripts/test-handler-isolation.py) are the gate.

Unit 2 is in progress. For #433, [`HTTPResponseClientWritabilityObserver`](../../Sources/ProxyKernel/Proxy/HTTPForwarding.swift)
is built and removed on the client loop. The upstream loop owns the installation future in a `NIOLoopBoundBox`.
The direct-response scenario checks that the live client releases the closed origin. [Streaming exchange tests](../../Tests/ConduitTests/StreamingExchangeTests.swift)
cover completion before installation and real pause and resume option writes.

For #436, [`SNIInterceptHandler`](../../Sources/ProxyKernel/Proxy/TransparentTCPProxy.swift) from unit 4 is built on
the client loop. Origin resolution, CONNECT and relay installation hop back to that loop. The handshake deadline
uses a loop-bound context. `pm-sim transparent-handoff` holds origin resolution while the client keeps writing.

The gate still tracks 17 handlers in 10 kernel files and 19 unsafe context bindings in 5. Issue #361 owns the rest of units 2 to 8.

Does not prove: that the remaining conversions are as mechanical as the prototype's reading of the call sites suggests, or that the region-isolation checks the compiler had not reached add no new errors.

## Open questions

- Whether `ProxyAuthenticator` can be `Sendable` in its own right, or needs `NIOLoopBoundBox` (unit 6).
- Whether NIO's HTTP decoders, removed synchronously, deliver leftover bytes before `removeHandler` returns (unit 5). If they do not, the last step of the splice keeps one checked future.
