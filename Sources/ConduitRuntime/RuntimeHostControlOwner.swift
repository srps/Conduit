// SPDX-License-Identifier: Apache-2.0
import ConduitControl
import ConduitShared
import Foundation
import ProxyControlBridge
import ProxyKernel
import RuntimeEvents

extension RuntimeConfigurationWorkflow.EditorCapture {
    /// The private observation for this capture, through the one bridge mapping and its resource preflight. It copies every value, so a
    /// caller runs it off the owner, beside the encoding.
    func observation() throws -> PrivateEditorObservation {
        try PrivateConfigurationBridge.makeObservation(
            config: values.runtime, platform: values.platform, preferences: values.preferences,
            terminal: terminal, components: components, modules: modules
        )
    }
}

/// A control operation the host admitted at the service's fence and has not launched. It holds no configuration value.
enum RuntimeControlAdmission {
    case stop(RuntimeAdmittedStop, RuntimeStopScope)
    /// A saved Start or Restart, or the whole runtime's Start, settled with its causal receipt for `request`.
    case start(RuntimeAdmittedStart, request: ControlRequestID)
    case launchAtLogin(Bool, PrivateBaseline, ControlRequestID)
    /// The quit latched at the fence; its work already runs, and its window holds the one total deadline.
    case quit(Task<Void, Never>, RuntimeQuitFlush)
    /// A DNS liveness probe of the port the fence chose.
    case dnsProbe(port: Int)
    /// A preflight request, pending work from its admission (`admitPreflight`); its effect joins a pass at launch (`preflightPass`).
    case preflight
    /// The client changed the saved password; the effect drops the cached credential.
    case credentialsChanged
    /// An explicit reload, pending work from its admission, with the intent generation its fence captured.
    case reload(capturedAt: Int, request: ControlRequestID)
    /// A read of what Conduit still has in system DNS.
    case systemDNSRelease
}

/// The latest control Stop of one scope: the service operation and the revision its fence took.
struct RuntimeControlStop {
    let operation: ControlOperationID
    let revision: Int
}

/// The host is the service's one command owner (decisions 0014, 0031 and 0035). Its fence is the host's own synchronous admission, the
/// same `admitModuleStop` and `admitModuleStart` its facades compose, made in the service's admission turn before launch recovery or any
/// I/O. The service only dispatches: it never decides what a command does to intent. The effect is the matching `runAdmitted…` half.
extension RuntimeHost: ControlCommandOwner {
    /// The scalar snapshot of this turn: the orchestrator's state, stamped with this host's incarnation, the v1 accepted-view counter
    /// (`configGeneration`) as the config revision and the whole-host lifecycle counter as the lifecycle revision. Each collection names the
    /// revision of the kernel value it was taken from in this turn (`RuntimeCollectionRevisions`), so a page captured in the same turn is
    /// exactly that revision's rows; one whose revisions are exhausted names none. Nil, with its event, when the projection fails.
    package func snapshot() -> ControlRuntimeSnapshot? {
        let revisions = workflow.revisions
        guard let lifecycle = ControlLifecycleRevision(rawValue: workflow.generation),
              let configRevision = ControlConfigRevision(rawValue: configGeneration),
              let current = ControlPresentationRevision(rawValue: presentation.revision),
              let proxy = ControlLifecycleRevision(rawValue: revisions.proxy),
              let dns = ControlLifecycleRevision(rawValue: revisions.dns),
              let tunnels = ControlLifecycleRevision(rawValue: revisions.tunnels)
        else {
            preconditionFailure("the host's counters are never negative")
        }
        let stamp = ControlRuntimeStamp(
            incarnation: incarnation, presentationRevision: current, configRevision: configRevision, lifecycleRevision: lifecycle,
            modules: ControlModuleRevisions(proxy: proxy, dns: dns, tunnels: tunnels)
        )
        var kernel = orchestrator.snapshot
        if let notApplied = systemDNSNotApplied, platformConfig.manageSystemDNS, kernel.dnsRunState == .running, kernel.dnsError == nil {
            kernel.dnsError = notApplied.systemDNSError
        }
        // The host's DNS health observation is a fact of the running forwarder: the kernel's run state stays authoritative, and an error
        // of the kernel's own wins. Projected before the stamp, so its change moves the presentation revision.
        if dnsRelayUnresponsive, kernel.dnsRunState == .running, kernel.dnsError == nil {
            kernel.dnsError = Self.dnsRelayUnresponsiveError
        }
        var projected: ControlRuntimeSnapshot
        do {
            projected = try RuntimeSnapshotControlProjection.snapshot(
                kernel, stamp: stamp, profileName: config.profileName, collectionRevisions: collections.revisions(of: kernel)
            )
        } catch {
            // The projection names no value in its error, and none is kept. The read that asked fails closed.
            return snapshotUnavailable(.projectionFailed)
        }
        projected.systemDNSRecoveryDeclined = systemDNSRecoveryDeclined
        guard let stamped = presentation.stamp(projected) else { return snapshotUnavailable(.revisionExhausted) }
        return stamped
    }

