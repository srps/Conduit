// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import ProxyAuth
import ProxyKernel

/// `AuthenticationMode.none` (decision 0060) through a running orchestrator and the real authenticator factory. An upstream that
/// needs no sign-in carries a tunnel and a plain request with no `Proxy-Authorization`; one that answers 407 has it passed to the
/// client, and `auth.sign_in_required` fires once for the burst.
enum NoSignInScenarios {
    private final class Capture: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let bytes = NIOLockedValueBox<[UInt8]>([])
        var received: String { bytes.withLockedValue { String(decoding: $0, as: UTF8.self) } }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            bytes.withLockedValue {
                guard $0.count + buffer.readableBytes <= 4096 else { return }
                $0.append(contentsOf: buffer.readableBytesView)
            }
        }
    }

    private struct Running {
        let orchestrator: ProxyOrchestrator
        let audit: RecordingConnectionAuditSink
        let upstream: FakeUpstreamProxy
        let port: Int
        @RuntimeActor func events(_ name: String) -> [RuntimeEvent] { orchestrator.eventLog.events.filter { $0.event == name } }
    }

    @RuntimeActor
    private static func start(requireAuth: Bool) async throws -> Running {
        // The fake challenges only a connection's first request; a proxy that wants a sign-in challenges every plain one.
        let challengeEveryRequest = "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Negotiate\r\n"
            + "Content-Length: 0\r\nConnection: keep-alive\r\n\r\n"
        let group = MultiThreadedEventLoopGroup.singleton
        let origin = FakeOrigin(group: group, behavior: .echo)
        ScenarioCleanup.register { await origin.stop() }
        try await origin.start()
        let upstream = FakeUpstreamProxy(
            group: group, originHost: "127.0.0.1", originPort: origin.port, requireAuth: requireAuth,
            plainHTTPResponse: requireAuth ? challengeEveryRequest : nil
        )
        ScenarioCleanup.register { await upstream.stop() }
        try await upstream.start()

        var config = ProxyConfig()
        config.proxy.host = "127.0.0.1"
        config.proxy.port = 0
        config.routing.pacRoutingEnabled = false
        config.auth.mode = .none
        config.upstreams = [UpstreamProxy(name: "NoSignIn", host: "127.0.0.1", port: upstream.port, priority: 0)]

        let audit = RecordingConnectionAuditSink(capacity: 4)
        let orchestrator = ProxyOrchestrator(config: config, logger: RecordingLogSink(minLevel: .info), auditSink: audit)
        let eventLog = orchestrator.eventLog
        orchestrator.setAuthenticatorProvider(credentialBasedAuthenticatorProvider(
            configProvider: orchestrator.configSnapshotProvider,
            credentialProvider: InMemoryCredentialProvider(),
            eventSink: { eventLog.append($0) }
        ))
        ScenarioCleanup.register { await orchestrator.stopProxy() }
        try await orchestrator.startProxy()
        guard let port = orchestrator.snapshot.bindings.proxyPort else {
            throw NSError(domain: "noSignIn", code: 1, userInfo: [NSLocalizedDescriptionKey: "proxy did not bind"])
        }
        return Running(orchestrator: orchestrator, audit: audit, upstream: upstream, port: port)
    }

    @RuntimeActor
    static func passes(verbose: Bool) async throws -> ScenarioResult {
        let name = "authNoneNoSignIn"
        let started = Date()
        let running = try await start(requireAuth: false)

        let tunnel = try await send("CONNECT nosignin.example.test:443 HTTP/1.1\r\nHost: nosignin.example.test:443\r\n\r\n", to: running.port)
        try await waitUntil { tunnel.capture.received.contains("\r\n\r\n") }
        let established = tunnel.capture.received.hasPrefix("HTTP/1.1 200")
        tunnel.channel.close(promise: nil)

        let plain = try await send("GET http://nosignin.example.test/ HTTP/1.1\r\nHost: nosignin.example.test\r\n\r\n", to: running.port)
        try await waitUntil { plain.capture.received.contains("\r\n\r\n") }
        let served = plain.capture.received.hasPrefix("HTTP/1.1 200")
        plain.channel.close(promise: nil)

        let notes = [
            "tunnel=\(tunnel.capture.received.prefix(40)) plain=\(plain.capture.received.prefix(40))",
            "heads=\(running.upstream.requestHeadCount) credentialed=\(running.upstream.credentialedHeadCount)",
        ]
        return result(name, started: started, clients: 2, notes: notes, assertions: [
            .init("the tunnel was established", established),
            .init("the plain request was served", served),
            .init("the upstream saw requests", running.upstream.requestHeadCount >= 2),
            .init("no request carried Proxy-Authorization", running.upstream.credentialedHeadCount == 0),
            .init("auth.sign_in_required did not fire", running.events("auth.sign_in_required").isEmpty),
        ])
    }

    @RuntimeActor
    static func signInRequired(verbose: Bool) async throws -> ScenarioResult {
        let name = "authNone407"
        let started = Date()
        let running = try await start(requireAuth: true)

        let tunnel = try await send("CONNECT signin.example.test:443 HTTP/1.1\r\nHost: signin.example.test:443\r\n\r\n", to: running.port)
        try await waitUntil { tunnel.capture.received.contains("\r\n\r\n") }
        let tunnel407 = tunnel.capture.received.hasPrefix("HTTP/1.1 407")
        tunnel.channel.close(promise: nil)
        let firedByCONNECT = running.events("auth.sign_in_required").count

        let plain = try await send("GET http://signin.example.test/ HTTP/1.1\r\nHost: signin.example.test\r\n\r\n", to: running.port)
        try await waitUntil { plain.capture.received.contains("\r\n\r\n") }
        let plain407 = plain.capture.received.hasPrefix("HTTP/1.1 407")
        plain.channel.close(promise: nil)

        try await waitUntil { running.audit.records().count >= 2 }
        let rows = running.audit.records()
        let fired = running.events("auth.sign_in_required")
        let notes = [
            "tunnel=\(tunnel.capture.received.prefix(40)) plain=\(plain.capture.received.prefix(40))",
            "events=\(fired.map { $0.detail ?? "" }) credentialed=\(running.upstream.credentialedHeadCount)",
        ]
        return result(name, started: started, clients: 2, notes: notes, assertions: [
            .init("the refused tunnel is an upstream failure and the delivered HTTP 407 completes normally (#434)",
                  rows.map(\.scheme) == [.connect, .http] && rows.map(\.outcome) == [.failure(reason: "upstream"), .success]),
            .init("the CONNECT client got 407, not 502", tunnel407),
            .init("the plain request got the upstream's 407", plain407),
            .init("no request carried Proxy-Authorization", running.upstream.credentialedHeadCount == 0),
            .init("the CONNECT's 407 fired auth.sign_in_required", firedByCONNECT == 1),
            .init("the plain 407 was held back as a repeat, not a second event", fired.count == 1),
            .init("the event names the mode and the way out", fired.first?.detail?.contains("mode=none suggest=kerberos_or_ntlm") == true),
        ])
    }

    private static func result(
        _ name: String, started: Date, clients: Int, notes: [String], assertions: [ScenarioAssertion]
    ) -> ScenarioResult {
        ScenarioResult(
            name: name,
            clientCount: clients, clientsOpened: clients, clientsWithFirstByte: clients, clientsClosedEarly: 0,
            totalBytes: 0, durationSeconds: Date().timeIntervalSince(started), aggregateMBps: 0,
            minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions,
            notes: notes
        )
    }

    private static func send(_ request: String, to proxyPort: Int) async throws -> (channel: Channel, capture: Capture) {
        let capture = Capture()
        let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(capture) }
            .connect(host: "127.0.0.1", port: proxyPort).get()
        var buffer = client.allocator.buffer(capacity: request.utf8.count)
        buffer.writeString(request)
        try await client.writeAndFlush(buffer).get()
        return (client, capture)
    }

    /// Polls; the deadline only keeps a regression from hanging pm-sim.
    @RuntimeActor
    private static func waitUntil(_ condition: @RuntimeActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
