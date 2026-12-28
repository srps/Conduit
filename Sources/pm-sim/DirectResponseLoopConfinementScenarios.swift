// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import ProxyKernel

/// The direct path's response forwarder lives on the origin channel's loop and finishes when the client's `.end`
/// write completes, a future of the client channel's loop (#352). The proxy now dials a direct origin on its
/// client's loop, so this drives the forwarder alone, with the two channels on separate one-thread groups.
///
/// The forwarder is not `Sendable`, so the compiler warns about a finish attached to the client's future without a
/// hop. A finish attached through `assumeIsolated()` without the hop traps on the first response, in release builds
/// too.
enum DirectResponseLoopConfinementScenarios {
    private static let name = "direct-response-loop-confinement"
    private static let fixtureBound = TimeAmount.seconds(5)

    @RuntimeActor
    static func finishOnOriginLoop() async throws -> ScenarioResult {
        let started = Date()
        let originGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        ScenarioCleanup.register {
            await shutDown(originGroup)
            await shutDown(clientGroup)
        }

        let origin = try await ServerBootstrap(group: originGroup)
            .childChannelInitializer { $0.pipeline.addHandler(building: { ChunkedOrigin() }) }
            .bind(host: "127.0.0.1", port: 0).get()
        let sink = try await ServerBootstrap(group: clientGroup)
            .bind(host: "127.0.0.1", port: 0).get()
        guard let originPort = origin.localAddress?.port, let sinkPort = sink.localAddress?.port else {
            throw ScenarioExecutionError(message: "a fixture listener has no port")
        }
        let clientChannel = try await ClientBootstrap(group: clientGroup)
            .channelInitializer { $0.pipeline.addHandler(building: { HTTPResponseEncoder() }) }
            .connect(host: "127.0.0.1", port: sinkPort).get()
        weak var retiredOrigin: Channel?
        let separateLoops: Bool
        let onOriginLoop: Bool
        do {
            let upstream = try await ClientBootstrap(group: originGroup)
                .channelInitializer { $0.pipeline.addHTTPClientHandlers() }
                .connect(host: "127.0.0.1", port: originPort).get()
            separateLoops = clientChannel.eventLoop !== upstream.eventLoop

            let finishedOnOriginLoop = upstream.eventLoop.makePromise(of: Bool.self)
            let deadline = upstream.eventLoop.scheduleTask(in: fixtureBound) {
                finishedOnOriginLoop.fail(ScenarioExecutionError(message: "the direct response did not finish within the fixture bound"))
            }
            try await upstream.pipeline.addHandler(building: {
                DirectHTTPResponseForwarder(
                    clientChannel: clientChannel,
                    onComplete: { finishedOnOriginLoop.succeed(upstream.eventLoop.inEventLoop) },
                    onError: { finishedOnOriginLoop.fail($0) }
                )
            }).get()
            let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: ["Host": "origin.test"])
            upstream.write(HTTPClientRequestPart.head(head), promise: nil)
            try await upstream.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
            onOriginLoop = try await finishedOnOriginLoop.futureResult.get()
            deadline.cancel()
            retiredOrigin = upstream
            try await upstream.close().get()
            try await upstream.closeFuture.get()
        }
        // Drain work already handed to either loop before checking what the live client retains.
        try await clientChannel.eventLoop.submit {}.get()
        try await originGroup.next().submit {}.get()

        return ScenarioResult(
            name: name, clientCount: 1, clientsOpened: 1, clientsWithFirstByte: 1,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("the client and origin channels are on different loops", separateLoops),
                .init("the direct response finished on the origin channel's loop", onOriginLoop),
                .init("the live client released the closed origin (#433)", clientChannel.isActive && retiredOrigin == nil),
            ],
            notes: ["A finish that reaches the forwarder from the client's loop traps before this result"]
        )
    }

    private static func shutDown(_ group: MultiThreadedEventLoopGroup) async {
        do {
            try await group.shutdownGracefully()
        } catch {
            print("fixture group shutdown: \(error)")
        }
    }
}

/// Answers any request with a chunked 200, so the forwarder sees `.head`, `.body` and `.end`.
private final class ChunkedOrigin: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private var accumulated = ByteBuffer()

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        accumulated.writeBuffer(&buffer)
        guard String(buffer: accumulated).contains("\r\n\r\n") else { return }
        accumulated.clear()
        let response = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        context.writeAndFlush(NIOAny(ByteBuffer(string: response)), promise: nil)
    }
}
