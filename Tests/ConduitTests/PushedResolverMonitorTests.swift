// SPDX-License-Identifier: Apache-2.0
import Foundation
import SystemConfiguration
import XCTest
@testable import PlatformMac
import ProxyKernel

/// The store parser over fixture dictionaries shaped like
/// `SCDynamicStoreCopyMultiple` output, and the fake observer. Domains and
/// servers are masked (`corp.example`, RFC 5737 addresses).
final class PushedResolverMonitorTests: XCTestCase {
    private static let hotspotService = "6A1E4C2B-0D3F-4E8A-9B7C-1F2E3D4C5B6A"

    /// Observed full tunnel: a non-UUID service ID, no
    /// `SupplementalMatchDomains`, `OverridePrimary` on the IPv4 dictionary,
    /// listed beside the physical interface's own resolver.
    static var fullTunnelStore: [String: Any] { [
        "State:/Network/Service/com.cisco.anyconnect/DNS": [
            "DomainName": "corp.example",
            "SearchDomains": ["corp.example"],
            "SearchOrder": 1,
            "ServerAddresses": ["192.0.2.53", "198.51.100.53"],
        ] as [String: Any],
        "State:/Network/Service/com.cisco.anyconnect/IPv4": [
            "InterfaceName": "utun6",
            "Addresses": ["192.0.2.200"],
            "Router": "192.0.2.200",
            "OverridePrimary": 1,
        ] as [String: Any],
        "State:/Network/Service/\(hotspotService)/DNS": [
            "ServerAddresses": ["203.0.113.1"],
        ] as [String: Any],
        "State:/Network/Service/\(hotspotService)/IPv4": [
            "InterfaceName": "en0",
            "Addresses": ["203.0.113.20"],
        ] as [String: Any],
    ] }

    private func service(
        _ id: String,
        _ interface: String,
        dns: [String: Any],
        overridesPrimary: Bool = false,
        family: String = "IPv4"
    ) -> [String: Any] {
        var addressing: [String: Any] = ["InterfaceName": interface]
        if overridesPrimary { addressing["OverridePrimary"] = 1 }
        return [
            "State:/Network/Service/\(id)/DNS": dns,
            "State:/Network/Service/\(id)/\(family)": addressing,
        ]
    }

    func testObservedFullTunnelReadsItsSearchDomainAndSkipsThePhysicalService() {
        let reading = PushedResolverReading.parse(store: Self.fullTunnelStore)

        XCTAssertEqual(reading, PushedResolverReading(resolvers: [
            PushedResolver(
                serviceID: "com.cisco.anyconnect",
                searchOrder: 1,
                interface: "utun6",
                domains: ["corp.example"],
                servers: ["192.0.2.53", "198.51.100.53"],
                overridesPrimary: true
            ),
        ]), "a non-UUID service ID is read; the en0 service is skipped without a rejection")
    }

