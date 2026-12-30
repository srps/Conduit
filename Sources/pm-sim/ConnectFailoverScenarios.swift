// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import ProxyKernel

/// `pm-sim failover-connect` (#310): an upstream that served a tunnel dies, and the next CONNECTs reach the live one on their
/// first retry. It runs the real pool and CONNECT coordinator against loopback upstreams, and reads what each was asked.
enum ConnectFailoverScenarios {
    /// Opens every tunnel until it dies, except to a site it blocks. A dead one still accepts and closes at the first request, so it can
    /// say it was asked.
    private final class Upstream: @unchecked Sendable {
        private let asked = NIOLockedValueBox<[String]>([])
        private let dead = NIOLockedValueBox(false)
        private let blocked: String?
        private var channel: Channel?

        init(blocking blocked: String? = nil) { self.blocked = blocked }

        var port: Int { channel?.localAddress?.port ?? 0 }
        var endpoint: String { "127.0.0.1:\(port)" }

        func start(group: EventLoopGroup) async throws {
            let asked = self.asked, dead = self.dead, blocked = self.blocked
            channel = try await ServerBootstrap(group: group)
                .childChannelInitializer { $0.pipeline.addHandler(Handler(asked: asked, dead: dead, blocked: blocked)) }
                .bind(host: "127.0.0.1", port: 0).get()
        }

        func die() { dead.withLockedValue { $0 = true } }
        func stop() { channel?.close(promise: nil) }
        func times(_ target: String) -> Int { asked.withLockedValue { $0.count { $0.hasPrefix("CONNECT \(target) ") } } }

        private final class Handler: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            private let asked: NIOLockedValueBox<[String]>
            private let dead: NIOLockedValueBox<Bool>
            private let blocked: String?
            private var pending = ""

