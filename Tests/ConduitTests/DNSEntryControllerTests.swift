// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

private let service = "com.cisco.anyconnect"
private let tunnelServers = ["192.0.2.53", "198.51.100.53"]
private let tunnel = DNSEntryTunnel(service: service, servers: tunnelServers)!
private let ours = FirstResolver(nameserver: "127.0.0.1", port: nil)

private func fullTunnel(_ id: String = service, servers: [String] = tunnelServers, interface: String = "utun6") -> PushedResolver {
    PushedResolver(
        serviceID: id, searchOrder: 1, interface: interface, domains: ["corp.example"], servers: servers, overridesPrimary: true
    )
}

final class DNSEntryPolicyTests: XCTestCase {
    private func ask(
        _ resolvers: [PushedResolver] = [], inUse: Set<String> = Set(tunnelServers), serving: DNSServing = .entry, port: Int? = 5053,
        entriesWanted: Bool = true
    ) -> DNSEntryAsk? {
        DNSEntryPolicy.ask(DNSEntryInputs(
            serving: serving, forwarderPort: port, entriesWanted: entriesWanted, reading: PushedResolverReading(resolvers: resolvers), serversInUse: inUse
        ))
    }

    func testTheEntryIsAskedForWithAndWithoutAVPN() {
        XCTAssertEqual(ask(), .entry(port: 5053, tunnel: nil))
        XCTAssertEqual(ask(entriesWanted: false), .entry(port: 5053, tunnel: nil))
        XCTAssertEqual(ask([fullTunnel()]), .entry(port: 5053, tunnel: tunnel))
    }

    func testASplitTunnelIsNotNamed() {
        let split = PushedResolver(serviceID: "split", interface: "utun3", domains: ["corp.example"], servers: ["192.0.2.10"])
        XCTAssertEqual(ask([split], inUse: ["192.0.2.10"]), .entry(port: 5053, tunnel: nil))
    }

    /// Naming a tunnel lets the entry come before that tunnel's DNS, so it waits until the forwarder can answer the tunnel's names.
    func testATunnelIsNamedOnlyWhileEveryServerOfItIsInUse() {
        XCTAssertEqual(ask([fullTunnel()], inUse: [tunnelServers[0]]), .entry(port: 5053, tunnel: nil))
        XCTAssertEqual(ask([fullTunnel()], entriesWanted: false), .entry(port: 5053, tunnel: nil))
        let two = [fullTunnel(), fullTunnel("other", servers: ["203.0.113.53"], interface: "utun7")]
        XCTAssertEqual(ask(two, inUse: Set(tunnelServers + ["203.0.113.53"])), .entry(port: 5053, tunnel: nil))
    }

    func testNothingIsAskedWithoutAForwarderOrAStart() {
        XCTAssertNil(ask(port: nil))
        XCTAssertNil(ask(serving: .off))
        XCTAssertEqual(ask([fullTunnel()], serving: .relay), .relay(port: 5053))
    }
}

final class DNSEntryControllerTests: XCTestCase {
    @RuntimeActor private final class Recorded {
        var lines: [String] = []
        var changes = 0
    }

    @RuntimeActor private let recorded = Recorded()
    @RuntimeActor private var events: [String] { recorded.lines }
    private let order = FakeResolverOrder(first: ours)
    private let client = RecordingPrivilegeClient()

    @RuntimeActor private func controller(_ client: (any PrivilegeClient)? = nil) -> DNSEntryController {
        let recorded = self.recorded
        return DNSEntryController(
            client: client ?? self.client, work: PlatformWork(label: "test.dns-entry"), resolverOrder: order,
            emit: { event, _ in recorded.lines.append("\(event.event) \(event.detail ?? "")") },
            onChange: { recorded.changes += 1 }
        )
    }

    private let plain = DNSEntryAsk.entry(port: 5053, tunnel: nil)
    private let underVPN = DNSEntryAsk.entry(port: 5053, tunnel: tunnel)

    @RuntimeActor func testAPublishedEntryIsReportedOnceAndNeedsNothingMore() async {
        let controller = controller()
        XCTAssertTrue(controller.needs(plain))
        await controller.send(plain)
        await controller.send(plain)

        XCTAssertEqual(controller.state, .published(first: true))
        XCTAssertFalse(controller.needs(plain))
        XCTAssertTrue(controller.needs(underVPN))
        XCTAssertTrue(controller.needs(.entry(port: 5054, tunnel: nil)), "the forwarder moved")
        XCTAssertEqual(client.dnsEntryRequests, [.init(port: 5053, tunnel: nil), .init(port: 5053, tunnel: nil)])
        XCTAssertEqual(events, ["dns.entry_published service=none"])
        XCTAssertEqual(recorded.changes, 1)
    }