    /// The fixed DNS error the health observation projects; the app's own text for the same reading.
    static let dnsRelayUnresponsiveError = "DNS pipeline unresponsive"

    /// The closed failure of a snapshot read, recorded once per failure episode so a persistent failure cannot flood the bounded event log.
    private func snapshotUnavailable(_ reason: RuntimeServiceSnapshotUnavailableReason) -> ControlRuntimeSnapshot? {
        if presentation.projectionFailed() {
            recordLifecycle(RuntimeEvent(payload: .runtimeService(.snapshotUnavailable(reason))), level: .warning)
        }
        return nil
    }

    /// The whole kernel value of this turn, a copy-on-write retain, projected later off the owner. The job holds that value and the kind,
    /// never the host or the orchestrator.
    package func rowSource(for kind: ControlCollectionKind) -> RuntimeRowSource {
        let frozen = orchestrator.snapshot
        return { budget in RuntimeSnapshotControlProjection.projectRows(kind, from: frozen, within: budget) }
    }

    package func serviceFault(_ fault: ControlServiceFault) {
        recordLifecycle(fault.event, level: .warning)
    }

    package func fence(
        _ command: ControlRuntimeCommand,
        request: ControlRequestID,
        operation: ControlOperationID,
        candidate: ControlOperationID?
    ) -> ControlOwnerFenceResult {
        switch command {
        case .stop(let module):
            return fenceStop(.module(module), request: request, operation: operation, candidate: candidate)
        case .stopRuntime:
            return fenceStop(.runtime, request: request, operation: operation, candidate: candidate)
        case .start(let module, let expected, let companion):
            return fenceSavedStart(
                module, expected: expected.rawValue, conditionalDNS: companion, restartsProxy: false, request: request, operation: operation
            )
        case .startRuntime(let expected):
            return fenceRuntimeStart(expected, request: request, operation: operation)
        case .restart(.proxy, let expected, let companion):
            return fenceProxyRestart(expected, conditionalDNS: companion, request: request, operation: operation)
        case .setLaunchAtLogin(let enabled, let baseline):
            guard !workflow.isTerminal else { return .rejected(.hostStopping) }
            pendingAdmissions += 1
            controlAdmissions[operation] = .launchAtLogin(enabled, baseline, request)
            return .admitted
        case .quit(let total, let flush):
            guard admitsControlQuit else { return .rejected(.notImplemented) }
            // A quit already latched, by this command or the host's own, admits no second one. A final save under the Quit's own ID could
            // never be told apart from it, so that Quit is refused as conflicting before anything latches.
            guard !workflow.isTerminal, quit == nil else { return .rejected(.hostStopping) }
            guard !flush.names(request) else { return .rejected(.requestConflict) }
            let work = admitQuit(until: ContinuousClock.now.advanced(by: .milliseconds(total.rawValue)), flushing: flush)
            guard let window = quitFlush else { preconditionFailure("a quit with a deadline holds its window") }
            controlAdmissions[operation] = .quit(work, window)
            return .admitted
        case .testDNS:
            // The app's Test DNS, from this host's own state and no editor value: system DNS's port 53 while the host manages it,
            // otherwise the forwarder's bound port, or its configured one when none is bound. It reads; it changes no intent.
            guard !workflow.isTerminal else { return .rejected(.hostStopping) }
            let port = platformConfig.manageSystemDNS ? 53 : (orchestrator.snapshot.bindings.dnsPort ?? config.dnsForwarderPort)
            controlAdmissions[operation] = .dnsProbe(port: port)
            return .admitted
        case .refreshPreflight(let helperReplaced):
            // The app's preflight refresh. It reads; it changes no intent. A replacement it names revokes the pass already reading.
            guard !workflow.isTerminal else { return .rejected(.hostStopping) }
            admitPreflight(helperReplaced: helperReplaced)
            controlAdmissions[operation] = .preflight
            return .admitted
        case .credentialsChanged:
            guard !workflow.isTerminal else { return .rejected(.hostStopping) }
            controlAdmissions[operation] = .credentialsChanged
            return .admitted
        case .reload:
            // Captured in this admission turn, so a Start, Stop or update admitted before the effect's read makes it stale (decision 0032).
            guard !workflow.isTerminal else { return .rejected(.hostStopping) }
            pendingAdmissions += 1
            controlAdmissions[operation] = .reload(capturedAt: workflow.generation, request: request)
            return .admitted
        case .checkSystemDNSRelease:
            // It reads; it changes no intent.
            guard !workflow.isTerminal else { return .rejected(.hostStopping) }
            controlAdmissions[operation] = .systemDNSRelease
            return .admitted
        case .restart(.dns, _, _), .restart(.tunnels, _, _), .testUpstream:
            // Not adopted on this owner yet; each is refused whole before anything changes.
            return .rejected(.notImplemented)
        }
    }

