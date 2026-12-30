// SPDX-License-Identifier: Apache-2.0
import NIOCore

extension Channel {
    /// Debug check for the point where a client channel takes the upstream channel dialed for it. Every such dial
    /// is pinned to the client's loop, so the pair's handlers and buffers stay on one loop and need no hop between
    /// them; a dial that lands on another loop trips this.
    ///
    /// Not for a pooled connection: the pool reuses an idle one from another loop rather than dial a new one.
    func assertDialed(on clientLoop: EventLoop, file: StaticString = #fileID, line: UInt = #line) {
        assert(eventLoop === clientLoop, Self.offLoopDial, file: file, line: line)
    }

    private static var offLoopDial: String {
        """
        An upstream channel was dialed off its client's event loop.
          fix: dial with ClientBootstrap(group: clientLoop), or pass the client's channel as `for:` to \
        CONNECTCoordinator.connectUpstreamTunnel, or its loop to ConnectionPool.makeDedicatedTunnelConnection.
          why: a relay whose two channels share a loop needs no hop between its handlers and hands no buffer to another \
        thread; a missed hop between loops was the cc3a4d3 and #352 races.
          see: docs/decisions/0055-upstream-channels-on-the-client-loop.md; Sources/ProxyKernel/AGENTS.md (Event loop and connections).
        """
    }
}
