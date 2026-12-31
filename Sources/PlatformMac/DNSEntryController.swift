// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import ProxyKernel

/// Asks the helper for the DNS entry (decision 0082) and holds what it answered. One `send` runs at a time; `stop` may run beside one and
/// lands after it on the serial `work` queue.
@RuntimeActor
package final class DNSEntryController {
    package enum State: Hashable, Sendable {
        /// Nothing is asked of the helper.
        case idle
        /// `first` is false when macOS asks another resolver before the entry.
        case published(first: Bool)
        case relayOnly
        /// Nil for a reason this build does not know.
        case withheld(DNSEntryReason?)
        case helperMissing
        case helperOutdated
        case helperRefused
        case failed(String)

        /// Whether the helper said what holds now, so the network settings may be put back.
        package var isAnswer: Bool {
            switch self {
            case .published, .withheld, .helperMissing, .helperOutdated: true
            case .idle, .relayOnly, .helperRefused, .failed: false
            }
        }

        package var isPublished: Bool {
            if case .published = self { return true }
            return false
        }
    }

    /// The full tunnel the helper may still publish the entry for. Its servers stay in use until the helper has said that it let go.
    package enum HeldTunnel: Equatable, Sendable {
        case nothing
        case named(DNSEntryTunnel)
        /// A request that changes the tunnel is out, or its reply never came.
        case unsure

        package init(_ tunnel: DNSEntryTunnel?) {
            self = tunnel.map(HeldTunnel.named) ?? .nothing
        }
    }

    package private(set) var heldTunnel = HeldTunnel.nothing
    package private(set) var state = State.idle {
        didSet {
            if !state.isPublished { publishedService = nil }
            if state != oldValue { onChange() }
        }
    }
    /// The last ask the helper may still hold: sent, and not followed by a stop it confirmed.
    package private(set) var asked: DNSEntryAsk?
    /// Asks and stops that failed in a row.
    package private(set) var consecutiveFailures = 0

    private let client: any PrivilegeClient
    private let work: PlatformWork
    private let resolverOrder: any ResolverOrderReading
    private let emit: @RuntimeActor (RuntimeEvent, LogLevel) -> Void
    private let onChange: @RuntimeActor () -> Void
    private var orderUnreadableReported = false
    private var stopFailureReported = false
    /// The service the entry was last seen published for, `none` without a tunnel; nil while it is not published.
    private var publishedService: String?
    private var issued: UInt64 = 0
    private var settled: UInt64 = 0

    package init(
        client: any PrivilegeClient,
        work: PlatformWork,
        resolverOrder: any ResolverOrderReading,
        emit: @escaping @RuntimeActor (RuntimeEvent, LogLevel) -> Void,
        onChange: @escaping @RuntimeActor () -> Void = {}
    ) {
        self.client = client
        self.work = work
        self.resolverOrder = resolverOrder
        self.emit = emit
        self.onChange = onChange
    }

    /// Whether `ask` says something the helper has not confirmed.
    package func needs(_ ask: DNSEntryAsk) -> Bool {
        guard asked == ask else { return true }
        return switch (ask, state) {
        case (.entry, .published), (.relay, .relayOnly): false
        default: true
        }
    }

    package func send(_ ask: DNSEntryAsk) async {
        asked = ask
        stopFailureReported = false
        if heldTunnel != HeldTunnel(ask.tunnel) { heldTunnel = .unsure }
        switch ask {
        case .entry(let port, let tunnel): await serve(port: port, tunnel: tunnel)
        case .relay(let port): await relayOnly(port: port)
        }
    }

    private func serve(port: Int, tunnel: DNSEntryTunnel?) async {
        let sequence = issue()
        let client = self.client
        let result = await work.run { Result { try client.serveDNS(port: port, tunnel: tunnel) } }
        guard settle(sequence) else { return }
        if case .success = result { heldTunnel = HeldTunnel(tunnel) }
        let service = tunnel?.service ?? "none"
        switch result {
        case .success(.published):
            consecutiveFailures = 0
            if publishedService != service { report("dns.entry_published", "service=\(service)", .notice) }
            publishedService = service
            let first = await isFirst(sequence)
            guard settled == sequence else { return }
            if !first, state != .published(first: false) { report("dns.entry_not_first", "service=\(service)", .warning) }
            state = .published(first: first)
        case .success(.withheld(let reason)):
            consecutiveFailures = 0
            let next = State.withheld(reason)
            if state != next {
                report(state.isPublished ? "dns.entry_withdrawn" : "dns.entry_withheld",
                       "reason=\(reason?.rawValue ?? "unknown") service=\(service)", .notice)
            }
            state = next
        case .success(.helperOutdated):
            heldTunnel = .nothing
            unsupported(.helperOutdated, reason: "helper_outdated")
        case .success(.helperMissing):
            asked = nil
            heldTunnel = .nothing
            unsupported(.helperMissing, reason: "helper_missing")
        case .failure(let error):
            failed("serve", error)
        }
    }

    private func relayOnly(port: Int) async {
        let sequence = issue()
        let result = await execute(.startDNSRelay, [String(port)])
        guard settle(sequence) else { return }
        switch result {
        case .success:
            consecutiveFailures = 0
            heldTunnel = .nothing
            withdrawn(reason: "relay_only")
            state = .relayOnly
        case .failure(let error):
            failed("relay", error)
        }
    }

    /// The relay of an older helper, which knows nothing of the entry: kept for services still on 127.0.0.1, or stopped when `port` is nil.
    package func setOutdatedRelay(port: Int?) async {
        let result = if let port {
            await execute(.startDNSRelay, [String(port)])
        } else {
            await execute(.stopDNSRelay, [])
        }
        guard case .failure(let error) = result else { return }
        report("dns.entry_failed", "operation=outdated_relay reason=\(error.displayDescription)", .warning)
    }

    /// Ends the entry and the relay. `leftover` is for a relay an earlier version may have left running. Returns whether nothing is left:
    /// after a failure `asked` stays for another try, and the helper still ends the entry by itself once the forwarder stops answering or
    /// this process exits.
    @discardableResult
    package func stop(leftover: Bool = false) async -> Bool {
        guard asked != nil || leftover else {
            state = .idle
            return true
        }
        let sequence = issue()
        let result = await execute(.stopDNSRelay, [])
        guard settle(sequence) else { return true }
        withdrawn(reason: "stop")
        state = .idle
        switch result {
        case .success:
            consecutiveFailures = 0
            if issued == sequence { // A later ask is already out, and what the helper then holds is its.
                asked = nil
                heldTunnel = .nothing
            }
            return true
        case .failure(let error):
            consecutiveFailures += 1
            if !stopFailureReported { report("dns.entry_failed", "operation=stop reason=\(error.displayDescription)", .warning) }
            stopFailureReported = true
            return false
        }
    }

    /// The order that puts the entry first is undocumented; this reports it changing. An order that cannot be read counts as first.
    private func isFirst(_ sequence: UInt64) async -> Bool {
        let reader = resolverOrder
        switch await work.run({ reader.firstResolver() }) {
        case .success(let first):
            orderUnreadableReported = false
            return first.nameserver == "127.0.0.1" && first.port ?? HelperConstants.dnsRelayPort == HelperConstants.dnsRelayPort
        case .failure(let error):
            if !orderUnreadableReported, settled == sequence {
                orderUnreadableReported = true
                report("dns.entry_order_unreadable", "reason=\(error.reason)", .warning)
            }
            return state != .published(first: false)
        }
    }

    private func execute(_ operation: PrivilegedOperation, _ values: [String]) async -> Result<Void, any Error> {
        let client = self.client
        return await work.run { Result { try client.execute(operation, values: values) } }
    }

    private func issue() -> UInt64 {
        issued += 1
        return issued
    }

    /// A reply may change state only while no later call has replied, so a late answer never undoes a stop.
    private func settle(_ sequence: UInt64) -> Bool {
        guard sequence > settled else { return false }
        settled = sequence
        return true
    }

    private func unsupported(_ next: State, reason: String) {
        consecutiveFailures = 0
        if state != next { report(state.isPublished ? "dns.entry_withdrawn" : "dns.entry_withheld", "reason=\(reason)", .warning) }
        state = next
    }

    private func withdrawn(reason: String) {
        if state.isPublished { report("dns.entry_withdrawn", "reason=\(reason)", .notice) }
    }

    private func failed(_ operation: String, _ error: any Error) {
        consecutiveFailures += 1
        let next: State = (error as? PrivilegeClientError)?.refusesThisBuild == true ? .helperRefused : .failed(error.displayDescription)
        // Each new failure once; the state holds it until something else is true.
        if state != next { report("dns.entry_failed", "operation=\(operation) reason=\(error.displayDescription)", .warning) }
        state = next
    }

    private func report(_ event: String, _ detail: String, _ level: LogLevel) {
        emit(RuntimeEvent(kind: .health, event: event, detail: detail), level)
    }
}

extension PrivilegeClientError {
    /// The helper's caller pin names another signing identity, which only reinstalling the helper changes.
    package var refusesThisBuild: Bool {
        if case .refused(.unauthorized, let message) = self { return message.hasPrefix(HelperCallerRefusal.messagePrefix) }
        return false
    }
}
