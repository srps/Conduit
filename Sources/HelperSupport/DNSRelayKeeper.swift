// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Darwin
import ProxyKernel

/// The dynamic store's DNS keys, read-only.
package protocol NetworkDNSReading: AnyObject {
    func dns(service: String) -> VPNDNSRead
    func primaryService() -> String?
}

/// The listeners on the system's DNS port; `SystemDNSRelay` is the real one.
package protocol SystemDNSRelaying: AnyObject {
    func serveConduit(port: Int) throws -> String?
    func serveNetwork(conduitPort: Int) -> [String]
    func setNetworkServers(_ servers: [String])
    func renewServerSockets()
    func stop()
    func isListening(_ transport: DNSFailoverTransport) -> Bool
    func status() throws -> DNSRelayStatus
}

extension SystemDNSRelay: SystemDNSRelaying {}

package enum DNSRelayOutcome: Equatable, Sendable {
    package enum FallbackReason: String, Equatable, Sendable {
        case ownerExited = "owner_exited"
        /// The helper started, and the Conduit its record names no longer runs.
        case ownerGoneAtStart = "owner_gone_at_start"
    }

    package enum ServerSource: String, Equatable, Sendable {
        case network
        /// Set by hand before Conduit; the network names none.
        case manual
        case none
    }

    case serving(port: Int)
    /// The helper restarted under a Conduit that still runs.
    case resumed(port: Int)
    case fallback(reason: FallbackReason, servers: Int, source: ServerSource)
    case fallbackServersChanged(servers: Int, source: ServerSource)
    /// The relay keeps the servers it last read.
    case fallbackServersKept(String)
    case stopped
    case listenFailed(String)
    /// The relay works, but its owner's exit will not bring the fallback.
    case ownerUnwatched(String)
    case recordUnusable(String)
    case recordNotSaved(String)
    case recordNotRemoved(String)

    package var logLine: String {
        let prefix = "dns-relay"
        switch self {
        case .serving(let port): return "\(prefix) serving 127.0.0.1:53 -> 127.0.0.1:\(port)"
        case .resumed(let port): return "\(prefix) resumed 127.0.0.1:53 -> 127.0.0.1:\(port); Conduit still runs"
        case .fallback(let reason, let servers, let source):
            return "\(prefix) fallback reason=\(reason.rawValue) servers=\(servers) source=\(source.rawValue)"
        case .fallbackServersChanged(let servers, let source):
            return "\(prefix) fallback_servers_changed servers=\(servers) source=\(source.rawValue)"
        case .fallbackServersKept(let why):
            return "\(prefix) fallback_servers_kept reason=\"\(HelperAudit.bounded(why))\""
        case .stopped: return "\(prefix) stopped"
        case .listenFailed(let why): return "\(prefix) listen_failed error=\"\(HelperAudit.bounded(why))\""
        case .ownerUnwatched(let why):
            return "\(prefix) owner_unwatched reason=\"\(HelperAudit.bounded(why))\"; DNS will not fall back if Conduit dies"
        case .recordUnusable(let why): return "\(prefix) record_unusable reason=\"\(HelperAudit.bounded(why))\"; the relay waits for Conduit"
        case .recordNotSaved(let why):
            return "\(prefix) record_not_saved reason=\"\(HelperAudit.bounded(why))\"; DNS will not fall back after a restart of the helper"
        case .recordNotRemoved(let why): return "\(prefix) record_not_removed reason=\"\(HelperAudit.bounded(why))\""
        }
    }

    package var isFailure: Bool {
        switch self {
        case .listenFailed, .ownerUnwatched, .recordUnusable, .recordNotSaved, .recordNotRemoved, .fallbackServersKept: true
        case .serving, .resumed, .fallback, .fallbackServersChanged, .stopped: false
        }
    }
}

