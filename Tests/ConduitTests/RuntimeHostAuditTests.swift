// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
import ConduitShared
import ProxyControlBridge
@testable import ConduitRuntime
@testable import PlatformMac
@testable import ProxyKernel
import RuntimeEvents

/// The connection audit through the actual host, as the app composes it (#222): off by default; on, a request the host serves is
/// recorded at the configured destination, or the root's `audit.ndjson`, with its query redacted and within the configured bound; and a
/// destination that aliases a protected resource is refused with one fixed event on the actual stream, its bytes kept, while the host
/// keeps serving and stops. Start and Stop go through the framed client. Each request is a loopback one sent to the host's listener;
/// the default no-proxy list routes it DIRECT to an origin this test owns, so no upstream or authentication is involved. The host's own
/// request counts are the witness that it was served.
final class RuntimeHostAuditTests: XCTestCase {
    private var harness: InteractiveHostHarness?
    private var origin: Channel?
    private var external: URL?

    override func tearDown() async throws {
        await harness?.tearDown()
        harness = nil
        try await origin?.close().get()
        origin = nil
        if let external { removeScratch([external]) }
        external = nil
        try await super.tearDown()
    }

    /// The query value every request carries. No audit row may contain it.
    private static let secret = "audit-secret-6f2c"

    @RuntimeActor private func deadline() -> RuntimeDeadline {
        .after(.seconds(30), from: ContinuousClock.now)
    }

    private struct Composed {
        let host: RuntimeHost
        let environment: RuntimeEnvironment
        let control: any RuntimeClient
    }

    private struct NotStarted: Error {
        let outcome: String
    }

    /// One host over a saved configuration whose logging section `configure` sets, after the root is taken so it can name the root's
    /// files, and the framed client the production factory hands out. The upstream is the closed discard port; no request here uses it.
    @RuntimeActor private func compose(_ configure: (inout LoggingSection, StateRootSession) throws -> Void) async throws -> Composed {
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.dnsForwarderEnabled = false
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.upstreams = [UpstreamProxy(name: "Synthetic", host: "127.0.0.1", port: 9, priority: 0)]
        let harness = try InteractiveHostHarness(config: config, platform: PlatformIntegrationConfig())
        self.harness = harness
        try configure(&config.logging, harness.session)
        try ProxyConfigPersistence.save(config, in: harness.environment)
        let host = try await harness.makeHost()
        let clients = try host.makeInMemoryControlClient(
            limits: try RuntimeServiceFixtures.hostLimits(subscribers: 3),
            clientFrameLimits: try ControlFrameLimits(maxFrameBytes: 64 * 1024), wireBudgetCap: .seconds(30)
        )
        return Composed(host: host, environment: harness.environment, control: clients.control)
    }

    /// One command through the framed client and its settlement, nil when it was not admitted or never settled within the bound.
    @RuntimeActor private func settle(_ composed: Composed, _ command: ControlRuntimeCommand) async throws -> ControlOperationOutcome? {
        let incarnation = try await composed.control.readSnapshot(deadline: deadline()).stamp.incarnation
        let stream = try await composed.control.subscribe(.live, deadline: deadline())
        defer { stream.cancel() }
        _ = try await stream.next(deadline())
        let admission = try await composed.control.submit(
            command, requestID: ControlRequestID(rawValue: UUID()), expectedIncarnation: incarnation, deadline: deadline()
        )
        guard case .accepted(let operation) = admission else { return nil }
        for _ in 0..<64 {
            if case .operationFinished(let finished) = try await stream.next(deadline()), finished.operationID == operation {
                return finished.outcome
            }
        }
        return nil
    }

    /// A saved proxy Start through the framed client; returns the port it bound.
    @RuntimeActor private func startProxy(_ composed: Composed) async throws -> Int {
        let snapshot = try await composed.control.readSnapshot(deadline: deadline())
        let revision = try XCTUnwrap(snapshot.stamp.modules?.proxy)
        let outcome = try await settle(composed, .start(.proxy, ifModuleRevision: revision))
        guard case .configurationSettled(let receipt)? = outcome,
              receipt.modules == [ControlModuleReceipt(module: .proxy, result: .started)] else {
            throw NotStarted(outcome: String(describing: outcome))
        }
        return try XCTUnwrap(composed.host.status().bindings.proxyPort)
    }

