// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation

/// A network the user, or the organization through a configuration profile, trusts to answer the upstream proxies'
/// and the PAC file's names (decision 0058). It is recognized by what the network reports: the DNS servers DHCP gave
/// the primary service and, when the entry names any, one of that service's domains.
package struct TrustedNetwork: Codable, Hashable, Identifiable, Sendable {
    package var id: UUID
    package var name: String
    package var enabled: Bool
    /// IP literals, never loopback, each once; 1...`maximumServers`.
    package var dnsServers: [String]
    /// Lowercased, no trailing dot, each once; 0...`maximumDomains`. Empty matches on the servers alone.
    package var domains: [String]

    /// The file keys of one entry, which the runtime file schema reads (`ConfigurationFileSchema`).
    package enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, enabled, dnsServers, domains
    }

    package static let maximumEntries = DomainResourceLimits.trustedNetworks
    package static let maximumServers = DomainResourceLimits.trustedNetworkServers
    package static let maximumDomains = DomainResourceLimits.trustedNetworkDomains

    package init(id: UUID = UUID(), name: String, enabled: Bool = true, dnsServers: [String], domains: [String] = []) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.dnsServers = dnsServers
        self.domains = domains
    }

    /// Why this entry cannot be used, or nil. The configuration boundary and the managed-profile reader share it, so a
    /// profile entry and a typed one obey the same rules.
    package var problem: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "it has no name" }
        if name.utf8.count > DomainResourceLimits.displayText {
            return "its name is longer than \(DomainResourceLimits.displayText) bytes"
        }
        guard (1...Self.maximumServers).contains(dnsServers.count) else {
            return "it must name between 1 and \(Self.maximumServers) DNS servers"
        }
        for (index, server) in dnsServers.enumerated() {
            guard IPAddressSyntax.isLiteral(server) else { return "DNS server \(index + 1) is not an IP address" }
            if VPNDNSOverrideValidation.isLoopback(server) {
                return "DNS server \(index + 1) is a loopback address, which is Conduit's own relay"
            }
            if dnsServers[..<index].contains(server) { return "DNS server \(index + 1) is listed twice" }
        }
        guard domains.count <= Self.maximumDomains else { return "it names more than \(Self.maximumDomains) domains" }
        for (index, domain) in domains.enumerated() {
            if domain != domain.lowercased() || domain.hasSuffix(".") || !DomainNameSyntax.isValid(domain) {
                return "domain \(index + 1) is not a lowercase domain name without a trailing dot"
            }
            if domains[..<index].contains(domain) { return "domain \(index + 1) is listed twice" }
        }
        return nil
    }

    /// An entry that trusts `network` as it reads now, for Settings' Trust current network. Named for the network's
    /// first domain, else its first server; nil when the network reports no server.
    package static func trusting(_ network: NetworkFingerprint) -> TrustedNetwork? {
        guard let first = network.servers.first else { return nil }
        return TrustedNetwork(
            name: network.domains.first ?? "Network \(first)",
            dnsServers: Array(network.servers.prefix(maximumServers)),
            domains: Array(network.domains.prefix(maximumDomains))
        )
    }

    /// The name as an event field carries it: one token, so a `key=value` reader splitting on spaces keeps it whole.
    /// Whitespace and `=` become `_`, and it is cut to 64 characters.
    package var eventName: String {
        String(name.map { $0.isWhitespace || $0 == "=" ? "_" : $0 }.prefix(64))
    }

    /// A domain as an entry stores it: lowercased, with no trailing dot.
    package static func normalizedDomain(_ raw: String) -> String {
        var domain = raw.trimmingCharacters(in: .whitespaces).lowercased()
        while domain.hasSuffix(".") { domain.removeLast() }
        return domain
    }

    /// Whether this entry trusts `network`: it is enabled, the network reports servers and every one is among the
    /// entry's, and, when the entry names domains, the network reports at least one of them.
    package func matches(_ network: NetworkFingerprint) -> Bool {
        enabled && !network.servers.isEmpty && network.servers.allSatisfy(dnsServers.contains)
            && (domains.isEmpty || network.domains.contains(where: domains.contains))
    }
}

