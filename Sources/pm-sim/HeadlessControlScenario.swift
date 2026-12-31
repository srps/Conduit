// SPDX-License-Identifier: Apache-2.0
import ConduitControl
import ConduitShared
import Foundation
import ProxyKernel

/// `headless-control` (decision 0078): the requests `pmctl` makes of `pm-proxy`, over the socket, with the actual owner and an actual
/// orchestrator on loopback ports. No machine effect exists here to be faked.
enum HeadlessControlScenario {
    @RuntimeActor
    static func run() async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }

        let scratch = URL(fileURLWithPath: "/tmp/pm-ctl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do { try FileManager.default.removeItem(at: scratch) } catch { print("headless-control: scratch not removed: \(error)") }
        }

        var config = GenericDefaults.shared.makeConfig()
        config.profileName = "Before"
        config.localPort = 0
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        let upstream = UpstreamProxy(name: "Spare", host: "127.0.0.1", port: 9, enabled: false, priority: 0)
        config.upstreams = [upstream]
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink())

        var next: Result<ProxyConfig, ConfigurationLoadError> = .failure(ConfigurationLoadError(source: "config.json", reason: "It is not JSON."))
        var ends = 0
        let owner = HeadlessControlOwner(orchestrator: orchestrator) {
            try next.get()
        } end: {
            ends += 1
        }
        let profile = try RuntimeServiceProfile.inProcessApp()
        let service = RuntimeServiceCore(
            owner: owner, limits: profile.limits, timing: .system, scheduling: TaskOwnerScheduling(),
            makeOperationID: { ControlOperationID(rawValue: UUID()) }
        )
        owner.onChange = { [weak service] in service?.ownerDidChange() }
        orchestrator.onSnapshotChange = { [weak owner] _ in owner?.onChange?() }
        let path = ControlSocket.path(in: scratch)
        let server = RuntimeSocketServer(
            path: path,
            transport: RuntimeInMemoryTransport(core: service, limits: profile.limits, timing: .system, scheduling: TaskOwnerScheduling()),
            limits: try RuntimeSocketLimits(profile: profile)
        ) { [eventLog = orchestrator.eventLog] in eventLog.append($0) }
        let client = try makeFramedRuntimeClient(
            transport: ControlSocketTransport(path: path), limits: profile.clientFrameLimits, wireBudgetCap: profile.wireBudgetCap
        )
        func run(_ command: ControlRuntimeCommand) async throws -> ControlOperationOutcome? {
            let admission = try await client.submit(
                command, requestID: ControlRequestID(rawValue: UUID()), expectedIncarnation: owner.incarnation, deadline: soon
            )
            guard case .accepted(let operation) = admission else { return nil }
            let deadline = soon
            while ContinuousClock.now < deadline.instant {
                if case .finished(let outcome) = try await client.outcome(
                    of: operation, expectedIncarnation: owner.incarnation, deadline: deadline
                ) { return outcome }
                try await Task.sleep(for: .milliseconds(5))
            }
            return nil
        }
        func result(_ outcome: ControlOperationOutcome?) -> ControlCommandResult? {
            guard case .completed(let completion)? = outcome else { return nil }
            return completion.result
        }

        try await orchestrator.startProxy()
        await orchestrator.startDNS()
        try server.start()

        let started = try await client.readSnapshot(deadline: soon)
        check("status shows the modules that run", started.proxyState == .running && started.dnsRunState == .running)

        let refused = result(try await run(.reload))
        check("a reload of settings that cannot be read is refused", refused == .reload(.refused(.unreadable(.runtime))))
        let kept = try await client.readSnapshot(deadline: soon)
        check("and the old settings stay", kept.profileName == "Before" && kept.stamp.configRevision == started.stamp.configRevision)

        config.profileName = "After"
        next = .success(config)
        let applied = result(try await run(.reload))
        check("a good reload applies", applied == .reload(.adopted(.reconcileAttempted(currentAtEnd: true))))
        let reloaded = try await client.readSnapshot(deadline: soon)
        check("and is a new revision", reloaded.profileName == "After" && reloaded.stamp.configRevision > started.stamp.configRevision)

        let named = ControlUpstreamID(rawValue: upstream.id)
        let probed = result(try await run(.testUpstream(ControlUpstreamReference(configRevision: reloaded.stamp.configRevision, upstreamID: named))))
        if case .upstreamProbe(let probe)? = probed {
            check("an upstream that is off can be tested", probe.name == "Spare" && !probe.reachable)
        } else {
            check("an upstream that is off can be tested", false)
        }

        let oneModule = try await run(.stop(.dns))
        let start = try await run(.startRuntime(ifLifecycleRevision: reloaded.stamp.lifecycleRevision))
        check("a Stop of one module and a Start are refused", oneModule == nil && start == nil && ends == 0)
        check("a Stop of everything completes", result(try await run(.stopRuntime)) == .settled)
        let down = orchestrator.snapshot
        check("everything is down, and the process ends once",
              down.runtimeStatus.state == .stopped && down.dnsRunState == .stopped && ends == 1)
        await server.stop()

        return ScenarioResult(
            name: "headless-control", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0,
            earliestClose: nil, latestClose: nil, assertions: assertions,
            notes: ["loopback listeners and a socket in a scratch directory; no machine, network or helper effects"]
        )
    }

    private static var soon: RuntimeDeadline { .after(.seconds(5), from: ContinuousClock.now) }
}
