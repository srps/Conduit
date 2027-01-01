// SPDX-License-Identifier: Apache-2.0
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

/// A plaintext PAC file's host is reached at the address Conduit's own lookup gives, a redirect's host included (decision 0085).
/// The hosts are made up, so a fetch that asked macOS for one would fail.
final class PinnedPACFetchTests: XCTestCase {
    private static let script = "function FindProxyForURL(url, host) {\n  return \"DIRECT\";\n}"
    private let system = FakeSystemNameRules()
    private var forwarder: LocalDNSForwarder?
    private var server: Channel?

    override func tearDown() async throws {
        await forwarder?.stop()
        await server?.closeForTest()
        try await super.tearDown()
    }

    func testTheFetchGoesToTheLookedUpAddressAndKeepsTheScriptUnchanged() async throws {
        let (lookup, port) = try await start()
        system.set(hosts: ["pac.corp.example": ["127.0.0.1"]])
        let script = try await CurlPACFetcher.fetch(try url("http://pac.corp.example:\(port)/proxy.pac"), lookup)
        XCTAssertEqual(script, Self.script)
    }

    func testARedirectsHostIsLookedUpToo() async throws {
        let (lookup, port) = try await start()
        let moved = try url("http://pac.corp.example:\(port)/moved")
        system.set(hosts: ["pac.corp.example": ["127.0.0.1"]])
        await assertFails(moved, lookup, "address")
        system.set(hosts: ["pac.corp.example": ["127.0.0.1"], "files.corp.example": ["127.0.0.1"]])
        let script = try await CurlPACFetcher.fetch(moved, lookup)
        XCTAssertEqual(script, Self.script)
    }

    func testWithoutAnAddressAndOnAnEndlessRedirectTheFetchFails() async throws {
        let (lookup, port) = try await start()
        await assertFails(try url("http://pac.corp.example:\(port)/proxy.pac"), lookup, "address")
        system.set(hosts: ["pac.corp.example": ["127.0.0.1"]])
        await assertFails(try url("http://pac.corp.example:\(port)/loop"), lookup, "redirects more than")
    }

    func testAServerReachableOverIPv6OnlyIsReachedWhenItsNameHasBothFamilies() async throws {
        let (lookup, port) = try await start(host: "::1")
        system.set(hosts: ["pac.corp.example": ["127.0.0.1", "::1"]])
        let script = try await CurlPACFetcher.fetch(try url("http://pac.corp.example:\(port)/proxy.pac"), lookup)
        XCTAssertEqual(script, Self.script)
    }

    /// A VPN's server knows the PAC host and has no IPv6 address for it. That half of the lookup goes on to DNS over HTTPS, which a VPN
    /// without direct internet access never answers.
    func testAnIPv6LookupThatGetsNoAnswerDoesNotHoldUpTheFetch() async throws {
        let corp = try await FakeSplitDNSServer.start(domain: "pac.other.example", ip: "127.0.0.1")
        let doh = try await AnsweringDoHProvider.start(group: MultiThreadedEventLoopGroup.singleton, ip: "127.0.0.1", silent: true)
        addTeardownBlock {
            await corp.stop()
            await doh.channel.closeForTest()
        }
        let (lookup, port) = try await start(vpnServerPort: corp.port, dohPort: doh.port, dohTimeout: 6)
        let began = ContinuousClock.now
        let script = try await CurlPACFetcher.fetch(try url("http://pac.other.example:\(port)/proxy.pac"), lookup)
        XCTAssertEqual(script, Self.script)
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(3))
        XCTAssertGreaterThan(doh.requestCount(), 0, "the IPv6 lookup did wait for DNS over HTTPS")
    }

    func testTheSizeLimitIsTheDocumentsOwn() async throws {
        let largest = String(repeating: "x", count: CurlPACFetcher.maxOutputBytes)
        let (lookup, port) = try await start(script: largest)
        system.set(hosts: ["pac.corp.example": ["127.0.0.1"]])
        let script = try await CurlPACFetcher.fetch(try url("http://pac.corp.example:\(port)/proxy.pac"), lookup)
        XCTAssertEqual(script.utf8.count, largest.utf8.count)
        await assertFails(try url("http://pac.corp.example:\(port)/longer"), lookup, "\(CurlPACFetcher.maxOutputBytes)-byte limit")
    }

    private func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }

    private func assertFails(_ url: URL, _ lookup: ProxyAddressLookup, _ words: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await CurlPACFetcher.fetch(url, lookup)
            XCTFail("the fetch succeeded", file: file, line: line)
        } catch {
            XCTAssertTrue("\(error)".contains(words) || error.localizedDescription.contains(words), "\(error)", file: file, line: line)
        }
    }

    private func start(
        host: String = "127.0.0.1", script: String = PinnedPACFetchTests.script,
        vpnServerPort: Int? = nil, dohPort: Int = 9, dohTimeout: TimeInterval = 0.3
    ) async throws -> (ProxyAddressLookup, Int) {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(PACServer(script: script)) }
            .bind(host: host, port: 0).get()
        self.server = server
        var config = ProxyConfig.testFixture()
        config.dohProviders = ["http://127.0.0.1:\(dohPort)/dns-query"]
        let frozen = config
        let vpnServer = "192.0.2.53"
        var tuning = SplitDNSProbe.tuning(vpnServerPort.map { [vpnServer: $0] } ?? [:])
        tuning.dohRequestTimeout = dohTimeout
        let table = SplitDNSTable(
            manual: vpnServerPort == nil ? [] : [DomainDNSEntry(domain: "corp.example", servers: [vpnServer])], detected: []
        )
        let forwarder = LocalDNSForwarder(
            group: MultiThreadedEventLoopGroup.singleton, logger: RecordingLogSink(minLevel: .debug), configProvider: { frozen },
            splitDNSProvider: { table }, tuning: tuning
        )
        self.forwarder = forwarder
        try await forwarder.start(host: "127.0.0.1", port: 0)
        let lookup = ProxyAddressLookup(system: system, logger: RecordingLogSink(minLevel: .debug))
        lookup.use(forwarder)
        return (lookup, try XCTUnwrap(server.localAddress?.port))
    }

    private final class PACServer: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        private let script: String

        init(script: String) { self.script = script }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let head = String(buffer: unwrapInboundIn(data))
            let port = context.channel.localAddress?.port ?? 0
            let target = head.hasPrefix("GET /moved ") ? "http://files.corp.example:\(port)/proxy.pac"
                : head.hasPrefix("GET /loop ") ? "http://pac.corp.example:\(port)/loop" : nil
            let script = head.hasPrefix("GET /longer ") ? script + "x" : script
            let reply = target.map { "HTTP/1.1 302 Found\r\nLocation: \($0)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
                ?? "HTTP/1.1 200 OK\r\nContent-Length: \(script.utf8.count)\r\nConnection: close\r\n\r\n\(script)"
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: reply))).whenComplete { _ in channel.close(promise: nil) }
        }
    }
}
