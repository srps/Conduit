// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOPosix
import XCTest
@testable import ProxyKernel

final class StreamingExchangeTests: XCTestCase {

    // MARK: - StreamingExchangeResult type

    func testStreamingExchangeResultStoresUpstream() {
        let proxy = UpstreamProxy(name: "Test", host: "proxy.example.com", port: 8080, priority: 0)
        let result = StreamingExchangeResult(upstream: proxy, keepAlive: true)
        XCTAssertEqual(result.upstream.host, "proxy.example.com")
        XCTAssertTrue(result.keepAlive)
    }

    func testStreamingExchangeResultKeepAliveFalse() {
        let proxy = UpstreamProxy(name: "Test", host: "proxy.example.com", port: 8080, priority: 0)
        let result = StreamingExchangeResult(upstream: proxy, keepAlive: false)
        XCTAssertFalse(result.keepAlive)
    }

    // MARK: - Pool exhaustion error

    func testPoolExhaustedError() {
        let error = ConnectionPoolError.poolExhausted
        XCTAssertEqual(error.errorDescription, "Maximum upstream connections reached.")
    }

    func testPoolExhaustedClassifier() {
        XCTAssertTrue(ConnectionPoolError.isPoolExhausted(ConnectionPoolError.poolExhausted))
        XCTAssertTrue(ConnectionPoolError.isLocalNonUpstreamFailure(ConnectionPoolError.poolExhausted))
        XCTAssertFalse(ConnectionPoolError.isPoolExhausted(ConnectionPoolError.upstreamResponseTimedOut))
    }

    func testRetirementStaysLocalEvenWhenTheClientNeedsAnInterruptedStream() {
        for started in [false, true] {
            let error = ConnectionPoolError.exchangeRetired(responseStarted: started)
            XCTAssertTrue(ConnectionPoolError.isLocalNonUpstreamFailure(error), "a local close must spare the breaker (#432)")
            XCTAssertEqual(ConnectionPoolError.isStreamingResponseInterrupted(error), started)
            XCTAssertEqual(HTTPProxyHandler.upstreamPathFailureClass(error), .local)
            XCTAssertFalse(HTTPProxyHandler.strictHintApplies(to: error))
            XCTAssertNil(HTTPProxyHandler.upstreamFailureReport("upstream.exchange_failed", level: .warning, for: error).event)
        }
        XCTAssertFalse(ConnectionPoolError.isLocalNonUpstreamFailure(ConnectionPoolError.streamingResponseInterrupted))
    }

    func testAllConnectionPoolErrorsHaveDescriptions() {
        let errors: [ConnectionPoolError] = [
            .noUpstreamsConfigured,
            .authenticationUnavailable,
            .authenticationRejected,
            .invalidResponse,
            .poolExhausted,
            .bodyTooLargeForReplay,
            .authHandshakeLimitExceeded,
            .streamingResponseInterrupted,
            .exchangeRetired(responseStarted: true),
            .upstreamResponseTimedOut,
            .upstreamReturnedStatus(503, target: "example.com:443")
        ]
        for error in errors {
            XCTAssertNotNil(error.errorDescription, "Missing description for \(error)")
            XCTAssertFalse(error.errorDescription!.isEmpty)
        }
    }

    // MARK: - Streaming exchange requires upstreams

