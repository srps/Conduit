// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel
import ConduitShared

package enum DNSValidationError: Error, LocalizedError {
    /// Carries the specific reason as well as the name. The old single-payload
    /// case produced "Invalid DNS domain name: foo_bar.example" in a log an
    /// operator then had to guess at; the reason is what tells them which
    /// character to change.
    case invalidDomain(String, reason: DomainNameError)
    case invalidServer(String)

    package var errorDescription: String? {
        switch self {
        case .invalidDomain(let d, let reason):
            return "Invalid DNS domain name '\(d)': \(reason.localizedDescription)"
        case .invalidServer(let s):
            return "Invalid DNS server address: \(s)"
        }
    }
}

/// Raised when resolver-file removals failed. Every removal in the batch was
/// still attempted — see `DNSManager.removeAll` for why stopping at the first
/// failure is the wrong shape here.
package struct DNSRemovalError: Error, LocalizedError {
    package struct Failure: Sendable, Equatable {
        package let domain: String
        package let message: String

        package init(domain: String, message: String) {
            self.domain = domain
            self.message = message
        }
    }

    package let failures: [Failure]

    package init(failures: [Failure]) {
        self.failures = failures
    }

    package var domains: [String] { failures.map(\.domain) }

    package var errorDescription: String? {
        let listed = failures.map { "\($0.domain) (\($0.message))" }.joined(separator: ", ")
        return "Failed to remove \(failures.count) resolver file(s): \(listed). "
             + "Those domains stay overridden until the removal succeeds."
    }
}

