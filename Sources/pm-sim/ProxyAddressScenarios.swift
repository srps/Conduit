// SPDX-License-Identifier: Apache-2.0
import ConduitRuntime
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import PlatformMac
import ProxyKernel

/// `pm-sim dns-proxy-address-hostile-network`, `-office`, `-at-start` and `-over-doh`: the actual host looks up its proxy's name by
/// itself (decision 0085). The proxy's stand-in listens on loopback and counts every request that reaches it.
enum ProxyAddressScenarios {
    private static let proxyName = "proxy.corp.example"
    private static let networkServer = "192.0.2.53"

    /// The network's DNS and a rule another tool left behind both give the stand-in's address for the proxy. With the DNS entry gone
    /// and the network untrusted, nothing reaches it. Trusting the network lets the same answer through, so the first half is no
    /// accident of the setup.
    @RuntimeActor
    static func hostileNetwork() async throws -> ScenarioResult {
        let group = MultiThreadedEventLoopGroup.singleton
        let standIn = try await openStandIn(group)
        let unknowing = try await NXDOMAINDoHProvider.start(group: group, soaTTL: 60)
        ScenarioCleanup.register {
            do { try await unknowing.close() } catch { fputs("NXDOMAIN DoH provider close failed: \(error)\n", stderr) }
        }
        let rules = FakeSystemNameRules()
        return try await DNSEntryScenarios.run(
            name: "dns-proxy-address-hostile-network",
            proxy: UpstreamProxy(name: "Corp", host: proxyName, port: standIn.port, priority: 0),
            dohPort: unknowing.localAddress?.port, serverAnswers: "127.0.0.1", systemNames: rules
        ) { stage, check in
            stage.pushed.emit(PushedResolverReading(network: NetworkResolver(
                serviceID: "wifi", interface: "en0", servers: [networkServer]
            )))
            try await stage.pass()
            stage.machine.fakeRelay?.verdict = .refused
            stage.machine.tickHelper()
            stage.machine.tickHelper()
            stage.pushed.reportEntry(false)
            try await stage.pass()
            check("the entry is gone, so the network's DNS answers the Mac", stage.ownKey == nil)

            check("without the rule the request fails", try await request(stage) == 502)
            rules.set(paths: ["127.0.0.1": .network(interface: "lo0", isPrimary: true)])
            rules.set(rules: [SystemNameRule(domain: "corp.example", servers: [.init(address: "127.0.0.1", port: stage.corp.port)])])
            check("with the rule left behind it fails too", try await request(stage) == 502)
            check("the network's server was never asked for the proxy", stage.corp.count(proxyName) == 0)
            check("nothing reached the false address", standIn.requestHeadCount == 0)

            try await stage.configure {
                $0.dns.trustedNetworks = [TrustedNetwork(name: "Office", dnsServers: [networkServer])]
            }
            let through = try await stage.until { stage.events.contains { $0.event == "dns.trusted_network_changed" } }
            check("the network becomes trusted", through)
            check("then the same answer is used", try await request(stage) == 200 && standIn.requests.contains { $0.contains(ProxiedRequest.host) })
        } verify: { events, check in
            let failed = events.filter { $0.event == "dns.proxy_host_lookup_failed" }.compactMap(\.detail)
            check("the failed lookup is reported with its reason", failed.first == "name=\(proxyName) reason=unknown_name suppressed=0")
            let skipped = events.filter { $0.event == "dns.proxy_host_rule_skipped" }.compactMap(\.detail)
            check("the skipped rule is reported", skipped.first == "domain=corp.example reason=untrusted_network suppressed=0")
            check("neither event names an address", !(failed + skipped).contains { $0.contains("127.0.0.1") || $0.contains("192.0.2.") })
        }
    }

