// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import ProxyKernel

package enum StopRecordFault: String, Error, Sendable {
    case oversized, undecodable, io
    case unsupportedVersion = "unsupported_version"
}

/// `stopped.json` beside the settings: the modules a person stopped, which the daemon's next launch does not start (decision 0081).
/// The host that holds the root's writer lease is its only writer.
package struct StopRecordFile: Sendable {
    package static let maximumBytes = 1024
    private static let formatVersion = 1

    private struct Record: Codable {
        var version: Int
        var stopped: [ControlModule]
    }

    private struct Version: Decodable {
        var version: Int
    }

    private let fileURL: URL

    package init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// No file means nobody stopped anything.
    package func read() -> Result<Set<ControlModule>, StopRecordFault> {
        let data: Data
        do throws(ConfigurationFileError) {
            data = try ConfigurationFileReader.read(at: fileURL, limit: Self.maximumBytes)
        } catch .missing {
            return .success([])
        } catch .unreadable(.tooLarge(_), _) {
            return .failure(.oversized)
        } catch {
            return .failure(.io)
        }
        let decoder = CanonicalJSON.decoder()
        do {
            // The version first: a later format may name a module this one does not know.
            guard try decoder.decode(Version.self, from: data).version == Self.formatVersion else { return .failure(.unsupportedVersion) }
            return .success(Set(try decoder.decode(Record.self, from: data).stopped))
        } catch {
            return .failure(.undecodable)
        }
    }

    package func write(_ stopped: Set<ControlModule>) throws {
        let record = Record(version: Self.formatVersion, stopped: ControlModule.allCases.filter(stopped.contains))
        try ProxyConfigPersistence.writeStagedConfigurationFile(try CanonicalJSON.encoder().encode(record), to: fileURL)
    }
}
