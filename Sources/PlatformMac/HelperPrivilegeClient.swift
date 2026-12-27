// SPDX-License-Identifier: Apache-2.0
// Concrete `PrivilegeClient` implementations. Both classes
// call `CommandRunner.runPrivilegedShellScript(...)` / `CommandRunner.run(...)`,
// which is the reason the file lives in `PlatformMac` (STYLE: only
// PlatformMac is allowed to shell out via `Process`).

import Foundation
import ProxyKernel
import ConduitShared

/// A negative reply before execution is conclusive. A timeout, a lost
/// reply or a script that failed halfway through can leave changes behind.
protocol PrivilegeOperationFailure: Error {
    var refusedBeforeExecution: Bool { get }
}

extension PrivilegeClientError: PrivilegeOperationFailure {
    var refusedBeforeExecution: Bool {
        switch self {
        case .refused, .helperNotInstalled: true
        case .communicationFailed, .timedOut, .executionFailed: false
        }
    }
}

/// Uses osascript "do shell script ... with administrator privileges" for elevation.
/// Maps each typed privileged operation to the equivalent networksetup / filesystem operation.
package final class AppleScriptPrivilegeClient: PrivilegeClient, @unchecked Sendable {
    /// How the rendered script is actually run. Injectable only so the
    /// exit-code handling below is testable: the real implementation raises an
    /// admin password prompt, which no test may do.
    private let runner: @Sendable (String) throws -> CommandResult

    package init(
        runner: @escaping @Sendable (String) throws -> CommandResult = { script in
            try CommandRunner.runPrivilegedShellScript(script)
        }
    ) {
        self.runner = runner
    }

    package func execute(_ operation: PrivilegedOperation, values: [String]) throws {
        let script = try shellScript(for: operation, values: values)
        try runPrivileged(Self.abortOnFirstFailure(script))
    }

    /// One prompt for the whole batch. Every step is still rendered through
    /// `shellScript(for:values:)`, so the same argument validation applies —
    /// this only changes how many times the user is asked.
    package func execute(batch: [PrivilegedBatchStep]) throws {
        guard !batch.isEmpty else { return }
        try runPrivileged(Self.abortOnFirstFailure(batchScript(for: batch)))
    }

    package func dnsRelayStatus() throws -> DNSRelayStatus? { nil }

    /// Returns what the script printed, which `installHelper()` reads its
    /// result from.
    @discardableResult
    func runPrivilegedScript(_ script: String) throws -> String {
        try runPrivileged(script).standardOutput
    }

    /// `sh` reports only the *last* command's status, and every script rendered
    /// here is several `networksetup` calls. Without this a restore whose
    /// endpoint write failed but whose trailing state write succeeded came back
    /// as exit 0 — the same hole `SystemProxyManager.write` closes on the
    /// unprivileged path. Every write is an absolute set, so aborting early and
    /// retrying the whole sequence is safe.
    ///
    /// Not applied to `runPrivilegedScript`: the installer scripts carry their
    /// own `|| true` guards for steps that are expected to fail.
    private static func abortOnFirstFailure(_ script: String) -> String {
        "set -e\n" + script
    }

    /// The one place the privileged result is inspected.
    ///
    /// A script that failed — or a user who dismissed the password dialog, which
    /// `osascript` reports as exit 1 with `User canceled. (-128)` — comes back as
    /// an ordinary `CommandResult` rather than a thrown error. Discarding it made
    /// a cancelled prompt indistinguishable from a completed restore, so
    /// `SystemProxyManager.clear` went on to `forgetAll` the only copy of the
    /// user's previous proxy settings.
    ///
    /// `CommandRunner.runPrivilegedShellScript` throws for launch failure and
    /// also for its own bounds — `timedOut` at 600s, `outputTooLarge`,
    /// `outputIncomplete`. Those are not `PrivilegeClientError`s, so they
    /// propagate as-is; nothing branches on the concrete type, and every caller
    /// treats any throw from here as "the write did not land", which is the
    /// answer that keeps the journal records. Do not narrow that to a type check
    /// without re-reading `SystemProxyManager.write`.
    @discardableResult
    private func runPrivileged(_ script: String) throws -> CommandResult {
        let result = try runner(script)
        guard result.exitCode != 0 else { return result }
        let output = [result.standardError, result.standardOutput]
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
        throw PrivilegeClientError.executionFailed(
            "Privileged script failed (exit \(result.exitCode)): \(output.isEmpty ? "no output" : output)"
        )
    }

    /// Internal rather than private so tests can assert on what these render
    /// to. The ordering inside them is the contract, and it cannot otherwise be
    /// observed without prompting a human for a password.
    func batchScript(for batch: [PrivilegedBatchStep]) throws -> String {
        try batch
            .map { try shellScript(for: $0.operation, values: $0.values) }
            .joined(separator: "\n")
    }

    func shellScript(for operation: PrivilegedOperation, values: [String]) throws -> String {
        switch operation {
        case .compareNetworkSettings:
            throw PrivilegeClientError.executionFailed("Location-safe writes require the v5 Conduit helper; reinstall the helper.")
        case .applyDNS:
            guard values.count >= 2 else { throw PrivilegeClientError.executionFailed("applyDNS requires domain and servers") }
            let domain = values[0].shellQuoted
            var content = values[1].split(separator: ",").map { "nameserver \($0)" }.joined(separator: "\n")
            if values.count >= 3, let port = Int(values[2]), port >= 1, port <= 65535 {
                content += "\nport \(port)"
            }
            return "mkdir -p /etc/resolver && cat > /etc/resolver/\(domain) <<'EOF'\n\(content)\nEOF"
        case .removeDNS:
            guard let domain = values.first else { throw PrivilegeClientError.executionFailed("removeDNS requires domain") }
            return "rm -f /etc/resolver/\(domain.shellQuoted)"
        case .applySystemProxy:
            guard values.count >= 3 else { throw PrivilegeClientError.executionFailed("applySystemProxy requires service, host, port") }
            guard HelperInputValidator.validateServiceName(values[0]) else { throw PrivilegeClientError.executionFailed("invalid service name") }
            guard HelperInputValidator.validateIPAddress(values[1]) || HelperInputValidator.validateDomain(values[1]) else { throw PrivilegeClientError.executionFailed("invalid host") }
            guard HelperInputValidator.validatePort(values[2]) else { throw PrivilegeClientError.executionFailed("invalid port") }
            let s = values[0].shellQuoted, h = values[1].shellQuoted, p = values[2]
            return """
            /usr/sbin/networksetup -setwebproxy \(s) \(h) \(p)
            /usr/sbin/networksetup -setsecurewebproxy \(s) \(h) \(p)
            /usr/sbin/networksetup -setwebproxystate \(s) on
            /usr/sbin/networksetup -setsecurewebproxystate \(s) on
            """
        case .clearSystemProxy:
            guard let service = values.first else { throw PrivilegeClientError.executionFailed("clearSystemProxy requires service") }
            let s = service.shellQuoted
            return """
            /usr/sbin/networksetup -setwebproxystate \(s) off
            /usr/sbin/networksetup -setsecurewebproxystate \(s) off
            /usr/sbin/networksetup -setautoproxystate \(s) off
            """
        case .setProxyBypass:
            guard values.count >= 2 else { throw PrivilegeClientError.executionFailed("setProxyBypass requires service and at least one domain or 'Empty'") }
            // The one bypass rule this renderer needs, and deliberately not the
            // helper's whole `validateProxyBypassEntry`. `shellQuoted` already
            // neutralises every metacharacter, so what survives it is the shape
            // quoting cannot help with: an entry that reaches `networksetup` as
            // argv looking like a flag. Applying the full entry regex here
            // instead would make the fallback reject captured lists the
            // unprivileged path restores today, which is a teardown failure
            // rather than a defence.
            guard !values.dropFirst().contains(where: { $0.hasPrefix("-") }) else {
                throw PrivilegeClientError.executionFailed("bypass domain must not look like a networksetup flag")
            }
            let s = values[0].shellQuoted
            let domains = values.dropFirst().map { $0.shellQuoted }.joined(separator: " ")
            return "/usr/sbin/networksetup -setproxybypassdomains \(s) \(domains)"
        case .setWebProxyEndpoint:
            guard values.count >= 5 else { throw PrivilegeClientError.executionFailed("setWebProxyEndpoint requires service, kind, host, port, state") }
            // Same rules the helper applies, for the same reason: this script
            // runs as root. `state` is the argument that matters most — it is
            // interpolated bare, because `networksetup` wants a literal
            // `on`/`off` and quoting it would be the only unquoted-looking
            // value in the file. Validating it is what makes that safe. The
            // helper-client path validated first and this one did not, so
            // `AppleScriptPrivilegeClient` — the default `privilegeClient` for
            // `SystemProxyManager` — was the unguarded way in.
            guard HelperInputValidator.validateServiceName(values[0]) else { throw PrivilegeClientError.executionFailed("invalid service name") }
            guard HelperInputValidator.validateWebProxyKind(values[1]) else { throw PrivilegeClientError.executionFailed("invalid web proxy kind") }
            guard HelperInputValidator.validateOptionalEndpoint(host: values[2], port: values[3]) else { throw PrivilegeClientError.executionFailed("invalid web proxy endpoint") }
            guard HelperInputValidator.validateProxyState(values[4]) else { throw PrivilegeClientError.executionFailed("invalid proxy state") }
            let s = values[0].shellQuoted
            let kind = values[1]
            let host = values[2], port = values[3], state = values[4]
            let setter = kind == "web" ? "-setwebproxy" : "-setsecurewebproxy"
            let stateSetter = kind == "web" ? "-setwebproxystate" : "-setsecurewebproxystate"
            var script = ""
            if HelperInputValidator.isEmptyListSentinel(host) {
                script += "/usr/sbin/networksetup \(setter) \(s) '' 0\n"
            } else if !host.isEmpty {
                script += "/usr/sbin/networksetup \(setter) \(s) \(host.shellQuoted) \(port.shellQuoted)\n"
            }
            // State last — `-setwebproxy` enables the proxy as a side effect.
            script += "/usr/sbin/networksetup \(stateSetter) \(s) \(state)"
            return script
        case .setAutoproxy:
            guard values.count >= 3 else { throw PrivilegeClientError.executionFailed("setAutoproxy requires service, url, state") }
            // As above: `state` reaches a root shell uninterpolated-safe only
            // because it is checked here. An empty URL is the "write only the
            // state" form, so it is the one value allowed to be absent.
            guard HelperInputValidator.validateServiceName(values[0]) else { throw PrivilegeClientError.executionFailed("invalid service name") }
            guard values[1].isEmpty || HelperInputValidator.validateAutoproxyURL(values[1]) else { throw PrivilegeClientError.executionFailed("invalid autoproxy URL") }
            guard HelperInputValidator.validateProxyState(values[2]) else { throw PrivilegeClientError.executionFailed("invalid proxy state") }
            let s = values[0].shellQuoted
            let url = values[1], state = values[2]
            var script = ""
            if !url.isEmpty {
                script += "/usr/sbin/networksetup -setautoproxyurl \(s) \(url.shellQuoted)\n"
            }
            // State last — `-setautoproxyurl` enables autoproxy as a side effect.
            script += "/usr/sbin/networksetup -setautoproxystate \(s) \(state)"
            return script
        case .setAutoproxyURL:
            guard values.count >= 2 else { throw PrivilegeClientError.executionFailed("setAutoproxyURL requires service and URL") }
            let s = values[0].shellQuoted, url = values[1].shellQuoted
            return """
            /usr/sbin/networksetup -setautoproxyurl \(s) \(url)
            /usr/sbin/networksetup -setautoproxystate \(s) on
            """
        case .disableAutoproxy:
            guard let service = values.first else { throw PrivilegeClientError.executionFailed("disableAutoproxy requires service") }
            return "/usr/sbin/networksetup -setautoproxystate \(service.shellQuoted) off"
        case .setDNSServers:
            guard values.count >= 2 else { throw PrivilegeClientError.executionFailed("setDNSServers requires service and servers") }
            let s = values[0].shellQuoted
            let servers = values.dropFirst().map { $0.shellQuoted }.joined(separator: " ")
            return "/usr/sbin/networksetup -setdnsservers \(s) \(servers)"
        case .startDNSRelay, .stopDNSRelay, .startTCPRelay, .stopTCPRelay:
            throw PrivilegeClientError.executionFailed("Relay commands require the privileged helper")
        case .ping:
            return "true"
        }
    }
}

