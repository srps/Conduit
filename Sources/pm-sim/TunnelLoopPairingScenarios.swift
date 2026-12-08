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
            let reply = group.next().makePromise(of: String.self)
            let client = try await ClientBootstrap(group: group)
                .channelInitializer {
                    $0.pipeline.addHandler(EchoCollector(expecting: payload.utf8.count, bound: fixtureBound, reply: reply))
                }
                .connect(host: "127.0.0.1", port: tunnelPort).get()
            ScenarioCleanup.register { await close(client) }
            try await client.writeAndFlush(ByteBuffer(string: payload)).get()
            if try await reply.futureResult.get() == payload { echoed += 1 }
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
