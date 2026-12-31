// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import PlatformMac
import ProxyKernel
import RuntimeEvents

/// What the daemon's loop holds (decision 0081): one state per module, and the Stops on disk. At most one task per module and one save
/// exist at a time. It holds no wish of its own: what should run is the settings and the Stop fences, read each time.
@RuntimeActor
final class RuntimeKeeperState {
    enum Module {
        /// As it should be, or a command that is not the loop's is under way.
        case resting
        case working(Task<Void, Never>)
        /// Not as it should be after an attempt. The task ends the wait.
        case waiting(Task<Void, Never>)
    }

    /// The pause after an attempt that a newer command or newer settings overtook, a changed settings file included. It says nothing about the module, so it is short, and it
    /// is not zero so that no fault can turn the loop into a busy one.
    static let overtakenPause: Duration = .seconds(1)

    let record: StopRecordFile
    let retryPause: Duration
    let work = PlatformWork(label: "io.github.srps.Conduit.daemon.stop-record")
    var modules = PrivateModuleSlots<Module>(proxy: .resting, dns: .resting, tunnels: .resting)
    /// The loop's own commands among the host's `pendingAdmissions`. Any other pending work is a person's, and goes first.
    var ownCommands = 0
    /// Counts accepted settings, so an attempt that began under older ones is tried again soon.
    var settingsRevision = 0
    /// The modules whose attempts keep failing, so each streak is reported once.
    var failing: Set<ControlModule> = []
    var reviewQueued = false

    /// The Stops the file holds.
    var recorded: Set<ControlModule>
    var saving: Task<Bool, Never>?
    var saveRetry: Task<Void, Never>?
    var saveFailing = false

    init(record: StopRecordFile, retryPause: Duration, recorded: Set<ControlModule>) {
        self.record = record
        self.retryPause = retryPause
        self.recorded = recorded
    }
}

extension RuntimeHost {
    /// Starts the loop that keeps running what should run, and returns once each module's first attempt has ended. The Stops an earlier
    /// process recorded hold from the first turn, before `opening` lets a client in. Only a daemon calls it, once.
    package func keepRunning(opening socket: RuntimeControlSocket?, retryPause: Duration = .seconds(30)) async {
        precondition(keeper == nil, "a host keeps its modules running once")
        let record = StopRecordFile(fileURL: environment.stopRecordFile)
        let stopped: Set<ControlModule>
        switch record.read() {
        case .success(let read):
            stopped = read
            if !read.isEmpty { recordLifecycle(RuntimeEvent(kind: .lifecycle, event: "keeper.stops_restored", detail: "modules=\(Self.names(read))")) }
        case .failure(let fault):
            // Nobody can tell what was stopped, and an empty record is how an install without one starts: everything the settings turn on.
            stopped = []
            recordLifecycle(RuntimeEvent(kind: .lifecycle, event: "keeper.stops_unreadable", detail: "reason=\(fault.rawValue)"), level: .warning)
        }
        workflow.resume(stopped: stopped)
        let keeper = RuntimeKeeperState(record: record, retryPause: retryPause, recorded: stopped)
        self.keeper = keeper
        review(keeper)
        let first = ControlModule.allCases.compactMap { module -> Task<Void, Never>? in
            if case .working(let attempt) = keeper.modules[module] { return attempt }
            return nil
        }
        socket?.open()
        for attempt in first { await attempt.value }
    }

    /// Something that decides what should run, or what does, may have changed. The review runs once, after the turn that asked for it.
    func reviewWhatRuns() {
        guard let keeper, !keeper.reviewQueued else { return }
        keeper.reviewQueued = true
        Task { [weak self] in
            keeper.reviewQueued = false
            self?.review(keeper)
        }
    }

    /// New settings may cure what kept a module down, so no wait outlasts them.
    func retryWhatIsDown() {
        guard let keeper else { return }
        keeper.settingsRevision += 1
        for module in ControlModule.allCases { endWait(module, keeper) }
        reviewWhatRuns()
    }

    private enum Correction { case start, stop }

    /// What brings `module` to what it should do, or nil when nothing does or a command is at work on it. The settings pass closes the
    /// tunnels that a reload turned off, and leaves DNS to its own Stop, which gives the Mac its servers back.
    private func correction(_ module: ControlModule) -> Correction? {
        let isDown = modulesDown().contains(module)
        switch workflow.duty(module) {
        case .run where isDown && (module != .tunnels || config.tunnelDefinitions.contains(where: \.enabled)): return .start
        case .turnedOff where !isDown: return .stop
        case .run, .turnedOff, .stopped, nil: return nil
        }
    }

    private func review(_ keeper: RuntimeKeeperState) {
        guard !workflow.isTerminal else { return }
        for module in ControlModule.allCases {
            guard correction(module) != nil else {
                endWait(module, keeper)
                if workflow.duty(module) != nil { keeper.failing.remove(module) }
                continue
            }
            guard pendingAdmissions <= keeper.ownCommands, case .resting = keeper.modules[module] else { continue }
            keeper.modules[module] = .working(Task { [weak self] in await self?.correct(module, keeper) })
        }
        if keeper.saveRetry == nil, keeper.saving == nil, lastingStops(keeper) != keeper.recorded {
            Task { [weak self] in _ = await self?.saveStops() }
        }
    }

