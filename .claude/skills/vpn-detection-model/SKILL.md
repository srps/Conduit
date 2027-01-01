---
name: vpn-detection-model
description: Model-check Conduit's VPN detection chain (dynamic store, VPNStatusMonitor, VPNFlapTimer, SplitDNSVPNGate, RuntimeHost entry files, ProxyOrchestrator blind handling) with the TLA+ spec in formal/vpn-detection. Use when a change touches any file in its coverage record, when a VPN on/off bug is reported, or to show a race in that chain as a model-checker counterexample.
---

# VPN detection model

The owner's requirement is that VPN detection, on or off, is never wrong. `formal/vpn-detection/VPNDetection.tla` models the chain from a dynamic-store notification to the `/etc/resolver` entry files. The model checker (tlx, with TLC as the reference) checks every interleaving of the steps the model has, under small bounds: the monitor queue and its barrier, the host's unordered deliveries, the platform queue and the out-of-order resumption of the tasks waiting on it, Start and Stop, and the environment. The atomic steps are listed below with the Swift turn each stands for; an interleaving inside one of them, or of code the model leaves out, is not checked. `VPNFlapTimerModelCheckTests` covers the timer on its own; this model covers the interleavings around it, where the earlier bugs lived.

## Does my change touch it?

It does if it changes the behaviour of any function in the coverage record below, or adds a path that feeds the gate, writes entry files, or publishes a VPN verdict. List the covered files changed since the sync commit:

```sh
python3 formal/vpn-detection/check.py --changed bbaf9775
```

It prints the covered files that differ from the commit, and the model's own files (the two detection modules, shared harness scripts and this skill), together with those of the DNS entry's spec (skill `vpn-dns-override-model`). `formal/vpn-detection/coverage.json` is the one list of covered code: whole files, or the functions a spec describes in a shared file. A function added to the coverage record table must be added there too.

`scripts/check-model-drift.py` runs on every pull request and fails when covered code changed and neither the spec nor the coverage record below did (decision 0067). When no modelled step changed, add to the record what changed and why the model still holds.

`RuntimeHost.swift`, `RuntimeHostLifecycle.swift` and `ProxyOrchestrator.swift` are large; only the functions named below matter.

## Run it

```sh
python3 formal/vpn-detection/check.py --mutants          # the default tier: every check, each historical bug caught
python3 formal/vpn-detection/check.py --full --mutants   # the full tier: larger bounds, the `--full` checks and their mutants
python3 formal/vpn-detection/check.py --only safety-core # one check or mutant (a `--full` one runs at its full bounds)
```

The checker is tlx 0.2.1 in its TLC-compatible mode (`-tlc`), with TLC 1.7.4 as the independent reference (decision 0057). `--engine auto`, the default, runs tlx on macOS arm64 and on glibc Linux (x86_64, arm64) and prints which engine it chose; elsewhere it falls back to TLC and says so. `--engine tlc` asks for TLC, and `--engine both` runs every check and mutant on both and fails on any difference: a verdict, the property a mutant violates, or the generated and distinct states and depth of a completed search. The first run fetches the pinned tlx archive (and, for TLC, `tla2tools.jar`, which needs Java 11 or later) into `formal/.tools/` and checks the SHA-256 of the archive and of the binary. Each run writes `formal/vpn-detection/.out/<check>/tlx.out` or `tlc.out`, and a tlx violation also writes `trace.json` there. A run gives a verdict only when its output and its exit status agree; a parse error, a resource limit (exit 255: `-maxmem` or `-maxdisk` too small), a `--timeout` or a crash fails and says which. tlx runs within a 4 GiB memory budget and 8 GiB of spill files unless a check names a larger `Budget`; its resident size runs about a third above the memory budget.

Preview a pull request with `python3 formal/vpn-detection/check.py --ci-plan pull_request origin/main`. Pull requests and pushes to `main` run the default tier with mutants on tlx alone for a changed `.tla` file. A change to the shared `check.py`, `ci.py` or `progress.py` selects both specs. Changing either checker's version, target or digest also runs the TLC reference and platform jobs, as does unreadable history ([decision 0070](../../../docs/decisions/0070-tlx-on-pull-requests-and-main.md)). The drift check separately requires a spec or coverage-record update when a covered Swift declaration changes (decision 0067). Run the full tier locally when `check.py --full-for origin/main` names this spec.

