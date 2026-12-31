// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel

/// The DNS servers a version before decision 0082 replaced with 127.0.0.1 in the network settings, and the way to put them back. Nothing here
/// points a service at Conduit. It goes, with the DNS half of the journal, once two minor releases after 0082 have shipped (item 9).
package final class ReplacedDNSSettings: @unchecked Sendable {
    package enum Restoration: Equatable, Sendable {
        case nothingRecorded
        case restored
        /// Some records stay, for the next attempt. `loopbackServices` still use the relay; nil when the settings could not be read back.
        case remaining(reason: String, loopbackServices: Int?)

        package var isComplete: Bool {
            if case .remaining = self { return false }
            return true
        }
    }

    /// One operation at a time: each reads the journal and then acts on what it read.
    private let operations = NSRecursiveLock()
    private let settings: LocationSettingsRecovery?
    private let configProvider: @Sendable () -> ProxyConfig
    private let privilegeClient: PrivilegeClient
    private let journal: PlatformStateJournal
    private let resolverLiveness: @Sendable (Int) -> LoopbackLiveness
    private let relayRecheckPause: @Sendable (TimeInterval) -> Void
    /// 0.1.x snapshot, imported into the journal on first launch. Comes from the same `RuntimeEnvironment` as the journal, so an isolated
    /// state directory cannot read or delete the real user's file.
    private let legacySnapshotFile: URL?

    /// `settings` is nil on a machine described without network locations, which holds nothing to put back.
    package init(
        settings: LocationSettingsRecovery?,
        privilegeClient: PrivilegeClient,
        journal: PlatformStateJournal,
        legacySnapshotFile: URL? = nil,
        resolverLiveness: @escaping @Sendable (Int) -> LoopbackLiveness = { DNSLiveness.ask(port: $0) },
        relayRecheckPause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        configProvider: @escaping @Sendable () -> ProxyConfig = { ProxyConfig() }
    ) {
        self.settings = settings
        self.privilegeClient = privilegeClient
        self.journal = journal
        self.legacySnapshotFile = legacySnapshotFile
        self.resolverLiveness = resolverLiveness
        self.relayRecheckPause = relayRecheckPause
        self.configProvider = configProvider
    }

    package var hasRecords: Bool { journal.hasRecords(for: .systemDNS) }

    /// Puts back every recorded service, in every location. A service on 127.0.0.1 with no record may be the user's own resolver, so it stays.
    package func restore(logger: (any LogSink)? = nil) -> Restoration {
        operations.withLock {
            importLegacySnapshotIfPresent(logger: logger)
            // An unreadable journal may have held records, so the settings are swept and the evidence kept.
            guard let settings, hasRecords || journal.fileState == .unreadable else { return .nothingRecorded }
            var failure: (any Error)?
            do {
                try settings.clear(kind: .dns, config: configProvider())
            } catch {
                failure = error
                note(settings.failureEvent(operation: "put_back", error: error), logger: logger)
            }
            guard hasRecords || failure != nil else { return .restored }
            let loopback: Int? = switch settings.dnsReleaseReading() {
            case .released: 0
            case .remaining(_, let residue): residue.count
            case .unreadable: nil
            }
            return .remaining(reason: failure?.localizedDescription ?? "records_kept", loopbackServices: loopback)
        }
    }

    /// Whether the journal still holds a record, or a service in any location has the loopback resolver alone. Reads only.
    package func releaseReading() -> SystemDNSReleaseReading {
        operations.withLock { settings?.dnsReleaseReading() ?? .released }
    }

    private func importLegacySnapshotIfPresent(logger: (any LogSink)?) {
        if let legacySnapshotFile { journal.importLegacyDNSSnapshot(at: legacySnapshotFile, logger: logger) }
    }

    /// Launch-time crash recovery for this surface. Decides and acts, but does not log the decision: it returns it, so the host can emit the
    /// `platform.launch_recovery_*` event first and derive the log line from that (`LaunchRecovery.report`).
    package func recoverAtLaunch(logger: (any LogSink)?) -> LaunchRecoveryOutcome {
        operations.withLock {
            importLegacySnapshotIfPresent(logger: logger)
            guard let settings else { return .nothingToDo(.nothingRecorded) }
            // A twice-refused target makes the relay an orphan whatever the restore then ends in: cleared leftovers, no records, or a failure.
            var relayOrphaned = false
            let outcome = settings.recover(kind: .dns, config: configProvider()) {
                let verdict = ownership()
                relayOrphaned = verdict == .ownerGone(.relayTargetRefused)
                return verdict
            }
            if relayOrphaned {
                do {
                    try privilegeClient.execute(.stopDNSRelay, values: [])
                } catch {
                    note(settings.failureEvent(operation: "stop_relay", error: error), logger: logger)
                }
            }
            return outcome
        }
    }

    private func note(_ failure: RuntimeEvent, logger: (any LogSink)?) {
        logger?.log(.warning, failure.detail ?? failure.event, category: .system)
    }

    static let relayRefusalRecheckDelay: TimeInterval = 0.5

    private func ownership() -> SurfaceOwnership {
        let gap: RelayWitnessGap
        switch readRelay() {
        case .reading(.relaying(let port, .refused)):
            relayRecheckPause(Self.relayRefusalRecheckDelay)
            switch readRelay() {
            case .reading(.relaying(port, .refused)): return .ownerGone(.relayTargetRefused)
            case .reading(.relaying(_, .answered)): return .anotherSessionLive(.relayTargetAnswered)
            default: gap = .refusalUnconfirmed
            }
        case .reading(.relaying(_, .answered)): return .anotherSessionLive(.relayTargetAnswered)
        case .reading(.relaying(_, .silent)): gap = .targetSilent
        case .reading(.notRunning): gap = .relayNotRunning
        case .noStatus: gap = .noStatus
        case .unavailable: gap = .helperUnavailable
        }
        return SurfaceOwnership(probe: resolverLiveness(53), witness: gap)
    }

    private enum RelayReading {
        case reading(DNSRelayStatus)
        case noStatus
        case unavailable
    }

    private func readRelay() -> RelayReading {
        do {
            return try privilegeClient.dnsRelayStatus().map(RelayReading.reading) ?? .noStatus
        } catch {
            return .unavailable
        }
    }
}

/// A service whose DNS servers are the loopback resolver alone.
package struct SystemDNSResidue: Equatable, Sendable {
    package static let loopbackResolver = "127.0.0.1"

    package var locationID: String
    package var active: Bool
    package var serviceID: String
    package var serviceName: String

    package init(locationID: String, active: Bool, serviceID: String, serviceName: String) {
        self.locationID = locationID
        self.active = active
        self.serviceID = serviceID
        self.serviceName = serviceName
    }
}

/// What `ReplacedDNSSettings.releaseReading()` found.
package enum SystemDNSReleaseReading: Equatable, Sendable {
    /// Nothing recorded and no service on the loopback resolver.
    case released
    /// Records still to restore, services still on the loopback resolver, or both.
    case remaining(recordsKept: Int, residue: [SystemDNSResidue])
    /// The settings or the journal could not be read, so nothing is proven released.
    case unreadable(reason: String)

    init(recordsKept: Int, residue: [SystemDNSResidue]) {
        self = recordsKept == 0 && residue.isEmpty ? .released : .remaining(recordsKept: recordsKept, residue: residue)
    }
}
