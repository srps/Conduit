// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import ProxyKernel

/// A SOCKS5 client names its target as up to 255 bytes of anything, and the
/// listener writes that name into log lines and into the CONNECT request line
/// and `Host` header of a request that carries Conduit's `Proxy-Authorization`.
/// A name that is not a host (CR LF, a space and `=`, userinfo) is refused when
/// the request is parsed, with one `connection.socks5_name_rejected` and no log
/// line or CONNECT of its own; a well-formed name still tunnels (#309).
enum TunnelTargetScenarios {
    @RuntimeActor
    static func crlfTargetRefused(verbose: Bool) async throws -> ScenarioResult {
        let name = "tunnel-target-crlf"
        let start = Date()
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let logger = RecordingLogSink(minLevel: .debug)
        let harness = SimHarness(verbose: verbose, logger: logger)
        ScenarioCleanup.register { await harness.stop() }
        try await harness.start(
            originBehavior: .silent,
            socksEnabled: true,
            eventSink: { event in events.withLockedValue { if $0.count < 64 { $0.append(event) } } }
        )
        guard let socksPort = harness.server?.socksListeningPort, let upstream = harness.upstream else {
            throw NSError(domain: "pm-sim.tunnel-target", code: 1, userInfo: [NSLocalizedDescriptionKey: "SOCKS5 listener did not start"])
        }

        let forgedNames = ["a.corp.example\r\nX-Injected: 1", "a.corp.example upstream=X-Injected", "alice:s3cr3t@a.corp.example"]
        var forgedReplies: [UInt8?] = []
        for forged in forgedNames {
            forgedReplies.append(try await reply(connecting: forged, port: 443, socksPort: socksPort, harness: harness))
        }
        let headsAfterForged = upstream.requestHeadCount
        let rejected = events.withLockedValue { $0 }.filter { $0.event == "connection.socks5_name_rejected" }
        let detail = rejected.first?.detail ?? ""
        let forgedText = (logger.entries().map(\.message) + events.withLockedValue { $0 }.map { $0.detail ?? "" })
            .filter { text in ["X-Injected", "s3cr3t", "\r", "\n"].contains { text.contains($0) } }

        let wellFormed = try await reply(connecting: "origin.corp.example", port: 443, socksPort: socksPort, harness: harness)
        let tunnelsAfterWellFormed = upstream.connectCount

        return ScenarioResult(
            name: name,
            clientCount: forgedNames.count + 1, clientsOpened: forgedNames.count + 1,
            clientsWithFirstByte: forgedNames.count + 1, clientsClosedEarly: forgedNames.count,
            totalBytes: 0,
            durationSeconds: Date().timeIntervalSince(start),
            aggregateMBps: 0,
            minBytes: 0, maxBytes: 0, medianBytes: 0,
            earliestClose: nil, latestClose: nil,
            assertions: [
                .init("every forged name got a general-failure reply", forgedReplies == forgedNames.map { _ in 0x01 }),
                .init("no forged name reached the upstream", headsAfterForged == 0),
                .init("one connection.socks5_name_rejected for the three", rejected.count == 1),
                .init("the event shows only the first name's length", detail == "name_bytes=\(forgedNames[0].utf8.count) suppressed=0"),
                .init("no log line or event holds a forged name's text", forgedText.isEmpty),
                .init("a well-formed name still tunnels", wellFormed == 0x00 && tunnelsAfterWellFormed == 1),
            ],
            notes: [
                "forgedReplies=\(forgedReplies.map { $0.map { String(format: "0x%02X", $0) } ?? "<none>" })",
                "upstreamHeadsAfterForged=\(headsAfterForged)",
                "rejected=\(rejected.map { $0.detail ?? "" })",
                "forgedText=\(forgedText.map(\.debugDescription))",
                "wellFormedReply=\(wellFormed.map { String(format: "0x%02X", $0) } ?? "<none>") tunnels=\(tunnelsAfterWellFormed)",
            ]
        )
    }

