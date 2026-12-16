// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel

// The first-run setup's read-only checks (decision 0060). Each is a protocol with a system adapter here and a fake in
// `PlatformFakes.swift`; none changes the machine.

// MARK: - Kerberos ticket

package enum KerberosTicketStatus: String, Sendable, Equatable {
    case present
    case absent
    /// `klist` could not be run, or answered with neither verdict.
    case unknown
}

package protocol KerberosTicketChecking: Sendable {
    func ticketStatus() -> KerberosTicketStatus
}

/// `klist --test` exits 0 when the default credential cache holds an unexpired ticket and 1 when it does not. Only the exit status is
/// read: its output, which names the principal, is never kept or logged.
package struct SystemKerberosTicketCheck: KerberosTicketChecking {
    package static let timeout: TimeInterval = 3
    package static let outputLimit = 4096

    package init() {}

    package func ticketStatus() -> KerberosTicketStatus {
        let result: CommandResult
        do {
            result = try CommandRunner.run(
                launchPath: "/usr/bin/klist", arguments: ["--test"], timeout: Self.timeout, maxOutputBytes: Self.outputLimit
            )
        } catch {
            // The caller reports `unknown` with its own event; the runner's error names nothing the user can act on.
            return .unknown
        }
        switch result.exitCode {
        case 0: return .present
        case 1: return .absent
        default: return .unknown
        }
    }
}

// MARK: - Local port

package enum LocalPortReport: Sendable, Equatable {
    case free
    /// Something accepts connections on the port; `holder` names the process when it is visible to this user.
    case inUse(holder: String?)
    /// The probe got no answer in time, or could not run.
    case inconclusive
}

package protocol LocalPortInspecting: Sendable {
    func inspect(port: Int) -> LocalPortReport
}

extension LocalPortInspecting {
    /// How many ports after the wanted one a suggestion looks at.
    package static var suggestionSpan: Int { 20 }

    /// The first port after `port`, within `suggestionSpan`, that nothing serves. Nil when every one is taken or unanswered.
    package func firstFreePort(after port: Int) -> Int? {
        guard port >= 1, port < 65535 else { return nil }
        for candidate in (port + 1)...min(65535, port + Self.suggestionSpan) where inspect(port: candidate) == .free {
            return candidate
        }
        return nil
    }
}

/// A loopback connect decides whether the port is served (`LoopbackPortProbe`); `libproc` names the holder (`PortHolderProbe`). Neither
/// sends anything to the holder beyond an accepted and closed connection.
package struct SystemLocalPortInspector: LocalPortInspecting {
    private let holderProbe: any ListenerPortHolderProbing

    package init(holderProbe: any ListenerPortHolderProbing = PortHolderProbe()) {
        self.holderProbe = holderProbe
    }

    package func inspect(port: Int) -> LocalPortReport {
        switch LoopbackPortProbe.liveness(port: port) {
        case .notLive: .free
        case .inconclusive: .inconclusive
        case .live: .inUse(holder: holderProbe.describeHolder(host: "127.0.0.1", port: port))
        }
    }
}

// MARK: - Fetch through the local proxy

package enum ProxiedFetchOutcome: Sendable, Equatable {
    /// An HTTP response came back through the proxy, whatever its status.
    case response(status: Int)
    /// Nothing accepted the connection to the local proxy.
    case proxyUnreachable
    /// The proxy answered the tunnel request with a failure.
    case tunnelFailed
    /// The proxy asked the client for credentials, which the fetch refuses to give (decision 0045).
    case proxyAuthenticationRequired
    /// The TLS handshake through the tunnel failed, usually on a certificate this Mac does not trust.
    case tlsFailed
    case timedOut
    case failed(code: Int)
}

package protocol ProxiedFetchProbing: Sendable {
    /// One request for `url` through the HTTP proxy at `proxyHost:proxyPort`. `report` receives the structured events the fetch emits.
    func fetch(
        _ url: URL, proxyHost: String, proxyPort: Int, report: @escaping @Sendable (RuntimeEvent) -> Void
    ) async -> ProxiedFetchOutcome
}

/// A `HEAD` through the given proxy only, on an ephemeral session: no cookies, no cache, and a proxy challenge is cancelled rather than
/// handed to macOS, which would prompt for a saved proxy password.
package struct SystemProxiedFetchProbe: ProxiedFetchProbing {
    package static let timeout: TimeInterval = 20

    package init() {}

    package func fetch(
        _ url: URL, proxyHost: String, proxyPort: Int, report: @escaping @Sendable (RuntimeEvent) -> Void
    ) async -> ProxiedFetchOutcome {
        let delegate = ProxyChallengeRefusingDelegate(client: .setupTest, report: report)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.timeoutIntervalForResource = Self.timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.connectionProxyDictionary = DoHSessionFactory.proxyDictionary(host: proxyHost, port: proxyPort)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await session.data(for: request)
            if delegate.refusalCount > 0 { return .proxyAuthenticationRequired }
            guard let http = response as? HTTPURLResponse else { return .failed(code: 0) }
            return http.statusCode == 407 ? .proxyAuthenticationRequired : .response(status: http.statusCode)
        } catch {
            if delegate.refusalCount > 0 { return .proxyAuthenticationRequired }
            return Self.classify(error as NSError)
        }
    }

    /// CFNetwork's failed CONNECT (`kCFErrorHTTPSProxyConnectionFailure`, 310) arrives either in its own domain or as the stream code
    /// under a URL error.
    static func classify(_ error: NSError) -> ProxiedFetchOutcome {
        let tunnelFailure = Int(CFNetworkErrors.cfErrorHTTPSProxyConnectionFailure.rawValue)
        if error.domain == kCFErrorDomainCFNetwork as String, error.code == tunnelFailure { return .tunnelFailed }
        if error.userInfo["_kCFStreamErrorCodeKey"] as? Int == tunnelFailure { return .tunnelFailed }
        guard error.domain == NSURLErrorDomain else { return .failed(code: error.code) }
        switch error.code {
        case NSURLErrorTimedOut:
            return .timedOut
        case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost:
            return .proxyUnreachable
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid:
            return .tlsFailed
        default:
            return .failed(code: error.code)
        }
    }
}

// MARK: - Remembered close

/// Whether the first-run setup was skipped or finished, so it is not offered at launch again (decision 0060).
package struct SetupState: Codable, Equatable, Sendable {
    package var closedAt: Date?

    package init(closedAt: Date? = nil) {
        self.closedAt = closedAt
    }
}

/// Where the setup's record lives. `load` treats a missing record as a setup never closed, and returns an unreadable one's reason.
package protocol SetupStateStoring: Sendable {
    func load() -> (state: SetupState, problem: String?)
    func save(_ state: SetupState) throws
}

/// `setup-state.json` in the state root's configuration directory.
package struct SetupStateStore: SetupStateStoring {
    package let file: URL

    package init(file: URL) {
        self.file = file
    }

    package func load() -> (state: SetupState, problem: String?) {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return (SetupState(), nil)
        } catch {
            return (SetupState(), "cannot read \(file.lastPathComponent): \(error.localizedDescription)")
        }
        do {
            return (try CanonicalJSON.decoder().decode(SetupState.self, from: data), nil)
        } catch {
            return (SetupState(), "cannot decode \(file.lastPathComponent): \(error.localizedDescription)")
        }
    }

    package func save(_ state: SetupState) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try CanonicalJSON.encoder().encode(state).write(to: file, options: .atomic)
    }
}
