// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOPosix
import PlatformMac
import ProxyKernel

enum TunnelResolverCleanupScenario {
    static func run() async throws -> ScenarioResult {
        let began = Date()
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("pm-tunnel-cleanup-\(UUID())", isDirectory: true)
        let machine = FakeMachine(resolverDirectory: root)
        defer {
            do { try files.removeItem(at: root) }
            catch { fputs("tunnel-resolver-cleanup scratch cleanup failed: \(error.localizedDescription)\n", stderr) }
        }
        let group = MultiThreadedEventLoopGroup.singleton
        let logger = DiscardingLogSink()
        let events = RuntimeEventLog()
        let pool = ConnectionPool(group: group, logger: logger, configProvider: { ProxyConfig() },
                                  authenticatorProvider: { _ in MockAuthenticator() })
        defer { pool.closeAll() }
        let coordinator = CONNECTCoordinator(pool: pool, authenticatorProvider: { _ in MockAuthenticator() }, logger: logger)
        let resolver = TunnelResolverManager(privilegeClient: machine, logger: logger, resolverDirectory: root.path,
                                             work: PlatformWork(label: "pm-sim.tunnel-resolver-cleanup"))
        let forwarder = TunnelForwarder(group: group, connectCoordinator: coordinator, connectionPool: pool, logger: logger,
                                        resolverManager: resolver, dnsResponderPort: 0, eventSink: { events.append($0) })
        let names = ["a.example", "b.example"]
        let rows = names.map { TunnelDefinition(localPort: 0, remoteHost: $0, remotePort: 443, proxied: true) }
        let result = await forwarder.start(tunnels: rows, listenHost: "127.0.0.1")
        let applied = result.dnsOverrideStatus == .active(hostnames: names)
            && names.allSatisfy { machine.resolverFile(for: $0) != nil }

        // A directory in place of one file must survive, and the other
        // removal must still complete. Retry after the obstruction is gone.
        let blocker = root.appendingPathComponent(names[1])
        do {
            try files.removeItem(at: blocker)
            try files.createDirectory(at: blocker, withIntermediateDirectories: false)
        } catch {
            await forwarder.stop()
            throw error
        }
        await forwarder.stop()
        let partial = files.fileExists(atPath: blocker.path) && machine.resolverFile(for: names[0]) == nil
        if files.fileExists(atPath: blocker.path) { try files.removeItem(at: blocker) }
        await forwarder.stop()
        await forwarder.stop()
        let removals = machine.privilege.commands(matching: .removeDNS).compactMap(\.first)
        let results = events.events.filter { $0.event == "tunnel.resolver_cleanup" }.compactMap(\.detail)
        return ScenarioResult(
            name: "tunnel-resolver-cleanup", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("both proxied tunnel resolvers were installed in scratch", applied),
                .init("one failed removal preserves the directory and clears the other file", partial),
                .init("only the unresolved name is retried and absence ends the retry", removals == names + [names[1]]),
                .init("both cleanup outcomes are reported", results == ["removed=1 failed=1", "removed=1 failed=0"]),
            ],
            notes: results
        )
    }
}