Nightly runs compare the full tiers selected by `--full-for` since the last green nightly. Manual runs and release tags check both full tiers. The Linux runners check tlx and TLC independently. The [comparison](../../../formal/vpn-detection/ci.py) requires all results from the same commit and workflow attempt before a release can be drafted. Rerun the whole workflow if any producer needs a retry. The macOS arm64 and Linux arm64 platform jobs also compare the override spec at default bounds.

Detection uses `rest` and `orchestrator` in both tiers. The full tier adds `helper-liveness` (including `retry-skips-unknown`), `helper-safety` and the tlx-only `combined`. List the direct shards with `check.py --matrix detection --full` and run one with `--spec detection --shard helper-liveness --full --mutants`. A failed job retains `.out/`. Always check the full tier after changing the repair, platform queue, Start or Start correction.

Full runs also try [the progress proof](../../../formal/vpn-detection/VPNDetectionProgress.tla) beside the direct temporal checks. Reproduce it with `python3 formal/vpn-detection/progress.py detection`. A failed rank or suffix predicate needs investigation with `check.py --engine both --full --only <check>`. Keep the weakly fair actions and predicate names in sync with the [proof runner](../../../formal/vpn-detection/progress.py) when editing the model. See [decision 0071](../../../docs/decisions/0071-parallel-vpn-model-checks.md).

Read every result with the `/statechart` skill: give it the spec and the config from `.out/<check>/`, and it shows each violation as its shortest path in plain words, or charts the states when the check passes (make the bounds smaller first; the chart budget is small). Before you trust a path, replay it against the Swift, one step per action, in a `VPNStatusMonitorTests` or `RuntimeHost` test over `FakeTunnelStore` and `FakeStoreObserverClock`.

## What it checks

Safety, in every reachable state:

