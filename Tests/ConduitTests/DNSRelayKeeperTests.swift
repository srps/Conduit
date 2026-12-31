// SPDX-License-Identifier: Apache-2.0
@testable import ConduitShared
@testable import HelperSupport
import PlatformMac
import ProxyKernel
import XCTest

/// The helper's policy for port 53 (decision 0077), over a scripted relay, store and record.
final class DNSRelayKeeperTests: XCTestCase {
    private let relay = FakeSystemDNSRelay()
    private let store = FakeVPNDNSStore()
    private let record = FakeDNSRelayRecord()
    private var running: [pid_t: ProcessIdentity] = [:]
    private var outcomes: [DNSRelayOutcome] = []
    private lazy var keeper = makeKeeper()

    private let conduit: pid_t = 100
    private let network = "192.0.2.53"
    private let manual = "198.51.100.53"

    override func setUp() {
        running = [100: identity(100), 200: identity(200)]
        store.setTunnel("wifi", .init(dns: ["ServerAddresses": .strings([network])]))
        store.primary = "wifi"
    }

    private func identity(_ pid: pid_t, started: UInt64 = 7) -> ProcessIdentity {
        ProcessIdentity(pid: pid, startedSeconds: started, startedMicroseconds: 0)
    }

    private func makeKeeper() -> DNSRelayKeeper {
        DNSRelayKeeper(relay: relay, store: store, file: record, identify: { [unowned self] in running[$0] },
                       report: { [unowned self] in outcomes.append($0) })
    }

    /// The helper gone and started again: only the record is left.
    private func restartHelper() {
        relay.stop()
        keeper = makeKeeper()
        outcomes = []
        keeper.resume()
    }

    private func start(_ port: Int = 5353, manualServers: [String] = [], caller: pid_t? = 100) throws {
        try keeper.start(HelperDNSRelayStart(port: port, manualServers: manualServers), caller: caller)
    }

    // MARK: The owner's exit

    func testTheOwnersExitSendsLookupsToTheNetworksServers() throws {
        try start()
        XCTAssertEqual(relay.route, .conduit(port: 5353))
        XCTAssertEqual(keeper.owner, conduit)
        XCTAssertEqual(relay.servers, [], "a living owner's relay is given no server")
        keeper.ownerExited(conduit)
        XCTAssertEqual(relay.route, .network(conduitPort: 5353))
        XCTAssertEqual(relay.servers, [network])
        XCTAssertNil(keeper.owner)
        XCTAssertEqual(outcomes, [.serving(port: 5353), .fallback(reason: .ownerExited, servers: 1, source: .network)])
    }

    func testASecondConduitIsNotAffectedByTheFirstOnesExit() throws {
        try start()
        try start(6363, caller: 200)
        keeper.ownerExited(conduit)
        XCTAssertEqual(relay.route, .conduit(port: 6363))
        XCTAssertEqual(keeper.owner, 200)
    }

    func testTheNextStartReturnsTheRelayToConduit() throws {
        try start()
        keeper.ownerExited(conduit)
        try start(6363, caller: 200)
        XCTAssertEqual(relay.route, .conduit(port: 6363))
        XCTAssertFalse(keeper.wantsTicks)
        keeper.tick()
        keeper.networkChanged()
        XCTAssertEqual(relay.route, .conduit(port: 6363))
    }

    func testAnExitAfterAStopStartsNothing() throws {
        try start()
        keeper.stop()
        keeper.ownerExited(conduit)
        XCTAssertNil(relay.route)
        XCTAssertEqual(record.stored, .none)
    }

    func testAnOwnerThatCannotBeWatchedLeavesTheRelayOnConduit() throws {
        try start()
        keeper.ownerUnwatched("no more kqueues")
        XCTAssertNil(keeper.owner)
        XCTAssertEqual(relay.route, .conduit(port: 5353))
        XCTAssertEqual(outcomes.last, .ownerUnwatched("no more kqueues"))
        XCTAssertTrue(try XCTUnwrap(outcomes.last).isFailure)

        try start(caller: nil)
        XCTAssertEqual(outcomes.last, .ownerUnwatched("the caller's pid is unknown"))
    }

    // MARK: Which servers