    /// Tunnel health is joined to a binding by ID. Reject a duplicate
    /// before touching the listener table, including on a hot reload (#435).
    @RuntimeActor
    static func duplicateTunnelIDs() async throws -> ScenarioResult {
        let began = Date()
        let first = TunnelDefinition(localPort: 0, remoteHost: "127.0.0.1", remotePort: 5432, label: "first")
        var second = TunnelDefinition(localPort: 0, remoteHost: "127.0.0.1", remotePort: 6379, label: "second")
        var disabled = first
        disabled.enabled = false
        var valid = ProxyConfig()
        valid.upstreams = []
        valid.tunnels.definitions = [first, disabled, second]
        second.id = first.id
        var duplicate = valid
        duplicate.tunnels.definitions[2] = second
        let config = try CanonicalJSON.decoder().decode(ProxyConfig.self, from: ProxyConfigPersistence.stagedFileData(for: duplicate))
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink())
        ScenarioCleanup.register { await orchestrator.stopTunnels() }
        await orchestrator.startTunnels()
        let rejected = orchestrator.snapshot.tunnelsRunState == .failed && orchestrator.snapshot.bindings.tunnels.isEmpty
        let reason = orchestrator.snapshot.tunnelsError ?? ""
        await orchestrator.stopTunnels()
        await orchestrator.applyConfigChange(valid)
        await orchestrator.startTunnels()
        let bindings = orchestrator.snapshot.bindings.tunnels
        let ports = Set(bindings.map(\.localPort))
        await orchestrator.applyConfigChange(config)
        let retained = orchestrator.config.tunnels == valid.tunnels && orchestrator.snapshot.bindings.tunnels == bindings
        let reported = orchestrator.eventLog.events.contains { $0.event == "config.tunnels_reconcile_rejected" }
        await orchestrator.stopTunnels()
        return ScenarioResult(
            name: "tunnel-duplicate-id", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0, clientsClosedEarly: 0,
            totalBytes: 0, durationSeconds: Date().timeIntervalSince(began), aggregateMBps: 0,
            minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("a duplicate enabled ID blocks apply after a file round trip", !config.startBlockingProblems.isEmpty),
                .init("start refuses the batch before binding and identifies both rows", rejected && reason.contains("1 and 3")),
                .init("a disabled duplicate leaves two distinct ephemeral listeners", bindings.count == 2 && ports.count == 2 && !ports.contains(0)),
                .init("rejected reload preserves the applied configuration and both listeners", retained && reported),
            ], notes: [reason]
        )
    }

    /// A proxied port tunnel writes its remote host into the CONNECT it sends. Validation flags one that is not a host name
    /// or IP literal without holding back the proxy, and the tunnel start refuses that tunnel alone, with one
    /// `tunnel.start_refused` that leaves the host out, and says "refused", not "failed to bind".
    @RuntimeActor
    static func proxiedRemoteHostRefused(verbose: Bool) async throws -> ScenarioResult {
        let name = "tunnel-remote-host-refused"
        let start = Date()
        var config = ProxyConfig()
        config.localPort = 0
        config.localPACEnabled = false
        config.upstreams = []
        config.tunnels.definitions = [
            TunnelDefinition(localPort: 0, remoteHost: "db.corp.example\r\nX-Injected: 1", remotePort: 5432, proxied: true, label: "crlf"),
            TunnelDefinition(localPort: 0, remoteHost: "db.corp.example", remotePort: 5432, proxied: true, label: "proxied"),
            TunnelDefinition(localPort: 0, remoteHost: "bücher.corp.example", remotePort: 5432, label: "direct-unicode"),
            TunnelDefinition(localPort: 0, remoteHost: "   ", remotePort: 5432, proxied: true, label: "blank"),
        ]
        let problems = config.validate().map(\.check)
        let logger = RecordingLogSink(minLevel: verbose ? .debug : .info)
        let orchestrator = ProxyOrchestrator(config: config, logger: logger, authenticatorProvider: { _ in MockAuthenticator() })
        ScenarioCleanup.register {
            await orchestrator.stopTunnels()
            await orchestrator.stopProxy()
        }
        try await orchestrator.startProxy()
        await orchestrator.startTunnels()
        let bound = orchestrator.snapshot.bindings.tunnels.map(\.label)
        let status = orchestrator.snapshot.tunnelsError ?? ""
        let refused = orchestrator.eventLog.events.filter { $0.event == "tunnel.start_refused" }.map { $0.detail ?? "" }
        let leaked = (logger.entries().map(\.message) + orchestrator.eventLog.events.map { $0.detail ?? "" })
            .filter { $0.contains("X-Injected") }
        await orchestrator.stopTunnels()
        await orchestrator.stopProxy()

        return ScenarioResult(
            name: name,
            clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0, clientsClosedEarly: 0, totalBytes: 0,
            durationSeconds: Date().timeIntervalSince(start),
            aggregateMBps: 0,
            minBytes: 0, maxBytes: 0, medianBytes: 0,
            earliestClose: nil, latestClose: nil,
            assertions: [
                .init("validation flags only the proxied rows that are not hosts, and nothing blocks the proxy",
                      problems == [
                          "invalid_tunnel_remote_host field=tunnels.definitions[0].remoteHost",
                          "invalid_tunnel_remote_host field=tunnels.definitions[3].remoteHost",
                      ] && config.startBlockingProblems.isEmpty),
                .init("every other tunnel binds, the direct Unicode row included", bound == ["proxied", "direct-unicode"]),
                .init("one tunnel.start_refused per refused row, without the host",
                      refused == Array(repeating: "localPort=0 remotePort=5432 reason=remote_host_not_a_host", count: 2)),
                .init("the status says refused, not a bind failure",
                      status == "2 proxied tunnel(s) refused because the remote host is not a host name or IP address."),
                .init("no log line or event holds the refused host's text", leaked.isEmpty),
            ],
            notes: ["problems=\(problems)", "bound=\(bound)", "status=\(status)", "refused=\(refused)", "leaked=\(leaked.count)"]
        )
    }

    /// The reply code of one SOCKS5 CONNECT for `host` as a name, nil when the listener closed without one.
    private static func reply(connecting host: String, port: Int, socksPort: Int, harness: SimHarness) async throws -> UInt8? {
        let request: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(host.utf8.count)] + Array(host.utf8)
            + [UInt8(port >> 8), UInt8(port & 0xFF)]
        let responses = try await SOCKS5AuditClient.exchange(
            group: harness.group, port: socksPort, writes: [[0x05, 0x01, 0x00], request], expectedResponses: 2
        )
        return responses.count == 2 ? responses[1].dropFirst().first : nil
    }
}
