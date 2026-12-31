// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import PlatformMac
import XCTest
@testable import ConduitRuntime
@testable import ProxyKernel

/// The daemon's loop over what should run, and the record of the Stops (decision 0081). `pm-sim daemon-keeps-running` runs the launches.
final class RuntimeHostKeeperTests: XCTestCase {
    private var harness: InteractiveHostHarness?

    override func tearDown() async throws {
        await harness?.tearDown()
        harness = nil
        try await super.tearDown()
    }

    @RuntimeActor private func makeHost(tunnels: [TunnelDefinition] = []) async throws -> RuntimeHost {
        let harness = try makeInteractiveHarness(
            platform: PlatformIntegrationConfig(manageSystemProxy: true, manageSystemDNS: true), dnsForwarderEnabled: true, tunnels: tunnels
        )
        self.harness = harness
        return try await harness.makeHost()
    }

    @RuntimeActor private func eventually(_ condition: @RuntimeActor () -> Bool) async throws -> Bool {
        for _ in 0..<2_000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        return condition()
    }

    @RuntimeActor private func events(_ host: RuntimeHost, _ name: String) -> [String] {
        host.orchestrator.eventLog.events.filter { $0.event == name }.map { $0.detail ?? "" }
    }

    // MARK: - The loop

    /// Whatever took it down, a part that should run comes back, and nothing else is touched.
    @RuntimeActor func testAPartThatWentDownByItselfIsStartedAgain() async throws {
        let host = try await makeHost(tunnels: [TunnelDefinition(localPort: 0, remoteHost: "127.0.0.1", remotePort: 9)])
        await host.keepRunning(opening: nil, retryPause: .milliseconds(50))
        XCTAssertEqual(host.modulesDown(), [])

        let revisions = host.moduleRevisions
        await host.orchestrator.stopTunnels()
        let tunnels = try await eventually { host.modulesDown().isEmpty }
        XCTAssertTrue(tunnels)
        await host.orchestrator.stopDNS()
        let dns = try await eventually { host.modulesDown().isEmpty }
        XCTAssertTrue(dns)
        XCTAssertEqual(host.moduleRevisions.proxy, revisions.proxy, "the proxy was left alone")
    }