            init(asked: NIOLockedValueBox<[String]>, dead: NIOLockedValueBox<Bool>, blocked: String?) {
                self.asked = asked
                self.dead = dead
                self.blocked = blocked
            }

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buffer = unwrapInboundIn(data)
                pending += buffer.readString(length: buffer.readableBytes) ?? ""
                guard let end = pending.range(of: "\r\n\r\n") else { return }
                let line = pending.prefix { $0 != "\r\n" }
                asked.withLockedValue { $0.append(String(line)) }
                pending.removeSubrange(..<end.upperBound)
                guard !dead.withLockedValue({ $0 }) else { return context.close(promise: nil) }
                let blocks = blocked.map { line.hasPrefix("CONNECT \($0) ") } ?? false
                let reply = context.channel.allocator.buffer(string: blocks
                    ? "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n" : "HTTP/1.1 200 Connection established\r\n\r\n")
                context.writeAndFlush(NIOAny(reply), promise: nil)
            }
        }
    }

    @RuntimeActor
    static func run(verbose: Bool) async throws -> ScenarioResult {
        let started = Date(), group = MultiThreadedEventLoopGroup.singleton
        let logger = ConsoleLogSink(minLevel: verbose ? .debug : .error)
        var assertions: [ScenarioAssertion] = []
        func check(_ label: String, _ holds: Bool) { assertions.append(.init(label, holds)) }

        for count in [2, 3] {
            let upstreams = (0..<count).map { _ in Upstream() }
            for upstream in upstreams {
                ScenarioCleanup.register { upstream.stop() }
                try await upstream.start(group: group)
            }
            var config = GenericDefaults.shared.makeConfig()
            config.upstreams = upstreams.enumerated().map { index, upstream in
                UpstreamProxy(name: "u\(index)", host: "127.0.0.1", port: upstream.port, priority: index)
            }
            let fixed = config, events = NIOLockedValueBox<[RuntimeEvent]>([])
            let sink: @Sendable (RuntimeEvent) -> Void = { event in events.withLockedValue { $0.append(event) } }
            let pool = ConnectionPool(
                group: group, logger: logger, configProvider: { fixed },
                authenticatorProvider: { _ in MockAuthenticator() }, eventSink: sink
            )
            ScenarioCleanup.register { pool.closeAll() }
            let coordinator = CONNECTCoordinator(
                pool: pool, authenticatorProvider: { _ in MockAuthenticator() }, logger: logger, eventSink: sink
            )
            /// The endpoint that opened the tunnel, or `nil`.
            func connect(_ target: String) async -> String? {
                do {
                    let tunnel = try await coordinator.connectUpstreamTunnel(target: target).get()
                    try await tunnel.channel.close().get()
                    return tunnel.endpoint
                } catch {
                    logger.log(.info, "\(target): \(error)", category: .proxy)
                    return nil
                }
            }

            let first = await connect("before.test:443")
            check("\(count) upstreams: a tunnel opens while all are up", first != nil)
            // The one that has a latency, which today's ranking prefers.
            upstreams.first { $0.endpoint == first }?.die()
            var failedOver = 0
            for request in 0..<6 {
                let target = "after\(request).test:443"
                let opened = await connect(target)
                check("\(count) upstreams: \(target) opens through a live upstream", opened != nil && opened != first)
                check("\(count) upstreams: \(target) asks no upstream twice", upstreams.allSatisfy { $0.times(target) <= 1 })
                if upstreams.contains(where: { $0.endpoint == first && $0.times(target) > 0 }) { failedOver += 1 }
            }
            check("\(count) upstreams: a request met the dead one", failedOver > 0)
            let moves = events.withLockedValue { $0 }.filter { $0.event == "upstream.failover" }.compactMap(\.detail)
            check("\(count) upstreams: the move is reported, from the dead one", moves.contains { $0.contains("from=\(first ?? "-") ") })
            for move in moves {
                let fields = Dictionary(move.split(separator: " ").compactMap { field -> (String, String)? in
                    let parts = field.split(separator: "=", maxSplits: 1).map(String.init)
                    return parts.count == 2 ? (parts[0], parts[1]) : nil
                }, uniquingKeysWith: { $1 })
                let named = upstreams.first { $0.endpoint == fields["to"] }
                check("\(count) upstreams: the upstream it names was asked (\(move))", (named?.times(fields["target"] ?? "") ?? 0) == 1)
            }

            upstreams.forEach { $0.die() }
            let none = await connect("nobody.test:443")
            check("\(count) upstreams: with all dead the request fails", none == nil)
            check("\(count) upstreams: after it asked each one once", upstreams.allSatisfy { $0.times("nobody.test:443") == 1 })
        }

        return ScenarioResult(
            name: "failover-connect", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0, clientsClosedEarly: 0, totalBytes: 0,
            durationSeconds: Date().timeIntervalSince(started), aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0,
            assertions: assertions, notes: []
        )
    }

    /// `pm-sim blocked-site` (decision 0075): one upstream refuses a site by policy. However often a user opens that site, the upstream
    /// stays in use for the others, with the latency it had. The same upstream then dies, which must still count.
    @RuntimeActor
    static func blockedSite(verbose: Bool) async throws -> ScenarioResult {
        let started = Date(), group = MultiThreadedEventLoopGroup.singleton
        let logger = ConsoleLogSink(minLevel: verbose ? .debug : .error)
        var assertions: [ScenarioAssertion] = []
        func check(_ label: String, _ holds: Bool) { assertions.append(.init(label, holds)) }

        let blocker = Upstream(blocking: "blocked.test:443"), other = Upstream()
        for upstream in [blocker, other] {
            ScenarioCleanup.register { upstream.stop() }
            try await upstream.start(group: group)
        }
        var config = GenericDefaults.shared.makeConfig()
        config.health.circuitBreakerWindowSeconds = 0
        config.upstreams = [("blocker", blocker), ("other", other)].enumerated().map { index, named in
            UpstreamProxy(name: named.0, host: "127.0.0.1", port: named.1.port, priority: index)
        }
        let fixed = config, events = NIOLockedValueBox<[RuntimeEvent]>([])
        let sink: @Sendable (RuntimeEvent) -> Void = { event in events.withLockedValue { $0.append(event) } }
        let pool = ConnectionPool(
            group: group, logger: logger, configProvider: { fixed },
            authenticatorProvider: { _ in MockAuthenticator() }, eventSink: sink
        )
        ScenarioCleanup.register { pool.closeAll() }
        let coordinator = CONNECTCoordinator(
            pool: pool, authenticatorProvider: { _ in MockAuthenticator() }, logger: logger, eventSink: sink
        )
        func connect(_ target: String, through chain: [UpstreamProxy]) async -> String? {
            do {
                let tunnel = try await coordinator.connectUpstreamTunnel(target: target, proxyChain: chain).get()
                try await tunnel.channel.close().get()
                return tunnel.endpoint
            } catch {
                logger.log(.info, "\(target): \(error)", category: .proxy)
                return nil
            }
        }
        func status() -> UpstreamRuntimeStatus? { pool.upstreamStatuses().first { $0.name == "blocker" } }
        func opened() -> Int { events.withLockedValue { $0.count { $0.event == "upstream.circuit_opened" } } }

        let allowed = await connect("allowed.test:443", through: [config.upstreams[0]])
        check("the upstream opens an allowed site", allowed == blocker.endpoint)
        let latency = status()?.ewmaLatencyMS
        check("and has a measured latency", latency != nil)

        let visits = config.circuitFailureThreshold * 2
        for _ in 0..<visits {
            let endpoint = await connect("blocked.test:443", through: config.upstreams)
            check("the other upstream opens the blocked site", endpoint == other.endpoint)
        }
        check("the blocking upstream was asked every time", blocker.times("blocked.test:443") == visits)
        check("its replies count no failure", status()?.consecutiveFailures == 0)
        check("it stays in use", status()?.circuitState == .closed && opened() == 0)
        check("its quick refusals leave its latency alone", status()?.ewmaLatencyMS == latency)

        blocker.die()
        for _ in 0..<config.circuitFailureThreshold { _ = await connect("allowed.test:443", through: [config.upstreams[0]]) }
        check("once it dies, it goes out of use", status()?.circuitState == .open && opened() == 1)

        return ScenarioResult(
            name: "blocked-site", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0, clientsClosedEarly: 0, totalBytes: 0,
            durationSeconds: Date().timeIntervalSince(started), aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0,
            assertions: assertions, notes: []
        )
    }
}