/// Communicates with the installed LaunchDaemon helper via Unix domain socket.
/// Falls back to AppleScript when the helper is not installed or unreachable.
package final class HelperToolPrivilegeClient: PrivilegeClient, @unchecked Sendable {
    private let fallback: AppleScriptPrivilegeClient
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let socketPath: String
    private let binaryPath: String
    private let resolverDirectory: String
    private let transactionMilliseconds: Int

    // A refusal — either kind — returns on the first reply. There is no
    // sleep-and-retry for `noConsoleUser` in here, on purpose: most callers
    // of `execute` are still synchronous on the MainActor (the hosts' start
    // and stop paths, `ProxyOrchestrator`'s relay calls; #47 lists them), so
    // a wait here is a frozen UI that cannot even draw the "waiting for a
    // login session" state it is waiting for. And the moment is rarer than it looks: the app and the
    // daemon both run as the user and start after the session exists, so
    // `SCDynamicStoreCopyConsoleUser` already names them. The refusal is
    // surfaced as state (`Status.waitingForConsoleUser`) and the hosts'
    // reconcile paths — the 30 s health tick, wake and VPN changes — re-issue
    // the work, which is how every other transient is handled here.

    /// - Parameter eventSink: notified when the helper cannot be reached and
    ///   the AppleScript fallback takes over. Optional only so the many
    ///   `HelperToolPrivilegeClient()` call sites in tests stay unchanged;
    ///   production hosts should pass one, because a silent degrade to an
    ///   admin prompt is exactly the kind of recovery `AGENTS.md` requires an
    ///   event for.
    /// - Parameters:
    ///   - socketPath: injectable only so a test can stand up its own helper
    ///     on a temporary socket; production uses `HelperConstants.socketPath`.
    ///   - fallback: the AppleScript client used when the helper is
    ///     unreachable; injectable so a test can prove it was *not* used.
    ///   - transactionMilliseconds: injectable so a test of a helper that
    ///     never answers does not take the production forty seconds.
    ///   - binaryPath: where `status` looks for the installed helper;
    ///     injectable only so a test or pm-sim can read `status` against its
    ///     own socket without the real install.
    package init(
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        socketPath: String = HelperConstants.socketPath,
        resolverDirectory: String = "/etc/resolver",
        fallback: AppleScriptPrivilegeClient = AppleScriptPrivilegeClient(),
        transactionMilliseconds: Int = HelperTransactionBudget.clientMilliseconds,
        binaryPath: String = HelperConstants.binaryInstallPath
    ) {
        self.eventSink = eventSink
        self.socketPath = socketPath
        self.resolverDirectory = resolverDirectory
        self.binaryPath = binaryPath
        self.fallback = fallback
        self.transactionMilliseconds = transactionMilliseconds
    }

    package enum Status: Sendable, Equatable {
        case installed
        case outdated
        case notInstalled
        case notResponding
        /// Installed, but the ping ran out of its budget: the helper is
        /// serving another request (another process's, or a command that is
        /// slow to return), or it is wedged. One reading, and inconclusive
        /// (STYLE rule 11): it proves neither a working helper nor a broken
        /// one, so a holder of the last verdict keeps it (`updated(by:)`). A
        /// connect that is refused or a reply that cannot be read is
        /// `notResponding`.
        case busy
        /// Reached, healthy, and declining until someone is logged in at the
        /// console. Transient by nature — see `HelperRefusal.noConsoleUser`.
        case waitingForConsoleUser
        /// Reached and refusing this process for good: its uid is not the
        /// console user's. Not "repair the helper"; the helper is fine.
        case unauthorized
        /// Reached and refusing this *build* (#46): its code signature is not
        /// the one `install-helper.sh` pinned, or the pin is not trustworthy.
        /// Reinstalling from the app re-derives the pin from the running
        /// build (#121), which is the remedy; `message` is the helper's own
        /// explanation.
        case callerNotAccepted(message: String)
        /// Installed and serving, but without a feature this build uses
        /// (`HelperFeature`): it predates them. Everything it had still
        /// works; updating adds the rest.
        case updateAvailable

        package var serves: Bool { self == .installed || self == .updateAvailable }
    }

    package var status: Status {
        guard FileManager.default.fileExists(atPath: binaryPath) else {
            return .notInstalled
        }
        let response: HelperResponse
        do {
            response = try sendRequest(HelperRequest(command: .ping, values: []))
        } catch PrivilegeClientError.timedOut(let message) {
            emitStatusEvent("auth.privilege_helper_busy", "reason=\(message)")
            return .busy
        } catch {
            emitStatusEvent("auth.privilege_helper_not_responding", "reason=\(error.displayDescription)")
            return .notResponding
        }
        let status = Self.status(forPing: response)
        if status == .notResponding {
            emitStatusEvent(
                "auth.privilege_helper_not_responding",
                "reason=ping_failed helper_error=\(response.errorMessage ?? "none")"
            )
        }
        return status
    }

    private func emitStatusEvent(_ name: String, _ detail: String) {
        eventSink?(RuntimeEvent(kind: .auth, event: name, detail: detail))
    }

    /// What a ping's reply says about the helper. A caller-identity refusal
    /// is told apart by `HelperCallerRefusal.messagePrefix`: the wire reason
    /// stays `unauthorized` so apps that predate the pin still stop cleanly.
    package static func status(forPing response: HelperResponse) -> Status {
        switch response.refusal {
        case .noConsoleUser:
            return .waitingForConsoleUser
        case .unauthorized:
            if let message = response.errorMessage, message.hasPrefix(HelperCallerRefusal.messagePrefix) {
                return .callerNotAccepted(message: message)
            }
            return .unauthorized
        case nil:
            break
        }
        guard response.protocolVersion == HelperProtocolVersion.current else {
            return .outdated
        }
        guard response.success else { return .notResponding }
        return Set(HelperFeature.allCases).isSubset(of: response.features ?? []) ? .installed : .updateAvailable
    }

    package func execute(_ operation: PrivilegedOperation, values: [String]) throws {
        try execute(batch: [PrivilegedBatchStep(operation, values)])
    }

    package func execute(batch: [PrivilegedBatchStep]) throws {
        guard !batch.isEmpty else { return }
        // Validate the whole batch before running any of it: a step rejected
        // halfway through would leave the surface in a state no caller asked
        // for, and the fallback would then re-run the steps that already
        // landed.
        let commands = batch.map { (HelperCommand($0.operation), $0.values) }
        for (command, values) in commands {
            try validate(command: command, values: values)
        }

        for (index, (command, values)) in commands.enumerated() {
            do {
                let response = try sendRequest(HelperRequest(command: command, values: values))
                // A refusal is checked before the version guard: the frame
                // is written before the helper reads the request, so it is
                // stamped `current` rather than echoing ours, and a version
                // mismatch on it would read as "unreachable" — the exact
                // misclassification this field exists to end.
                if let refusal = response.refusal {
                    throw refused(refusal, command: command, message: response.errorMessage)
                }
                guard response.protocolVersion == HelperProtocolVersion.current else {
                    throw PrivilegeClientError.communicationFailed(
                        "Helper speaks protocol \(response.protocolVersion), this build speaks \(HelperProtocolVersion.current)."
                    )
                }
                guard response.success else {
                    // The helper ran the command and it failed. Re-running the
                    // same command through osascript would raise an admin
                    // prompt only to fail identically, so this is a real
                    // error, not a reachability problem.
                    throw PrivilegeClientError.executionFailed(response.errorMessage ?? "Command failed")
                }
                // Older helpers acknowledged a failed removal. Require actual
                // absence before releasing ownership, with no fallback prompt (#444).
                if command == .removeDNS, let domain = values.first {
                    var info = stat()
                    guard lstat("\(resolverDirectory)/\(domain)", &info) != 0, errno == ENOENT else {
                        throw PrivilegeClientError.executionFailed("Could not confirm removal of the resolver for \(domain).")
                    }
                }
            } catch {
                // One catch, deliberately, and not two. There used to be a
                // `catch let error as PrivilegeClientError` here and a bare
                // `catch` below it that degraded just the same with no event —
                // so a helper whose reply could not be decoded raised an admin
                // password prompt with nothing in the event stream saying why,
                // against `AGENTS.md`'s rule that recovery carries a structured
                // event explaining how. Merging them makes the event a property
                // of the structure rather than of remembering to add it twice.
                //
                // The helper having *run* the command and reported it failed is
                // the one thing that is not a reachability problem: re-running
                // it through osascript would raise a prompt only to fail
                // identically. Everything else — cannot connect, cannot
                // understand the reply — is worth retrying by another route.
                if let clientError = error as? PrivilegeClientError, !clientError.isHelperUnreachable {
                    throw clientError
                }
                if command == .compareNetworkSettings {
                    eventSink?(RuntimeEvent(kind: .auth, event: "auth.privilege_helper_required", detail: "command=compare-network-settings reason=\(error.displayDescription)"))
                    throw PrivilegeClientError.executionFailed("Location-safe writes require the v5 Conduit helper; reinstall the helper. \(error.displayDescription)")
                }
                // The documented fallback, which until now was unreachable:
                // `sendRequest` throws `helperNotInstalled` on a failed connect
                // and `communicationFailed` on a version mismatch, and both
                // were rethrown by a `catch let error as PrivilegeClientError`
                // placed ahead of the fallback. So a machine with no helper —
                // or one running a helper from before a protocol bump — failed
                // every privileged operation outright instead of asking for an
                // admin password. On a machine that cannot write proxy
                // settings unprivileged that meant teardown cleared nothing.
                eventSink?(
                    RuntimeEvent(
                        kind: .auth,
                        event: "auth.privilege_helper_degraded",
                        detail: "command=\(command.rawValue) reason=\(error.displayDescription) fallback=applescript"
                    )
                )
                // Everything from here on goes through one prompt, including
                // the step that just failed.
                try fallback.execute(batch: Array(batch[index...]))
                return
            }
        }
    }

    private func refused(_ refusal: HelperRefusal, command: HelperCommand, message: String?) -> PrivilegeClientError {
        eventSink?(
            RuntimeEvent(
                kind: .auth,
                event: "auth.privilege_helper_refused",
                detail: "command=\(command.rawValue) reason=\(refusal.rawValue)"
            )
        )
        return .refused(PrivilegeRefusal(refusal), message ?? refusal.rawValue)
    }

    package func dnsRelayStatus() throws -> DNSRelayStatus? {
        let command = HelperCommand.dnsRelayStatus
        guard FileManager.default.fileExists(atPath: binaryPath) else {
            relayStatusUnavailable("reason=not_installed")
            return nil
        }
        let response: HelperResponse
        do {
            response = try sendRequest(HelperRequest(command: command, values: []))
        } catch {
            let failure = error as? PrivilegeClientError ?? .communicationFailed(error.displayDescription)
            relayStatusUnavailable("reason=unreachable error=\(failure.displayDescription)")
            throw failure
        }
        if let refusal = response.refusal {
            throw refused(refusal, command: command, message: response.errorMessage)
        }
        let reason: String
        if response.protocolVersion != HelperProtocolVersion.current {
            reason = "reason=protocol_mismatch protocol=\(response.protocolVersion)"
        } else if !response.success {
            reason = "reason=\(failedStatusReason()) helper_error=\(response.errorMessage ?? "none")"
        } else if let wire = response.dnsRelay, let status = DNSRelayStatus(wire) {
            return status
        } else {
            reason = "reason=unreadable_status"
        }
        relayStatusUnavailable(reason)
        return nil
    }

    /// No AppleScript fallback; an older helper that fails these but answers a ping reads `.unsupported`.
    package func vpnDNSOverride(_ request: VPNDNSOverrideRequest) throws -> VPNDNSOverrideReply {
        guard FileManager.default.fileExists(atPath: binaryPath) else { return .unsupported }
        let (command, values) = request.wire
        try validate(command: command, values: values)
        let response = try sendRequest(HelperRequest(command: command, values: values))
        if let refusal = response.refusal {
            throw refused(refusal, command: command, message: response.errorMessage)
        }
        guard response.protocolVersion == HelperProtocolVersion.current else { return .unsupported }
        if response.success {
            switch request {
            case .arm: return .armed
            case .disarm: return .disarmed
            case .status: return .status(try Self.overrideState(response.vpnDNSOverride))
            }
        }
        let ping = try sendRequest(HelperRequest(command: .ping, values: []))
        if ping.success, !(ping.features ?? []).contains(.vpnDNSOverride) {
            return .unsupported
        }
        throw PrivilegeClientError.executionFailed(response.errorMessage ?? "VPN DNS override failed")
    }

    private static func overrideState(_ wire: HelperVPNDNSOverrideStatus?) throws -> VPNDNSOverrideState? {
        guard let wire else { return nil }
        guard VPNDNSOverrideValidation.isServiceID(wire.serviceID),
              (1...VPNDNSOverrideValidation.maximumServers).contains(wire.servers.count),
              wire.servers.allSatisfy(VPNDNSOverrideValidation.isTunnelServer) else {
            throw PrivilegeClientError.communicationFailed("Unreadable VPN DNS override status from the helper")
        }
        return VPNDNSOverrideState(
            serviceID: wire.serviceID, servers: wire.servers, published: wire.published,
            reason: wire.reason.flatMap(VPNDNSOverrideReason.init(rawValue:))?.rawValue
                ?? wire.reason.map { _ in "unknown" },
            owned: wire.owned,
            port: wire.port.flatMap { (1...65_535).contains($0) ? $0 : nil }
        )
    }

    private func failedStatusReason() -> String {
        do {
            let ping = try sendRequest(HelperRequest(command: .ping, values: []))
            return ping.success && !(ping.features ?? []).contains(.dnsRelayStatus) ? "helper_predates_command" : "helper_error"
        } catch {
            return "helper_error ping_error=\(error.displayDescription)"
        }
    }

    private func relayStatusUnavailable(_ detail: String) {
        eventSink?(RuntimeEvent(kind: .auth, event: "auth.privilege_helper_relay_status_unavailable", detail: detail))
    }

    package func ping() -> Bool {
        guard let response = try? sendRequest(HelperRequest(command: .ping, values: [])) else {
            return false
        }
        return response.success && response.protocolVersion == HelperProtocolVersion.current
    }

    package func sendCommand(_ command: HelperCommand, values: [String]) -> Bool {
        guard (try? validate(command: command, values: values)) != nil else {
            return false
        }
        guard let response = try? sendRequest(HelperRequest(command: command, values: values)) else {
            return false
        }
        return response.success
    }

    private func validate(command: HelperCommand, values: [String]) throws {
        switch command {
        case .compareNetworkSettings:
            guard values.count == 1 else { throw NetworkSettingsError.invalidRequest }
            _ = try NetworkSettingsRequest.decode(values[0])
        case .ping, .dnsRelayStatus, .stopDNSRelay, .stopTCPRelay, .vpnDNSOverrideDisarm, .vpnDNSOverrideStatus:
            return
        case .vpnDNSOverrideArm:
            guard (2...17).contains(values.count), VPNDNSOverrideValidation.isServiceID(values[0]),
                  values.dropFirst().allSatisfy(VPNDNSOverrideValidation.isTunnelServer) else {
                throw PrivilegeClientError.executionFailed("invalid VPN DNS override")
            }
        case .startDNSRelay:
            guard values.count == 1, HelperInputValidator.validatePort(values[0]) else {
                throw PrivilegeClientError.executionFailed("invalid DNS relay target port")
            }
        case .startTCPRelay:
            guard values.count >= 2,
                  HelperInputValidator.validatePort(values[0]),
                  HelperInputValidator.validatePort(values[1]) else {
                throw PrivilegeClientError.executionFailed("invalid TCP relay listen/target port")
            }
            if values.count >= 3, !HelperInputValidator.validateRelayBindHost(values[2]) {
                throw PrivilegeClientError.executionFailed("invalid TCP relay bind host")
            }
        case .applyDNS:
            guard values.count >= 2, HelperInputValidator.validateDomain(values[0]) else {
                throw PrivilegeClientError.executionFailed("invalid DNS resolver domain")
            }
            let servers = values[1].split(separator: ",").map(String.init)
            guard !servers.isEmpty, servers.allSatisfy(HelperInputValidator.validateIPAddress) else {
                throw PrivilegeClientError.executionFailed("invalid DNS resolver server")
            }
            if values.count >= 3, !HelperInputValidator.validatePort(values[2]) {
                throw PrivilegeClientError.executionFailed("invalid DNS resolver port")
            }
        case .removeDNS:
            guard let domain = values.first, HelperInputValidator.validateDomain(domain) else {
                throw PrivilegeClientError.executionFailed("invalid DNS resolver domain")
            }
        case .applySystemProxy:
            guard values.count >= 3,
                  HelperInputValidator.validateServiceName(values[0]),
                  HelperInputValidator.validateIPAddress(values[1]) || HelperInputValidator.validateDomain(values[1]),
                  HelperInputValidator.validatePort(values[2]) else {
                throw PrivilegeClientError.executionFailed("invalid system proxy service, host, or port")
            }
        case .clearSystemProxy, .disableAutoproxy:
            guard let service = values.first, HelperInputValidator.validateServiceName(service) else {
                throw PrivilegeClientError.executionFailed("invalid network service name")
            }
        case .setProxyBypass:
            guard values.count >= 2, HelperInputValidator.validateServiceName(values[0]) else {
                throw PrivilegeClientError.executionFailed("invalid bypass service or empty domain list")
            }
            let domains = Array(values.dropFirst())
            if domains.contains(where: HelperInputValidator.isEmptyListSentinel) {
                guard domains.count == 1 else {
                    throw PrivilegeClientError.executionFailed("'Empty' must be the only bypass domain value")
                }
            } else if !domains.allSatisfy(HelperInputValidator.validateProxyBypassEntry) {
                throw PrivilegeClientError.executionFailed("invalid bypass domain")
            }
        case .setWebProxyEndpoint:
            guard values.count >= 5,
                  HelperInputValidator.validateServiceName(values[0]),
                  HelperInputValidator.validateWebProxyKind(values[1]),
                  HelperInputValidator.validateOptionalEndpoint(host: values[2], port: values[3]),
                  HelperInputValidator.validateProxyState(values[4]) else {
                throw PrivilegeClientError.executionFailed("invalid web proxy service, kind, endpoint, or state")
            }
        case .setAutoproxy:
            guard values.count >= 3,
                  HelperInputValidator.validateServiceName(values[0]),
                  values[1].isEmpty || HelperInputValidator.validateAutoproxyURL(values[1]),
                  HelperInputValidator.validateProxyState(values[2]) else {
                throw PrivilegeClientError.executionFailed("invalid autoproxy service, URL, or state")
            }
        case .setAutoproxyURL:
            guard values.count >= 2,
                  HelperInputValidator.validateServiceName(values[0]),
                  HelperInputValidator.validateAutoproxyURL(values[1]) else {
                throw PrivilegeClientError.executionFailed("invalid autoproxy service or URL")
            }
        case .setDNSServers:
            guard values.count >= 2, HelperInputValidator.validateServiceName(values[0]) else {
                throw PrivilegeClientError.executionFailed("invalid DNS service or servers")
            }
            let servers = Array(values.dropFirst())
            let clears = servers.contains { $0.lowercased() == "empty" }
            if clears {
                guard servers.count == 1 else {
                    throw PrivilegeClientError.executionFailed("'empty' must be the only DNS server value")
                }
            } else if !servers.allSatisfy(HelperInputValidator.validateIPAddress) {
                throw PrivilegeClientError.executionFailed("invalid DNS server")
            }
        }
    }

    /// Installs the helper from the running app with one admin prompt, by
    /// running the installer the app ships: the same `install-helper.sh` a
    /// user runs in Terminal, so the two cannot drift (#121). It copies the
    /// helper, writes the LaunchDaemon and derives the caller pin from this
    /// app, wherever it runs from, refusing a pin that would not accept it.
    /// Returns the caller policy the installer reported.
    package func installHelper() throws -> HelperPinOutcome {
        try installHelper(bundlePath: Bundle.main.bundlePath)
    }

    /// `bundlePath` is a parameter only so a test can point it at a stub app.
    func installHelper(bundlePath: String) throws -> HelperPinOutcome {
        let appPath = try HelperInstallerLocator.appBundlePath(bundlePath: bundlePath)
        let output = try fallback.runPrivilegedScript(Self.installScript(appPath: appPath))
        guard let policy = Self.callerPolicy(fromInstallerOutput: output) else {
            throw PrivilegeClientError.executionFailed(
                "The helper installer finished without reporting its caller policy: \(output.isEmpty ? "no output" : output)"
            )
        }
        return policy
    }

    /// The installer's output goes to stdout when it succeeds, which is
    /// where the policy line is read from, and to stderr when it fails, which
    /// is what `osascript` puts in its error and so in the message shown.
    static func installScript(appPath: String) -> String {
        let installer = appPath + "/" + HelperInstallerLocator.installerPathInBundle
        return """
        out="$(/bin/zsh \(installer.shellQuoted) --source installed --app \(appPath.shellQuoted) 2>&1)"
        rc=$?
        if [ "$rc" -ne 0 ]; then printf '%s\\n' "$out" >&2; else printf '%s\\n' "$out"; fi
        exit "$rc"
        """
    }

    /// The installer's last `caller-policy:` line. `osascript` hands back
    /// `do shell script` output with carriage returns, so both separators
    /// count.
    static func callerPolicy(fromInstallerOutput output: String) -> HelperPinOutcome? {
        let prefix = "caller-policy: "
        return output
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .last { $0.hasPrefix(prefix) }
            .flatMap { HelperPinOutcome(rawValue: String($0.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)) }
    }

    package func uninstallHelper() throws {
        try fallback.runPrivilegedScript(Self.uninstallScript)
    }

    /// `launchctl`'s exit status for a service it has no record of.
    static let launchctlNoSuchService = 113

    /// Stops at the first removal that fails, so a helper or pin left behind
    /// is reported rather than hidden behind a later step's success; the steps
    /// expected to fail carry their own `|| true`. A bootout that fails on a
    /// job launchd has no record of (`launchctl print` exits 113) is that
    /// expected failure. Any other failed bootout stops the uninstall before
    /// anything is deleted: the job is still loaded, or launchd could not say.
    static var uninstallScript: String {
        let service = ("system/" + HelperConstants.serviceLabel).shellQuoted
        return """
        set -e
        if ! launchctl bootout \(service) 2>/dev/null; then
            status=0
            launchctl print \(service) >/dev/null 2>&1 || status=$?
            if [ "$status" -eq 0 ]; then
                echo "launchctl bootout failed and the helper is still loaded, so nothing was removed." >&2
                exit 1
            elif [ "$status" -ne \(Self.launchctlNoSuchService) ]; then
                echo "launchctl bootout failed and launchctl print could not say whether the helper is loaded (exit $status), so nothing was removed." >&2
                exit 1
            fi
        fi
        rm -f \(HelperConstants.binaryInstallPath.shellQuoted) \(HelperConstants.launchdPlistPath.shellQuoted) \(HelperConstants.socketPath.shellQuoted)
        rm -f \(HelperConstants.callerRequirementPath.shellQuoted)
        rmdir \(HelperConstants.callerRequirementDirectory.shellQuoted) 2>/dev/null || true
        rm -f \(HelperConstants.legacyNewsyslogConfPath.shellQuoted) \(HelperConstants.legacyLogPath.shellQuoted) \(HelperConstants.legacyLogPath.shellQuoted).*
        """
    }

    // MARK: - Socket Communication

    /// One transaction at a time from this process. The helper serves one
    /// connection at a time, and the hosts now reach it from more than one
    /// thread: the main actor, the platform work queue, the tunnel forwarder.
    /// A second request sent while the first was being served would sit in
    /// the helper's backlog with its deadline running, and could run out of
    /// time having done nothing wrong. Its fallback would then write the
    /// machine while the request it gave up on was still queued to do the
    /// same. Waiting here instead starts the clock when the helper is ours.
    /// Another process's request can still be ahead of ours; the budget does
    /// not cover that.
    ///
    /// A semaphore rather than a lock because the wait for a turn needs a
    /// bound of its own, on the monotonic clock: some callers are still on
    /// the main actor, and behind a held helper the turns ahead of them are
    /// forty seconds each.
    private static let turn = DispatchSemaphore(value: 1)

    /// One transaction, connect to reply, under one monotonic deadline. Every
    /// step used to block without one: a helper held by another peer, or by a
    /// child that never returned, held this thread for as long.
    ///
    /// The wait for a turn gets the same budget again, so a caller is held
    /// for two budgets at most. One that never got its turn has written
    /// nothing, so its fallback cannot race a request of its own.
    private func sendRequest(_ request: HelperRequest) throws -> HelperResponse {
        guard Self.turn.wait(timeout: .now() + .milliseconds(transactionMilliseconds)) == .success else {
            throw PrivilegeClientError.timedOut(
                "Timed out waiting for a turn after \(transactionMilliseconds) ms; this process's earlier requests are still with the helper"
            )
        }
        defer { Self.turn.signal() }
        return try transact(request)
    }

    private func transact(_ request: HelperRequest) throws -> HelperResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PrivilegeClientError.communicationFailed("Failed to create socket")
        }
        defer { close(fd) }
        // A helper that went away mid-write is an error to report, not a
        // signal; a test runner does not ignore SIGPIPE as the executables do.
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))

        let deadline = HelperLineIO.deadline(afterMilliseconds: transactionMilliseconds)
        if let code = HelperLineIO.connect(fd: fd, path: socketPath, deadline: deadline) {
            guard code == ETIMEDOUT else { throw PrivilegeClientError.helperNotInstalled }
            throw PrivilegeClientError.timedOut(Self.timedOut("connecting", transactionMilliseconds))
        }

        var requestData = try JSONEncoder().encode(request)
        requestData.append(UInt8(ascii: "\n"))
        guard HelperLineIO.writeAll(fd: fd, requestData, deadline: deadline) else {
            // `writeAll` reports a spent deadline and a broken socket alike;
            // the clock tells them apart. Connect and write share the budget,
            // so a slow connect can leave the write none.
            guard HelperLineIO.now() < deadline else {
                throw PrivilegeClientError.timedOut(Self.timedOut("sending the request", transactionMilliseconds))
            }
            throw PrivilegeClientError.communicationFailed("Write failed")
        }

        switch HelperLineIO.readLine(fd: fd, deadline: deadline, maxBytes: 1_048_576) {
        case .line(let responseData):
            return try JSONDecoder().decode(HelperResponse.self, from: responseData)
        case .empty:
            throw PrivilegeClientError.communicationFailed("Empty response")
        case .tooLarge:
            throw PrivilegeClientError.communicationFailed("Response too large: exceeded 1,048,576 byte limit")
        case .deadlineExceeded:
            throw PrivilegeClientError.timedOut(Self.timedOut("waiting for the reply", transactionMilliseconds))
        case .failed(let code):
            throw PrivilegeClientError.communicationFailed("Read failed: \(String(cString: strerror(code)))")
        }
    }

    private static func timedOut(_ step: String, _ milliseconds: Int) -> String {
        "Timed out \(step) after \(milliseconds) ms; the helper is held by another request or a command that does not return"
    }
}

