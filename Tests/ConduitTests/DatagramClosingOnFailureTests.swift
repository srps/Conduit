// SPDX-License-Identifier: Apache-2.0
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import XCTest

/// Pins how NIO cleans up a `DatagramBootstrap` channel whose connect or bind fails (#376). The forwarder's internal-server query
/// relies on the future-returning `connect` closing a channel whose connect failed, while the future-returning `bind` does not close
/// one whose bind failed, which is why binds go through `bindClosingOnFailure` (#348). Neither form closes a channel whose initializer
/// failed; the forwarder's only adds a handler.
final class DatagramClosingOnFailureTests: XCTestCase {
    private final class TrackedHandler: ChannelInboundHandler, Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        let channel = NIOLockedValueBox<Channel?>(nil)

        func handlerAdded(context: ChannelHandlerContext) {
            channel.withLockedValue { $0 = context.channel }
        }
    }

    /// A UDP connect to port 0 fails with EADDRNOTAVAIL after the channel is registered. If this fails after a NIO upgrade, route
    /// `LocalDNSForwarder`'s internal-server query through a closing-on-failure connect, as `bindClosingOnFailure` does for binds.
    func testAFailedConnectKeepsNothingItBuilt() async throws {
        weak var released: TrackedHandler?
        do {
            let handler = TrackedHandler()
            released = handler
            do {
                let connected = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .channelInitializer { channel in channel.pipeline.addHandler(handler) }
                    .connect(host: "127.0.0.1", port: 0)
                    .get()
                await connected.closeForTest()
                XCTFail("a UDP connect to port 0 must fail")
            } catch {
                XCTAssertEqual((error as? IOError)?.errnoCode, EADDRNOTAVAIL, "\(error)")
            }
        }
        try await awaitRelease("the failed connect's handler") { released == nil }
    }

    /// The future-returning `bind` leaves the channel of a failed bind open: the leak `bindClosingOnFailure` closes. This keeps the
    /// connect check above honest, since the same tracking does see a held channel.
    func testAFailedFutureBindStillHoldsItsChannel() async throws {
        let held = try HeldUDPPort()
        let handler = TrackedHandler()
        do {
            _ = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelInitializer { channel in channel.pipeline.addHandler(handler) }
                .bind(host: "127.0.0.1", port: held.port)
                .get()
            XCTFail("the bind on a held UDP port must fail")
        } catch {
            XCTAssertEqual((error as? IOError)?.errnoCode, EADDRINUSE, "\(error)")
        }
        let channel = try XCTUnwrap(handler.channel.withLockedValue { $0 }, "the initializer added the handler")
        let closed = NIOLockedValueBox(false)
        channel.closeFuture.whenComplete { _ in closed.withLockedValue { $0 = true } }
        // Two turns of the channel's loop: a close NIO had started would have completed its future by then.
        try await channel.eventLoop.submit {}.get()
        try await channel.eventLoop.submit {}.get()
        XCTAssertFalse(
            closed.withLockedValue { $0 },
            "NIO now closes a channel whose future-returning bind failed; if so, `bindClosingOnFailure` is no longer needed (#348)"
        )
        await channel.closeForTest()
        withExtendedLifetime(held) {}
    }
}
