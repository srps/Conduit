// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import ProxyControlBridge
import ProxyKernel
import RuntimeEvents

/// The command owner of a runtime without machine effects, which `pm-proxy` serves (decision 0078).
///
/// It answers status, Stop, reload and upstream tests, and refuses every other command. A Stop stops its own module. When the last module
/// is down nothing is left to serve, so the process ends: a client that saw its Stop admitted may read a vanished socket as that end.
@RuntimeActor
package final class HeadlessControlOwner: ControlCommandOwner {
    package let incarnation = ControlHostIncarnation(rawValue: UUID())
    /// Told when the state a snapshot shows may have moved.
    package var onChange: (@RuntimeActor () -> Void)?
    /// Set once the process has begun to end. No command is admitted after it.
    package private(set) var isEnding = false

    private let orchestrator: ProxyOrchestrator
    private let loadConfig: @RuntimeActor () throws -> ProxyConfig
    private let reloaded: @RuntimeActor () -> Void
    private let end: @RuntimeActor () async -> Void
    /// Counts the configurations that replaced the first one.
    private var configRevision = 0
    /// Counts the Stops.
    private var lifecycleRevision = 0
    private var presentation = RuntimePresentationRevision()
    private var collections = RuntimeCollectionRevisions()
    /// The upstream each admitted test probes, as it was configured at admission. The service bounds the operations it admits.
    private var admittedTests: [ControlOperationID: UpstreamProxy] = [:]

    /// `loadConfig` reads a configuration that can start, or reports why there is none and throws it. `reloaded` runs after each reload
    /// that applied. `end` ends the process, and it calls `beginEnding` first.
    package init(
        orchestrator: ProxyOrchestrator,
        loadConfig: @escaping @RuntimeActor () throws -> ProxyConfig,
        reloaded: @escaping @RuntimeActor () -> Void = {},
        end: @escaping @RuntimeActor () async -> Void
    ) {
        self.orchestrator = orchestrator
        self.loadConfig = loadConfig
        self.reloaded = reloaded
        self.end = end
    }

    /// The one reload, for a command and a signal alike. False when a later reload or a Stop came before its effects ended.
    @discardableResult
    package func reload() async throws -> Bool {
        let config = try loadConfig()
        // The orchestrator publishes the configuration before it first suspends, so both move in this turn. A client then never sees the
        // new settings under the old revision, and a test chosen from the old settings is refused while their effects still run.
        configRevision += 1
        let admitted = (configRevision, lifecycleRevision)
        await orchestrator.applyConfigChange(config)
        reloaded()
        onChange?()
        return admitted == (configRevision, lifecycleRevision)
    }

    /// Closes admission. False when the process is already ending, so its teardown runs once.
    package func beginEnding() -> Bool {
        defer { isEnding = true }
        return !isEnding
    }

    package func snapshot() -> ControlRuntimeSnapshot? {
        guard let current = ControlPresentationRevision(rawValue: presentation.revision),
              let config = ControlConfigRevision(rawValue: configRevision),
              let lifecycle = ControlLifecycleRevision(rawValue: lifecycleRevision)
        else {
            preconditionFailure("the owner's counters are never negative")
        }
        let kernel = orchestrator.snapshot
        let projected: ControlRuntimeSnapshot
        do {
            projected = try RuntimeSnapshotControlProjection.snapshot(
                kernel,
                stamp: ControlRuntimeStamp(
                    incarnation: incarnation, presentationRevision: current, configRevision: config, lifecycleRevision: lifecycle
                ),
                profileName: orchestrator.configSnapshotProvider().profileName,
                collectionRevisions: collections.revisions(of: kernel)
            )
        } catch {
            return snapshotUnavailable(.projectionFailed)
        }
        return presentation.stamp(projected) ?? snapshotUnavailable(.revisionExhausted)
    }

    private func snapshotUnavailable(_ reason: RuntimeServiceSnapshotUnavailableReason) -> ControlRuntimeSnapshot? {
        if presentation.projectionFailed() {
            orchestrator.eventLog.append(RuntimeEvent(payload: .runtimeService(.snapshotUnavailable(reason))))
        }
        return nil
    }

    package func rowSource(for kind: ControlCollectionKind) -> RuntimeRowSource {
        let frozen = orchestrator.snapshot
        return { budget in RuntimeSnapshotControlProjection.projectRows(kind, from: frozen, within: budget) }
    }

    package func serviceFault(_ fault: ControlServiceFault) {
        orchestrator.eventLog.append(fault.event)
    }

    package func fence(
        _ command: ControlRuntimeCommand,
        request: ControlRequestID,
        operation: ControlOperationID,
        candidate: ControlOperationID?
    ) -> ControlOwnerFenceResult {
        guard !isEnding else { return .rejected(.hostStopping) }
        switch command {
        case .stop:
            // Nothing here starts a module again, so a Stop still pending is always the current one.
            guard candidate == nil else { return .joinedCandidate }
            lifecycleRevision += 1
            return .admitted
        case .reload:
            return .admitted
        case .testUpstream(let reference):
            guard reference.configRevision.rawValue == configRevision else { return .rejected(.staleRevision) }
            let configured = orchestrator.configSnapshotProvider().upstreams
            guard let upstream = configured.first(where: { $0.id == reference.upstreamID.rawValue }) else {
                return .rejected(.unknownUpstream)
            }
            admittedTests[operation] = upstream
            return .admitted
        case .start, .restart, .testDNS, .refreshPreflight, .setLaunchAtLogin, .credentialsChanged, .checkSystemDNSRelease, .quit:
            return .rejected(.notImplemented)
        }
    }

    package func startEffect(_ command: ControlRuntimeCommand, operation: ControlOperationID, report: ControlEffectReport) {
        Task { [self] in
            let outcome: ControlOperationOutcome
            switch command {
            case .stop(let module):
                await stop(module)
                outcome = completed(.stop, .settled)
            case .reload:
                outcome = completed(.reload, .reload(await reloadResult()))
            case .testUpstream:
                outcome = await testOutcome(admittedTests.removeValue(forKey: operation))
            default:
                assertionFailure("a launch names a command the fence did not admit: \(command.kind.rawValue)")
                outcome = .failed(.internalFailure)
            }
            report.settled(outcome)
            report.quiesced()
            onChange?()
            if case .stop = command, nothingRuns { await end() }
        }
    }

    package func startPrivateEffect(operation: ControlOperationID, report: ControlEffectReport) {
        assertionFailure("no private update is ever admitted here")
        report.settled(.failed(.internalFailure))
        report.quiesced()
    }

    // MARK: - Effects

    private func stop(_ module: ControlModule) async {
        switch module {
        case .proxy: await orchestrator.stopProxy()
        case .dns: await orchestrator.stopDNS()
        case .tunnels: await orchestrator.stopTunnels()
        }
    }

    private var nothingRuns: Bool {
        let state = orchestrator.snapshot
        return [.stopped, .failed].contains(state.runtimeStatus.state)
            && [state.dnsRunState, state.tunnelsRunState].allSatisfy { [.stopped, .failed].contains($0) }
    }

    private func reloadResult() async -> ControlReloadResult {
        do {
            return .adopted(.reconcileAttempted(currentAtEnd: try await reload()))
        } catch is ConfigurationLoadError {
            return .refused(.unreadable(.runtime))
        } catch {
            return .refused(.invalidContent)
        }
    }

    private func testOutcome(_ upstream: UpstreamProxy?) async -> ControlOperationOutcome {
        guard let upstream, let result = await orchestrator.testUpstream(upstream) else { return .failed(.effectFailed) }
        do {
            return completed(.testUpstream, .upstreamProbe(try RuntimeProbeControlProjection.upstreamProbe(result)))
        } catch {
            // Only a latency the wire cannot hold fails here. The probe's own event has the reading.
            return .failed(.internalFailure)
        }
    }

    private func completed(_ command: ControlRuntimeCommandKind, _ result: ControlCommandResult) -> ControlOperationOutcome {
        let projected = snapshot() != nil
        return presentation.outcome(of: command, result: result, projected: projected)
    }
}
