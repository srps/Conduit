# Loop-confined channel handlers

Status: proposed under decision [0056](decisions/0056-loop-confined-channel-handlers.md). Unit 1 ships the gate and the first converted handler; units 2 to 8 follow, tracked in #361. It builds on [0055](decisions/0055-upstream-channels-on-the-client-loop.md), which dials every upstream channel on its client's loop.

## Intent

Read this section first when a unit runs into trouble. The rest of the document is the plan; this section is the plan's purpose, and it overrides the plan when the two disagree.

**The goal.** A channel handler's mutable state is touched only on its own channel's event loop, and a mistake against that rule fails the build or crashes on its first run. Today the rule holds only because each author remembered a `.hop(to:)`. A missed hop showed up as a ThreadSanitizer report in the weekly soak, if at all: cc3a4d3 in the pool's streamed finish, and #352 in `DirectHTTPResponseForwarder`, which failed the soak for two weeks before anyone acted.

**What the owner ruled out.** These trade-offs were rejected, and a unit must not reach for them to get unstuck:

- One event loop for everything. It caps throughput at one core, and any slow step stalls every connection.
- Never reusing a pooled upstream connection across loops. Each new connection costs the corporate proxy an NTLM or Kerberos handshake, and the pool must not dial where it could reuse (0055).
- Copying buffers or adding locks to make a crossing safe. Crossings stay. They become checked.

**What "checked" means here.** Two layers, because the compiler alone cannot do it on this toolchain:

1. A handler is not `Sendable`. Capturing it in a `@Sendable` closure, such as a `whenComplete` callback that may run on another loop, makes the compiler warn: "capture of 'self' with non-Sendable type … in a '@Sendable' closure". NIO's callback APIs are `@preconcurrency`, so this is a warning even in Swift 6 mode, and neither `-warnings-as-errors` nor `-Werror SendableClosureCaptures` promotes it (measured on Swift 6.4.2). `scripts/check-handler-isolation.py --build-log` turns that warning into a CI failure.
2. A callback that touches handler state goes through `future.hop(to: loop).assumeIsolated()`, and state carried off the loop is wrapped in `NIOLoopBound` or `NIOLoopBoundBox`. These check the current thread at the point of use, in release builds too. A forgotten hop traps at once, independent of timing. The check costs one thread-local comparison, about what `whenComplete` already does.

The prototype proved both. With the #352 fix removed, the build warned at the capture, and the gate failed on that warning. With `assumeIsolated()` and no hop, `pm-sim direct-response-loop-confinement` trapped in 3 of 3 debug and 3 of 3 release runs.

**What this does not cover.** The ByteBuffer entries in `.tsan-suppressions` are a separate matter. They are TSan's blindness to copy-on-write reference counting, not a handler race, and they stay (0054, 0055).

## Steering rules

When a unit hits a case the plan did not foresee, apply these in order:

1. **Prefer removing a crossing to checking it.** After 0055, many relays have both channels on one loop. Where that holds, delete the hops, futures and buffering that existed for two loops, and assert the shared loop once. The upgrade splice is the model case.
2. **Build a handler on the loop that runs it.** Never construct a handler on one thread and `addHandler(_:)` it onto a channel on another. Use `ChannelPipeline.addHandler(building:)` (`Sources/ProxyKernel/Support/LoopConfinedHandler.swift`), or `syncOperations` when already on the loop.
3. **Hop, then assume.** A callback that touches handler state is `.hop(to: owningLoop).assumeIsolated().whenComplete { … }`. The gate fails on an `assumeIsolated()` with no `.hop(to:)` directly before it, because a trap ends the app and leaves the Mac with no network (0056, Consequences). An exception, such as a future created on that loop in the same function, is counted in `UNHOPPED_ASSUMES` with a reason a reviewer accepted.
4. **Carry with `NIOLoopBound`, never `nonisolated(unsafe)`.** Off-loop work such as Kerberos, NTLM or PAC evaluation captures `NIOLoopBound(handler, eventLoop:)` and reads `.value` only inside `eventLoop.execute`. Use `context.loopBound` for the context.
5. **Make values `Sendable`, not handlers.** A value that has to cross, such as an authenticator or a config snapshot, should be `Sendable` in its own right. If it cannot be, wrap it in `NIOLoopBoundBox` on the loop that owns it.
6. **Never silence the gate.** Don't add an allowlist entry, mark a type `@unchecked Sendable`, or add `@preconcurrency import NIOCore` to quiet a warning. If a case truly needs one, it is an owner decision. Record it in 0056 before merging.
7. **A trap in pm-sim is a finding, not a regression of the conversion.** It means the old code relied on a convention, such as a future that happened to be on the right loop. Fix the hop. Do not remove the `assumeIsolated()`.

## Where the hard parts are, and their intended designs

### `HTTPExchangeHandler` in `ConnectionPool.swift`

Pooling stays, and so does reuse across loops. The current code is correct; it is just unchecked, in three places:

