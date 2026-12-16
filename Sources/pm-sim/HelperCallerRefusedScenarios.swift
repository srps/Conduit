// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Darwin
import Foundation
import NIOConcurrencyHelpers
import PlatformMac
import ProxyKernel

/// `pm-sim helper-caller-refused` (#282). The real helper client talks to a stand-in on a temporary Unix socket that answers every
/// request as a helper pinned to a different build does. The status read is `callerNotAccepted`; through `HelperRefusalHold`, the host's
/// wrapper, a burst of privileged work reaches the helper once and then once per recheck interval; system DNS on a fake machine is never
/// pointed at the relay and the failure is the caller refusal the host reports as `helper_refused`. Once the stand-in serves this caller,
/// a status read releases the hold and the next command reaches it. No root, nothing under /Library, no fallback.
enum HelperCallerRefusedScenarios {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    static func run() async throws -> ScenarioResult {
        let started = Date()
        let stand = try StandIn()
        defer { stand.stop() }
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pm-sim-refused-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let fallbackRan = NIOLockedValueBox(false)
        let clock = NIOLockedValueBox(ContinuousClock.now)
        let sink: @Sendable (RuntimeEvent) -> Void = { event in events.withLockedValue { $0.append(event) } }
        let noFallback = AppleScriptPrivilegeClient(runner: { _ in
            fallbackRan.withLockedValue { $0 = true }
            throw Failure(description: "a refusal ran the AppleScript fallback")
        })
        let client = HelperToolPrivilegeClient(
            eventSink: sink, socketPath: stand.path, fallback: noFallback, transactionMilliseconds: 2_000, binaryPath: stand.path
        )
        let hold = HelperRefusalHold(base: client, eventSink: sink, now: { clock.withLockedValue { $0 } })

        // A burst, as a teardown of fifteen resolver files sends it.
        var refusals = 0
        for index in 1...15 {
            do {
                try hold.execute(.removeDNS, values: ["d\(index).example.test"])
            } catch PrivilegeClientError.refused(.unauthorized, _) {
                refusals += 1
            }
        }
        let burstAsks = stand.requests.filter { $0 == .removeDNS }.count
        let status = client.status

        // System DNS on a fake machine, through the same hold: still held, so the helper is not asked.
        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        machine.describe("Wi-Fi") { $0.dnsServers = ["192.0.2.1"] }
        let systemDNS = SystemDNSManager(
            privilegeClient: hold,
            journal: PlatformStateJournal(fileURL: scratch.appendingPathComponent("platform-state.json")),
            commandRunner: { try machine.run($0, $1) },
            resolverLiveness: { _ in .notLive },
            relayRecheckPause: { _ in }
        )
        try systemDNS.saveCurrentDNS(logger: nil)
        var applyRefused = false
        do {
            try systemDNS.apply(forwarderPort: 5354, logger: nil)
        } catch PrivilegeClientError.refused(.unauthorized, let message) {
            applyRefused = message.hasPrefix(HelperCallerRefusal.messagePrefix)
        }
        let asksBeforeRecheck = stand.requests.count

        clock.withLockedValue { $0 = $0.advanced(by: HelperRefusalHold.recheckInterval) }
        _ = try? hold.execute(.startTCPRelay, values: ["8080", "8081"])
        _ = try? hold.execute(.startTCPRelay, values: ["8080", "8081"])
        let asksAfterRecheck = stand.requests.count

        // Reinstalled for this build: a status read releases the hold, and the next command is asked at once.
        stand.serve()
        let served = client.status
        hold.observe(served)
        var landed = true
        do { try hold.execute(.startTCPRelay, values: ["8080", "8081"]) } catch { landed = false }
        let names = events.withLockedValue { $0.map(\.event) }

        return ScenarioResult(
            name: "helper-caller-refused", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("the status read is a helper installed for a different build", {
                    if case .callerNotAccepted(let message) = status { return message.hasPrefix(HelperCallerRefusal.messagePrefix) }
                    return false
                }()),
                .init("all fifteen commands of the burst fail as refused", refusals == 15),
                .init("the burst asks the helper once", burstAsks == 1),
                .init("system DNS is not pointed at the relay, and the failure is the caller refusal",
                      applyRefused && machine.service("Wi-Fi").dnsServers == ["192.0.2.1"]),
                .init("nothing is asked while the refusal is held", asksBeforeRecheck == 2),
                .init("past the interval one command rechecks, and the next is held again", asksAfterRecheck == asksBeforeRecheck + 1),
                .init("one held episode: refused answers are each reported, the hold once",
                      names.filter { $0 == "auth.privilege_helper_refusal_held" }.count == 1
                          && names.filter { $0 == "auth.privilege_helper_refused" }.count == 2),
                .init("a serving status read releases the hold and the next command lands",
                      served == .installed && landed && !hold.isHolding
                          && names.last == "auth.privilege_helper_refusal_released"),
                .init("no refusal ran the AppleScript fallback", !fallbackRan.withLockedValue { $0 }),
            ],
            notes: ["requests=\(stand.requests.map(\.rawValue))"]
        )
    }

    /// Answers each request line: a caller-pin refusal until `serve()`, then as a current helper with every feature.
    private final class StandIn: @unchecked Sendable {
        let path: String
        private let serverFD: Int32
        private let lock = NSLock()
        private var seen: [HelperCommand] = []
        private var serving = false
        private let done = DispatchSemaphore(value: 0)

        var requests: [HelperCommand] { lock.withLock { seen } }
        func serve() { lock.withLock { serving = true } }

        init() throws {
            // sun_path is 104 bytes; /tmp keeps it short.
            path = "/tmp/pm-sim-refused-\(getpid()).sock"
            unlink(path)
            serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
            guard serverFD >= 0 else { throw Failure(description: "socket: \(String(cString: strerror(errno)))") }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            path.withCString { source in
                withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                    _ = strlcpy(buffer.baseAddress!.assumingMemoryBound(to: CChar.self), source, capacity)
                }
            }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, listen(serverFD, 4) == 0 else {
                let reason = String(cString: strerror(errno))
                close(serverFD)
                throw Failure(description: "bind/listen \(path): \(reason)")
            }
            Thread { [self] in
                accepting()
                done.signal()
            }.start()
        }

        private func accepting() {
            while true {
                let peer = accept(serverFD, nil, nil)
                guard peer >= 0 else { return }
                answer(peer)
                close(peer)
            }
        }

        private func answer(_ peer: Int32) {
            var line = Data()
            var byte: UInt8 = 0
            while line.count < 65_536, Darwin.read(peer, &byte, 1) == 1, byte != UInt8(ascii: "\n") { line.append(byte) }
            guard let request = try? JSONDecoder().decode(HelperRequest.self, from: line) else { return }
            let response: HelperResponse = lock.withLock {
                seen.append(request.command)
                guard serving else {
                    return .refused(.unauthorized, HelperCallerRefusal.notPinned(identifier: "io.github.srps.Conduit").message)
                }
                var ok = HelperResponse.ok()
                if request.command == .ping { ok.features = HelperFeature.allCases }
                return ok
            }
            guard var frame = try? JSONEncoder().encode(response) else { return }
            frame.append(UInt8(ascii: "\n"))
            frame.withUnsafeBytes { _ = Darwin.write(peer, $0.baseAddress, $0.count) }
        }

        func stop() {
            shutdown(serverFD, SHUT_RDWR)
            close(serverFD)
            _ = done.wait(timeout: .now() + 5)
            unlink(path)
        }
    }
}