    func testFullTunnelJoinsDomainNameThenSearchDomainsOnceEachIgnoringCase() {
        let store = service("full", "utun6", dns: [
            "DomainName": "corp.example",
            "SearchDomains": ["eu.corp.example", "Corp.Example."],
            "ServerAddresses": ["192.0.2.53"],
        ], overridesPrimary: true)

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers.map(\.domains), [["corp.example", "eu.corp.example"]])
        XCTAssertEqual(reading.resolvers.map(\.overridesPrimary), [true])
    }

    func testSplitTunnelReadsOnlyItsSupplementalMatchDomains() {
        let store = service("split-vpn", "utun3", dns: [
            "DomainName": "other.example",
            "SearchDomains": ["other.example", "search.example"],
            "SupplementalMatchDomains": ["corp.example", "Lab.Corp.Example.", "corp.example"],
            "ServerAddresses": ["192.0.2.10", "2001:db8::53", "192.0.2.10"],
        ])

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers, [
            PushedResolver(
                serviceID: "split-vpn",
                interface: "utun3",
                domains: ["corp.example", "lab.corp.example"],
                servers: ["192.0.2.10", "2001:db8::53"],
                overridesPrimary: false
            ),
        ], "lowercased, trailing dot removed, each once; DomainName and SearchDomains unused")
        XCTAssertEqual(reading.rejections, [])
    }

    func testSupplementalMatchDomainsWinOverTheFullTunnelRule() {
        let store = service("both", "utun4", dns: [
            "DomainName": "other.example",
            "SearchDomains": ["search.example"],
            "SupplementalMatchDomains": ["corp.example"],
            "ServerAddresses": ["192.0.2.10"],
        ], overridesPrimary: true)

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers.map(\.domains), [["corp.example"]],
                       "a tunnel that claims the default route still contributes only the domains it names")
        XCTAssertEqual(reading.resolvers.map(\.overridesPrimary), [true])
    }

    func testOverridePrimaryCountsOnlyOnTheIPv4Dictionary() {
        let store = service("v6only", "utun5", dns: [
            "DomainName": "corp.example",
            "ServerAddresses": ["2001:db8::53"],
        ], overridesPrimary: true, family: "IPv6")

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers, [])
        XCTAssertEqual(reading.rejections.map(\.reason), [.noMatchDomains])
    }

    func testNoMatchDomainsAndNoOverridePrimaryIsRejectedWithNoResolver() {
        let store = service("split", "utun3", dns: [
            "DomainName": "corp.example",
            "SearchDomains": ["corp.example"],
            "SupplementalMatchDomains": [String](),
            "ServerAddresses": ["192.0.2.53"],
        ])

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers, [])
        XCTAssertEqual(reading.rejections, [.init(serviceID: "split", interface: "utun3", reason: .noMatchDomains)])
    }

    func testAnInvalidDomainIsRejectedAndTheRestKept() {
        let store = service("full", "utun6", dns: [
            "DomainName": "corp.example",
            "SearchDomains": ["-bad.example", "eu.corp.example"],
            "ServerAddresses": ["192.0.2.53"],
        ], overridesPrimary: true)

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers.map(\.domains), [["corp.example", "eu.corp.example"]])
        XCTAssertEqual(reading.rejections, [
            .init(serviceID: "full", interface: "utun6", value: "-bad.example", reason: .invalidDomain),
        ])
    }

    func testInterfaceFilterIPv6FallbackAndNotTunnel() {
        let dns: [String: Any] = ["SupplementalMatchDomains": ["corp.example"], "ServerAddresses": ["192.0.2.1"]]
        let store = service("v6", "utun8", dns: dns, family: "IPv6")
            .merging(service("wifi", "en0", dns: dns)) { $1 }
            .merging(service("odd", "utunX", dns: dns)) { $1 }
            .merging(service("ipsec", "ipsec0", dns: dns)) { $1 }
            .merging(["State:/Network/Service/bare/DNS": dns]) { $1 }

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers.map(\.interface), ["utun8"], "IPv6 InterfaceName when there is no IPv4 key")
        XCTAssertEqual(reading.rejections, [.init(serviceID: "bare", interface: nil, reason: .notTunnel)],
                       "only a key naming no interface is rejected; non-utun services are skipped")
    }

    func testSystemDomainsAndInvalidServersAreDroppedAndRejected() {
        let store = service("vpn", "utun4", dns: [
            "SupplementalMatchDomains": ["corp.example", "bad..example", "local", "2.0.192.in-addr.arpa", "bücher.example"],
            "ServerAddresses": ["192.0.2.53", "999.1.1.1", "fe80::1%utun4", "dns.corp.example"],
        ])

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers.map(\.domains), [["corp.example"]])
        XCTAssertEqual(reading.resolvers.map(\.servers), [["192.0.2.53"]])
        func rejected(_ value: String, _ reason: PushedResolverRejection.Reason) -> PushedResolverRejection {
            .init(serviceID: "vpn", interface: "utun4", value: value, reason: reason)
        }
        XCTAssertEqual(reading.rejections, [
            rejected("bad..example", .invalidDomain),
            rejected("local", .systemDomain),
            rejected("2.0.192.in-addr.arpa", .systemDomain),
            rejected("bücher.example", .invalidDomain),
            rejected("999.1.1.1", .invalidServer),
            rejected("fe80::1%utun4", .invalidServer),
            rejected("dns.corp.example", .invalidServer),
        ])
    }

    func testMalformedValuesAreRejectedNotSkipped() {
        let store = service("badtypes", "utun2", dns: [
            "SupplementalMatchDomains": ["corp.example", 7],
            "ServerAddresses": "192.0.2.1",
        ])
        .merging(service("noservers", "utun3", dns: ["SupplementalMatchDomains": ["corp.example"]])) { $1 }
        .merging(service("notdict", "utun5", dns: [:])) { $1 }
        .merging(["State:/Network/Service/notdict/DNS": "corp.example"]) { $1 }

        let reading = PushedResolverReading.parse(store: store)

        XCTAssertEqual(reading.resolvers.map(\.serviceID), ["badtypes"])
        XCTAssertEqual(Set(reading.rejections), [
            .init(serviceID: "badtypes", interface: "utun2", value: "7", reason: .invalidDomain),
            .init(serviceID: "noservers", interface: "utun3", reason: .invalidServer),
            .init(serviceID: "notdict", interface: "utun5", reason: .noMatchDomains),
        ])
    }

    func testFakeDeliversPrimedReadingOnStartAndEmitsOnlyWhileStarted() {
        let fake = FakePushedResolverObserver()
        let received = LockedReadings()
        fake.setOnChange { received.append($0) }
        let primed = PushedResolverReading.parse(store: Self.fullTunnelStore)
        fake.primedReading = primed
        let failed = PushedResolverReading(failure: .storeRead)

        fake.emit(PushedResolverReading())
        XCTAssertEqual(received.all, [], "nothing before start")

        fake.start()
        fake.start()
        XCTAssertEqual(received.all, [primed], "primed once per start")

        fake.emit(failed)
        fake.stop()
        fake.emit(PushedResolverReading())
        XCTAssertEqual(received.all, [primed, failed])
        XCTAssertFalse(fake.isObserving)
    }

    // MARK: - The read schedule (decision 0048, #304)

    func testACreateThatFailsTwiceIsRetriedOnTheScheduleAndTheThirdSessionDelivers() {
        let store = ScriptedPushedResolverStore(keys: Self.fullTunnelStore, createFailures: 2)
        let clock = FakeStoreObserverClock()
        let monitor = PushedResolverMonitor(calls: store.calls, clock: clock.clock)
        let received = ReadingRecorder(monitor)
        defer { monitor.stop() }
        monitor.start()

        XCTAssertEqual(received.await(1).last, PushedResolverReading(failure: .storeCreate, failedAttempts: 1))
        XCTAssertEqual(clock.awaitSleep(), .init(seconds: 1, tolerance: 0.1))
        clock.fire()
        XCTAssertEqual(received.await(2).last, PushedResolverReading(failure: .storeCreate, failedAttempts: 2))
        XCTAssertEqual(clock.awaitSleep(), .init(seconds: 2, tolerance: 0.2))
        clock.fire()

        var good = PushedResolverReading.parse(store: Self.fullTunnelStore)
        good.failedAttempts = 2
        XCTAssertEqual(received.await(3).last, good, "the third session reads, and the reading ends a run of two")
        XCTAssertTrue(clock.awaitNoSleep(), "a healthy pushed-resolver session has no audit")
        XCTAssertEqual(store.creates, 3)
        XCTAssertEqual(clock.overlappingSleeps, 0)
    }

    func testASubscribeThatFailsThreeTimesIsRetriedOnNewSessionsAndOnlyReportedAttemptsAreDelivered() {
        let store = ScriptedPushedResolverStore(keys: Self.fullTunnelStore, subscribeFailures: 3)
        let clock = FakeStoreObserverClock()
        let monitor = PushedResolverMonitor(calls: store.calls, clock: clock.clock)
        let received = ReadingRecorder(monitor)
        defer { monitor.stop() }
        monitor.start()

        var sleeps: [TimeInterval] = []
        for _ in 0..<3 {
            sleeps += [clock.awaitSleep()?.seconds ?? -1]
            clock.fire()
        }
        var good = PushedResolverReading.parse(store: Self.fullTunnelStore)
        good.failedAttempts = 3
        XCTAssertEqual(received.await(3), [
            PushedResolverReading(failure: .storeSubscribe, failedAttempts: 1),
            PushedResolverReading(failure: .storeSubscribe, failedAttempts: 2),
            good,
        ], "attempt 3 is not reported")
        XCTAssertEqual(sleeps, [1, 2, 4])
        XCTAssertEqual(store.creates, 4, "each retry builds a new session")
        XCTAssertTrue(clock.awaitNoSleep())
    }

    func testAFailedReadIsRetriedOnTheSameSession() {
        let store = ScriptedPushedResolverStore(keys: Self.fullTunnelStore, readFailures: 1)
        let clock = FakeStoreObserverClock()
        let monitor = PushedResolverMonitor(calls: store.calls, clock: clock.clock)
        let received = ReadingRecorder(monitor)
        defer { monitor.stop() }
        monitor.start()

        XCTAssertEqual(received.await(1), [PushedResolverReading(failure: .storeRead, failedAttempts: 1)])
        XCTAssertEqual(clock.awaitSleep()?.seconds, 1)
        clock.fire()
        XCTAssertEqual(received.await(2).last?.failedAttempts, 1)
        XCTAssertNil(received.await(2).last?.failure)
        XCTAssertEqual(store.creates, 1)
    }

    func testAStopDuringAPendingRetryCancelsItAndTheNextStartBeginsAFreshSchedule() {
        let store = ScriptedPushedResolverStore(keys: Self.fullTunnelStore, createFailures: 1)
        let clock = FakeStoreObserverClock()
        let monitor = PushedResolverMonitor(calls: store.calls, clock: clock.clock)
        let received = ReadingRecorder(monitor)
        defer { monitor.stop() }
        monitor.start()
        XCTAssertEqual(received.await(1).count, 1)
        XCTAssertNotNil(clock.awaitSleep())

        monitor.stop()
        XCTAssertTrue(clock.awaitNoSleep(), "the stop cancelled the pending wake-up")
        XCTAssertNil(clock.fire())
        XCTAssertEqual(store.creates, 1, "no attempt after the stop")

        monitor.start()
        let restarted = received.await(2)
        XCTAssertEqual(restarted.last?.failure, nil)
        XCTAssertEqual(restarted.last?.failedAttempts, 0, "the run belonged to the stopped session")
        XCTAssertEqual(store.creates, 2)
    }

    // MARK: - A reading on request (wake, path change; #387)

    private static func network(_ servers: [String], service: String = "wifi", interface: String = "en0") -> [String: Any] { [
        "State:/Network/Service/\(service)/DNS": ["ServerAddresses": servers, "DomainName": "corp.example"] as [String: Any],
        "State:/Network/Service/\(service)/IPv4": ["InterfaceName": interface] as [String: Any],
        PushedResolverReading.globalIPv4Key: ["PrimaryService": service] as [String: Any],
    ] }

    func testARequestReadsANetworkChangeWhoseNotificationNeverCameAndSaysWhy() {
        let store = ScriptedPushedResolverStore(keys: Self.network(["192.0.2.1"]))
        let monitor = PushedResolverMonitor(calls: store.calls, clock: FakeStoreObserverClock().clock)
        let received = ReadingRecorder(monitor)
        let events = EventRecorder(monitor)
        defer { monitor.stop() }
        monitor.start()
        XCTAssertEqual(received.await(1).last?.network?.servers, ["192.0.2.1"])
        store.replace(Self.network(["198.51.100.1"], service: "ethernet", interface: "en7"))

        monitor.requestReconcile(.systemWake)

        XCTAssertEqual(events.await(1), ["dns.network_reading_requested reason=system_wake"])
        XCTAssertEqual(received.await(2).last?.network?.servers, ["198.51.100.1"], "read with no notification")
        let reads = store.reads
        monitor.requestReconcile(.networkPath)
        XCTAssertEqual(events.await(2).last, "dns.network_reading_requested reason=network_path")
        XCTAssertTrue(store.awaitReads(reads + 1), "each request reads")
        store.replace(Self.network(["203.0.113.1"]))
        monitor.requestReconcile(.systemWake)
        XCTAssertEqual(received.await(3).map { $0.network?.servers ?? [] }, [["192.0.2.1"], ["198.51.100.1"], ["203.0.113.1"]],
                       "the reading that changed nothing delivered nothing")
    }

    /// A burst of requests while one is queued shares its reading, so at most one waits.
    func testRequestsWhileOneIsQueuedShareItsReading() {
        let store = ScriptedPushedResolverStore(keys: Self.network(["192.0.2.1"]))
        let monitor = PushedResolverMonitor(calls: store.calls, clock: FakeStoreObserverClock().clock)
        let events = EventRecorder(monitor)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let held = LockedFlag()
        monitor.setOnChange { _ in
            guard !held.value else { return }
            held.set()
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        defer { monitor.stop() }
        monitor.start()
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "the first reading holds the monitor's queue")
        let reads = store.reads

        for _ in 0..<5 { monitor.requestReconcile(.systemWake) }
        release.signal()
        XCTAssertEqual(events.await(1), ["dns.network_reading_requested reason=system_wake"])
        monitor.requestReconcile(.networkPath)

        XCTAssertEqual(events.await(2), ["dns.network_reading_requested reason=system_wake", "dns.network_reading_requested reason=network_path"])
        XCTAssertTrue(store.awaitReads(reads + 2))
        XCTAssertEqual(events.await(3).count, 2, "one event and one read for the burst, one for the request after it began")
        XCTAssertEqual(store.reads, reads + 2)
    }

    func testARequestWhileStoppedReadsNothing() {
        let store = ScriptedPushedResolverStore(keys: Self.network(["192.0.2.1"]))
        let monitor = PushedResolverMonitor(calls: store.calls, clock: FakeStoreObserverClock().clock)
        let received = ReadingRecorder(monitor)
        let events = EventRecorder(monitor)
        monitor.requestReconcile(.systemWake)
        monitor.start()
        XCTAssertEqual(received.await(1).count, 1)
        monitor.stop()
        let reads = store.reads

        monitor.requestReconcile(.networkPath)

        XCTAssertEqual(events.await(1), [], "neither request was taken")
        XCTAssertEqual(store.reads, reads)
        XCTAssertEqual(received.await(2).count, 1)
    }

    /// Decision 0061: each read is numbered before it begins and reported once it ended, a read that changed nothing
    /// included, so the host can tell a reading taken after it withheld trust.
    func testEachReadIsNumberedAndReportedOnceItEndedEvenWhenItChangedNothing() {
        let store = ScriptedPushedResolverStore(keys: Self.network(["192.0.2.1"]))
        let monitor = PushedResolverMonitor(calls: store.calls, clock: FakeStoreObserverClock().clock)
        let received = ReadingRecorder(monitor)
        let ended = LockedNumbers()
        monitor.setOnRead { ended.append($0) }
        defer { monitor.stop() }
        XCTAssertEqual(monitor.readsBegun, 0)
        monitor.start()
        XCTAssertEqual(received.await(1).count, 1)
        XCTAssertTrue(ended.await(1))
        let mark = monitor.readsBegun

        monitor.requestReconcile(.systemWake)

        XCTAssertTrue(ended.await(2), "the requested read is reported")
        XCTAssertEqual(ended.all, [mark, mark + 1])
        XCTAssertEqual(monitor.readsBegun, mark + 1)
        XCTAssertEqual(received.await(2).count, 1, "the unchanged store delivered no reading")
    }

    // MARK: - Stop is a barrier for deliveries

    /// The review's ordering on #316: a reading of the old session passed its check and was on its way to the consumer
    /// when the host stopped detection. A stop that returns before that delivery lands lets it reach the restarted policy.
    func testAStopWaitsOutTheDeliveryInFlightSoNothingOfItsSessionLandsAfterIt() {
        let store = ScriptedPushedResolverStore(keys: Self.fullTunnelStore)
        let monitor = PushedResolverMonitor(calls: store.calls, clock: FakeStoreObserverClock().clock)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let stopReturned = LockedFlag()
        let landedAfterStop = LockedFlag()
        monitor.setOnChange { _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
            if stopReturned.value { landedAfterStop.set() }
        }
        monitor.start()
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "the first reading is being delivered")

        let stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            monitor.stop()
            stopReturned.set()
            stopped.signal()
        }
        // A stop that does not wait returns at once. One that waits cannot return until the delivery is released, so
        // this bound only ever expires on the passing path; nothing is timed.
        let returnedWhileHeld = stopped.wait(timeout: .now() + 0.5) == .success
        release.signal()
        if !returnedWhileHeld { XCTAssertEqual(stopped.wait(timeout: .now() + 5), .success, "the stop returns once the delivery has") }

        XCTAssertFalse(returnedWhileHeld, "stop returned while a delivery of its session was still running")
        XCTAssertFalse(landedAfterStop.value, "a delivery of the stopped session landed after stop returned")
    }

    /// A consumer may stop the monitor from its own callback, on the monitor's queue: the stop returns at once, and
    /// the next start is a fresh session.
    func testAStopFromInsideTheCallbackReturnsAndEndsTheSession() {
        let store = ScriptedPushedResolverStore(keys: Self.fullTunnelStore)
        let monitor = PushedResolverMonitor(calls: store.calls, clock: FakeStoreObserverClock().clock)
        let stopped = DispatchSemaphore(value: 0)
        let received = ReadingRecorder(monitor) { [weak monitor] in
            monitor?.stop()
            stopped.signal()
        }
        monitor.start()

        XCTAssertEqual(received.await(1).count, 1)
        XCTAssertEqual(stopped.wait(timeout: .now() + 5), .success, "the stop from the callback returned")
        monitor.start()
        XCTAssertEqual(received.await(2).count, 2, "the stop from the callback ended the session, so this start opened one")
        XCTAssertEqual(store.creates, 2)
    }

    func testAFailedSubscriptionDoesNotKeepTheMonitorAlive() {
        weak var released: PushedResolverMonitor?
        let clock = FakeStoreObserverClock()
        do {
            let store = ScriptedPushedResolverStore(keys: Self.fullTunnelStore, subscribeFailures: 1)
            let monitor = PushedResolverMonitor(calls: store.calls, clock: clock.clock)
            released = monitor
            let received = ReadingRecorder(monitor)
            monitor.start()
            XCTAssertEqual(received.await(1), [PushedResolverReading(failure: .storeSubscribe)])
            monitor.stop()
        }
        // The attempt may still be returning on the monitor's queue after it
        // delivered; give that frame a bounded moment to unwind.
        for _ in 0..<200 where released != nil { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertNil(released, "neither a failed session nor the cancelled wake-up holds the monitor")
    }
}