    package func reservesQuitFlush(_ requestID: ControlRequestID) -> Bool {
        workflow.isTerminal && quitFlush?.reserves(requestID) == true
    }

    package func startEffect(_ command: ControlRuntimeCommand, operation: ControlOperationID, report: ControlEffectReport) {
        guard let admission = controlAdmissions.removeValue(forKey: operation) else {
            // The service launches only what this fence admitted, once.
            assertionFailure("a launch names an operation the fence did not admit: \(command.kind.rawValue)")
            report.settled(.failed(.internalFailure))
            report.quiesced()
            return
        }
        switch admission {
        case .stop(let stop, let scope):
            Task { [self] in
                let outcome = await runAdmittedStop(stop)
                report.settled(controlOutcome(of: outcome, scope: scope, dnsWrite: stop.facts.dnsWrite))
                report.quiesced()
                onControlStateChange?()
            }
        case .launchAtLogin(let enabled, let baseline, let request):
            Task { [self] in
                defer { pendingAdmissions -= 1 }
                let outcome = await workflow.commitLaunchAtLogin(enabled, expecting: baseline, requestID: request)
                emitConfigurationEvents(outcome.events)
                report.settled(launchAtLoginOutcome(outcome.write))
                report.quiesced()
                onControlStateChange?()
            }
        case .quit(let work, let window):
            // Settled at the first of the quit's end and its deadline; quiesced only when its work has ended, so the operation keeps its
            // capacity, and the host the root, while a late teardown or write still runs.
            Task { [self] in
                report.settled(await window.settled() ? completed(.quit) : .failed(.cleanupIncomplete))
                onControlStateChange?()
                await work.value
                report.quiesced()
                onControlStateChange?()
            }
        case .dnsProbe(let port):
            Task { [self] in
                let outcome: ControlOperationOutcome
                // A port that cannot be named on the wire, as an unbound forwarder configured on port 0, has nothing to probe.
                if let wirePort = try? ControlPort(port) {
                    logger.log(.notice, "DNS test: probing 127.0.0.1:\(port)...", category: .system)
                    let answered = await dnsLiveness(port: port).value
                    if answered {
                        logger.log(.notice, "DNS test: PASS — received response from relay/forwarder pipeline.", category: .system)
                    } else {
                        logger.log(.warning, "DNS test: FAIL — no response from 127.0.0.1:\(port) within 2s.", category: .system)
                    }
                    outcome = completed(.testDNS, result: .dnsLiveness(ControlDNSLivenessProbe(port: wirePort, answered: answered)))
                } else {
                    logger.log(.warning, "DNS test: no forwarder port to probe.", category: .system)
                    outcome = .failed(.effectFailed)
                }
                report.settled(outcome)
                report.quiesced()
                onControlStateChange?()
            }
        case .start(let start, let request):
            Task { [self] in
                report.settled(await settleAdmittedStart(start, requestID: request, reportsPrior: true))
                report.quiesced()
                onControlStateChange?()
            }
        case .preflight:
            // The pass is joined in this launch turn. Quiesced when it ends: the read may outlast the quit, and the operation keeps its
            // capacity, and its pending count, until then.
            let pass = preflightPass()
            Task { [self] in
                defer { pendingAdmissions -= 1 }
                report.settled(await pass.value)
                report.quiesced()
                onControlStateChange?()
            }
        case .credentialsChanged:
            // The next handshake reads the store afresh; a read already out discards its answer. Nothing is read again here: the client
            // wrote the store, and the app never re-warms after a save or a clear either.
            credentialManager.invalidateCachedCredentials()
            report.settled(completed(.credentialsChanged))
            report.quiesced()
            onControlStateChange?()
        case .reload(let captured, let request):
            Task { [self] in
                defer { pendingAdmissions -= 1 }
                let decision = await performReload(capturedAt: captured, requestID: request)
                report.settled(completed(.reload, result: .reload(Self.reloadResult(decision))))
                report.quiesced()
                onControlStateChange?()
            }
        case .systemDNSRelease:
            Task { [self] in
                let release = await checkSystemDNSRelease()
                report.settled(completed(.checkSystemDNSRelease, result: .systemDNSRelease(release)))
                report.quiesced()
                onControlStateChange?()
            }
        }
    }

