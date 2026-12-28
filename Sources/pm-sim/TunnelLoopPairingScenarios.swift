// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import ProxyKernel

/// A direct port tunnel dials its remote on the event loop of the client it
/// serves. Through the real orchestrator and tunnel listener over loopback,
/// one client after another, so the listener hands them to its loops in turn.
///
/// The tunnel's remote channel is not observable from outside, so the
/// scenario asserts what a client sees, every byte back from an echoing
/// remote, and relies on the kernel's debug check: a remote channel on a
/// loop other than its client's traps this run (`Channel.assertDialed(on:)`).
enum TunnelLoopPairingScenarios {
    private static let name = "tunnel-direct-loop-pairing"
    private static let clientCount = 16
    private static let payload = "conduit-direct-tunnel"
    private static let fixtureBound = TimeAmount.seconds(5)

    @RuntimeActor
    static func directTunnel(verbose: Bool) async throws -> ScenarioResult {
        let started = Date(), group = MultiThreadedEventLoopGroup.singleton
        let remote = try await ServerBootstrap(group: group)
            .childChannelInitializer { $0.pipeline.addHandler(EchoRemote()) }
            .bind(host: "127.0.0.1", port: 0).get()
        ScenarioCleanup.register { await close(remote) }
        guard let remotePort = remote.localAddress?.port else {
            throw ScenarioExecutionError(message: "the echoing remote has no port")
        }

        var config = ProxyConfig()
        config.localPort = 0
        config.localPACEnabled = false
        config.upstreams = []
        config.tunnels.definitions = [
            TunnelDefinition(localPort: 0, remoteHost: "127.0.0.1", remotePort: remotePort, label: "direct-echo")
        ]
        let logger = RecordingLogSink(minLevel: verbose ? .debug : .info)
        let orchestrator = ProxyOrchestrator(config: config, logger: logger, authenticatorProvider: { _ in MockAuthenticator() })
        ScenarioCleanup.register {
            await orchestrator.stopTunnels()
            await orchestrator.stopProxy()
        }
        try await orchestrator.startProxy()
        await orchestrator.startTunnels()
        guard let tunnelPort = orchestrator.snapshot.bindings.tunnels.first(where: { $0.label == "direct-echo" })?.localPort else {
            throw ScenarioExecutionError(message: "the direct tunnel did not bind: \(orchestrator.snapshot.tunnelsError ?? "no error")")
        }

        var echoed = 0
        for _ in 0..<clientCount {
            let client = try await echo(through: tunnelPort, group: group)
            echoed += 1
            await close(client)
        }

        await orchestrator.stopTunnels()
        await orchestrator.stopProxy()
        return ScenarioResult(
            name: name, clientCount: clientCount, clientsOpened: echoed, clientsWithFirstByte: echoed,
            clientsClosedEarly: 0, totalBytes: echoed * payload.utf8.count, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("every client got its bytes back through the direct tunnel", echoed == clientCount),
            ],
            notes: ["A remote channel dialed off its client's loop traps a debug build before any byte returns"]
        )
    }

    @RuntimeActor
    static func restart() async throws -> ScenarioResult {
        let started = Date(), group = MultiThreadedEventLoopGroup.singleton
        let closed = NIOLockedValueBox(0)
        let remote = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.closeFuture.whenComplete { _ in closed.withLockedValue { $0 += 1 } }
                return channel.pipeline.addHandler(EchoRemote())
            }
            .bind(host: "127.0.0.1", port: 0).get()
        ScenarioCleanup.register { await close(remote) }
        guard let port = remote.localAddress?.port else { throw ScenarioExecutionError(message: "the echoing remote has no port") }

        var config = ProxyConfig()
        config.maxTunnelSessions = 3
        config.maxSessionsPerTunnel = 1
        config.tunnels.definitions = (0..<2).map { _ in TunnelDefinition(localPort: 0, remoteHost: "127.0.0.1", remotePort: port) }
        let host = ProxyOrchestrator(config: config, logger: DiscardingLogSink())
        ScenarioCleanup.register { await host.stopTunnels() }
        await host.startTunnels()
        guard let initial = host.snapshot.bindings.tunnels.first else { throw ScenarioExecutionError(message: "no initial tunnel") }
        let old = try await echo(through: initial.localPort, group: group)
        await host.stopTunnels()
        let stopped = host.snapshot.tunnelSessionCount == 0 && host.snapshot.bindings.tunnels.isEmpty
        await host.startTunnels()
        let ports = host.snapshot.bindings.tunnels.map(\.localPort)
        guard ports.count == 2, ports[0] != ports[1] else { throw ScenarioExecutionError(message: "expected two distinct tunnel ports") }
        let current = try await echo(through: ports[0], group: group)
        let draining = old.isActive && closed.withLockedValue { $0 == 0 }
        await close(old)
        let deadline = ContinuousClock.now + .seconds(5)
        while closed.withLockedValue({ $0 == 0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let drained = closed.withLockedValue { $0 == 1 }
        let other = try await echo(through: ports[1], group: group)
        let settle = ContinuousClock.now + .seconds(5)
        while host.snapshot.tunnelSessionCount != 2, ContinuousClock.now < settle { try await Task.sleep(for: .milliseconds(5)) }
        let counted = host.snapshot.tunnelSessionCount == 2 && current.isActive && other.isActive
        await close(current)
        await close(other)
        await host.stopTunnels()
        return ScenarioResult(
            name: "tunnel-session-restart", clientCount: 3, clientsOpened: 3, clientsWithFirstByte: 3,
            clientsClosedEarly: 0, totalBytes: 3 * payload.utf8.count, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("Stop cleared the published listeners and session count", stopped),
                .init("the first client drained only after a replacement carried traffic", draining && drained),
                .init("both ephemeral listeners carried traffic and kept their own slots", counted),
            ], notes: []
        )
    }

    @RuntimeActor
    private static func echo(through port: Int, group: EventLoopGroup) async throws -> Channel {
        let reply = group.next().makePromise(of: String.self)
        let client = try await ClientBootstrap(group: group)
            .connectTimeout(fixtureBound)
            .channelInitializer {
                $0.pipeline.addHandler(EchoCollector(expecting: payload.utf8.count, bound: fixtureBound, reply: reply))
            }
            .connect(host: "127.0.0.1", port: port).get()
        ScenarioCleanup.register { await close(client) }
        try await client.writeAndFlush(ByteBuffer(string: payload)).get()
        guard try await reply.futureResult.get() == payload else { throw ScenarioExecutionError(message: "tunnel changed the echo payload") }
        return client
    }

    private static func close(_ channel: Channel) async {
        do {
            try await channel.close().get()
        } catch ChannelError.alreadyClosed {
        } catch {
            print("fixture channel close: \(error)")
        }
    }
}

private final class EchoRemote: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}

/// Completes `reply` once, on its channel's loop: with the text when `expecting` bytes have arrived, with an error
/// when the channel closes or `bound` passes first.
private final class EchoCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let expecting: Int
    private let bound: TimeAmount
    private let reply: EventLoopPromise<String>
    private var received = ""
    private var completed = false
    private var deadline: Scheduled<Void>?

    init(expecting: Int, bound: TimeAmount, reply: EventLoopPromise<String>) {
        self.expecting = expecting
        self.bound = bound
        self.reply = reply
    }

    func channelActive(context: ChannelHandlerContext) {
        deadline = context.eventLoop.scheduleTask(in: bound) { [self] in
            finish(.failure(ScenarioExecutionError(message: "no echo through the direct tunnel within the fixture bound")))
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        guard !completed else { return }
        received += buffer.readString(length: buffer.readableBytes) ?? ""
        if received.utf8.count >= expecting { finish(.success(received)) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(ChannelError.eof))
        context.fireChannelInactive()
    }

    private func finish(_ result: Result<String, Error>) {
        guard !completed else { return }
        completed = true
        deadline?.cancel()
        reply.completeWith(result)
    }
}