- `NoEntryFilesOffVPN`. Once the system settles, an entry file exists only while the proxy runs, the store reads, and a tunnel has an IPv4 address; after a Stop none exists. Harm: lookups under the managed domains, the VPN gateway's own name among them, go to servers no route reaches.
- `GateFollowsLastPublished`. Once the host has taken every report, `SplitDNSVPNGate` holds the verdict the monitor published last, or `.unknown` if the monitor stopped since (`RuntimeHost.stopVPNMonitor`, #324). Harm: a failure or a drop the monitor reported is never acted on, or a stopped session's verdict outlives it.
- `NothingPublishedAfterStop`. After `VPNStatusMonitor.stop` returns, nothing of that session is published: no store-failure event, no verdict. Cancellation reports and the names are not modelled, so they are not covered. Harm: an obsolete verdict turns the retained gate and writes entry files.
- `OrchestratorOnlyFromReadings`. Nothing but a reading writes the orchestrator's VPN state: while it can see, its definite verdict is the one the last report it applied carried (U5, #314). Harm: a wake that guesses connected ends a flap the tunnel never recovered from, and resets breakers and runs sweeps for a path that is not there.
- `SweepsNotHeldWhenDefinite`. A definite connected or disconnected verdict the orchestrator can see never leaves the stranded-socket sweeps held. Harm: clients stall on sockets whose path is gone.
- `OrchestratorAfterEntryFiles`. The orchestrator hears of a report only after the entry-file operation that report's gate turn queued has run, the ordering the runtime-DNS-effects r2 acceptance records. Harm: its reprobe and sweeps act on a network whose resolvers are not there yet.
- `OrchestratorFollowsLastPublished`. Once no report is on its way, the verdict the orchestrator applied last is the one the monitor published last (#155). Harm: routing and the sweeps follow an older tunnel state.
- `ApplyOnlyFromCurrentSession`. No entry-file write is decided while the monitor is stopped, from a verdict a stopped session left: a Start's apply and its gate-moved correction read a gate that `stopVPNMonitor` reset to `.unknown`, fenced against every report the stopped session stamped. Harm: if the VPN dropped while the proxy was stopped, the files come back, and with the gateway under a managed domain reconnection stalls until the new session's first reading lands. This was the U4 gap, fixed by #324; the `u4-gate-kept-at-stop` and `u4-no-fence-at-stop` mutants put it back.
- `PromptRead`. When the host asks a running monitor for a reading (a wake or a settled path change), a reading of that session follows: until one is decided, the requested read is still queued, or the session is gone. The audit reads anyway, so without this a request that read nothing would pass every other property, only later. Harm: a verdict that went stale across a sleep stays until the next notification or audit (#314).

Liveness, under the fairness in `Fairness`: code that has work runs, every task waiting on `platformWork` resumes, time passes, and the helper and the VPN client come back. Startup progresses: a Start whose DNS came first goes on to its proxy or is stopped, and a Start whose surfaces are applied reaches `startObservers`, which assumes the DNS and tunnel member starts return. Nothing forces the store to heal, a Start or a Stop.

- `NoStuckUnknown`. While the proxy runs and the store can be read, the gate leaves `.unknown`.
- `FilesFollowVPN`. The entry files end up present exactly while the proxy runs, the store reads and the tunnel is up.
- `VPNReconnects`. A VPN that is down comes back: no entry file keeps the client from resolving its gateway (the bootstrap deadlock).

## Bounds

Every check runs two Starts, each with one Stop, one of which may take the proxy alone down and keep the monitor running. Each also has one notified tunnel drop and one store outage, with the VPN client reconnecting after each. Each check adds one more kind of trouble: `safety-core` a refused subscription cancel and a consumer restart from inside `onEvent`; `lost-notification` a store change whose notification never arrives, in place of the notified drop, and one request for a reading (`Prompt`) that can find it, and checks every safety invariant and every liveness property in one run (it replaces `safety-lost-notification` and `liveness-lost-notification`, whose names `--only` still takes); `-helper-outage` a helper that stops answering; `-orchestrator` the orchestrator's reactions. `orchestrator-prompts` carries a request through to the orchestrator: with the orchestrator on, an unnotified change in place of the notified drop, no store outage, and two requests, so two can share one queued reading; the `u5-wake-guesses-connected` mutant runs there. The budgets are in `check.py`.

The helper-outage checks are the exception, because there every operation's outcome can be recorded out of order and the places matter. The default tier runs `safety-helper-outage` at one Start and `liveness-helper-outage` at one Start with no store outage. The full tier runs them at two Starts and at one Start with the store outage; the store outage is the case where the repair must remove the files while the proxy runs and the gate stays `.unknown`. It also runs `liveness-restart-helper-outage`: two Starts with the helper outage and no store outage, where a report landing after a Stop of the proxy alone queues the next Start's correction and the helper fails it. `liveness-restart-helper-store-outage` adds the store outage: every fault budget of the full `safety-helper-outage` under the fair liveness properties (28.4M distinct states, depth 66). TLC ran past 70 minutes and 12 GB on 12 cores without finishing it, so it runs on tlx alone, in its own `combined` shard with a 6 GiB memory budget and 24 GiB of spill files (it peaked at 8 GB resident and 5.5 GiB of spill); `check.py` refuses to start it on a machine with less than 12 GiB of memory or 26 GiB of free disk, and `--engine both` or `tlc` skips it and says so.

Measured at 745a08a on an 18-core M5 Max shared with other work (decision 0057), default workers:

| Check | Distinct states | tlx | TLC |
| --- | --- | --- | --- |
| `safety-orchestrator` (default) | 35.9M | 11 s | 268 s |
| `liveness` (default) | 0.7M | 4 s | 133 s |
| `liveness-restart-helper-store-outage` (full, 4 workers, `-maxmem 6G`) | 28.4M | 275 s | does not finish |

The whole default tier with both engines took 15 minutes, nearly all of it TLC. On a four-core GitHub runner TLC took 579 s for `safety-orchestrator`; the CI runs of decision 0057 record tlx's times there. TLC's full tier took 80 to 130 minutes for this spec as one job on such a runner, and the shard jobs allow 120 minutes, the reference jobs 240.

After the kept-Stop correction (#359), TLC explored 8.7M distinct states for full-tier `liveness-helper-outage`, 43.9M for `safety-helper-outage` and 50.1M for `safety-orchestrator`. The table above measures the earlier model.

The proxy launches on a readable store with the VPN up or down. A launch on an unreadable store is a `StoreBreak` before the first Start, and a tunnel that lost its address reads, to a new session, as no tunnel. A wake-up made stale by a newer one is dropped from the queue, because `wake` compares `wakeID` and does nothing. A Stop or a restart from `onEvent` drops the queued start blocks and wake-ups of the old generation (`DropObsolete`), because `start`'s block and `attempt` check `isCurrent` first and the generation never comes back; store callbacks stay, because running one clears its subscription's mark. What a stopped session or a finished apply saw is cleared, because nothing reads it again. Inside the barrier (`emitted`, `calling`) the monitor's record keeps only what the rest of the delivery reads, its generation and verdict and, before the verdict check, whether to deliver it (`InBarrier`); `Enter` has already used the rest. Clearing the generation and verdict too when there is nothing to deliver merges no state: `Enter` has just copied both into the session. Report stamps and queue places are only compared with one another: stamps restart from 0 once no report is in flight, and after each record the places still held are renumbered 1..n in order. With no helper outage nothing is ever pending, so places stay 0 and a VPN operation's record, a no-op then, is folded into `PlatformRun`. Without the orchestrator, a report the gate will skip does nothing when it runs, so it is dropped when the newer one is taken, or at the Stop that fences it. Each of these cuts states without removing a behaviour the code has; undo one if the code starts to read what it drops. One tunnel stands for the store, the flap windows are fixed, and real time is three marks per loss (inside `minVisible`, inside grace, past both).

## Coverage record

Reviewed through `bbaf9775` for 0.8.1. Compare every covered declaration before advancing the reference above.

- On wake, a confirmed VPN transition or a replacement tunnel, the orchestrator retires cached direct origins and link-local failures synchronously (#200). This adds no suspension, monitor prompt or report. The admission decision, sweep order and wake request in `OrchHandle` and `Prompt` are unchanged. Cache contents are outside the model.
- A wake or settled path requests a reading (`Prompt`, `PromptItem`). Only the monitor publishes a verdict (#314). The trusted-network observer also asks for a reading after a path change or kernel wake repair (0061). It does not publish to this gate.
- The wait for the configuration store and its outcome event precede the proxy's surface work. A held or superseded Start does not enter `HStartBegin`. Once admitted to that work the order of `HStartBegin`, surface correction and `HStartObservers` is unchanged (#419, #464).
- A whole-host Stop in this spec can restart. It keeps the monitor through DNS teardown and can retry a failed clear while the host lives. See the terminal Quit boundary below and the separate Swift checks for saved intent in `RuntimeModuleIntentTests`.

Removing the unused Foundation import in `SplitDNSVPNGate.swift` leaves `GateAdmits`, `Wanted` and the file operations unchanged. The gate still takes the same reports in order.

The proxy Stop's clear keeps the intercept files that DNS still serves, and an entry whose domain an intercept holds is neither written nor removed until it lets go (#450, decision 0074). The model has one entry and no intercept files, so `files` still stands for an entry no rule shares, and `HStopEnd` still removes it. `DNSManagerOwnershipTests` and `pm-sim dns-resolver-owners` cover the shared file.

The daemon's loop over what should run (#590, decision 0081). It sends the Starts and Stops of single modules that a client can send, through the same `runAdmittedStart` and `runAdmittedStop`, so `HStartBegin` and `HStopBegin` stand for them too. `runAdmittedStart` and `runAdmittedStop` save the record of the Stops after their last step, on a queue of its own. `tearDown` and `tearDownProxy` no longer stop a proxy or tunnels whose own start failed, because the kernel has already closed them. Every modelled step of a Stop (`runtimeStarted`, the monitor stop, the entry-file clear and its outcome) still runs then.

Conduit's one temporary DNS entry (decision 0082). A transition, a settled path and a wake now ask for a DNS entry pass where they reconciled saved DNS settings, at the same places in `handleVPNStateChange`, `settleNetworkPath` and `repairAfterWake`: after the entry files landed and the orchestrator heard of the transition. A Start over a forwarder a Stop kept serving asks for the entry in its own turn instead of queuing a reconcile. That is after `HStartBegin` and before `HStartObservers`, where a DNS start already waited for the helper. None of this publishes a verdict, writes an entry file or changes `runtimeStarted`. The entry has its own model (skill `vpn-dns-override-model`).

The port an intercept resolver file names (#451). `applyProxySurfaces` hands the resolver sweep the forwarder's bound port instead of a flag. The entry files, their order on the platform queue and `runtimeStarted` are unchanged.

| Model | Code |
| --- | --- |
| `store`, `Read`, `Notify`, `pendingCb`, `liveSubs` | `SystemTunnelStore` / `TunnelStoreReading.read`, `subscribe` (configd marks each subscription once; a cancelled session's queued callback may still run, `FakeTunnelStore.signalsQueuedBeforeCancelStillRun`) |
| `Settle`, `Outcomes`, `HasDeadline`, `NextLoss`, `AgeLoss` | `Sources/ProxyKernel/Network/VPNFlapTimer.swift`: `VPNFlapTimer.reconcile`, `settle` (blind gap per 0047) |
| `ReadDue` | `Sources/ProxyKernel/Network/StoreReadSchedule.swift`: `failed(at:)` retry, `succeeded(at:)` audit |
| `lc`, `IsCurrent` | `Sources/PlatformMac/VPNStatusMonitor.swift`: `LifecycleState`, `isCurrent` |
| `StartItem`, `HStartObservers` (start half) | `VPNStatusMonitor.start` and its `monitorQueue.async` block |
| `Attempt` | `VPNStatusMonitor.attempt` (subscribe, install under the lifecycle lock, read) |
| `StoreItem` | `VPNStatusMonitor.storeChanged` |
| `WakeItem`, `WakeFire`, `Arm`, `StaleWakes` | `VPNStatusMonitor.wake`, `arm` (one `Task` on `StoreObserverClock.sleep`, `wakeID`) |
| `Decide` | `VPNStatusMonitor.reconcile`, the part before `barrier.deliver` |
| `Enter`, `VerdictCheck`, `Call`, `EnterCheck`, `VerdictCheckOK` | `reconcile`'s `barrier.deliver` block: session, arm, events, names, `onChange` |
| `StopMonitor`, `StopWaitsForBarrier`, `BarrierPCs` | `VPNStatusMonitor.stop`, `Sources/PlatformMac/ObserverStopBarrier.swift` |
| `CallbackRestart` | a consumer calling `stop` and `start` from `onEvent` (`ObserverStopBarrier` is recursive) |
| `Call` (stamp and hop), `stamp`, `inbox` | `RuntimeHost.init`'s `vpnStatusMonitor.setOnChange` closure, `VPNObservationSequencer.next`, `ObserverDeliveries.deliver` |
| `HostDeliver`, `GateAdmits`, `HostTakesReports`, `OrchestratorAfterFiles`, `EntryOp`, `Wanted` | `Sources/ConduitRuntime/RuntimeHost.swift`: `handleVPNStateChange` (no guard; gate turn, then `await reconcileEntryFiles`, then the orchestrator), `reconcileEntryFiles`; `splitDNSGateOrder` (`VPNObservationOrder.admit`); `Sources/PlatformMac/SplitDNSVPNGate.swift`: `entriesWanted`, `update`, `action`, `entryFileOperation` |
| `HStartDNSFirst`, `HStartSurfaces` | `RuntimeHostLifecycle.runStartEffect` -> `openForwarderFirst` -> `openForwarder` -> `startObservers` (decision 0086), then on to `HStartBegin` |
| `HStartBegin` | `RuntimeHostLifecycle.runStartEffect` -> `RuntimeHost.applyProxySurfaces`: `vpnConnected`, `gateReportSeen`, `entryPlace`, the `platformWork.run` block |
| `RecordOutcome` (owner `start`, `correction`), `StartedAtSurfaces` | `applyProxySurfaces` after its block: `recordSplitDNS(.start)`, `runtimeStarted = true`, the `gateMoved` correction through `reconcileEntryFiles` and its record |
| `HStartObservers` | `RuntimeHostLifecycle.runAdmittedStart` after `applyProxySurfaces`: `startDNSModule`, `orchestrator.startTunnels`, then `startObservers` |
| `ObserversRunning` | `RuntimeHost.networkPathObserving`: set in `startObservers` beside `vpnStatusMonitor.start()`, cleared in `tearDown` beside `stopVPNMonitor()` |
| `HStopBegin`, `HStopEnd`, `StopPhases`, `RecordOutcome` (owner `stop`) | `RuntimeHostLifecycle.tearDown`: `HStopBegin` is its first turn, `runtimeStarted = false`; `HStopEnd` follows the awaited DNS teardown (`endSystemDNS`, which takes the DNS entry back and puts back settings an older version changed, then `orchestrator.stopDNS`), with `stopVPNMonitor()` when every module goes down, and `tearDownProxy`'s `stopPlace`, `resolvers.clear` and `recordSplitDNS(.stop)`. `HStopBegin(FALSE)` is a Stop of the proxy alone, with DNS or tunnels staying up: the monitor and the gate's verdict stay. A Stop of every module whose DNS teardown kept the forwarder serving is one too |
| `GateForgetsAtStop`, `FenceAtStop`, `ghost.forgot` | `RuntimeHost.stopVPNMonitor`: `splitDNSGate = SplitDNSVPNGate()`, `splitDNSGateOrder.skip(through: vpnSequencer.issued)` (`VPNObservationOrder.skip`, `VPNObservationSequencer.issued`) |
| `platQ`, `done`, `PlatformRun`, `files`, `helperUp` | `Sources/PlatformMac/PlatformWork.swift` `run`; `SplitDNSVPNGate.perform` -> `DNSManager.applyEntryFiles` / `clearEntryFiles` through the helper; `done` is the tasks `platformWork.run` has finished for and that have not yet resumed on `RuntimeActor` |
| `repair`, `NextPlace`, `RecordOutcome`, `RecordKeeps`, `Retry` | `Sources/PlatformMac/SplitDNSEntryFileRepair.swift` `queue`, `record` (the `startedAt < generation` guard), `desiredOperation`; `RuntimeHost.recordSplitDNS`, `observeHelperForSplitDNS`, `retrySplitDNSEntryFiles` |
| `OrchHandle`, `OrchAdmits`, `orch` | `Sources/ProxyKernel/Proxy/ProxyOrchestrator.swift` `handleVPNStateChange` up to its first suspension: `vpnObservations.admit`, the switch over the change, `startStrandedSweeps`, `holdStrandedSweeps`, `resumeStrandedSweeps` |
| `Change`, `Recorded`, `ConfirmsAfterBlind`, `React` | `Sources/ProxyKernel/Network/VPNReactionHistory.swift` `record` (`.blinded`, `.transition`, `.confirmed(afterBlind:)`, nil) |
| `Prompt`, `PromptQueued` | `RuntimeHostWake.startWakeObserver`'s wake callback and `RuntimeHost.settleNetworkPath`, each calling `VPNStatusMonitor.requestReconcile`: the lifecycle read and `requestQueued` under its lock, and the `monitorQueue.async`. `ProxyOrchestrator.handleSystemWake` writes no VPN state |
| `PromptItem` | the block `requestReconcile` queues: `requestQueued` cleared, `session?.generation == generation`, then `attempt` |
| `VPNConnect`, `CanConnect` | the VPN client: it reaches its gateway only while no entry file captures the gateway's name |

`ObserversRunning` is `networkPathObserving`: `startObservers` sets it in the turn that starts the monitor, and `tearDown` clears it in the turn that calls `stopVPNMonitor`, only when every module goes down, so it is `lc.started` and stays set through a Stop of the proxy alone. The `b3-failure-before-stop-dropped` mutant puts back `guard networkPathObserving else { return }` at the top of `handleVPNStateChange` (the 179b477f shape, `HostTakesReports`), which returns from the whole handler: the gate and the orchestrator both miss a report that lands after a whole-host Stop. Since #324 the gate refuses such a report anyway, so the guard no longer harms the entry files; it harms the orchestrator, which `handleVPNStateChange` tells of every report, a gate-refused one included. A store failure published just before the Stop, its delivery still on its way, leaves the orchestrator on the last definite verdict while the monitor last published `.unknown`, so the history never goes blind; `OrchestratorFollowsLastPublished` catches it in `safety-orchestrator`. The `blinded-keeps-sweeps` mutant removes `wasBlind ||` from `VPNReactionHistory.record`'s guard, the Swift change itself; the tunnel-replacement half of that guard is not modelled. The `stop-gate-reset-before-dns-teardown` mutant resets the gate in `HStopBegin`, before the DNS teardown, while the monitor still runs: a report the monitor sent before the Stop lands in the gap and puts the stopped session's verdict back (`GateFollowsLastPublished`). It is reachable only because the Stop is two steps.

Each atomic step and why it is one:

- `MonStep` with `Decide`: one `monitorQueue` block up to `barrier.deliver`. Only the monitor thread touches `session`; a Stop on another thread between a check and the install is covered by a Stop before the step (the check fails) or after it (the publish check fails).
- `Enter`, then `VerdictCheck`, then `Call`: inside `barrier.deliver`. Another thread's `stop` cannot enter (`StopWaitsForBarrier`); only a callback can stop from inside, so the steps split where a callback runs.
- `HostDeliver`: one `RuntimeActor` turn. The gate's admit and update, the decision and the `platformWork.run` queueing happen with no suspension (`handleVPNStateChange`'s comment, `PlatformWork.run`). A report the gate skips still goes on to the orchestrator. When nothing is queued, `reconcileEntryFiles` returns without suspending and `orchestrator.handleVPNStateChange`, a `RuntimeActor` method, runs its order check, `VPNReactionHistory.record` and the sweep decision before its first suspension, so they are part of this turn. When an operation is queued, the task waits for it and calls the orchestrator in its `RecordOutcome`.
- `PlatformRun`, then `RecordOutcome`: the operation runs on the platform queue in queue order; the task that queued it resumes on `RuntimeActor` later, in any order against the other waiting tasks, and records it. `SplitDNSEntryFileRepair.record` drops an outcome queued before one already recorded. `recordSplitDNS` suspends again only to retry a failed intercept refresh, which the model leaves out, so the record and the rest of the task's turn are one step: the start's `runtimeStarted = true` and correction, or the orchestrator call.
- `HStartDNSFirst`, then `HStartBegin`: with **Manage system DNS**, `openForwarder` awaits the forwarder's start and the first network reading after `startObservers`, and the proxy's own start is awaited after that. In between, the monitor publishes and the gate moves with `runtimeStarted` false. A Stop there, or a proxy that cannot bind, takes everything down (`HStopBegin(TRUE)`). A Start over a running monitor starts no second one and goes straight to `HStartBegin`.
- `HStartObservers`: a separate step, because `runAdmittedStart` awaits the DNS and tunnel member starts between `applyProxySurfaces` and `startObservers`. In between, the proxy's surfaces are up and, unless DNS came first, no session of the new Start is reading; reports of the last session can still land.
- `HStopBegin`, then `HStopEnd`: `runtimeStarted = false` is one turn; the DNS teardown awaits `endSystemDNS` and `stopDNS` before `stopVPNMonitor()` (c9bfbd1). In between, the monitor still runs: its reports land with `runtimeStarted` false and can queue only a removal, and a helper retry may run. `HStopEnd` stands for the monitor stop and the clear's queueing together: the tunnels' awaited stop between them sees a gate that refuses every report the stopped session stamped, so a report landing there queues nothing. `HStopEnd` is weakly fair: a Stop that began finishes, which assumes the awaits return.
- `Prompt`: `requestReconcile` reads the generation under the lifecycle lock and queues its block. A Stop between the two is the same as a Stop after the queueing: the block's checks drop it (`DropObsolete`).
- `Retry`: `retrySplitDNSEntryFiles`' decision turn (`planRetry` and the queueing). `observeHelperForSplitDNS` checked and set `splitDNSRetryInFlight` earlier; the model takes both at the decision, which is where the gate and `runtimeStarted` are read.

- Terminal process Quit (#465). The model's whole Stop is restartable and keeps the host alive to retry a failed clear under the fairness assumption on `Retry`. The Quit latch retires helper observations and queued retries, records the terminal clear in `recordSplitDNS` and leaves any residue for recovery by the next owner. The gate, queue order and retry decision for a live host are unchanged. `DaemonRuntimeHostTests` covers the latch before delivery, before the physical lock and after a failed clear with the host retained.

Decision 0085 added one call to `RuntimeHostLifecycle.tearDown` and changed no modelled step. Before it waits for the effects in flight, a Stop of DNS cancels the timer behind `dns.entry_missing`. The timer only emits an event: it reads no VPN state, and nothing in the detection chain waits for it or reads it. The model still holds. Since 0086 only a teardown that still holds DNS's lane cancels it.

## What it leaves out

- Resolver inspection after a configuration edit or during legacy adoption (#445). The model has one configured entry and no journal or directory permissions. An inaccessible file for a deleted entry now keeps the Swift repair pending through the existing residue guard. The ordering in `PlatformRun`, `RecordKeeps` and `Retry` is unchanged. `SplitDNSEntryFileRepairTests`, `DNSManagerOwnershipTests` and `pm-sim split-dns-helper-retry` cover denied access and retry.

- The two-tunnel timer, Settings window changes, names (`connectedInterfaceName`, `liveInterfaceNames`), disconnect reasons and malformed keys: `VPNFlapTimerModelCheckTests` and `VPNStatusMonitorTests`.
- The attempt numbers that decide which failures emit `vpn.store_failed`: every failure is modelled as emitting.
- A Stop of DNS or tunnels alone (the model's Stops take down everything, or the proxy alone), so also the monitor stop of a later Stop of DNS alone after a Stop of the proxy alone, or after a kept Stop, a Stop during a Start, lifecycle-lane supersession, the DNS and tunnel members (only the time their starts take, as `HStartObservers`), intercept resolver files and their refresh retry in `settleResolverSwitchBaseline`, residue, config reloads and the resolver switch, launch recovery, and files left by a crash.
- What `handleVPNStateChange` does after the orchestrator returns (`reconcileSystemDNSIfRunning`) and the orchestrator's work after its first suspension.
- The orchestrator's routing, probes and direct mode; only `VPNReactionHistory` and the sweeps are modelled, in their own check.
- `LiveSplitDNSDetection` and `PushedResolverMonitor` (decision 0044), which share the barrier but not this gate, and the read the host requests of `PushedResolverMonitor` on a wake or a settled path (#387). The DNS entry that builds on them (0082) is its own spec, `VPNDNSOverride.tla` (skill `vpn-dns-override-model`). That includes `stopVPNMonitor`'s `splitDNSDetection.vpnObserverStopped()` and `applyPendingSplitDNSDetection()`, so `LiveSplitDNSDetection.swift` is not in `COVERED`.
- `vpn.reconcile_requested`, which `requestReconcile`'s block emits inside the barrier before its `attempt`.
- A request that lands on `monitorQueue` before the start block it raced: in Swift its session check drops it and the start's own read serves it; in the model `Prompt` reads the lifecycle and queues in one step, so it always lands after.
- A wake-up or a requested read that re-reads an unchanged store does not happen (`WakeFire` and `Prompt` need `~ghost.fresh`). That is sound because a reconcile on the same reading is idempotent, which the timer tests check.

## A real bug or a modeling error?

When a check fails, read the path with `/statechart`, then:

1. Map each step to the code through the coverage record. If a step does something the code cannot do (two `monitorQueue` blocks at once, a Stop inside the barrier from another thread, a gate update and its queueing in two turns), the model is wrong: fix the action and say why in the commit.
2. If every step is possible, replay it in a test over `FakeTunnelStore`, `FakeStoreObserverClock` and the `RuntimeHost` harness. A replay that shows the harm is a bug: file it with the path in the code's words. Do not weaken the property or the model to make it pass, and do not fix product code as part of a model change.
3. A path that is possible but harmless means the property is too strong for what the owner decided; ask the owner before changing it.

## When the code changes on purpose

Change the action that stands for the code, keep the property, and run `check.py --mutants`. Every mutant must still be caught; a mutant whose text no longer matches the spec makes `check.py` stop with the text it looked for, so update its edit to the new spec. A mutant that names a check (`check=` in `check.py`) runs at that check's bounds in each tier, so one named for a `--full` check runs only with `--full`. When a code change makes a mutant's bug harmless to one property, check it against every property its change can reach before you remove it: #324 made `b3` harmless to the gate and the entry files, but not to the orchestrator. Remove a mutant only when no property can catch it, say why in the skill and the commit, and do not keep one that cannot fail. Add a mutant for each new bug you fix in this chain: the Swift change that reintroduces it, the same change in the spec, and the property that catches it. Then update the coverage record and move the sync commit.
