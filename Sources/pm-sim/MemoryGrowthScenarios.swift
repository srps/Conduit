// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import PlatformMac
import ProxyKernel

/// `pm-sim memory-growth`: repeated work leaves no memory behind.
///
/// All the work runs once to fill pools and caches, then again, and the live heap blocks before and after are compared. A
/// round past the limit is followed by another, up to `maximumRounds`: a leak grows in each, while a pool that the first run
/// left partly empty fills once. A count is the lowest of several, because CFNetwork frees a finished session seconds after
/// it is invalidated.
///
/// It counts the whole process, so it is not part of `all`: run it in a process of its own. DNS over HTTPS runs here over
/// plain HTTP on loopback, so a leak that needs TLS, a real network or a real Kerberos library does not show.
enum MemoryGrowthScenarios {
    private struct Failure: Error { let message: String }

    /// Repeated runs without a leak differ by up to about 1,500 blocks. A leaked connection or web request is dozens of
    /// blocks, so the operation counts below are enough to pass this. They stay small because every connection holds one of
    /// the machine's 16,384 ephemeral ports for 30 seconds after it closes, and the running Conduit needs those too.
    private static let maximumGrowth = 3000
    private static let maximumRounds = 3
    private static let publicIP = "198.51.100.30"

    private struct Work {
        let name: String
        let operations: Int
        let run: @RuntimeActor () async throws -> Void
    }

    @RuntimeActor
    static func run(verbose: Bool) async throws -> ScenarioResult {
        let started = Date()
        let group = MultiThreadedEventLoopGroup.singleton
        let logger = ConsoleLogSink(minLevel: verbose ? .debug : .error)

        let origin = FakeOrigin(group: group, behavior: .echo)
        try await origin.start()
        let upstream = FakeUpstreamProxy(
            group: group, originHost: "127.0.0.1", originPort: origin.port,
            plainHTTPResponse: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        try await upstream.start()
        // An answer that is never cached, so every lookup goes out.
        let doh = ScriptedHTTPProxy(group: group, mode: .answer(ip: publicIP, ttl: 0))
        ScenarioCleanup.register { await doh.stop() }
        try await doh.start()

        var config = ProxyConfig.testFixture()
        config.localHost = "127.0.0.1"
        config.localPort = 0
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.noProxyHosts = []
        config.forceProxyHosts = []
        config.dnsEntries = []
        config.dohProviders = ["http://127.0.0.1:\(doh.port)/dns-query"]
        config.upstreams = [UpstreamProxy(name: "Fake", host: "127.0.0.1", port: upstream.port, priority: 0)]
        let fixed = config

        let server = LocalProxyServer(
            logger: logger, configProvider: { fixed }, directModeProvider: { (false, .none) },
            authenticatorProvider: { _ in MockAuthenticator() },
            directConnectDetector: DirectConnectDetector(group: group, logger: DiscardingLogSink()),
            pacRoutingEngine: nil, onConnectionOpened: { _ in }, onConnectionClosed: { _ in },
            onRequestCompleted: { _, _ in }, sockets: OutboundSocketRegistry.standalone())
        try await server.start()
        ScenarioCleanup.register { await server.stop() }
        guard let proxyPort = server.listeningPort else { throw Failure(message: "the proxy has no listening port") }

        let dohPort = doh.port
        let forwarder = LocalDNSForwarder(
            group: group, logger: logger, configProvider: { fixed }, localProxyPort: { dohPort })
        ScenarioCleanup.register { await forwarder.stop() }
        try await forwarder.start(host: "127.0.0.1", port: 0)
        guard let dnsPort = forwarder.listeningPort else { throw Failure(message: "the DNS forwarder has no listening port") }
        let resolver = DoHOriginResolver(logger: logger, configProvider: { fixed }, localProxyPort: { dohPort })
        let nextName = NIOLockedValueBox(0)
        func freshName() -> String { "name-\(nextName.withLockedValue { $0 += 1; return $0 }).example" }

        let works = [
            Work(name: "CONNECT tunnels", operations: 500) {
                let request = "CONNECT origin.example:443 HTTP/1.1\r\nHost: origin.example:443\r\n\r\n"
                try await concurrently(500) { try await exchange(port: proxyPort, request: request, then: "ping", until: "ping") }
            },
            Work(name: "HTTP requests", operations: 500) {
                let request = "GET http://origin.example/ HTTP/1.1\r\nHost: origin.example\r\nConnection: close\r\n\r\n"
                try await concurrently(500) { try await exchange(port: proxyPort, request: request, then: nil, until: "ok") }
            },
            Work(name: "DNS lookups", operations: 200) {
                for index in 0..<200 {
                    if index % 20 == 0 { forwarder.resetUpstreamTransports(reason: "network_change") }
                    let query = DNSWireFormat.buildQuery(domain: freshName(), txID: UInt16(index), qtype: 1)
                    let answer = try await DNSProbe.overUDP(query: query, port: dnsPort, timeout: 12)
                    guard answer.flatMap({ DNSWireFormat.firstIPv4Answer(in: $0)?.ip }) == publicIP else {
                        throw Failure(message: "DNS lookup \(index) was not answered")
                    }
                }
            },
            Work(name: "origin lookups", operations: 200) {
                for _ in 0..<200 {
                    _ = try await resolver.resolveOrigin(host: freshName(), port: 443, on: group.next()).get()
                }
            },
        ]

        for work in works { try await work.run() }
        var before = try await settledBlocks()
        var notes: [String] = []
        var kept = true
        for round in 1...maximumRounds where kept {
            for work in works {
                let began = ContinuousClock.now
                try await work.run()
                notes.append("\(work.operations) \(work.name) in \(began.duration(to: .now))")
            }
            let after = try await settledBlocks()
            let growth = Int(after) - Int(before)
            notes.append("round \(round), live heap blocks: \(before) before, growth \(growth), limit \(maximumGrowth)")
            kept = growth > maximumGrowth
            before = after
        }
        if kept {
            notes.append(
                "Repeated work left memory behind in each of \(maximumRounds) rounds. Conduit runs for weeks, so this grows without limit. To find what is kept, run "
                    + "this scenario with fewer kinds of work and compare `heap <pid>` before and after. If the new memory is a cache, "
                    + "give it a bound and make the first run here fill it. The reason for this check is in #424.")
        }

        let operations = works.reduce(0) { $0 + $1.operations }
        return ScenarioResult(
            name: "memory-growth", clientCount: operations, clientsOpened: operations, clientsWithFirstByte: operations,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [.init("repeated work leaves no memory behind", !kept)], notes: notes)
    }

    private static func settledBlocks() async throws -> UInt64 {
        var lowest = UInt64.max
        for _ in 0..<20 {
            try await Task.sleep(for: .seconds(1))
            lowest = min(lowest, try ProcessMemory.current().heapBlocks)
        }
        return lowest
    }

    private static func concurrently(_ count: Int, _ body: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for _ in 0..<20 {
                tasks.addTask { for _ in 0..<(count / 20) { try await body() } }
            }
            try await tasks.waitForAll()
        }
    }