    /// An office without the VPN: only the network's DNS knows the proxy, and DNS over HTTPS never answers. Once the network is trusted,
    /// requests go through the proxy at once, also after a wake and while the DNS entry is gone.
    @RuntimeActor
    static func office() async throws -> ScenarioResult {
        let group = MultiThreadedEventLoopGroup.singleton
        let standIn = try await openStandIn(group)
        let doh = try await HangingListener.open(group: group)
        ScenarioCleanup.register { await doh.close() }
        let wake = FakeSystemWakeObserver()
        return try await DNSEntryScenarios.run(
            name: "dns-proxy-address-office",
            proxy: UpstreamProxy(name: "Corp", host: proxyName, port: standIn.port, priority: 0),
            dohPort: doh.port, serverAnswers: "127.0.0.1", wake: wake
        ) { stage, check in
            func joinOffice() {
                stage.pushed.emit(PushedResolverReading(network: NetworkResolver(
                    serviceID: "wifi", interface: "en0", servers: [networkServer], domains: ["corp.example"]
                )))
            }
            func passes() async throws -> (proxied: Bool, prompt: Bool, askedTheOffice: Bool) {
                let asked = stage.corp.count(proxyName)
                let began = ContinuousClock.now
                let proxied = try await request(stage) == 200
                return (proxied, ContinuousClock.now - began < .seconds(2), stage.corp.count(proxyName) > asked)
            }
            try await stage.report(.disconnected(reason: .userInitiated), live: [])
            joinOffice()
            try await stage.pass()
            check("untrusted, the request fails", try await request(stage) == 502)
            check("and nothing reached the proxy", standIn.requestHeadCount == 0)

            try await stage.configure {
                $0.dns.trustedNetworks = [TrustedNetwork(name: "Office", dnsServers: [networkServer], domains: ["corp.example"])]
            }
            let trusted = try await stage.until { stage.events.contains { $0.event == "dns.trusted_network_changed" } }
            check("the network becomes trusted", trusted)
            let first = try await passes()
            check("trusted, the request goes through the proxy", first.proxied)
            check("trusted, it does not wait for DNS over HTTPS", first.prompt)
            check("trusted, the office's server gave the address", first.askedTheOffice)

            wake.emitWake()
            let woken = try await stage.until { stage.events.contains { $0.event == "dns.network_trust_withheld" && ($0.detail ?? "").contains("system_wake") } }
            check("the wake holds the trust until a fresh reading", woken)
            joinOffice()
            let second = try await passes()
            check("after a wake, the request goes through the proxy", second.proxied)
            check("after a wake, it does not wait for DNS over HTTPS", second.prompt)
            check("after a wake, the office's server gave the address", second.askedTheOffice)

            stage.machine.fakeRelay?.verdict = .refused
            stage.machine.tickHelper()
            stage.machine.tickHelper()
            stage.pushed.reportEntry(false)
            try await stage.pass()
            check("the entry is gone", stage.ownKey == nil)
            check("the request still goes through the proxy", try await request(stage) == 200)
        } verify: { events, check in
            let through = events.filter { $0.event == "dns.proxy_host_via_trusted_network" }.compactMap(\.detail)
            check("the lookups are reported as the trusted network's", through.contains { $0.contains("outcome=answered") })
        }
    }

    /// The proxy listens before Conduit's DNS runs. A request in that gap waits, and then goes to the address the trusted network gave.
    /// With Conduit's DNS port taken, the proxy still starts and the names are left to macOS.
    @RuntimeActor
    static func atStart() async throws -> ScenarioResult {
        let group = MultiThreadedEventLoopGroup.singleton
        let standIn = try await openStandIn(group)
        let doh = try await HangingListener.open(group: group)
        ScenarioCleanup.register { await doh.close() }
        return try await DNSEntryScenarios.run(
            name: "dns-proxy-address-at-start",
            proxy: UpstreamProxy(name: "Corp", host: proxyName, port: standIn.port, priority: 0),
            dohPort: doh.port, serverAnswers: "127.0.0.1"
        ) { stage, check in
            try await stage.configure {
                $0.dns.trustedNetworks = [TrustedNetwork(name: "Office", dnsServers: [networkServer], domains: ["corp.example"])]
            }
            await stage.host.stopRuntime()
            stage.pushed.primedReading = PushedResolverReading(network: NetworkResolver(
                serviceID: "wifi", interface: "en0", servers: [networkServer], domains: ["corp.example"]
            ))
            let start = Task { try await stage.host.startRuntime() }
            check("the proxy listens", try await stage.until { stage.host.status().bindings.proxyPort != nil })
            let began = ContinuousClock.now
            check("a request at once goes through the proxy", try await request(stage) == 200)
            check("without waiting for DNS over HTTPS", ContinuousClock.now - began < .seconds(3))
            check("the trusted network's server gave the address", stage.corp.count(proxyName) > 0)
            try await start.value
            check("the proxy saw the request", standIn.requests.contains { $0.contains(ProxiedRequest.host) })

            await stage.host.stopRuntime()
            let taken = try await DatagramBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
            defer { taken.close(promise: nil) }
            let port = taken.localAddress?.port ?? 0
            try await stage.configure { $0.dnsForwarderPort = port }
            try await stage.host.startRuntime()
            check("with its port taken, DNS fails", stage.host.snapshot()?.dnsRunState == .failed)
            check("the proxy runs", stage.host.status().bindings.proxyPort != nil)
            check("the Mac keeps the network's DNS", stage.ownKey == nil)
        } verify: { events, check in
            let resumed = events.filter { $0.event == "connectivity.startup_resumed" }.compactMap(\.detail)
            check("each start says who looks up the proxies", resumed == ["lookup=conduit", "lookup=conduit", "lookup=macos"])
            let starts = events.map(\.event).filter { ["connectivity.startup_deferred", "connectivity.startup_resumed"].contains($0) }
            check("each start first puts its checks off", starts == Array(repeating: ["connectivity.startup_deferred", "connectivity.startup_resumed"], count: 3).flatMap(\.self))
            let failed = events.filter { $0.event == "dns.proxy_host_lookup_failed" }.compactMap(\.detail)
            check("no lookup failed\(failed.first.map { ": \($0)" } ?? "")", failed.isEmpty)
        }
    }