extension HelperCommand {
    package init(_ operation: PrivilegedOperation) {
        switch operation {
        case .compareNetworkSettings:
            self = .compareNetworkSettings
        case .applyDNS:
            self = .applyDNS
        case .removeDNS:
            self = .removeDNS
        case .applySystemProxy:
            self = .applySystemProxy
        case .clearSystemProxy:
            self = .clearSystemProxy
        case .setProxyBypass:
            self = .setProxyBypass
        case .setAutoproxyURL:
            self = .setAutoproxyURL
        case .disableAutoproxy:
            self = .disableAutoproxy
        case .setWebProxyEndpoint:
            self = .setWebProxyEndpoint
        case .setAutoproxy:
            self = .setAutoproxy
        case .setDNSServers:
            self = .setDNSServers
        case .startDNSRelay:
            self = .startDNSRelay
        case .stopDNSRelay:
            self = .stopDNSRelay
        case .startTCPRelay:
            self = .startTCPRelay
        case .stopTCPRelay:
            self = .stopTCPRelay
        case .ping:
            self = .ping
        }
    }
}

/// Resolves the best available source path for the helper binary.
/// What an install left the helper's caller pin as (#121), in the words
/// `install-helper.sh` prints on its `caller-policy:` line.
package enum HelperPinOutcome: String, Sendable, Equatable {
    /// Only programs signed like the app it was installed from, or by the
    /// release certificate, may use the helper.
    case enforced
    /// The app is signed ad-hoc, so there is no certificate to pin and the
    /// pin was removed: any program of the console user may use the helper.
    case unenforced
    /// There was no app to derive a pin from; whatever pin was there stays.
    case unchanged
}