    /// Sends `request`, then `payload` once a CONNECT is answered, and closes after a reply that ends in `last`.
    private static func exchange(port: Int, request: String, then payload: String?, until last: String) async throws {
        let done = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        let client: Channel
        do {
            client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelInitializer { $0.pipeline.addHandler(ExchangeHandler(payload: payload, last: last, done: done)) }
                .connect(host: "127.0.0.1", port: port).get()
        } catch {
            done.fail(error)
            throw error
        }
        client.writeAndFlush(client.allocator.buffer(string: request), promise: nil)
        let timeout = client.eventLoop.scheduleTask(in: .seconds(20)) { client.close(promise: nil) }
        defer { timeout.cancel() }
        try await done.futureResult.get()
        try await client.closeFuture.get()
    }

    private final class ExchangeHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private var payload: String?
        private let last: String
        private let done: EventLoopPromise<Void>
        private var text = ""
        private var finished = false

        init(payload: String?, last: String, done: EventLoopPromise<Void>) {
            self.payload = payload
            self.last = last
            self.done = done
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            text += String(buffer: unwrapInboundIn(data))
            guard text.contains("\r\n\r\n"), !finished else { return }
            if let payload {
                self.payload = nil
                guard text.hasPrefix("HTTP/1.1 200") else { return context.close(promise: nil) }
                context.channel.writeAndFlush(context.channel.allocator.buffer(string: payload), promise: nil)
            } else if text.hasSuffix(last) {
                finished = true
                done.succeed(())
                context.close(promise: nil)
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            if !finished {
                finished = true
                done.fail(Failure(message: "the connection closed after: \(text.prefix(80))"))
            }
            context.fireChannelInactive()
        }
    }
}
