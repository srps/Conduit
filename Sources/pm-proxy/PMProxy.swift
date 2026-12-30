// SPDX-License-Identifier: Apache-2.0
import ConduitControl
import Darwin
import Foundation
import NIOConcurrencyHelpers
import ProxyAuth
import ProxyControlBridge
import ProxyKernel
import ConduitShared
import ProxyPAC

@main
enum PMProxy {
    @RuntimeActor
    private static var retainedSources: [AnyObject] = []

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        EventLoopBudget.apply()

        let args = CommandLine.arguments

        if args.contains("--help") || args.contains("-h") {
            print("""
            pm-proxy - headless Conduit runtime for isolated testing

            USAGE: pm-proxy [OPTIONS]

            OPTIONS:
              --config <path>       Path to Conduit config.json
              --config-json <json>  Inline JSON config (overrides file-based config)
              --state-dir <path>    Directory for config.json and saved runtime state
              --port <port>         HTTP proxy port override (use 0 for ephemeral)
              --socks-port <port>   SOCKS5 port override and enable SOCKS5
              --dns-port <port>     DNS forwarder port override and enable DNS
              --host <host>         Host to bind proxy and DNS listeners to
              --status-interval <s> Emit changed status at most every N seconds (min 0.1)
              --assert-ready-under-ms <ms>
                                    Exit non-zero if startup-to-ready exceeds this budget
              --exit-after-ready    Stop immediately after writing the ready event/files
              --minimal             Start with vendor-neutral config (no upstreams, direct-only)
              --verbose             Enable verbose stderr logging
              --help, -h            Show this help

            ENVIRONMENT:
              PM_CONFIG_DIR         Default state directory when --state-dir is omitted

            EXAMPLES:
              pm-proxy --port 0
              pm-proxy --state-dir /tmp/pm-test --port 0 --dns-port 0
              pm-proxy --minimal --port 0 --status-interval 2
              pm-proxy --minimal --port 0 --exit-after-ready --assert-ready-under-ms 200
              pm-proxy --config-json '{"localPort":0}'

            The CLI starts the HTTP proxy and optionally starts SOCKS5, DNS, and protocol tunnels
            from the supplied config. It never applies system proxy settings, shell environment
            changes, DNS resolver changes, login items, or privileged helper actions.
            """)
            return
        }

        let processStartedAt = Date()

