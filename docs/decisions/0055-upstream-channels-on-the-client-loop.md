# 0055: Dial each upstream channel on its client's event loop

- Date: 2026-12-08
- Decision: accepted (owner, 2026-12-08, #363)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

Upstream channels were dialed on whichever loop of the shared event loop group came next, not on the loop of the client channel they serve. The two channels of a relay then lived on different loops, so every buffer and every completion between them crossed loops and each crossing needed its own `.hop(to:)`.

Observed:

- Those hops kept being missed. cc3a4d3 fixed one in the pool's streamed finish (#41). #352 fixed the same race in `DirectHTTPResponseForwarder`, which had failed the sanitizer soak unnoticed for two weeks.
- An unsuppressed `pm-sim all` under ThreadSanitizer on Swift 6.4.2 reported three `ByteBuffer._Storage.reallocStorage` races before this change. In two, the other thread was a second event loop writing the buffer to a socket. In one, it was `NonBlockingFileIO`'s thread pool writing a spooled request body to disk.
- [Decision 0054](0054-suppress-the-continuation-handoff-report.md) named pinning as the follow-up that could remove the ByteBuffer entries from `.tsan-suppressions`.

A new connection to a corporate proxy costs an NTLM or Kerberos handshake. The owner asked that the pool never dial where it could reuse, and never hold more connections than before.

## Decision

- Every dial made for a client channel runs on that channel's event loop: the direct dials of the HTTP handler, the SOCKS5 handler and the direct tunnel, and through `CONNECTCoordinator.connectUpstreamTunnel(target:on:)` every dedicated CONNECT tunnel. The handlers no longer hold the event loop group, so they have no other loop to dial on.
- `ConnectionPool` takes the client's loop as a preference for a streamed exchange. In order: an idle connection for that upstream on that loop; otherwise any idle connection for that upstream, most recently released first; otherwise a new connection, dialed on that loop. An exchange with no client channel (a health check, a buffered exchange) dials on any loop of the group, as before.
- `prewarmConnections` dials on the group's loops in turn.
- Probes with no client channel stay on the group: `DirectConnectDetector` closes the channel it connected without reading from it, and `UpstreamProber` gives its channel one handler that completes a lock-guarded result.
- The ByteBuffer entries stay in `.tsan-suppressions`. Two hand-offs still produce the report: the pool's reuse of a connection on another loop, and the spooled body write.

## Alternatives

- **Dial a new connection whenever no idle one is on the client's loop.** Rejected: it removes the last loop crossing in the pool, and it costs the upstream a handshake each time and raises the connection count.
- **One idle list per loop.** Not chosen: the second step needs the most recently released connection across loops, which per-loop lists do not keep. One list per upstream, scanned from its end for the client's loop, is bounded by `maxConnections` because only pool members are idle.
- **A `RuntimeEvent` for each reuse across loops.** Not added: on a machine with several loops it would fire for a large share of pooled requests and report nothing an operator can act on.
- **Copy each body chunk before the spool write.** Not done here: it is a change to the spool, not to where channels live. Tried and not committed, it removed the remaining simulator report at the cost of one copy per spooled chunk.

## Consequences

- A relay dialed for its client has both channels on one loop, so a missed hop between them can no longer race.
- Neither the connection count nor the handshake count rises: the pool dials only where it dialed before. `maxConnections`, the idle expiry, VPN retirement and upstream selection are unchanged.
- Each loop now carries both halves of its relays. Clients are spread over the loops by the listener, so upstream sockets follow the same spread.
- A pooled exchange can still cross loops, so its hops stay, and so do the suppression entries with their blind spot.

## Invariants and verification

- A channel dialed for a client is on the client's loop. `Channel.assertDialed(on:)` checks it in debug builds where each such pair is joined. With a direct dial put back on the group, `pm-sim connect-early-direct`, `forced-proxy-precedence` and `tunnel-direct-loop-pairing` each trap.
- The pool's order holds: same loop, then any idle, then a dial on the client's loop. `pm-sim pool-client-loop-pairing` and `UpstreamLoopPinningTests` read the connection each exchange used from the upstream's side of the wire.
- Disproved by a pooled exchange that dials while a connection for its upstream is idle, or by a ThreadSanitizer report whose two stacks are event loops of one freshly dialed relay.

## Implementation evidence

[`ConnectionPool.swift`](../../Sources/ProxyKernel/Proxy/ConnectionPool.swift) holds the acquisition order and the pinned dial, [`CONNECTHandler.swift`](../../Sources/ProxyKernel/Proxy/CONNECTHandler.swift) the tunnel's client loop, and [`UpstreamLoopPairing.swift`](../../Sources/ProxyKernel/Proxy/UpstreamLoopPairing.swift) the debug check. [`PoolLoopPairingScenarios.swift`](../../Sources/pm-sim/PoolLoopPairingScenarios.swift) and [`UpstreamLoopPinningTests.swift`](../../Tests/ConduitTests/UpstreamLoopPinningTests.swift) cover the order; the scenario fails on its dial and preference assertions with the preference removed. [`TunnelLoopPairingScenarios.swift`](../../Sources/pm-sim/TunnelLoopPairingScenarios.swift) drives a direct tunnel under the debug check.

With only `race:EventLoopFuture.get()` suppressed, `pm-sim all` under ThreadSanitizer (Swift 6.4.2, `SWIFTNIO_STRICT=1`) reported one race in each of two runs after this change, against three before it. Both were the spooled body write in [`HTTPRequestBody.swift`](../../Sources/ProxyKernel/Proxy/HTTPRequestBody.swift); no report had a second event loop on its other stack. `pm-sim request-body-spool` alone reported it in 3 of 3 runs. With an uncommitted copy of each chunk before that write, the scenario reported nothing in 5 of 5 runs and `pm-sim all` nothing in 2 of 2.

Under Xcode 26.6 in CI, the sanitizer soak ran the unit tests and pm-sim under ThreadSanitizer with no race reported: on the branch in [run 48115669723](https://github.com/srps/Conduit/actions/runs/48115669723), and on main at f5f9894 in [run 48149002219](https://github.com/srps/Conduit/actions/runs/48149002219). A first attempt of each failed on a flaky test without a race report (#356 and #355), and passed on rerun.

Does not prove: that a reuse across loops never produces the report in the simulator, since the runs are a small sample.

## Open questions

- Whether to copy spooled body chunks. The simulator job would then run clean without the ByteBuffer entries; whether the unit-test job would is not known.
