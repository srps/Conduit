// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Darwin
import Foundation
import ProxyKernel

/// A process, told apart from a later one with the same pid by when it started.
package struct ProcessIdentity: Codable, Equatable, Sendable {
    package var pid: Int32
    package var startedSeconds: UInt64
    package var startedMicroseconds: UInt64

    package init(pid: Int32, startedSeconds: UInt64, startedMicroseconds: UInt64) {
        self.pid = pid
        self.startedSeconds = startedSeconds
        self.startedMicroseconds = startedMicroseconds
    }

    /// Nil when no such process runs.
    package static func running(_ pid: pid_t) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessIdentity(pid: pid, startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec)
    }
}

/// What the helper needs to serve DNS again after it or the Mac restarts (decision 0077). It exists while the relay is wanted.
package struct DNSRelayRecord: Codable, Equatable, Sendable {
    package var port: Int
    package var manualServers: [String]
    /// The Conduit that started the relay. While it still runs, the relay goes back to it and not to the network's servers.
    package var owner: ProcessIdentity?

    package init(_ start: HelperDNSRelayStart, owner: ProcessIdentity?) {
        port = start.port
        manualServers = start.manualServers
        self.owner = owner
    }

    /// Nil when the record holds anything `start-dns-relay` would refuse.
    package var start: HelperDNSRelayStart? {
        HelperDNSRelayStart(values: [String(port)] + manualServers)
    }
}

package enum DNSRelayStoredRecord: Equatable, Sendable {
    case none
    case record(DNSRelayRecord)
    case unusable(String)
}

package protocol DNSRelayRecordStoring: AnyObject {
    func load() -> DNSRelayStoredRecord
    func save(_ record: DNSRelayRecord) throws
    func remove() throws
}

/// The record in a file only root can read or write.
package final class DNSRelayRecordFile: DNSRelayRecordStoring {
    package static let maximumBytes = 4_096

    private let path: String
    private let requiredOwner: uid_t

    package init(path: String = HelperConstants.dnsRelayRecordPath, requiredOwner: uid_t = 0) {
        self.path = path
        self.requiredOwner = requiredOwner
    }

    package func load() -> DNSRelayStoredRecord {
        switch RootOwnedFile.read(path, maximumBytes: Self.maximumBytes, requiredOwner: requiredOwner) {
        case .absent: return .none
        case .untrusted(let reason): return .unusable(reason)
        case .contents(let data):
            do {
                let record = try CanonicalJSON.decoder().decode(DNSRelayRecord.self, from: data)
                return record.start == nil ? .unusable("\(path) is out of shape") : .record(record)
            } catch {
                return .unusable("\(path) is not a relay record")
            }
        }
    }

    package func save(_ record: DNSRelayRecord) throws {
        try RootOwnedFile.write(try CanonicalJSON.encoder().encode(record), to: path, requiredOwner: requiredOwner)
    }

    package func remove() throws { try RootOwnedFile.remove(path) }
}
