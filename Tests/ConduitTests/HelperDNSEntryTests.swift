// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import XCTest
@testable import ConduitShared
@testable import HelperSupport
@testable import PlatformMac
@testable import ProxyKernel

final class HelperDNSEntryTests: XCTestCase {
    private let service = "com.cisco.anyconnect"
    private let servers = ["192.0.2.53", "198.51.100.53"]
    private var tunnel: DNSEntryTunnel { DNSEntryTunnel(service: service, servers: servers)! }

    private func reply(published: Bool, reason: String? = nil) -> HelperResponse {
        var reply = HelperResponse.ok()
        reply.dnsEntry = HelperDNSEntryStatus(published: published, reason: reason)
        return reply
    }

    // MARK: - The wire

    func testTheRequestRoundTripsWithAndWithoutATunnel() throws {
        for request in [HelperDNSEntryRequest(port: 5053), HelperDNSEntryRequest(port: 5053, tunnel: tunnel)] {
            let request = try XCTUnwrap(request)
            XCTAssertEqual(HelperDNSEntryRequest(values: request.values), request)
        }
        XCTAssertEqual(HelperDNSEntryRequest(port: 5053, tunnel: tunnel)?.values, ["5053", service] + servers)
    }

    func testARequestTheHelperMustNotServeIsNotOne() {
        XCTAssertNil(HelperDNSEntryRequest(port: 0))
        XCTAssertNil(HelperDNSEntryRequest(port: 65_536))
        XCTAssertNil(HelperDNSEntryRequest(port: HelperConstants.dnsRelayPort), "the relay would ask itself")
        let refused: [[String]] = [
            [], ["x"], ["5053", service], ["5053", service, "127.0.0.1"], ["5053", service, "::"], ["5053", "a/b"] + servers,
            ["5053", HelperConstants.dnsEntryServiceID] + servers, ["5053", service] + Array(repeating: "192.0.2.1", count: 17),
        ]
        for values in refused { XCTAssertNil(HelperDNSEntryRequest(values: values), "\(values)") }
    }