    // MARK: Fences

    /// A Stop of one module for the session, or of the whole runtime with no setting changed (decision 0080). A repeated Stop joins the
    /// pending one while that Stop's fence is still the latest admission of every module it stops; otherwise this Stop fences them again,
    /// and a replaced Stop that never launched is released here, as the service drops it.
    private func fenceStop(
        _ scope: RuntimeStopScope,
        request: ControlRequestID,
        operation: ControlOperationID,
        candidate: ControlOperationID?
    ) -> ControlOwnerFenceResult {
        let revisions = workflow.revisions
        if let candidate, let latest = controlStops[scope], latest.operation == candidate,
           scope.modules.allSatisfy({ revisions[$0] == latest.revision }) {
            return .joinedCandidate
        }
        if let candidate, case .stop(let replaced, _)? = controlAdmissions.removeValue(forKey: candidate) {
            dropAdmittedStop(replaced)
        }
        let admitted = admitModuleStop(scope.modules, reason: scope == .runtime ? .facade : .session, requestID: request)
        controlAdmissions[operation] = .stop(admitted, scope)
        controlStops[scope] = RuntimeControlStop(operation: operation, revision: admitted.revision)
        return .admitted
    }

    /// The ordinary menu Restart of the proxy (decision 0036). `ifLifecycleRevision` is the whole-host lifecycle counter the client read in
    /// a snapshot stamp. When it still matches, in this same turn no module's revision has moved, so the proxy's own revision is taken here
    /// as its exact precondition; that is the only derivation made. `conditionalDNS` is the DNS revision the client itself observed: it
    /// asks for the companion and is checked as given, never filled from host state, and a request without it has no companion. A moved
    /// counter or DNS revision refuses the whole request before anything changes (decision 0035).
    private func fenceProxyRestart(
        _ expected: ControlLifecycleRevision,
        conditionalDNS: ControlLifecycleRevision?,
        request: ControlRequestID,
        operation: ControlOperationID
    ) -> ControlOwnerFenceResult {
        if let refusal = refusal(unlessAt: expected) { return refusal }
        return fenceSavedStart(
            .proxy, expected: workflow.revisions.proxy, conditionalDNS: conditionalDNS, restartsProxy: true, request: request,
            operation: operation
        )
    }