/// What a monitor delivered, waited for with a bound.
private final class ReadingRecorder: @unchecked Sendable {
    private let condition = NSCondition()
    private var readings: [PushedResolverReading] = []

    /// `then` runs after each reading is recorded, on the monitor's queue.
    init(_ monitor: PushedResolverMonitor, then: @escaping @Sendable () -> Void = {}) {
        monitor.setOnChange { [self] reading in
            condition.withLock {
                readings.append(reading)
                condition.broadcast()
            }
            then()
        }
    }

    /// The readings once there are at least `count`, or after five seconds.
    func await(_ count: Int) -> [PushedResolverReading] {
        let limit = Date(timeIntervalSinceNow: 5)
        condition.lock()
        defer { condition.unlock() }
        while readings.count < count, condition.wait(until: limit) {}
        return readings
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool { lock.withLock { raised } }
    func set() { lock.withLock { raised = true } }
}

private final class LockedReadings: @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [PushedResolverReading] = []
    var all: [PushedResolverReading] { lock.withLock { readings } }
    func append(_ reading: PushedResolverReading) { lock.withLock { readings.append(reading) } }
}

/// The events a monitor reported, as `event detail`, waited for with a bound.
private final class EventRecorder: @unchecked Sendable {
    private let condition = NSCondition()
    private var events: [String] = []

