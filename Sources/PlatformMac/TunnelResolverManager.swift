// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel
import ConduitShared

package final class TunnelResolverManager: TunnelResolverApplying, @unchecked Sendable {
    private let privilegeClient: PrivilegeClient
    private let logger: any LogSink
    /// The directory `cleanupStale` enumerates. Required, so a host or simulator names the directory it owns and never
    /// reads the machine's `/etc/resolver` by default. Production passes `/etc/resolver`.
    private let resolverDirectory: String
    /// The host's platform queue. Each of the three operations runs there whole, so its helper round trips hold that queue, in order
    /// with the host's other platform work, and never a concurrency-pool thread.
    private let work: PlatformWork

    /// Port carried in every `/etc/resolver/*` file this manager writes.
    /// Kernel-side constant — the listener that consumes the resolver files
    /// (`TunnelDNSResponder`) is kernel-bound and needs the same value, so the
    /// source of truth lives in `ConduitCore/Models/TunnelResolverPort.swift`.
    /// Exposed here as a re-export so older callers (`Self.resolverPort`) keep
    /// compiling; newer code reads `TunnelResolverPort.port` directly.
    package static let resolverPort = TunnelResolverPort.port

    package init(privilegeClient: PrivilegeClient, logger: any LogSink, resolverDirectory: String, work: PlatformWork) {
        self.privilegeClient = privilegeClient
        self.logger = logger
        self.resolverDirectory = resolverDirectory
        self.work = work
    }

    package func apply(hostname: String, listenIP: String) throws {
        try privilegeClient.execute(
            .applyDNS,
            values: [hostname, listenIP, String(Self.resolverPort)]
        )
        logger.log(.info, "Tunnel DNS: created /etc/resolver/\(hostname) → \(listenIP):\(Self.resolverPort).", category: .tunnel)
    }

    package func remove(hostname: String) throws {
        try privilegeClient.execute(.removeDNS, values: [hostname])
        logger.log(.info, "Tunnel DNS: removed /etc/resolver/\(hostname).", category: .tunnel)
    }

    package func applyAll(hostnames: [String], listenIP: String) async -> (succeeded: [String], failed: [String]) {
        await work.run { [self] in applyAllNow(hostnames: hostnames, listenIP: listenIP) }
    }

    @discardableResult
    package func removeAll(hostnames: [String]) async -> [String] {
        await work.run { [self] in removeAllNow(hostnames: hostnames) }
    }

    package func cleanupStale(activeHostnames: Set<String>) async {
        await work.run { [self] in cleanupStaleNow(activeHostnames: activeHostnames) }
    }

    private func applyAllNow(hostnames: [String], listenIP: String) -> (succeeded: [String], failed: [String]) {
        var succeeded: [String] = []
        var failed: [String] = []
        for hostname in hostnames {
            do {
                try apply(hostname: hostname, listenIP: listenIP)
                succeeded.append(hostname)
            } catch {
                logger.log(.warning, "Tunnel DNS: failed to create resolver for \(hostname): \(error.localizedDescription)", category: .tunnel)
                failed.append(hostname)
            }
        }
        return (succeeded, failed)
    }

    private func removeAllNow(hostnames: [String]) -> [String] {
        var failed: [String] = []
        for hostname in hostnames {
            do {
                try remove(hostname: hostname)
            } catch {
                failed.append(hostname)
                logger.log(.warning, "Tunnel DNS: failed to remove resolver for \(hostname): \(error.localizedDescription)", category: .tunnel)
            }
        }
        return failed
    }

    private func cleanupStaleNow(activeHostnames: Set<String>) {
        let directory = URL(fileURLWithPath: resolverDirectory, isDirectory: true)
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: resolverDirectory)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            logger.log(.warning, "Tunnel DNS: cannot inspect resolver directory: \(error.localizedDescription)", category: .tunnel)
            return
        }

        // Match the complete file the helper writes, including the optional
        // final newline from the AppleScript fallback. A port alone proves
        // nothing about its owner (#443).
        let expected = "nameserver 127.0.0.1\nport \(Self.resolverPort)"
        for entry in entries {
            guard !activeHostnames.contains(entry) else { continue }
            let url = directory.appendingPathComponent(entry)
            do {
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard info.isRegularFile == true, let size = info.fileSize, size <= expected.utf8.count + 1 else { continue }
                let bytes = try Data(contentsOf: url)
                guard bytes.elementsEqual(expected.utf8) || bytes.elementsEqual((expected + "\n").utf8) else { continue }
            } catch CocoaError.fileReadNoSuchFile {
                continue
            } catch {
                logger.log(.warning, "Tunnel DNS: cannot inspect resolver for \(entry): \(error.localizedDescription)", category: .tunnel)
                continue
            }
            do {
                try remove(hostname: entry)
                logger.log(.notice, "Tunnel DNS: cleaned up stale resolver file for \(entry).", category: .tunnel)
            } catch {
                logger.log(.warning, "Tunnel DNS: failed to clean up stale resolver for \(entry): \(error.localizedDescription)", category: .tunnel)
            }
        }
    }
}