    /// The whole runtime's Start (decision 0080): the host's own `startRuntime`, admitted at the lifecycle revision the client read. A Stop
    /// or Start admitted since then refuses it, so it never undoes a Stop its client has not seen (decision 0035).
    private func fenceRuntimeStart(
        _ expected: ControlLifecycleRevision, request: ControlRequestID, operation: ControlOperationID
    ) -> ControlOwnerFenceResult {
        if let refusal = refusal(unlessAt: expected) { return refusal }
        // The whole-host counter matched in this turn, so no module has moved and each needs no precondition of its own.
        return admitted(admitModuleStart(
            Self.wholeRuntimeStart, expecting: PrivateModuleSlots(proxy: nil, dns: nil, tunnels: nil), operation: .runtimeStart,
            restartsProxy: false, requestID: request
        ), request: request, operation: operation)
    }

    /// Refuses a request on the whole-host lifecycle counter: the host is ending, or the counter moved since the client read it.
    private func refusal(unlessAt expected: ControlLifecycleRevision) -> ControlOwnerFenceResult? {
        guard !workflow.isTerminal else {
            emitConfigurationEvents(workflow.terminalRefusal())
            return .rejected(.hostStopping)
        }
        guard expected.rawValue == workflow.generation else {
            emitConfigurationEvents(workflow.admissionEvents(.stale(.proxy)))
            return .rejected(.staleRevision)
        }
        return nil
    }

    /// A saved Start of one module, the app's menu, Overview and shortcut controls (decision 0037), and the Restart's own admission: the
    /// host's one Start path with no editor value, whose preparation captures the saved pair once. `expected` is the module's exact
    /// revision and `conditionalDNS` the DNS revision the client observed for the proxy's companion (decision 0036); each is checked as
    /// given in this one turn, so a moved one refuses the whole request before anything changes (decision 0035).
    private func fenceSavedStart(
        _ module: ControlModule,
        expected: Int,
        conditionalDNS: ControlLifecycleRevision?,
        restartsProxy: Bool,
        request: ControlRequestID,
        operation: ControlOperationID
    ) -> ControlOwnerFenceResult {
        // Decoding and encoding refuse a companion on any module but the proxy, so none reaches here.
        precondition(conditionalDNS == nil || module == .proxy, "only the proxy's Start has a DNS companion")
        var actions = PrivateModuleSlots<RuntimeModuleAction>(proxy: .none, dns: .none, tunnels: .none)
        var revisions = PrivateModuleSlots<Int?>(proxy: nil, dns: nil, tunnels: nil)
        actions[module] = .start
        revisions[module] = expected
        if let conditionalDNS {
            actions[.dns] = .conditionalActivation
            revisions[.dns] = conditionalDNS.rawValue
        }
        let name: LifecycleOperation = switch module {
        case .proxy: .proxyStart
        case .dns: .dnsStart
        case .tunnels: .tunnelsStart
        }
        return admitted(
            admitModuleStart(actions, expecting: revisions, operation: name, restartsProxy: restartsProxy, requestID: request),
            request: request, operation: operation
        )
    }

    /// Keeps an admitted Start for its launch, or answers with the wire's reason for its refusal.
    private func admitted(
        _ admission: Result<RuntimeAdmittedStart, RuntimeStartRefusal>, request: ControlRequestID, operation: ControlOperationID
    ) -> ControlOwnerFenceResult {
        switch admission {
        case .success(let admitted):
            controlAdmissions[operation] = .start(admitted, request: request)
            return .admitted
        case .failure(.stale):
            return .rejected(.staleRevision)
        case .failure(.terminated):
            return .rejected(.hostStopping)
        case .failure(.stopSaveOwed):
            return .rejected(.stopSaveOwed)
        case .failure(.intentExhausted), .failure(.held), .failure(.notRunning), .failure(.superseded):
            return .rejected(.internalFailure)
        }
    }

    // MARK: Outcomes

