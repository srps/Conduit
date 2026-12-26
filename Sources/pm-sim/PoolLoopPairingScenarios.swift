// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import ProxyKernel

/// Which event loop the pool's upstream connection lives on, relative to the
/// client channel an exchange writes to. Through the real pool over loopback,
/// on a group of exactly two loops with one client channel on each:
///
/// - with nothing idle, the connection is dialed on the client's loop;
/// - a client on the other loop reuses that connection: no second dial, so
///   no second authentication handshake;
/// - with an idle connection on each loop, each client's exchange takes the
///   one on its own loop.
///
/// The upstream names the connection each request arrived on by its peer
/// port, so the scenario reads which connection an exchange used from the
/// wire and not from the pool. Every wait has a fixed bound; cleanup closes
/// the pools, the fixtures and the group whether the scenario passes or not.
enum PoolLoopPairingScenarios {
    private static let name = "pool-client-loop-pairing"
    private static let fixtureBound = TimeAmount.seconds(5)
    private static let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "http://origin.test/",
                                              headers: ["Host": "origin.test"])

    private struct FixtureDeadline: Error, CustomStringConvertible {
        let waitingFor: String
        var description: String { "waited longer than the fixture bound for \(waitingFor)" }
    }

    @RuntimeActor
    static func clientLoopPairing(verbose: Bool) async throws -> ScenarioResult {
        let started = Date()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        ScenarioCleanup.register {
            do {
                try await group.shutdownGracefully()
            } catch {
                print("fixture event loop group shutdown: \(error)")
            }
        }
        let loops = Array(group.makeIterator())
        let logger = ConsoleLogSink(minLevel: verbose ? .debug : .warning)
        let observed = NIOLockedValueBox(UpstreamObservation())

        let upstream = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                let admitted = observed.withLockedValue { state -> Bool in
                    state.accepted += 1
                    guard state.accepted <= UpstreamObservation.connectionCapacity else {
                        state.refused += 1
                        return false
                    }
                    return true
                }
                guard admitted else {
                    return channel.eventLoop.makeFailedFuture(ScenarioExecutionError(message: "upstream connection over the fixture bound"))
                }
                return channel.pipeline.addHandler(PortNamingUpstream(observed: observed))
            }
            .bind(host: "127.0.0.1", port: 0).get()
        ScenarioCleanup.register { await closeFixture(upstream) }
        // What the pool forwards to a client channel goes here and is dropped.
        let sink = try await ServerBootstrap(group: group)
            .childChannelInitializer { $0.eventLoop.makeSucceededVoidFuture() }
            .bind(host: "127.0.0.1", port: 0).get()
        ScenarioCleanup.register { await closeFixture(sink) }
        guard let upstreamPort = upstream.localAddress?.port, let sinkPort = sink.localAddress?.port else {
            throw ScenarioExecutionError(message: "a fixture listener has no port")
        }

        var clients: [Channel] = []
        for loop in loops {
            let client = try await ClientBootstrap(group: loop)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(HTTPResponseEncoder()) }
                }
                .connect(host: "127.0.0.1", port: sinkPort).get()
            ScenarioCleanup.register { await closeFixture(client) }
            clients.append(client)
        }
        let clientsOnTheirLoops = clients.count == 2 && zip(clients, loops).allSatisfy { $0.eventLoop === $1 }
            && clients[0].eventLoop !== clients[1].eventLoop

        var config = ProxyConfig()
        config.upstreams = [UpstreamProxy(name: "Port naming", host: "127.0.0.1", port: upstreamPort, priority: 0)]
        let frozenConfig = config
        let makePool = {
            let pool = ConnectionPool(group: group, logger: logger, configProvider: { frozenConfig },
                                      authenticatorProvider: { _ in MockAuthenticator() })
            ScenarioCleanup.register { pool.closeAll() }
            return pool
        }
        var completed = 0

        // Nothing idle: the first exchange dials. The second client is on the other loop and must reuse.
        let cold = makePool()
        _ = try await within(cold.streamingExchange(head: head, body: nil, clientChannel: clients[1]), "the first exchange")
        completed += 1
        let dialed = cold.allConnectionSnapshot
        let dialedOnClientLoop = dialed.count == 1 && dialed.allSatisfy { $0.channel.eventLoop === clients[1].eventLoop }
        _ = try await within(cold.streamingExchange(head: head, body: nil, clientChannel: clients[0]), "the exchange from the other loop")
        completed += 1
        let reused = cold.allConnectionSnapshot
        let acceptedByCold = observed.withLockedValue { $0.accepted }
        let reusedAcrossLoops = reused.map(\.id) == dialed.map(\.id) && acceptedByCold == 1
            && observed.withLockedValue { Set($0.requestPeerPorts).count == 1 }
        cold.closeAll()

        // One idle connection on each loop: each client must take its own.
        let warm = makePool()
        try await within(warm.prewarmConnections(perUpstream: 2), "the prewarm")
        let idle = warm.allConnectionSnapshot
        let spread = idle.count == 2 && Set(idle.map { ObjectIdentifier($0.channel.eventLoop) }).count == 2
        var rodeOwnLoop: [Bool] = []
        for client in clients {
            let before = observed.withLockedValue { $0.requestPeerPorts.count }
            _ = try await within(warm.streamingExchange(head: head, body: nil, clientChannel: client), "a prewarmed exchange")
            completed += 1
            let usedPort = observed.withLockedValue { $0.requestPeerPorts.dropFirst(before).first }
            let ownPort = try await idle.first { $0.channel.eventLoop === client.eventLoop }?.channel.connectedLocalPort()
            rodeOwnLoop.append(usedPort != nil && usedPort == ownPort)
        }
        let acceptedInAll = observed.withLockedValue { $0.accepted }
        warm.closeAll()

        let seen = observed.withLockedValue { $0 }
        return ScenarioResult(
            name: name, clientCount: 4, clientsOpened: completed, clientsWithFirstByte: completed,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("the two client channels are on the group's two loops", clientsOnTheirLoops),
                .init("with nothing idle, the upstream connection was dialed on the client's loop", dialedOnClientLoop),
                .init("a client on the other loop reused that connection: no second dial", reusedAcrossLoops),
                .init("prewarming two connections put one on each loop", spread),
                .init("each client's exchange rode the idle connection on its own loop", rodeOwnLoop == [true, true]),
                .init("the prewarmed exchanges dialed nothing more", acceptedInAll == acceptedByCold + 2),
                .init("every exchange completed", completed == 4 && seen.requestPeerPorts.count == 4),
                .init("no connection or request exceeded the fixture bounds", seen.refused == 0),
            ],
            notes: [
                "acceptedConnections=\(seen.accepted) requests=\(seen.requestPeerPorts.count)",
                "Mock Negotiate credentials over loopback; a group of two loops owned by the scenario",
            ]
        )
    }

    /// `future`, or a `FixtureDeadline` once `fixtureBound` has passed.
    private static func within<T: Sendable>(_ future: EventLoopFuture<T>, _ waitingFor: String) async throws -> T {
        let bounded = future.eventLoop.makePromise(of: T.self)
        let deadline = future.eventLoop.scheduleTask(in: fixtureBound) {
            bounded.fail(FixtureDeadline(waitingFor: waitingFor))
        }
        future.whenComplete { result in
            deadline.cancel()
            bounded.completeWith(result)
        }
        return try await bounded.futureResult.get()
    }

    private static func closeFixture(_ channel: Channel) async {
        do {
            try await channel.close().get()
        } catch ChannelError.alreadyClosed {
        } catch {
            print("fixture channel close: \(error)")
        }
    }
}

