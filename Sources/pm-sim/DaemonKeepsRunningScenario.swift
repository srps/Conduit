// SPDX-License-Identifier: Apache-2.0
import ConduitRuntime
import ConduitShared
import Darwin
import Foundation
import PlatformMac
import ProxyKernel

/// `daemon-keeps-running` (decision 0081): what should run runs, whatever comes at whatever moment of the launch, and a Stop lasts until a
/// Start. Every launch is a new host on the same fake Mac, whose system DNS and system proxy Conduit manages.
@RuntimeActor
enum DaemonKeepsRunningScenario {
    /// What a person does while the daemon launches, and which parts should then run.
    private enum Act: String, CaseIterable {
        case nothing, stopEverything, stopProxy, stopDNS, stopTunnels, stopAndStart, startTwice, reload, turnDNSOff, turnTunnelsOff

        var running: Set<ControlModule> {
            switch self {
            case .nothing, .stopAndStart, .startTwice, .reload: [.proxy, .dns, .tunnels]
            case .stopEverything: []
            case .stopProxy: [.dns, .tunnels]
            case .stopDNS, .turnDNSOff: [.proxy, .tunnels]
            case .stopTunnels, .turnTunnelsOff: [.proxy, .dns]
            }
        }

        var recorded: Set<ControlModule> {
            switch self {
            case .stopEverything: [.proxy, .dns, .tunnels]
            case .stopProxy: [.proxy]
            case .stopTunnels: [.tunnels]
            default: []
            }
        }

        @RuntimeActor func perform(on host: RuntimeHost, _ mac: DaemonMac) async throws {
            switch self {
            case .nothing: break
            case .stopEverything: await host.stopRuntime()
            case .stopProxy: _ = await host.stopProxy()
            case .stopDNS: _ = await host.stopDNS()
            case .stopTunnels: _ = await host.stopTunnels()
            case .stopAndStart:
                await host.stopRuntime()
                try await host.startRuntime()
            case .startTwice:
                // The second Start may take the first one's place.
                async let first: Void = host.startRuntime()
                async let second: Void = host.startRuntime()
                _ = try? await first
                _ = try? await second
            case .reload:
                try mac.edit { $0.profileName = "Reloaded" }
                try await reload(host)
            case .turnDNSOff:
                try mac.edit { $0.dnsForwarderEnabled = false }
                try await reload(host)
            case .turnTunnelsOff:
                try mac.edit { $0.tunnelDefinitions[0].enabled = false }
                try await reload(host)
            }
        }

