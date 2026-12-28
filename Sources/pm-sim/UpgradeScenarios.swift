// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOPosix
import ProxyKernel

/// WebSocket-style HTTP/1.1 Upgrade relayed by the proxy.
///
/// End-to-end: a raw client sends `GET http://origin/chat` with
/// `Upgrade: websocket` to the local proxy; the proxy must relay the
/// handshake to the origin over a dedicated direct connection, deliver the
/// origin's `101` (including a frame the origin pushed in the same flight),
/// and then become a transparent byte relay in both directions.
enum UpgradeScenarios {
    /// Exercise the production CONNECT splice with bytes already held by the
    /// HTTP decoder. A type mismatch crashes this isolated harness; byte loss,
    /// corruption, or a refused handshake throws and makes pm-sim exit nonzero.
    @RuntimeActor
    static func connectEarlyData(direct: Bool, verbose: Bool) async throws -> ScenarioResult {
        let start = Date()
        let harness = SimHarness(verbose: verbose)
        ScenarioCleanup.register { await harness.stop() }
        let early = "EARLY\u{0}TUNNEL\r\nBYTES"
        let late = "AFTER-200"
        do {
            try await harness.start(
                originBehavior: .echo,
                directMode: direct,
                directModeCause: direct ? .noUpstreamsConfigured : .none
            )
            let target = "127.0.0.1:\(harness.origin?.port ?? 0)"
            let request = "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n" + early
            let transcript = try await RawUpgradeClient.run(
                group: harness.group, host: harness.localProxyHost, port: harness.localProxyPort,
                request: request, frameToSend: late, expectedFrames: [early, late], expectedStatus: 200
            )
            guard transcript.hasPrefix("HTTP/1.1 200 "),
                  let boundary = transcript.range(of: "\r\n\r\n"),
                  String(transcript[boundary.upperBound...]) == early + late,
                  harness.upstream?.connectCount == (direct ? 0 : 1) else {
                throw UpgradeScenarioError.invalidTranscript
            }
            await harness.stop()
            let bytes = early.utf8.count + late.utf8.count
            return ScenarioResult(
                name: direct ? "connect-early-direct" : "connect-early-upstream",
                clientCount: 1, clientsOpened: 1, clientsWithFirstByte: 1, clientsClosedEarly: 0,
                totalBytes: bytes, durationSeconds: Date().timeIntervalSince(start), aggregateMBps: 0,
                minBytes: bytes, maxBytes: bytes, medianBytes: bytes, earliestClose: nil, latestClose: nil,
                assertions: [.init("exact early and late bytes through expected route", true)],
                notes: ["PASS: early binary bytes and post-200 bytes echoed exactly in order"]
            )
        } catch {
            await harness.stop()
            throw error
        }
    }

    @RuntimeActor
    static func websocketUpgrade(verbose: Bool) async throws -> ScenarioResult {
        let name = "websocket-upgrade"
        let start = Date()
        let earlyFrame = "EARLY-FRAME"
        let clientFrame = "CLIENT-PING"

        let harness = SimHarness(verbose: verbose)
        let audit = RecordingConnectionAuditSink(capacity: 2)
        ScenarioCleanup.register { await harness.stop() }
        try await harness.start(
            originBehavior: .websocketUpgrade(earlyFrame: earlyFrame),
            directMode: true,
            directModeCause: .noUpstreamsConfigured, auditSink: audit
        )

        let originPort = harness.origin?.port ?? 0
        let request =
            "GET http://127.0.0.1:\(originPort)/chat HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(originPort)\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: keep-alive, Upgrade\r\n" +
            "Sec-WebSocket-Key: x3JJHMbDL1EzLkh9GBhXDw==\r\n" +
            "Sec-WebSocket-Version: 13\r\n" +
            "\r\n"

        let transcript = try await RawUpgradeClient.run(
            group: harness.group,
            host: harness.localProxyHost,
            port: harness.localProxyPort,
            request: request,
            frameToSend: clientFrame,
            expectedFrames: [earlyFrame, clientFrame]
        )

        try await audit.waitForFirstRecord()
        let rows = audit.records()
        let got101 = transcript.contains("101 Switching Protocols")
        let upgradeSurvived = transcript.lowercased().contains("upgrade: websocket")
        let gotEarlyFrame = transcript.contains(earlyFrame)
        let gotEcho = transcript.contains(clientFrame)
        let passed = got101 && upgradeSurvived && gotEarlyFrame && gotEcho

        return ScenarioResult(
            name: name,
            clientCount: 1,
            clientsOpened: 1,
            clientsWithFirstByte: transcript.isEmpty ? 0 : 1,
            clientsClosedEarly: passed ? 0 : 1,
            totalBytes: transcript.utf8.count,
            durationSeconds: Date().timeIntervalSince(start),
            aggregateMBps: 0,
            minBytes: transcript.utf8.count,
            maxBytes: transcript.utf8.count,
            medianBytes: transcript.utf8.count,
            earliestClose: nil,
            latestClose: nil,
            assertions: [
                .init("HTTP Upgrade settles once with both directions and the frame sent with the 101 (#434)",
                      rows.count == 1 && rows.first?.outcome == .success && rows.first?.chosenUpstream == "DIRECT"
                          && rows.first?.bytesSent == clientFrame.utf8.count
                          && rows.first?.bytesReceived == earlyFrame.utf8.count + clientFrame.utf8.count),
                .init("101 response received", got101),
                .init("Upgrade header preserved", upgradeSurvived),
                .init("early server frame delivered", gotEarlyFrame),
                .init("client frame echoed", gotEcho),
            ],
            notes: [
                passed ? "ok: 101 relayed, Upgrade preserved, frames flowed both ways"
                       : "BUG: upgrade relay incomplete (101=\(got101) upgradeHeader=\(upgradeSurvived) earlyFrame=\(gotEarlyFrame) echo=\(gotEcho))",
            ]
        )
    }
}