    @RuntimeActor func testAPublishUnderAVPNIsItsOwnEventWithoutItsServers() async {
        let controller = controller()
        await controller.send(plain)
        await controller.send(underVPN)
        XCTAssertEqual(events, ["dns.entry_published service=none", "dns.entry_published service=com.cisco.anyconnect"])
    }

    @RuntimeActor func testAWithdrawalTheHelperMadeIsReportedWithItsReason() async {
        let controller = controller()
        await controller.send(plain)
        client.dnsEntryReply = .withheld(.targetSilent)
        await controller.send(plain)
        await controller.send(plain)
        XCTAssertEqual(controller.state, .withheld(.targetSilent))
        XCTAssertTrue(controller.needs(plain), "the next pass asks again")
        client.dnsEntryReply = .withheld(nil)
        await controller.send(plain)
        client.dnsEntryReply = .published
        await controller.send(plain)
        XCTAssertEqual(events, [
            "dns.entry_published service=none", "dns.entry_withdrawn reason=target_silent service=none",
            "dns.entry_withheld reason=unknown service=none", "dns.entry_published service=none",
        ])
    }

    @RuntimeActor func testAMissingAndAnOlderHelperAreToldApart() async {
        let controller = controller()
        client.dnsEntryReply = .helperMissing
        await controller.send(plain)
        await controller.send(plain)
        XCTAssertEqual(controller.state, .helperMissing)
        XCTAssertNil(controller.asked, "nobody holds the ask")
        client.dnsEntryReply = .helperOutdated
        await controller.send(plain)
        XCTAssertEqual(controller.state, .helperOutdated)
        XCTAssertEqual(events, ["dns.entry_withheld reason=helper_missing", "dns.entry_withheld reason=helper_outdated"])
        for state in [DNSEntryController.State.helperMissing, .helperOutdated, .withheld(nil), .published(first: false)] {
            XCTAssertTrue(state.isAnswer, "\(state)")
        }
        for state in [DNSEntryController.State.idle, .relayOnly, .helperRefused, .failed("x")] { XCTAssertFalse(state.isAnswer, "\(state)") }
    }