    /// A proxy Stop through the framed client; it must complete and leave no listener.
    @RuntimeActor private func stopProxy(_ composed: Composed) async throws {
        let outcome = try await settle(composed, .stop(.proxy))
        guard case .completed(let completion)? = outcome else { return XCTFail("the Stop settles: \(String(describing: outcome))") }
        XCTAssertEqual(completion.command, .stop)
        XCTAssertNil(composed.host.status().bindings.proxyPort, "the Stop leaves no listener")
    }

    /// Hold a partial response open until its client cancels. Other paths answer a complete request.
    @RuntimeActor private func startOrigin(held: NIOLockedValueBox<Channel?>? = nil) async throws -> Int {
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .dropBytes)))
                    try channel.pipeline.syncOperations.addHandler(AuditOrigin())
                    held?.withLockedValue { $0 = channel }
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        origin = channel
        return try XCTUnwrap(channel.localAddress?.port)
    }

    /// The exchange hands the row to its sink before reporting completion and closing its display row.
    @RuntimeActor private func request(through proxyPort: Int, origin originPort: Int, host: RuntimeHost, served: Int) async throws {
        let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: proxyPort)
            .get()
        defer { client.close(promise: nil) }
        let request = "GET http://127.0.0.1:\(originPort)/v1/resource?token=\(Self.secret) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\nConnection: close\r\n\r\n"
        try await client.writeAndFlush(client.allocator.buffer(string: request)).get()
        var metrics = host.status().metrics
        for _ in 0..<5_000 where !(metrics.requestsHandled >= served && metrics.openConnections == 0) {
            try await Task.sleep(for: .milliseconds(1))
            metrics = host.status().metrics
        }
        XCTAssertEqual(metrics.requestsHandled, served, "the host handled each request")
        XCTAssertEqual(metrics.failedRequests, 0, "the host served each request")
        XCTAssertEqual(metrics.openConnections, 0, "the host closed each connection")
    }

    @RuntimeActor private func auditRows(at url: URL) throws -> (text: String, rows: [ConnectionAuditRecord]) {
        let text = try String(contentsOf: url, encoding: .utf8)
        let decoder = ConnectionAuditRecord.canonicalDecoder
        return (text, try text.split(separator: "\n").map { try decoder.decode(ConnectionAuditRecord.self, from: Data($0.utf8)) })
    }

    @RuntimeActor private func defaultAuditFile(_ composed: Composed) -> URL {
        composed.environment.configDirectory.appendingPathComponent("audit.ndjson")
    }

    /// Serves one request through a started host, stops through the client and flushes.
    @RuntimeActor private func serveOne(_ composed: Composed) async throws -> (originPort: Int, report: DiagnosticFlushReport) {
        let originPort = try await startOrigin()
        let proxyPort = try await startProxy(composed)
        try await request(through: proxyPort, origin: originPort, host: composed.host, served: 1)
        try await stopProxy(composed)
        return (originPort, await composed.host.flushEvents())
    }

    @RuntimeActor func testAnEnabledAuditRecordsTheServedRequestAtTheDefaultPathWithItsQueryRedacted() async throws {
        let composed = try await compose { logging, _ in logging.auditLogEnabled = true }
        let served = try await serveOne(composed)

        XCTAssertEqual(served.report.audit, .drained)
        XCTAssertEqual(served.report.auditStatistics.writtenRecords, 1)
        let audit = try auditRows(at: defaultAuditFile(composed))
        XCTAssertFalse(audit.text.contains(Self.secret), "no audit row carries the query value")
        XCTAssertEqual(audit.rows.count, 1)
        let row = try XCTUnwrap(audit.rows.first)
        XCTAssertEqual(row.target, "http://127.0.0.1:\(served.originPort)/v1/resource?<redacted>")
        XCTAssertEqual(row.scheme, .http)
        XCTAssertEqual(row.chosenUpstream, "DIRECT")
        XCTAssertEqual(row.outcome, .success)
    }

    /// Serve a persistent client through the real listener. Local errors and delivered origin errors have
    /// different dispositions even when the status is the same. A guessed endpoint never becomes an audit route.
    @RuntimeActor func testKeepAliveAuditsEachExchangeWithItsOwnOutcomeAndBodyCounts() async throws {
        let composed = try await compose { logging, _ in logging.auditLogEnabled = true }
        let originPort = try await startOrigin()
        let port = try await startProxy(composed)
        let received = NIOLockedValueBox("")
        let client = try await Self.client(port, received: received)
        defer { client.close(promise: nil) }
        let target = "127.0.0.1:\(originPort)"
        func send(_ line: String, body: String = "") async throws {
            let request = "\(line)?key=\(Self.secret) HTTP/1.1\r\nHost: \(target)\r\nCookie: fixture=\(Self.secret)\r\n"
                + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
            try await client.writeAndFlush(client.allocator.buffer(string: request)).get()
        }
        try await send("GET https://\(target)/scheme")
        try await Self.wait { received.withLockedValue { $0.contains("HTTP/1.1 400") } }
        try await send("POST http://\(target)/unavailable", body: "NOTE")
        try await Self.wait { received.withLockedValue { $0.hasSuffix("later") } }
        try await send("GET http://\(target)/missing")
        try await Self.wait { received.withLockedValue { $0.hasSuffix("gone") } }
        try await origin?.close().get()
        origin = nil
        try await send("GET http://\(target)/offline")
        try await Self.wait { received.withLockedValue { $0.contains("HTTP/1.1 502") } }
        try await Self.wait { composed.host.status().metrics.requestsHandled == 4 }
        XCTAssertEqual(composed.host.status().metrics.failedRequests, 2)
        try await stopProxy(composed)
        let report = await composed.host.flushEvents()
        XCTAssertEqual(report.audit, .drained)
        let (text, rows) = try auditRows(at: defaultAuditFile(composed))
        XCTAssertFalse(text.contains(Self.secret), "neither cookie nor query data belongs in the audit (#434)")
        XCTAssertEqual(Set(rows.map(\.id)).count, 4)
        XCTAssertEqual(rows.map(\.scheme), [.https, .http, .http, .http])
        XCTAssertEqual(rows.map(\.outcome), [.failure(reason: "local"), .success, .success, .failure(reason: "origin")])
        XCTAssertEqual(rows.map(\.chosenUpstream), [nil, "DIRECT", "DIRECT", "DIRECT"])
        XCTAssertEqual(rows.map(\.bytesSent), [0, 4, 0, 0])
        XCTAssertEqual(rows.map(\.bytesReceived), [0, 5, 4, 0])
        XCTAssertTrue(rows.allSatisfy { $0.clientAddress == "127.0.0.1" && $0.pacDecision == nil })
    }

    @RuntimeActor func testCancelledResponseAuditsTheDeliveredPrefixOnce() async throws {
        let composed = try await compose { logging, _ in logging.auditLogEnabled = true }
        let held = NIOLockedValueBox<Channel?>(nil)
        defer { held.withLockedValue { $0 }?.close(promise: nil) }
        let target = "127.0.0.1:\(try await startOrigin(held: held))"
        let port = try await startProxy(composed)
        let received = NIOLockedValueBox("")
        let client = try await Self.client(port, received: received)
        defer { client.close(promise: nil) }
        let request = "GET http://\(target)/partial HTTP/1.1\r\nHost: \(target)\r\n\r\n"
        try await client.writeAndFlush(client.allocator.buffer(string: request)).get()
        try await Self.wait { received.withLockedValue { $0.hasSuffix("abc") } }
        try await client.close().get()
        try await Self.wait { composed.host.orchestrator.auditSink.statistics.writtenRecords == 1 }
        let peer = try XCTUnwrap(held.withLockedValue { $0 })
        try await peer.writeAndFlush(peer.allocator.buffer(string: "defgh")).get()
        try await Self.wait { composed.host.status().metrics.failedRequests == 1 }
        try await stopProxy(composed)
        _ = await composed.host.flushEvents()
        let rows = try auditRows(at: defaultAuditFile(composed)).rows
        XCTAssertEqual(rows.map(\.outcome), [.failure(reason: "client")], "a later socket close cannot settle a cancelled exchange twice (#434)")
        XCTAssertEqual(rows.map(\.bytesReceived), [3])
    }

    @RuntimeActor func testEstablishedTunnelAuditsAtRelayCloseWithBothDirections() async throws {
        let composed = try await compose { logging, _ in logging.auditLogEnabled = true }
        let target = "127.0.0.1:\(try await startOrigin())"
        let port = try await startProxy(composed)
        let received = NIOLockedValueBox("")
        let client = try await Self.client(port, received: received)
        defer { client.close(promise: nil) }
        let connect = "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n"
        try await client.writeAndFlush(client.allocator.buffer(string: connect)).get()
        try await Self.wait { received.withLockedValue { $0.hasSuffix("\r\n\r\n") } }
        let handshake = received.withLockedValue { $0 }
        XCTAssertTrue(handshake.hasPrefix("HTTP/1.1 200"))
        let before = await composed.host.flushEvents()
        XCTAssertEqual(before.auditStatistics.writtenRecords, 0, "a CONNECT response opens the relay (#434)")
        let payload = "GET /missing HTTP/1.1\r\nHost: \(target)\r\n\r\n"
        try await client.writeAndFlush(client.allocator.buffer(string: payload)).get()
        try await Self.wait { received.withLockedValue { $0.hasSuffix("gone") } }
        let delivered = received.withLockedValue { $0.utf8.count } - handshake.utf8.count
        try await client.close().get()
        try await Self.wait { composed.host.status().metrics.openConnections == 0 }
        try await stopProxy(composed)
        _ = await composed.host.flushEvents()
        let rows = try auditRows(at: defaultAuditFile(composed)).rows
        XCTAssertEqual(rows.map(\.scheme), [.connect])
        XCTAssertEqual(rows.map(\.outcome), [.success])
        XCTAssertEqual(rows.map(\.chosenUpstream), ["DIRECT"])
        XCTAssertEqual(rows.map(\.bytesSent), [payload.utf8.count])
        XCTAssertEqual(rows.map(\.bytesReceived), [delivered])
    }

    private static func client(_ port: Int, received: NIOLockedValueBox<String>) async throws -> Channel {
        try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in channel.pipeline.addHandler(building: { AuditReplies(received) }) }
            .connect(host: "127.0.0.1", port: port).get()
    }

    @RuntimeActor private static func wait(
        file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("the audit fixture never reached the expected wire or settlement boundary (#434)", file: file, line: line)
                throw NotStarted(outcome: "audit wait timed out")
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Audit rows must survive owner load independently of the order in which the UI receives updates.
    @RuntimeActor func testConnectionTrackingUnderMixedPriorityLoadKeepsEachOpenBeforeItsClose() async throws {
        let composed = try await compose { logging, _ in logging.auditLogEnabled = true }
        let originPort = try await startOrigin()
        let proxyPort = try await startProxy(composed)
        let connections = 32
        let priorities: [TaskPriority] = [.background, .utility, .medium, .userInitiated, .high]
        let host = composed.host
        let load = (0..<256).map { index in
            Task(priority: priorities[index % priorities.count]) { @RuntimeActor in _ = host.status() }
        }
        let clients = (0..<connections).map { index in
            Task.detached(priority: priorities[index % priorities.count]) {
                try await Self.serveOnItsOwnConnection(proxyPort: proxyPort, originPort: originPort, index: index)
            }
        }
        for client in clients { try await client.value }
        for job in load { await job.value }
        var metrics = host.status().metrics
        for _ in 0..<5_000 where !(metrics.requestsHandled >= connections && metrics.openConnections == 0) {
            try await Task.sleep(for: .milliseconds(1))
            metrics = host.status().metrics
        }
        XCTAssertEqual(metrics.requestsHandled, connections, "the host handled each request")
        XCTAssertEqual(metrics.failedRequests, 0)
        XCTAssertEqual(metrics.openConnections, 0, "no connection is left open")
        XCTAssertEqual(host.orchestrator.snapshot.activeConnections.count, 0, "no stale connection row is left")

        try await stopProxy(composed)
        let report = await host.flushEvents()
        XCTAssertEqual(report.audit, .drained)
        XCTAssertEqual(report.auditStatistics.writtenRecords, UInt64(connections), "every completed exchange was audited")
        let rows = try auditRows(at: defaultAuditFile(composed)).rows
        XCTAssertEqual(Set(rows.map(\.id)).count, connections, "one row for each connection")
    }

    /// One request on a connection of its own, from whichever task calls it. The client closes the connection once the response's first
    /// bytes arrive, or after ten seconds, and the host's counts then say what was missing.
    private nonisolated static func serveOnItsOwnConnection(proxyPort: Int, originPort: Int, index: Int) async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let answered = group.next().makePromise(of: Void.self)
        let client = try await ClientBootstrap(group: group)
            .channelInitializer { channel in channel.pipeline.addHandler(FirstReadSignal(answered)) }
            .connect(host: "127.0.0.1", port: proxyPort)
            .get()
        let request = "GET http://127.0.0.1:\(originPort)/v1/item/\(index) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\nConnection: close\r\n\r\n"
        try await client.writeAndFlush(client.allocator.buffer(string: request)).get()
        let timeout = answered.futureResult.eventLoop.scheduleTask(in: .seconds(10)) { answered.succeed(()) }
        try await answered.futureResult.get()
        timeout.cancel()
        try? await client.close()
    }

    @RuntimeActor func testADisabledAuditWritesNothing() async throws {
        let composed = try await compose { logging, _ in logging.auditLogEnabled = false }
        let served = try await serveOne(composed)

        XCTAssertEqual(served.report.auditStatistics, RecordWriterStatistics())
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultAuditFile(composed).path))
    }

    @RuntimeActor func testAnExplicitPathOutsideTheRootIsWrittenInsteadOfTheDefault() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pm-audit-external-\(UUID().uuidString)", isDirectory: true)
        external = directory
        let destination = directory.appendingPathComponent("compliance.ndjson")
        let composed = try await compose { logging, _ in
            logging.auditLogEnabled = true
            logging.auditLogPath = destination.path
        }
        let served = try await serveOne(composed)

        XCTAssertEqual(served.report.auditStatistics.writtenRecords, 1)
        let audit = try auditRows(at: destination)
        XCTAssertEqual(audit.rows.map(\.target), ["http://127.0.0.1:\(served.originPort)/v1/resource?<redacted>"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultAuditFile(composed).path), "the default path is not written")
    }

    /// A configured bound below one row's size skips the row rather than writing part of it, so the bound reached the writer.
    @RuntimeActor func testTheConfiguredBoundReachesTheWriter() async throws {
        let composed = try await compose { logging, _ in
            logging.auditLogEnabled = true
            logging.auditLogMaxBytes = 64
        }
        let served = try await serveOne(composed)

        XCTAssertEqual(served.report.auditStatistics.writtenRecords, 0)
        XCTAssertEqual(served.report.auditStatistics.droppedRecords, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultAuditFile(composed).path))
    }

    @RuntimeActor func testAPathAliasingTheWriterLeaseIsRefusedAndTheHostKeepsServing() async throws {
        try await assertRefusedAlias(detail: "sink=audit reason=protected_identity resource=writer_lease") { session, alias in
            XCTAssertEqual(link(session.writerLeaseFile.path, alias.path), 0)
            return session.writerLeaseFile
        }
    }

    @RuntimeActor func testAPathAliasingTheConfigIsRefusedAndTheHostKeepsServing() async throws {
        try await assertRefusedAlias(detail: "sink=audit reason=protected_path resource=config") { session, alias in
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: session.environment.configFile)
            return session.environment.configFile
        }
    }

    @RuntimeActor func testAPathAliasingThePlatformSidecarIsRefusedAndTheHostKeepsServing() async throws {
        try await assertRefusedAlias(detail: "sink=audit reason=protected_path resource=platform_config") { session, alias in
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: session.environment.platformConfigFile)
            return session.environment.platformConfigFile
        }
    }

    /// The audit path is an alias `makeAlias` creates in the root, of the protected file it returns. The first row is refused, with one
    /// fixed event on the actual stream and in the events file; the protected file keeps its bytes and inode; the next request is still
    /// served, its row counted as a drop; and the Stop through the client completes.
    @RuntimeActor private func assertRefusedAlias(
        detail: String,
        _ makeAlias: (StateRootSession, URL) throws -> URL
    ) async throws {
        var protected: URL?
        let composed = try await compose { logging, session in
            let alias = session.environment.configDirectory.appendingPathComponent("audit-alias.ndjson")
            protected = try makeAlias(session, alias)
            logging.auditLogEnabled = true
            logging.auditLogPath = alias.path
        }
        let protectedFile = try XCTUnwrap(protected)
        let originPort = try await startOrigin()
        let proxyPort = try await startProxy(composed)
        // Taken after the Start's own commit, so only the audit writer could change it from here.
        let before = try writerLeaseFingerprint(protectedFile)
        let witness = try await composed.control.subscribe(.live, deadline: deadline())
        defer { witness.cancel() }
        guard case .baseline = try await witness.next(deadline()) else { return XCTFail("the witness stream opens with its baseline") }

        try await request(through: proxyPort, origin: originPort, host: composed.host, served: 1)
        var streamed: [String] = []
        for _ in 0..<256 where streamed.isEmpty {
            guard case .events(let batch) = try await witness.next(.after(.seconds(10), from: ContinuousClock.now)) else { continue }
            for case .known(let event) in batch.events where event.event == RecordFileDestinationGate.eventName {
                streamed.append(event.detail ?? "")
            }
        }
        XCTAssertEqual(streamed, [detail], "the refusal reaches the actual stream with fixed codes only")

        try await request(through: proxyPort, origin: originPort, host: composed.host, served: 2)
        let report = await composed.host.flushEvents()
        XCTAssertEqual(try writerLeaseFingerprint(protectedFile), before, "the refused writer left the protected file as it was")
        XCTAssertEqual(report.audit, .drained)
        XCTAssertEqual(report.auditStatistics.writtenRecords, 0)
        XCTAssertEqual(report.auditStatistics.failedRecords, 1, "the first row is the refused one")
        XCTAssertEqual(report.auditStatistics.droppedRecords, 1, "a row after the refusal is dropped, never written")
        let decoder = CanonicalJSON.decoder()
        let written = try String(contentsOf: composed.environment.eventsFile, encoding: .utf8).split(separator: "\n")
            .map { try decoder.decode(RuntimeEvent.self, from: Data($0.utf8)) }
            .filter { $0.event == RecordFileDestinationGate.eventName }
        XCTAssertEqual(written.map(\.detail), [detail], "the events file records the one refusal")

        try await stopProxy(composed)
    }
}

