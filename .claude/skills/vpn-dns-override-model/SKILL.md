---
name: vpn-dns-override-model
description: Model-check Conduit's DNS entry (decision 0082, with 0049's rules under a full-tunnel VPN): the helper's one temporary DNS key and DNSEntryPublisher, the fail-safe DNSFailoverRelay, HelperDaemon's kevent loop, DNSEntryPolicy and DNSEntryController, PushedResolverReading, RuntimeHostDNSEntry and RuntimeHostSplitDNSDetection's ordering, with the TLA+ spec formal/vpn-detection/VPNDNSOverride.tla. Use when a change touches any file in its coverage record, or for a bug where lookups hang or fail with Conduit's entry first, the entry outlives Conduit or the VPN, does not come back after a flap or a configd restart, the VPN's own DNS key is written, a lookup goes to a server other than Conduit without a VPN, or a lookup loops back to Conduit.
---

# DNS entry model

Decision 0082 makes macOS ask Conduit first through one temporary dynamic-store key of the helper's own, with or without a VPN, and never changes a saved DNS setting or a VPN client's keys. The key names the helper's relay, which forwards to Conduit's forwarder. Under a full-tunnel VPN the relay fails each lookup over to that VPN's servers, read live from the VPN's untouched key (decision 0049), and the key is published only once Conduit named that tunnel with those servers. Without one, Conduit is the only server the relay knows, except behind a key that should be gone and that the store will not remove: then the network's own servers answer. The spec keeps its older name, `formal/vpn-detection/VPNDNSOverride.tla`.

It models one VPN service, present or absent at the start: its DNS key and IPv4 key and the VPN gate; configd's restarts; Conduit's key; the helper (up or down, what it was asked for and by whom, the port and servers its relay has, its probe streaks and the ticks since its last confirmed answer, a failing probe socket, a cleanup the store refused and a relay stop deferred for it, the halves with a real-query failure awaiting the recheck, a command that holds its loop while time passes, its view of the store) and its owner watch; the expiry watchdog, which acts between the loop's steps and may be refused; the relay's mode; Conduit's forwarder, which may answer the probe name and lose real queries over both halves or over TCP only, and may move to another port; and the app's reading, its split-DNS set in use, held and last taken, its one request to the helper and what it knows of the tunnel the helper holds, whether it follows the VPN's resolvers, and a DNS section edit's restart of the forwarder. The model checker visits every interleaving of those steps under small bounds. It is a separate spec from `VPNDetection.tla` (skill `vpn-detection-model`), which models the gate's own chain and the entry files.

## Does my change touch it?

It does if it changes the behaviour of any function in the coverage record below, or adds a path that publishes or removes Conduit's key, writes any VPN key, changes where the relay forwards, feeds `DNSEntryPolicy`, or orders a request to the helper against a split-DNS set update.

```sh
python3 formal/vpn-detection/check.py --full-for bbaf9775
```

prints `override` when covered code's file, the spec or this skill changed since the sync commit; `--changed REF` lists the files. `formal/vpn-detection/coverage.json` is the one list of covered code: whole files, or the functions the spec describes in a shared file.

`scripts/check-model-drift.py` runs on every pull request and fails when covered code changed and neither the spec nor the coverage record below did (decision 0067). When no modelled step changed, add to the record what changed and why the model still holds.

## Run it

```sh
python3 formal/vpn-detection/check.py --spec override --mutants
```