package enum HelperInstallerError: Error, LocalizedError, Equatable {
    case notBundled(String)

    package var errorDescription: String? {
        switch self {
        case .notBundled(let missing):
            return "The helper can only be installed from Conduit.app: \(missing) is missing."
        }
    }
}

/// The running app, as the helper's install source and pin.
package enum HelperInstallerLocator {
    static let installerPathInBundle = "Contents/Resources/install-helper.sh"
    static let helperPathInBundle = "Contents/Library/LaunchServices/" + HelperConstants.serviceLabel

    /// The running app when it carries both the installer and the helper;
    /// throws naming what is missing otherwise, as for `swift run Conduit`.
    static func appBundlePath(bundlePath: String) throws -> String {
        for relative in [installerPathInBundle, helperPathInBundle] {
            let path = bundlePath + "/" + relative
            guard FileManager.default.fileExists(atPath: path) else {
                throw HelperInstallerError.notBundled(path)
            }
        }
        return bundlePath
    }
}

extension PrivilegeRefusal {
    /// The wire reason, read into the kernel's own type. One-to-one today;
    /// a reason a future helper adds decodes as `nil` on the wire and never
    /// reaches here.
    init(_ wire: HelperRefusal) {
        switch wire {
        case .unauthorized: self = .unauthorized
        case .noConsoleUser: self = .noConsoleUser
        }
    }
}