    func testManualServersServeOnlyANetworkThatNamesNone() throws {
        try start(manualServers: [manual])
        keeper.ownerExited(conduit)
        XCTAssertEqual(relay.servers, [network])
        store.setTunnel("wifi", .init(dns: ["ServerAddresses": .strings(["127.0.0.1", "::1"])]))
        keeper.networkChanged()
        XCTAssertEqual(relay.servers, [manual], "loopback is never a server")
        XCTAssertEqual(outcomes.last, .fallbackServersChanged(servers: 1, source: .manual))
        store.primary = nil
        keeper.networkChanged()
        XCTAssertEqual(relay.servers, [manual])
    }

    func testANetworkChangeRenewsTheSocketsEvenWithTheSameServers() throws {
        try start()
        keeper.networkChanged()
        XCTAssertEqual(relay.socketRenewals, 0)
        keeper.ownerExited(conduit)
        outcomes = []
        keeper.networkChanged()
        XCTAssertEqual(relay.socketRenewals, 1)
        XCTAssertEqual(outcomes, [], "nothing to report")
    }

    func testAnUnreadableStoreKeepsTheServersAndATickReadsItAgain() throws {
        try start(manualServers: [manual])
        keeper.ownerExited(conduit)
        store.failsVPNRead = true
        keeper.networkChanged()
        keeper.tick()
        XCTAssertEqual(relay.servers, [network])
        XCTAssertEqual(outcomes.filter { $0 == .fallbackServersKept("read failed") }.count, 1, "reported once")
        store.failsVPNRead = false
        store.setTunnel("wifi", .init(dns: ["ServerAddresses": .strings(["192.0.2.54"])]))
        keeper.tick()
        XCTAssertEqual(relay.servers, ["192.0.2.54"])
    }

    func testAStoreThatIsUnreadableFromTheStartLeavesTheManualServers() throws {
        try start(manualServers: [manual])
        store.failsVPNRead = true
        keeper.ownerExited(conduit)
        XCTAssertEqual(relay.servers, [manual])
    }

    // MARK: Listeners

    func testARepeatedStartBindsAndWritesNothing() throws {
        try start(manualServers: [manual])
        try start(manualServers: [manual])
        XCTAssertEqual(relay.binds, 2)
        XCTAssertEqual(record.saves, 1)
        try start(manualServers: [])
        XCTAssertEqual(relay.binds, 2)
        XCTAssertEqual(record.saves, 2, "changed servers are recorded without a new bind")
    }

    func testTheFallbackBindsAgainOnATickWhatItCouldNotBind() throws {
        try start()
        relay.udpBindFails = true
        relay.tcpBindFails = true
        keeper.ownerExited(conduit)
        XCTAssertFalse(relay.isListening(.udp))
        XCTAssertTrue(keeper.wantsTicks)
        let failure = DNSRelayOutcome.listenFailed("udp: bind failed; tcp: bind failed")
        XCTAssertEqual(outcomes.last, failure)
        keeper.tick()
        XCTAssertEqual(outcomes.filter { $0 == failure }.count, 1, "one failure is reported once")
        relay.udpBindFails = false
        relay.tcpBindFails = false
        keeper.tick()
        XCTAssertTrue(relay.isListening(.udp) && relay.isListening(.tcp))
    }

    func testAFirstStartThatFailsKeepsNothing() throws {
        relay.udpBindFails = true
        XCTAssertThrowsError(try start())
        XCTAssertNil(keeper.owner)
        XCTAssertEqual(record.stored, .none, "no service names a relay that never ran")
        relay.udpBindFails = false
        keeper.ownerExited(conduit)
        XCTAssertNil(relay.route)
    }

    func testAStartThatFailsWhileTheRelayIsWantedStillFallsBackAfterIt() throws {
        try start()
        relay.udpBindFails = true
        XCTAssertThrowsError(try start(6363, caller: 200))
        XCTAssertEqual(keeper.owner, 200)
        relay.udpBindFails = false
        keeper.ownerExited(200)
        XCTAssertEqual(relay.route, .network(conduitPort: 6363))
    }

    func testATCPFailureLeavesUDPServingAndIsReported() throws {
        relay.tcpBindFails = true
        try start()
        XCTAssertTrue(relay.isListening(.udp))
        XCTAssertTrue(outcomes.contains(.listenFailed("tcp: bind failed")))
        XCTAssertEqual(try keeper.status().tcpListening, false)
    }