        Task { @RuntimeActor in
            let environment = runtimeEnvironment(from: args)
            var config: ProxyConfig
            do {
                config = try loadConfig(from: args, environment: environment)
            } catch {
                let failure = error as? ConfigurationLoadError ?? ConfigurationLoadError(source: environment.configFile.path, reason: error.localizedDescription)
                let failureLogger = ConsoleLogSink(minLevel: .notice)
                failure.report(to: failureLogger)
                failureLogger.flush()
                exit(1)
            }
            applyCLIOverrides(to: &config, from: args)

            // Headless daemon uses bounded asynchronous stderr output. The Combine-backed
            // `AppLogStore` it used to construct lives in the SwiftUI app
            // target and is not linkable from `pm-proxy`.
            let verbose = args.contains("--verbose")
            let logger = ConsoleLogSink(minLevel: verbose ? .debug : .notice)

            // pm-proxy uses the kernel-side `InMemoryCredentialProvider`
            // instead of the Keychain-backed `CredentialManager`, which
            // lives in `PlatformMac` and is not linkable from a headless
            // daemon. Auth calls against `.ntlmv2` upstreams will raise
            // `CredentialManagerError.missingCredentials`; `.systemNegotiated`
            // upstreams keep working via Kerberos (no credential lookup). A
            // future `--credentials-file` flag can populate the in-memory
            // store.
            let credentialProvider = InMemoryCredentialProvider()
            // pm-proxy constructs its own PAC evaluator for the same
            // reason as `AppState` — the kernel no longer builds the
            // concrete PAC evaluator. When a config omits
            // `pacURL`, `PACRoutingEngine` short-circuits and never
            // evaluates anything; constructing the evaluator here has
            // negligible cost.
            //
            // CFNetwork is the only PAC evaluator. Headless
            // daemons get the same throwing default for plaintext PAC URLs as
            // before — no insecureFetcher injected (would require shelling out
            // to curl).
            let pacEvaluator: any PacEvaluator = CFPACEvaluator()
            logger.log(.notice, "PAC: using CFNetwork evaluator.", category: .pac)
            // Construct orchestrator first; capture its
            // `configSnapshotProvider` for the auth factory. Single source of
            // truth for the live config — no second NIOLockedValueBox in
            // pm-proxy.
            // One event log for the audit sink, the orchestrator and the events writer: a refused
            // destination's event reaches the same ring and sink as every other event (#222).
            let eventLog = RuntimeEventLog()
            let auditSink = makeAuditSink(for: config, environment: environment, logger: logger, eventLog: eventLog)
            let orchestrator = ProxyOrchestrator(
                config: config,
                logger: logger,
                authenticatorProvider: nil,  // Wired below via setAuthenticatorProvider.
                pacEvaluator: pacEvaluator,
                auditSink: auditSink,
                eventLog: eventLog
            )
            let eventFileWriter = RuntimeEventFileWriter(
                fileURL: environment.eventsFile,
                logger: logger,
                destinationGuard: diagnosticDestinationGuard(for: .runtimeEvents, in: environment),
                eventLog: eventLog
            )
            // The same writer serves every snapshot: ready, status changes, reload and the final stopped state.
            let snapshotWriter = makeSnapshotArtifactWriter(
                fileURL: environment.snapshotFile,
                logger: logger,
                destinationGuard: diagnosticDestinationGuard(for: .snapshot, in: environment),
                eventLog: eventLog
            )
            writerStatistics = {
                ["events": eventFileWriter.statistics, "audit": auditSink.statistics, "console": logger.statistics]
            }
            // Its one owner of reloads and of the process's end, for the control socket and the signals alike.
            let owner = HeadlessControlOwner(orchestrator: orchestrator) {
                logger.log(.notice, "Reloading config...", category: .general)
                try await reloadConfig(
                    args: args, environment: environment, orchestrator: orchestrator, logger: logger, snapshotWriter: snapshotWriter
                )
            } end: {
                await stopProcess?(0)
            }
            let control: (service: RuntimeServiceCore, server: RuntimeSocketServer)
            do {
                control = try makeControlServer(owner: owner, environment: environment, eventLog: eventLog)
            } catch {
                logger.log(.error, "Failed to compose the control service: \(error.displayDescription)", category: .general)
                logger.flush()
                exit(1)
            }
            orchestrator.eventLog.setSink { [weak service = control.service] event in
                eventFileWriter.record(event)
                service?.ingest(ControlRuntimeEvent(event))
            }
            orchestrator.onSnapshotChange = { [weak owner] _ in owner?.onChange?() }
            stopProcess = { exitCode in
                guard owner.beginEnding() else { return }
                await stopRuntime(
                    orchestrator: orchestrator, controlServer: control.server, eventFileWriter: eventFileWriter,
                    snapshotWriter: snapshotWriter, exitCode: exitCode
                )
            }
            let authenticatorProvider = credentialBasedAuthenticatorProvider(
                configProvider: orchestrator.configSnapshotProvider,
                credentialProvider: credentialProvider,
                outcomeHandler: { [weak orchestrator] outcome, host, reason, diagnostics in
                    orchestrator?.reportAuthOutcome(outcome, host: host, reason: reason, diagnostics: diagnostics)
                },
                eventSink: { [eventLog = orchestrator.eventLog] event in eventLog.append(event) }
            )
            orchestrator.setAuthenticatorProvider(authenticatorProvider)
            let statusInterval = parseDoubleArg("--status-interval", from: args)
            let readyBudgetMS = parseIntArg("--assert-ready-under-ms", from: args)
            let exitAfterReady = args.contains("--exit-after-ready")

            // The handlers are made in an owner turn, so they are written `@Sendable`: an inferred owner isolation would trap when the
            // signal queue runs them. Each only logs and starts its owner task.
            for (sig, name) in [(SIGINT, "SIGINT"), (SIGTERM, "SIGTERM")] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .utility))
                source.setEventHandler { @Sendable in
                    logger.log(.notice, "Received \(name), stopping...", category: .general)
                    Task { @RuntimeActor in await stopProcess?(0) }
                }
                source.resume()
                retainedSources.append(source)
            }

            signal(SIGHUP, SIG_IGN)
            let hupSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global(qos: .utility))
            hupSource.setEventHandler { @Sendable in
                logger.log(.notice, "Received SIGHUP.", category: .general)
                Task { @RuntimeActor in
                    do {
                        try await owner.reload()
                    } catch {
                        // reloadConfig already emitted the rejection; keep serving
                        // the previous config and leave its generation unchanged.
                    }
                }
            }
            hupSource.resume()
            retainedSources.append(hupSource)

            do {
                try await orchestrator.startProxy()
                if config.dnsForwarderEnabled {
                    await orchestrator.startDNS()
                    guard orchestrator.snapshot.dnsRunState == .running else {
                        let message = orchestrator.snapshot.dnsError ?? "DNS forwarder failed to start."
                        logger.log(.error, message, category: .network)
                        logger.flush()
                        exit(1)
                    }
                }
                if config.tunnelDefinitions.contains(where: \.enabled) {
                    await orchestrator.startTunnels()
                    guard orchestrator.snapshot.tunnelsRunState != .failed else {
                        let message = orchestrator.snapshot.tunnelsError ?? "Protocol tunnels failed to start."
                        logger.log(.error, message, category: .tunnel)
                        logger.flush()
                        exit(1)
                    }
                }

                try control.server.start()
                retainedSources.append(control.server)
                let startupMilliseconds = Int(Date().timeIntervalSince(processStartedAt) * 1_000)
                try emitStatusEvent(
                    kind: .ready,
                    snapshot: orchestrator.snapshot,
                    startupMilliseconds: startupMilliseconds
                )
                writeReadyFile(snapshot: orchestrator.snapshot, environment: environment)
                // The ready file precedes this submission. Readiness never promises the snapshot is visible yet.
                snapshotWriter.submit(orchestrator.snapshot)
                if let readyBudgetMS, startupMilliseconds > readyBudgetMS {
                    logger.log(
                        .error,
                        "pm-proxy ready took \(startupMilliseconds) ms, exceeding \(readyBudgetMS) ms budget.",
                        category: .general
                    )
                    await stopProcess?(1)
                }
                if exitAfterReady {
                    await stopProcess?(0)
                }
                if let statusInterval, statusInterval > 0 {
                    startStatusStream(
                        interval: statusInterval,
                        orchestrator: orchestrator,
                        logger: logger,
                        snapshotWriter: snapshotWriter
                    )
                }
                logger.log(.notice, "pm-proxy is running. Press Ctrl-C to stop.", category: .general)
            } catch {
                logger.log(.error, "Failed to start pm-proxy: \(error.displayDescription)", category: .general)
                logger.flush()
                exit(1)
            }
        }

        dispatchMain()
    }

    /// Stops the runtime and ends the process with the given code. Set once the runtime is composed.
    @RuntimeActor
    private static var stopProcess: (@RuntimeActor (Int32) async -> Void)?

    /// The control service over `owner`, served on the state directory's socket once the server starts (decision 0078).
    @RuntimeActor
    private static func makeControlServer(
        owner: HeadlessControlOwner,
        environment: RuntimeEnvironment,
        eventLog: RuntimeEventLog
    ) throws -> (service: RuntimeServiceCore, server: RuntimeSocketServer) {
        let profile = try RuntimeServiceProfile.inProcessApp()
        let service = RuntimeServiceCore(
            owner: owner, limits: profile.limits, timing: .system, scheduling: TaskOwnerScheduling(),
            makeOperationID: { ControlOperationID(rawValue: UUID()) }
        )
        owner.onChange = { [weak service] in service?.ownerDidChange() }
        let server = RuntimeSocketServer(
            path: ControlSocket.path(in: environment.configDirectory),
            transport: RuntimeInMemoryTransport(core: service, limits: profile.limits, timing: .system, scheduling: TaskOwnerScheduling()),
            limits: try RuntimeSocketLimits(profile: profile)
        ) { eventLog.append($0) }
        return (service, server)
    }

    @RuntimeActor
    private static func reloadConfig(
        args: [String],
        environment: RuntimeEnvironment,
        orchestrator: ProxyOrchestrator,
        logger: any LogSink,
        snapshotWriter: any SnapshotArtifactWriting
    ) async throws {
        var newConfig: ProxyConfig
        do {
            newConfig = try loadConfig(from: args, environment: environment, isReload: true)
            applyCLIOverrides(to: &newConfig, from: args)
            if let problem = newConfig.validate().first(where: \.blocksProxyStart) { throw problem }
        } catch {
            let event = RuntimeEvent(kind: .config, event: "config.reload_rejected", detail: error.localizedDescription)
            orchestrator.eventLog.append(event)
            logger.log(.error, event.detail ?? event.event, category: .general)
            throw error
        }
        // applyConfigChange updates the orchestrator's configBox, so the auth
        // factory's snapshotProvider observes the new config on the next 407.
        await orchestrator.applyConfigChange(newConfig)
        snapshotWriter.submit(orchestrator.snapshot)
        do {
            try emitStatusEvent(kind: .status, snapshot: orchestrator.snapshot)
        } catch {
            logger.log(
                .warning,
                "Failed to emit post-reload status snapshot: \(error.localizedDescription)",
                category: .general
            )
        }
        logger.log(.notice, "Config reload complete.", category: .general)
    }

    /// The control socket goes only after every module is down, so a client may read a vanished socket as a finished Stop. The final
    /// stopped state is submitted before the shared diagnostic phase flushes it. The phase's report does not gate the exit: the process
    /// exits with `exitCode` whatever the writers confirmed.
    @RuntimeActor
    private static func stopRuntime(
        orchestrator: ProxyOrchestrator,
        controlServer: RuntimeSocketServer,
        eventFileWriter: RuntimeEventFileWriter,
        snapshotWriter: any SnapshotArtifactWriting,
        exitCode: Int32
    ) async {
        await orchestrator.stopTunnels()
        await orchestrator.stopDNS()
        // A Stop of the last module has already done this, and a second one would record a second `proxy.stopping`.
        if orchestrator.snapshot.runtimeStatus.state != .stopped { await orchestrator.stopProxy() }
        await controlServer.stop()
        snapshotWriter.submit(orchestrator.snapshot)
        _ = await DiagnosticFlush.run(
            phase: DiagnosticFlushPhase(),
            audit: orchestrator.auditSink,
            events: eventFileWriter,
            snapshot: snapshotWriter,
            eventLog: orchestrator.eventLog,
            logger: ConsoleLogSink()
        )
        _ = await statusWriter.drain(until: .now + DiagnosticFlushPhase.writerWait)
        do {
            var statistics = writerStatistics?() ?? [:]
            statistics["status"] = statusWriter.statistics
            let data = try CanonicalJSON.encoder().encode(statistics)
            ConsoleLogSink().log(.notice, "observability.writer_statistics \(String(decoding: data, as: UTF8.self))")
        } catch {
            ConsoleLogSink().log(.warning, "Failed to encode shutdown statistics: \(error.localizedDescription)")
        }
        ConsoleLogSink().flush()
        exit(exitCode)
    }

    // MARK: - Config Loading

    private static func loadConfig(from args: [String], environment: RuntimeEnvironment, isReload: Bool = false) throws -> ProxyConfig {
        if args.contains("--config-json") {
            guard let jsonString = parseStringArg("--config-json", from: args) else {
                throw ConfigurationLoadError(source: "--config-json", reason: "A JSON argument is required.")
            }
            return try ProxyConfigPersistence.decode(Data(jsonString.utf8), source: "--config-json")
        }
        if args.contains("--minimal") {
            return GenericDefaults.shared.makeConfig()
        }
        if args.contains("--config"), parseStringArg("--config", from: args) == nil {
            throw ConfigurationLoadError(source: "--config", reason: "A file path is required.")
        }
        return try ProxyConfigPersistence.load(in: environment, allowMissing: !isReload && !args.contains("--config"))
    }

    /// Resolve the connection audit sink for the headless daemon. Mirrors
    /// `AppState.makeAuditSink` — returns the no-op `DiscardingConnectionAuditSink`
    /// when audit is off (the default; preserves `pm-proxy`'s
    /// "no system side effects" stance), otherwise points a
    /// `FileConnectionAuditSink` at `auditLogPath` (or
    /// `$state-dir/audit.ndjson` if no override). Audit-on with an
    /// explicit `auditLogPath` outside the state-dir is intentionally
    /// allowed — operators using `pm-proxy` for compliance probes
    /// commonly want the audit file shipped to a tamper-evident volume
    /// even when the rest of the state dir is ephemeral.
    private static func makeAuditSink(
        for config: ProxyConfig,
        environment: RuntimeEnvironment,
        logger: any LogSink,
        eventLog: RuntimeEventLog
    ) -> any ConnectionAuditSink {
        guard config.auditLogEnabled else {
            return DiscardingConnectionAuditSink()
        }
        let url: URL
        if let path = config.auditLogPath, !path.isEmpty {
            url = URL(fileURLWithPath: path)
        } else {
            url = environment.configDirectory.appendingPathComponent("audit.ndjson")
        }
        // An explicit path may be outside the state dir, but never onto a protected resource (#222).
        return FileConnectionAuditSink(
            fileURL: url,
            maxBytes: config.auditLogMaxBytes,
            logger: logger,
            destinationGuard: diagnosticDestinationGuard(for: .connectionAudit, in: environment),
            eventLog: eventLog
        )
    }

    private static func runtimeEnvironment(from args: [String]) -> RuntimeEnvironment {
        let configFile = parseStringArg("--config", from: args).map { URL(fileURLWithPath: $0) }
        let stateDirectory = parseStateDirectory(from: args)

        switch (stateDirectory, configFile) {
        case let (stateDirectory?, configFile?):
            return RuntimeEnvironment(
                configDirectory: stateDirectory,
                configFile: configFile
            )
        case let (stateDirectory?, nil):
            return .isolated(stateDirectory: stateDirectory)
        case let (nil, configFile?):
            return .explicit(configFile: configFile)
        case (nil, nil):
            return .userDefault()
        }
    }

    private static func parseStateDirectory(from args: [String]) -> URL? {
        if let value = parseStringArg("--state-dir", from: args) {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        if let value = ProcessInfo.processInfo.environment["PM_CONFIG_DIR"],
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        return nil
    }

    private static func applyCLIOverrides(to config: inout ProxyConfig, from args: [String]) {
        if let port = parseIntArg("--port", from: args) {
            config.localPort = port
        }
        if let socksPort = parseIntArg("--socks-port", from: args) {
            config.socksEnabled = true
            config.socksPort = socksPort
        }
        if let dnsPort = parseIntArg("--dns-port", from: args) {
            config.dnsForwarderEnabled = true
            config.dnsForwarderPort = dnsPort
        }
        if let host = parseStringArg("--host", from: args) {
            config.localHost = host
        }
    }

    // MARK: - Ready File

    private static func writeReadyFile(snapshot: ProxyOrchestratorSnapshot, environment: RuntimeEnvironment) {
        let readyURL = environment.configDirectory.appendingPathComponent("ready.json")
        do {
            let dir = readyURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try readyEncoder.encode(snapshot.bindings)
            try data.write(to: readyURL, options: .atomic)
        } catch {
            FileHandle.standardError.write(
                "Warning: could not write ready.json: \(error.localizedDescription)\n".data(using: .utf8)!
            )
        }
    }

    private static let readyEncoder: JSONEncoder = CanonicalJSON.encoder(prettyPrinted: true)

    // MARK: - Status Streaming

    private static let statusEncoder: JSONEncoder = CanonicalJSON.encoder()

    /// stdout may be a pipe nobody reads. Its writes wait here, never on the owner, which also has to run a Stop (#483). At the bound the
    /// newest row is dropped and counted, and the next tick offers the current state again. The count appears in the shutdown statistics
    /// only: in a row it would make every row a change.
    private static let statusWriter: BoundedRecordWriter = {
        var limits = RecordWriterLimits()
        limits.maxPendingRecords = 64
        limits.maxBatchBytes = limits.maxPendingBytes
        return BoundedRecordWriter(limits: limits, write: { rows in
            for row in rows { try FileHandle.standardOutput.write(contentsOf: row) }
        }, reportFailure: { reason in
            ConsoleLogSink().log(.warning, "Failed to write status: \(reason)", category: .general)
        })
    }()

    @RuntimeActor
    private static var lastEmittedSnapshot: ProxyOrchestratorSnapshot?
    @RuntimeActor
    private static var lastEmittedWriterStatistics: [String: RecordWriterStatistics]?

    @RuntimeActor
    private static func startStatusStream(
        interval: TimeInterval,
        orchestrator: ProxyOrchestrator,
        logger: any LogSink,
        snapshotWriter: any SnapshotArtifactWriting
    ) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        // Match the orchestrator's maximum counter publication rate (10 Hz).
        // A tiny CLI interval must not flood the owner with timer work.
        let boundedInterval = interval.isFinite ? max(interval, 0.1) : 0.1
        timer.schedule(deadline: .now() + boundedInterval, repeating: boundedInterval)
        // One tick on its way to the owner at a time, so slow output cannot accumulate one task per tick.
        let hopPending = NIOLockedValueBox(false)
        timer.setEventHandler { @Sendable in
            guard hopPending.withLockedValue({ pending in defer { pending = true }; return !pending }) else { return }
            Task { @RuntimeActor in
                hopPending.withLockedValue { $0 = false }
                let current = orchestrator.snapshot
                let statistics = writerStatistics?()
                guard current != lastEmittedSnapshot || statistics != lastEmittedWriterStatistics else { return }
                if current != lastEmittedSnapshot {
                    snapshotWriter.submit(current)
                }
                do {
                    try emitStatusEvent(kind: .status, snapshot: current, observability: statistics)
                } catch {
                    logger.log(.warning, "Failed to emit status snapshot: \(error.localizedDescription)", category: .general)
                }
            }
        }
        timer.resume()
        retainedSources.append(timer)
    }

    @RuntimeActor
    private static var writerStatistics: (() -> [String: RecordWriterStatistics])?

    @RuntimeActor
    private static func emitStatusEvent(
        kind: StatusEventKind,
        snapshot: ProxyOrchestratorSnapshot,
        startupMilliseconds: Int? = nil,
        observability: [String: RecordWriterStatistics]? = nil
    ) throws {
        let statistics = observability ?? writerStatistics?()
        let payload = StatusEvent(kind: kind, snapshot: snapshot, startupMilliseconds: startupMilliseconds, observability: statistics)
        guard statusWriter.append(try statusEncoder.encode(payload) + Data([0x0A])) else { return }
        lastEmittedSnapshot = snapshot
        lastEmittedWriterStatistics = statistics
    }

    // MARK: - Argument Parsing

    private static func parseDoubleArg(_ flag: String, from args: [String]) -> TimeInterval? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return TimeInterval(args[idx + 1])
    }

    private static func parseIntArg(_ flag: String, from args: [String]) -> Int? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return Int(args[idx + 1])
    }

    private static func parseStringArg(_ flag: String, from args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
}

private struct StatusEvent: Codable {
    let kind: StatusEventKind
    let snapshot: ProxyOrchestratorSnapshot
    let startupMilliseconds: Int?
    let observability: [String: RecordWriterStatistics]?
}

private enum StatusEventKind: String, Codable {
    case ready
    case status
}
