// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOHTTP1
import XCTest
@testable import ProxyKernel

/// Deterministic `EmbeddedChannel` regression suite for per-request HTTP body
/// ownership, spool error attribution, cancellation cleanup, and backpressure
/// (#428).
final class RequestBodyCollectorTests: XCTestCase {

    private struct SimulatedSpoolError: Error, Equatable {
        let label: String
    }

    /// Promise-gated fake spool backed by in-memory bytes so `EmbeddedChannel`
    /// tests can hold `create`, `append`, and `finalize` open deterministically
    /// on the single test loop without touching disk or a thread pool.
    private final class FakeSpool: RequestBodySpool {
        private struct State {
            var bytes: [UInt8]
            var appendCount = 0
            var finalizeCount = 0
            var cleanupCount = 0
            var pendingAppends: [EventLoopPromise<Void>] = []
            var pendingFinalize: EventLoopPromise<HTTPRequestBody>?
            var holdAppends: Bool
            var holdFinalize: Bool
        }

        private let state: NIOLockedValueBox<State>

        init(initialBody: ByteBuffer, holdAppends: Bool = false, holdFinalize: Bool = false) {
            let initial = initialBody.getBytes(at: initialBody.readerIndex, length: initialBody.readableBytes) ?? []
            self.state = NIOLockedValueBox(State(
                bytes: initial,
                holdAppends: holdAppends,
                holdFinalize: holdFinalize
            ))
        }

        var text: String {
            state.withLockedValue { String(decoding: $0.bytes, as: UTF8.self) }
        }

        var appendCount: Int { state.withLockedValue { $0.appendCount } }
        var finalizeCount: Int { state.withLockedValue { $0.finalizeCount } }
        var cleanupCount: Int { state.withLockedValue { $0.cleanupCount } }

        func append(_ buffer: ByteBuffer, eventLoop: EventLoop) -> EventLoopFuture<Void> {
            let chunk = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) ?? []
            return state.withLockedValue { s in
                s.appendCount += 1
                s.bytes.append(contentsOf: chunk)
                if s.holdAppends {
                    let promise = eventLoop.makePromise(of: Void.self)
                    s.pendingAppends.append(promise)
                    return promise.futureResult
                }
                return eventLoop.makeSucceededVoidFuture()
            }
        }

        func finalize(eventLoop: EventLoop) -> EventLoopFuture<HTTPRequestBody> {
            state.withLockedValue { s in
                s.finalizeCount += 1
                if s.holdFinalize {
                    let promise = eventLoop.makePromise(of: HTTPRequestBody.self)
                    s.pendingFinalize = promise
                    return promise.futureResult
                }
                var out = ByteBufferAllocator().buffer(capacity: s.bytes.count)
                out.writeBytes(s.bytes)
                return eventLoop.makeSucceededFuture(.memory(out))
            }
        }

        func cleanup() {
            state.withLockedValue { $0.cleanupCount += 1 }
        }

        func succeedNextAppend() {
            let promise: EventLoopPromise<Void>? = state.withLockedValue { s in
                s.pendingAppends.isEmpty ? nil : s.pendingAppends.removeFirst()
            }
            promise?.succeed(())
        }

        func failNextAppend(_ error: Error) {
            let promise: EventLoopPromise<Void>? = state.withLockedValue { s in
                s.pendingAppends.isEmpty ? nil : s.pendingAppends.removeFirst()
            }
            promise?.fail(error)
        }

        func succeedFinalize() {
            let pair: (EventLoopPromise<HTTPRequestBody>?, [UInt8]) = state.withLockedValue { s in
                let p = s.pendingFinalize
                s.pendingFinalize = nil
                return (p, s.bytes)
            }
            var out = ByteBufferAllocator().buffer(capacity: pair.1.count)
            out.writeBytes(pair.1)
            pair.0?.succeed(.memory(out))
        }