    // MARK: Restarts

    func testAHelperThatStartsAfterItsOwnerDiedFallsBackAtOnce() throws {
        try start(manualServers: [manual])
        running[conduit] = nil
        restartHelper()
        XCTAssertEqual(relay.route, .network(conduitPort: 5353))
        XCTAssertEqual(outcomes, [.fallback(reason: .ownerGoneAtStart, servers: 1, source: .network)])
        store.primary = nil
        keeper.networkChanged()
        XCTAssertEqual(relay.servers, [manual], "the record kept the servers set by hand")
    }

    func testAHelperThatStartsUnderALivingConduitGoesBackToIt() throws {
        try start()
        restartHelper()
        XCTAssertEqual(relay.route, .conduit(port: 5353))
        XCTAssertEqual(keeper.owner, conduit)
        XCTAssertEqual(outcomes, [.resumed(port: 5353)])
        keeper.ownerExited(conduit)
        XCTAssertEqual(relay.route, .network(conduitPort: 5353))
    }

    func testAPidUsedAgainIsNotTheOwner() throws {
        try start()
        running[conduit] = identity(conduit, started: 8)
        restartHelper()
        XCTAssertEqual(relay.route, .network(conduitPort: 5353))
    }

    func testNoRecordStartsNothing() {
        keeper.resume()
        XCTAssertNil(relay.route)
        XCTAssertEqual(outcomes, [])
    }

    func testAnUnusableRecordStartsNothingAndTheNextStopRemovesIt() {
        record.stored = .unusable("writable by group")
        keeper.resume()
        XCTAssertNil(relay.route)
        XCTAssertEqual(outcomes, [.recordUnusable("writable by group")])
        keeper.stop()
        XCTAssertEqual(record.stored, .none)
    }

    func testARecordThatCannotBeSavedIsReportedAndTriedAgain() throws {
        record.failing = true
        try start()
        XCTAssertEqual(relay.route, .conduit(port: 5353), "the relay works without it")
        XCTAssertTrue(outcomes.contains(.recordNotSaved("refused")))
        record.failing = false
        try start()
        XCTAssertEqual(record.saves, 1)
        record.failing = true
        keeper.stop()
        XCTAssertEqual(outcomes.last, .recordNotRemoved("refused"))
    }

    // MARK: Status

    func testTheStatusReportsConduitsPortDuringTheFallback() throws {
        XCTAssertEqual(try keeper.status(), HelperDNSRelayStatus(listening: false, targetPort: nil, target: .notRunning, tcpListening: false))
        try start()
        keeper.ownerExited(conduit)
        relay.target = .refused
        XCTAssertEqual(try keeper.status(), HelperDNSRelayStatus(listening: true, targetPort: 5353, target: .refused, tcpListening: true))
    }

    func testNoLogLineNamesAServer() throws {
        try start(manualServers: [manual])
        keeper.ownerExited(conduit)
        store.primary = nil
        keeper.networkChanged()
        XCTAssertFalse(outcomes.contains { $0.logLine.contains(manual) || $0.logLine.contains(network) })
    }
}

