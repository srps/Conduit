// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import ProxyKernel

/// The direct path's response forwarder lives on the origin channel's loop and finishes when the client's `.end` write
/// completes, a future of the client channel's loop. Its finish hops back before touching the handler, whose
/// `handlerRemoved` runs on the origin loop (found by the TSan soak at `HTTPProxyHandler.swift:1700`, the same race the
/// pool fixed in cc3a4d3). The forwarder is not `Sendable`, so a finish without the hop either draws a compiler
/// warning or traps here on `assumeIsolated()`.
final class DirectResponseLoopConfinementTests: XCTestCase {
    func testADirectResponseFinishesOnTheOriginLoop() async throws {
        let originGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        addTeardownBlock {
            try await originGroup.shutdownGracefully()
            try await clientGroup.shutdownGracefully()
        }

        let origin = try await ServerBootstrap(group: originGroup)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { $0.pipeline.addHandler(ChunkedOriginHandler()) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let originPort = try XCTUnwrap(origin.localAddress?.port)
        addTeardownBlock { try? await origin.close().get() }

        // A real client channel on its own loop, carrying the response encoder so the forwarder's writes encode.
        let sink = try await ServerBootstrap(group: clientGroup)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { $0.eventLoop.makeSucceededVoidFuture() }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let sinkPort = try XCTUnwrap(sink.localAddress?.port)
        addTeardownBlock { try? await sink.close().get() }
        let clientChannel = try await ClientBootstrap(group: clientGroup)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(HTTPResponseEncoder()) }
            }
            .connect(host: "127.0.0.1", port: sinkPort)
            .get()
        addTeardownBlock { try? await clientChannel.close().get() }

        let upstream = try await ClientBootstrap(group: originGroup)
            .channelInitializer { $0.pipeline.addHTTPClientHandlers() }
            .connect(host: "127.0.0.1", port: originPort)
            .get()
        addTeardownBlock { try? await upstream.close().get() }
        XCTAssertFalse(
            clientChannel.eventLoop === upstream.eventLoop,
            "the client and origin channels must live on different loops for this test to mean anything"
        )

        let finished = upstream.eventLoop.makePromise(of: Void.self)
        try await upstream.pipeline.addHandler(building: {
            DirectHTTPResponseForwarder(
                clientChannel: clientChannel,
                onComplete: {
                    // The finish runs where the handler lives.
                    if upstream.eventLoop.inEventLoop {
                        finished.succeed()
                    } else {
                        finished.fail(ChannelError.inappropriateOperationForState)
                    }
                },
                onError: { finished.fail($0) }
            )
        }).get()
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: ["Host": "origin.test"])
        upstream.write(HTTPClientRequestPart.head(head), promise: nil)
        try await upstream.writeAndFlush(HTTPClientRequestPart.end(nil)).get()

        try await finished.futureResult.get()
    }
}

/// Answers any request with a chunked 200, so the forwarder sees `.head`, `.body` and `.end`.
private final class ChunkedOriginHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private var accumulated = ByteBufferAllocator().buffer(capacity: 1024)

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        accumulated.writeBuffer(&buffer)
        guard let text = accumulated.getString(at: accumulated.readerIndex, length: accumulated.readableBytes),
              text.contains("\r\n\r\n") else {
            return
        }
        accumulated.clear()
        let response = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        var out = context.channel.allocator.buffer(capacity: response.utf8.count)
        out.writeString(response)
        context.writeAndFlush(NIOAny(out), promise: nil)
    }
}