/// Keeps port 53 answering for as long as the relay is wanted (decision 0077): through Conduit while the Conduit that
/// started it runs, and through the network's own DNS servers once it is gone. It writes no setting.
///
/// Single-threaded by contract: the helper calls it from its one loop, and `FakeMachine` from under a lock.
package final class DNSRelayKeeper {
    private enum State {
        case stopped
        /// `watch` is the pid whose exit brings the fallback; nil when it cannot be watched.
        case conduit(DNSRelayRecord, watch: pid_t?)
        case fallback(DNSRelayRecord)
    }

    private struct Servers: Equatable {
        var addresses: [String]
        var source: DNSRelayOutcome.ServerSource
    }

    private let relay: any SystemDNSRelaying
    private let store: any NetworkDNSReading
    private let file: any DNSRelayRecordStoring
    private let identify: (pid_t) -> ProcessIdentity?
    private let report: (DNSRelayOutcome) -> Void
    private var state = State.stopped
    /// What the file holds, so a start that changes nothing writes nothing. Nil also when it is not known.
    private var saved: DNSRelayRecord?
    private var servers = Servers(addresses: [], source: .none)
    private var serversUnreadable = false
    private var listenFailure: String?

    package init(
        relay: any SystemDNSRelaying,
        store: any NetworkDNSReading,
        file: any DNSRelayRecordStoring,
        identify: @escaping (pid_t) -> ProcessIdentity? = ProcessIdentity.running,
        report: @escaping (DNSRelayOutcome) -> Void
    ) {
        self.relay = relay
        self.store = store
        self.file = file
        self.identify = identify
        self.report = report
    }

    /// The process to watch, whose exit goes to `ownerExited`.
    package var owner: pid_t? {
        if case .conduit(_, let watch) = state { watch } else { nil }
    }

    /// The port the relay sends lookups to, while they go to Conduit.
    package var conduitPort: Int? {
        if case .conduit(let record, _) = state { record.port } else { nil }
    }

    /// `start-dns-relay`, from `caller`. It takes the relay over from an earlier owner, and from the fallback.
    package func start(_ start: HelperDNSRelayStart, caller: pid_t?) throws {
        let record = DNSRelayRecord(start, owner: caller.flatMap(identify))
        let wanted = if case .stopped = state { false } else { true }
        let changed = conduitPort != start.port || !relay.isListening(.udp)
        do {
            let tcpFailure = try relay.serveConduit(port: start.port)
            noteListening(tcpFailure.map { "tcp: \($0)" })
        } catch {
            // Services may already name a relay that was wanted before, so the caller's exit must still bring the fallback.
            if wanted { adopt(record, caller: caller) }
            throw error
        }
        adopt(record, caller: caller)
        if changed { report(.serving(port: start.port)) }
    }

    private func adopt(_ record: DNSRelayRecord, caller: pid_t?) {
        state = .conduit(record, watch: caller)
        if caller == nil { report(.ownerUnwatched("the caller's pid is unknown")) }
        guard saved != record else { return }
        do {
            try file.save(record)
            saved = record
        } catch {
            saved = nil
            report(.recordNotSaved(error.localizedDescription))
        }
    }

    /// `stop-dns-relay`. Also removes a record this helper could not use.
    package func stop() {
        relay.stop()
        if case .stopped = state {} else { report(.stopped) }
        state = .stopped
        saved = nil
        listenFailure = nil
        do { try file.remove() } catch { report(.recordNotRemoved(error.localizedDescription)) }
    }

    /// Once, when the helper starts: at boot, after a crash, or after an install. A record says the relay is still wanted.
    package func resume() {
        switch file.load() {
        case .none:
            return
        case .unusable(let why):
            report(.recordUnusable(why))
        case .record(let record):
            saved = record
            guard let owner = record.owner, identify(owner.pid) == owner else {
                fallBack(record, .ownerGoneAtStart)
                return
            }
            state = .conduit(record, watch: owner.pid)
            do {
                let tcpFailure = try relay.serveConduit(port: record.port)
                noteListening(tcpFailure.map { "tcp: \($0)" })
                report(.resumed(port: record.port))
            } catch {
                // Conduit's health check starts the relay again.
                noteListening("udp: \(error.localizedDescription)")
            }
        }
    }

    package func ownerExited(_ pid: pid_t) {
        guard case .conduit(let record, watch: pid) = state else { return }
        fallBack(record, .ownerExited)
    }

    package func ownerUnwatched(_ why: String) {
        guard case .conduit(let record, watch: _?) = state else { return }
        state = .conduit(record, watch: nil)
        report(.ownerUnwatched(why))
    }

    private func fallBack(_ record: DNSRelayRecord, _ reason: DNSRelayOutcome.FallbackReason) {
        state = .fallback(record)
        servers = Servers(addresses: [], source: .none)
        serversUnreadable = false
        readServers(record)
        let failures = relay.serveNetwork(conduitPort: record.port)
        report(.fallback(reason: reason, servers: servers.addresses.count, source: servers.source))
        noteListening(failures.isEmpty ? nil : failures.joined(separator: "; "))
    }

    /// The store told of a change: another network, other servers, or the same network again with another address.
    package func networkChanged() {
        guard case .fallback(let record) = state else { return }
        followServers(record)
        relay.renewServerSockets()
    }

    private func followServers(_ record: DNSRelayRecord) {
        let before = servers
        readServers(record)
        if servers != before { report(.fallbackServersChanged(servers: servers.addresses.count, source: servers.source)) }
    }

    /// Only the fallback needs ticks: it has no Conduit to start a lost listener again, or to notice a store that could not be read.
    package var wantsTicks: Bool {
        if case .fallback = state { true } else { false }
    }

    package func tick() {
        guard case .fallback(let record) = state else { return }
        followServers(record)
        guard !(relay.isListening(.udp) && relay.isListening(.tcp)) else { return }
        let failures = relay.serveNetwork(conduitPort: record.port)
        noteListening(failures.isEmpty ? nil : failures.joined(separator: "; "))
    }

    package func status() throws -> HelperDNSRelayStatus {
        let tcpListening = relay.isListening(.tcp)
        switch try relay.status() {
        case .notRunning:
            return HelperDNSRelayStatus(listening: false, targetPort: nil, target: .notRunning, tcpListening: tcpListening)
        case .relaying(let port, let verdict):
            let target: HelperDNSRelayStatus.Target = switch verdict {
            case .refused: .refused
            case .answered: .answered
            case .silent: .silent
            }
            return HelperDNSRelayStatus(listening: true, targetPort: port, target: target, tcpListening: tcpListening)
        }
    }

    /// The primary service's own servers, or those set by hand when it names none. A failed read keeps the last ones.
    private func readServers(_ record: DNSRelayRecord) {
        let wasUnreadable = serversUnreadable
        serversUnreadable = false
        var network: [String] = []
        if let primary = store.primaryService() {
            switch store.dns(service: primary) {
            case .value(let dns):
                if case .strings(let listed)? = dns["ServerAddresses"] { network = VPNDNSOverrideValidation.failoverServers(listed) }
            case .absent:
                break
            case .unreadable(let why):
                serversUnreadable = true
                if !wasUnreadable { report(.fallbackServersKept(why)) }
                guard servers.addresses.isEmpty else { return }
            }
        }
        if !network.isEmpty {
            servers = Servers(addresses: network, source: .network)
        } else {
            servers = Servers(addresses: record.manualServers, source: record.manualServers.isEmpty ? .none : .manual)
        }
        relay.setNetworkServers(servers.addresses)
    }

    /// Each failure is reported once, and not again on every tick that meets it.
    private func noteListening(_ failure: String?) {
        if let failure, failure != listenFailure { report(.listenFailed(failure)) }
        listenFailure = failure
    }
}
