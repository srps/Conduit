// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Darwin
import Foundation
import ProxyKernel

// Single-threaded by contract: the helper calls it from its one loop, and `FakeMachine` from under a lock.

package enum DNSEntryValue: Equatable, Sendable {
    case string(String)
    case number(Int)
    case bool(Bool)
    case strings([String])
    case numbers([Int])
}

/// What a read of a VPN key found. A failed read is neither absence nor a change.
package enum DNSEntryVPNRead: Equatable, Sendable {
    case absent
    /// The store failed; for the legacy restore, also a key holding a field that cannot be written back.
    case unreadable(String)
    case value([String: DNSEntryValue])
}

/// What a read of the own key found. A failed read is not absence.
package enum DNSEntryKeyState: Equatable, Sendable {
    case present
    case absent
    case unreadable(String)
}

/// Only `added` makes the key this session's: configd removes a temporary key only with the session that added it.
package enum DNSEntryPublishResult: Equatable, Sendable {
    case added
    /// The path already holds a key: another session's, or one a closed session left.
    case collision
    case failed
}

/// The Mac's primary network service.
package enum DNSEntryPrimary: Equatable, Sendable {
    /// No network.
    case none
    /// A service that leaves the others their traffic: a physical one, or a VPN that takes only some of it.
    case service(String)
    /// A VPN that takes all traffic, by `OverridePrimary`.
    case fullTunnel(String)
    case unreadable(String)
}

/// The dynamic store as the publisher sees it: the network's keys read-only, and one key of its own.
package enum DNSEntryNetworkServers: Equatable, Sendable {
    case servers([String])
    case unreadable(String)
}

package protocol DNSEntryStore: AnyObject {
    func primary() -> DNSEntryPrimary
    func dns(service: String) -> DNSEntryVPNRead
    /// The DNS servers macOS asks without this entry and without a full tunnel: those set by hand for the primary service, otherwise
    /// those its network gave. An IPv6-only network counts, though `primary()` says `none` there.
    func networkServers() -> DNSEntryNetworkServers
    func ownKeyState() -> DNSEntryKeyState
    /// A temporary value of this store's session, which configd removes when the session ends.
    func publishOwnKey(_ value: [String: DNSEntryValue]) -> DNSEntryPublishResult
    /// True once the key is gone, an absent key included.
    func removeOwnKey() -> Bool
    /// Ends the session, so configd removes its temporary key, and opens a fresh one.
    func closeSession()
}

/// The relay the own key names; `DNSFailoverRelay` is the real one.
package protocol DNSEntryRelay: AnyObject {
    /// The forwarder's port the relay was last asked to serve, listening or not.
    var target: Int? { get }
    var isListening: (udp: Bool, tcp: Bool) { get }
    /// Set only while both the UDP and the TCP half listen.
    var listeningPort: Int? { get }
    var mode: DNSFailoverMode { get }
    /// `vpn` has no effect while there are no failover servers.
    func setMode(_ mode: DNSFailoverMode)
    /// Starts each half not already serving `targetPort`; what failed, one line per half.
    func start(targetPort: Int) -> [String]
    /// Starts again a half that left on its own or never bound.
    func restartDeadHalves() -> (restarted: Bool, failures: [String])
    func stop()
    func setFailoverServers(_ servers: [String])
    /// Makes every failover server socket again, after the machine's path changed.
    func renewServerSockets()
    /// Asks the reserved probe name through the relay's own UDP and TCP listener.
    func probe() -> DNSFailoverProbe
    /// Asks Conduit again, directly and over the same half, the last real question it left unanswered there.
    func recheck(_ transport: DNSFailoverTransport) -> DNSFailoverProbeOutcome
    /// Real queries Conduit answered and left unanswered over one half, both monotonic.
    func conduitProgress(_ transport: DNSFailoverTransport) -> DNSFailoverProgress
}

/// Which process wants the entry, and the full-tunnel VPN whose names it can answer, if any.
package struct DNSEntryIntent: Equatable, Sendable {
    package var owner: pid_t
    package var tunnel: DNSEntryTunnel?

    package init(owner: pid_t, tunnel: DNSEntryTunnel? = nil) {
        self.owner = owner
        self.tunnel = tunnel
    }
}

