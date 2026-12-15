// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOEmbedded
import NIOPosix
import XCTest
@testable import ProxyAuth
@testable import ProxyKernel

/// `AuthenticationMode.none` (decision 0060): no credential leaves Conduit, and an upstream's 407 reaches the client with
/// `auth.sign_in_required`.
final class NoSignInModeTests: XCTestCase {
    private func noneConfig(port: Int) -> ProxyConfig {
        var config = ProxyConfig.testFixture()
        config.authMode = .none
        config.connectionCheckTimeoutMS = 5000
        config.upstreams = [UpstreamProxy(name: "Mock", host: "127.0.0.1", port: port, priority: 0)]
        return config
    }

    private func provider(
        _ config: ProxyConfig, events: NIOLockedValueBox<[RuntimeEvent]>
    ) -> @Sendable (UpstreamProxy) throws -> ProxyAuthenticator {
        credentialBasedAuthenticatorProvider(
            configProvider: { config },
            credentialProvider: InMemoryCredentialProvider(),
            eventSink: { event in events.withLockedValue { $0.append(event) } }
        )
    }

    private func signInEvents(_ events: NIOLockedValueBox<[RuntimeEvent]>) -> [RuntimeEvent] {
        events.withLockedValue { $0 }.filter { $0.event == "auth.sign_in_required" }
    }

    @RuntimeActor
    func testCONNECTSendsNoCredentialAndFailsWithThe407() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let upstream = try await RecordingUpstream.start(group: group, status: 407)
        let config = noneConfig(port: upstream.port)
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let auth = provider(config, events: events)
        let pool = ConnectionPool(group: group, logger: DiscardingLogSink(), configProvider: { config }, authenticatorProvider: auth)
        let coordinator = CONNECTCoordinator(pool: pool, authenticatorProvider: auth, logger: DiscardingLogSink())