    @MainActor
    func testStreamingExchangeFailsWithNoUpstreams() async throws {
        let logger = DiscardingLogSink()
        let group = MultiThreadedEventLoopGroup.singleton

        var config = ProxyConfig.testFixture()
        config.upstreams = []

        let pool = ConnectionPool(
            group: group,
            logger: logger,
            configProvider: { config },
            authenticatorProvider: { _ in throw CredentialManagerError.missingCredentials }
        )

        // The exchange writes to its client from the upstream's loop: the
        // client needs a thread-safe loop.
        let clientChannel = NIOAsyncTestingChannel()
        finishAtTearDown(clientChannel)

        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "http://example.com/")
        do {
            _ = try await pool.streamingExchange(head: head, body: nil, clientChannel: clientChannel).get()
            XCTFail("Should have thrown noUpstreamsConfigured")
        } catch {
            // Expected
        }
        let leftOvers = try await clientChannel.finish()
        XCTAssertTrue(leftOvers.isClean, "a failed exchange writes nothing to the client")
    }

    // MARK: - Buffered exchange still works (health check regression)

    @MainActor
    func testBufferedExchangeStillExists() async {
        let logger = DiscardingLogSink()
        let group = MultiThreadedEventLoopGroup.singleton

        var config = ProxyConfig.testFixture()
        config.upstreams = []

        let pool = ConnectionPool(
            group: group,
            logger: logger,
            configProvider: { config },
            authenticatorProvider: { _ in throw CredentialManagerError.missingCredentials }
        )

        let head = HTTPRequestHead(version: .http1_1, method: .HEAD, uri: "http://example.com/")
        do {
            _ = try await pool.exchange(head: head, body: nil).get()
            XCTFail("Should have thrown noUpstreamsConfigured")
        } catch {
            // Expected - the important thing is exchange() still compiles and works
        }
    }

    // MARK: - Max connections config

    func testMaxConnectionsDefaultValue() {
        let config = ProxyConfig.testFixture()
        XCTAssertEqual(config.maxConnections, 5000)
    }

    // MARK: - DirectHTTPResponseForwarder

    /// The HTTP decoder can emit a final part from inside close(). An
    /// upstream reset must win that race, while clean EOF is the delimiter.
    func testDirectResponseDecoderCannotTurnAResetIntoSuccess() throws {
        enum Finish: CaseIterable { case cleanEOF, reset, short, complete }
        for finish in Finish.allCases {
            let loop = EmbeddedEventLoop()
            let client = EmbeddedChannel(loop: loop)
            let origin = EmbeddedChannel(loop: loop)
            defer {
                XCTAssertNoThrow(try client.finish(acceptAlreadyClosed: true))
                XCTAssertNoThrow(try origin.finish(acceptAlreadyClosed: true))
            }
            try client.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
            try origin.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 2)).wait()
            try client.pipeline.syncOperations.addHandler(HTTPResponseEncoder())
            try origin.pipeline.syncOperations.addHandler(HTTPRequestEncoder())
            try origin.pipeline.syncOperations.addHandler(ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes)))
            var completions = 0
            var errors: [Error] = []
            let forwarder = DirectHTTPResponseForwarder(
                clientChannel: client,
                onComplete: { completions += 1 },
                onError: { errors.append($0) }
            )
            try origin.pipeline.syncOperations.addHandler(forwarder)
            let request = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: ["Host": "origin.test"])
            try origin.writeOutbound(HTTPClientRequestPart.head(request))
            try origin.writeOutbound(HTTPClientRequestPart.end(nil))
            let framing = switch finish {
            case .short: "Content-Length: 9"
            case .complete: "Content-Length: 5"
            default: "Connection: close"
            }
            try origin.writeInbound(ByteBuffer(string: "HTTP/1.1 200 OK\r\n\(framing)\r\n\r\nhello"))
            if finish == .reset || finish == .complete {
                origin.pipeline.fireErrorCaught(IOError(errnoCode: ECONNRESET, reason: "read"))
            } else {
                try origin.close().wait()
            }
            loop.run()
            var wire = ""
            while let buffer: ByteBuffer = try client.readOutbound() { wire += String(buffer: buffer) }
            let success = finish == .cleanEOF || finish == .complete
            XCTAssertTrue(wire.contains("hello"), "\(finish) must exercise an already streaming response")
            XCTAssertEqual(wire.hasSuffix("\r\n0\r\n\r\n"), finish == .cleanEOF, "unexpected final chunk for \(finish) (#432)")
            XCTAssertEqual(completions, success ? 1 : 0, "\(finish)")
            XCTAssertEqual(errors.count, success ? 0 : 1, "\(finish)")
            XCTAssertEqual(client.isActive, success, "\(finish)")
            if !success {
                let interruption = try XCTUnwrap(errors.first as? DirectHTTPResponseForwarder.ResponseCutShort)
                if finish == .reset { XCTAssertEqual((interruption.underlying as? IOError)?.errnoCode, ECONNRESET) }
            }
        }
    }

    func testLiveClientReleasesEachDirectResponseObserverAndOrigin() throws {
        let loop = EmbeddedEventLoop()
        let client = EmbeddedChannel(loop: loop)
        defer { XCTAssertNoThrow(try client.finish()) }
        try client.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        let pipeline = client.pipeline.syncOperations
        let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: ["Content-Length": "2"])
        for request in 1...8 {
            weak var previous: EmbeddedChannel?
            do {
                let origin = EmbeddedChannel(loop: loop)
                previous = origin
                defer { XCTAssertNoThrow(try origin.finish()) }
                var completed = 0
                try origin.pipeline.syncOperations.addHandler(DirectHTTPResponseForwarder(
                    clientChannel: client, onComplete: { completed += 1 }, onError: { XCTFail("DIRECT failed: \($0)") }
                ))
                _ = try pipeline.handler(type: HTTPResponseClientWritabilityObserver.self)
                try origin.writeInbound(HTTPClientResponsePart.head(head))
                try origin.writeInbound(HTTPClientResponsePart.body(ByteBuffer(string: "ok")))
                try origin.writeInbound(HTTPClientResponsePart.end(nil))
                XCTAssertEqual(completed, 1)
                XCTAssertEqual(try client.readOutbound(as: HTTPServerResponsePart.self), .head(head))
                XCTAssertEqual(try client.readOutbound(as: HTTPServerResponsePart.self), .body(.byteBuffer(ByteBuffer(string: "ok"))))
                XCTAssertEqual(try client.readOutbound(as: HTTPServerResponsePart.self), .end(nil))
                XCTAssertThrowsError(try pipeline.handler(type: HTTPResponseClientWritabilityObserver.self),
                                     "request \(request) left its observer attached after .end (#433)")
            }
            loop.run()
            XCTAssertTrue(client.isActive)
            XCTAssertNil(previous, "request \(request) retained its closed origin on a live client (#433)")
        }
    }

    func testCompletionBeforeObserverInstallationDetachesOnce() throws {
        let client = NIOAsyncTestingChannel()
        finishAtTearDown(client)
        try client.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        let origin = EmbeddedChannel()
        defer { XCTAssertNoThrow(try origin.finish()) }

        // Hold the client loop until both cancellation and handler removal have run.
        let release = DispatchSemaphore(value: 0)
        client.eventLoop.execute {
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success, "timed out holding the client install for #433")
        }
        weak var retired: HTTPResponseBackpressureController?
        do {
            let controller = HTTPResponseBackpressureController(
                clientChannel: client, upstreamChannel: origin,
                eventSink: { XCTFail("unexpected backpressure failure: \($0.detail ?? $0.event)") }
            )
            retired = controller
            controller.complete()
            controller.complete()
        }
        release.signal()
        XCTAssertThrowsError(try client.pipeline.containsHandler(type: HTTPResponseClientWritabilityObserver.self).wait()) {
            XCTAssertEqual($0 as? ChannelPipelineError, .notFound)
        }
        XCTAssertTrue(client.isActive)
        XCTAssertNil(retired, "a late installation retained the cancelled exchange (#433)")
    }

    func testMissingObserverOnLiveClientReportsTheRemovalFailure() throws {
        let loop = EmbeddedEventLoop()
        let client = EmbeddedChannel(loop: loop)
        let origin = EmbeddedChannel(loop: loop)
        defer {
            XCTAssertNoThrow(try origin.finish())
            XCTAssertNoThrow(try client.finish())
        }
        try client.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        let failure = expectation(description: "unexpected observer loss on a live client is visible (#433)")
        let controller = HTTPResponseBackpressureController(
            clientChannel: client, upstreamChannel: origin,
            eventSink: { event in
                XCTAssertEqual(event.event, "streaming.backpressure_failed")
                XCTAssertTrue(event.detail?.contains("operation=remove") == true)
                failure.fulfill()
            }
        )
        let pipeline = client.pipeline.syncOperations
        let observer = try pipeline.handler(type: HTTPResponseClientWritabilityObserver.self)
        try pipeline.removeHandler(observer).wait()
        controller.complete()
        controller.complete()
        wait(for: [failure], timeout: 1)
    }

    func testForwarderReportsErrorOnUpstreamFailure() throws {
        let loop = EmbeddedEventLoop()
        let clientChannel = EmbeddedChannel(loop: loop)
        defer { XCTAssertNoThrow(try clientChannel.finish()) }

        let errored = XCTestExpectation(description: "error reported")
        let forwarder = DirectHTTPResponseForwarder(
            clientChannel: clientChannel,
            onComplete: { XCTFail("Should not complete") },
            onError: { _ in errored.fulfill() }
        )

        let upstreamChannel = EmbeddedChannel(handlers: [forwarder], loop: loop)
        // The forwarder closes the upstream on the error.
        defer { XCTAssertNoThrow(try upstreamChannel.finish(acceptAlreadyClosed: true)) }

        struct SimulatedError: Error {}
        upstreamChannel.pipeline.fireErrorCaught(SimulatedError())

        wait(for: [errored], timeout: 1.0)
        XCTAssertThrowsError(try clientChannel.pipeline.syncOperations.handler(type: HTTPResponseClientWritabilityObserver.self),
                             "a failed response must detach its client observer (#433)")
    }

    func testForwarderResumesUpstreamWhenClientBecomesWritable() throws {
        let loop = EmbeddedEventLoop()
        let client = EmbeddedChannel(loop: loop)
        defer { XCTAssertNoThrow(try client.finish()) }
        let forwarder = DirectHTTPResponseForwarder(
            clientChannel: client, onComplete: {}, onError: { XCTFail("DIRECT failed: \($0)") }
        )
        let origin = EmbeddedChannel(handlers: [forwarder], loop: loop)
        defer { XCTAssertNoThrow(try origin.finish()) }
        // EmbeddedChannel.getOption(.autoRead) always returns true. Check actual writes.
        var autoRead: Bool? {
            origin.options.first { $0.option is ChannelOptions.Types.AutoReadOption }?.value as? Bool
        }
        client.isWritable = false
        let head = HTTPResponseHead(version: .http1_1, status: .ok)
        try origin.writeInbound(HTTPClientResponsePart.head(head))
        XCTAssertEqual(autoRead, false, "a backpressured client must pause its origin (#433)")
        client.isWritable = true
        client.pipeline.fireChannelWritabilityChanged()
        XCTAssertEqual(autoRead, true, "the observer must resume reads before .end flushes the pending head (#433)")
        try origin.writeInbound(HTTPClientResponsePart.end(nil))
    }

    /// The origin socket closes before any response (the origin hung up,
    /// or a VPN transition sweep closed it): the failure is reported once,
    /// so the caller answers the client.
    func testForwarderReportsAnOriginCloseBeforeTheResponse() throws {
        let loop = EmbeddedEventLoop()
        let clientChannel = EmbeddedChannel(loop: loop)
        defer { XCTAssertNoThrow(try clientChannel.finish()) }
        try clientChannel.pipeline.syncOperations.addHandler(HTTPResponseEncoder())
        try clientChannel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        var errors: [Error] = []
        let forwarder = DirectHTTPResponseForwarder(clientChannel: clientChannel, onComplete: {}, onError: { errors.append($0) })
        let upstreamChannel = EmbeddedChannel(handlers: [forwarder], loop: loop)
        defer { XCTAssertNoThrow(try upstreamChannel.finish(acceptAlreadyClosed: true)) }

        try upstreamChannel.close().wait()

        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(errors.first as? ChannelError, .eof)
        XCTAssertTrue(clientChannel.isActive, "the caller writes the error response")
    }

    /// Once the head reached the client no error response can follow: the
    /// forwarder closes the client and reports the response cut short.
    func testForwarderClosesTheClientWhenTheOriginClosesMidResponse() throws {
        let loop = EmbeddedEventLoop()
        let clientChannel = EmbeddedChannel(loop: loop)
        // The forwarder closes the client when the origin cuts the response.
        defer { XCTAssertNoThrow(try clientChannel.finish(acceptAlreadyClosed: true)) }
        // The head is still unflushed when that close lands.
        try clientChannel.pipeline.syncOperations.addHandler(FailUnflushedWritesOnClose())
        try clientChannel.pipeline.syncOperations.addHandler(HTTPResponseEncoder())
        try clientChannel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        var errors: [Error] = []
        var completed = false
        let forwarder = DirectHTTPResponseForwarder(clientChannel: clientChannel, onComplete: { completed = true }, onError: { errors.append($0) })
        let upstreamChannel = EmbeddedChannel(handlers: [forwarder], loop: loop)
        defer { XCTAssertNoThrow(try upstreamChannel.finish(acceptAlreadyClosed: true)) }

        try upstreamChannel.writeInbound(HTTPClientResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok)))
        try upstreamChannel.close().wait()

        XCTAssertFalse(completed)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(errors.first is DirectHTTPResponseForwarder.ResponseCutShort)
        XCTAssertFalse(clientChannel.isActive, "the client hears EOF, not a hang")
    }

    /// A complete response settles the forwarder: closing the origin
    /// afterwards reports nothing.
    func testForwarderReportsNothingWhenTheOriginClosesAfterTheResponse() throws {
        let loop = EmbeddedEventLoop()
        let clientChannel = EmbeddedChannel(loop: loop)
        defer { XCTAssertNoThrow(try clientChannel.finish()) }
        try clientChannel.pipeline.syncOperations.addHandler(HTTPResponseEncoder())
        var errors = 0
        var completed = false
        let forwarder = DirectHTTPResponseForwarder(clientChannel: clientChannel, onComplete: { completed = true }, onError: { _ in errors += 1 })
        let upstreamChannel = EmbeddedChannel(handlers: [forwarder], loop: loop)
        defer { XCTAssertNoThrow(try upstreamChannel.finish(acceptAlreadyClosed: true)) }

        try upstreamChannel.writeInbound(HTTPClientResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok)))
        try upstreamChannel.writeInbound(HTTPClientResponsePart.end(nil))
        try upstreamChannel.close().wait()

        XCTAssertTrue(completed)
        XCTAssertEqual(errors, 0)
    }

    /// A DIRECT plain-HTTP request refused before its dial (a VPN
    /// transition retired it) gets a definite 502 the client can retry, not
    /// an ambiguous close.
    func testALocalRefusalAnswersTheClientWithA502() throws {
        let clientChannel = EmbeddedChannel()
        defer { XCTAssertNoThrow(try clientChannel.finish()) }
        try clientChannel.pipeline.syncOperations.addHandler(HTTPResponseEncoder())
        try clientChannel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()

        HTTPProxyHandler.writeBadGateway(ConnectionPoolError.vpnTransitionDuringConnect, to: clientChannel)

        var written = ""
        while let buffer = try clientChannel.readOutbound(as: ByteBuffer.self) { written += String(buffer: buffer) }
        XCTAssertTrue(written.hasPrefix("HTTP/1.1 502 Bad Gateway\r\n"), written)
        XCTAssertTrue(clientChannel.isActive, "the connection stays usable")
    }
}

/// A socket fails the writes it has not flushed when it closes. An embedded
/// channel keeps them, and freeing it with their promises unfulfilled traps.
private final class FailUnflushedWritesOnClose: ChannelOutboundHandler {
    typealias OutboundIn = NIOAny

    private var unflushed: [(NIOAny, EventLoopPromise<Void>?)] = []

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        precondition(unflushed.count < 8, "bounded fixture writes")
        unflushed.append((data, promise))
    }

    func flush(context: ChannelHandlerContext) {
        let writes = unflushed
        unflushed.removeAll()
        for (data, promise) in writes { context.write(data, promise: promise) }
        context.flush()
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        let writes = unflushed
        unflushed.removeAll()
        context.close(mode: mode, promise: promise)
        for (_, pending) in writes { pending?.fail(ChannelError.ioOnClosedChannel) }
    }
}
