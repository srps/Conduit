// SPDX-License-Identifier: Apache-2.0
import Foundation

package struct RuntimeEnvironment: Sendable, Equatable {
    package var configDirectory: URL
    package var configFile: URL
    /// Prior values of platform settings Conduit changed, so teardown can
    /// restore them instead of blanket-clearing. See `PlatformStateJournal`.
    package var platformStateFile: URL
    package var exportDefaultFile: URL
    package var platformConfigFile: URL
    package var preferencesFile: URL
    package var snapshotFile: URL
    package var eventsFile: URL
    /// Where the app appends its log: beside the state for an isolated
    /// instance, under `~/Library/Logs` for the installed one. Two instances
    /// sharing one log file interleave their lines, which is how the second
    /// instance's first line was found in the installed app's log.
    package var logFile: URL

    /// The fixed logical leaves of the four authoritative files, beneath the
    /// canonical root (decision 0028). The layout checks writer-owned roles
    /// against these names; no other spelling is a writable slot.
    package static let configFileName = "config.json"
    package static let platformConfigFileName = "platform.json"
    package static let preferencesFileName = "preferences.json"
    package static let platformStateFileName = "platform-state.json"

    package init(
        configDirectory: URL,
        configFile: URL? = nil,
        platformStateFile: URL? = nil,
        exportDefaultFile: URL? = nil,
        platformConfigFile: URL? = nil,
        preferencesFile: URL? = nil,
        snapshotFile: URL? = nil,
        eventsFile: URL? = nil,
        logFile: URL? = nil
    ) {
        self.configDirectory = configDirectory
        self.configFile = configFile ?? configDirectory.appendingPathComponent(Self.configFileName)
        self.platformStateFile = platformStateFile
            ?? configDirectory.appendingPathComponent(Self.platformStateFileName)
        self.exportDefaultFile = exportDefaultFile
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Conduit-config.json")
        self.platformConfigFile = platformConfigFile ?? configDirectory.appendingPathComponent(Self.platformConfigFileName)
        self.preferencesFile = preferencesFile ?? configDirectory.appendingPathComponent(Self.preferencesFileName)
        self.snapshotFile = snapshotFile ?? configDirectory.appendingPathComponent("snapshot.json")
        self.eventsFile = eventsFile ?? configDirectory.appendingPathComponent("events.ndjson")
        self.logFile = logFile ?? configDirectory.appendingPathComponent("proxy.log")
    }

    /// The generation of `eventsFile` its last rotation ended (#329).
    package var previousEventsFile: URL { RotatingRecordFile.previousGenerationURL(of: eventsFile) }

    /// When the updater last checked and which version last launched (#111).
    package var updateStateFile: URL {
        configDirectory.appendingPathComponent("update-state.json")
    }

    /// When the first-run setup was last skipped or finished (decision 0060). App state, so an exported configuration never carries it.
    package var setupStateFile: URL {
        configDirectory.appendingPathComponent("setup-state.json")
    }

    package static let proxyEndpointWitnessFileName = "platform-state.proxy-endpoint.json"

    /// A fixed leaf of the root, never derived from the journal's resolved target (decision 0040).
    package var proxyEndpointWitnessFile: URL {
        configDirectory.appendingPathComponent(Self.proxyEndpointWitnessFileName)
    }

    package static let stopRecordFileName = "stopped.json"

    /// Which modules a person stopped, so a restart of the daemon does not start them again (decision 0081).
    package var stopRecordFile: URL {
        configDirectory.appendingPathComponent(Self.stopRecordFileName)
    }

    /// Where 0.1.x kept the pre-relay DNS servers before the journal existed.
    /// Read once at launch to seed the journal, then removed.
    package var legacySavedDNSFile: URL {
        configDirectory.appendingPathComponent("saved-dns.json")
    }

    package static func userDefault() -> RuntimeEnvironment {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = base.appendingPathComponent("Conduit", isDirectory: true)
        let logFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Conduit/proxy.log")
        return RuntimeEnvironment(configDirectory: directory, logFile: logFile)
    }

    package static func isolated(stateDirectory: URL) -> RuntimeEnvironment {
        RuntimeEnvironment(configDirectory: stateDirectory)
    }

    package static func explicit(configFile: URL) -> RuntimeEnvironment {
        RuntimeEnvironment(
            configDirectory: configFile.deletingLastPathComponent(),
            configFile: configFile
        )
    }
}
