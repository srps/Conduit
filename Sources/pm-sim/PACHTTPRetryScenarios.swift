// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import ProxyKernel
import ProxyPAC

/// Each listener counts actual HTTP requests. A strict-mode reachability probe opens a socket but sends no POST.
enum PACHTTPRetryScenarios {
    private final class Plan: PacEvaluator, PacScriptEvaluating, Sendable {
        let entries: [String]
        init(_ entries: [String]) { self.entries = entries }
        func fetchPAC(from urlString: String) async throws -> String { "synthetic PAC" }
        func makeEvaluator(pacScript: String) throws -> any PacScriptEvaluating { self }
        func resolveProxyChain(for url: URL) throws -> [String] { entries }
        func routeChain(for entries: [String]) -> PACChain { CFPACEvaluator().routeChain(for: entries) }
    }

    private struct Counts: Sendable {
        var heads = 0
        var complete = 0
        var partialBytes = 0
    }

    private final class Receiver: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        let counts: NIOLockedValueBox<Counts>
        let answer: Bool
        var body = ByteBuffer()
        var cuttingShort = false

        init(counts: NIOLockedValueBox<Counts>, answer: Bool) {
            self.counts = counts
            self.answer = answer
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                cuttingShort = head.uri.hasSuffix("/partial")
                counts.withLockedValue { $0.heads += 1 }
                body.clear()
            case .body(var chunk):
                if cuttingShort {
                    counts.withLockedValue { $0.partialBytes += chunk.readableBytes }
                    context.close(promise: nil)
                    return
                }
                guard chunk.readableBytes <= 4 - body.readableBytes else {
                    context.close(promise: nil)
                    return
                }
                body.writeBuffer(&chunk)
            case .end:
                if String(buffer: body) == "NOTE" { counts.withLockedValue { $0.complete += 1 } }
                guard answer else { return }
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                context.writeAndFlush(NIOAny(ByteBuffer(string: reply)), promise: nil)
            }
        }
    }

    @RuntimeActor
    static func run(verbose: Bool) async throws -> ScenarioResult {
        let started = Date()
        let group = MultiThreadedEventLoopGroup.singleton
        var assertions: [ScenarioAssertion] = []
        var notes: [String] = []

        func listen(_ counts: NIOLockedValueBox<Counts>, answer: Bool) async throws -> Channel {
            let listener = try await ServerBootstrap(group: group)
                .childChannelOption(ChannelOptions.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: 512))
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .dropBytes)))
                        try channel.pipeline.syncOperations.addHandler(Receiver(counts: counts, answer: answer))
                    }
                }.bind(host: "127.0.0.1", port: 0).get()
            ScenarioCleanup.register { listener.close(promise: nil) }
            return listener
        }

        let silent = NIOLockedValueBox(Counts())
        let healthy = NIOLockedValueBox(Counts())
        let direct = NIOLockedValueBox(Counts())
        let silentProxy = try await listen(silent, answer: false)
        let healthyProxy = try await listen(healthy, answer: true)
        let origin = try await listen(direct, answer: true)
        let dead = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        guard let first = silentProxy.localAddress?.port, let second = healthyProxy.localAddress?.port,
              let target = origin.localAddress?.port, let unavailable = dead.localAddress?.port else {
            throw ScenarioExecutionError(message: "PAC retry listeners need four distinct loopback ports (#430).")
        }
        try await dead.close().get()
        let timedOut = "PROXY 127.0.0.1:\(first)"
        let working = "PROXY 127.0.0.1:\(second)"
        let refused = "PROXY 127.0.0.1:\(unavailable)"
        func exercise(
            _ label: String, _ routes: [String], strict: Bool = false, status: Int, expected: [Int],
            retry: String? = nil, partial: Bool = false
        ) async throws {
            let receivers = [silent, healthy, direct]
            let before = receivers.map { $0.withLockedValue { $0 } }
            var config = ProxyConfig.testFixture()
            config.localHost = "127.0.0.1"
            config.localPort = 0
            config.socksEnabled = false
            config.localPACEnabled = false
            config.pacRoutingEnabled = true
            config.pacURL = "https://pac.example.test/plan"
            config.strictMode = strict
            config.noProxyHosts = []
            config.forceProxyHosts = []
            config.upstreamResponseTimeoutSeconds = 1
            config.upstreams = [UpstreamProxy(name: "Healthy", host: "127.0.0.1", port: second, priority: 0)]
            let fixed = config
            let events = RuntimeEventLog(capacity: 32)
            let audit = RecordingConnectionAuditSink(capacity: 4)
            let engine = PACRoutingEngine(configProvider: { fixed }, resolver: Plan(routes))
            try await engine.refresh(force: true)
            let logger = ConsoleLogSink(minLevel: verbose ? .debug : .error)
            let server = LocalProxyServer(
                logger: logger, configProvider: { fixed }, directModeProvider: { (false, .none) },
                authenticatorProvider: { _ in NoSignInAuthenticator(onSignInRequested: { _ in }) },
                directConnectDetector: DirectConnectDetector(group: group, logger: logger),
                pacRoutingEngine: engine, auditSink: audit, onConnectionOpened: { _ in }, onConnectionClosed: { _ in }, onRequestCompleted: { _, _ in },
                eventSink: { events.append($0) }
            )
            try await server.start()
            ScenarioCleanup.register { await server.stop() }
            guard let port = server.listeningPort else { throw ScenarioExecutionError(message: "PAC retry listener did not start (#430).") }
            let host = "127.0.0.1:\(target)"
            let path = partial ? "partial" : "records"
            let content = partial ? String(repeating: "x", count: 8_192) : "NOTE"
            let reply = try await RawHTTPAuditClient.request(
                group: group, host: "127.0.0.1", port: port,
                request: "POST http://\(host)/\(path) HTTP/1.1\r\nHost: \(host)\r\nContent-Length: \(content.utf8.count)\r\n\r\n\(content)"
            )
            try await audit.waitForFirstRecord()
            await server.stop()
            let rows = audit.records()
            let chosen = retry ?? String(routes[0].dropFirst("PROXY ".count))
            let applied = routes.filter { !strict || $0 != "DIRECT" }.joined(separator: "; ")
            let disposition: ConnectionAuditRecord.Outcome = status == 200 ? .success : .failure(reason: "upstream")
            assertions.append(.init(
                "\(label) must audit one POST on \(chosen) with the effective PAC order and no replayed bytes (#434)",
                rows.count == 1 && rows.first?.chosenUpstream == chosen && rows.first?.pacDecision == applied
                    && rows.first?.bytesSent == content.utf8.count && rows.first?.outcome == disposition
            ))
            let after = receivers.map { $0.withLockedValue { $0 } }
            let heads = zip(after, before).map { $0.heads - $1.heads }
            let complete = zip(after, before).map { $0.complete - $1.complete }
            notes.append("\(label) silent/healthy/direct heads=\(heads) complete=\(complete) status=\(reply.prefix(12))")
            assertions.append(.init(
                "\(label) must return \(status) and send exactly \(expected) requests in PAC order (#430)",
                reply.hasPrefix("HTTP/1.1 \(status)") && heads == expected && complete == (partial ? [0, 0, 0] : expected)
            ))
            if partial {
                let read = after[0].partialBytes - before[0].partialBytes
                assertions.append(.init("the first proxy closed partway through the POST body (#430)", read > 0 && read < content.utf8.count))
            }
            let retries = events.events.filter { $0.event == "routing.http_pac_retry" }
            let reported = retry.map { next in
                retries.count == 1 && retries.first?.detail?.contains("next=\(next) beforeExchange=true") == true
            } ?? retries.isEmpty
            assertions.append(.init("\(label) must report exactly the chosen alternatives (#430)", reported))
        }

        try await exercise("timely", [working, "DIRECT"], status: 200, expected: [0, 1, 0])
        try await exercise("lost reply", [timedOut, working, "DIRECT"], status: 502, expected: [1, 0, 0])
        try await exercise("partial body", [timedOut, working, "DIRECT"], status: 502, expected: [1, 0, 0], partial: true)
        try await exercise("strict lost reply", [timedOut, "DIRECT"], strict: true, status: 502, expected: [1, 0, 0])
        try await exercise("next proxy", [refused, working, "DIRECT"], status: 200, expected: [0, 1, 0], retry: "127.0.0.1:\(second)")
        try await exercise("explicit DIRECT", [refused, "DIRECT"], status: 200, expected: [0, 0, 1], retry: "DIRECT")
        try await exercise("no DIRECT", [refused], status: 502, expected: [0, 0, 0])
        try await exercise("strict failed dial", [refused, "DIRECT"], strict: true, status: 502, expected: [0, 0, 0])
        return ScenarioResult(
            name: "pac-http-retry", clientCount: notes.count, clientsOpened: notes.count, clientsWithFirstByte: notes.count,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }
}