/// Completes its promise at a connection's first read: the response has begun to arrive.
private final class FirstReadSignal: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let read: EventLoopPromise<Void>

    init(_ read: EventLoopPromise<Void>) {
        self.read = read
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        read.succeed(())
    }

    func channelInactive(context: ChannelHandlerContext) {
        read.succeed(())
        context.fireChannelInactive()
    }
}

private final class AuditReplies: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let received: NIOLockedValueBox<String>
    init(_ received: NIOLockedValueBox<String>) { self.received = received }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = unwrapInboundIn(data)
        received.withLockedValue { collected in
            if collected.utf8.count + bytes.readableBytes <= 16_384 { collected += String(buffer: bytes) }
        }
    }
}

private final class AuditOrigin: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    private var path = ""
    private var uploaded = 0

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head): path = head.uri
        case .body(let body): uploaded += body.readableBytes
        case .end:
            let reply: String
            if path.hasPrefix("/unavailable"), uploaded == 4 {
                reply = "503 Service Unavailable\r\nContent-Length: 5\r\n\r\nlater"
            } else if path.hasPrefix("/missing") {
                reply = "404 Not Found\r\nContent-Length: 4\r\n\r\ngone"
            } else if path == "/partial" {
                reply = "200 OK\r\nContent-Length: 8\r\n\r\nabc"
            } else {
                reply = "200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            context.writeAndFlush(NIOAny(context.channel.allocator.buffer(string: "HTTP/1.1 " + reply)), promise: nil)
        }
    }
}