/// `service` is the VPN's service while a full tunnel is primary, otherwise `none`.
package enum DNSEntryOutcome: Equatable, Sendable {
    case asked(DNSEntryIntent)
    case relayStarted(target: Int)
    /// At least one half does not listen. Tried again after every event of the helper's loop, and said once per cause.
    case relayNotListening(target: Int, failures: [String])
    case published(service: String)
    case publishFailed(service: String)
    /// A key this session did not add holds the path: someone else's, so it is left alone and nothing is published.
    case publishCollision(service: String)
    case withdrawn(service: String, reason: DNSEntryReason)
    case removalRefused(service: String)
    /// The session was closed after a refused removal, and no read has yet shown the key gone; retried each tick.
    case cleanupPending(service: String, reason: DNSEntryReason)
    case probeMissed(service: String, probe: DNSFailoverProbe, consecutive: Int)
    /// The primary service's servers could not be read: the relay keeps those it last read of it.
    case failoverServersKept(service: String, reason: String)
    /// The probe answered, but Conduit last left real queries over this half unanswered and answered none since, nor
    /// the recheck over it.
    case queriesUnanswered(service: String, transport: DNSFailoverTransport, unanswered: Int, recheck: DNSFailoverProbeOutcome)
    /// The relay was to stop while a cleanup was pending: the relay stays up until it completes.
    case relayStopDeferred(service: String)
    case relayStoppedAfterCleanup(service: String)

    package var logLine: String {
        let prefix = "dns-entry"
        switch self {
        case .asked(let intent):
            return "\(prefix) asked owner=\(intent.owner) service=\(HelperAudit.safe(intent.tunnel?.service ?? "none")) "
                + "servers=\(intent.tunnel?.servers.count ?? 0)"
        case .relayStarted(let target):
            return "\(prefix) relay_started target=127.0.0.1:\(target)"
        case .relayNotListening(let target, let failures):
            return "\(prefix) relay_not_listening target=127.0.0.1:\(target) error=\"\(HelperAudit.bounded(failures.joined(separator: "; ")))\""
        case .published(let service):
            return "\(prefix) published service=\(HelperAudit.safe(service))"
        case .publishCollision(let service):
            return "\(prefix) publish_collision service=\(HelperAudit.safe(service)); the key at the path is not this session's, left alone"
        case .publishFailed(let service):
            return "\(prefix) publish_failed service=\(HelperAudit.safe(service))"
        case .withdrawn(let service, let reason):
            return "\(prefix) withdrawn service=\(HelperAudit.safe(service)) reason=\(reason.rawValue)"
        case .removalRefused(let service):
            return "\(prefix) removal_refused service=\(HelperAudit.safe(service)); session closed"
        case .cleanupPending(let service, let reason):
            return "\(prefix) cleanup_pending service=\(HelperAudit.safe(service)) reason=\(reason.rawValue)"
        case .probeMissed(let service, let probe, let consecutive):
            return "\(prefix) probe service=\(HelperAudit.safe(service)) verdict=\(probe.verdict.word) "
                + "udp=\(probe.udp.word) tcp=\(probe.tcp.word) consecutive=\(consecutive)"
        case .failoverServersKept(let service, let reason):
            return "\(prefix) failover_servers_kept service=\(HelperAudit.safe(service)) reason=\"\(HelperAudit.bounded(reason))\"; "
                + "they could not be read"
        case .queriesUnanswered(let service, let transport, let unanswered, let recheck):
            return "\(prefix) queries_unanswered service=\(HelperAudit.safe(service)) transport=\(transport.rawValue) "
                + "unanswered=\(unanswered) "
                + "recheck=\(recheck.word); counted as silent"
        case .relayStopDeferred(let service):
            return "\(prefix) relay_stop_deferred service=\(HelperAudit.safe(service)); "
                + "the relay stays until the key's cleanup completes"
        case .relayStoppedAfterCleanup(let service):
            return "\(prefix) relay_stopped service=\(HelperAudit.safe(service)); the key's cleanup completed"
        }
    }

    package var isFailure: Bool {
        switch self {
        case .relayNotListening, .publishFailed, .publishCollision, .removalRefused, .cleanupPending, .failoverServersKept: return true
        default: return false
        }
    }
}

extension DNSFailoverProbeOutcome {
    var word: String {
        switch self {
        case .notRunning: return "not_running"
        case .answered: return "answered"
        case .refused: return "refused"
        case .silent: return "silent"
        case .failed(let why): return "failed(\(HelperAudit.bounded(why)))"
        }
    }
}