- **Construction.** `performStreamingExchange` and `performBufferedExchange` build the handler on the caller's thread, then `addHandler(handler)` it onto a pooled connection that may live on another loop. Then `flatMap { handler.start() }` calls into it. The handler crosses threads before it ever runs, which is why it claims `Sendable`. Intended design: `connection.channel.pipeline.addHandler(building: { HTTPExchangeHandler(...) })`, with `start()` called from the handler's own `handlerAdded`, or in the same turn on the connection's loop. The handler then never leaves its loop.
- **Off-loop auth.** `start()` and the 407 path run the authenticator in a `Task`, which reaches Kerberos and NTLM, and come back with `eventLoop.execute { handler.authenticator = auth; handler.sendRequest(...) }`. The shape is right. The handler and `ctx` cross through `nonisolated(unsafe)`, so a missing `execute` would compile. Intended design: the Task captures `NIOLoopBound(self, eventLoop:)` and `context.loopBound`, and touches them only inside `execute`. The authenticator and its provider become `Sendable`; `ProxyAuthenticator` is a per-connection stateful class, so check whether it needs `NIOLoopBoundBox` instead. Keep the rule in `Sources/ProxyKernel/AGENTS.md`: one authenticator per handshake, never a fresh one on a later 407.
- **Streaming to the client.** Writes to a `clientChannel` on another loop are thread-safe NIO calls. Their completions already hop back (cc3a4d3). They gain `assumeIsolated()`. No design change.

### `RawConnectHandshakeHandler` and `CONNECTCoordinator.attachRelay` in `CONNECTHandler.swift`

The handler has the same off-loop auth as the exchange handler, and the same fix applies. `attachRelay` and `makeTunnelRelay` take finished handlers as `any ChannelHandler & Sendable`. They become builders, closures that construct the relay on the channel's loop. They are the entry for SOCKS5, port tunnels, the transparent proxy and pm-sim, so the signature change is one unit (unit 3).

### `HTTPUpgradeResponseRelay` and `DirectTunnelRelay` in `HTTPProxyHandler.swift`

The upgrade splice was written for two loops. On the origin's `101`, it chains ten futures with hops between the upstream and client pipelines. The surgery spans several turns, so bytes can arrive in the middle. That is why `DirectTunnelRelay` has a paused mode with a 1 MiB buffer, and why the chain ends by calling `resumeForwarding()` on another handler.

0055 removed the premise. A WebSocket upgrade dials direct through `directConnectWithFallback(clientEL:)`, so the origin channel is on the client's loop. Intended design: a synchronous splice in one loop turn, with `syncOperations`:

1. Splice on the `101`'s `.end`, not its `.head`, so the response decoder has emitted every typed part. This also removes today's "defer one tick" step.
2. Upstream pipeline: remove the relay handler, the response decoder and the request encoder, and add a raw `DirectTunnelRelay`.
3. Write and flush the sanitized `101` to the client.
4. Client pipeline: remove the server handler, the encoder and the expect-continue handler, add a raw `DirectTunnelRelay`, then remove the decoder last.

No read can interleave, because both channels' reads run on this thread and it is busy. The paused mode, its buffer, `resumeForwarding()` and the hops all go. An assertion that the two channels share a loop guards the premise.

Unverified, and to prove first with the existing upgrade pm-sim scenarios: NIO's HTTP decoders, removed synchronously with `.forwardBytes`, deliver their leftover bytes inline to the next handler before `removeHandler` returns. If they do not, keep the ordering rule in today's comment and settle the last step with one checked future, not a paused relay.

`HTTPProxyHandler` itself has the most unsafe context bindings, 8. Most are connect and PAC completions, which follow rules 2 and 3.

## The migration

Each unit ends with the same check:
- its entries removed from the gate's allowlists;
- a clean-build log with no kernel `Sendable` warnings;
- `pm-sim all` passing;
- the ThreadSanitizer soak green.

| Unit | Scope | Notes |
| --- | --- | --- |
| 1 | The gate and `DirectHTTPResponseForwarder` | `scripts/check-handler-isolation.py` in CI, in both modes, and `addHandler(building:)`. No behaviour change. Every later unit depends on it. |
| 2 | Leaf handlers with no state shared across loops | `TunnelDNSHandler`, `HTTPResponseClientWritabilityObserver`, `ClientIPFilter`, `UpstreamProxyProbeHandler`, the DNS forwarder handlers. |
| 3 | Relay builders | `attachRelay` and `makeTunnelRelay` take builders, then `TunnelRelayHandler`, `TunnelPeerRelay`, `SOCKSTunnelRelay` and `DirectTunnelRelay` convert. |
| 4 | Client-side handlers with connect completions | `SNIInterceptHandler`, `SOCKS5Handler`, `ProxiedTunnelClientHandler`, `DirectTunnelClientHandler`. Five completions here and in unit 5 have no hop today and rely on the future's loop: `HTTPProxyHandler.swift` PAC decision and connect paths, `SOCKS5Server.swift` connect paths and `TunnelForwarder.swift`'s direct connect. |
| 5 | `HTTPProxyHandler` and the synchronous upgrade splice | The upgrade splice follows the design above. |
| 6 | `RawConnectHandshakeHandler` | Off-loop auth through `NIOLoopBound`. |
| 7 | `HTTPExchangeHandler` | Built on the connection's loop, and off-loop auth through `NIOLoopBound`. |
| 8 | Delete both allowlists | The gate becomes absolute. |

The prototype measured the size by removing every marker at once: 19 errors and 122 warnings across 11 files, with no NIO API missing. That is a lower bound, because the compiler stopped before region-isolation checking. Its classification, about three quarters mechanical, was read from the call sites, not compiled.

## Gate blind spots

From the check's own header, and accepted:
- It does not recognise a handler that conforms through a typealias or a local protocol.
- It does not see a `nonisolated(unsafe)` binding with an unrelated name and a computed initialiser.
- Build-log mode needs a clean build, because an incremental build does not repeat warnings for unchanged files. The canary in `Support/HandlerIsolationCanary.swift` turns that into a failure: its warning must be in the log.

Review covers these. If one is used to slip a crossing past the gate, treat it as rule 6.