        /// A reload is refused while the host works on the files, and the person sends it again.
        @RuntimeActor private func reload(_ host: RuntimeHost) async throws {
            while case .refused(.busy) = await host.reloadConfiguration() { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    private static func running(_ host: RuntimeHost) -> Set<ControlModule> {
        let status = host.status()
        var running: Set<ControlModule> = []
        if host.runtimeState().proxyIsUp { running.insert(.proxy) }
        if status.dnsRunState == "running" { running.insert(.dns) }
        if status.tunnelsRunState == "running" { running.insert(.tunnels) }
        return running
    }

    /// Whether the parts that run, the Mac's DNS and the record are what `act` asks for, now and a moment later.
    private static func settles(_ host: RuntimeHost, _ mac: DaemonMac, as act: Act) async throws -> Bool {
        func holds() -> Bool {
            running(host) == act.running && (act.running.contains(.dns) ? mac.hasConduitDNS : mac.hasOwnDNS)
                && StopRecordFile(fileURL: mac.environment.stopRecordFile).read() == .success(act.recorded)
        }
        guard try await waitUntil(holds) else { return false }
        try await Task.sleep(for: .milliseconds(30))
        return holds()
    }

    /// The commands one whole launch sends the Mac.
    private static func launchCommands() async throws -> Int {
        let mac = try await DaemonMac()
        let host = try await mac.launch()
        await host.keepRunning(opening: nil)
        var count: Int
        repeat {
            count = mac.gate.count
            try await Task.sleep(for: .milliseconds(100))
        } while mac.gate.count != count
        await host.shutdown()
        var notes: [String] = []
        mac.end(confirmed: true, notes: &notes)
        return count
    }

    /// One launch per moment: `act` is sent while the host waits for that command to the Mac, and the last time once it is up. A second
    /// launch must then find the same. Returns what was wrong.
    private static func launches(with act: Act, moments: Int) async throws -> [String] {
        let mac = try await DaemonMac()
        var wrong: [String] = []
        for moment in 0...moments {
            // What one act decides while it is overtaken may shorten the launch, so a late moment may never come: then the act meets the end.
            mac.gate.arm(skipping: moment)
            let host = try await mac.launch()
            async let launch: Void = host.keepRunning(opening: nil, retryPause: .milliseconds(100))
            for _ in 0..<60 where !mac.gate.reached { try await Task.sleep(for: .milliseconds(5)) }
            async let acted: Void = act.perform(on: host, mac)
            // In every second round the act has its time before the held command goes on.
            if moment % 2 == 0 { try await Task.sleep(for: .milliseconds(20)) } else { await Task.yield() }
            mac.gate.release()
            do { try await acted } catch { wrong.append("\(moment): \(error)") }
            await launch
            if try await !settles(host, mac, as: act) {
                wrong.append("\(moment): \(running(host).map(\.rawValue).sorted()) own DNS \(mac.hasOwnDNS)")
            }
            await host.shutdown()
            if !mac.hasOwnDNS { wrong.append("\(moment): the end left the Mac's DNS changed") }

            let next = try await mac.launch()
            await next.keepRunning(opening: nil, retryPause: .milliseconds(100))
            if try await !settles(next, mac, as: act) { wrong.append("\(moment), next launch: \(running(next).map(\.rawValue).sorted())") }
            // Everything on again for the next moment.
            try mac.edit {
                $0.dnsForwarderEnabled = true
                $0.tunnelDefinitions[0].enabled = true
                $0.profileName = "Default"
            }
            _ = await next.reloadConfiguration()
            try await next.startRuntime()
            await next.shutdown()
        }
        mac.end(confirmed: true, notes: &wrong)
        return wrong
    }

    static func run() async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        var notes = ["a fake Mac and loopback listeners; no machine or helper effects"]
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }

        let moments = try await launchCommands()
        try await withThrowingTaskGroup(of: (Act, [String]).self) { group in
            for act in Act.allCases { group.addTask { (act, try await launches(with: act, moments: moments)) } }
            for try await (act, wrong) in group {
                check("\(act.rawValue), at each of the launch's \(moments) commands to the Mac and after them, ends with exactly what should run, "
                      + "also after the next launch", wrong.isEmpty)
                if !wrong.isEmpty { notes.append("\(act.rawValue): \(wrong.count) wrong: \(wrong.prefix(4).joined(separator: "; "))") }
            }
        }

        let mac = try await DaemonMac()
        var host = try await mac.launch()
        func events() async -> String {
            await host.flushEvents()
            return (try? String(contentsOf: mac.environment.eventsFile, encoding: .utf8)) ?? ""
        }
        func relaunch() async throws {
            await host.shutdown()
            host = try await mac.launch()
            await host.keepRunning(opening: nil, retryPause: .milliseconds(100))
        }
        let record = mac.environment.stopRecordFile
        let all = Set(ControlModule.allCases)

        await host.keepRunning(opening: nil, retryPause: .milliseconds(100))
        check("everything runs", running(host) == all && mac.hasConduitDNS)
        let commands = mac.gate.count
        let revisions = host.moduleRevisions
        try await Task.sleep(for: .seconds(1))
        check("with nothing to do it sends the Mac no command, starts nothing and writes no record",
              mac.gate.count == commands && host.moduleRevisions == revisions && !FileManager.default.fileExists(atPath: record.path))

        // The record cannot be written: a directory is in its place.
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: false)
        let stop = await host.stopProxy()
        check("a Stop that cannot be recorded is done and says so", stop.stopped == [.proxy] && !stop.outlastsRestart && running(host) == [.dns, .tunnels])
        let unsaved = await events().contains("keeper.stops_unsaved")
        check("and the cause is recorded", unsaved)
        try FileManager.default.removeItem(at: record)
        check("it is saved as soon as that is possible",
              try await waitUntil { StopRecordFile(fileURL: record).read() == .success([.proxy]) } && running(host) == [.dns, .tunnels])