extension VPNDNSOverrideRequest {
    var wire: (HelperCommand, [String]) {
        switch self {
        case .arm(let service, let servers): return (.vpnDNSOverrideArm, [service] + servers)
        case .disarm: return (.vpnDNSOverrideDisarm, [])
        case .status: return (.vpnDNSOverrideStatus, [])
        }
    }
}

extension DNSRelayStatus {
    init?(_ wire: HelperDNSRelayStatus) {
        let verdict: DNSRelayTargetVerdict
        switch wire.target {
        case .notRunning:
            guard !wire.listening, wire.targetPort == nil else { return nil }
            self = .notRunning
            return
        case .refused: verdict = .refused
        case .answered: verdict = .answered
        case .silent: verdict = .silent
        }
        guard wire.listening, let port = wire.targetPort, HelperInputValidator.validatePort(port) else { return nil }
        self = .relaying(targetPort: port, target: verdict)
    }
}

extension HelperToolPrivilegeClient.Status {
    /// The status to hold after `reading`. A `busy` reading proves neither a
    /// working helper nor a broken one (STYLE rule 11), so it keeps the
    /// verdict already held. It stands on its own only where there is none:
    /// before the first conclusive reading, or after one that found no helper
    /// installed, which the binary that `busy` implies contradicts.
    package func updated(by reading: Self) -> Self {
        guard reading == .busy else { return reading }
        switch self {
        case .notInstalled, .busy: return .busy
        default: return self
        }
    }
}

// MARK: - Helper lifecycle seam

/// The helper's lifecycle as the Settings surface sees it: the status it
/// shows, and install / uninstall, which on the real client copy a binary
/// into `/Library/PrivilegedHelperTools` and bootstrap a LaunchDaemon. A
/// seam of its own, apart from `PrivilegeClient`, because a host over a
/// fake machine would otherwise still reach the installed helper through
/// these three calls.
package protocol HelperLifecycleManaging: Sendable {
    var status: HelperToolPrivilegeClient.Status { get }
    func installHelper() throws -> HelperPinOutcome
    func uninstallHelper() throws
}

extension HelperToolPrivilegeClient: HelperLifecycleManaging {}