        func failFinalize(_ error: Error) {
            let promise: EventLoopPromise<HTTPRequestBody>? = state.withLockedValue { s in
                let p = s.pendingFinalize
                s.pendingFinalize = nil
                return p
            }
            promise?.fail(error)
        }
    }

    private final class FakeSpoolController: @unchecked Sendable {
        private struct State {
            var holdCreates: Bool
            var holdAppends: Bool
            var holdFinalize: Bool
            var spools: [FakeSpool] = []
            var pendingCreates: [(EventLoopPromise<any RequestBodySpool>, FakeSpool)] = []
        }

        private let state: NIOLockedValueBox<State>

        init(holdCreates: Bool = false, holdAppends: Bool = false, holdFinalize: Bool = false) {
            self.state = NIOLockedValueBox(State(
                holdCreates: holdCreates,
                holdAppends: holdAppends,
                holdFinalize: holdFinalize
            ))
        }

        var factory: RequestBodySpoolFactory {
            { [weak self] initialBody, eventLoop, _ in
                guard let self else {
                    return eventLoop.makeFailedFuture(SimulatedSpoolError(label: "controller-released"))
                }
                return self.state.withLockedValue { s in
                    let spool = FakeSpool(
                        initialBody: initialBody,
                        holdAppends: s.holdAppends,
                        holdFinalize: s.holdFinalize
                    )
                    s.spools.append(spool)
                    if s.holdCreates {
                        let promise = eventLoop.makePromise(of: (any RequestBodySpool).self)
                        s.pendingCreates.append((promise, spool))
                        return promise.futureResult
                    }
                    return eventLoop.makeSucceededFuture(spool)
                }
            }
        }

        var spools: [FakeSpool] { state.withLockedValue { $0.spools } }

        func succeedNextCreate() -> FakeSpool? {
            let entry: (EventLoopPromise<any RequestBodySpool>, FakeSpool)? = state.withLockedValue { s in
                s.pendingCreates.isEmpty ? nil : s.pendingCreates.removeFirst()
            }
            entry?.0.succeed(entry!.1)
            return entry?.1
        }

        func failNextCreate(_ error: Error) {
            let entry: (EventLoopPromise<any RequestBodySpool>, FakeSpool)? = state.withLockedValue { s in
                s.pendingCreates.isEmpty ? nil : s.pendingCreates.removeFirst()
            }
            entry?.0.fail(error)
        }
    }

    /// Reads the last `autoRead` value passed to `setOption` on an
    /// `EmbeddedChannel`. `getOption(ChannelOptions.autoRead)` always returns
    /// `true` on `EmbeddedChannel` regardless of `setOption`.
    private func recordedAutoRead(on channel: EmbeddedChannel) -> Bool? {
        channel.options.first(where: { $0.option is ChannelOptions.Types.AutoReadOption })?.value as? Bool
    }

    private func makeActiveChannel(loop: EmbeddedEventLoop) throws -> EmbeddedChannel {
        let channel = EmbeddedChannel(loop: loop)
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        return channel
    }

    private func bodyString(_ body: HTTPRequestBody?) -> String? {
        guard case .memory(let buffer) = body else { return nil }
        return buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes)
    }

    private func readAllOutboundText(from channel: EmbeddedChannel) throws -> String {
        var combined = ""
        while let buf = try channel.readOutbound(as: ByteBuffer.self) {
            combined += buf.getString(at: buf.readerIndex, length: buf.readableBytes) ?? ""
        }
        return combined
    }

    private func makeProxyHandlerChannel(
        loop: EmbeddedEventLoop,
        config: ProxyConfig,
        spoolFactory: @escaping RequestBodySpoolFactory,
        events: NIOLockedValueBox<[RuntimeEvent]>,
        outcomes: NIOLockedValueBox<[RequestOutcome]>
    ) throws -> EmbeddedChannel {
        let fixed = config
        let pool = ConnectionPool(
            group: loop,
            logger: DiscardingLogSink(),
            configProvider: { fixed },
            authenticatorProvider: { _ in CollectorStubAuthenticator() }
        )
        let coordinator = CONNECTCoordinator(
            pool: pool,
            authenticatorProvider: { _ in CollectorStubAuthenticator() },
            logger: DiscardingLogSink()
        )
        let detector = DirectConnectDetector(group: loop, logger: DiscardingLogSink())
        let handler = HTTPProxyHandler(
            pool: pool,
            connectCoordinator: coordinator,
            logger: DiscardingLogSink(),
            configProvider: { fixed },
            directModeProvider: { (false, .none) },
            directConnectDetector: detector,
            pacRoutingEngine: nil,
            gatewayMode: false,
            authSource: nil,
            onConnectionOpened: { _ in },
            onConnectionClosed: { _ in },
            onConnectionActivity: { _ in },
            onRequestCompleted: { outcome, _ in outcomes.withLockedValue { $0.append(outcome) } },
            eventSink: { event in events.withLockedValue { $0.append(event) } },
            spoolFactory: spoolFactory
        )

        let channel = EmbeddedChannel(loop: loop)
        try channel.pipeline.syncOperations.addHandler(
            ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes), maximumBufferSize: nil),
            name: ProxyPipelineNames.serverDecoder
        )
        try channel.pipeline.syncOperations.addHandler(
            HTTPResponseEncoder(),
            name: ProxyPipelineNames.serverEncoder
        )
        try channel.pipeline.syncOperations.addHandler(
            HTTPExpectContinueHandler(),
            name: ProxyPipelineNames.serverExpectContinue
        )
        try channel.pipeline.syncOperations.addHandler(
            handler,
            name: ProxyPipelineNames.serverHandler
        )
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        return channel
    }

    // MARK: - Sequential control, same-read overlap, and delayed-read overlap (#428)

    func testSequentialAndOverlappingRequestsKeepOwnBodies() throws {
        enum DeliveryMode {
            case sequentialControl
            case sameReadOverlap
            case delayedReadOverlap
        }

        for mode in [DeliveryMode.sequentialControl, .sameReadOverlap, .delayedReadOverlap] {
            let loop = EmbeddedEventLoop()
            let controller = FakeSpoolController(holdCreates: false, holdAppends: true)
            let writeFailures = NIOLockedValueBox<[(String, String)]>([])
            let collector = HTTPRequestBodyCollector(
                spoolFactory: controller.factory,
                onWriteFailure: { target, error, channel in
                    writeFailures.withLockedValue { $0.append((target, "\(error)")) }
                    channel.close(promise: nil)
                },
                onHousekeepingFailure: { _ in }
            )

            let captured = NIOLockedValueBox<[(String, String?)]>([])
            final class CollectorBridgeHandler: ChannelInboundHandler {
                typealias InboundIn = HTTPServerRequestPart
                let collector: HTTPRequestBodyCollector
                let maxBuffered: Int
                let maxSpooled: Int
                let onFinalized: (String, RequestBodyOutcome) -> Void

                init(
                    collector: HTTPRequestBodyCollector,
                    maxBuffered: Int,
                    maxSpooled: Int,
                    onFinalized: @escaping (String, RequestBodyOutcome) -> Void
                ) {
                    self.collector = collector
                    self.maxBuffered = maxBuffered
                    self.maxSpooled = maxSpooled
                    self.onFinalized = onFinalized
                }

                func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                    switch unwrapInboundIn(data) {
                    case .head(let head):
                        collector.beginRequest(head: head)
                    case .body(let buffer):
                        collector.appendBody(
                            buffer,
                            maxBufferedBytes: maxBuffered,
                            maxSpooledBytes: maxSpooled,
                            channel: context.channel,
                            eventLoop: context.eventLoop
                        )
                    case .end:
                        guard let req = collector.takeCurrentRequest() else { return }
                        let uri = req.head.uri
                        collector.finalize(req, eventLoop: context.eventLoop)
                            .hop(to: context.eventLoop)
                            .assumeIsolated()
                            .whenSuccess { outcome in
                                self.onFinalized(uri, outcome)
                            }
                    }
                }
            }

            let channel = EmbeddedChannel(loop: loop)
            defer { _ = try? channel.finish(acceptAlreadyClosed: true) }
            try channel.pipeline.syncOperations.addHandler(
                ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes), maximumBufferSize: nil)
            )
            try channel.pipeline.syncOperations.addHandler(
                CollectorBridgeHandler(collector: collector, maxBuffered: 4, maxSpooled: 32) { uri, outcome in
                    if case .body(let body) = outcome {
                        captured.withLockedValue { $0.append((uri, self.bodyString(body))) }
                    }
                }
            )
            try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()

            let req1HeadAndFirstChunk =
                "POST http://example.test/one HTTP/1.1\r\n" +
                "Host: example.test\r\nTransfer-Encoding: chunked\r\n\r\n" +
                "5\r\n12345\r\n"
            let req1Tail = "1\r\n6\r\n0\r\n\r\n"
            let req2Start =
                "POST http://example.test/two HTTP/1.1\r\n" +
                "Host: example.test\r\nContent-Length: 4\r\n\r\nTWO"
            let req2Tail = "!"

            // Deliver first 5 bytes (> maxBuffered = 4) to create the spool.
            try channel.writeInbound(channel.allocator.buffer(string: req1HeadAndFirstChunk))
            let spool1 = try XCTUnwrap(controller.spools.first)

            switch mode {
            case .sequentialControl:
                try channel.writeInbound(channel.allocator.buffer(string: req1Tail))
                spool1.succeedNextAppend()
                loop.run()
                try channel.writeInbound(channel.allocator.buffer(string: req2Start + req2Tail))
                loop.run()

            case .sameReadOverlap:
                // Request 1's last byte + end AND Request 2's head + "TWO" arrive in one read while append is held.
                try channel.writeInbound(channel.allocator.buffer(string: req1Tail + req2Start))
                XCTAssertTrue(captured.withLockedValue { $0.isEmpty }, "Request 1 must wait for its held append")
                spool1.succeedNextAppend()
                loop.run()
                try channel.writeInbound(channel.allocator.buffer(string: req2Tail))
                loop.run()

            case .delayedReadOverlap:
                // Request 1 ends first while append is held; Request 2 arrives in a separate read before append finishes.
                try channel.writeInbound(channel.allocator.buffer(string: req1Tail))
                try channel.writeInbound(channel.allocator.buffer(string: req2Start))
                XCTAssertTrue(captured.withLockedValue { $0.isEmpty }, "Request 1 must wait for its held append")
                spool1.succeedNextAppend()
                loop.run()
                try channel.writeInbound(channel.allocator.buffer(string: req2Tail))
                loop.run()
            }

            let results = captured.withLockedValue { $0 }
            XCTAssertEqual(results.count, 2, "mode=\(mode)")
            XCTAssertEqual(results[0].0, "http://example.test/one", "mode=\(mode)")
            XCTAssertEqual(results[0].1, "123456", "Request 1 must keep its 6 spooled bytes in mode=\(mode)")
            XCTAssertEqual(results[1].0, "http://example.test/two", "mode=\(mode)")
            XCTAssertEqual(results[1].1, "TWO!", "Request 2 must keep its full body in mode=\(mode)")
            XCTAssertTrue(writeFailures.withLockedValue { $0.isEmpty }, "mode=\(mode)")
        }
    }

    // MARK: - Oversized request under overlap cleans up partial spool

    func testOverlappingHeadPreservesTooLargeAndCleansUpPartialSpool() throws {
        let loop = EmbeddedEventLoop()
        let channel = try makeActiveChannel(loop: loop)
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

        let controller = FakeSpoolController(holdCreates: true)
        let collector = HTTPRequestBodyCollector(
            spoolFactory: controller.factory,
            onWriteFailure: { _, _, ch in ch.close(promise: nil) },
            onHousekeepingFailure: { _ in }
        )

        let head1 = HTTPRequestHead(version: .http1_1, method: .POST, uri: "http://example.test/large")
        collector.beginRequest(head: head1)
        collector.appendBody(channel.allocator.buffer(string: "123456"), maxBufferedBytes: 4, maxSpooledBytes: 6, channel: channel, eventLoop: loop)
        collector.appendBody(channel.allocator.buffer(string: "!"), maxBufferedBytes: 4, maxSpooledBytes: 6, channel: channel, eventLoop: loop)
        let req1 = try XCTUnwrap(collector.takeCurrentRequest())

        var req1Outcome: RequestBodyOutcome?
        collector.finalize(req1, eventLoop: loop)
            .hop(to: loop)
            .assumeIsolated()
            .whenSuccess { req1Outcome = $0 }

        // Deliver Request 2 completely before Request 1's create finishes.
        let head2 = HTTPRequestHead(version: .http1_1, method: .POST, uri: "http://example.test/small")
        collector.beginRequest(head: head2)
        collector.appendBody(channel.allocator.buffer(string: "TWO!"), maxBufferedBytes: 4, maxSpooledBytes: 6, channel: channel, eventLoop: loop)
        let req2 = try XCTUnwrap(collector.takeCurrentRequest())

        var req2Outcome: RequestBodyOutcome?
        collector.finalize(req2, eventLoop: loop)
            .hop(to: loop)
            .assumeIsolated()
            .whenSuccess { req2Outcome = $0 }

        guard case .body(let body2) = req2Outcome else {
            return XCTFail("Expected Request 2 body, got \(String(describing: req2Outcome))")
        }
        XCTAssertEqual(bodyString(body2), "TWO!")
        XCTAssertNil(req1Outcome)

        let spool1 = try XCTUnwrap(controller.succeedNextCreate())
        loop.run()

        guard case .tooLarge = req1Outcome else {
            return XCTFail("Expected Request 1 to stay .tooLarge, got \(String(describing: req1Outcome))")
        }
        XCTAssertEqual(spool1.cleanupCount, 1, "Request 1's partial spool must be cleaned up once its in-flight create settles")
    }

    // MARK: - Failed create and failed append report once and skip queued writes

    func testFailedCreateWithQueuedAppendsReportsOnceAndLeavesChannelClosed() throws {
        let loop = EmbeddedEventLoop()
        let channel = try makeActiveChannel(loop: loop)
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

        let controller = FakeSpoolController(holdCreates: true)
        let reported = NIOLockedValueBox<[String]>([])
        let collector = HTTPRequestBodyCollector(
            spoolFactory: controller.factory,
            onWriteFailure: { target, _, ch in
                reported.withLockedValue { $0.append(target) }
                ch.close(promise: nil)
            },
            onHousekeepingFailure: { _ in }
        )

        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "http://create-fail.test/upload")
        collector.beginRequest(head: head)
        collector.appendBody(channel.allocator.buffer(string: "12345"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        collector.appendBody(channel.allocator.buffer(string: "67"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        collector.appendBody(channel.allocator.buffer(string: "89"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        let req = try XCTUnwrap(collector.takeCurrentRequest())

        var outcome: RequestBodyOutcome?
        collector.finalize(req, eventLoop: loop)
            .hop(to: loop)
            .assumeIsolated()
            .whenSuccess { outcome = $0 }

        XCTAssertEqual(recordedAutoRead(on: channel), false)
        controller.failNextCreate(SimulatedSpoolError(label: "disk-full"))
        loop.run()

        XCTAssertEqual(reported.withLockedValue { $0 }, ["http://create-fail.test/upload"], "create failure must report exactly once despite two queued appends")
        XCTAssertFalse(channel.isActive)
        XCTAssertEqual(recordedAutoRead(on: channel), false, "closed channel must not re-enable autoRead")
        guard case .writeFailed = outcome else {
            return XCTFail("Expected .writeFailed, got \(String(describing: outcome))")
        }
    }

    func testFailedAppendCleansUpSpoolReportsOnceAndSkipsSecondQueuedAppend() throws {
        let loop = EmbeddedEventLoop()
        let channel = try makeActiveChannel(loop: loop)
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

        let controller = FakeSpoolController(holdCreates: false, holdAppends: true)
        let reported = NIOLockedValueBox<[String]>([])
        let collector = HTTPRequestBodyCollector(
            spoolFactory: controller.factory,
            onWriteFailure: { target, _, ch in
                reported.withLockedValue { $0.append(target) }
                ch.close(promise: nil)
            },
            onHousekeepingFailure: { _ in }
        )

        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "http://append-fail.test/upload")
        collector.beginRequest(head: head)
        collector.appendBody(channel.allocator.buffer(string: "12345"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        collector.appendBody(channel.allocator.buffer(string: "67"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        collector.appendBody(channel.allocator.buffer(string: "89"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        let req = try XCTUnwrap(collector.takeCurrentRequest())

        var outcome: RequestBodyOutcome?
        collector.finalize(req, eventLoop: loop)
            .hop(to: loop)
            .assumeIsolated()
            .whenSuccess { outcome = $0 }

        let spool = try XCTUnwrap(controller.spools.first)
        XCTAssertEqual(spool.appendCount, 1, "second append must wait behind first append")

        spool.failNextAppend(SimulatedSpoolError(label: "eio"))
        loop.run()

        XCTAssertEqual(spool.appendCount, 1, "second queued append must not run after first append fails")
        XCTAssertEqual(spool.cleanupCount, 1, "failed append must clean up its spool once")
        XCTAssertEqual(reported.withLockedValue { $0 }, ["http://append-fail.test/upload"], "append failure must report once")
        XCTAssertFalse(channel.isActive)
        guard case .writeFailed = outcome else {
            return XCTFail("Expected .writeFailed, got \(String(describing: outcome))")
        }
    }

    func testFailedFinalizeCleansUpSpoolAndReturnsFinalizeFailed() throws {
        let loop = EmbeddedEventLoop()
        let channel = try makeActiveChannel(loop: loop)
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

        let controller = FakeSpoolController(holdCreates: false, holdAppends: false, holdFinalize: true)
        let writeFailures = NIOLockedValueBox(0)
        let collector = HTTPRequestBodyCollector(
            spoolFactory: controller.factory,
            onWriteFailure: { _, _, _ in writeFailures.withLockedValue { $0 += 1 } },
            onHousekeepingFailure: { _ in }
        )

        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "http://finalize-fail.test/upload")
        collector.beginRequest(head: head)
        collector.appendBody(channel.allocator.buffer(string: "12345"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        let req = try XCTUnwrap(collector.takeCurrentRequest())

        var outcome: RequestBodyOutcome?
        collector.finalize(req, eventLoop: loop)
            .hop(to: loop)
            .assumeIsolated()
            .whenSuccess { outcome = $0 }

        let spool = try XCTUnwrap(controller.spools.first)
        spool.failFinalize(SimulatedSpoolError(label: "close-failed"))
        loop.run()

        XCTAssertEqual(writeFailures.withLockedValue { $0 }, 0)
        XCTAssertEqual(spool.cleanupCount, 1)
        guard case .finalizeFailed(let error) = outcome else {
            return XCTFail("Expected .finalizeFailed, got \(String(describing: outcome))")
        }
        XCTAssertEqual(error as? SimulatedSpoolError, SimulatedSpoolError(label: "close-failed"))
    }

    // MARK: - Bounded backpressure across multiple queued writes

    func testBackpressureKeepsAutoReadDisabledUntilAllQueuedWritesSettle() throws {
        let loop = EmbeddedEventLoop()
        let channel = try makeActiveChannel(loop: loop)
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

        let controller = FakeSpoolController(holdCreates: true, holdAppends: true)
        let collector = HTTPRequestBodyCollector(
            spoolFactory: controller.factory,
            onWriteFailure: { _, _, ch in ch.close(promise: nil) },
            onHousekeepingFailure: { _ in }
        )

        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "http://backpressure.test/upload")
        collector.beginRequest(head: head)
        collector.appendBody(channel.allocator.buffer(string: "12345"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        collector.appendBody(channel.allocator.buffer(string: "67"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)

        XCTAssertEqual(recordedAutoRead(on: channel), false, "queued spool writes must disable autoRead")

        // Completing the first of two queued writes must NOT resume autoRead.
        let spool = try XCTUnwrap(controller.succeedNextCreate())
        loop.run()
        XCTAssertEqual(recordedAutoRead(on: channel), false, "autoRead must stay false while the queued append is still pending")

        // Completing the last queued write resumes autoRead.
        spool.succeedNextAppend()
        loop.run()
        XCTAssertEqual(recordedAutoRead(on: channel), true, "autoRead must resume once all queued writes settle")
    }

    // MARK: - Cancellation cleanup (before .end, invalid target, and after .end)

    func testCancellationBeforeEndCleansUpSpoolOnlyAfterInFlightCreateSettles() throws {
        let loop = EmbeddedEventLoop()
        let channel = try makeActiveChannel(loop: loop)
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

        let controller = FakeSpoolController(holdCreates: true)
        let collector = HTTPRequestBodyCollector(
            spoolFactory: controller.factory,
            onWriteFailure: { _, _, ch in ch.close(promise: nil) },
            onHousekeepingFailure: { _ in }
        )

        collector.beginRequest(head: HTTPRequestHead(version: .http1_1, method: .POST, uri: "http://cancel.test/upload"))
        collector.appendBody(channel.allocator.buffer(string: "12345"), maxBufferedBytes: 4, maxSpooledBytes: 32, channel: channel, eventLoop: loop)
        let spool = try XCTUnwrap(controller.spools.first)

        collector.cancelCurrentRequest()
        XCTAssertEqual(spool.cleanupCount, 0, "cleanup must not race an in-flight create")

        _ = controller.succeedNextCreate()
        loop.run()
        XCTAssertEqual(spool.cleanupCount, 1, "cancelled spool must be cleaned up once the in-flight create settles")
    }

    func testInvalidTargetAndPostEndDisconnectCleanUpSpoolThroughHTTPProxyHandler() throws {
        var config = ProxyConfig.testFixture()
        config.upstreams = []
        config.maxBufferedBodyBytes = 4
        config.maxSpooledBodyBytes = 32

        // 1. Invalid target at .end (relative URI with no Host header) must cancel its pending spool.
        do {
            let loop = EmbeddedEventLoop()
            let controller = FakeSpoolController(holdCreates: true)
            let events = NIOLockedValueBox<[RuntimeEvent]>([])
            let outcomes = NIOLockedValueBox<[RequestOutcome]>([])
            let channel = try makeProxyHandlerChannel(
                loop: loop, config: config, spoolFactory: controller.factory, events: events, outcomes: outcomes
            )
            defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

            let badRequest = "POST /no-host HTTP/1.1\r\nContent-Length: 5\r\n\r\n12345"
            try channel.writeInbound(channel.allocator.buffer(string: badRequest))
            let spool = try XCTUnwrap(controller.spools.first)

            let reply = try readAllOutboundText(from: channel)
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 400"), "Expected 400 for invalid target, got \(reply)")
            XCTAssertEqual(spool.cleanupCount, 0)

            _ = controller.succeedNextCreate()
            loop.run()
            XCTAssertEqual(spool.cleanupCount, 1, "invalid-target cancellation must clean up the in-flight spool")
        }

        // 2. Client disconnect after .end while an append is pending must clean up the finalized body.
        do {
            let loop = EmbeddedEventLoop()
            let controller = FakeSpoolController(holdCreates: false, holdAppends: true)
            let events = NIOLockedValueBox<[RuntimeEvent]>([])
            let outcomes = NIOLockedValueBox<[RequestOutcome]>([])
            let channel = try makeProxyHandlerChannel(
                loop: loop, config: config, spoolFactory: controller.factory, events: events, outcomes: outcomes
            )
            defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

            let req =
                "POST http://disconnect-after-end.test/upload HTTP/1.1\r\n" +
                "Host: disconnect-after-end.test\r\nTransfer-Encoding: chunked\r\n\r\n" +
                "5\r\n12345\r\n1\r\n6\r\n0\r\n\r\n"
            try channel.writeInbound(channel.allocator.buffer(string: req))
            let spool = try XCTUnwrap(controller.spools.first)

            try channel.close().wait()
            spool.succeedNextAppend()
            loop.run()

            XCTAssertEqual(spool.finalizeCount, 1)
            XCTAssertTrue(outcomes.withLockedValue { $0.isEmpty }, "disconnected client must not route or record a completed request")
        }
    }

    // MARK: - HTTPProxyHandler event + onRequestCompleted accounting

    func testHTTPProxyHandlerEmitsCorrectEventAndOutcomeForWriteFinalizeAndTooLarge() throws {
        var config = ProxyConfig.testFixture()
        config.upstreams = []
        config.maxBufferedBodyBytes = 4
        config.maxSpooledBodyBytes = 6

        // 1. Failed append under overlap: reports Request 1's target once, counts .failed(.local) once, closes channel.
        do {
            let loop = EmbeddedEventLoop()
            let controller = FakeSpoolController(holdCreates: false, holdAppends: true)
            let events = NIOLockedValueBox<[RuntimeEvent]>([])
            let outcomes = NIOLockedValueBox<[RequestOutcome]>([])
            let channel = try makeProxyHandlerChannel(
                loop: loop, config: config, spoolFactory: controller.factory, events: events, outcomes: outcomes
            )
            defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

            let wire =
                "POST http://append-outcome.test/first HTTP/1.1\r\n" +
                "Host: append-outcome.test\r\nTransfer-Encoding: chunked\r\n\r\n" +
                "5\r\n12345\r\n1\r\n6\r\n0\r\n\r\n" +
                "POST http://append-outcome.test/second HTTP/1.1\r\n" +
                "Host: append-outcome.test\r\nContent-Length: 4\r\n\r\nTWO"
            try channel.writeInbound(channel.allocator.buffer(string: wire))

            let spool = try XCTUnwrap(controller.spools.first)
            spool.failNextAppend(SimulatedSpoolError(label: "enospc"))
            loop.run()

            let spoolEvents = events.withLockedValue { $0.filter { $0.event == "request.body_spool_failed" } }
            XCTAssertEqual(spoolEvents.count, 1)
            XCTAssertTrue(spoolEvents.first?.detail?.contains("target=http://append-outcome.test/first") == true,
                          "Expected Request 1's target, got \(spoolEvents.first?.detail ?? "nil")")
            XCTAssertEqual(outcomes.withLockedValue { $0 }, [.failed(.local)])
            XCTAssertEqual(spool.cleanupCount, 1)
            XCTAssertFalse(channel.isActive)
        }

        // 2. Failed finalize: emits one request.body_spool_failed, counts .failed(.local) once, writes 500.
        do {
            let loop = EmbeddedEventLoop()
            let controller = FakeSpoolController(holdCreates: false, holdAppends: false, holdFinalize: true)
            let events = NIOLockedValueBox<[RuntimeEvent]>([])
            let outcomes = NIOLockedValueBox<[RequestOutcome]>([])
            let channel = try makeProxyHandlerChannel(
                loop: loop, config: config, spoolFactory: controller.factory, events: events, outcomes: outcomes
            )
            defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

            let wire =
                "POST http://finalize-outcome.test/first HTTP/1.1\r\n" +
                "Host: finalize-outcome.test\r\nContent-Length: 5\r\n\r\n12345"
            try channel.writeInbound(channel.allocator.buffer(string: wire))

            let spool = try XCTUnwrap(controller.spools.first)
            spool.failFinalize(SimulatedSpoolError(label: "close-err"))
            loop.run()

            let reply = try readAllOutboundText(from: channel)
            let spoolEvents = events.withLockedValue { $0.filter { $0.event == "request.body_spool_failed" } }
            XCTAssertEqual(spoolEvents.count, 1)
            XCTAssertTrue(spoolEvents.first?.detail?.contains("target=http://finalize-outcome.test/first") == true)
            XCTAssertEqual(outcomes.withLockedValue { $0 }, [.failed(.local)])
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 500"), "Expected 500 on finalize failure, got \(reply)")
            XCTAssertEqual(spool.cleanupCount, 1)
        }

        // 3. Too large under overlap: emits zero spool failure events, counts .failed(.local) once, writes 413.
        do {
            let loop = EmbeddedEventLoop()
            let controller = FakeSpoolController(holdCreates: true)
            let events = NIOLockedValueBox<[RuntimeEvent]>([])
            let outcomes = NIOLockedValueBox<[RequestOutcome]>([])
            let channel = try makeProxyHandlerChannel(
                loop: loop, config: config, spoolFactory: controller.factory, events: events, outcomes: outcomes
            )
            defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

            let wire =
                "POST http://toolarge-outcome.test/large HTTP/1.1\r\n" +
                "Host: toolarge-outcome.test\r\nTransfer-Encoding: chunked\r\n\r\n" +
                "6\r\n123456\r\n1\r\n!\r\n0\r\n\r\n" +
                "POST http://toolarge-outcome.test/next HTTP/1.1\r\n" +
                "Host: toolarge-outcome.test\r\nContent-Length: 4\r\n\r\nTWO"
            try channel.writeInbound(channel.allocator.buffer(string: wire))

            let spool = try XCTUnwrap(controller.succeedNextCreate())
            loop.run()

            let reply = try readAllOutboundText(from: channel)
            let spoolEvents = events.withLockedValue { $0.filter { $0.event == "request.body_spool_failed" } }
            XCTAssertEqual(spoolEvents.count, 0)
            XCTAssertEqual(outcomes.withLockedValue { $0 }, [.failed(.local)])
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 413"), "Expected 413, got \(reply)")
            XCTAssertEqual(spool.cleanupCount, 1)
        }
    }
}

private final class CollectorStubAuthenticator: ProxyAuthenticator, @unchecked Sendable {
    let scheme = "Negotiate"
    func initialToken(for host: String) throws -> String { "Negotiate stub" }
    func processChallenge(headerValues: [String], host: String) throws -> String? { nil }
    func canHandle(scheme: String) -> Bool { true }
    func reset() {}
}