    init(_ monitor: PushedResolverMonitor) {
        monitor.setOnEvent { [self] event, _ in
            condition.withLock {
                events.append("\(event.event) \(event.detail ?? "")")
                condition.broadcast()
            }
        }
    }

    /// The events once there are at least `count`, or after half a second when there are fewer: a test that expects no
    /// more waits out that bound.
    func await(_ count: Int) -> [String] {
        let limit = Date(timeIntervalSinceNow: 0.5)
        condition.lock()
        defer { condition.unlock() }
        while events.count < count, condition.wait(until: limit) {}
        return events
    }
}

private extension ScriptedPushedResolverStore {
    /// Whether the monitor has made at least `count` reads, within five seconds.
    func awaitReads(_ count: Int) -> Bool {
        for _ in 0..<500 where reads < count { Thread.sleep(forTimeInterval: 0.01) }
        return reads >= count
    }
}

/// The read numbers a monitor reported, waited for with a bound.
private final class LockedNumbers: @unchecked Sendable {
    private let condition = NSCondition()
    private var numbers: [UInt64] = []

    var all: [UInt64] { condition.withLock { numbers } }

    func append(_ number: UInt64) {
        condition.withLock {
            numbers.append(number)
            condition.broadcast()
        }
    }

    /// Whether there are at least `count` within five seconds.
    func await(_ count: Int) -> Bool {
        let limit = Date(timeIntervalSinceNow: 5)
        condition.lock()
        defer { condition.unlock() }
        while numbers.count < count, condition.wait(until: limit) {}
        return numbers.count >= count
    }
}
