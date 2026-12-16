// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import XCTest
@testable import ConduitShared
@testable import PlatformMac
@testable import ProxyKernel

/// A helper that refuses this caller is asked once per burst, not once per command (#282).
final class HelperRefusalHoldTests: XCTestCase {
    private let pinMessage = HelperCallerRefusal.notPinned(identifier: "io.github.srps.Conduit").message
    private let base = RecordingPrivilegeClient()
    private let clock = NIOLockedValueBox(ContinuousClock.now)
    private let events = NIOLockedValueBox<[RuntimeEvent]>([])

    private func makeHold() -> HelperRefusalHold {
        let clock = self.clock, events = self.events
        return HelperRefusalHold(base: base, eventSink: { event in events.withLockedValue { $0.append(event) } },
                                 now: { clock.withLockedValue { $0 } })
    }

    private func advance(_ duration: Duration) { clock.withLockedValue { $0 = $0.advanced(by: duration) } }
    private var eventNames: [String] { events.withLockedValue { $0.map(\.event) } }

    private func assertRefused(_ body: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            guard case .refused(.unauthorized, let message)? = error as? PrivilegeClientError else {
                return XCTFail("expected the caller refusal, got \(error)", file: file, line: line)
            }
            XCTAssertEqual(message, self.pinMessage, file: file, line: line)
        }
    }

    func testABurstAsksARefusingHelperOnceAndRechecksAfterTheInterval() {
        base.refusingCaller = pinMessage
        let hold = makeHold()
        for domain in (1...15).map({ "d\($0).example.test" }) {
            assertRefused { try hold.execute(.removeDNS, values: [domain]) }
        }
        assertRefused { _ = try hold.dnsRelayStatus() }
        assertRefused { _ = try hold.vpnDNSOverride(.status) }
        XCTAssertEqual(base.commands.count, 1, "only the first remove-dns reached the helper")
        XCTAssertTrue(hold.isHolding)
        XCTAssertEqual(eventNames, ["auth.privilege_helper_refusal_held"])
        XCTAssertEqual(events.withLockedValue { $0.first?.detail }, "command=remove-dns recheck_seconds=60")

        advance(HelperRefusalHold.recheckInterval - .seconds(1))
        assertRefused { try hold.execute(.startTCPRelay, values: ["8080", "8081"]) }
        XCTAssertEqual(base.commands.count, 1)

        advance(.seconds(1))
        assertRefused { try hold.execute(.startTCPRelay, values: ["8080", "8081"]) }
        assertRefused { try hold.execute(.startTCPRelay, values: ["8080", "8081"]) }
        XCTAssertEqual(base.commands.count, 2, "one recheck per interval")
        XCTAssertEqual(eventNames, ["auth.privilege_helper_refusal_held"], "a recheck that is refused again is the same episode")
    }

    func testAServingStatusReadReleasesTheHold() throws {
        base.refusingCaller = pinMessage
        let hold = makeHold()
        assertRefused { try hold.execute(.applyDNS, values: ["corp.example.test", "192.0.2.1"]) }

        base.refusingCaller = nil
        hold.observe(.installed)
        XCTAssertFalse(hold.isHolding)
        try hold.execute(.applyDNS, values: ["corp.example.test", "192.0.2.1"])
        XCTAssertEqual(base.commands.count, 2, "a reinstalled helper is asked at once")
        XCTAssertEqual(eventNames, ["auth.privilege_helper_refusal_held", "auth.privilege_helper_refusal_released"])
        XCTAssertEqual(events.withLockedValue { $0.last?.detail }, "trigger=status")
    }

    func testARecheckThatLandsReleasesTheHoldAndAStatusReadNeverStartsOne() throws {
        base.refusingCaller = pinMessage
        let hold = makeHold()
        hold.observe(.callerNotAccepted(message: pinMessage))
        XCTAssertFalse(hold.isHolding, "only a refused command starts a hold")
        assertRefused { try hold.execute(.setDNSServers, values: ["Wi-Fi", "127.0.0.1"]) }
        XCTAssertTrue(hold.isHolding)

        base.refusingCaller = nil
        advance(HelperRefusalHold.recheckInterval)
        try hold.execute(.setDNSServers, values: ["Wi-Fi", "127.0.0.1"])
        XCTAssertFalse(hold.isHolding)
        XCTAssertEqual(events.withLockedValue { $0.map(\.detail) }, ["command=set-dns-servers recheck_seconds=60", "trigger=answer"])
    }

    /// Refusing this user, not this build, ends with a console switch, not a reinstall.
    func testARefusalOfThisUserIsNeverHeld() {
        base.refusingCaller = "peer is not the console user"
        let hold = makeHold()
        for _ in 0..<3 {
            XCTAssertThrowsError(try hold.execute(.setDNSServers, values: ["Wi-Fi", "127.0.0.1"]))
        }
        hold.observe(.unauthorized)
        XCTAssertEqual(base.commands.count, 3)
        XCTAssertFalse(hold.isHolding)
    }

    func testANotInstalledReadingReleasesTheHold() {
        base.refusingCaller = pinMessage
        let hold = makeHold()
        assertRefused { try hold.execute(.removeDNS, values: ["corp.example.test"]) }
        hold.observe(.notInstalled)
        XCTAssertFalse(hold.isHolding, "with no helper the fallback must be reachable")
    }

    func testAMissingConsoleUserIsNeverHeld() {
        base.atLoginwindow = true
        let hold = makeHold()
        for _ in 0..<3 {
            XCTAssertThrowsError(try hold.execute(.setDNSServers, values: ["Wi-Fi", "127.0.0.1"]))
        }
        hold.observe(.waitingForConsoleUser)
        XCTAssertEqual(base.commands.count, 3, "every call asks: nobody at the console is a moment, not a verdict")
        XCTAssertFalse(hold.isHolding)
        XCTAssertTrue(eventNames.isEmpty)
    }
}
