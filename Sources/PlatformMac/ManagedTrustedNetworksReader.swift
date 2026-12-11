// SPDX-License-Identifier: Apache-2.0
import CoreFoundation
import Foundation
import ProxyKernel

/// The values a configuration profile (MDM) forces for Conduit's preferences domain (decision 0058). Only a forced
/// value counts: a value the user wrote with `defaults write` is configuration, not the organization's word.
package protocol ManagedPreferencesReading: Sendable {
    /// The forced value for `key`, or nil when no profile sets it.
    func managedValue(forKey key: String) -> Any?
}

/// The app's managed preferences, as a Jamf or other MDM payload of type `io.github.srps.Conduit` lands them under
/// `/Library/Managed Preferences`.
package struct SystemManagedPreferences: ManagedPreferencesReading {
    package static let applicationID = "io.github.srps.Conduit"

    package init() {}

    package func managedValue(forKey key: String) -> Any? {
        let application = Self.applicationID as CFString
        CFPreferencesAppSynchronize(application)
        guard CFPreferencesAppValueIsForced(key as CFString, application) else { return nil }
        return CFPreferencesCopyAppValue(key as CFString, application)
    }
}

/// Reads and validates a configuration profile's trusted networks. The rules and bounds are the user entries' own
/// (`TrustedNetwork.problem`); an entry that breaks one is dropped and counted, never fatal, and the rest still count.
package enum ManagedTrustedNetworksReader {
    package static let trustedNetworksKey = "TrustedNetworks"
    package static let allowUserTrustedNetworksKey = "AllowUserTrustedNetworks"
    package static let importCiscoTrustedNetworksKey = "ImportCiscoTrustedNetworks"
    package static let dnsFirstAfterWakeKey = "TrustedNetworkDNSFirstAfterWake"

    package static func read(_ preferences: any ManagedPreferencesReading) -> ManagedTrustedNetworks {
        let allowsUser = (preferences.managedValue(forKey: allowUserTrustedNetworksKey) as? Bool) ?? true
        let importsCisco = preferences.managedValue(forKey: importCiscoTrustedNetworksKey) as? Bool
        let dnsFirst = preferences.managedValue(forKey: dnsFirstAfterWakeKey) as? Bool
        guard let raw = preferences.managedValue(forKey: trustedNetworksKey) else {
            return ManagedTrustedNetworks(
                entries: [], dropped: 0, allowsUserEntries: allowsUser, importsCisco: importsCisco, dnsFirstAfterWake: dnsFirst
            )
        }
        guard let list = raw as? [Any] else {
            return ManagedTrustedNetworks(
                entries: [], dropped: 1, allowsUserEntries: allowsUser, importsCisco: importsCisco, dnsFirstAfterWake: dnsFirst
            )
        }
        var entries: [TrustedNetwork] = []
        var dropped = 0
        for (index, element) in list.enumerated() {
            guard entries.count < TrustedNetwork.maximumEntries,
                  let dictionary = element as? [String: Any],
                  let entry = entry(dictionary, index: index), entry.problem(as: .managed) == nil else {
                dropped += 1
                continue
            }
            entries.append(entry)
        }
        return ManagedTrustedNetworks(
            entries: entries, dropped: dropped, allowsUserEntries: allowsUser, importsCisco: importsCisco, dnsFirstAfterWake: dnsFirst
        )
    }

    /// One profile dictionary: `Name`, `DNSServers`, optional `Domains`, `Enabled` (default true) and `HTTPSProbe`.
    /// Domains and pins are normalized as Settings normalizes them; everything else is taken as written and left to
    /// the validator.
    static func entry(_ dictionary: [String: Any], index: Int) -> TrustedNetwork? {
        guard let name = dictionary["Name"] as? String,
              let servers = strings(dictionary["DNSServers"]) else { return nil }
        let domains = dictionary["Domains"] == nil ? [] : strings(dictionary["Domains"])
        guard let domains else { return nil }
        let enabled: Bool
        switch dictionary["Enabled"] {
        case nil: enabled = true
        case let value as Bool: enabled = value
        default: return nil
        }
        let probe: TrustedNetworkProbe?
        switch dictionary["HTTPSProbe"] {
        case nil: probe = nil
        case let value as [String: Any]:
            guard let parsed = self.probe(value) else { return nil }
            probe = parsed
        default: return nil
        }
        return TrustedNetwork(
            id: stableID(index), name: name, enabled: enabled,
            dnsServers: servers.map { $0.trimmingCharacters(in: .whitespaces) },
            domains: domains.map(TrustedNetwork.normalizedDomain),
            httpsProbe: probe
        )
    }

    /// `Host`, optional `Port` (default 443) and `CertificateSHA256`, one hash or a list.
    static func probe(_ dictionary: [String: Any]) -> TrustedNetworkProbe? {
        guard let host = dictionary["Host"] as? String, let pins = strings(dictionary["CertificateSHA256"]) else { return nil }
        let port: Int
        switch dictionary["Port"] {
        case nil: port = TrustedNetworkProbe.defaultPort
        case let value as Int: port = value
        default: return nil
        }
        return TrustedNetworkProbe(
            host: TrustedNetwork.normalizedDomain(host), port: port, certificateSHA256: pins.map(TrustedNetworkProbe.normalizedPin)
        )
    }

    private static func strings(_ value: Any?) -> [String]? {
        switch value {
        case let single as String: [single]
        case let list as [Any]: list.allSatisfy { $0 is String } ? list.compactMap { $0 as? String } : nil
        default: nil
        }
    }

    /// The same identity for the same profile position on every read, so Settings rows stay put.
    static func stableID(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "4D444D00-0000-4000-8000-%012X", index)) ?? UUID()
    }
}