        // The record cannot be read.
        await host.shutdown()
        try Data("{\"version\":1,\"stopped\":[\"pro".utf8).write(to: record)
        try await relaunch()
        let unreadable = await events().contains("keeper.stops_unreadable")
        check("a record that cannot be read counts as empty, with an event", running(host) == all && unreadable)
        let next = await host.stopTunnels()
        check("and it is replaced by the next Stop", next.outlastsRestart && StopRecordFile(fileURL: record).read() == .success([.tunnels]))
        try await host.startRuntime()
        check("a Start clears it", StopRecordFile(fileURL: record).read() == .success([]))

        // DNS turned off and on again in the settings: the settings alone decide.
        _ = await host.stopDNS()
        check("DNS alone is stopped in the settings, not in the record",
              mac.hasOwnDNS && StopRecordFile(fileURL: record).read() == .success([]))
        try mac.edit { $0.dnsForwarderEnabled = true }
        _ = await host.reloadConfiguration()
        check("DNS turned on again in the settings runs", try await waitUntil { mac.hasConduitDNS && running(host) == all })

        // DNS turned off in the settings on a Mac that a version before 0082 left on 127.0.0.1, and that refuses to take its servers back.
        await host.shutdown()
        try mac.replaceDNSAsBefore0082()
        mac.locations.refuseWrites(true)
        try await relaunch()
        try mac.edit { $0.dnsForwarderEnabled = false }
        _ = await host.reloadConfiguration()
        let kept = try await waitUntil { await events().contains("module=dns command=stop") }
        check("DNS that the Mac still uses goes on answering", kept && mac.machine.dnsRelayRunning && running(host) == all)
        check("the settings still say off", try !ProxyConfigPersistence.load(in: mac.environment, allowMissing: false).dnsForwarderEnabled)
        mac.locations.refuseWrites(false)
        check("DNS stops once the Mac has its own servers back", try await waitUntil { mac.hasOwnDNS && running(host) == [.proxy, .tunnels] })
        try mac.edit { $0.dnsForwarderEnabled = true }
        _ = await host.reloadConfiguration()
        check("and it runs again when the settings say so", try await waitUntil { mac.hasConduitDNS && running(host) == all })

        // Another program holds the proxy's port at launch.
        let holder = try PortHolder()
        try mac.edit { $0.localPort = holder.port }
        try await relaunch()
        check("a proxy whose port is taken takes nothing else down", running(host) == [.dns, .tunnels] && mac.hasConduitDNS)
        let retrying = await events().contains("keeper.retry_scheduled")
        check("an event says that it is tried again", retrying)
        // A person saves the file, without a reload, while the daemon has something to start.
        try mac.edit { $0.profileName = "Saved without a reload" }
        holder.close()
        check("it runs once the port is free, also when the settings file changed meanwhile", try await waitUntil { running(host) == all })
        let reports = await events().components(separatedBy: "module=proxy command=start").count - 1
        check("the failing attempts were reported once", reports == 1)

        await host.shutdown()
        check("the end gives the Mac its own DNS back", mac.hasOwnDNS)
        let flush = await host.flushEvents()
        mac.end(confirmed: flush.allConfirmed, notes: &notes)
        return ScenarioResult(
            name: "daemon-keeps-running", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0, clientsClosedEarly: 0, totalBytes: 0,
            durationSeconds: Date().timeIntervalSince(began), aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0,
            earliestClose: nil, latestClose: nil, assertions: assertions, notes: notes
        )
    }
}

/// Another program that listens on a loopback port.
private struct PortHolder {
    let port: Int
    private let descriptor: Int32

    init() throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(descriptor, socketAddress, length) == 0 && listen(descriptor, 1) == 0
                    && getsockname(descriptor, socketAddress, &length) == 0
            }
        }
        guard listening else { throw ScenarioExecutionError(message: "no loopback port to hold: errno \(errno)") }
        self.descriptor = descriptor
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() { _ = Darwin.close(descriptor) }
}