    func testTheReplyRoundTripsAndAnOlderReplyHasNone() throws {
        let withheld = reply(published: false, reason: "target_silent")
        XCTAssertEqual(try JSONDecoder().decode(HelperResponse.self, from: try JSONEncoder().encode(withheld)), withheld)

        let older = Data(#"{"protocolVersion":5,"success":true,"features":["dns-relay-status","vpn-dns-override-key"]}"#.utf8)
        let decoded = try JSONDecoder().decode(HelperResponse.self, from: older)
        XCTAssertTrue(decoded.success)
        XCTAssertNil(decoded.dnsEntry)
        XCTAssertEqual(decoded.features, [.dnsRelayStatus], "the feature of decision 0049 is not this one")
    }

    func testTheCommandFeatureAndKeyKeepTheirWireNames() {
        XCTAssertEqual(HelperCommand.serveDNS.rawValue, "serve-dns")
        XCTAssertEqual(HelperFeature.dnsEntry.rawValue, "dns-entry")
        XCTAssertEqual(HelperConstants.dnsEntryServiceID, "io.github.srps.Conduit.dns-relay")
        XCTAssertNil(UUID(uuidString: HelperConstants.dnsEntryServiceID), "configd's own services are UUIDs")
        XCTAssertEqual(HelperConstants.dnsRelayPort, 53)
        XCTAssertEqual(HelperProtocolVersion.current, 5)
    }

    func testTheEntryCanBeEndedAtTheLoginwindowButNotAskedFor() {
        XCTAssertNil(HelperAdmission.refusal(peerUID: 501, consoleUID: 0, lastConsoleUID: 501, command: .stopDNSRelay))
        XCTAssertEqual(HelperAdmission.refusal(peerUID: 501, consoleUID: 0, lastConsoleUID: 501, command: .serveDNS, values: ["5053"]), .noConsoleUser)
        XCTAssertNil(HelperAdmission.refusal(peerUID: 501, consoleUID: 501, lastConsoleUID: 501, command: .serveDNS, values: ["5053"]))
        XCTAssertEqual(HelperAdmission.refusal(peerUID: 502, consoleUID: 501, lastConsoleUID: 501, command: .serveDNS, values: ["5053"]), .unauthorized)
    }

    // MARK: - The client

    func testTheClientSendsTheRequestAndReadsWhatHolds() throws {
        let helper = try FakeHelper(replies: [
            reply(published: true), reply(published: false, reason: "vpn_changed"), reply(published: false, reason: "a_reason_from_later"),
        ])
        defer { helper.stop() }
        let client = clientProbe(helper.path).client

        XCTAssertEqual(try client.serveDNS(port: 5053, tunnel: nil), .published)
        XCTAssertEqual(try client.serveDNS(port: 5053, tunnel: tunnel), .withheld(.vpnChanged))
        XCTAssertEqual(try client.serveDNS(port: 5053, tunnel: nil), .withheld(nil))
        XCTAssertEqual(helper.commandsSeen, [.serveDNS, .serveDNS, .serveDNS])
        XCTAssertEqual(helper.valuesSeen, [["5053"], ["5053", service] + servers, ["5053"]])
    }

    func testAHelperWithoutTheFeatureIsOutdatedWithoutAPrompt() throws {
        var older = HelperResponse.ok()
        older.features = [.dnsRelayStatus]
        let helper = try FakeHelper(replies: [.error("Invalid request"), older])
        defer { helper.stop() }
        let probe = clientProbe(helper.path)
        XCTAssertEqual(try probe.client.serveDNS(port: 5053, tunnel: nil), .helperOutdated)
        XCTAssertEqual(helper.commandsSeen.last, .ping)
        XCTAssertFalse(probe.fallbackRan.withLockedValue { $0 })
    }

    func testAHelperOnAnotherProtocolIsOutdated() throws {
        var older = HelperResponse.error("Invalid request")
        older.protocolVersion = 4
        let helper = try FakeHelper(replies: [older])
        defer { helper.stop() }
        XCTAssertEqual(try clientProbe(helper.path).client.serveDNS(port: 5053, tunnel: nil), .helperOutdated)
    }

    func testNoInstalledHelperIsMissingWithoutAsking() throws {
        let helper = try FakeHelper(replies: [])
        defer { helper.stop() }
        let probe = clientProbe(helper.path, binaryPath: "/tmp/pm-no-helper-binary-\(UUID().uuidString.prefix(8))")
        XCTAssertEqual(try probe.client.serveDNS(port: 5053, tunnel: nil), .helperMissing)
        XCTAssertEqual(helper.requestsSeen, 0)
    }

    func testAFailureFromAHelperWithTheFeatureThrows() throws {
        var current = HelperResponse.ok()
        current.features = HelperFeature.allCases
        let helper = try FakeHelper(replies: [.error("DNS relay: bind failed"), current])
        defer { helper.stop() }
        XCTAssertThrowsError(try clientProbe(helper.path).client.serveDNS(port: 5053, tunnel: nil)) { error in
            guard case .executionFailed? = error as? PrivilegeClientError else { return XCTFail("got \(error)") }
        }
    }

    func testAReplyWithoutTheEntrysStateIsAnErrorNotASuccess() throws {
        let helper = try FakeHelper(replies: [.ok()])
        defer { helper.stop() }
        XCTAssertThrowsError(try clientProbe(helper.path).client.serveDNS(port: 5053, tunnel: nil))
    }

    func testARefusalAndAnUnreachableHelperThrowWithoutAPrompt() throws {
        let helper = try FakeHelper(replies: [.refused(.noConsoleUser, "no console user yet")])
        defer { helper.stop() }
        XCTAssertThrowsError(try clientProbe(helper.path).client.serveDNS(port: 5053, tunnel: nil)) { error in
            guard case .refused(.noConsoleUser, _)? = error as? PrivilegeClientError else { return XCTFail("got \(error)") }
        }
        let missing = clientProbe("/tmp/pm-no-helper-\(UUID().uuidString.prefix(8)).sock")
        XCTAssertThrowsError(try missing.client.serveDNS(port: 5053, tunnel: nil)) { error in
            XCTAssertEqual((error as? PrivilegeClientError)?.isHelperUnreachable, true)
        }
        XCTAssertFalse(missing.fallbackRan.withLockedValue { $0 })
    }

    func testAPortTheHelperWouldRefuseIsNeverSent() throws {
        let helper = try FakeHelper(replies: [.ok()])
        defer { helper.stop() }
        XCTAssertThrowsError(try clientProbe(helper.path).client.serveDNS(port: HelperConstants.dnsRelayPort, tunnel: nil))
        XCTAssertEqual(helper.requestsSeen, 0)
    }

    func testAPingWithoutTheFeatureReadsAsUpdateAvailable() throws {
        let older = try JSONDecoder().decode(
            HelperResponse.self, from: Data(#"{"protocolVersion":5,"success":true,"features":["dns-relay-status","vpn-dns-override-key"]}"#.utf8)
        )
        XCTAssertEqual(HelperToolPrivilegeClient.status(forPing: older), .updateAvailable)
        var current = HelperResponse.ok()
        current.features = HelperFeature.allCases
        XCTAssertEqual(HelperToolPrivilegeClient.status(forPing: current), .installed)
    }

    func testTheAuditingClientPassesTheRequestThroughAndAppleScriptHasNoHelper() throws {
        let base = RecordingPrivilegeClient()
        base.dnsEntryReply = .withheld(.targetSilent)
        let audited = AuditingPrivilegeClient(base: base, eventSink: { _ in })
        XCTAssertEqual(try audited.serveDNS(port: 5053, tunnel: tunnel), .withheld(.targetSilent))
        XCTAssertEqual(base.dnsEntryRequests, [.init(port: 5053, tunnel: tunnel)])
        let script = AppleScriptPrivilegeClient(runner: { _ in CommandResult(exitCode: 0, standardOutput: "", standardError: "") })
        XCTAssertEqual(try script.serveDNS(port: 5053, tunnel: nil), .helperMissing)
    }

    // MARK: - The fake machine's helper

    private func machine(vpn: Bool = false) -> FakeMachine {
        let machine = FakeMachine(resolverDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("pm-dns-entry-\(UUID().uuidString.prefix(8))"))
        if vpn { machine.dnsEntryStore.connectFullTunnel(service, servers: servers) }
        return machine
    }

    func testOneAskStartsTheRelayAndPublishesTheEntry() throws {
        let machine = machine()
        XCTAssertEqual(try machine.serveDNS(port: 5053, tunnel: nil), .published)
        XCTAssertEqual(machine.dnsEntryStore.ownKey, DNSEntryPublisher.ownKey)
        XCTAssertEqual(machine.dnsRelay.target, 5053)
        XCTAssertEqual(machine.fakeRelay?.servers, [])
    }

    func testUnderAFullTunnelTheEntryNeedsTheTunnelToBeNamed() throws {
        let machine = machine(vpn: true)
        XCTAssertEqual(try machine.serveDNS(port: 5053, tunnel: nil), .withheld(.vpnChanged))
        XCTAssertNil(machine.dnsEntryStore.ownKey)
        XCTAssertEqual(try machine.serveDNS(port: 5053, tunnel: tunnel), .published)
        XCTAssertEqual(machine.dnsEntryStore.serverAddresses(service), servers, "the VPN's key is never written")
        XCTAssertEqual(machine.fakeRelay?.servers, servers)
    }

    func testAStopEndsTheEntryBeforeTheRelay() throws {
        let machine = machine()
        _ = try machine.serveDNS(port: 5053, tunnel: nil)
        try machine.execute(.stopDNSRelay, values: [])
        XCTAssertNil(machine.dnsEntryStore.ownKey)
        XCTAssertNil(machine.dnsEntryIntent)
        XCTAssertFalse(machine.dnsRelayRunning)
        XCTAssertEqual(machine.dnsEntryOutcomes.last, .withdrawn(service: "none", reason: .relayStopped))
    }

    func testTheRelayStaysWhileTheEntryCannotBeRemoved() throws {
        let machine = machine(vpn: true)
        _ = try machine.serveDNS(port: 5053, tunnel: tunnel)
        machine.dnsEntryStore.failsRemove = true
        machine.dnsEntryStore.closeLeavesKey = true
        XCTAssertThrowsError(try machine.execute(.stopDNSRelay, values: []), "no success while the entry is still there")
        XCTAssertNotNil(machine.dnsEntryStore.ownKey)
        XCTAssertTrue(machine.dnsRelayRunning, "the entry still names the relay, so the relay answers")
        XCTAssertEqual(machine.dnsRelay.mode, .vpn)
        machine.dnsEntryStore.failsRemove = false
        machine.tickHelper()
        XCTAssertNil(machine.dnsEntryStore.ownKey)
        XCTAssertFalse(machine.dnsRelayRunning, "stopped once the entry is gone")
        XCTAssertNoThrow(try machine.execute(.stopDNSRelay, values: []))
    }

    func testAnAskSupersedesADeferredStop() throws {
        let machine = machine()
        _ = try machine.serveDNS(port: 5053, tunnel: nil)
        machine.dnsEntryStore.failsRemove = true
        machine.dnsEntryStore.closeLeavesKey = true
        XCTAssertThrowsError(try machine.execute(.stopDNSRelay, values: []))
        _ = try machine.serveDNS(port: 5054, tunnel: nil)
        machine.dnsEntryStore.failsRemove = false
        machine.tickHelper()
        XCTAssertEqual(machine.dnsRelay.target, 5054)
        XCTAssertNotNil(machine.dnsEntryStore.ownKey)
    }

    func testTheOwnersExitLeavesNothingBehind() throws {
        for vpn in [false, true] {
            let machine = machine(vpn: vpn)
            _ = try machine.serveDNS(port: 5053, tunnel: vpn ? tunnel : nil)
            machine.ownerExited()
            XCTAssertNil(machine.dnsEntryStore.ownKey)
            XCTAssertNil(machine.dnsEntryIntent)
            XCTAssertFalse(machine.dnsRelayRunning, "who still asks 127.0.0.1 is refused at once")
        }
    }

    func testAnotherProcesssExitChangesNothing() throws {
        let machine = machine()
        _ = try machine.serveDNS(port: 5053, tunnel: nil)
        machine.ownerExited(9_999)
        XCTAssertNotNil(machine.dnsEntryStore.ownKey)
        XCTAssertTrue(machine.dnsRelayRunning)
    }

    func testTheHelpersDeathTakesTheEntryAndAnAskOfTheNextOneBringsItBack() throws {
        let machine = machine()
        _ = try machine.serveDNS(port: 5053, tunnel: nil)
        machine.killHelper()
        XCTAssertNil(machine.dnsEntryStore.ownKey, "configd removes the dead session's key")
        XCTAssertFalse(machine.dnsRelayRunning)
        XCTAssertThrowsError(try machine.serveDNS(port: 5053, tunnel: nil))
        machine.startHelper()
        XCTAssertNil(machine.dnsEntryStore.ownKey, "a fresh helper asks for nothing by itself")
        XCTAssertEqual(try machine.serveDNS(port: 5053, tunnel: nil), .published)
    }

    func testTheEntryWaitsForTheRelaysTCPHalf() throws {
        let machine = machine()
        machine.dnsTCPRelayBindFails = true
        XCTAssertThrowsError(try machine.serveDNS(port: 5053, tunnel: nil))
        XCTAssertNil(machine.dnsEntryStore.ownKey)
        machine.dnsTCPRelayBindFails = false
        machine.tickHelper()
        machine.tickHelper()
        XCTAssertNotNil(machine.dnsEntryStore.ownKey, "the helper brings both back by itself")
        machine.fakeRelay?.killTCP()
        machine.syncDNSEntry()
        XCTAssertNil(machine.dnsEntryStore.ownKey)
    }

    func testTheFakeMachineAnswersScutilFromTheEntry() throws {
        let machine = machine(vpn: true)
        let order = ScutilResolverOrder(run: { try machine.run($0, $1) })
        XCTAssertEqual(order.firstResolver(), .success(FirstResolver(nameserver: servers[0], port: nil)))
        _ = try machine.serveDNS(port: 5053, tunnel: tunnel)
        XCTAssertEqual(order.firstResolver(), .success(FirstResolver(nameserver: "127.0.0.1", port: nil)))
        machine.resolverOrderIgnoresOwnKey = true
        XCTAssertEqual(order.firstResolver(), .success(FirstResolver(nameserver: servers[0], port: nil)))
    }

    func testTheFakeMachineAnswersAsAnOlderHelper() throws {
        let machine = machine()
        machine.privilege.dnsEntryReply = .helperOutdated
        XCTAssertEqual(try machine.serveDNS(port: 5053, tunnel: nil), .helperOutdated)
        XCTAssertNil(machine.dnsEntryIntent)
    }

    func testTheRelayStatusCarriesTCPAndAnOlderReplyHasNone() throws {
        var reply = HelperResponse.ok()
        reply.dnsRelay = HelperDNSRelayStatus(listening: true, targetPort: 5053, target: .answered, tcpListening: false)
        let decoded = try JSONDecoder().decode(HelperResponse.self, from: try JSONEncoder().encode(reply))
        XCTAssertEqual(decoded.dnsRelay?.tcpListening, false)

        let older = Data(#"{"protocolVersion":5,"success":true,"dnsRelay":{"listening":true,"targetPort":5053,"target":"answered"}}"#.utf8)
        let olderStatus = try JSONDecoder().decode(HelperResponse.self, from: older).dnsRelay
        XCTAssertEqual(olderStatus, HelperDNSRelayStatus(listening: true, targetPort: 5053, target: .answered))
        XCTAssertNil(olderStatus?.tcpListening)
    }

    private struct ClientProbe {
        var client: HelperToolPrivilegeClient
        var fallbackRan: NIOLockedValueBox<Bool>
    }

    private func clientProbe(_ socketPath: String, binaryPath: String = #filePath) -> ClientProbe {
        let fallbackRan = NIOLockedValueBox(false)
        let client = HelperToolPrivilegeClient(
            eventSink: { _ in },
            socketPath: socketPath,
            fallback: AppleScriptPrivilegeClient(runner: { _ in
                fallbackRan.withLockedValue { $0 = true }
                return CommandResult(exitCode: 0, standardOutput: "", standardError: "")
            }),
            transactionMilliseconds: 2_000,
            binaryPath: binaryPath
        )
        return ClientProbe(client: client, fallbackRan: fallbackRan)
    }
}
