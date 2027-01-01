// SPDX-License-Identifier: Apache-2.0
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// Looks up the addresses of the upstream proxies and of the PAC file's host inside Conduit (decision 0085), so that no address the
/// network's DNS gave macOS ever receives a sign-in.
///
/// The hosts file answers first, then the longest matching rule, then the forwarder, asked in-process. Without an answer the lookup
/// fails; it never asks macOS instead. Without a forwarder in `use` it is off, and callers ask macOS.
package final class ProxyAddressLookup: Sendable {
    package enum Failure: String, Error, Hashable, Sendable {
        /// Every server asked said that the name does not exist.
        case unknownName = "unknown_name"
        /// Nobody who may answer did.
        case noAnswer = "no_answer"
        case forwarderStopped = "forwarder_stopped"
        /// The network or the rules changed under each attempt.
        case rulesChanging = "rules_changing"
        case overLimit = "over_limit"
    }

    /// Names kept and lookups in flight, each. A kept answer past it replaces the oldest; a new lookup past it fails.
    static let capacity = 64
    static let longestKept: TimeInterval = 60
    /// No further name is tried once a lookup has taken this long.
    private static let budget: TimeAmount = .seconds(10)
    private static let attemptsAcrossChanges = 3
    private static let ruleServerTimeout: TimeAmount = .milliseconds(2000)
    /// A DNS section edit restarts the forwarder; a lookup waits this many steps of 100 ms for it.
    private static let forwarderRestartSteps = 20

    private struct Key: Hashable {
        let name: String
        let family: Int32
    }

    /// Everything an answer depends on. An answer is used only while its context is still the current one.
    private struct Context: Equatable {
        let forwarder: LocalDNSForwarder.ProxyLookupContext
        let system: SystemNameReading
    }

    private struct Answer {
        let addresses: [String]
        let ttl: TimeInterval
    }

    private struct State {
        /// Nil while the lookup is off.
        var forwarder: LocalDNSForwarder?
        var context: Context?
        /// Names the context; a lookup started under an older one is not joined and stores nothing.
        var generation: UInt64 = 0
        var kept: [Key: (addresses: [String], until: Date)] = [:]
        var inFlight: [Key: (generation: UInt64, task: Task<[String], any Error>)] = [:]
    }

    private let system: any SystemNameRules
    private let logger: any LogSink
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let now: @Sendable () -> Date
    private let state = NIOLockedValueBox(State())
    private let failureGate = RuntimeEventRepeatGate()
    private let skippedRuleGate = RuntimeEventRepeatGate()

    package init(
        system: any SystemNameRules,
        logger: any LogSink,
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.system = system
        self.logger = logger
        self.eventSink = eventSink
        self.now = now
    }

    package var isActive: Bool { state.withLockedValue { $0.forwarder != nil } }

    /// Given the forwarder while **Manage system DNS** is on and Conduit runs its DNS, and nil otherwise.
    package func use(_ forwarder: LocalDNSForwarder?) {
        state.withLockedValue { state in
            state.forwarder = forwarder
            state.kept = [:]
        }
    }

    /// `host`'s addresses of `family`, as IP literals; empty when the name exists without one.
    package func addresses(of host: String, family: Int32) async throws -> [String] {
        let key = Key(name: ProxyHostNames.normalize(host), family: family)
        do {
            return try await shared(key)
        } catch let failure as Failure {
            report(failure, name: key.name)
            throw failure
        }
    }

    private func shared(_ key: Key) async throws -> [String] {
        for _ in 0..<Self.attemptsAcrossChanges {
            guard let forwarder = state.withLockedValue({ $0.forwarder }) else { throw Failure.forwarderStopped }
            let context = currentContext(forwarder)
            let task = try state.withLockedValue { state -> Task<[String], any Error> in
                if state.context != context {
                    state.context = context
                    state.generation &+= 1
                    state.kept = [:]
                }
                if let kept = state.kept[key] {
                    if kept.until > now() { return Task { kept.addresses } }
                    state.kept[key] = nil
                }
                if let running = state.inFlight[key], running.generation == state.generation { return running.task }
                guard state.inFlight.count < Self.capacity else { throw Failure.overLimit }
                let generation = state.generation
                let task = Task { [self] in
                    defer { finish(key, generation: generation) }
                    let answer = try await lookUp(key, forwarder)
                    keep(answer, for: key, generation: generation)
                    return answer.addresses
                }
                state.inFlight[key] = (generation, task)
                return task
            }
            let result = await task.result
            // The answer came by rules that no longer hold: ask by the new ones.
            guard currentContext(forwarder) == context else { continue }
            return try result.get()
        }
        throw Failure.rulesChanging
    }

    private func currentContext(_ forwarder: LocalDNSForwarder) -> Context {
        Context(forwarder: forwarder.proxyLookupContext, system: system.read())
    }

    private func finish(_ key: Key, generation: UInt64) {
        state.withLockedValue { state in
            if state.inFlight[key]?.generation == generation { state.inFlight[key] = nil }
        }
    }

    private func keep(_ answer: Answer, for key: Key, generation: UInt64) {
        let seconds = min(answer.ttl, Self.longestKept)
        guard seconds > 0, !answer.addresses.isEmpty else { return }
        state.withLockedValue { state in
            guard state.forwarder != nil, state.generation == generation else { return }
            if state.kept.count >= Self.capacity, let oldest = state.kept.min(by: { $0.value.until < $1.value.until })?.key {
                state.kept[oldest] = nil
            }
            state.kept[key] = (answer.addresses, now().addingTimeInterval(seconds))
        }
    }

    // MARK: - One lookup

    private func lookUp(_ key: Key, _ forwarder: LocalDNSForwarder) async throws -> Answer {
        if let listed = hosts(key.name, family: key.family) { return listed }
        if key.name == "localhost" || key.name.hasSuffix(".localhost") {
            return Answer(addresses: [key.family == AF_INET6 ? "::1" : "127.0.0.1"], ttl: 0)
        }
        try await waitFor(forwarder)
        let began = NIODeadline.now()
        let rules = system.read().rules
        var failure = Failure.unknownName
        var exists = false
        for name in await names(for: key.name, forwarder) where NIODeadline.now() - began < Self.budget {
            if name != key.name, let listed = hosts(name, family: key.family) { return listed }
            let query = DNSWireFormat.buildQuery(
                domain: name, txID: UInt16.random(in: .min ... .max), qtype: key.family == AF_INET6 ? 28 : 1
            )
            guard let reply = await ask(query, for: name, rules: rules, forwarder) else {
                failure = .noAnswer
                continue
            }
            switch DNSWireFormat.extractRCode(from: reply) {
            case 0:
                let found = DNSWireFormat.addresses(in: reply, family: key.family)
                // An empty answer can be a domain above the proxy's real name, so an IPv4 lookup goes on to the next name.
                guard found.addresses.isEmpty, key.family == AF_INET else {
                    return Answer(addresses: found.addresses, ttl: TimeInterval(found.ttl))
                }
                exists = true
            case 3: continue
            default: failure = .noAnswer
            }
        }
        if exists { return Answer(addresses: [], ttl: 0) }
        throw failure
    }

    private func hosts(_ name: String, family: Int32) -> Answer? {
        system.hostsAddresses(for: name).map { listed in
            // Nothing to keep: the file is as quick to read as the reading that guards a kept answer.
            Answer(addresses: listed.filter { $0.contains(":") == (family == AF_INET6) }, ttl: 0)
        }
    }

    private func waitFor(_ forwarder: LocalDNSForwarder) async throws {
        for _ in 0..<Self.forwarderRestartSteps where !forwarder.proxyLookupContext.running {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard forwarder.proxyLookupContext.running else { throw Failure.forwarderStopped }
    }

    /// A name without dots gets the search domains of a VPN or of a trusted network, and no others.
    private func names(for name: String, _ forwarder: LocalDNSForwarder) async -> [String] {
        guard !name.contains(".") else { return [name] }
        return await forwarder.proxySearchDomains().map { "\(name).\($0)" } + [name]
    }

    private func ask(_ query: [UInt8], for name: String, rules: [SystemNameRule], _ forwarder: LocalDNSForwarder) async -> [UInt8]? {
        let own = forwarder.proxyLookupContext.table.rule(matching: name)?.domain
        let candidates = rules.filter { name == $0.domain || name.hasSuffix(".\($0.domain)") }
            .filter { $0.domain.count > own?.count ?? 0 }
            .enumerated().sorted { ($1.element.domain.count, $0.offset) < ($0.element.domain.count, $1.offset) }.map(\.element)
        var silent: String?
        for rule in candidates where silent == nil || silent == rule.domain {
            switch await followed(rule, forwarder) {
            case .servers(let servers):
                for (server, interface) in servers {
                    if let reply = await forwarder.askForProxy(
                        query, server: server.address, port: server.port, interface: interface, timeout: Self.ruleServerTimeout
                    ) { return reply }
                }
                silent = rule.domain
            case .conduit: continue
            case .skipped(let reason): reportSkipped(rule.domain, reason: reason)
            }
        }
        return silent == nil ? await forwarder.resolveForProxy(query) : nil
    }

    private enum Followed {
        case servers([(server: SystemNameRule.Server, interface: String?)])
        /// The rule points at Conduit itself.
        case conduit
        case skipped(String)
    }

    private func followed(_ rule: SystemNameRule, _ forwarder: LocalDNSForwarder) async -> Followed {
        var servers: [(server: SystemNameRule.Server, interface: String?)] = []
        var skipped: String?
        for server in rule.servers where !forwarder.isOwnEndpoint(server.address, port: server.port) {
            switch system.path(to: server.address, interface: rule.interface) {
            case .thisMac: servers.append((server, nil))
            case .tunnel(let interface): servers.append((server, interface))
            case .network(let interface, isPrimary: true):
                if await forwarder.isOnTrustedNetwork() {
                    servers.append((server, interface))
                } else {
                    skipped = "untrusted_network"
                }
            case .network(_, isPrimary: false): skipped = skipped ?? "other_network"
            case .unreachable: skipped = skipped ?? "unreachable"
            }
        }
        if !servers.isEmpty { return .servers(servers) }
        return skipped.map(Followed.skipped) ?? .conduit
    }

    // MARK: - Events

    private func report(_ failure: Failure, name: String) {
        guard let suppressed = failureGate.admit(host: "proxy-host", reason: failure.rawValue) else { return }
        let unreadable = system.read().unreadable
        let missing = unreadable.isEmpty ? "" : " unreadable=\(unreadable.joined(separator: ","))"
        eventSink?(RuntimeEvent(
            kind: .routing, event: "dns.proxy_host_lookup_failed",
            detail: "name=\(name) reason=\(failure.rawValue)\(missing) suppressed=\(suppressed)"
        ))
        logger.log(
            .warning,
            "DNS: no address for the proxy or PAC host \(name) (\(failure.rawValue)). Conduit does not ask macOS instead, because any network could answer there.",
            category: .network
        )
    }

    private func reportSkipped(_ domain: String, reason: String) {
        guard let suppressed = skippedRuleGate.admit(host: domain, reason: reason) else { return }
        eventSink?(RuntimeEvent(
            kind: .routing, event: "dns.proxy_host_rule_skipped",
            detail: "domain=\(domain) reason=\(reason) suppressed=\(suppressed)"
        ))
        logger.log(
            .warning,
            "DNS: another tool's rule for \(domain) was not followed for a proxy's name (\(reason)). If its server is on your organization's network, trust that network under Settings > DNS > Trusted networks.",
            category: .network
        )
    }
}
