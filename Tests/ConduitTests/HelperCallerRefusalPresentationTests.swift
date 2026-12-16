// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import Conduit
@testable import ConduitShared
@testable import PlatformMac

/// A build the caller pin refuses (#46) is not fixed by reinstalling the
/// helper from the app — that path never touches the pin — so Settings must
/// say what does fix it, in the helper's words, and offer no such button.
final class HelperCallerRefusalPresentationTests: XCTestCase {
    private let pinMessage = HelperCallerRefusal.notPinned(identifier: "io.github.srps.Conduit").message

    func testAPinRefusalIsNotTheConsoleUserRefusal() {
        XCTAssertEqual(
            HelperToolPrivilegeClient.status(forPing: .refused(.unauthorized, pinMessage)),
            .callerNotAccepted(message: pinMessage)
        )
        XCTAssertEqual(
            HelperToolPrivilegeClient.status(forPing: .refused(.unauthorized, "peer is not the console user")),
            .unauthorized
        )
        XCTAssertEqual(HelperToolPrivilegeClient.status(forPing: .refused(.noConsoleUser, "no console user yet")), .waitingForConsoleUser)
        var current = HelperResponse.ok()
        current.features = HelperFeature.allCases
        XCTAssertEqual(HelperToolPrivilegeClient.status(forPing: current), .installed)
    }

    func testAHelperWithoutTheRelayWitnessIsOfferedAnUpdate() {
        XCTAssertEqual(HelperToolPrivilegeClient.status(forPing: .ok()), .updateAvailable)
        let status = HelperToolPrivilegeClient.Status.updateAvailable
        XCTAssertTrue(status.serves)
        XCTAssertEqual(HelperStatusPresentation.primaryActionTitle(for: status), "Update Helper")
        XCTAssertEqual(HelperStatusPresentation.label(for: status), "Installed, update available")
        XCTAssertNotNil(HelperStatusPresentation.remediation(for: status))
        XCTAssertFalse(HelperStatusPresentation.suggestsInstall(for: status))
        XCTAssertEqual(HelperStatusPresentation.privilegeHint(for: status), "(via helper)")
    }

    /// Reinstalling from the app re-derives the pin from this build (#121),
    /// so it is the remedy, and the note says what it will do.
    func testSettingsOffersAReinstallThatRepinsForAPinRefusal() {
        let status = HelperToolPrivilegeClient.Status.callerNotAccepted(message: pinMessage)
        XCTAssertEqual(HelperStatusPresentation.primaryActionTitle(for: status), "Reinstall Helper")
        let remedy = HelperStatusPresentation.remediation(for: status) ?? ""
        XCTAssertTrue(remedy.contains("Reinstalling pins it to this build"), remedy)
        XCTAssertTrue(remedy.contains(pinMessage), "the helper's own explanation must reach the user: \(remedy)")
        XCTAssertEqual(HelperStatusPresentation.label(for: status), "Installed for a different build")
        XCTAssertEqual(HelperStatusPresentation.privilegeHint(for: status), "(helper refuses this build)")
        XCTAssertTrue(HelperStatusPresentation.hintBanner(for: status).contains("installed for a different build"))
        let unspoken = HelperStatusPresentation.remediation(for: .callerNotAccepted(message: "")) ?? ""
        XCTAssertFalse(unspoken.contains("The helper said"), "no empty quote when the wire carried no message: \(unspoken)")
    }

    /// A ping that ran out of time proves nothing is broken (#197): no
    /// repair button, no install banner, and a note that the app reads the
    /// helper again.
    func testABusyHelperIsNotOfferedARepair() {
        XCTAssertNil(HelperStatusPresentation.primaryActionTitle(for: .busy))
        XCTAssertEqual(HelperStatusPresentation.label(for: .busy), "Installed, busy; checking again")
        XCTAssertEqual(HelperStatusPresentation.remediation(for: .busy), HelperStatusPresentation.busyNote)
        XCTAssertFalse(HelperStatusPresentation.suggestsInstall(for: .busy))
        XCTAssertTrue(HelperStatusPresentation.suggestsInstall(for: .notInstalled))
        // Not "(via helper)": a busy reading has not shown the helper works.
        XCTAssertEqual(HelperStatusPresentation.privilegeHint(for: .busy), "(requires admin)")
    }

    /// A busy reading keeps the verdict already held; it stands on its own
    /// only where there is none.
    func testABusyReadingKeepsTheLastVerdict() {
        typealias Status = HelperToolPrivilegeClient.Status
        let pinned = Status.callerNotAccepted(message: pinMessage)
        for held: Status in [.installed, .outdated, .notResponding, .waitingForConsoleUser, .unauthorized, pinned] {
            XCTAssertEqual(held.updated(by: .busy), held, "\(held)")
        }
        XCTAssertEqual(Status.notInstalled.updated(by: .busy), .busy)
        XCTAssertEqual(Status.busy.updated(by: .busy), .busy)
        for reading: Status in [.installed, .notResponding, .notInstalled, pinned] {
            XCTAssertEqual(Status.installed.updated(by: reading), reading, "a conclusive reading replaces the verdict")
        }
    }

    func testOtherStatusesKeepTheirButtonAndNeedNoRemedy() {
        for status: HelperToolPrivilegeClient.Status in [.installed, .outdated, .notInstalled, .notResponding, .waitingForConsoleUser, .unauthorized] {
            XCTAssertNotNil(HelperStatusPresentation.primaryActionTitle(for: status), "\(status)")
            XCTAssertNil(HelperStatusPresentation.remediation(for: status), "\(status)")
        }
    }
}