package final class DNSManager: @unchecked Sendable {
    /// One operation at a time, as `SystemDNSManager` has had since #72. The
    /// writers record a domain in the journal and then write its file; the
    /// removers remove and then forget, and release the surface once nothing
    /// is recorded. `RuntimeHost` runs every resolver write on its serial
    /// `PlatformWork` queue (#47), but launch recovery's own job and direct
    /// callers of this type still overlap it, so without this a `clear`
    /// could forget a domain between an
    /// `apply`'s record and its write, leaving a file on disk that nothing
    /// names. The host also wraps an operation and the reads that judge it
    /// (`SplitDNSEntryFileRepair.Observation`) in one `serialized` scope.
    /// Recursive because the operations call one
    /// another (`reconcile` ends in `apply`, `apply` may `clearEntryFiles`)
    /// and because `serialized` wraps them.
    private let operations = NSRecursiveLock()

    private let privilegeClient: PrivilegeClient
    /// Where resolver files live. Injectable so tests can exercise the
    /// disk-state paths (`isApplied`, `isCleared`, `entryFilesPresent`, and the
    /// stale-file repair in `apply`) against a temporary directory instead of
    /// needing to write to the real `/etc/resolver`.
    private let resolverDirectory: String
    /// One scope per managed domain, including files still outstanding
    /// after a config edit. A first write over an existing file records its
    /// identity, never its contents. A refused write cannot authorize deleting
    /// that unchanged file even if persisting the refusal fails (#443).
    private let journal: PlatformStateJournal?
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?

    package init(
        privilegeClient: PrivilegeClient = AppleScriptPrivilegeClient(),
        resolverDirectory: String = "/etc/resolver",
        journal: PlatformStateJournal? = nil,
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil
    ) {
        self.eventSink = eventSink
        self.privilegeClient = privilegeClient
        self.resolverDirectory = resolverDirectory
        self.journal = journal
    }

    /// Whether resolver files may still be ours to remove: the journal names
    /// domains, or cannot be read. A journal that has never seen this surface
    /// answers `false`: `recoverLegacyOwnership` settles that state once, at
    /// launch, and every writer records from then on.
    package func hasManagedState() -> Bool {
        guard let journal else { return false }
        return journal.fileState == .unreadable || journal.hasRecords(for: .resolverFile)
    }

    /// Runs `body` as one operation: nothing else this manager does can land
    /// inside it. For a host's check-then-act ("already applied, skip",
    /// "already cleared, skip"), whose check would otherwise be stale by the
    /// time it acted. The reads (`isApplied`, `isCleared`, `hasManagedState`,
    /// `entryFilesPresent`) take no lock on their own: the activation
    /// preflight reads them from a background queue.
    package func serialized<T>(_ body: () throws -> T) rethrows -> T {
        try operations.withLock(body)
    }

    /// The helper replaces a file atomically. The AppleScript fallback
    /// truncates in place, following any symlink, so capture both identities.
    private func resolverIdentity(_ domain: String) throws -> String? {
        func fingerprint(_ info: stat) -> String {
            let modified = info.st_mtimespec
            return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(modified.tv_sec):\(modified.tv_nsec)"
        }

        let path = resolverFilePath(for: domain)
        var entry = stat()
        guard lstat(path, &entry) == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        let identity = fingerprint(entry)
        guard entry.st_mode & S_IFMT == S_IFLNK else { return identity }
        var target = stat()
        guard stat(path, &target) == 0 else {
            let code = errno
            if code == ENOENT { return identity + "/absent" }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return identity + "/" + fingerprint(target)
    }

    /// Claim one domain immediately before its write. A crash or lost reply
    /// can leave a file to clean up. A definitive refusal cannot, and must
    /// not let switch-off remove a file we never touched (#443).
    private func writeResolver(domain: String, servers: String, port: Int? = nil) throws {
        let claimed = try journal?.capturePriorBeforeWrite(
            surface: .resolverFile, scope: domain, value: try resolverIdentity(domain).map { ["resolverIdentity": $0] }
        )
        var values = [domain, servers]
        if let port { values.append(String(port)) }
        do {
            try privilegeClient.execute(.applyDNS, values: values)
        } catch {
            if claimed == true, (error as? PrivilegeOperationFailure)?.refusedBeforeExecution == true {
                journal?.forget(surface: .resolverFile, scope: domain)
            }
            throw error
        }
    }

    /// Removes only the resolver files the journal names as ours, whatever
    /// the config says. This is the switch-off teardown: with resolver
    /// management off, a file for a configured domain that we never wrote is
    /// the user's, and only the journal can tell the two apart. `clear` is the
    /// switch-on teardown and removes the configured domains as well, because
    /// there a lost record must not strand a file. No-op without a journal.
    ///
    /// `configs` matters only when the journal cannot be read, where the
    /// files themselves are scanned instead (`adoptFilesWeWrote`); pass every
    /// config whose domains may be on disk — the caller's previous one too,
    /// when a single save edited the entries and turned the switch off. A
    /// readable journal is trusted as it stands, including one that has
    /// never seen this surface: a user's own file can carry the same
    /// `nameserver` line this app would write, so contents alone are not
    /// evidence of ours, and the switch having been on is not either — it can
    /// be flipped with every runtime stopped and no writer run.
    package func clearRecorded(configs: [ProxyConfig], logger: (any LogSink)?) throws {
        operations.lock()
        defer { operations.unlock() }
        guard let journal else { return }
        if journal.fileState == .unreadable {
            if let adoption = adoptFilesWeWrote(configs: configs, unambiguousOnly: false, because: "the resolver journal is unreadable") {
                logger?.log(.warning, adoption.report, category: .system)
            }
        }
        let recorded = journal.scopes(for: .resolverFile)
        guard !recorded.isEmpty else { return }
        try removeAll(recorded, source: "switch_off", logger: logger)
    }

    /// Records the entry files a start found already in place.
    ///
    /// The hosts gate `apply` on `isApplied`, and a skipped write used to
    /// skip the record with it, so a start after a crash — or after an
    /// installer replaced the app — left files this app wrote with nothing
    /// naming them. `isApplied` has already checked that every entry file
    /// holds exactly what this app writes. With the switch on, the configured
    /// domains are this app's to manage — the switch-on teardown removes them
    /// regardless — so recording them here only changes what a later
    /// switch-off does, and for the better.
    package func adoptAppliedFiles(config: ProxyConfig, vpnConnected: Bool) {
        operations.lock()
        defer { operations.unlock() }
        guard journal != nil else { return }
        for entry in getEntries(from: config, vpnConnected: vpnConnected)
        where FileManager.default.fileExists(atPath: resolverFilePath(for: entry.domain)) {
            journal?.recordPrior(surface: .resolverFile, scope: entry.domain, value: nil)
        }
    }

    /// One-time recovery for files written by a release without per-domain
    /// records, run at launch. Older releases turned resolver management off
    /// without removing their files — the bug this journal surface exists to
    /// fix — so an upgrade can carry them under a switch that is already off,
    /// where no start, stop or quit would look for them.
    ///
    /// Runs only while the journal has never seen this surface, and settles
    /// it either way so it never runs again. What separates an upgrade from a
    /// fresh install is `configFilePredatesLaunch`: a fresh install has no
    /// config file yet and therefore nothing configured that an older release
    /// could have written, so it is settled without a scan and a user's own
    /// resolver files are never judged.
    ///
    /// An upgrade scans the configured domains, but adopts only the files
    /// whose contents no one but this app writes: an intercept file, which
    /// names this app's own loopback forwarder port. An entry file holds
    /// `nameserver` lines for the corporate servers, which a user can and do
    /// write by hand, so with no record there is no evidence either way and
    /// the file is left alone, named in the log so the user can remove it —
    /// an entry file also keeps resolving without this app, where an
    /// intercept file left behind blackholes its domain.
    /// With the switch on, the start path records the entry files it finds
    /// in place (`adoptAppliedFiles`) and manages them from then on. With the
    /// switch off the adopted intercept files are removed now, rather than at
    /// a stop that may never come.
    ///
    /// Returns the decision rather than logging it, so the host can emit the
    /// `platform.launch_recovery_*` event first (`LaunchRecovery.report`).
    package func recoverLegacyOwnership(
        configs: [ProxyConfig],
        configFilePredatesLaunch: Bool,
        resolversManaged: Bool,
        logger: (any LogSink)?
    ) -> LaunchRecoveryOutcome {
        operations.lock()
        defer { operations.unlock() }
        guard let journal else { return .nothingToDo(.noJournal) }
        guard journal.fileState != .unreadable else { return .skipped(.journalUnreadable) }
        guard journal.ownership(of: .resolverFile) == .unknown,
              !journal.hasRecords(for: .resolverFile) else { return .nothingToDo(.alreadySettled) }
        guard configFilePredatesLaunch else {
            journal.markReleased(surface: .resolverFile)
            return .nothingToDo(.freshInstall)
        }
        guard var adoption = adoptFilesWeWrote(
            configs: configs,
            unambiguousOnly: true,
            resolversManaged: resolversManaged,
            because: "this is the first launch of a release that records resolver files"
        ) else { return .nothingToDo(.noJournal) }
        guard !resolversManaged, journal.hasRecords(for: .resolverFile) else { return .adoptedLegacyFiles(adoption) }
        do {
            try clearRecorded(configs: configs, logger: logger)
            adoption.removed = !journal.hasRecords(for: .resolverFile)
        } catch {
            return .failed(reason: "could not remove the resolver files an earlier release left: \(error.displayDescription)")
        }
        return .adoptedLegacyFiles(adoption)
    }

    /// Rebuilds the journal's list of our files from the files themselves.
    ///
    /// A journal that cannot vouch for the surface — unreadable, or written
    /// by a release without records — reads as empty, and "empty" here would
    /// mean "nothing to remove": the one answer that strands. But removing
    /// every configured domain instead would delete a file the user maintains
    /// by hand under a name we also configure, with no evidence it was ours.
    /// The file carries the best evidence available: this app writes exactly
    /// `nameserver` lines for the configured servers (plus a `port` line for
    /// an intercept), so a file with any other contents is positively somebody
    /// else's and is left alone, while a match is taken as ours — which is why
    /// the callers limit when this runs at all, and why `unambiguousOnly`
    /// restricts the match to intercept files, whose contents name this app's
    /// own forwarder port and which nobody writes by hand. Matching
    /// files are recorded, which also rewrites the journal as a readable one,
    /// so a removal that fails below keeps its record and the next teardown
    /// retries it. Nothing matching settles the surface as released rather
    /// than leave it forever suspect.
    ///
    /// Returns what it found, with the log line for it, rather than logging:
    /// at launch the host emits an event first. `nil` without a journal.
    private func adoptFilesWeWrote(
        configs: [ProxyConfig],
        unambiguousOnly: Bool,
        resolversManaged: Bool = false,
        because reason: String
    ) -> LegacyResolverAdoption? {
        guard let journal else { return nil }
        var adopted: [String] = []
        var foreign: [String] = []
        let expectedByDomain = expectedFileContents(configs: configs, includeEntries: !unambiguousOnly)
        for (domain, expected) in expectedByDomain {
            guard let actual = try? String(contentsOfFile: resolverFilePath(for: domain), encoding: .utf8) else { continue }
            if expected.contains(actual.trimmingCharacters(in: .whitespacesAndNewlines)) {
                journal.recordPrior(surface: .resolverFile, scope: domain, value: nil)
                adopted.append(domain)
            } else {
                foreign.append(domain)
            }
        }
        if adopted.isEmpty {
            journal.markReleased(surface: .resolverFile)
        }
        // The entry files this scan declined to judge are named, not passed
        // over: an earlier release may well have written them, and the user
        // is the only one who can tell. Silently leaving them would be the
        // one outcome nobody could act on.
        var unjudged = Set<String>()
        if unambiguousOnly {
            for config in configs {
                for entry in config.dnsEntries
                where entry.enabled && !entry.servers.isEmpty && expectedByDomain[entry.domain] == nil
                    && FileManager.default.fileExists(atPath: resolverFilePath(for: entry.domain)) {
                    unjudged.insert(entry.domain)
                }
            }
        }
        var report = "Recovered resolver ownership from the files themselves because \(reason): \(adopted.count) written by this app"
        if !foreign.isEmpty {
            report += ", \(foreign.count) with other contents left alone (\(foreign.sorted().joined(separator: ", ")))"
        }
        report += "."
        if !unjudged.isEmpty {
            report += " \(unjudged.count) entry file(s) for configured domains left in place, because a user can write the same"
                + " contents by hand: \(unjudged.sorted().joined(separator: ", ")). "
            // With the switch on they are this app's to manage — the next
            // proxy start records the ones that match and removes them at
            // stop — so telling the user to delete them would have them
            // remove a live split-DNS override. Only with the switch off is
            // nothing going to touch them, and only then is the user asked.
            report += resolversManaged
                ? "The next proxy start takes over the ones that match its configuration."
                : "If an earlier Conduit release wrote them, remove them from \(resolverDirectory) yourself."
        }
        return LegacyResolverAdoption(
            adopted: adopted.sorted(), foreign: foreign.sorted(), unjudged: unjudged.sorted(), removed: false, report: report
        )
    }

    /// What this app would have written for each configured domain, across
    /// every config given. A domain configured differently in two configs
    /// matches either rendering.
    private func expectedFileContents(configs: [ProxyConfig], includeEntries: Bool) -> [String: Set<String>] {
        var expected: [String: Set<String>] = [:]
        for config in configs {
            for entry in config.dnsEntries where includeEntries && entry.enabled && !entry.servers.isEmpty {
                expected[entry.domain, default: []]
                    .insert(entry.servers.map { "nameserver \($0)" }.joined(separator: "\n"))
            }
            for domain in getInterceptDomains(from: config, forCleanup: true) {
                expected[domain, default: []].insert("nameserver 127.0.0.1\nport \(config.dnsForwarderPort)")
            }
        }
        return expected
    }

    private func resolverFilePath(for domain: String) -> String {
        "\(resolverDirectory)/\(domain)"
    }

    // MARK: - Validation

    /// Delegates to `DomainNameSyntax`, the package's one domain grammar. This
    /// file used to hold a regex byte-identical to `HelperInputValidator`'s,
    /// which meant the writer and the privileged executor of the same
    /// `/etc/resolver/<domain>` file each carried their own copy of the rule.
    package static func validateDomain(_ domain: String) throws {
        do {
            try DomainNameSyntax.validate(domain)
        } catch {
            throw DNSValidationError.invalidDomain(domain, reason: error)
        }
    }

    /// Same grammar as the helper's `validateIPAddress`, for the same reason
    /// `validateDomain` shares `DomainNameSyntax` with it: this is the writer
    /// and the helper is the privileged executor of the same value, and a
    /// server the app accepts that the helper refuses is a failure with no
    /// cause the user can see. The regexes this replaced accepted
    /// `999.999.999.999` and `::::::`.
    package static func validateServer(_ server: String) throws {
        guard IPAddressSyntax.isLiteral(server) else {
            throw DNSValidationError.invalidServer(server)
        }
    }

    // MARK: - Intercept Rule Processing

    /// Domains whose `/etc/resolver/<domain>` file points the system resolver
    /// at the local DNS forwarder.
    ///
    /// These files are written *only* by `applyInterceptFiles`, which its
    /// callers invoke exclusively once the forwarder and the transparent
    /// proxy are both listening (`ProxyOrchestratorBindings.dnsInterceptReady`).
    /// `apply` must never write them, and `isApplied` must never demand them:
    /// `apply` runs at proxy start, before the forwarder binds — and in the
    /// GUI host, whether or not it ever will, since nothing there acts on
    /// `dnsForwarderEnabled` at launch.
    ///
    /// That flag used to gate this set, which was wrong twice over: it is a
    /// record of "DNS was running when we last exited", not a promise that it
    /// runs now. Quitting with DNS on left it `true` (only `stopDNS` clears
    /// it), so the next proxy start installed `/etc/resolver/cursor.sh` →
    /// `127.0.0.1:5053` with nothing bound to 5053, and every `getaddrinfo`
    /// for an intercepted domain returned ENOTFOUND until the file was
    /// removed by hand. A resolver file outlives the process that wrote it;
    /// it may only make promises the running process is already keeping.
    ///
    /// Clear/isCleared pass `forCleanup: true`: cleanup must derive the set
    /// from the rules alone (including disabled ones), because by cleanup
    /// time the enable flags have typically already flipped false (`stopDNS`
    /// persists `dnsForwarderEnabled = false` before the proxy stops) —
    /// gating cleanup on them strands exactly the stale files described above.
    private func getInterceptDomains(from config: ProxyConfig, forCleanup: Bool = false) -> [String] {
        if !forCleanup {
            guard config.transparentProxyEnabled else { return [] }
        }
        let rules = forCleanup ? config.dnsInterceptRules : config.enabledInterceptRules
        // One derivation, on the model, so `ProxyConfig.validate()` checks the
        // same string this writes. `/etc/resolver/` is a directory, so an empty
        // derived domain is skipped rather than written. Two shapes reach that:
        // a rule the user has added but not yet typed a pattern into, which the
        // boundary deliberately accepts as not-yet-configured; and a bare `*`,
        // which the boundary rejects but which configs written before that
        // validation existed may still carry.
        return rules.map(\.resolverDomain).filter { !$0.isEmpty }
    }

    // MARK: - Entry Processing

    /// Static split-DNS entries (`/etc/resolver/<domain>` → corporate DNS
    /// servers), gated on the VPN being up. The configured servers live
    /// inside the tunnel, but the resolver override applies to *everything*
    /// matching the domain — including the VPN gateway's own public hostname
    /// (e.g. `vpn-gw.corp.example` matched by a `corp.example` entry). With
    /// the VPN down the override sends those lookups to unreachable servers,
    /// so the VPN client cannot resolve its gateway to reconnect: a bootstrap
    /// deadlock only a file removal breaks. Entry files must therefore exist
    /// only while the tunnel that makes their servers reachable is up.
    private func getEntries(from config: ProxyConfig, vpnConnected: Bool) -> [DomainDNSEntry] {
        guard vpnConnected else { return [] }
        return config.dnsEntries.filter(\.enabled).filter { !$0.servers.isEmpty }
    }

    // MARK: - State Detection

    /// Whether `apply` has nothing left to do. Callers use it to skip the
    /// apply step, so it has to account for everything `apply` does — which
    /// since the stranded-file sweep includes *removing* files, not only
    /// writing them.
    ///
    /// Intercept files are deliberately absent from this check — `apply` does
    /// not write them (see `getInterceptDomains`), so requiring them here would
    /// make the caller's "already configured, skip" test permanently false
    /// whenever DNS is stopped.
    package func isApplied(config: ProxyConfig, vpnConnected: Bool) -> Bool {
        let enabledEntries = getEntries(from: config, vpnConnected: vpnConnected)

        guard !enabledEntries.isEmpty else {
            // Nothing to write. That is not the same as nothing to do: with the
            // VPN down `apply` sweeps entry files a previous run stranded, and
            // reporting "already applied" here skips exactly that repair. The
            // GUI host guards its `apply` call with this method, so answering
            // `true` unconditionally made the sweep unreachable in the one host
            // and the one state it exists for.
            return !entryFilesPresent(config: config)
        }

        return enabledEntries.allSatisfy { entry in
            let expected = entry.servers.map { "nameserver \($0)" }.joined(separator: "\n")
            let filePath = resolverFilePath(for: entry.domain)
            guard let actual = try? String(contentsOfFile: filePath, encoding: .utf8) else { return false }
            return actual.trimmingCharacters(in: .whitespacesAndNewlines)
                == expected.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    package func isCleared(config: ProxyConfig) -> Bool {
        let enabledEntries = config.dnsEntries.filter(\.enabled)
        let interceptDomains = getInterceptDomains(from: config, forCleanup: true)

        let entriesCleared = enabledEntries.allSatisfy { entry in
            !FileManager.default.fileExists(atPath: resolverFilePath(for: entry.domain))
        }

        let interceptCleared = interceptDomains.allSatisfy { domain in
            !FileManager.default.fileExists(atPath: resolverFilePath(for: domain))
        }

        // A recorded domain the config no longer names is still ours on disk;
        // without this a host guarding `clear` on `isCleared` would skip it.
        let recordedCleared = (journal?.scopes(for: .resolverFile) ?? []).allSatisfy { domain in
            !FileManager.default.fileExists(atPath: resolverFilePath(for: domain))
        }

        return entriesCleared && interceptCleared && recordedCleared
    }

    // MARK: - Apply / Clear

    /// Writes the static split-DNS entry files at proxy start. Intercept-rule
    /// files are *not* written here — they belong to the DNS start path, which
    /// runs once the forwarder they point at is actually listening. See
    /// `getInterceptDomains`.
    package func apply(config: ProxyConfig, logger: (any LogSink)?, vpnConnected: Bool) throws {
        operations.lock()
        defer { operations.unlock() }
        let enabledEntries = getEntries(from: config, vpnConnected: vpnConnected)

        if !vpnConnected, !config.dnsEntries.filter(\.enabled).isEmpty {
            // Repair, not just defer. Entry files outlive the process that
            // wrote them: a `SIGKILL`, an installer swapping the app, or a run
            // that ended without a clean stop all strand them on disk with no
            // in-memory record. Left there with the VPN down, each one sends
            // its whole domain to servers only the tunnel can reach —
            // blackholing those lookups for every process on the machine, the
            // VPN gateway's own hostname included when it falls under a
            // managed domain. Nothing else sweeps them: the VPN transition
            // handler only fires on a state *flip*, so files stranded while
            // the VPN is already down stay stranded. A start is the one moment
            // that can be relied on to fix it.
            if entryFilesPresent(config: config) {
                try clearEntryFiles(config: config, logger: logger)
            }
            logger?.log(.notice, "Split-DNS entry files deferred until the VPN connects (their servers are tunnel-internal).", category: .system)
        }

        guard !enabledEntries.isEmpty else {
            if vpnConnected || config.dnsEntries.filter(\.enabled).filter({ !$0.servers.isEmpty }).isEmpty {
                if config.enabledInterceptRules.isEmpty {
                    logger?.log(.warning, "DNS resolver management skipped because no internal DNS servers or intercept rules are configured.", category: .system)
                } else {
                    // Not a misconfiguration: intercept-only setups are normal.
                    // Their resolver files are written by the DNS start path.
                    logger?.log(.debug, "No split-DNS entry files to write; intercept resolver files are owned by the DNS start path.", category: .system)
                }
            }
            return
        }

        for entry in enabledEntries {
            try Self.validateDomain(entry.domain)
            for server in entry.servers {
                try Self.validateServer(server)
            }
        }

        try journal?.requireReadableForApply()
        for entry in enabledEntries {
            try writeResolver(domain: entry.domain, servers: entry.servers.joined(separator: ","))
        }

        logger?.log(.notice, "Applied split-DNS resolver files for \(enabledEntries.count) domain(s).", category: .system)
    }

    package func clear(config: ProxyConfig, logger: (any LogSink)?) throws {
        operations.lock()
        defer { operations.unlock() }
        let enabledEntries = config.dnsEntries.filter(\.enabled)
        let interceptDomains = getInterceptDomains(from: config, forCleanup: true)
        // The config names what we *would* write today; the journal names
        // what we *did* write. A domain edited out of the config by hand, or
        // one whose removal failed last time, is only in the second list.
        let recorded = journal?.scopes(for: .resolverFile) ?? []
        let domains = enabledEntries.map(\.domain) + interceptDomains + recorded

        guard !domains.isEmpty else { return }

        try removeAll(domains, source: "clear", logger: logger)
    }

    // MARK: - Reconcile (config edits while running)

    /// Applies the delta between two configs: removes resolver files that were
    /// (or may have been) managed under `old` but are no longer wanted under
    /// `new`, then applies `new`'s entry files. Domains present in both configs
    /// are rewritten in place — never removed first — so a running system
    /// keeps resolving them throughout. This is what makes DNS config edits
    /// take effect without a Conduit restart.
    /// Removes resolver files the new config no longer wants, then writes the
    /// entry files it does.
    ///
    /// Intercept files are represented in `newDomains` so a surviving rule is
    /// not mistaken for stale, but this never *writes* them — `apply` doesn't,
    /// by design. A DNS-affecting config change (a new `dnsForwarderPort`, in
    /// particular) therefore leaves their contents untouched here, and the
    /// caller must refresh them against the restarted listeners: see the
    /// `dnsInterceptReady` branch in `AppState.applyConfigChange` /
    /// `DaemonRuntimeHost`.
    package func reconcile(old: ProxyConfig, new: ProxyConfig, logger: (any LogSink)?, vpnConnected: Bool) throws {
        operations.lock()
        defer { operations.unlock() }
        let oldDomains = Set(
            old.dnsEntries.filter(\.enabled).map(\.domain)
                + getInterceptDomains(from: old, forCleanup: true)
        )
        let newDomains = Set(
            getEntries(from: new, vpnConnected: vpnConnected).map(\.domain)
                + getInterceptDomains(from: new)
        )

        let stale = oldDomains.subtracting(newDomains).sorted()
        var removalError: Error?
        do {
            try removeAll(stale, source: "config_change", logger: logger)
        } catch {
            removalError = error
        }
        guard !newDomains.isEmpty else {
            if let removalError { throw removalError }
            return
        }

        // The migration is attempted even when part of the sweep failed. The
        // two sets are disjoint by construction — `stale` is `old - new` — so a
        // file we could not remove is never one this is about to write, and
        // leaving the new config unapplied on top of a half-swept machine is
        // the worse of the two states. `removeAll` has already logged each
        // domain it left behind; the aggregate is rethrown afterwards so the
        // caller still sees the failure, just not instead of the migration.
        do {
            try apply(config: new, logger: logger, vpnConnected: vpnConnected)
        } catch {
            // Only one error can be thrown, and the caller asked for the
            // migration, so that failure is the one that travels. The sweep's
            // aggregate would otherwise vanish here — and naming the stranded
            // files is the whole point of having it — so it is logged before the
            // apply error goes up.
            if let removalError {
                logger?.log(
                    .warning,
                    "The stale-file sweep also failed: \(removalError.localizedDescription)",
                    category: .system
                )
            }
            throw error
        }
        if let removalError { throw removalError }
    }

    // MARK: - VPN-lifecycle entry files

    /// Whether any static split-DNS entry file is on disk right now.
    ///
    /// Disk truth, not bookkeeping: these files outlive the process that wrote
    /// them. A `SIGKILL`, an installer swapping the app, or a start that failed
    /// after they were applied all leave them behind with no in-memory record,
    /// and each one blackholes its domain for every process on the machine
    /// until someone removes it. Callers deciding whether there is anything to
    /// clean up have to ask the filesystem.
    package func entryFilesPresent(config: ProxyConfig) -> Bool {
        config.dnsEntries
            .filter(\.enabled)
            .contains { FileManager.default.fileExists(atPath: resolverFilePath(for: $0.domain)) }
    }

    /// Writes only the static split-DNS entry files. Called when the VPN
    /// transitions to connected while the proxy is running: `apply` deferred
    /// them while the tunnel (and thus their servers) was unreachable.
    package func applyEntryFiles(config: ProxyConfig, logger: (any LogSink)?) throws {
        operations.lock()
        defer { operations.unlock() }
        let entries = getEntries(from: config, vpnConnected: true)
        guard !entries.isEmpty else { return }
        for entry in entries {
            try Self.validateDomain(entry.domain)
            for server in entry.servers {
                try Self.validateServer(server)
            }
        }
        try journal?.requireReadableForApply()
        for entry in entries {
            try writeResolver(domain: entry.domain, servers: entry.servers.joined(separator: ","))
        }
        logger?.log(.notice, "Applied \(entries.count) split-DNS entry file(s) now that the VPN is connected.", category: .system)
    }

    /// Removes only the static split-DNS entry files. Called when the VPN
    /// disconnects: their servers are tunnel-internal, and leaving the
    /// override in place blackholes every lookup under those domains —
    /// including the VPN gateway's own public hostname when it falls under a
    /// managed domain, which deadlocks reconnection (see `getEntries`).
    package func clearEntryFiles(config: ProxyConfig, logger: (any LogSink)?) throws {
        operations.lock()
        defer { operations.unlock() }
        let entries = config.dnsEntries.filter(\.enabled)
        guard !entries.isEmpty else { return }
        try removeAll(entries.map(\.domain), source: "vpn_disconnected", logger: logger)
    }

    /// Removes the resolver files the journal names as ours whose domain the
    /// config no longer names at all, as an enabled entry or an intercept
    /// rule. For `SplitDNSEntryFileRepair`: a removal that failed during a
    /// helper outage keeps its record, and if the entry is deleted or
    /// disabled before the helper comes back, `clearEntryFiles` no longer
    /// names it, so the retry would report a repair over a file still on disk.
    /// No-op without a journal.
    package func clearUnconfiguredRecordedFiles(config: ProxyConfig, logger: (any LogSink)?) throws {
        operations.lock()
        defer { operations.unlock() }
        let unconfigured = unconfiguredRecordedDomains(config: config)
        guard !unconfigured.isEmpty else { return }
        try removeAll(unconfigured, source: "unconfigured", logger: logger)
    }

    /// Whether a file `clearUnconfiguredRecordedFiles` would remove is still
    /// on disk. Disk truth, like `entryFilesPresent`, and lock-free like the
    /// other reads. A host asks it before it settles a pending repair on an
    /// operation that does not sweep those files (a VPN flip, a start), and
    /// after a stop's clear failed, which a deleted entry's file can be
    /// behind even when every configured entry file is gone.
    package func unconfiguredRecordedFilesPresent(config: ProxyConfig) -> Bool {
        unconfiguredRecordedDomains(config: config).contains {
            FileManager.default.fileExists(atPath: resolverFilePath(for: $0))
        }
    }

    /// Domains the journal names as ours that the config names neither as an
    /// entry this app writes (enabled, with servers, as in `getEntries`) nor
    /// as an intercept rule it keeps (enabled, under the transparent proxy,
    /// as `reconcile`'s `newDomains` counts them). An enabled entry with no
    /// servers is never written, and a disabled rule's file is removed by
    /// `reconcile`, so a file left for either is as stale as a deleted
    /// entry's, and no later reconcile removes it.
    ///
    /// A recorded spelling that differs from a configured domain only in case
    /// is configured when both names are one file, as on the default
    /// case-insensitive volume: an edit that only recapitalizes an entry
    /// leaves the old spelling's record, and removing it would unlink the
    /// file just written under the new one. On a case-sensitive volume the
    /// two are distinct files and the old one is stale. A trailing dot is
    /// not folded: `/etc/resolver/<domain>.` is a different file everywhere.
    private func unconfiguredRecordedDomains(config: ProxyConfig) -> [String] {
        guard let journal else { return [] }
        let written = config.dnsEntries.filter { $0.enabled && !$0.servers.isEmpty }.map(\.domain)
        let named = written + getInterceptDomains(from: config)
        let exact = Set(named)
        var byFolded: [String: [String]] = [:]
        for domain in named { byFolded[domain.lowercased(), default: []].append(domain) }
        return journal.scopes(for: .resolverFile).filter { recorded in
            guard !exact.contains(recorded) else { return false }
            let sameFile = byFolded[recorded.lowercased(), default: []].contains {
                isSameFile(resolverFilePath(for: recorded), resolverFilePath(for: $0))
            }
            return !sameFile
        }
    }

    /// Whether two paths name one existing file (device and inode).
    private func isSameFile(_ first: String, _ second: String) -> Bool {
        var a = stat(), b = stat()
        guard lstat(first, &a) == 0, lstat(second, &b) == 0 else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    /// Writes only the intercept-rule resolver files. The sole writer of
    /// these files.
    ///
    /// Contract for callers: invoke this only when
    /// `ProxyOrchestratorBindings.dnsInterceptReady` is true — the forwarder
    /// bound *and* the transparent proxy accepting. The file tells the system
    /// resolver that `<domain>` is answered at `127.0.0.1:<port>`, and the
    /// forwarder answers with the intercept IP; a file written while either
    /// listener is down blackholes the domain for every client on the machine
    /// and survives the process that wrote it. `stopDNS` pairs this with
    /// `clearInterceptFiles`.
    package func applyInterceptFiles(config: ProxyConfig, logger: (any LogSink)?) throws {
        operations.lock()
        defer { operations.unlock() }
        let interceptDomains = getInterceptDomains(from: config)
        guard !interceptDomains.isEmpty else { return }
        for domain in interceptDomains {
            try Self.validateDomain(domain)
        }
        try journal?.requireReadableForApply()
        for domain in interceptDomains {
            try writeResolver(domain: domain, servers: "127.0.0.1", port: config.dnsForwarderPort)
        }
        logger?.log(.notice, "Applied \(interceptDomains.count) intercept resolver file(s) for the DNS forwarder.", category: .system)
    }

    /// The single place that decides whether intercept resolver files may
    /// exist: they do exactly while the DNS forwarder and the transparent
    /// proxy are both listening. A file that outlives its listeners turns
    /// every intercepted domain into ENOTFOUND (forwarder down) or a refused
    /// connection (transparent proxy down) for every process on the machine,
    /// and `/etc/resolver` survives the process — so err toward removing them.
    ///
    /// Both hosts used to carry this as a twin reading the orchestrator's
    /// snapshot. It takes the two readings as values now, because the hosts
    /// run it on their `PlatformWork` queue, off the actor that owns the
    /// snapshot: they read it before queueing (never the lagging presentation
    /// mirror, which at the instant `startDNS` returns still shows the
    /// transparent proxy unbound and would withhold the files from a healthy
    /// stack).
    ///
    /// - Parameters:
    ///   - interceptReady: `ProxyOrchestratorBindings.dnsInterceptReady`.
    ///   - forwarderRunning: whether the forwarder claims to be up, which is
    ///     the only case where "not ready" is a surprise worth a warning; at
    ///     proxy start it has not been asked to bind yet, and this call is
    ///     there purely to sweep files a killed instance stranded.
    package func refreshInterceptFiles(
        config: ProxyConfig,
        interceptReady: Bool,
        forwarderRunning: Bool,
        logger: (any LogSink)?
    ) throws {
        operations.lock()
        defer { operations.unlock() }
        guard interceptReady else {
            if forwarderRunning, !config.enabledInterceptRules.isEmpty {
                logger?.log(
                    .warning,
                    "DNS forwarder is running but the transparent proxy is not listening — intercept resolver files withheld rather than blackhole \(config.enabledInterceptRules.count) domain(s).",
                    category: .system
                )
            }
            try clearInterceptFiles(config: config, logger: logger)
            return
        }
        try applyInterceptFiles(config: config, logger: logger)
    }

    /// Removes only the intercept-rule resolver files (all rules, enabled or
    /// not). Called from the DNS stop path so `*.cursor.sh`-style domains
    /// never keep pointing at a forwarder that is no longer listening, while
    /// the static split-DNS entry files (which do not depend on the
    /// forwarder) stay in place for the still-running proxy.
    ///
    /// Also runs at proxy start, to sweep files a killed instance stranded.
    /// Removal is idempotent (the helper unlinks with `try?`), so this makes
    /// no claim that a file was there — hence "cleared", not "removed".
    package func clearInterceptFiles(config: ProxyConfig, logger: (any LogSink)?) throws {
        operations.lock()
        defer { operations.unlock() }
        let interceptDomains = getInterceptDomains(from: config, forCleanup: true)
        guard !interceptDomains.isEmpty else { return }
        try removeAll(interceptDomains, source: "intercept", logger: logger)
    }

    // MARK: - Removal

    /// Removes every domain in the list, then reports what failed.
    ///
    /// Fail-fast is wrong for removals specifically. Each `rm -f` is
    /// independent and idempotent, so there is no ordering reason for one
    /// failure to cancel the rest — and a `/etc/resolver/<domain>` left behind
    /// is not inert. It points the system resolver at a forwarder that is no
    /// longer listening, which blackholes that domain for every process on the
    /// machine (see `getEntries`). `clearEntryFiles` is the sharp case: it runs
    /// on VPN-down, nothing re-runs it, and one early failure would strand
    /// every domain after it — including, when the gateway's own hostname falls
    /// under a managed domain, the name the VPN needs in order to reconnect.
    ///
    /// The *apply* loops keep their fail-fast behaviour deliberately:
    /// `isApplied` reports a partial apply as not-applied and the start path
    /// guards on it, so those repair themselves at the next start. Removals
    /// have no equivalent retry.
    ///
    /// This is also what `TunnelResolverManager.removeAll` and
    /// `SystemDNSManager.clear` already do; `DNSManager` was the outlier.
    ///
    /// Validation belongs *inside* the loop for the same reason. Checked in a
    /// pass ahead of it, one unusable name aborted the whole batch — the exact
    /// failure this function exists to prevent, and worse than the interleaved
    /// loop it replaced. An unusable name is reachable without anyone mistyping
    /// a domain: an intercept pattern like `*.exa mple.com` yields
    /// `exa mple.com`, deleting the rule makes it stale, and the sweep for
    /// every *other* stale domain used to die with it. (`*.foo_bar.example`
    /// used to be the example here. It no longer is — `DomainNameSyntax`
    /// accepts underscores — but the shape survives, which is why the
    /// interleaving stays.)
    private func removeAll(_ domains: [String], source: String, logger: (any LogSink)?) throws {
        // Deduplicated, order preserved. `clear` concatenates the entry domains
        // and the intercept domains, and a domain configured as both would
        // otherwise be counted twice in the aggregate — "failed to remove 2
        // resolver file(s)" for one file. Removing twice is harmless because
        // removal is idempotent; miscounting it to the operator is not.
        var seen = Set<String>()
        let unique = domains.filter { seen.insert($0).inserted }

        var removed = 0
        var failures: [DNSRemovalError.Failure] = []
        for domain in unique {
            // An unusable name is warned about but is *not* a removal failure.
            // No file of ours can exist under it — every writer validates first —
            // so nothing is stranded and the teardown did in fact achieve what it
            // set out to. Counting it as a failure made a clean teardown report as
            // failed, and made the aggregate's "those domains stay overridden"
            // false for that entry. The broken thing is the config, which is #68's
            // subject; not silent, because this names it at `.warning`.
            do {
                try Self.validateDomain(domain)
            } catch {
                logger?.log(
                    .warning,
                    "Skipped removing \(domain): \(error.localizedDescription). No resolver file can have been "
                        + "written under that name, so nothing is left overridden — but the config entry that "
                        + "produced it is unusable and will never take effect.",
                    category: .system
                )
                continue
            }

            do {
                if case .wasPresent(let prior) = journal?.prior(surface: .resolverFile, scope: domain),
                   let original = prior["resolverIdentity"], try resolverIdentity(domain) == original {
                    journal?.forget(surface: .resolverFile, scope: domain)
                    continue
                }
                try privilegeClient.execute(.removeDNS, values: [domain])
                removed += 1
                // Only after the file is gone. A record dropped over a failed
                // removal is a file we wrote with nothing left saying so.
                journal?.forget(surface: .resolverFile, scope: domain)
            } catch {
                failures.append(.init(domain: domain, message: error.localizedDescription))
                logger?.log(
                    .warning,
                    "Failed to remove \(resolverFilePath(for: domain)): \(error.localizedDescription). "
                        + "Lookups under \(domain) stay overridden for every process on this machine until it is removed.",
                    category: .system
                )
            }
        }
        // Every record gone means nothing of ours is left on this surface,
        // whether this call removed the last file or an earlier one did. A
        // failed removal keeps its record, so this never releases over one.
        if let journal, !journal.hasRecords(for: .resolverFile) {
            journal.markReleased(surface: .resolverFile)
        }
        if !unique.isEmpty {
            let skipped = unique.count - removed - failures.count
            let event = RuntimeEvent(kind: .config, event: "platform.resolver_cleanup",
                                     detail: "source=\(source) removed=\(removed) skipped=\(skipped) failed=\(failures.count)")
            eventSink?(event)
            logger?.log(.notice, "Resolver cleanup: \(event.detail ?? "")", category: .system)
        }
        guard failures.isEmpty else { throw DNSRemovalError(failures: failures) }
    }
}
