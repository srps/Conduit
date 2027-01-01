// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import ProxyKernel
import SystemConfiguration

/// The hosts file, the files of `resolver(5)` and the network services' match domains, read from this Mac (decision 0085). Read-only.
package final class MachineNameRules: SystemNameRules, @unchecked Sendable {
    /// The dynamic store's keys that match the patterns, or nil when it cannot be read.
    package typealias StoreReader = @Sendable (_ patterns: [String]) -> [String: Any]?

    /// As many name servers as `resolver(5)` takes from one file.
    private static let fileServerLimit = 3
    private static let maximumResolverFiles = 256
    private static let maximumResolverFileBytes = 64 * 1024
    private static let maximumHostsBytes = 16 * 1024 * 1024
    private static let keptHostsNames = 64

    private struct State {
        var files: [String: (version: String, rule: SystemNameRule?, order: Int)] = [:]
        var hostsVersion: String?
        var hosts: [String: [String]?] = [:]
    }

    private let hostsFile: String
    private let resolverDirectory: String
    private let readStore: StoreReader
    private let routeInterface: @Sendable (String) -> String?
    private let state = NIOLockedValueBox(State())

    package init(
        hostsFile: String = "/etc/hosts",
        resolverDirectory: String = "/etc/resolver",
        readStore: @escaping StoreReader = DynamicStoreSession().reader,
        routeInterface: @escaping @Sendable (String) -> String? = { SystemSocketPaths.interface(toward: $0) }
    ) {
        self.hostsFile = hostsFile
        self.resolverDirectory = resolverDirectory
        self.readStore = readStore
        self.routeInterface = routeInterface
    }

    package func read() -> SystemNameReading {
        var unreadable: [String] = []
        var found = resolverFiles(&unreadable)
        var searchDomains: [String] = []
        if let store = readStore([PushedResolverReading.dnsKeyPattern, PushedResolverReading.ipv4KeyPattern, PushedResolverReading.ipv6KeyPattern]) {
            found += Self.serviceRules(store)
            searchDomains = Self.tunnelSearchDomains(store)
        } else {
            unreadable.append("network_services")
        }
        let ordered = found.enumerated().sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }
        return SystemNameReading(
            rules: ordered.map(\.element.rule), tunnelSearchDomains: searchDomains,
            hostsVersion: hostsVersion(&unreadable), unreadable: unreadable
        )
    }

    package func path(to server: String, interface: String?) -> DNSServerPath {
        if DNSEntryValidation.isLoopback(server) { return .thisMac }
        if let interface, PushedResolverReading.isTunnelInterface(interface) { return .tunnel(interface: interface) }
        guard let interface = interface ?? routeInterface(server) else { return .unreachable }
        if PushedResolverReading.isTunnelInterface(interface) { return .tunnel(interface: interface) }
        let global = readStore([PushedResolverReading.globalIPv4Key])?[PushedResolverReading.globalIPv4Key] as? [String: Any]
        return .network(interface: interface, isPrimary: global?["PrimaryInterface"] as? String == interface)
    }

    // MARK: - Rules

    private func resolverFiles(_ unreadable: inout [String]) -> [(rule: SystemNameRule, order: Int)] {
        var names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: resolverDirectory).filter { !$0.hasPrefix(".") }.sorted()
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            unreadable.append("resolver_files")
            return []
        }
        if names.count > Self.maximumResolverFiles {
            unreadable.append("resolver_files")
            names = Array(names.prefix(Self.maximumResolverFiles))
        }
        let known = state.withLockedValue { $0.files }
        var files: [String: (version: String, rule: SystemNameRule?, order: Int)] = [:]
        for name in names {
            let path = resolverDirectory + "/" + name
            guard let version = Self.version(of: path) else { continue } // Removed since the listing, or no regular file.
            if let kept = known[name], kept.version == version {
                files[name] = kept
            } else if let text = Self.contents(of: path, atMost: Self.maximumResolverFileBytes) {
                let parsed = Self.parseResolverFile(text, name: name)
                files[name] = (version, parsed?.rule, parsed?.order ?? 0)
            } else {
                unreadable.append("resolver_files")
            }
        }
        state.withLockedValue { [files] in $0.files = files }
        return names.compactMap { name in files[name].flatMap { file in file.rule.map { ($0, file.order) } } }
    }

    /// One file of `resolver(5)`. Nil when it names no domain or no server that Conduit could ask. The tunnel resolver's own files
    /// are left out: they point at Conduit.
    static func parseResolverFile(_ text: String, name: String) -> (rule: SystemNameRule, order: Int)? {
        var domain = name, port = 53, order = 0
        var servers: [(address: String, port: Int?)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2, !words[0].hasPrefix("#"), !words[0].hasPrefix(";") else { continue }
            switch words[0].lowercased() {
            case "domain": domain = words[1]
            case "port": port = Int(words[1]).flatMap { (1...65535).contains($0) ? $0 : nil } ?? port
            case "search_order": order = Int(words[1]) ?? order
            case "nameserver":
                if let server = nameserver(words[1]), servers.count < fileServerLimit { servers.append(server) }
            default: break
            }
        }
        let normalized = TrustedNetwork.normalizedDomain(domain)
        let resolved = servers.map { SystemNameRule.Server(address: $0.address, port: $0.port ?? port) }
            .filter { !($0.address == ProxyConfig.dnsForwarderHost && $0.port == TunnelResolverManager.resolverPort) }
        guard DomainNameSyntax.isValid(normalized), !resolved.isEmpty else { return nil }
        return (SystemNameRule(domain: normalized, servers: resolved), order)
    }

    /// An address, with an optional port after one more dot: `10.0.1.1.5353`.
    private static func nameserver(_ word: String) -> (address: String, port: Int?)? {
        if IPAddressSyntax.isLiteral(word) { return (word, nil) }
        guard let dot = word.lastIndex(of: "."), let port = Int(word[word.index(after: dot)...]), (1...65535).contains(port),
              IPAddressSyntax.isLiteral(String(word[..<dot])) else { return nil }
        return (String(word[..<dot]), port)
    }

    /// The services that claim domains, Conduit's own entry left out.
    static func serviceRules(_ store: [String: Any]) -> [(rule: SystemNameRule, order: Int)] {
        let prefix = "State:/Network/Service/"
        return store.keys.sorted().flatMap { key -> [(rule: SystemNameRule, order: Int)] in
            guard key.hasPrefix(prefix), key.hasSuffix("/DNS"), key != PushedResolverReading.dnsEntryKey,
                  let dns = store[key] as? [String: Any] else { return [] }
            let port = (dns["ServerPort"] as? NSNumber)?.intValue ?? 53
            let servers = (dns["ServerAddresses"] as? [String] ?? []).filter(IPAddressSyntax.isLiteral)
                .prefix(PushedResolverReading.networkServerLimit)
            guard !servers.isEmpty, (1...65535).contains(port) else { return [] }
            let interface = Self.interface(of: key, dns, in: store)
            let order = (dns["SearchOrder"] as? NSNumber)?.intValue ?? 0
            let orders = (dns["SupplementalMatchOrders"] as? [NSNumber] ?? []).map(\.intValue)
            var domains = claimedDomains(dns).map { (name: $0.name, order: $0.index < orders.count ? orders[$0.index] : order) }
            if domains.isEmpty, isFullTunnel(key, interface, in: store) {
                domains = PushedResolverReading.networkDomains(dns).map { ($0, order) }
            }
            let listed = servers.map { SystemNameRule.Server(address: $0, port: port) }
            return domains.map { (SystemNameRule(domain: $0.name, servers: listed, interface: interface), $0.order) }
        }
    }

    /// The valid domains that a service claims, each with its place in the service's list.
    private static func claimedDomains(_ dns: [String: Any]) -> [(index: Int, name: String)] {
        (dns["SupplementalMatchDomains"] as? [String] ?? []).map(TrustedNetwork.normalizedDomain).enumerated()
            .filter { DomainNameSyntax.isValid($0.element) }.map { ($0.offset, $0.element) }
    }

    /// A full tunnel names its domains as `PushedResolverReading` reads them, without claiming them.
    private static func isFullTunnel(_ key: String, _ interface: String?, in store: [String: Any]) -> Bool {
        guard let interface, PushedResolverReading.isTunnelInterface(interface) else { return false }
        let ipv4 = store[key.dropLast("/DNS".count) + "/IPv4"] as? [String: Any]
        return (ipv4?["OverridePrimary"] as? NSNumber)?.boolValue == true
    }

    private static func interface(of key: String, _ dns: [String: Any], in store: [String: Any]) -> String? {
        let service = key.dropLast("/DNS".count)
        return (dns["InterfaceName"] as? String) ?? ["/IPv4", "/IPv6"].lazy
            .compactMap { (store[service + $0] as? [String: Any])?["InterfaceName"] as? String }.first
    }

    private static func tunnelSearchDomains(_ store: [String: Any]) -> [String] {
        var domains: [String] = [], claimed: [String] = []
        for key in store.keys.sorted() where key.hasSuffix("/DNS") && key != PushedResolverReading.dnsEntryKey {
            guard let dns = store[key] as? [String: Any], let interface = interface(of: key, dns, in: store),
                  PushedResolverReading.isTunnelInterface(interface) else { continue }
            domains += PushedResolverReading.networkDomains(dns).filter { !domains.contains($0) }
            // macOS searches these too, unless the service says not to.
            if (dns["SupplementalMatchDomainsNoSearch"] as? NSNumber)?.boolValue != true { claimed += claimedDomains(dns).map(\.name) }
        }
        for domain in claimed where !domains.contains(domain) { domains.append(domain) }
        return Array(domains.prefix(PushedResolverReading.networkDomainLimit))
    }

    // MARK: - The hosts file

    package func hostsAddresses(for name: String) -> [String]? {
        let wanted = TrustedNetwork.normalizedDomain(name)
        let version = Self.version(of: hostsFile)
        let kept: [String]?? = state.withLockedValue { state in
            if state.hostsVersion != version {
                state.hostsVersion = version
                state.hosts = [:]
            }
            return state.hosts[wanted]
        }
        if let kept { return kept }
        let addresses = version == nil ? nil : Self.contents(of: hostsFile, atMost: Self.maximumHostsBytes)
            .flatMap { Self.parseHosts($0, name: wanted) }
        state.withLockedValue { state in
            guard state.hostsVersion == version else { return }
            if state.hosts.count >= Self.keptHostsNames { state.hosts = [:] }
            state.hosts[wanted] = .some(addresses)
        }
        return addresses
    }

    static func parseHosts(_ text: String, name: String) -> [String]? {
        var addresses: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            guard let address = words.first.map(String.init),
                  words.dropFirst().contains(where: { TrustedNetwork.normalizedDomain(String($0)) == name }),
                  IPAddressSyntax.isLiteral(address), !addresses.contains(address) else { continue }
            addresses.append(address)
        }
        return addresses.isEmpty ? nil : addresses
    }

    private func hostsVersion(_ unreadable: inout [String]) -> String {
        guard let version = Self.version(of: hostsFile) else { return "" } // No hosts file.
        if access(hostsFile, R_OK) != 0 { unreadable.append("hosts_file") }
        return version
    }

    // MARK: - Files

    /// What changes when the file does; nil when there is no regular file. Opening a pipe would block.
    private static func version(of path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
    }

    private static func contents(of path: String, atMost limit: Int) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        guard let data = try? handle.read(upToCount: limit + 1) ?? Data(), data.count <= limit else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// One session with the dynamic store, opened at the first read and opened again after a failed one.
package final class DynamicStoreSession: @unchecked Sendable {
    private let session = NIOLockedValueBox<SCDynamicStore?>(nil)

    package init() {}

    package var reader: MachineNameRules.StoreReader {
        { [self] patterns in
            session.withLockedValue { session -> [String: Any]? in
                if session == nil { session = SCDynamicStoreCreate(kCFAllocatorDefault, "Conduit.MachineNameRules" as CFString, nil, nil) }
                guard let store = session,
                      let values = SCDynamicStoreCopyMultiple(store, nil, patterns as CFArray) as? [String: Any] else {
                    session = nil
                    return nil
                }
                return values
            }
        }
    }
}