private enum UpgradeScenarioError: Error, LocalizedError {
    case timeout(String)
    case invalidTranscript

    var errorDescription: String? {
        switch self {
        case .timeout(let message): return message
        case .invalidTranscript: return "CONNECT early-data transcript was refused, truncated, reordered, or duplicated"
        }
    }
}

/// Raw TCP client for the upgrade flow: writes the handshake, then after the
/// `101` arrives sends one frame and waits until every expected frame string
/// has been observed in the byte stream (origin early-push + echo).
private final class RawUpgradeClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let request: String
    private let frameToSend: String
    private let expectedFrames: [String]
    private let expectedStatus: Int
    private let promise: EventLoopPromise<String>
    private var accumulated = ByteBufferAllocator().buffer(capacity: 4096)
    private var sentFrame = false

    init(request: String, frameToSend: String, expectedFrames: [String], expectedStatus: Int, promise: EventLoopPromise<String>) {
        self.request = request
        self.frameToSend = frameToSend
        self.expectedFrames = expectedFrames
        self.expectedStatus = expectedStatus
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: request.utf8.count)
        buffer.writeString(request)
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        accumulated.writeBuffer(&buffer)
        guard let transcript = accumulated.getString(
            at: accumulated.readerIndex,
            length: accumulated.readableBytes
        ) else { return }

        if !sentFrame, transcript.contains("\r\n\r\n") {
            if transcript.hasPrefix("HTTP/1.1 \(expectedStatus) ") {
                sentFrame = true
                var frame = context.channel.allocator.buffer(capacity: frameToSend.utf8.count)
                frame.writeString(frameToSend)
                context.writeAndFlush(wrapOutboundOut(frame), promise: nil)
            } else {
                // Unexpected status: the handshake was refused; return it.
                promise.succeed(transcript)
                context.close(promise: nil)
                return
            }
        }

        if expectedFrames.allSatisfy(transcript.contains) {
            promise.succeed(transcript)
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise.fail(error)
        context.close(promise: nil)
    }
}

private enum RawUpgradeClient {
    static func run(
        group: EventLoopGroup,
        host: String,
        port: Int,
        request: String,
        frameToSend: String,
        expectedFrames: [String],
        expectedStatus: Int = 101
    ) async throws -> String {
        let promise = group.next().makePromise(of: String.self)
        let timeout = promise.futureResult.eventLoop.scheduleTask(in: .seconds(5)) {
            promise.fail(UpgradeScenarioError.timeout("websocket-upgrade client timed out"))
        }
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.pipeline.addHandler(
                    RawUpgradeClientHandler(
                        request: request,
                        frameToSend: frameToSend,
                        expectedFrames: expectedFrames,
                        expectedStatus: expectedStatus,
                        promise: promise
                    )
                )
            }
            .connect(host: host, port: port)
            .get()
        defer { channel.close(promise: nil) }
        return try await promise.futureResult.always { _ in timeout.cancel() }.get()
    }
}