    private func endWait(_ module: ControlModule, _ keeper: RuntimeKeeperState) {
        guard case .waiting(let wait) = keeper.modules[module] else { return }
        wait.cancel()
        keeper.modules[module] = .resting
    }

    /// One Start or Stop of `module` alone, once its lane and the settings passes are quiet.
    private func correct(_ module: ControlModule, _ keeper: RuntimeKeeperState) async {
        repeat {
            await waitUntilIdle([module])
            await reconciler.drain()
        } while !lanes[module].isIdle || reconciler.hasPassInFlight
        // Whatever came meanwhile is pending work, and its end asks for the next review.
        guard let correction = correction(module), pendingAdmissions <= keeper.ownCommands else {
            keeper.modules[module] = .resting
            return
        }
        let settings = keeper.settingsRevision
        keeper.ownCommands += 1
        var refusal: RuntimeStartRefusal?
        switch correction {
        case .start:
            do {
                _ = try await runStart(
                    PrivateModuleSlots(
                        proxy: module == .proxy ? .start : .none, dns: module == .dns ? .configuredStart : .none,
                        tunnels: module == .tunnels ? .start : .none
                    ),
                    expecting: PrivateModuleSlots(proxy: nil, dns: nil, tunnels: nil), operation: Self.startOperation(module), restartsProxy: false
                )
            } catch {
                // The Start recorded why it ended. A module that is still down is tried again below.
                refusal = error as? RuntimeStartRefusal
            }
        case .stop:
            _ = await runStop([module], reason: .settings)
        }
        // The files changed under this Start. A launch would read them, so the loop does, and the module is tried again soon.
        var readAgain = false
        if refusal == .held, workflow.needsReload, case .adopted = await reloadConfiguration() { readAgain = true }
        keeper.ownCommands -= 1
        guard self.correction(module) != nil else {
            keeper.modules[module] = .resting
            reviewWhatRuns()
            return
        }
        let overtaken = readAgain || refusal == .superseded || keeper.settingsRevision != settings
        if !overtaken, keeper.failing.insert(module).inserted {
            recordLifecycle(
                RuntimeEvent(
                    kind: .lifecycle, event: "keeper.retry_scheduled",
                    detail: "module=\(module.rawValue) command=\(correction) retry_s=\(keeper.retryPause.components.seconds)"
                ),
                level: .warning
            )
        }
        keeper.modules[module] = .waiting(pause(overtaken ? min(RuntimeKeeperState.overtakenPause, keeper.retryPause) : keeper.retryPause) { host in
            keeper.modules[module] = .resting
            host.reviewWhatRuns()
        })
    }

    private static func startOperation(_ module: ControlModule) -> LifecycleOperation {
        switch module {
        case .proxy: .proxyStart
        case .dns: .dnsStart
        case .tunnels: .tunnelsStart
        }
    }

    /// Runs `then` after `duration`, unless the task is cancelled first: whoever cancelled it already moved on.
    private func pause(_ duration: Duration, then: @escaping @RuntimeActor (RuntimeHost) -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            then(self)
        }
    }

    // MARK: The Stops on disk

    private static func names(_ modules: Set<ControlModule>) -> String {
        ControlModule.allCases.filter(modules.contains).map(\.rawValue).joined(separator: ",")
    }

    private func lastingStops(_ keeper: RuntimeKeeperState) -> Set<ControlModule> {
        workflow.lastingStops(down: modulesDown(), recorded: keeper.recorded)
    }

    /// Makes the file hold the Stops now in force, and says whether it does. A Stop and a Start await it before they answer. A host that
    /// keeps nothing running starts nothing at its next launch either, so its Stops need no record. The quit is no person's Stop: once it
    /// latched, nothing is written.
    @discardableResult
    func saveStops() async -> Bool {
        guard let keeper else { return true }
        while let saving = keeper.saving { _ = await saving.value }
        let stops = lastingStops(keeper)
        guard stops != keeper.recorded else { return true }
        guard !workflow.isTerminal else { return false }
        keeper.saveRetry?.cancel()
        keeper.saveRetry = nil
        let save = Task { [self] in
            let written = await keeper.work.run { [record = keeper.record] in Result { try record.write(stops) } }
            keeper.saving = nil
            switch written {
            case .success:
                keeper.recorded = stops
                keeper.saveFailing = false
                recordLifecycle(RuntimeEvent(kind: .lifecycle, event: "keeper.stops_saved", detail: "modules=\(stops.isEmpty ? "none" : Self.names(stops))"))
                return true
            case .failure(let error):
                if !keeper.saveFailing {
                    keeper.saveFailing = true
                    recordLifecycle(
                        RuntimeEvent(kind: .lifecycle, event: "keeper.stops_unsaved", detail: "error=\(error.displayDescription)"), level: .warning
                    )
                }
                if !workflow.isTerminal {
                    keeper.saveRetry = pause(keeper.retryPause) { host in
                        keeper.saveRetry = nil
                        host.reviewWhatRuns()
                    }
                }
                return false
            }
        }
        keeper.saving = save
        return await save.value
    }

    /// The quit's part: no attempt or save follows, and a save already out has ended.
    func stopKeeping() async {
        guard let keeper else { return }
        for module in ControlModule.allCases { endWait(module, keeper) }
        keeper.saveRetry?.cancel()
        _ = await keeper.saving?.value
    }
}