That runs the six checks and every mutant (times in **Bounds**). `--full=override` runs the larger bounds; `--only <check or mutant>` runs one. It runs tlx 0.2.1 in TLC-compatible mode where a pinned build exists (macOS arm64, glibc Linux) and TLC 1.7.4 elsewhere, and says which; `--engine both` runs both and fails on any difference in verdict, violated property, or states and depth of a completed search (decision 0057; the detection skill's **Run it** has the details). The first run fetches the pinned tlx archive, or `tla2tools.jar` for TLC (Java 11 or later), into `formal/.tools/` and checks its SHA-256. Each run writes `formal/vpn-detection/.out/<name>/tlx.out` or `tlc.out`, and a tlx violation also `trace.json`. tlx names the temporal property it finds violated, so a liveness mutant must violate exactly the one it expects.

Pull requests and pushes to `main` that change either override module or the shared `check.py`, `ci.py` or `progress.py` run this spec at default bounds with mutants on tlx alone. Changing either checker's version, target or digest also runs the TLC reference and platform jobs, as does unreadable history ([decision 0070](../../../docs/decisions/0070-tlx-on-pull-requests-and-main.md)). Preview the plan with `python3 formal/vpn-detection/check.py --ci-plan pull_request origin/main`.

Run `--full=override --mutants` locally when `--full-for origin/main` names this spec. Nightly runs compare both engines at full bounds for the specs selected against the last green nightly. Manual and tag builds compare both full tiers. See the [verification log](../../../formal/CHANGELOG.md) for the release checks and their bounds.

The override checks run together on tlx. The independent TLC jobs split them across `rest`, `liveness` and `helper-faults`, with `relay-safety` added at full bounds. Run `check.py --matrix override --full` to see the direct shards. The macOS arm64 and Linux arm64 platform jobs also compare the override spec at default bounds. The [comparison](../../../formal/vpn-detection/ci.py) requires reports for the same commit and workflow attempt. Rerun the whole workflow if a producer needs a retry.

Full runs also try [the progress proof](../../../formal/vpn-detection/VPNDNSOverrideProgress.tla) beside the ordinary temporal checks. Reproduce it with `python3 formal/vpn-detection/progress.py override`. Each selected action must remain individually weakly fair. If the proof fails, run `check.py --engine both --full --only <check>` for the direct temporal verdict before diagnosing the product. See [decision 0071](../../../docs/decisions/0071-parallel-vpn-model-checks.md).

Read every result with the `/statechart` skill: give it the spec and the config from `.out/<name>/`, and it shows a violation as its shortest path in plain words. Replay a path against the Swift, one step per action, in a publisher test over the fake session store and probe, a relay test, or a pm-sim scenario over `FakeMachine`.

## What it checks

Each property's comment in the spec says what it guarantees.

- `KeyHasRelay`. While the helper is up, a key in the store has a relay behind it. A relay whose thread died is exempt until the helper restarts it. Harm: every lookup is refused.
- `KeyAnswered`. Under a full tunnel, once the helper has handled the VPN's last change, every lookup is answered by Conduit or by that VPN's servers. The one exception is `Unnoticed`: a forwarder that answers the probe name and loses real queries over a half, before a tick or a request has seen the loss there. Harm: every system-resolved name hangs (0049, experiment 2).
- `OffVPNOnlyConduit`. Without a full tunnel the relay of a key that is wanted knows no server but Conduit, however slow Conduit is. Harm: the network answers a proxy's name while Conduit sends credentials to it (0082, item 4).
- `LingeringKeyServed`. Without a full tunnel, behind a key whose removal the store refused, the relay asks the network's own servers. Harm: after a Stop or a crash every lookup asks a Conduit that is gone, for as long as the store refuses.
- `BoundHeld`. A published key never goes more than `UnverifiedTicks` (30 s) without a confirmed answer, whether or not a tick runs. Harm: a command that holds the helper's loop keeps a key in front of a Conduit nobody has confirmed. Without a VPN this is what ends a hung Conduit's hold on the Mac's DNS.
- `VPNKeyUntouched`. Nothing Conduit does writes the VPN's DNS key. Harm: Conduit fights the client over its own state.
- `NoLoopbackTarget`. The relay never fails a lookup over to a loopback server taken from the VPN's key. Harm: the lookup loops or reaches a server that is not the VPN's.
- `KeyWithdrawn`. Once the helper has handled every pending event (the owner's exit, the store's notifications, a cleanup the store refused), Conduit's key exists only while its owner is alive and, under a full tunnel, only for the servers Conduit named. Harm: the entry outlives Conduit, or stands in front of a VPN whose servers Conduit does not have.
- `InternalNamesServed`. While the relay sends the key's lookups to a serving Conduit under a full tunnel, and the helper has handled the VPN's last change, Conduit's set in use is the VPN's current servers. Harm: internal names fail.
- `LatestSetWins`. The set in use, or the one held for the helper, is the last one taken. Harm: a VPN's servers from before a flap come back.
- `NoSelfReference`. The reading, the set in use and a held set never hold `127.0.0.1`. Harm: the forwarder queries itself.
- `AsksOnlyWhileDNSOn`. After a DNS Stop, until the next DNS Start, the app asks for no entry, also when the Stop kept the relay serving (8a29485, decision 0053). Harm: Conduit takes the Mac's DNS again behind a Stop.
- `StopEndsEntry`. A Stop the helper answered leaves nothing wanted, and no key unless the store refused its removal. Harm: Conduit keeps the Mac's DNS after a Stop.
- `NamesOnlyWhileFollowing`. Once `dns.followVPNResolvers` is off, the app names no tunnel. Two guards keep it, the followed reading and the servers in use, so no single-switch mutant breaks it. Harm: the entry in front of a VPN whose servers Conduit no longer serves.
- `AsksKeepUp`. While no pass is asked for and none runs, the last request said what a new one would: the forwarder's port and the tunnel. Harm: after an edit moved the forwarder, or a VPN came during the rebind, macOS asks a port nobody serves, or the VPN's own DNS stays first, until the next periodic check (#403, #451).
- `EventuallyWithdrawn` (liveness, under weak fairness of the helper's steps; the app and the client are not assumed fair). A key that a live, serving Conduit does not stand behind is withdrawn, unless Conduit serves again. Without a full tunnel a forwarder that answers the probe name and loses other lookups keeps the key, because those may just be slow (0082, item 5). Harm: the key lasts on failover alone.
- `KeyReturns` (liveness). While Conduit could serve (owner alive, asked for, the tunnel named if there is one, relay up, probe passing), a key that is gone, after a flap or a configd restart, is published again. Harm: Conduit silently stops being asked.

## Mutants

Each must be caught. The `swift` text in `check.py` names the change in the code that it mirrors.

- `ov-no-per-query-failover` (`KeyAnswered`). The relay fails over only when a tick switches its mode.
- `ov-key-points-at-conduit` (`KeyAnswered`). The key names Conduit's forwarder instead of the relay.
- `ov-failover-to-loopback` (`NoLoopbackTarget`). The relay keeps a loopback server from the VPN's key.
- `ov-servers-kept-off-vpn` (`OffVPNOnlyConduit`). The relay keeps a VPN's servers after the disconnect.
- `ov-lingering-key-unserved` (`LingeringKeyServed`). Without a full tunnel the relay gets no server behind a key that should be gone. `DNSEntryPublisherTests.testWithoutAVPNALingeringKeyIsServedByTheNetworksOwnServersUntilItIsGone` replays it.
- `ov-unusable-vpn-list-matches` (`KeyWithdrawn`). A full tunnel whose key lists no usable server matches a request that names no tunnel. Found by this model; `DNSEntryPublisherTests.testAVPNWithoutAUsableServerKeepsItsOwnDNSFirst` replays it.
- `ov-servers-come-late` (`KeyAnswered`). Servers that come after Conduit already lost lookups are not turned to until the next tick. Found by this model; `DNSEntryPublisherTests.testServersThatComeWhileConduitLosesLookupsAreTurnedToAtOnce` replays it.
- `ov-key-kept-after-owner-exit` (`KeyWithdrawn`). The owner's exit ends the watch but leaves the key.
- `ov-no-note-exit` (`KeyWithdrawn`). No owner watch.
- `ov-no-republish-after-configd-restart` (`KeyReturns`). The helper does not watch its own key.
- `ov-writes-vpn-key` (`VPNKeyUntouched`). Publishing also writes `127.0.0.1` into the VPN's key.
- `ov-reads-own-key` (`NoSelfReference`). The parser reads Conduit's key as a pushed resolver.
- `ov-kept-stop-asks` (`AsksOnlyWhileDNSOn`). A Stop that kept the relay serving still asks for the entry.
- `ov-named-before-live-set` (`InternalNamesServed`). The tunnel is named before the set in use has its servers.
- `ov-set-dropped-before-release` (`InternalNamesServed`). A new set is applied while the helper may still send that tunnel's names to Conduit.
- `ov-stop-drops-set-first` (`InternalNamesServed`). With nothing to ask, in a Stop or a restart, a new set is applied at once. Found by this model; `RuntimeHostDNSEntryTests.testADisconnectDuringAStopWaitsForTheHelpersAnswer` replays it.
- `ov-held-set-outlives-newer` (`LatestSetWins`). A set that needs no release is applied past a held one, which then replaces it. Found by this model; `RuntimeHostDNSEntryTests.testAFailedUnnamingKeepsTheTunnelsServersAndTheNewestSetWins` replays it.
- `ov-failed-request-counts` (`InternalNamesServed`). A request that never reached the helper counts as answered. Found by this model; `DNSEntryControllerTests.testTheHelperHoldsATunnelUntilAReplySaysOtherwise` replays it.
- `ov-tick-ignores-refused` (`EventuallyWithdrawn`). Refusals never withdraw, and the 30 s bound is removed too, since it alone still withdraws.
- `ov-tick-ignores-silent` (`EventuallyWithdrawn`). The same for silence.
- `ov-stop-ignores-pending-cleanup` (`KeyHasRelay`). `stop-dns-relay` stops the relay while a refused removal leaves the key naming it.
- `ov-pending-cleanup-forgotten` (`KeyHasRelay`). A refused removal is reported done, so a key the closed session still holds is never removed.
- `ov-failed-probe-keeps-key` (`EventuallyWithdrawn`). A failing probe socket keeps the key with nothing bounding the time since the last confirmed answer.
- `ov-real-query-failure-per-interval` (`EventuallyWithdrawn`). The real-query check is judged one interval at a time, so an answered probe sends the lookups back to a probe-only forwarder and the key is never withdrawn.
- `ov-relay-stopped-after-publish` (`KeyHasRelay`). A relay stop deferred for a pending cleanup runs after the event that completed it, so a key published meanwhile names a stopped relay.
- `ov-no-expiry-watchdog` (`BoundHeld`). No watchdog: a command that holds the loop keeps the key past the bound.
- `ov-no-age-gate` (`BoundHeld`). `hold` does not check the age of the last confirmed answer, so the sync after a held loop republishes the key the watchdog removed.
- `ov-recheck-over-udp` (`EventuallyWithdrawn`). One real-query failure for both halves, rechecked over UDP, so a forwarder that drops only TCP lookups keeps the key.
- `ov-watchdog-gives-up-after-refusal` (`BoundHeld`). The watchdog clears the deadline before a removal the store refuses, so nothing tries it again while the loop is held.
- `ov-restart-leaves-no-pass` (`AsksKeepUp`). No pass is asked for once a DNS section edit's restart has rebound (#403, #451).

Mutants, properties and checks retired with 0049's first design (the rewrite of the client's key) and with 0082 (the change to saved DNS settings, the arm and disarm requests, the app's status poll and its own relay restart) are in the [verification log](../../../formal/CHANGELOG.md) and git history.

## Residual risk

- A hung helper with its key published hangs every lookup until it is killed. The model has no hung helper. A dead relay thread (`relay = "dead"`) is exempt until the helper restarts it, and a restart that cannot bind is left out.
- Without a VPN's servers a hung Conduit costs every lookup until the helper withdraws the key, at most 30 s (`BoundHeld`). Decision 0082 accepts that.
- The probe is one outcome per tick from the forwarder's state. A probe that fails over one half only and a forwarder that alternates refusing and going silent are not modelled; `DNSEntryPublisherTests` checks the bound that covers the alternation.
- The real-query check is modelled per half, as a forwarder that loses real queries over both halves (`probeOnly`) or over TCP only (`tcpLost`) while the relay sends them to it. The lookups of that first interval wait out their lifetime on Conduit before the relay asks the VPN's servers. `Answers` does not track that delay, so the window is exempt (`Unnoticed`), and `DNSFailoverRelayTests` and `dns-own-key-conduit-probe-only` check that the first lookup is answered.
- The watchdog removes the key only between the loop's steps and ends the publication with it. A key another session adds at the path after that is not modelled; `DNSEntryPublisherTests` checks that the loop leaves it alone.
- An unreadable read of the VPN's key, where the publisher keeps its last servers and withdraws, is not modelled; `DNSEntryPublisherTests` checks it. A refused removal is a bounded store fault (`MaxRemovalRefusals`).
- A Stop ends as the app's request ends, answered or not. `StopEndsEntry` speaks only of an answered one. The app's later tries of a Stop the helper missed are not modelled; `RuntimeHostDNSEntryTests.testASwitchOffTheHelperMissedIsTriedUntilItLands` checks them.
- The resolver order itself is assumed: Conduit's key is asked first while it exists (the test in decision 0082, and configd's source). Conduit reports a macOS change to it, and nothing here models one. Lookups scoped to a network interface are outside the model.

## Bounds

Every check starts from `OVERRIDE_NONE` (one server list, no fault), with DNS open and nothing asked yet, with and without a full tunnel up, and adds one class of trouble:

- `override-safety-client` (`OVERRIDE_CLIENT`): three lists, a disconnect, a gate flap, an IPv4 flap, a loopback list, a configd restart, a DNS Stop. `--full` adds a list and an app exit.
- `override-safety-process` (`OVERRIDE_PROCESS`): two lists, a disconnect, an IPv4 flap, an app exit, a helper crash or SIGTERM, a DNS Stop, a lost reply, a refused removal. `--full` adds a list and a configd restart.
- `override-safety-relay` (`OVERRIDE_RELAY`): two lists, a disconnect, a loopback list, a gate flap, a relay death, a forwarder fault, a DNS Stop. `--full` adds a list and an app exit.
- `override-liveness` (`OVERRIDE_LIVE`): two lists, a disconnect, an IPv4 flap, a configd restart, an app exit, a relay death, a forwarder fault; checks both liveness properties. `--full` adds a gate flap and a lost reply.
- `override-helper-faults` (`OVERRIDE_HELPER_FAULTS`): one list, a disconnect, an app exit, a forwarder fault, a DNS Stop, a refused removal, a failing probe socket, a command that holds the loop; checks the safety and liveness properties together. `--full` adds a relay death and an IPv4 flap.
- `override-dns-edit` (`OVERRIDE_DNS_EDIT`): two lists, a gate flap, a lost reply, a DNS Stop, two DNS section edits and following turned off. `--full` adds a disconnect and a forwarder fault. The other checks keep `MaxDNSEdits` and `MaxFollowOffs` at 0.

Safety mutants run at `OVERRIDE_MUTANT`; the others at the bound named in `check.py`.

Distinct states and depth with tlx 0.2.1:

| Check | Default | Full |
| --- | --- | --- |
| `override-safety-client` | 2,635,398 at 26 | 12,027,342 at 29 |
| `override-safety-process` | 1,481,640 at 31 | 10,747,333 at 31 |
| `override-safety-relay` | 14,813,080 at 28 | 105,565,233 at 33 |
| `override-liveness` | 5,940,208 at 32 | 42,919,947 at 34 |
| `override-helper-faults` | 4,123,590 at 31 | 43,983,360 at 37 |
| `override-dns-edit` | 1,495,342 at 26 | 80,355,463 at 32 |

On an 18-core laptop with other work running, the default tier with its mutants takes about a minute, and the full tier's checks about 20 minutes with four workers each. [Decision 0071](../../../docs/decisions/0071-parallel-vpn-model-checks.md) has the TLC times on hosted runners.

`Once` keeps the searches fast. Under `ENABLED`, which the fairness conditions and the search for a stuck state use, TLC works an operator's argument out again at every use. `Step` is a chain of operators that each use the one before several times, so without `Once` the same step costs over ten times as much. Pass a computed record through it when you add a link to the chain.

## Coverage record

Reviewed through `bbaf9775` for 0.8.1, then rewritten for decision 0082. Compare every covered declaration before advancing the reference above.

| Model | Code |
| --- | --- |
| `vkey`, `svc`, `ver`, `ClientRewrite`, `ClientLoopback`, `ClientDelete`, `ClientPublishDNS`, `ClientPublishIPv4`, `ClientIPv4Flap`, `ClientIPv4Back` | the VPN client writing `State:/Network/Service/<id>/DNS` and `/IPv4` (another process). `svc` is `DNSEntryPrimary.fullTunnel`; without it the primary service is an ordinary one |
| `vgate`, `GateFlap`, `GateBack` | `SplitDNSVPNGate.entriesWanted` (its chain is `VPNDetection.tla`) |
| `okey`, `ConfigdRestart` | Conduit's temporary key in the helper's session store; configd dropping temporary keys on restart |
| `h.want`, `h.tun`, `h.owner`, `h.pub`, `h.seen`, `Ready`, `Named`, `WithholdsUnnamed`, `AgeGate`, `Reconciled`, `HSync`, `NoticesOwnKey`, `WritesVPNKey` | `Sources/HelperSupport/DNSEntryPublisher.swift`: `DNSEntryIntent`, `hold` (`Ready`; `confirmedWithinBound` is `AgeGate`, `relayStopPending` the stop hold), `updateRoute` (`Named`: `.direct`, `.tunnel` or `.withheld`), `reconcile` (publish, withdraw, republish when `ownKeyState` reads absent); the store in `Sources/ConduitHelper/DNSEntryAdapters.swift`, whose notifications reach `HelperEventLoop`'s `storeChanged` |
| `h.srv`, `Routed`, `Redirected`, `DirectServers`, `NET`, `ServesLingeringKey`, `ForgetsServersOffVPN`, `TurnsWhenServersCome`, `FiltersLoopback` | `DNSEntryPublisher.updateRoute`: `setFailoverServers` with the tunnel's usable servers, and `setMode(.vpn)` for servers that come after Conduit lost lookups or to a key that should be gone; `turnToNetwork` for a primary service that is no full tunnel: no server, or `DNSEntryStore.networkServers` (`NET`) while a cleanup is pending; `DNSEntryValidation.failoverServers` and `DNSFailoverRoute.setServers` |
| `HAccept`, `Serve`, `RelayOnly`, `Ended`, `Started`, `Dropped`, `h.port` | `Sources/ConduitHelper/HelperDaemon.swift` `processRequest`: `serveDNS` (`DNSEntryPublisher.serve`), `startDNSRelay` (`relayOnly`) and `stopDNSRelay` (`stopRelay`); in the publisher `startRelay`, `dropIntent`, `endRelay` |
| `HTick`, `Confirmed`, `h.probeOK`, `h.refused`, `h.silent`, `h.unverified`, `UnverifiedTicks`, `ProbeBounded` | `DNSEntryPublisher.tick` and `confirm`: `relay.probe()`, `refusedTicksToWithdraw`, `silentTicksToWithdraw`, `unverifiedSecondsToWithdraw` over `tickSeconds`, `lastConfirmed`, `relay.setMode` |
| `h.failing`, `Lost`, `LosesOn`, `RecheckOver`, `SticksRealQueryFailure`, `RechecksPerTransport`, `Partial`, `Unnoticed` | `DNSEntryPublisher.consumeProgress`, `screened` and `toConduit` (`failing`), which count nothing without a full tunnel; `DNSFailoverRoute.conduitProgress(_:)`, `DNSFailoverUDPRelay` and `DNSFailoverTCPRelay.answerFirstFromConduit` counting, `DNSFailoverRelay.recheck(_:)` over `ask` or `askTCP` |
| `h.busy`, `h.wdOff`, `HBusy`, `HBusyEnd`, `Elapse`, `Watchdog`, `RetriesExpiry` | a request `HelperDaemon.processRequest` serves on the loop; `Sources/HelperSupport/DNSEntryExpiry.swift` (`step`, which every publisher entry point runs under, sets the deadline; `expire` keeps a refused removal due); `DNSEntryPublisher.step` retiring the publication the watchdog removed; `DNSEntryWatchdog` in `DNSEntryAdapters.swift`; `DNSEntryPublisher.checkExpiry` after every loop event |
| `h.sockFails`, `ProbeSocketFails`, `ProbeSocketRecovers` | `DNSFailoverRelay.probeUDP` / `probeTCP` returning `.failed`, read by `confirm` as no confirmation |
| `h.pending`, `Refusals`, `Removed`, `TracksPendingCleanup`, `KeepsRelayWhilePending` | `DNSEntryPublisher.removeKey` (`cleanupPending`, and `turnToNetwork` as the cleanup begins and ends), `reconcile` retrying it, `toConduit` |
| `h.stopPending`, `StopsBeforePublish`, `HDeferredStop` | `DNSEntryPublisher.endRelay` (`relayStopPending`), `removeKey` stopping the relay as the cleanup completes, `startRelay` cancelling it. `HDeferredStop` is reachable only in `ov-relay-stopped-after-publish` |
| `HOwnerExit`, `ExitPending`, `HelperFree`, `WatchOwner`, `WithdrawsOnExit` | `HelperDaemon.followOwner` and `serveDNS` watching the owner, `run`'s `.ownerExited` calling `DNSEntryPublisher.ownerExited`; `Sources/ConduitHelper/HelperEventLoop.swift` `ordered` |
| `HelperDown`, `HStart` | the helper killed or stopped (configd removing a dead session's key); launchd starting it with nothing published and no relay, because it keeps no file (0082, item 7) |
| `relay`, `RelayDies`, `HRelayRestart`, `UsingFailover`, `Answers`, `PerQueryFailover`, `KeyTargetsRelay` | `Sources/ProxyKernel/Network/DNSFailoverRelay.swift`: `DNSFailoverRoute` (mode, servers), `DNSFailoverUDPRelay` (`receiveFromConduit`, `expire`), `DNSFailoverTCPRelay.serve`, `DNSFailoverRelay.restartDeadHalves` with the publisher's `restartDeadRelayHalves`; the key's address from `ownKey` |
| `ReadingOf`, `IgnoresOwnKey`, `AppRead`, `Snap` | `Sources/PlatformMac/PushedResolver.swift` `PushedResolverReading.parse` (Conduit's key skipped by `HelperConstants.dnsEntryServiceID`); `Sources/PlatformMac/PushedResolverMonitor.swift` (a notified read, a retry, and `requestReconcile`) |
| `AskTun`, `CurTun`, `ServersInUse`, `CanAsk` | `Sources/PlatformMac/DNSEntryPolicy.swift` `ask` and `tunnel`; `RuntimeHostDNSEntry.dnsEntryInputs`, which leaves the servers a held set drops out of `serversInUse` |
| `app.asked`, `UNSURE`, `Sent`, `Replied`, `Failed`, `TracksUnconfirmed`, `AppCallFails` | `Sources/PlatformMac/DNSEntryController.swift`: `HeldTunnel`, `serve`, `relayOnly`, `stop` and the replies they settle; a call while the helper is down |
| `AppAsk`, `AppApplyHeld`, `AppPassIdle`, `app.due`, `Told` | `Sources/ConduitRuntime/RuntimeHostDNSEntry.swift` `requestDNSEntry`, `runDNSEntry` and `scheduleDNSEntryCheck` |
| `AppTake`, `Take`, `NewSet`, `Releases`, `HoldsForRelease`, `HoldsWithNothingToAsk`, `HoldsBehindHeld` | `Sources/ConduitRuntime/RuntimeHostSplitDNSDetection.swift` `applyPendingSplitDNSDetection`, also called by `networkReadLanded` while a trust hold waits (decision 0061); `RuntimeHostDNSEntry.dnsEntryReleases(before:)` and `dnsEntryHeldSet` |
| `AppOpenDNS`, `AppStartDNS`, `AppStop`, `AppEndDNS`, `app.dns` | `RuntimeHostLifecycle.openForwarder` (`opening`: the forwarder is up, its monitor reads and sets are applied, and `dnsServing` is still `.off`), `startDNSModule` and `tearDownDNS`; `RuntimeHostDNSEntry.serveSystemDNS` and `endSystemDNS` (`DNSServing`: `on` is `.entry`, or `.ending` while the services are put back; `kept` is `.relay` while a service an older version left on 127.0.0.1 still needs the relay, which `Sources/PlatformMac/ReplacedDNSSettings.swift` reports) |
| `app.follow`, `AppFollowOff`, `ghost.askedUnfollowed` | `RuntimeHostSplitDNSDetection.reconcileSplitDNSDetection`: `LiveSplitDNSDetection.follow(_:)` and the take in one turn; `dnsEntryInputs` reading `followedReading` |
| `app.restarting`, `app.port`, `app.askedPort`, `AppRestartBegin`, `AppRestartEnd`, `PassesAfterRestart`, `TracksPasses` | `ProxyOrchestrator.applyConfigChange` and `restartDNS` (listeners closed, `dnsRunState` not `.running` until the rebind, the admission kept); `RuntimeHost.applyConfigChange` asking for a pass after a DNS section edit; `dnsEntryInputs` giving no forwarder port while it rebinds |
| `OwnerExit`, `AppLaunch`, `ForwarderFault`, `ForwarderRecovers` | the environment |
| `LoopFree` | `HelperEventLoop`: one event at a time, none while a request is served |

Decision 0086 starts the forwarder and the observers before the proxy, and asks the helper only after it. So the VPN's servers can already be in use at the first request, which then names the tunnel at once. `AppOpenDNS` and `opening` stand for that, every check starts there, and `AppStop` can leave it, for a Stop and for a proxy that cannot bind. A pass asked for while `opening` finds nothing to ask (`AppPassIdle`), as `requestDNSEntry` returns while `dnsServing` is `.off`. `ProxyOrchestrator.applyConfigChange` can now leave the PAC file to the proxy's start; the DNS section's restart in it is unchanged.

Decision 0085 changed `RuntimeHostDNSEntry` and no modelled step. `setDNSServing` also switches the lookup of the proxies' names on or off. `watchDNSEntryGap` runs a timer that reads the entry's state and emits `dns.entry_missing`, and `systemDNSError` adds a sentence. None of them asks the helper, changes `dnsServing` or the entry's state, or reorders a pass, so the model still holds. The lookup sends its own queries, which pass through neither the entry nor the relay, and the model describes only those two.

## Semantic choices

1. Each helper event is one step: the helper serves one event at a time, and each store call is atomic. The model's helper never interleaves with itself.
2. configd removes a dead session's temporary key as the session's port dies, in the same step as the helper going down. A gap between the two is left out; launchd's restart throttle is longer than it.
3. A removal of Conduit's key succeeds unless the store refuses it (`MaxRemovalRefusals`); the publisher then closes its session and tries again.
4. The VPN's servers answer while the VPN publishes them (`VPNUsable`): its service is up and its key holds a list that is not loopback. A disconnect, a flap or a loopback-only list is as bad without Conduit, so `KeyAnswered` does not ask for an answer then.
5. Without a full tunnel the network's own servers are one value, `NET`, and only a key that should be gone uses them. That they answer is assumed. `BoundHeld` and `EventuallyWithdrawn` say how long a Conduit that does not answer can stay first.
6. Per-query failover is abstracted to `Answers`: a lookup the relay sends to a Conduit that refuses or is silent is answered by the VPN's servers. Its timing (1 s, a 500 ms probe) and caps (1,024 pending queries, three servers) belong to the relay tests.
7. A healthy monitor reads on a store notification, and on the host's request after a wake, a material path change or a settled one (decision 0061); two changes between reads are one reading. `AppRead` takes a reading whenever the store differs from the last one taken. Conduit's own key notifies it only in `ov-reads-own-key`.
8. A request is one step in the helper: it starts the relay, takes the servers, asks the forwarder once and publishes. A lost reply leaves the app unsure which tunnel the helper holds (`UNSURE`) until the next reply.
9. The app has at most one request out, and says again what it wants on every pass. Asking for what the helper already does changes nothing. Only where a restart can happen (`MaxDNSEdits > 0`) does the model track which passes are asked for; elsewhere any pass may run at any time.
10. Time passes in ticks. While a command holds the loop, `Elapse` stands for each tick that does not run.
11. A DNS section edit's restart is a window in which the forwarder refuses and the app has no port to ask with. The rebind may land on another port. Until the next request the relay sends lookups to the old one, where nothing answers (`Conduit`).
12. A Stop's request waits for one still out. `AppEndDNS` chooses freely between stopping the relay and keeping it, so both are checked from every state.

## What it leaves out

A DNS Stop during a DNS section edit's restart, and a forwarder fault or a recovery during one; following turned back on, which takes the reading again as any new set does. **Manage system DNS** turned off while the forwarder runs, which is a Stop's request without the Stop. A Start that follows a Stop the helper missed before the retry. Two VPN services and split tunnels, which the publisher treats as an ordinary primary service; the primary-service lag behind a reading; fields other than `ServerAddresses`; reboots; a hung helper; a relay that cannot bind; the resolver order and the app's `not_first` check (`Sources/PlatformMac/ResolverOrder.swift`); putting back the settings an older version changed (`ReplacedDNSSettings`), beyond whether the relay must stay; the legacy record's check (`VPNDNSOverrideLegacyCheck`), which only reports at start; DoH and the forwarder's own routing.

## A real bug or a modeling error?

When a check fails, read the path with `/statechart`, then:

1. Map each step to the code through the coverage record. If a step does something the code cannot do, the model is wrong: fix the action and say why in the commit.
2. If every step is possible, replay it in a publisher test, a relay test or a pm-sim scenario. A replay that shows the harm is a bug: report it with the path in the code's words, and record it as a `bug-` entry with its fix in `OVERRIDE.fixes`. Do not weaken the property or the model to make it pass, and do not fix product code as part of a model change.
3. A path that is possible but harmless means the property is too strong for what the owner decided; ask the owner before changing it.

## When the code changes on purpose

Change the action that stands for the code, keep the property, and run `check.py --spec override --mutants`. Every mutant must still be caught; a mutant whose text no longer matches the spec makes `check.py` stop with the text it looked for. Each mutant's `swift` text in `check.py` names the change it mirrors, by function. Add a mutant for each bug you fix. Then update the coverage record and move the sync commit.
