// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import ProxyKernel

/// One VPN profile file of Cisco Secure Client, as a directory listing names it.
package struct CiscoProfileFile: Hashable, Sendable {
    package var path: String
    package var modified: Date
    package var size: Int

    package init(path: String, modified: Date, size: Int) {
        self.path = path
        self.modified = modified
        self.size = size
    }

    package var name: String { (path as NSString).lastPathComponent }
}

/// Cisco Secure Client's VPN profile directories (decision 0058 item 10). Production lists and reads the files under
/// `/opt/cisco`; a test or simulator passes `FakeCiscoProfileDirectory`.
package protocol CiscoProfileDirectoryReading: Sendable {
    /// The `*.xml` files of the profile directories, the current client's directory first, each in name order.
    func profileFiles() -> [CiscoProfileFile]
    /// The file's bytes, nil when it cannot be read or holds more than `limit` bytes.
    func contents(of file: CiscoProfileFile, limit: Int) -> Data?
}

package struct SystemCiscoProfileDirectory: CiscoProfileDirectoryReading {
    /// The current client's profile directory, then the one AnyConnect used before it was renamed.
    package static let directories = ["/opt/cisco/secureclient/vpn/profile", "/opt/cisco/anyconnect/profile"]

    package init() {}

    package func profileFiles() -> [CiscoProfileFile] {
        let manager = FileManager.default
        return Self.directories.flatMap { directory -> [CiscoProfileFile] in
            // A missing directory is the common case: Cisco Secure Client is not installed.
            guard let names = try? manager.contentsOfDirectory(atPath: directory) else { return [] }
            return names.filter { $0.lowercased().hasSuffix(".xml") }.sorted().compactMap { name in
                let path = (directory as NSString).appendingPathComponent(name)
                guard let attributes = try? manager.attributesOfItem(atPath: path),
                      attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
                return CiscoProfileFile(
                    path: path,
                    modified: attributes[.modificationDate] as? Date ?? .distantPast,
                    size: (attributes[.size] as? NSNumber)?.intValue ?? 0
                )
            }
        }
    }

    package func contents(of file: CiscoProfileFile, limit: Int) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: file.path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
}

/// What one profile's `AutomaticVPNPolicy` says about trusted networks, as written.
package struct CiscoTrustedNetworkSettings: Hashable, Sendable {
    package struct HTTPSServer: Hashable, Sendable {
        package var address: String
        package var port: Int
        package var certificateHash: String
    }

    package var domains: [String] = []
    package var servers: [String] = []
    package var httpsServers: [HTTPSServer] = []

    package var isEmpty: Bool { domains.isEmpty && servers.isEmpty && httpsServers.isEmpty }
}

/// Reads the trusted-network settings out of a Cisco Secure Client profile: `TrustedDNSDomains` and `TrustedDNSServers`
/// (comma-separated) and each `TrustedHttpsServerList/TrustedHttpsServer` (`Address`, `Port`, `CertificateHash`), inside
/// `AutomaticVPNPolicy`. Elements are matched by local name, so a namespace prefix does not matter.
package enum CiscoProfileParser {
    /// Nil when the bytes are not well-formed XML.
    package static func parse(_ data: Data) -> CiscoTrustedNetworkSettings? {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        return parser.parse() ? delegate.settings : nil
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var settings = CiscoTrustedNetworkSettings()
        private var path: [String] = []
        private var text = ""
        private var server: [String: String] = [:]

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            path.append(Self.localName(elementName))
            text = ""
            if path.last == "TrustedHttpsServer" { server = [:] }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            defer {
                path.removeLast()
                text = ""
            }
            guard path.contains("AutomaticVPNPolicy"), let element = path.last else { return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch element {
            case "TrustedDNSDomains":
                settings.domains += Self.list(value)
            case "TrustedDNSServers":
                settings.servers += Self.list(value)
            case "Address", "Port", "CertificateHash":
                if path.dropLast().last == "TrustedHttpsServer" { server[element] = value }
            case "TrustedHttpsServer":
                guard let address = server["Address"], !address.isEmpty, let hash = server["CertificateHash"] else { return }
                let port = server["Port"].flatMap { Int($0) } ?? TrustedNetworkProbe.defaultPort
                settings.httpsServers.append(.init(address: address, port: port, certificateHash: hash))
            default:
                break
            }
        }

        private static func list(_ value: String) -> [String] {
            value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }

        private static func localName(_ name: String) -> String {
            name.split(separator: ":").last.map(String.init) ?? name
        }
    }
}