/// Publishes the helper's own key while Conduit answers (decision 0082), under a full tunnel by decision 0049's rules, and never writes
/// another service's keys.
package final class DNSEntryPublisher {
    package static let tickSeconds = 10
    package static let refusedTicksToWithdraw = 2
    package static let silentTicksToWithdraw = 3
    /// The longest a published key may go without a confirmed answer, whatever the reasons the ticks gave: refused,
    /// silent, a probe socket that failed or any mix of them. It is the silent streak's span, so no faster rule changes.
    package static let unverifiedSecondsToWithdraw = 30
    private static let unverifiedNanoseconds = UInt64(unverifiedSecondsToWithdraw) * 1_000_000_000

    /// No port, so port 53: programs that read `/etc/resolv.conf` cannot be told of another.
    package static let ownKey: [String: DNSEntryValue] = [
        "ServerAddresses": .strings(["127.0.0.1"]),
        "SupplementalMatchDomains": .strings([""]),
        "SupplementalMatchOrders": .numbers([0]),
    ]

    /// What the Mac's primary service means for the entry.
    private enum Route: Equatable {
        /// No full tunnel: the relay knows only Conduit.
        case direct
        /// The full tunnel Conduit named, with the servers it named.
        case tunnel(String)
        /// A full tunnel Conduit cannot answer for yet, whose own DNS stays first, or a store that cannot say.
        case withheld(DNSEntryReason, service: String)

        var service: String {
            switch self {
            case .direct: "none"
            case .tunnel(let service), .withheld(_, let service): service
            }
        }
    }

    private let store: any DNSEntryStore
    private let relay: any DNSEntryRelay
    private let report: (DNSEntryOutcome) -> Void
    package private(set) var intent: DNSEntryIntent?
    package private(set) var published = false
    /// The key may still exist after a refused removal; nothing is published until a read shows it gone.
    package private(set) var cleanupPending = false
    /// A relay stop held back by the cleanup: it runs before anything is published, unless a Start supersedes it.
    package private(set) var relayStopPending = false
    private var pendingReason: DNSEntryReason = .stopped
    private var route: Route = .direct
    private var publishProblem: DNSEntryReason?
    private var probeOK = false
    private var lastVerdict: DNSFailoverProbeOutcome?
    private var consecutiveRefused = 0
    private var consecutiveSilent = 0
    /// The halves over which Conduit left real queries unanswered and has answered none since: under a full tunnel a probe answer alone
    /// does not confirm it, and the relay stays on the VPN's servers, until it answers a real query over that half or
    /// the recheck over it.
    private var failing: Set<DNSFailoverTransport> = []
    private var lastConfirmed: UInt64?
    private var lastProgress: [DNSFailoverTransport: DNSFailoverProgress] = [:]
    private var lastPrimary: DNSEntryPrimary?
    private var serversUnreadable = false
    /// The primary service whose servers the relay has. Another one's are never kept.
    private var serversFrom: DNSEntryPrimary?
    private var relayFailures: [String] = []
    private let now: () -> UInt64
    private let expiry: DNSEntryExpiry?

    /// `now` is monotonic nanoseconds. `expiry`, when given, carries the published key's deadline to a watchdog.
    package init(
        store: any DNSEntryStore,
        relay: any DNSEntryRelay,
        now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        expiry: DNSEntryExpiry? = nil,
        report: @escaping (DNSEntryOutcome) -> Void
    ) {
        self.store = store
        self.relay = relay
        self.now = now
        self.expiry = expiry
        self.report = report
    }

    /// `serve-dns`: the relay to the forwarder on `port`, and the entry once the forwarder answers through it. The owner's exit is what
    /// withdraws the key at once, so the caller passes only an owner it is watching. Asking again for the same is free, and what a client
    /// does to learn the state. Returns what failed to listen; the request stands, and the entry follows once the relay does listen.
    package func serve(_ asked: DNSEntryIntent, port: Int) -> [String] {
        step {
            relayStopPending = false
            let relayChanged = startRelay(port)
            let sameTarget = asked.owner == intent?.owner && !relayChanged
            if asked != intent { report(.asked(asked)) }
            intent = asked
            if !sameTarget {
                resetProbe()
                probeOK = false
                lastConfirmed = nil
            }
            updateRoute()
            if !probeOK { confirm() }
            reconcile()
            return relayFailures
        }
    }

    /// Whether the relay was not already serving `port` over both halves.
    private func startRelay(_ port: Int) -> Bool {
        guard relay.listeningPort == nil || relay.target != port else { return false }
        noteRelay(target: port, failures: relay.start(targetPort: port))
        return true
    }

    private func noteRelay(target: Int, failures: [String]) {
        if failures.isEmpty {
            report(.relayStarted(target: target))
        } else if failures != relayFailures {
            report(.relayNotListening(target: target, failures: failures))
        }
        relayFailures = failures
    }

    package func withdraw(_ reason: DNSEntryReason) {
        step { dropIntent(reason) }
    }

    /// The relay goes too: a program that still asks `127.0.0.1` is refused at once, not left waiting for a forwarder that is gone.
    package func ownerExited(_ pid: pid_t) {
        step {
            guard let intent, intent.owner == pid else { return }
            _ = endRelay(.ownerExited)
        }
    }

    private func dropIntent(_ reason: DNSEntryReason) {
        intent = nil
        resetProbe()
        removeKey(reason)
    }

    /// `start-dns-relay`: the relay without the entry. Returns what failed to listen.
    package func relayOnly(port: Int) -> [String] {
        step {
            relayStopPending = false
            _ = startRelay(port)
            dropIntent(.stopped)
            updateRoute()
            toConduit()
            return relayFailures
        }
    }

    /// After every event of the helper's loop. Until both halves listen there is no entry; under a full tunnel the lookups wait on the
    /// VPN's servers for the next answered probe.
    package func restartDeadRelayHalves() {
        step {
            let (restarted, failures) = relay.restartDeadHalves()
            guard restarted, let target = relay.target else { return }
            noteRelay(target: target, failures: failures)
            updateRoute()
            if intent == nil { toConduit() } else { relay.setMode(.vpn) }
            reconcile()
        }
    }

    /// What a caller hears when `stopRelay` could not end the entry yet.
    package static let stopPendingMessage = "macOS refused to remove Conduit's DNS entry. The helper keeps trying, "
        + "and the relay asks the network's DNS servers until the entry is gone"

    /// `stop-dns-relay`: a key whose cleanup is pending keeps the relay answering until the cleanup completes. True when the relay
    /// stopped now.
    @discardableResult
    package func stopRelay() -> Bool {
        step { endRelay(.relayStopped) }
    }

    private func endRelay(_ reason: DNSEntryReason) -> Bool {
        dropIntent(reason)
        guard cleanupPending else {
            relayStopPending = false
            relay.stop()
            return true
        }
        relay.setMode(.vpn)
        if !relayStopPending { report(.relayStopDeferred(service: route.service)) }
        relayStopPending = true
        return false
    }

    /// Every 10 s while the entry is wanted or while a cleanup is pending.
    package var wantsTicks: Bool { intent != nil || cleanupPending }

    package func tick() {
        step {
            updateRoute()
            if intent != nil { confirm() }
            reconcile()
        }
    }

    /// One probe of Conduit through the relay, and what it means for the relay's mode and the key.
    private func confirm() {
        let probe = relay.probe()
        let unanswered = consumeProgress()
        let verdict = screened(probe.verdict, unanswered: unanswered)
        switch verdict {
        case .answered:
            resetProbe()
            probeOK = true
            lastConfirmed = now()
            toConduit()
        case .refused:
            consecutiveSilent = 0
            consecutiveRefused = min(consecutiveRefused + 1, Self.refusedTicksToWithdraw)
            if consecutiveRefused >= Self.refusedTicksToWithdraw { probeOK = false }
            relay.setMode(.vpn)
            report(.probeMissed(service: route.service, probe: probe, consecutive: consecutiveRefused))
        case .silent:
            consecutiveRefused = 0
            consecutiveSilent = min(consecutiveSilent + 1, Self.silentTicksToWithdraw)
            if consecutiveSilent >= Self.silentTicksToWithdraw { probeOK = false }
            relay.setMode(.vpn)
            report(.probeMissed(service: route.service, probe: probe, consecutive: consecutiveSilent))
        case .notRunning:
            relay.setMode(.vpn)
        case .failed:
            // The helper's own socket failed: no word on the forwarder, so the mode stays, but no confirmation either.
            report(.probeMissed(service: route.service, probe: probe, consecutive: 0))
        }
        lastVerdict = verdict
        if verdict != .answered, probeOK, !confirmedWithinBound { probeOK = false }
    }

    /// After every event of the helper's loop: a key past the bound goes even when no tick has run since.
    package func checkExpiry() {
        step {
            guard published, !confirmedWithinBound else { return }
            updateRoute()
            reconcile()
        }
    }

    /// After any event: publishes, republishes or withdraws the key to match what holds now.
    package func sync() {
        step {
            updateRoute()
            reconcile()
        }
    }

    private func reconcile() {
        if cleanupPending {
            removeKey(pendingReason)
            if cleanupPending { return }
        }
        if let hold = hold() {
            removeKey(hold)
            return
        }
        guard !published || store.ownKeyState() == .absent else { return }
        publishProblem = nil
        switch store.publishOwnKey(Self.ownKey) {
        case .added:
            published = true
            report(.published(service: route.service))
        case .collision:
            published = false
            publishProblem = .publishCollision
            report(.publishCollision(service: route.service))
        case .failed:
            published = false
            publishProblem = .publishFailed
            report(.publishFailed(service: route.service))
        }
    }

    package func status() -> HelperDNSEntryStatus {
        step {
            let reason = published ? nil : hold() ?? publishProblem ?? .publishFailed
            return HelperDNSEntryStatus(published: published, reason: reason?.rawValue)
        }
    }

    /// Each entry point is one step: the watchdog cannot remove the key in the middle of it, and a removal it made since
    /// the last step retires this session's publication before anything reads or touches the key.
    private func step<T>(_ body: () -> T) -> T {
        guard let expiry else { return body() }
        return expiry.step { removedByWatchdog in
            if removedByWatchdog, published {
                published = false
                report(.withdrawn(service: route.service, reason: .targetUnverified))
            }
            let result = body()
            return (result, published ? lastConfirmed.map { $0 &+ Self.unverifiedNanoseconds } : nil)
        }
    }

    private func hold() -> DNSEntryReason? {
        guard intent != nil else { return .stopped }
        if case .withheld(let reason, _) = route { return reason }
        guard relay.listeningPort != nil, !relayStopPending else { return .relayStopped }
        guard probeOK, confirmedWithinBound else {
            switch lastVerdict {
            case .silent: return .targetSilent
            case .refused, nil: return .targetRefused
            default: return .targetUnverified
            }
        }
        return nil
    }

    /// Removes the key only while it is this session's: published, or awaiting a cleanup. A key at the path this session
    /// did not add is never removed. A read that fails is not taken for absence; the removal is tried anyway, and a
    /// refused one closes the session and stays pending until a read shows the key gone.
    private func removeKey(_ reason: DNSEntryReason) {
        guard published || cleanupPending else { return }
        let service = route.service
        let state = store.ownKeyState()
        if state != .absent, !store.removeOwnKey() {
            if !cleanupPending { report(.removalRefused(service: service)) }
            store.closeSession()
            published = false
            if store.ownKeyState() != .absent {
                if !cleanupPending || pendingReason != reason { report(.cleanupPending(service: service, reason: reason)) }
                cleanupPending = true
                pendingReason = reason
                turnToNetwork()
                return
            }
        }
        let shown = cleanupPending ? pendingReason : reason
        published = false
        if cleanupPending {
            cleanupPending = false
            turnToNetwork()
        }
        report(.withdrawn(service: service, reason: shown))
        if relayStopPending {
            relayStopPending = false
            relay.stop()
            report(.relayStoppedAfterCleanup(service: service))
        }
    }

    /// Reads the primary service, and gives the relay a full tunnel's servers to fail over to, or none without one. An unreadable key
    /// keeps the servers last read: only a read that shows them gone or changed replaces them.
    private func updateRoute() {
        let primary = store.primary()
        if case .unreadable(let reason) = primary {
            keepServers(reason: reason)
            route = .withheld(.networkUnreadable, service: route.service)
            return
        }
        if let lastPrimary, lastPrimary != primary { relay.renewServerSockets() }
        lastPrimary = primary
        // Without a VPN's servers a slow answer is no failure, so what went unanswered before the tunnel came does not count under it.
        if route == .direct {
            _ = consumeProgress()
            failing = []
        }
        guard case .fullTunnel(let service) = primary else {
            route = .direct
            turnToNetwork()
            return
        }
        switch store.dns(service: service) {
        case .value(let dns):
            serversUnreadable = false
            var servers: [String] = []
            if case .strings(let listed)? = dns["ServerAddresses"] { servers = DNSEntryValidation.failoverServers(listed) }
            giveServers(servers)
            // Servers that come after Conduit missed probes or lost lookups, or to a key that should be gone, are turned to at once.
            if cleanupPending || consecutiveRefused > 0 || consecutiveSilent > 0 || !failing.isEmpty { relay.setMode(.vpn) }
            let matchesAllNames = dns["SupplementalMatchDomains"].map { $0 == .strings([]) } ?? true
            // Without a usable server the key makes no tunnel, and a request that names none must not match it.
            let tunnel = DNSEntryTunnel(service: service, servers: servers)
            route = tunnel != nil && tunnel == intent?.tunnel && matchesAllNames ? .tunnel(service) : .withheld(.vpnChanged, service: service)
        case .absent:
            serversUnreadable = false
            giveServers([])
            route = .withheld(.vpnChanged, service: service)
        case .unreadable(let reason):
            keepServers(reason: reason)
            route = .withheld(.vpnUnreadable, service: service)
        }
    }

    /// A key that should be gone still names the relay, so its lookups go where they would without it: to the VPN's servers, or without a
    /// full tunnel to the network's own. While the key is wanted, the relay without a full tunnel knows only Conduit.
    private func turnToNetwork() {
        if route == .direct {
            switch cleanupPending ? store.networkServers() : .servers([]) {
            case .servers(let servers):
                serversUnreadable = false
                giveServers(DNSFailoverServers.usable(servers))
            case .unreadable(let reason):
                keepServers(reason: reason)
            }
        }
        if cleanupPending { relay.setMode(.vpn) }
    }

    private func giveServers(_ servers: [String]) {
        serversFrom = lastPrimary
        relay.setFailoverServers(servers)
    }

    /// Keeps what was last read of this primary service. Another network's servers must not see a VPN's names.
    private func keepServers(reason: String) {
        if serversFrom != lastPrimary { giveServers([]) }
        if !serversUnreadable { report(.failoverServersKept(service: route.service, reason: reason)) }
        serversUnreadable = true
    }

    /// What the relay counted since the last read, per half: a half whose latest real query went unanswered is failing,
    /// one whose latest was answered is not. Returns the unanswered queries per half.
    private func consumeProgress() -> [DNSFailoverTransport: Int] {
        var unanswered: [DNSFailoverTransport: Int] = [:]
        for transport in DNSFailoverTransport.allCases {
            let progress = relay.conduitProgress(transport)
            let last = lastProgress[transport] ?? .zero
            lastProgress[transport] = progress
            guard progress.answered != last.answered || progress.unanswered != last.unanswered else { continue }
            unanswered[transport] = progress.unanswered - last.unanswered
            if progress.lastUnanswered { failing.insert(transport) } else { failing.remove(transport) }
        }
        return unanswered
    }

    /// Under a full tunnel a synthetic answer must not hide a forwarder that drops real queries, nor end that failure while the lookups go
    /// to the VPN's servers and Conduit gets none to answer: only the recheck over the failing half can. Without one a lookup can wait on a
    /// slow proxy, so only the probe counts.
    private func screened(
        _ verdict: DNSFailoverProbeOutcome, unanswered: [DNSFailoverTransport: Int]
    ) -> DNSFailoverProbeOutcome {
        if route == .direct { failing = [] }
        guard verdict == .answered, !failing.isEmpty else { return verdict }
        for transport in DNSFailoverTransport.allCases where failing.contains(transport) {
            let recheck = relay.recheck(transport)
            if recheck == .answered {
                failing.remove(transport)
            } else {
                report(.queriesUnanswered(
                    service: route.service, transport: transport, unanswered: unanswered[transport] ?? 0, recheck: recheck
                ))
            }
        }
        return failing.isEmpty ? .answered : .silent
    }

    private var confirmedWithinBound: Bool {
        lastConfirmed.map { now() &- $0 < Self.unverifiedNanoseconds } ?? false
    }

    /// While a cleanup is pending, or Conduit drops real queries, the relay stays on the VPN's servers.
    private func toConduit() {
        if !cleanupPending, failing.isEmpty { relay.setMode(.conduit) }
    }

    private func resetProbe() {
        consecutiveRefused = 0
        consecutiveSilent = 0
    }
}