/// What the upstream saw, bounded: more connections or requests than these
/// are refused and counted.
private struct UpstreamObservation: Sendable {
    static let connectionCapacity = 4
    static let requestCapacity = 8

    var accepted = 0
    var refused = 0
    /// The peer port of the connection each request arrived on, in arrival order.
    var requestPeerPorts: [Int] = []
}

/// A keep-alive upstream that answers every bodiless GET `200` and records
/// which connection it arrived on. Per-connection state is confined to its
/// channel's event loop.
private final class PortNamingUpstream: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private static let ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n"
    private static let headCapacity = 8_192

    private let observed: NIOLockedValueBox<UpstreamObservation>
    private var received = ""

    init(observed: NIOLockedValueBox<UpstreamObservation>) {
        self.observed = observed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        guard buffer.readableBytes <= Self.headCapacity - received.utf8.count else {
            observed.withLockedValue { $0.refused += 1 }
            context.close(promise: nil)
            return
        }
        received += buffer.readString(length: buffer.readableBytes) ?? ""
        while let end = received.range(of: "\r\n\r\n") {
            received.removeSubrange(..<end.upperBound)
            let peerPort = context.remoteAddress?.port
            let admitted = observed.withLockedValue { state -> Bool in
                guard let peerPort, state.requestPeerPorts.count < UpstreamObservation.requestCapacity else {
                    state.refused += 1
                    return false
                }
                state.requestPeerPorts.append(peerPort)
                return true
            }
            guard admitted else {
                context.close(promise: nil)
                return
            }
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: Self.ok)), promise: nil)
        }
    }
}