final class DNSRelayRecordFileTests: XCTestCase {
    private var directory: URL!
    private var file: DNSRelayRecordFile!
    private var path: String { directory.appendingPathComponent("made/dns-relay.json").path }
    private let record = DNSRelayRecord(
        HelperDNSRelayStart(port: 5353, manualServers: ["192.0.2.1", "2001:db8::1"]),
        owner: ProcessIdentity(pid: 7, startedSeconds: 1, startedMicroseconds: 2)
    )

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("pm-relay-record-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = DNSRelayRecordFile(path: path, requiredOwner: getuid())
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testARecordSurvivesAndItsRemovalIsFinal() throws {
        XCTAssertEqual(file.load(), .none)
        try file.remove()
        try file.save(record)
        XCTAssertEqual(file.load(), .record(record))
        var changed = record
        changed.owner = nil
        try file.save(changed)
        XCTAssertEqual(file.load(), .record(changed))
        try file.remove()
        XCTAssertEqual(file.load(), .none)
    }

    func testOnlyItsOwnerMayReadIt() throws {
        try file.save(record)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent), ["dns-relay.json"])
    }

    func testAFileLeftByACrashedWriteDoesNotBlockTheNextOne() throws {
        try file.save(record)
        try Data("half".utf8).write(to: directory.appendingPathComponent("made/.dns-relay.json.new"))
        try file.save(record)
        XCTAssertEqual(file.load(), .record(record))
    }

    func testAnUntrustedFileOrDirectoryIsNeverUsed() throws {
        func assertUnusable(_ because: String, line: UInt = #line) {
            guard case .unusable(let why) = file.load() else { return XCTFail("used a file that \(because)", line: line) }
            XCTAssertTrue(why.contains(because), why, line: line)
        }
        try file.save(record)
        chmod(path, 0o660)
        assertUnusable("writable by group")
        chmod(path, 0o600)
        chmod((path as NSString).deletingLastPathComponent, 0o777)
        assertUnusable("writable by group")
        XCTAssertThrowsError(try file.save(record))
        chmod((path as NSString).deletingLastPathComponent, 0o755)
        try file.remove()
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "/etc/hosts")
        assertUnusable("symbolic link")
    }

    func testARecordOutOfShapeIsUnusable() throws {
        try file.save(record)
        for contents in ["", "{", #"{"port":0,"manualServers":[]}"#, #"{"port":53530,"manualServers":["127.0.0.1"]}"#,
                         #"{"port":53530,"manualServers":["192.0.2.1","192.0.2.2","192.0.2.3","192.0.2.4","192.0.2.5"]}"#,
                         String(repeating: " ", count: DNSRelayRecordFile.maximumBytes + 1)] {
            try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
            guard case .unusable = file.load() else { return XCTFail("used \(contents.prefix(60))") }
        }
    }
}

final class OwnerExitWatchTests: XCTestCase {
    private var queue: Int32 = -1

    override func setUp() { queue = kqueue() }
    override func tearDown() { close(queue) }

    private func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        return process
    }

    private func nextExit(within seconds: Int) -> pid_t? {
        var event = kevent()
        var limit = timespec(tv_sec: seconds, tv_nsec: 0)
        return kevent(queue, nil, 0, &event, 1, &limit) == 1 ? pid_t(event.ident) : nil
    }

    func testTwoOwnersAreWatchedAtOnce() throws {
        let watch = OwnerExitWatch(queue: queue)
        let first = try sleeper(), second = try sleeper()
        XCTAssertEqual(watch.watch(first.processIdentifier), .watching)
        XCTAssertEqual(watch.watch(second.processIdentifier), .watching)
        XCTAssertEqual(watch.watch(second.processIdentifier), .watching)
        for owner in [second, first] {
            kill(owner.processIdentifier, SIGKILL)
            XCTAssertEqual(nextExit(within: 10), owner.processIdentifier)
            XCTAssertTrue(watch.took(exitOf: owner.processIdentifier))
            XCTAssertFalse(watch.took(exitOf: owner.processIdentifier), "one exit, one event")
        }
    }

    func testAnOwnerNoLongerKeptReportsNothing() throws {
        let watch = OwnerExitWatch(queue: queue)
        let dropped = try sleeper(), kept = try sleeper()
        _ = watch.watch(dropped.processIdentifier)
        _ = watch.watch(kept.processIdentifier)
        XCTAssertEqual(watch.keep(only: [kept.processIdentifier]), [])
        kill(dropped.processIdentifier, SIGKILL)
        dropped.waitUntilExit()
        kill(kept.processIdentifier, SIGKILL)
        XCTAssertEqual(nextExit(within: 10), kept.processIdentifier)
        XCTAssertFalse(watch.took(exitOf: dropped.processIdentifier))
    }

    func testAnExitedProcessIsGone() throws {
        let process = try sleeper()
        let pid = process.processIdentifier
        XCTAssertEqual(ProcessIdentity.running(pid)?.pid, pid)
        XCTAssertEqual(ProcessIdentity.running(pid), ProcessIdentity.running(pid))
        kill(pid, SIGKILL)
        process.waitUntilExit()
        XCTAssertEqual(OwnerExitWatch(queue: queue).watch(pid), .gone)
        XCTAssertNil(ProcessIdentity.running(pid))
    }
}
