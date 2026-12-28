// SPDX-License-Identifier: Apache-2.0
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import XCTest
@testable import ProxyKernel

final class TransparentRelaySetupTests: XCTestCase {
    private enum FixtureError: Error { case unavailable }

    private struct Resolver: OriginResolving {
        let answer: EventLoopFuture<SocketAddress>
        let calls = NIOLockedValueBox(0)

        func resolveOrigin(host: String, port: Int, on eventLoop: EventLoop) -> EventLoopFuture<SocketAddress> {
            XCTAssertEqual(host, "stream.test", "DIRECT must resolve the name from the original ClientHello (#436)")
            XCTAssertEqual(port, 443)
            calls.withLockedValue { $0 += 1 }
            return answer
        }
    }

    /// Keep the remote half mid-installation until the test finishes the CONNECT handoff.
    private final class Handshake: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = ByteBuffer
        var release: (() -> Void)?

        func removeHandler(context: ChannelHandlerContext, removalToken: ChannelHandlerContext.RemovalToken) {
            release = { context.leavePipeline(removalToken: removalToken) }
        }
    }

    private final class Fixture {
        let loop = EmbeddedEventLoop()
        let client: EmbeddedChannel
        let remote: EmbeddedChannel
        let events = RuntimeEventLog(capacity: 8)
        let hello = ClientHelloFixture.bytes(hostname: "stream.test")
        let lookup: EventLoopPromise<SocketAddress>?
        let address: SocketAddress
        let resolver: Resolver
        var origin: EventLoopPromise<Channel>?
        var tunnel: EventLoopPromise<SNIInterceptHandler.Tunnel>?

        init(direct: Bool, holdLookup: Bool = false) throws {
            client = EmbeddedChannel(loop: loop)
            remote = EmbeddedChannel(loop: loop)
            address = try SocketAddress(ipAddress: "127.0.0.1", port: 1234)
            lookup = holdLookup ? loop.makePromise(of: SocketAddress.self) : nil
            resolver = Resolver(answer: lookup?.futureResult ?? loop.makeSucceededFuture(address))
            try client.connect(to: address).wait()
            try remote.connect(to: address).wait()

            let logger = DiscardingLogSink()
            let record: @Sendable (RuntimeEvent) -> Void = { [events] in events.append($0) }
            let pool = ConnectionPool(group: loop, logger: logger, configProvider: { ProxyConfig() },
                                      authenticatorProvider: { _ in throw FixtureError.unavailable })
            try client.pipeline.syncOperations.addHandler(SNIInterceptHandler(
                connectTunnel: { [unowned self] target, channel in
                    XCTAssertEqual(target, "stream.test:443")
                    XCTAssertTrue(channel === client)
                    XCTAssertNil(tunnel, "one ClientHello must start only one CONNECT (#436)")
                    let dial = loop.makePromise(of: SNIInterceptHandler.Tunnel.self)
                    tunnel = dial
                    return dial.futureResult
                },
                connectOrigin: { [unowned self] destination, eventLoop in
                    XCTAssertEqual(destination, address)
                    XCTAssertTrue(eventLoop === loop)
                    XCTAssertNil(origin, "one intercepted client must start only one DIRECT dial (#436)")
                    let dial = loop.makePromise(of: Channel.self)
                    origin = dial
                    return dial.futureResult
                },
                connectionPool: pool, logger: logger, originResolver: resolver,
                directModeProvider: { direct ? .vpnDisconnected : .none }, strictModeProvider: { false },
                gatewayModeProvider: { false }, eventSink: record,
                tunnelFailureReporter: TunnelFailureReporter(logger: logger, eventSink: record)
            ))
        }

        func send(_ bytes: [UInt8]) throws {
            try client.writeInbound(ByteBuffer(bytes: bytes))
            XCTAssertNil(try client.readInbound(as: ByteBuffer.self), "a client read fell off the pipeline before relay setup (#436)")
        }

        func expectRemote(_ bytes: [UInt8]) throws {
            let buffer = try XCTUnwrap(remote.readOutbound(as: ByteBuffer.self))
            XCTAssertEqual(Array(buffer.readableBytesView), bytes, "transparent relay lost or reordered client bytes (#436)")
            XCTAssertNil(try remote.readOutbound(as: ByteBuffer.self), "transparent relay replayed client bytes twice (#436)")
        }

        // EmbeddedChannel.getOption(.autoRead) always returns true. Inspect the actual option writes.
        var autoRead: Bool? {
            client.options.first { $0.option is ChannelOptions.Types.AutoReadOption }?.value as? Bool
        }

        func finish() {
            XCTAssertNoThrow(try client.finish(acceptAlreadyClosed: true))
            XCTAssertNoThrow(try remote.finish(acceptAlreadyClosed: true))
        }
    }

    func testIncompleteHelloClosesAtThePeekLimitOrTheDeadlineWithoutDialing() throws {
        for atLimit in [false, true] {
            let f = try Fixture(direct: true)
            defer { f.finish() }
            if atLimit {
                try f.send([UInt8](repeating: 0, count: SNIParser.maxPeekBytes))
                XCTAssertEqual(f.events.events.map(\.event), ["transparent_proxy.buffer_limit"])
            } else {
                try f.send(Array(f.hello.dropLast()))
                XCTAssertTrue(f.client.isActive)
                f.loop.advanceTime(by: .seconds(10))
            }
            XCTAssertFalse(f.client.isActive)
            XCTAssertEqual(f.resolver.calls.withLockedValue { $0 }, 0)
        }
    }

    func testDirectHoldsReadsThroughLookupAndDialAndReplaysOriginalRecordsOnce() throws {
        let f = try Fixture(direct: true, holdLookup: true)
        defer { f.finish() }
        let first = ClientHelloFixture.record(f.hello[5..<7])
        let second = ClientHelloFixture.record(f.hello[7...])
        try f.send(first)
        try f.send(Array(second.prefix(3)))
        XCTAssertEqual(f.resolver.calls.withLockedValue { $0 }, 0)
        try f.send(Array(second.dropFirst(3)))
        try f.send([1, 2, 3])
        f.loop.advanceTime(by: .seconds(10))
        XCTAssertTrue(f.client.isActive, "the SNI deadline ended when the name was found (#436)")
        XCTAssertNil(f.origin)
        try XCTUnwrap(f.lookup).succeed(f.address)
        try f.send([4, 5])
        try XCTUnwrap(f.origin).succeed(f.remote)
        try f.expectRemote(first + second + [1, 2, 3, 4, 5])
        try f.send([6, 7])
        try f.expectRemote([6, 7])
        XCTAssertEqual(f.resolver.calls.withLockedValue { $0 }, 1)
    }

    func testConnectHoldsReadsThroughBothRelayInstallations() throws {
        let f = try Fixture(direct: false)
        defer { f.finish() }
        let handshake = Handshake()
        try f.remote.pipeline.syncOperations.addHandler(handshake, name: "rawConnectHandshake")
        try f.send(f.hello + [1])
        try f.send([2, 3])
        try XCTUnwrap(f.tunnel).succeed((f.remote, "proxy.test:8080", nil))
        try f.send([4, 5])
        XCTAssertNil(try f.remote.readOutbound(as: ByteBuffer.self), "the remote half is still installing (#436)")
        try XCTUnwrap(handshake.release)()
        handshake.release = nil
        try f.expectRemote(f.hello + [1, 2, 3, 4, 5])
        try f.send([6])
        try f.expectRemote([6])
        XCTAssertEqual(f.resolver.calls.withLockedValue { $0 }, 0)
    }

    func testFallbackKeepsBytesFromBothAttempts() throws {
        let f = try Fixture(direct: false)
        defer { f.finish() }
        try f.send(f.hello)
        try f.send([1, 2])
        try XCTUnwrap(f.tunnel).fail(FixtureError.unavailable)
        try f.send([3, 4])
        try XCTUnwrap(f.origin).succeed(f.remote)
        try f.expectRemote(f.hello + [1, 2, 3, 4])
        XCTAssertEqual(f.events.events.map(\.event), ["transparent_proxy.direct_fallback"])
    }

    func testReadBurstIsBoundedAndResumptionHonoursRemoteWritability() throws {
        for writable in [true, false] {
            let f = try Fixture(direct: true)
            defer { f.finish() }
            let early = f.hello + [UInt8](repeating: 1, count: SNIParser.maxPeekBytes - f.hello.count)
            try f.send(early)
            XCTAssertEqual(f.autoRead, false, "pause before another read burst can start (#436)")
            let burst = [UInt8](repeating: 2, count: SNIInterceptHandler.maxPendingBytes - early.count)
            try f.send(burst)
            f.remote.isWritable = writable
            try XCTUnwrap(f.origin).succeed(f.remote)
            try f.expectRemote(early + burst)
            XCTAssertEqual(f.autoRead, writable, "replay must respect relay backpressure (#436)")
            if !writable {
                f.remote.isWritable = true
                f.remote.pipeline.fireChannelWritabilityChanged()
                XCTAssertEqual(f.autoRead, true, "the drained remote must restart client reads (#436)")
            }
        }
    }

    func testBurstPastTheLimitClosesBothEndsAndReportsOnce() throws {
        let f = try Fixture(direct: true)
        defer { f.finish() }
        try f.send(f.hello)
        try f.send([UInt8](repeating: 3, count: SNIInterceptHandler.maxPendingBytes - f.hello.count))
        XCTAssertTrue(f.client.isActive, "the current read burst still fits at the exact limit (#436)")
        try f.send([4])
        XCTAssertFalse(f.client.isActive, "close on the first byte over the pending limit to bound relay setup (#436)")
        try XCTUnwrap(f.origin).succeed(f.remote)
        XCTAssertFalse(f.remote.isActive, "a late DIRECT socket must not survive client closure (#436)")
        XCTAssertNil(try f.remote.readOutbound(as: ByteBuffer.self))
        XCTAssertEqual(f.events.events.map(\.event), ["transparent_proxy.buffer_limit"], "overflow must have one visible cause (#436)")
    }

    func testDisconnectDuringLookupPreventsDial() throws {
        let f = try Fixture(direct: true, holdLookup: true)
        defer { f.finish() }
        try f.send(f.hello)
        XCTAssertEqual(f.resolver.calls.withLockedValue { $0 }, 1)
        try f.client.close().wait()
        try XCTUnwrap(f.lookup).succeed(f.address)
        XCTAssertNil(f.origin, "a successful late lookup started a dial for a departed client (#436)")
        XCTAssertTrue(f.events.events.isEmpty)
    }

    func testDisconnectDuringConnectPreventsFallbackAndClosesLateSuccess() throws {
        for success in [true, false] {
            let f = try Fixture(direct: false)
            defer { f.finish() }
            try f.send(f.hello)
            try f.client.close().wait()
            let tunnel = try XCTUnwrap(f.tunnel)
            if success {
                tunnel.succeed((f.remote, "proxy.test:8080", nil))
                XCTAssertFalse(f.remote.isActive)
            } else {
                tunnel.fail(FixtureError.unavailable)
            }
            XCTAssertEqual(f.resolver.calls.withLockedValue { $0 }, 0, "client left before fallback (#436)")
            XCTAssertTrue(f.events.events.isEmpty)
        }
    }

    func testClosedRemoteSetupReportsRemoteAndClosesClient() throws {
        let f = try Fixture(direct: true)
        defer { f.finish() }
        try f.send(f.hello)
        try f.remote.close().wait()
        try XCTUnwrap(f.origin).succeed(f.remote)
        XCTAssertFalse(f.client.isActive)
        XCTAssertFalse(f.remote.isActive)
        XCTAssertEqual(f.events.events.count, 1)
        XCTAssertTrue(f.events.events.first?.detail?.contains("side=remote") == true)
        XCTAssertTrue(f.events.events.first?.detail?.contains("operation=setup") == true)
    }
}