    /// With a VPN up, other lookups race DNS over HTTPS through the local proxy. The proxy's own name must not: that lookup would wait
    /// for the proxy it looks up.
    @RuntimeActor
    static func overDoH() async throws -> ScenarioResult {
        let group = MultiThreadedEventLoopGroup.singleton
        let standIn = try await openStandIn(group)
        let doh = FakeAnsweringDoHProvider(group: group, ip: "127.0.0.1", delay: .milliseconds(500))
        try await doh.start()
        ScenarioCleanup.register { await doh.stop() }
        return try await DNSEntryScenarios.run(
            name: "dns-proxy-address-over-doh",
            proxy: UpstreamProxy(name: "Corp", host: proxyName, port: standIn.port, priority: 0), dohPort: doh.port
        ) { stage, check in
            try await stage.report(.connected, live: ["utun6"])
            let began = ContinuousClock.now
            let status = Task { try await request(stage) }
            // The provider answers after 500 ms, so a lookup sent through Conduit's own proxy would still be there to see.
            let asked = try await stage.until { doh.requests(naming: "proxy") > 0 }
            check("the provider is asked for the proxy's name", asked)
            try await Task.sleep(for: .milliseconds(250))
            let open = stage.host.snapshot()?.metrics.openConnections.rawValue
            check("only the request itself is in Conduit's proxy, no lookup", open == 1)
            check("the request goes through the named proxy", try await status.value == 200)
            check("without waiting for a lookup that waits for it", ContinuousClock.now - began < .seconds(3))
            // Conduit's own connectivity check can reach the proxy beside the request.
            check("the proxy saw the request", standIn.requests.contains { $0.contains(ProxiedRequest.host) })
            check("and no lookup reached it", !standIn.requests.contains { $0.contains("dns-query") })
        } verify: { events, check in
            check("no lookup of the proxy's name failed", !events.contains { $0.event == "dns.proxy_host_lookup_failed" })
        }
    }

    @RuntimeActor
    private static func request(_ stage: DNSEntryScenarios.Stage) async throws -> Int? {
        guard let port = stage.host.status().bindings.proxyPort else { return nil }
        return try await ProxiedRequest.status(proxyPort: port)
    }

    @RuntimeActor
    private static func openStandIn(_ group: EventLoopGroup) async throws -> FakeUpstreamProxy {
        let standIn = FakeUpstreamProxy(
            group: group, originHost: "127.0.0.1", originPort: 9, requireAuth: false,
            plainHTTPResponse: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        )
        try await standIn.start()
        ScenarioCleanup.register { await standIn.stop() }
        return standIn
    }
}

/// One plain request for a made-up site through the host's proxy.
enum ProxiedRequest {
    static let host = "site.example.net"

    /// The status of the reply, or nil when none came within fifteen seconds.
    static func status(proxyPort: Int) async throws -> Int? {
        let received = NIOLockedValueBox("")
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(Collector(received: received)) }
            .connect(host: "127.0.0.1", port: proxyPort).get()
        defer { channel.close(promise: nil) }
        try await channel.writeAndFlush(ByteBuffer(string:
            "GET http://\(host)/ HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n"
        )).get()
        for _ in 0..<1500 {
            let words = received.withLockedValue { $0 }.split(separator: "\r\n", maxSplits: 1).first?.split(separator: " ") ?? []
            if words.count > 1, received.withLockedValue({ $0.contains("\r\n") }) { return Int(words[1]) }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private final class Collector: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        private let received: NIOLockedValueBox<String>

        init(received: NIOLockedValueBox<String>) { self.received = received }

        func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
            let text = String(buffer: unwrapInboundIn(data))
            received.withLockedValue { $0 += text }
        }
    }
}