    @RuntimeActor func testAFailureIsReportedOncePerCauseAndCounted() async {
        let controller = controller()
        client.failsDNSEntry = true
        await controller.send(plain)
        await controller.send(plain)
        XCTAssertEqual(controller.consecutiveFailures, 2)
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].hasPrefix("dns.entry_failed operation=serve reason="))
        client.failsDNSEntry = false
        await controller.send(plain)
        XCTAssertEqual(controller.consecutiveFailures, 0)
        XCTAssertEqual(controller.state, .published(first: true))
    }

    @RuntimeActor func testAHelperThatRefusesThisBuildIsItsOwnState() async {
        let controller = controller()
        client.refusingCaller = HelperCallerRefusal.messagePrefix + " x"
        await controller.send(plain)
        XCTAssertEqual(controller.state, .helperRefused)
    }

    @RuntimeActor func testAnOrderThatPutsAnotherResolverFirstIsReportedOncePerChange() async {
        let controller = controller()
        order.first = FirstResolver(nameserver: tunnelServers[0], port: nil)
        await controller.send(plain)
        await controller.send(plain)
        XCTAssertEqual(controller.state, .published(first: false))
        order.first = FirstResolver(nameserver: "127.0.0.1", port: 53)
        await controller.send(plain)
        XCTAssertEqual(controller.state, .published(first: true), "port 53 is the default, named or not")
        order.first = FirstResolver(nameserver: "127.0.0.1", port: 5353)
        await controller.send(plain)
        XCTAssertEqual(controller.state, .published(first: false), "another program's resolver")
        XCTAssertEqual(events.filter { $0 == "dns.entry_not_first service=none" }.count, 2)
    }

    @RuntimeActor func testAnUnreadableOrderIsReportedOncePerChangeAndCountsAsFirst() async {
        let controller = controller()
        order.failure = .exitStatus(1)
        await controller.send(plain)
        await controller.send(plain)
        XCTAssertEqual(controller.state, .published(first: true), "an unread order is not a wrong one")
        order.failure = nil
        await controller.send(plain)
        order.failure = .noFirstResolver
        await controller.send(plain)
        XCTAssertEqual(events.filter { $0.hasPrefix("dns.entry_order_unreadable") },
                       ["dns.entry_order_unreadable reason=exit_status_1", "dns.entry_order_unreadable reason=no_first_resolver"])
    }

    @RuntimeActor func testTheOrderIsNotReadWhileTheEntryIsWithheld() async {
        client.dnsEntryReply = .withheld(.vpnChanged)
        await controller().send(plain)
        XCTAssertEqual(order.reads, 0)
    }

    @RuntimeActor func testAStopEndsTheEntryAndASecondAsksNothing() async {
        let controller = controller()
        await controller.send(plain)
        let ended = await controller.stop()
        XCTAssertTrue(ended)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertNil(controller.asked)
        XCTAssertEqual(events.last, "dns.entry_withdrawn reason=stop")
        await controller.stop()
        XCTAssertEqual(client.commands(matching: .stopDNSRelay).count, 1)
        await controller.stop(leftover: true)
        XCTAssertEqual(client.commands(matching: .stopDNSRelay).count, 2, "an earlier version's relay may still run")
    }

    @RuntimeActor func testAStopTheHelperDidNotConfirmIsAskedAgain() async {
        let controller = controller()
        await controller.send(plain)
        client.failing = [.stopDNSRelay]
        let ended = await controller.stop()
        XCTAssertFalse(ended)
        XCTAssertNotNil(controller.asked)
        XCTAssertTrue(events.contains { $0.hasPrefix("dns.entry_failed operation=stop") })
        client.failing = []
        let again = await controller.stop()
        XCTAssertTrue(again)
    }

    /// The tunnel's servers may leave use only once the helper has said that it let go, so a request that failed proves nothing.
    @RuntimeActor func testTheHelperHoldsATunnelUntilAReplySaysOtherwise() async {
        let controller = controller()
        XCTAssertEqual(controller.heldTunnel, .nothing)
        await controller.send(.entry(port: 5053, tunnel: tunnel))
        XCTAssertEqual(controller.heldTunnel, .named(tunnel))
        client.failsDNSEntry = true
        await controller.send(.entry(port: 5053, tunnel: tunnel))
        XCTAssertEqual(controller.heldTunnel, .named(tunnel), "either way it holds this one")
        await controller.send(plain)
        XCTAssertEqual(controller.heldTunnel, .unsure)
        client.failsDNSEntry = false
        await controller.send(plain)
        XCTAssertEqual(controller.heldTunnel, .nothing)

        await controller.send(.entry(port: 5053, tunnel: tunnel))
        client.failing = [.stopDNSRelay]
        await controller.stop()
        XCTAssertNotEqual(controller.heldTunnel, .nothing)
        client.failing = []
        await controller.stop()
        XCTAssertEqual(controller.heldTunnel, .nothing)
    }

    @RuntimeActor func testARepeatedStopFailureIsReportedOnce() async {
        let controller = controller()
        await controller.send(plain)
        client.failing = [.stopDNSRelay]
        for _ in 1...3 { await controller.stop() }
        XCTAssertEqual(events.filter { $0.hasPrefix("dns.entry_failed operation=stop") }.count, 1)
        XCTAssertEqual(controller.consecutiveFailures, 3, "each try waits longer")
    }

    /// A Start takes over a Stop still in flight: the Stop's answer comes first and says nothing about the Start's ask.
    @RuntimeActor func testAStopThatAnswersAfterANewerAskLeavesTheAskStanding() async {
        let held = HeldEntryClient(holdsStops: true)
        let controller = controller(held)
        await controller.send(plain)
        let stop = Task { @RuntimeActor in await controller.stop() }
        while !held.isHeld { await Task.yield() }
        let ask = Task { @RuntimeActor in await controller.send(self.plain) }
        for _ in 0..<100 { await Task.yield() }
        held.release()
        _ = await stop.value
        await ask.value
        XCTAssertTrue(controller.state.isPublished)
        XCTAssertEqual(controller.asked, plain, "so the next switch-off asks the helper to end it")
    }

    /// The answer to an ask that a Stop overtook must not read as a published entry.
    @RuntimeActor func testAnAnswerThatArrivesAfterAStopChangesNothing() async {
        let held = HeldEntryClient()
        let controller = controller(held)
        let ask = Task { @RuntimeActor in await controller.send(self.plain) }
        while !held.isHeld { await Task.yield() }
        let stop = Task { @RuntimeActor in await controller.stop() }
        await Task.yield()
        held.release()
        await ask.value
        _ = await stop.value
        XCTAssertEqual(controller.state, .idle)
        XCTAssertNil(controller.asked)
    }

    @RuntimeActor func testTheRelayAloneEndsTheEntry() async {
        let controller = controller()
        await controller.send(plain)
        await controller.send(.relay(port: 5053))
        XCTAssertEqual(controller.state, .relayOnly)
        XCTAssertFalse(controller.needs(.relay(port: 5053)))
        XCTAssertEqual(client.commands(matching: .startDNSRelay), [["5053"]])
        XCTAssertEqual(events.last, "dns.entry_withdrawn reason=relay_only")
    }

    @RuntimeActor func testAnOutdatedHelpersRelayIsKeptOrStoppedAndAFailureIsReported() async {
        let controller = controller()
        await controller.setOutdatedRelay(port: 5053)
        await controller.setOutdatedRelay(port: nil)
        XCTAssertEqual(client.commands.map(\.0), [.startDNSRelay, .stopDNSRelay])
        client.failing = [.startDNSRelay]
        await controller.setOutdatedRelay(port: 5053)
        XCTAssertTrue(events.last?.hasPrefix("dns.entry_failed operation=outdated_relay") == true)
    }
}