/// What the network the Mac is on reports about its DNS: the primary service's servers and domains, from the
/// dynamic store's `State:` key (decisions 0050 and 0058). Validated by the reader.
package struct NetworkFingerprint: Hashable, Sendable, Codable {
    package var servers: [String]
    package var domains: [String]

    package static let none = NetworkFingerprint(servers: [], domains: [])

    package init(servers: [String], domains: [String]) {
        self.servers = servers
        self.domains = domains
    }
}

/// Where a trusted-network entry came from.
package enum TrustedNetworkSource: String, Hashable, Sendable, Codable {
    /// A configuration profile (MDM). Read-only in Settings, never written to `config.json`.
    case managed
    case user
}

/// One entry of the effective list, with its source.
package struct SourcedTrustedNetwork: Hashable, Sendable {
    package var network: TrustedNetwork
    package var source: TrustedNetworkSource

    package init(_ network: TrustedNetwork, source: TrustedNetworkSource) {
        self.network = network
        self.source = source
    }
}

/// What a configuration profile says about trusted networks, after validation. An invalid entry is dropped and
/// counted, never fatal.
package struct ManagedTrustedNetworks: Hashable, Sendable {
    package var entries: [TrustedNetwork]
    package var dropped: Int
    /// `AllowUserTrustedNetworks`; true when the profile does not say.
    package var allowsUserEntries: Bool

    package static let none = ManagedTrustedNetworks(entries: [], dropped: 0, allowsUserEntries: true)

    package init(entries: [TrustedNetwork], dropped: Int, allowsUserEntries: Bool) {
        self.entries = entries
        self.dropped = dropped
        self.allowsUserEntries = allowsUserEntries
    }
}

package enum TrustedNetworks {
    /// The managed entries first, in profile order, then the user's unless the profile forbids them. Entries with a
    /// problem are left out: validation reports them at the boundary, and an unusable entry never trusts anything.
    package static func effective(managed: ManagedTrustedNetworks, user: [TrustedNetwork]) -> [SourcedTrustedNetwork] {
        let users = managed.allowsUserEntries ? user : []
        return managed.entries.filter { $0.problem == nil }.map { SourcedTrustedNetwork($0, source: .managed) }
            + users.filter { $0.problem == nil }.map { SourcedTrustedNetwork($0, source: .user) }
    }

    /// The first entry, in list order, that trusts `network`.
    package static func firstMatch(_ entries: [SourcedTrustedNetwork], network: NetworkFingerprint) -> SourcedTrustedNetwork? {
        entries.first { $0.network.matches(network) }
    }
}

/// What the forwarder reads on each lookup: the network it is on, and the trusted-network entry that network matches.
package struct NetworkTrustState: Hashable, Sendable {
    package var network: NetworkFingerprint
    package var match: SourcedTrustedNetwork?

    package static let none = NetworkTrustState(network: .none, match: nil)

    package init(network: NetworkFingerprint, match: SourcedTrustedNetwork?) {
        self.network = network
        self.match = match
    }
}

/// The network's fingerprint and the entry it matches, as Settings shows them. `.none` in a snapshot written before
/// the field existed.
package struct NetworkTrustDisplay: Hashable, Sendable, Codable {
    package var network: NetworkFingerprint
    /// The matched entry's identity, which Settings looks up in its own lists; never its name, which is display text.
    package var matchedID: UUID?
    package var matchedSource: TrustedNetworkSource?

    package static let none = NetworkTrustDisplay(network: .none, matchedID: nil, matchedSource: nil)

    package init(network: NetworkFingerprint, matchedID: UUID?, matchedSource: TrustedNetworkSource?) {
        self.network = network
        self.matchedID = matchedID
        self.matchedSource = matchedSource
    }

    package init(_ state: NetworkTrustState) {
        self.init(network: state.network, matchedID: state.match?.network.id, matchedSource: state.match?.source)
    }
}