    /// A Stop completed when every module of its scope is down, by its own teardown or one it joined. A module a newer Start took is not this
    /// Stop's. Its fence was established at admission either way. A session DNS Stop that attempted its disable save completes with that save's
    /// causal runtime write, so the client that holds the baseline it was conditional on can recognize the write as its own Stop's. A module
    /// its teardown left serving, because a service still used it after a failed restore, fails as `cleanup_incomplete`.
    private func controlOutcome(
        of stop: RuntimeModuleStopOutcome,
        scope: RuntimeStopScope,
        dnsWrite: RuntimeConfigurationWorkflow.DNSStopWrite?
    ) -> ControlOperationOutcome {
        if !stop.keptServing.isDisjoint(with: scope.modules) { return .failed(.cleanupIncomplete) }
        guard scope.modules.isSubset(of: stop.stopped.union(modulesDown())) else { return .failed(.staleRevision) }
        guard let dnsWrite else {
            return completed(scope == .runtime ? .stopRuntime : .stop, result: stop.outlastsRestart ? .settled : .stopUnsaved)
        }
        do {
            let write = try ControlDNSDisableWrite(prior: dnsWrite.prior, runtime: try Self.componentWrite(dnsWrite.write))
            return completed(.stop, result: .dnsDisable(write))
        } catch {
            preconditionFailure("a disable write is built from the store's own consistent facts")
        }
    }

    /// The admin write's settlement: its platform write with the new baseline when it verified, or the store's closed capacity cause.
    private func launchAtLoginOutcome(_ write: ConfigurationWriteOutcome?) -> ControlOperationOutcome {
        guard let write else { return .failed(.storeBusy) }
        do {
            return completed(.setLaunchAtLogin, result: .platformWrite(try Self.componentWrite(write)))
        } catch {
            preconditionFailure("an admin settlement is built from the store's own consistent facts")
        }
    }

    /// A reload's answer on the wire, one case for one. The shared refusal and hold vocabulary goes through the bridge's own maps.
    static func reloadResult(_ decision: RuntimeReloadDecision) -> ControlReloadResult {
        switch decision {
        case .refused(let refusal):
            .refused(ControlConfigWorkflowRefusal(refusal))
        case .adopted(.superseded):
            .adopted(.superseded)
        case .adopted(.held(let input, let reason)):
            .adopted(.held(ControlConfigWorkflowHeldInput(input), ControlConfigWorkflowHoldReason(reason)))
        case .adopted(.reconcileAttempted(let currentAtEnd)):
            .adopted(.reconcileAttempted(currentAtEnd: currentAtEnd))
        }
    }

    /// The one completion path of every command: its result, cited at the revision that reflects the settlement.
    func completed(_ command: ControlRuntimeCommandKind, result: ControlCommandResult = .settled) -> ControlOperationOutcome {
        let projected = snapshot() != nil
        return presentation.outcome(of: command, result: result, projected: projected)
    }

    /// The app's Test DNS probe of `port`, run as the host's own DNS health timer runs its probe: through the injected probe on a
    /// global queue, never on `platformWork`, so a probe waiting out its timeout cannot hold a Stop's or a quit's teardown there. One
    /// physical probe runs at a time, and each request runs its own after the latest, never joining one already out: that one may
    /// describe a DNS run or a verdict from before this request. The probes waiting are bounded by the service's ordinary capacity.
    private func dnsLiveness(port: Int) -> Task<Bool, Never> {
        let previous = dnsLivenessProbe?.answer
        let identity = UUID()
        let manager = systemDNSManager
        let answer = Task { [weak self] in
            _ = await previous?.value
            let answered = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: manager.probeLiveness(port: port)) }
            }
            if self?.dnsLivenessProbe?.identity == identity { self?.dnsLivenessProbe = nil }
            return answered
        }
        dnsLivenessProbe = (identity, answer)
        return answer
    }
}