/// Holds the first ask on the work queue until released.
private final class HeldEntryClient: PrivilegeClient, @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let held = NIOLockedValueBox(false)
    private let holdsStops: Bool

    /// Holds each ask, or only each stop.
    init(holdsStops: Bool = false) { self.holdsStops = holdsStops }

    var isHeld: Bool { held.withLockedValue { $0 } }
    func release() { gate.signal() }

    func execute(_ operation: PrivilegedOperation, values: [String]) throws { if holdsStops { hold() } }
    func dnsRelayStatus() throws -> DNSRelayStatus? { nil }
    func serveDNS(port: Int, tunnel: DNSEntryTunnel?) throws -> DNSEntryReply {
        if !holdsStops { hold() }
        return .published
    }

    private func hold() {
        held.withLockedValue { $0 = true }
        _ = gate.wait(timeout: .now() + 10)
    }
}

final class ScutilResolverOrderTests: XCTestCase {
    private let published = """
    DNS configuration

    resolver #1
      nameserver[0] : 127.0.0.1
      port     : 15353
      flags    : Supplemental, Request A records
      reach    : 0x00030002 (Reachable,Local Address,Directly Reachable Address)
      order    : 0

    resolver #2
      search domain[0] : corp.example
      nameserver[0] : 192.0.2.53
      if_index : 23 (utun6)
      flags    : Request A records
      order    : 1

    DNS configuration (for scoped queries)

    resolver #1
      nameserver[0] : 127.0.0.1
      if_index : 15 (en0)
    """

    func testResolverOneIsReadWithItsPort() {
        XCTAssertEqual(ScutilResolverOrder.parse(published), FirstResolver(nameserver: "127.0.0.1", port: 15353))
    }

    func testResolverOneWithoutAPortHasNone() {
        let vpn = "DNS configuration\n\nresolver #1\n  nameserver[0] : 192.0.2.53\n  order    : 1\n\nresolver #2\n  port : 15353\n"
        XCTAssertEqual(ScutilResolverOrder.parse(vpn), FirstResolver(nameserver: "192.0.2.53", port: nil))
    }

    func testOutputWithoutAResolverIsUnreadable() {
        XCTAssertNil(ScutilResolverOrder.parse(""))
        XCTAssertNil(ScutilResolverOrder.parse("No DNS configuration available\n"))
    }

    func testRenderRoundTrips() {
        for first in [FirstResolver(nameserver: "127.0.0.1", port: 5353), FirstResolver(nameserver: "192.0.2.53", port: nil), FirstResolver(nameserver: nil, port: nil)] {
            XCTAssertEqual(ScutilResolverOrder.parse(ScutilResolverOrder.render(first: first)), first)
        }
    }

    func testAFailedRunIsUnreadable() {
        let published = self.published
        let failed = ScutilResolverOrder(run: { _, _ in CommandResult(exitCode: 1, standardOutput: published, standardError: "") })
        XCTAssertEqual(failed.firstResolver(), .failure(.exitStatus(1)))
        struct Boom: Error {}
        guard case .failure(.runFailed) = ScutilResolverOrder(run: { _, _ in throw Boom() }).firstResolver() else {
            return XCTFail("a run that throws is unreadable")
        }
        let empty = ScutilResolverOrder(run: { _, _ in CommandResult(exitCode: 0, standardOutput: "", standardError: "") })
        XCTAssertEqual(empty.firstResolver(), .failure(.noFirstResolver))
        let ran = ScutilResolverOrder(run: { path, arguments in
            XCTAssertEqual(path, "/usr/sbin/scutil")
            XCTAssertEqual(arguments, ["--dns"])
            return CommandResult(exitCode: 0, standardOutput: published, standardError: "")
        })
        XCTAssertEqual(ran.firstResolver(), .success(FirstResolver(nameserver: "127.0.0.1", port: 15353)))
    }
}