    /// The app's own host is told what runs by the app, so nothing there may start by itself.
    @RuntimeActor func testAHostThatKeepsNothingRunningStartsNothing() async throws {
        let host = try await makeHost()
        try await host.startRuntime()
        await host.orchestrator.stopDNS()
        _ = await host.reloadConfiguration()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(host.modulesDown(), [.dns, .tunnels])
        let stop = await host.stopProxy()
        XCTAssertTrue(stop.outlastsRestart)
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.environment.stopRecordFile.path))
    }

    @RuntimeActor func testDNSTurnedOffInTheSettingsIsStopped() async throws {
        let host = try await makeHost()
        await host.keepRunning(opening: nil)
        var config = try ProxyConfigPersistence.load(in: host.environment, allowMissing: false)
        config.dnsForwarderEnabled = false
        try ProxyConfigPersistence.save(config, in: host.environment)
        _ = await host.reloadConfiguration()
        let down = try await eventually { host.modulesDown().contains(.dns) && host.lanesIdle && host.pendingAdmissions == 0 }
        XCTAssertTrue(down)
        XCTAssertTrue(host.runtimeState().proxyIsUp)
        XCTAssertEqual(harness?.savedDNSEnabled, false)
        XCTAssertEqual(StopRecordFile(fileURL: host.environment.stopRecordFile).read(), .success([]))
    }

    /// A Stop during the launch is newer than the loop's own Start, wins, and is not undone.
    @RuntimeActor func testAStopDuringTheLaunchWins() async throws {
        let host = try await makeHost()
        let launch = Task { @RuntimeActor in await host.keepRunning(opening: nil, retryPause: .milliseconds(20)) }
        while host.pendingAdmissions == 0 { await Task.yield() }
        await host.stopRuntime()
        await launch.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(host.modulesDown(), RuntimeHost.allModules)
        XCTAssertFalse(host.workflow.isTerminal, "the daemon goes on")
        XCTAssertEqual(StopRecordFile(fileURL: host.environment.stopRecordFile).read(), .success(RuntimeHost.allModules))
    }

    /// The quit is no person's Stop: it leaves the record alone, and nothing starts after it.
    @RuntimeActor func testTheQuitRecordsNoStop() async throws {
        let host = try await makeHost()
        await host.keepRunning(opening: nil, retryPause: .milliseconds(20))
        _ = await host.stopTunnels()
        await host.shutdown()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(host.modulesDown(), RuntimeHost.allModules)
        XCTAssertEqual(StopRecordFile(fileURL: host.environment.stopRecordFile).read(), .success([.tunnels]))
    }

    /// A port that stays taken is reported once, and the status goes on naming the reason between the attempts.
    @RuntimeActor func testAPartThatCannotStartKeepsItsReason() async throws {
        let port = try HeldTCPPort()
        let host = try await makeHost(tunnels: [TunnelDefinition(localPort: port.port, remoteHost: "127.0.0.1", remotePort: 9)])
        await host.keepRunning(opening: nil, retryPause: .milliseconds(50))
        XCTAssertEqual(host.modulesDown(), [.tunnels])
        let again = try await eventually { self.events(host, "lifecycle.module_settled").filter { $0.contains("module=tunnels") }.count >= 3 }
        XCTAssertTrue(again, "it is tried again and again")
        XCTAssertEqual(events(host, "keeper.retry_scheduled"), ["module=tunnels command=start retry_s=0"])
        let named = try await eventually { host.orchestrator.snapshot.tunnelsRunState == .failed }
        XCTAssertTrue(named)
        XCTAssertNotNil(host.orchestrator.snapshot.tunnelsError)
        _ = await host.stopTunnels()
        XCTAssertEqual(host.orchestrator.snapshot.tunnelsRunState, .stopped, "a Stop ends the failure")
        XCTAssertNil(host.orchestrator.snapshot.tunnelsError)
    }

    /// Every host cleans up after a proxy that could not bind. That must not wipe the reason the menu and `pmctl status` show.
    @RuntimeActor func testAProxyThatCannotBindKeepsItsReason() async throws {
        let port = try HeldTCPPort()
        let host = try await makeHost()
        var config = try ProxyConfigPersistence.load(in: host.environment, allowMissing: false)
        config.localPort = port.port
        try ProxyConfigPersistence.save(config, in: host.environment)
        _ = await host.reloadConfiguration()
        do {
            _ = try await host.startProxy(conditionalDNS: false)
            XCTFail("the port is taken")
        } catch {}
        XCTAssertEqual(host.orchestrator.snapshot.runtimeStatus.state, .failed)
        XCTAssertNotNil(host.orchestrator.snapshot.proxyError)
        XCTAssertFalse(harness?.machine.service("Wi-Fi").routesThroughAProxy ?? true, "its settings are given back all the same")
        _ = await host.stopProxy()
        XCTAssertEqual(host.orchestrator.snapshot.runtimeStatus.state, .stopped)
        XCTAssertNil(host.orchestrator.snapshot.proxyError)
    }

    // MARK: - The record

    func testTheRecordIsReadBackAndEveryOtherContentIsNamed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pm-stops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { removeScratch([directory]) }
        let url = directory.appendingPathComponent(RuntimeEnvironment.stopRecordFileName)
        let record = StopRecordFile(fileURL: url)
        XCTAssertEqual(record.read(), .success([]), "no file: nobody stopped anything")
        for stopped in [Set(ControlModule.allCases), [.dns], []] {
            try record.write(stopped)
            XCTAssertEqual(record.read(), .success(stopped))
        }
        try record.write([.tunnels, .proxy])
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self), #"{"stopped":["proxy","tunnels"],"version":1}"#)

        let bad: [(String, StopRecordFault)] = [
            ("", .undecodable), ("{", .undecodable), (#"{"version":1}"#, .undecodable), (#"{"version":1,"stopped":["mail"]}"#, .undecodable),
            (#"{"version":2,"stopped":["mail"]}"#, .unsupportedVersion), (String(repeating: " ", count: StopRecordFile.maximumBytes + 1), .oversized),
        ]
        for (content, fault) in bad {
            try Data(content.utf8).write(to: url)
            XCTAssertEqual(record.read(), .failure(fault), content.prefix(40).description)
        }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertEqual(record.read(), .failure(.io))
        XCTAssertThrowsError(try record.write([.proxy]))
    }
}

/// A loopback TCP port that another program listens on.
private final class HeldTCPPort {
    let port: Int
    private let descriptor: Int32

    init() throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && listen(descriptor, 1) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard listening else { throw CocoaError(.fileWriteUnknown) }
        self.descriptor = descriptor
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    deinit { Darwin.close(descriptor) }
}
