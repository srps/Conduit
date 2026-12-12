// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation

/// A network the user, or the organization through a configuration profile or its Cisco Secure Client profile, trusts
/// to answer the upstream proxies' and the PAC file's names (decision 0058). It is recognized by what the network
/// reports: the DNS servers DHCP gave the primary service and, when the entry names any, one of that service's domains.
/// An entry with an HTTPS probe is trusted only once the probe also passes.
package struct TrustedNetwork: Codable, Hashable, Identifiable, Sendable {
    package var id: UUID
    package var name: String
    package var enabled: Bool
    /// IP literals, never loopback, each once; 1...`maximumServers`, or 0... for an imported entry that names a domain.
    package var dnsServers: [String]
    /// Lowercased, no trailing dot, each once, a name or a `*.` suffix pattern; 0...`maximumDomains`. Empty matches on
    /// the servers alone.
    package var domains: [String]
    /// A direct TLS check the entry also requires (decision 0058 item 9). Nil: the fingerprint alone decides.
    package var httpsProbe: TrustedNetworkProbe?

    /// The file keys of one entry, which the runtime file schema reads (`ConfigurationFileSchema`).
    package enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, enabled, dnsServers, domains, httpsProbe
    }

    package static let maximumEntries = DomainResourceLimits.trustedNetworks
    package static let maximumServers = DomainResourceLimits.trustedNetworkServers
    package static let maximumDomains = DomainResourceLimits.trustedNetworkDomains

    package init(
        id: UUID = UUID(), name: String, enabled: Bool = true, dnsServers: [String], domains: [String] = [],
        httpsProbe: TrustedNetworkProbe? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.dnsServers = dnsServers
        self.domains = domains
        self.httpsProbe = httpsProbe
    }

    /// Why a user's or a profile's entry cannot be used, or nil.
    package var problem: String? { problem(as: .user) }

    /// Why this entry cannot be used as an entry from `source`, or nil. The configuration boundary, the managed-profile
    /// reader and the Cisco import share it, so every entry obeys the same rules. Only an imported entry may name no
    /// server: Cisco Secure Client lets a profile match on domains alone, so it needs a domain or a server.
    package func problem(as source: TrustedNetworkSource) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "it has no name" }
        if name.utf8.count > DomainResourceLimits.displayText {
            return "its name is longer than \(DomainResourceLimits.displayText) bytes"
        }
        switch source {
        case .managed, .user:
            guard (1...Self.maximumServers).contains(dnsServers.count) else {
                return "it must name between 1 and \(Self.maximumServers) DNS servers"
            }
        case .cisco:
            guard dnsServers.count <= Self.maximumServers else {
                return "it names more than \(Self.maximumServers) DNS servers"
            }
            guard !dnsServers.isEmpty || !domains.isEmpty else { return "it names no DNS server and no domain" }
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
            if !Self.isDomainPattern(domain) {
                return "domain \(index + 1) is not a lowercase domain name, or * and one, without a trailing dot"
            }
            if domains[..<index].contains(domain) { return "domain \(index + 1) is listed twice" }
        }
        if let problem = httpsProbe?.problem { return "its HTTPS probe \(problem)" }
        return nil
    }

    /// A lowercase domain name with no trailing dot, or a leading `*` and one, as Cisco Secure Client writes its
    /// trusted DNS domains: `*.corp.example` (a name under the suffix) or `*corp.example` (a name ending in the text).
    package static func isDomainPattern(_ domain: String) -> Bool {
        var name = Substring(domain)
        if name.hasPrefix("*") {
            name = name.dropFirst()
            if name.hasPrefix(".") { name = name.dropFirst() }
        }
        return name == name.lowercased() && !name.hasSuffix(".") && DomainNameSyntax.isValid(String(name))
    }

    /// Whether the network's `domain` is `pattern`, or, for a pattern with a leading `*`, ends in the rest of it, as
    /// Cisco Secure Client matches: `*.suffix` is a name under the suffix and never the suffix itself, as in DNS, while
    /// `*text` is any name whose text ends in `text`, the text itself included.
    static func domain(_ domain: String, matches pattern: String) -> Bool {
        pattern.hasPrefix("*") ? domain.hasSuffix(pattern.dropFirst()) : domain == pattern
    }

    /// The name Trust current network gives a network that reports no DNS domain.
    package static let unnamed = "Network without a DNS domain"

    /// An entry that trusts `network` as it reads now, for Settings' Trust current network. Named for the network's
    /// first domain, else a fixed name: the name reaches events and the log, which never carry a server address.
    /// Nil when the network reports no server.
    package static func trusting(_ network: NetworkFingerprint) -> TrustedNetwork? {
        guard !network.servers.isEmpty else { return nil }
        return TrustedNetwork(
            name: network.domains.first ?? Self.unnamed,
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

    /// Whether this entry's fingerprint matches `network`: it is enabled, the network reports servers, every one is
    /// among the entry's when the entry names servers, and, when the entry names domains, the network reports one of
    /// them. An entry that names both needs both, as Cisco Secure Client's trusted network detection does. An HTTPS
    /// probe is a further condition, which `TrustedNetworks.evaluate` applies.
    package func matches(_ network: NetworkFingerprint) -> Bool {
        enabled && !network.servers.isEmpty
            && (dnsServers.isEmpty || network.servers.allSatisfy(dnsServers.contains))
            && (domains.isEmpty || network.domains.contains { name in domains.contains { Self.domain(name, matches: $0) } })
    }
}

/// A direct TLS connection an entry also requires before it trusts a network (decision 0058 item 9): the host,
/// resolved through the network's own DNS servers, must present a leaf certificate whose SHA-256 is one of the pins.
/// Chain trust is not consulted and no HTTP request is sent.
package struct TrustedNetworkProbe: Codable, Hashable, Sendable {
    /// A domain name or an IP literal.
    package var host: String
    package var port: Int
    /// Lowercase hex SHA-256 digests of the leaf certificate's DER bytes, each once; 1...`maximumPins`.
    package var certificateSHA256: [String]

    package enum CodingKeys: String, CodingKey, CaseIterable {
        case host, port, certificateSHA256
    }

    package static let defaultPort = 443
    /// How long one probe may take, resolution included.
    package static let deadline: Duration = .seconds(3)
    package static let maximumPins = DomainResourceLimits.trustedNetworkProbePins

    package init(host: String, port: Int = TrustedNetworkProbe.defaultPort, certificateSHA256: [String]) {
        self.host = host
        self.port = port
        self.certificateSHA256 = certificateSHA256
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? Self.defaultPort
        certificateSHA256 = try c.decode([String].self, forKey: .certificateSHA256)
    }

    /// Why this probe cannot run, or nil, phrased to follow "its HTTPS probe".
    package var problem: String? {
        let isLiteral = IPAddressSyntax.isLiteral(host)
        if !isLiteral, host != host.lowercased() || host.hasSuffix(".") || !DomainNameSyntax.isValid(host) {
            return "host is not a lowercase domain name or an IP address"
        }
        guard (1...65_535).contains(port) else { return "port is not between 1 and 65535" }
        guard (1...Self.maximumPins).contains(certificateSHA256.count) else {
            return "must name between 1 and \(Self.maximumPins) certificate SHA-256 hashes"
        }
        for (index, pin) in certificateSHA256.enumerated() {
            guard Self.isPin(pin) else { return "hash \(index + 1) is not 64 lowercase hex digits" }
            if certificateSHA256[..<index].contains(pin) { return "hash \(index + 1) is listed twice" }
        }
        return nil
    }

    static func isPin(_ pin: String) -> Bool {
        pin.utf8.count == 64 && pin.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// A pin as an entry stores it: lowercased, with the spaces and colons a certificate viewer shows removed.
    package static func normalizedPin(_ raw: String) -> String {
        String(raw.lowercased().filter { !$0.isWhitespace && $0 != ":" })
    }
}

/// How one probe ended. The raw values are the `network.trust_probe` event's `outcome=`.
package enum TrustedNetworkProbeOutcome: String, Hashable, Sendable, Codable {
    /// The host presented a pinned leaf certificate.
    case passed
    /// The TLS handshake reached the certificate, and its SHA-256 is not a pin.
    case pinMismatch = "pin_mismatch"
    /// The name did not resolve through the network's servers, or the connection failed before a certificate.
    case unreachable
    /// No outcome within the probe's deadline.
    case timeout
}

/// One probe to run: the entry's probe, and the network's servers to resolve its host through.
package struct TrustedNetworkProbeRequest: Hashable, Sendable {
    package var probe: TrustedNetworkProbe
    package var resolvers: [String]

    package init(probe: TrustedNetworkProbe, resolvers: [String]) {
        self.probe = probe
        self.resolvers = resolvers
    }
}

/// Runs a pinned HTTPS probe (decision 0058 item 9). `PlatformMac` implements it with a direct TLS connection; the
/// kernel never touches the network for it.
package protocol TrustedNetworkProbing: Sendable {
    /// The outcome within about `TrustedNetworkProbe.deadline`. Never throws: every failure is an outcome.
    func probe(_ request: TrustedNetworkProbeRequest) async -> TrustedNetworkProbeOutcome
}


/// What the network the Mac is on reports about its DNS: the primary service's servers and domains, from the
/// dynamic store's `State:` key (decisions 0050 and 0058). Validated by the reader.
package struct NetworkFingerprint: Hashable, Sendable, Codable {
    package var servers: [String]
    package var domains: [String]

    /// The file keys of one dismissed network (`dns.dismissedNetworks`), which the runtime file schema reads.
    package enum CodingKeys: String, CodingKey, CaseIterable {
        case servers, domains
    }

    package static let none = NetworkFingerprint(servers: [], domains: [])

    package init(servers: [String], domains: [String]) {
        self.servers = servers
        self.domains = domains
    }

    /// The same servers and domains, in any order: what the trust prompt's dismissed list compares.
    package func isSameNetwork(as other: NetworkFingerprint) -> Bool {
        Set(servers) == Set(other.servers) && Set(domains) == Set(other.domains)
    }

    /// Whether one of the network's DNS domains is in the same organization's domain as `host` (decision 0058 item 11):
    /// what makes a network worth offering for trust. A home router names no domain, or one of its own, while the
    /// proxies' names often resolve in public DNS, so an answer for one says nothing about whose network this is.
    package func namesTheOrganization(of host: String) -> Bool {
        guard let organization = Self.organizationDomain(of: host) else { return false }
        return domains.contains { Self.organizationDomain(of: $0) == organization }
    }

    /// The last two labels of `name`, or three under a country code's generic second level (`corp.co.uk`, not
    /// `co.uk`). An approximation of the registrable domain that needs no public-suffix list. Nil for a single label.
    package static func organizationDomain(of name: String) -> String? {
        let trimmed = name.hasSuffix(".") ? String(name.dropLast()) : name
        let labels = trimmed.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, !labels.contains(where: \.isEmpty) else { return nil }
        let underCountryGeneric = labels.count >= 3 && labels[labels.count - 1].count == 2
            && countryGenericLabels.contains(String(labels[labels.count - 2]))
        let kept = underCountryGeneric ? 3 : 2
        guard labels.count >= kept else { return nil }
        return labels.suffix(kept).joined(separator: ".")
    }

    private static let countryGenericLabels: Set<String> = ["ac", "co", "com", "edu", "gov", "net", "ne", "or", "org"]
}

/// Where a trusted-network entry came from. The raw values are the events' `source=`.
package enum TrustedNetworkSource: String, Hashable, Sendable, Codable {
    /// A configuration profile (MDM). Read-only in Settings, never written to `config.json`.
    case managed
    /// Cisco Secure Client's trusted network detection, read from its VPN profiles (decision 0058 item 10). Read-only,
    /// never written to `config.json`, and trusted only through a passing HTTPS probe.
    case cisco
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
    /// `ImportCiscoTrustedNetworks`; nil when the profile does not say, and then `dns.importCiscoTrustedNetworks` decides.
    package var importsCisco: Bool?
    /// `TrustedNetworkDNSFirstAfterWake`; nil when the profile does not say, and then
    /// `dns.trustedNetworkDNSFirstAfterWake` decides (decision 0058 item 12).
    package var dnsFirstAfterWake: Bool?

    package static let none = ManagedTrustedNetworks(entries: [], dropped: 0, allowsUserEntries: true)

    package init(
        entries: [TrustedNetwork], dropped: Int, allowsUserEntries: Bool, importsCisco: Bool? = nil,
        dnsFirstAfterWake: Bool? = nil
    ) {
        self.entries = entries
        self.dropped = dropped
        self.allowsUserEntries = allowsUserEntries
        self.importsCisco = importsCisco
        self.dnsFirstAfterWake = dnsFirstAfterWake
    }
}

/// What Cisco Secure Client's VPN profiles say about trusted networks, after validation (decision 0058 item 10). One
/// entry per profile that names any trusted-network setting; an entry that breaks a rule is dropped and counted.
package struct ImportedTrustedNetworks: Hashable, Sendable {
    package var entries: [TrustedNetwork]
    /// The profile files read.
    package var profiles: Int
    package var dropped: Int
    /// Domains and DNS servers left out of entries that were kept, because the validator refuses them. One is left out
    /// only while another of its kind remains, so it narrows what the entry matches and never widens it.
    package var droppedValues: Int
    /// Why the first profile or value was left out, by position only (`TrustedNetwork.problem`); never a value.
    package var firstProblem: String?

    package static let none = ImportedTrustedNetworks(entries: [], profiles: 0, dropped: 0)

    package init(
        entries: [TrustedNetwork], profiles: Int, dropped: Int, droppedValues: Int = 0, firstProblem: String? = nil
    ) {
        self.entries = entries
        self.profiles = profiles
        self.dropped = dropped
        self.droppedValues = droppedValues
        self.firstProblem = firstProblem
    }
}

/// Identifies one probe result: the entry and the probe it ran. An edit to the probe makes it a new key.
package struct TrustedNetworkProbeKey: Hashable, Sendable {
    package var entryID: UUID
    package var source: TrustedNetworkSource
    package var probe: TrustedNetworkProbe

    package init(entryID: UUID, source: TrustedNetworkSource, probe: TrustedNetworkProbe) {
        self.entryID = entryID
        self.source = source
        self.probe = probe
    }
}

extension SourcedTrustedNetwork {
    /// The key of this entry's probe result, nil when it has no probe.
    package var probeKey: TrustedNetworkProbeKey? {
        network.httpsProbe.map { TrustedNetworkProbeKey(entryID: network.id, source: source, probe: $0) }
    }
}

/// What the effective list makes of the current network, given the probe outcomes on it.
package struct NetworkTrustEvaluation: Hashable, Sendable {
    /// The first entry that trusts the network: its fingerprint matches and, if it has a probe, the probe passed.
    package var match: SourcedTrustedNetwork?
    /// Entries before the match whose fingerprint matches and whose probe has no outcome on this network yet.
    package var probesDue: [SourcedTrustedNetwork]
    /// An imported entry without a pin matches. It never trusts; the trust prompt mentions it.
    package var importedUnpinnedMatch: Bool

    package static let none = NetworkTrustEvaluation(match: nil, probesDue: [], importedUnpinnedMatch: false)

    package init(match: SourcedTrustedNetwork?, probesDue: [SourcedTrustedNetwork], importedUnpinnedMatch: Bool) {
        self.match = match
        self.probesDue = probesDue
        self.importedUnpinnedMatch = importedUnpinnedMatch
    }
}

package enum TrustedNetworks {
    /// The managed entries first, in profile order, then the imported ones, then the user's unless the profile forbids
    /// them. Entries with a problem are left out: validation reports them at the boundary, and an unusable entry never
    /// trusts anything.
    package static func effective(
        managed: ManagedTrustedNetworks, imported: ImportedTrustedNetworks = .none, user: [TrustedNetwork]
    ) -> [SourcedTrustedNetwork] {
        let users = managed.allowsUserEntries ? user : []
        return managed.entries.filter { $0.problem(as: .managed) == nil }.map { SourcedTrustedNetwork($0, source: .managed) }
            + imported.entries.filter { $0.problem(as: .cisco) == nil }.map { SourcedTrustedNetwork($0, source: .cisco) }
            + users.filter { $0.problem(as: .user) == nil }.map { SourcedTrustedNetwork($0, source: .user) }
    }

    /// Walks `entries` in order and stops at the first that trusts `network`. An entry with a probe trusts only when
    /// its probe passed on this network; one that has no outcome yet is due, and one that failed is passed over. An
    /// imported entry without a pin never trusts (goal 3: automatic trust only from an authenticated signal).
    package static func evaluate(
        _ entries: [SourcedTrustedNetwork], network: NetworkFingerprint,
        probes: [TrustedNetworkProbeKey: TrustedNetworkProbeOutcome]
    ) -> NetworkTrustEvaluation {
        var evaluation = NetworkTrustEvaluation.none
        for entry in entries where entry.network.matches(network) {
            guard let key = entry.probeKey else {
                if entry.source == .cisco {
                    evaluation.importedUnpinnedMatch = true
                    continue
                }
                evaluation.match = entry
                return evaluation
            }
            switch probes[key] {
            case .passed?:
                evaluation.match = entry
                return evaluation
            case nil:
                evaluation.probesDue.append(entry)
            case .pinMismatch?, .unreachable?, .timeout?:
                continue
            }
        }
        return evaluation
    }

    /// `network` added to the trust prompt's dismissed list, once, the oldest dropped past `DomainResourceLimits.dismissedNetworks`.
    package static func dismissing(_ network: NetworkFingerprint, in list: [NetworkFingerprint]) -> [NetworkFingerprint] {
        let kept = list.filter { !$0.isSameNetwork(as: network) } + [network]
        return Array(kept.suffix(DomainResourceLimits.dismissedNetworks))
    }
}

/// What the forwarder reads on each lookup: the network it is on, the trusted-network entry that network matches, and
/// a configuration profile's `TrustedNetworkDNSFirstAfterWake`, which wins over the configuration's setting.
package struct NetworkTrustState: Hashable, Sendable {
    package var network: NetworkFingerprint
    package var match: SourcedTrustedNetwork?
    /// nil when no profile sets it; the forwarder then reads `dns.trustedNetworkDNSFirstAfterWake` (decision 0058 item 12).
    package var managedDNSFirstAfterWake: Bool?

    package static let none = NetworkTrustState(network: .none, match: nil)

    package init(network: NetworkFingerprint, match: SourcedTrustedNetwork?, managedDNSFirstAfterWake: Bool? = nil) {
        self.network = network
        self.match = match
        self.managedDNSFirstAfterWake = managedDNSFirstAfterWake
    }

    /// Whether a public name goes to the matched network's DNS first in the recovery window: the profile's word, else the setting.
    package func asksNetworkFirstAfterWake(setting: Bool) -> Bool {
        managedDNSFirstAfterWake ?? setting
    }
}

/// The network's fingerprint and the entry it matches, as Settings and the trust prompt show them. `.none` in a
/// snapshot written before the field existed.
package struct NetworkTrustDisplay: Hashable, Sendable, Codable {
    package var network: NetworkFingerprint
    /// The matched entry's identity, which Settings looks up in its own lists; never its name, which is display text.
    package var matchedID: UUID?
    package var matchedSource: TrustedNetworkSource?
    /// The trust prompt is up for this network: its DNS server answered for a proxy's name (decision 0058 item 11).
    package var suggested: Bool
    /// An imported Cisco Secure Client entry without a pin matches this network.
    package var importedUnpinnedMatch: Bool

    private enum CodingKeys: String, CodingKey {
        case network, matchedID, matchedSource, suggested, importedUnpinnedMatch
    }

    package static let none = NetworkTrustDisplay(network: .none, matchedID: nil, matchedSource: nil)

    package init(
        network: NetworkFingerprint, matchedID: UUID?, matchedSource: TrustedNetworkSource?, suggested: Bool = false,
        importedUnpinnedMatch: Bool = false
    ) {
        self.network = network
        self.matchedID = matchedID
        self.matchedSource = matchedSource
        self.suggested = suggested
        self.importedUnpinnedMatch = importedUnpinnedMatch
    }

    package init(_ state: NetworkTrustState, suggested: Bool = false, importedUnpinnedMatch: Bool = false) {
        self.init(
            network: state.network, matchedID: state.match?.network.id, matchedSource: state.match?.source,
            suggested: suggested, importedUnpinnedMatch: importedUnpinnedMatch
        )
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        network = try c.decode(NetworkFingerprint.self, forKey: .network)
        matchedID = try c.decodeIfPresent(UUID.self, forKey: .matchedID)
        matchedSource = try c.decodeIfPresent(TrustedNetworkSource.self, forKey: .matchedSource)
        suggested = try c.decodeIfPresent(Bool.self, forKey: .suggested) ?? false
        importedUnpinnedMatch = try c.decodeIfPresent(Bool.self, forKey: .importedUnpinnedMatch) ?? false
    }
}