/// Turns Cisco Secure Client's profiles into read-only trusted-network entries (decision 0058 item 10), and reads the
/// files again only when the listing changed: a file added or removed, or a modification time or size that moved.
package struct CiscoTrustedNetworksImport: Sendable {
    /// At most this many profile files are read; the rest are counted as dropped.
    package static let maximumProfiles = 8
    /// A larger profile file is not read, and is counted as dropped.
    package static let maximumProfileBytes = 1_048_576

    private var listing: [CiscoProfileFile]?
    private var last = ImportedTrustedNetworks.none

    package init() {}

    /// The entries the profiles hold now. Reads only when the listing differs from the last read's.
    package mutating func refresh(from directory: any CiscoProfileDirectoryReading) -> ImportedTrustedNetworks {
        let files = directory.profileFiles()
        guard files != listing else { return last }
        listing = files
        last = Self.read(files, from: directory)
        return last
    }

    /// One entry per profile that names any trusted-network setting. A profile that breaks a rule of
    /// `TrustedNetwork.problem(as: .cisco)`, cannot be read or parsed, is too large, or is past the first
    /// `maximumProfiles` is dropped and counted.
    package static func read(_ files: [CiscoProfileFile], from directory: any CiscoProfileDirectoryReading) -> ImportedTrustedNetworks {
        var entries: [TrustedNetwork] = []
        var dropped = max(0, files.count - maximumProfiles)
        var droppedValues = 0
        var firstProblem: String?
        let read = files.prefix(maximumProfiles)
        for file in read {
            guard file.size <= maximumProfileBytes,
                  let data = directory.contents(of: file, limit: maximumProfileBytes),
                  let settings = CiscoProfileParser.parse(data) else {
                dropped += 1
                firstProblem = firstProblem ?? "a profile is too large, unreadable or not XML"
                continue
            }
            guard !settings.isEmpty else { continue }
            let (entry, refused, valueProblem) = entry(settings, file: file)
            droppedValues += refused
            firstProblem = firstProblem ?? valueProblem
            if let problem = entry.problem(as: .cisco) {
                dropped += 1
                firstProblem = firstProblem ?? problem
                continue
            }
            guard entries.count < TrustedNetwork.maximumEntries else {
                dropped += 1
                continue
            }
            entries.append(entry)
        }
        return ImportedTrustedNetworks(
            entries: entries, profiles: read.count, dropped: dropped, droppedValues: droppedValues, firstProblem: firstProblem
        )
    }

    /// The entry a profile's settings make, with how many domains and servers were left out and why the first was.
    /// Domains and pins are normalized as Settings normalizes them; each value is kept once. A domain or server the
    /// validator refuses is left out rather than refusing the profile while another of its kind remains: a network must
    /// report one of the entry's domains and only its servers, so one fewer narrows the match. A kind with none left
    /// would widen it, so it is kept as written and the profile is refused. The probe host is left to the validator. The
    /// probe is the first `TrustedHttpsServer`, with the hashes of every server listed for that same address and port,
    /// at most four.
    private static func entry(
        _ settings: CiscoTrustedNetworkSettings, file: CiscoProfileFile
    ) -> (entry: TrustedNetwork, refused: Int, problem: String?) {
        let probe = settings.httpsServers.first.map { first in
            TrustedNetworkProbe(
                host: TrustedNetwork.normalizedDomain(first.address),
                port: first.port,
                certificateSHA256: Array(unique(settings.httpsServers
                    .filter { $0.address == first.address && $0.port == first.port }
                    .map { TrustedNetworkProbe.normalizedPin($0.certificateHash) }).prefix(TrustedNetworkProbe.maximumPins))
            )
        }
        let domains = unique(settings.domains.map(TrustedNetwork.normalizedDomain))
        let servers = unique(settings.servers)
        let keptDomains = domains.filter(TrustedNetwork.isDomainPattern)
        let keptServers = servers.filter { IPAddressSyntax.isLiteral($0) && !VPNDNSOverrideValidation.isLoopback($0) }
        let refused = domains.count - keptDomains.count + servers.count - keptServers.count
        let problem: String? = if let index = domains.firstIndex(where: { !TrustedNetwork.isDomainPattern($0) }) {
            "domain \(index + 1) is not a domain name, or * and one"
        } else if let index = servers.firstIndex(where: { !keptServers.contains($0) }) {
            "DNS server \(index + 1) is not an IP address other than loopback"
        } else {
            nil
        }
        // A kind left with nothing would stop constraining the match (no servers or no domains matches any), which
        // widens it: keep that kind as written, so the validator refuses the whole profile instead.
        let entry = TrustedNetwork(
            id: stableID(file.path), name: file.name,
            dnsServers: keptServers.isEmpty ? servers : keptServers,
            domains: keptDomains.isEmpty ? domains : keptDomains,
            httpsProbe: probe
        )
        return (entry, refused, problem)
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: [String] = []
        for value in values where !seen.contains(value) {
            seen.append(value)
        }
        return seen
    }

    /// The two Cisco directories can contain the same filename. Hash the path so rows and probe keys follow
    /// the file across edits, listing changes and separate reads by the app and host.
    private static func stableID(_ path: String) -> UUID {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in path.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return UUID(uuidString: String(format: "C15C0000-0000-4000-8000-%012llX", hash & 0xFFFF_FFFF_FFFF)) ?? UUID()
    }
}