extension RuntimeHost {
    /// The production in-memory composition over this host, handed out only as the client a caller holds (decisions 0014 and 0033): the
    /// actual service, transport, clock and owner hops, with no concrete service or transport exposed. The caller passes every bound; no
    /// shipping profile is selected. The client keeps the composition alive. One per host.
    package func makeInMemoryControlClient(
        limits: RuntimeServiceLimits,
        clientFrameLimits: ControlFrameLimits,
        wireBudgetCap: Duration
    ) throws -> RuntimeInMemoryClients {
        let composition = RuntimeControlComposition(host: self, limits: limits, timing: .system, scheduling: TaskOwnerScheduling())
        let clients: RuntimeInMemoryClients
        do {
            clients = RuntimeInMemoryClients(
                control: try makeFramedRuntimeClient(transport: composition.transport, limits: clientFrameLimits, wireBudgetCap: wireBudgetCap),
                editor: PrivateEditorClient(transport: composition.privateTransport)
            )
        } catch {
            // No client holds the composition, so the host is left with none: every connection the composition made is undone.
            detachControlObservation()
            throw error
        }
        return clients
    }

    /// Composes the diagnostics log's one sink with the control stream (decision 0014). Every event the host records reaches its file writer
    /// exactly once, as before, and then the service's bounded leaf ingress, from whatever thread recorded it: an event that cannot be
    /// retained there is a loss marker, which a subscriber reads as a resync. The service is held weakly and the host not at all, so the
    /// sink keeps no composition or host alive. An event recorded before this call was written to the file only; the stream begins here.
    func attachControlStream(_ service: RuntimeServiceCore) {
        orchestrator.eventLog.setSink { [eventWriter, weak service] event in
            eventWriter.record(event)
            service?.ingest(ControlRuntimeEvent(event))
        }
    }

    /// Undoes a composition no client came to hold: no state, event or shutdown callback is left, and the file writer records alone again.
    func detachControlObservation() {
        onControlStateChange = nil
        onControlShutdown = nil
        orchestrator.eventLog.setSink { [eventWriter] event in eventWriter.record(event) }
    }
}

extension RuntimeHost {
    /// The app's one framed client and private editor client over this host, under `profile` (decision 0031). The same production
    /// composition `makeInMemoryControlClient` builds; nothing concrete crosses it.
    package func makeInMemoryControlClient(profile: RuntimeServiceProfile) throws -> RuntimeInMemoryClients {
        try makeInMemoryControlClient(
            limits: profile.limits, clientFrameLimits: profile.clientFrameLimits, wireBudgetCap: profile.wireBudgetCap
        )
    }
}

/// The two clients of one in-memory composition: the ordinary framed client and the private editor client, over the same service, transport
/// and private custody.
package struct RuntimeInMemoryClients: Sendable {
    package let control: any RuntimeClient
    package let editor: PrivateEditorClient
}

/// The control service composed over one host, and its in-memory transport (decision 0014). The caller supplies every bound and the
/// clock: no production profile is selected, so a test or a scenario passes its own explicit one. One service per host.
@RuntimeActor
struct RuntimeControlComposition {
    let service: RuntimeServiceCore
    let transport: RuntimeInMemoryTransport
    /// The composition's one private channel, with its one private custody (decisions 0021 and 0034).
    let privateTransport: RuntimePrivateTransport

    init(
        host: RuntimeHost,
        limits: RuntimeServiceLimits,
        timing: RuntimeServiceTiming,
        scheduling: any RuntimeOwnerScheduling
    ) {
        precondition(host.onControlStateChange == nil, "one control service per host")
        let service = RuntimeServiceCore(
            owner: host,
            limits: limits,
            timing: timing,
            scheduling: scheduling,
            makeOperationID: { ControlOperationID(rawValue: UUID()) }
        )
        self.service = service
        transport = RuntimeInMemoryTransport(core: service, limits: limits, timing: timing, scheduling: scheduling)
        privateTransport = RuntimePrivateTransport(ordinary: transport, custody: RuntimePrivateCustody(limits: limits), owner: host)
        // The host's whole observation is bound here, together, for every composition (decision 0014): its safe state, every event it
        // records, beside its file writer, and the quit's end, which ends every stream after what was published. Weak throughout: the
        // service holds the host as its owner, so the host must not keep the service alive.
        host.onControlStateChange = { [weak service] in service?.ownerDidChange() }
        host.onControlShutdown = { [weak service] in service?.hostDidShutDown() }
        host.attachControlStream(service)
        // A host whose quit already ended has no later end to report, so the service starts shut down.
        if host.quitEnded {
            service.hostDidShutDown()
        }
    }
}