        do {
            _ = try await coordinator.connectUpstreamTunnel(target: "example.com:443").get()
            XCTFail("a 407 must not open the tunnel")
        } catch {
            XCTAssertTrue(ConnectionPoolError.isUpstreamSignInRequest(error), "the client must hear 407, not 502: \(error)")
        }
        XCTAssertEqual(upstream.requests.count, 1, "a 407 under None is not answered")
        XCTAssertFalse(upstream.requests[0].lowercased().contains("proxy-authorization"))
        let fired = signInEvents(events)
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(fired.first?.detail, "host=127.0.0.1:\(upstream.port) mode=none suggest=kerberos_or_ntlm suppressed=0")
        pool.closeAll()
        try await upstream.close()
    }

    @RuntimeActor
    func testAnHTTPExchangeReturnsThe407ToTheClientWithoutCredentials() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let upstream = try await RecordingUpstream.start(group: group, status: 407)
        let config = noneConfig(port: upstream.port)
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let pool = ConnectionPool(
            group: group, logger: DiscardingLogSink(), configProvider: { config }, authenticatorProvider: provider(config, events: events)
        )

        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "http://example.com/")
        let response = try await pool.exchange(head: head, body: nil).get()
        XCTAssertEqual(response.head.status, .proxyAuthenticationRequired)
        let again = try await pool.exchange(head: head, body: nil).get()
        XCTAssertEqual(again.head.status, .proxyAuthenticationRequired, "a 407 never marks the connection signed in")

        XCTAssertEqual(upstream.requests.count, 2)
        XCTAssertFalse(upstream.requests.joined().lowercased().contains("proxy-authorization"))
        XCTAssertEqual(signInEvents(events).count, 1, "repeats within a minute are counted, not emitted")
        pool.closeAll()
        try await upstream.close()
    }

    @RuntimeActor
    func testA407OnCONNECTDoesNotFailOverToAnotherUpstream() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let first = try await RecordingUpstream.start(group: group, status: 407)
        let second = try await RecordingUpstream.start(group: group, status: 407)
        var config = noneConfig(port: first.port)
        config.upstreams.append(UpstreamProxy(name: "Second", host: "127.0.0.1", port: second.port, priority: 1))
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let auth = provider(config, events: events)
        let pool = ConnectionPool(group: group, logger: DiscardingLogSink(), configProvider: { config }, authenticatorProvider: auth)
        let coordinator = CONNECTCoordinator(pool: pool, authenticatorProvider: auth, logger: DiscardingLogSink())

        do {
            _ = try await coordinator.connectUpstreamTunnel(target: "example.com:443").get()
            XCTFail("a 407 must not open the tunnel")
        } catch {
            XCTAssertTrue(ConnectionPoolError.isUpstreamSignInRequest(error), "\(error)")
        }
        XCTAssertEqual(first.requests.count + second.requests.count, 1, "another upstream would hide that the proxy wants a sign-in")
        XCTAssertEqual(pool.upstreamStatuses().map(\.consecutiveFailures).reduce(0, +), 0, "a passed-on 407 does not feed the breaker")
        pool.closeAll()
        try await first.close()
        try await second.close()
    }

    func testASocketThatSignedInUnderAnotherModeIsNotReusedUnderNone() {
        let connection = PooledUpstreamConnection(
            proxy: UpstreamProxy(name: "Mock", host: "127.0.0.1", port: 3128, priority: 0), channel: EmbeddedChannel()
        )
        XCTAssertFalse(ConnectionPool.holdsAnotherSignIn(connection, under: .none), "a fresh socket holds no sign-in")
        connection.markAuthenticated(authMethod: "NTLM")
        XCTAssertTrue(ConnectionPool.holdsAnotherSignIn(connection, under: .none))
        XCTAssertFalse(ConnectionPool.holdsAnotherSignIn(connection, under: .ntlmv2))

        let unsigned = PooledUpstreamConnection(
            proxy: UpstreamProxy(name: "Mock", host: "127.0.0.1", port: 3128, priority: 0), channel: EmbeddedChannel()
        )
        unsigned.markAuthenticated(authMethod: NoSignInAuthenticator.method)
        XCTAssertFalse(unsigned.authenticated, "a tunnel opened without credentials is not signed in")
        XCTAssertFalse(ConnectionPool.holdsAnotherSignIn(unsigned, under: .none))
    }

    @RuntimeActor
    func testAnUpstreamThatNeedsNoSignInServesWithoutCredentials() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let upstream = try await RecordingUpstream.start(group: group, status: 200)
        let config = noneConfig(port: upstream.port)
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let pool = ConnectionPool(
            group: group, logger: DiscardingLogSink(), configProvider: { config }, authenticatorProvider: provider(config, events: events)
        )

        let response = try await pool.exchange(head: HTTPRequestHead(version: .http1_1, method: .GET, uri: "http://example.com/"), body: nil).get()
        XCTAssertEqual(response.head.status, .ok)
        XCTAssertFalse(upstream.requests.joined().lowercased().contains("proxy-authorization"))
        XCTAssertTrue(signInEvents(events).isEmpty)
        pool.closeAll()
        try await upstream.close()
    }

    @RuntimeActor
    func testAHealthCheckThatGetsA407IsUnhealthy() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let upstream = try await RecordingUpstream.start(group: group, status: 407)
        let config = noneConfig(port: upstream.port)
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let pool = ConnectionPool(
            group: group, logger: DiscardingLogSink(), configProvider: { config }, authenticatorProvider: provider(config, events: events)
        )

        let result = await pool.healthCheck(urlString: "http://example.com/")
        XCTAssertFalse(result.healthy)
        XCTAssertEqual(result.failure, .upstreamStatus(code: 407, upstream: "127.0.0.1:\(upstream.port)"))
        pool.closeAll()
        try await upstream.close()
    }

    func testNoneOffersNothingSoItNeedsNoTrustedEndpoint() throws {
        var config = ProxyConfig.testFixture()
        config.authMode = .none
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let auth = try provider(config, events: events)(UpstreamProxy(name: "PAC", host: "pac-chosen.example.com", port: 3128, priority: 0))
        XCTAssertTrue(auth is NoSignInAuthenticator)
        XCTAssertThrowsError(try auth.initialToken(for: "pac-chosen.example.com"))
        XCTAssertNil(try auth.processChallenge(headerValues: ["Negotiate"], host: "pac-chosen.example.com"))
        XCTAssertTrue(events.withLockedValue { $0 }.isEmpty, "no upstream_not_trusted: nothing would have been sent")
    }

    func testNoneRoundTripsThroughTheConfigurationFile() throws {
        var config = ProxyConfig.testFixture()
        config.authMode = .none
        let bytes = try CanonicalJSON.encoder().encode(config)
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(#""authMode":"none""#))
        let document = try RuntimeFileDocument.decode(bytes, requirements: .runtimeOnly, source: "none")
        XCTAssertEqual(document.config.authMode, .none)
    }
}

/// An upstream proxy that answers every request with one status and keeps what it was sent.
private final class RecordingUpstream: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let status: Int
    private let received = NIOLockedValueBox<[String]>([])
    private var channel: Channel?

    var requests: [String] { received.withLockedValue { $0 } }
    var port: Int { channel?.localAddress?.port ?? 0 }

    private init(status: Int) { self.status = status }

    static func start(group: EventLoopGroup, status: Int) async throws -> RecordingUpstream {
        let recorder = RecordingUpstream(status: status)
        recorder.channel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in channel.pipeline.addHandler(RecordingConnection(recorder: recorder)) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        return recorder
    }

    func close() async throws { try await channel?.close().get() }

    fileprivate func response(to request: String) -> String {
        received.withLockedValue { $0.append(request) }
        let reason = status == 407 ? "Proxy Authentication Required" : "OK"
        let auth = status == 407 ? "Proxy-Authenticate: Negotiate\r\n" : ""
        return "HTTP/1.1 \(status) \(reason)\r\n\(auth)Content-Length: 0\r\nConnection: Keep-Alive\r\n\r\n"
    }
}

private final class RecordingConnection: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let recorder: RecordingUpstream
    private var accumulated = ""

    init(recorder: RecordingUpstream) { self.recorder = recorder }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        accumulated += buffer.readString(length: buffer.readableBytes) ?? ""
        while let end = accumulated.range(of: "\r\n\r\n") {
            let request = String(accumulated[..<end.upperBound])
            accumulated.removeSubrange(..<end.upperBound)
            var out = context.channel.allocator.buffer(capacity: 128)
            out.writeString(recorder.response(to: request))
            context.writeAndFlush(NIOAny(out), promise: nil)
        }
    }
}
