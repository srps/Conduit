---
name: vpn-dns-override-model
description: Model-check Conduit's 0049 VPN resolver override (the helper's own temporary DNS key and VPNDNSOverridePublisher, the fail-safe DNSFailoverRelay, HelperDaemon's kevent loop, VPNResolverOverridePolicy and its controller, PushedResolverReading, RuntimeHostVPNDNSOverride and RuntimeHostSplitDNSDetection's ordering) with the TLA+ spec formal/vpn-detection/VPNDNSOverride.tla. Use when a change touches any file in its coverage record, or for a bug where lookups hang or fail with Conduit's key first, the key outlives Conduit or the VPN, does not come back after a flap or a configd restart, the VPN's own DNS key is written, or a lookup loops back to Conduit.
---

# VPN DNS override model

Decision 0049, as revised in #330, makes the helper's relay resolver #1 on a full-tunnel VPN through one temporary dynamic-store key of the helper's own, and never writes the VPN client's keys. The relay forwards to Conduit's forwarder and fails each lookup over to the VPN's servers, read live from the VPN's untouched key. `formal/vpn-detection/VPNDNSOverride.tla` models one VPN service: its DNS key and IPv4 key and the VPN gate; configd's restarts; Conduit's key; the helper (up or down, its arm, its probe streaks and the ticks since its last confirmed answer, a failing probe socket, a cleanup the store refused and a relay stop deferred for it, the halves with a real-query failure awaiting the recheck, a command that holds its loop while time passes, its view of the store) and its owner watch; the expiry watchdog, which acts between the loop's steps and may be refused; the relay's mode; Conduit's forwarder, which may answer the probe name and lose real queries over both halves or over TCP only; and the app's reading, live split-DNS set, arm and helper calls, whether it follows the VPN's resolvers, and a DNS section edit's restart of the forwarder. TLC checks every interleaving of those steps under small bounds. It is a separate spec from `VPNDetection.tla` (skill `vpn-detection-model`), which models the gate's own chain and the entry files.

## Does my change touch it?

It does if it changes the behaviour of any function in the coverage record below, or adds a path that publishes or removes Conduit's key, writes any VPN key, changes where the relay forwards, feeds the override policy, or orders a disarm against a split-DNS set update.

```sh
python3 formal/vpn-detection/check.py --full-for bbaf9775
```

prints `override` when covered code's file, the spec or this skill changed since the sync commit; `--changed REF` lists the files. `formal/vpn-detection/coverage.json` is the one list of covered code: whole files, or the functions the spec describes in a shared file.

`scripts/check-model-drift.py` runs on every pull request and fails when covered code changed and neither the spec nor the coverage record below did (decision 0067). When no modelled step changed, add to the record what changed and why the model still holds.

## Run it

```sh
python3 formal/vpn-detection/check.py --spec override --mutants
```

That runs the six checks and every mutant at the default bounds (times in **Bounds**). `--full=override` runs the larger bounds; `--only <check or mutant>` runs one. It runs tlx 0.2.1 in TLC-compatible mode where a pinned build exists (macOS arm64, glibc Linux) and TLC 1.7.4 elsewhere, and says which; `--engine both` runs both and fails on any difference in verdict, violated property, or states and depth of a completed search (decision 0057; the detection skill's **Run it** has the details). The first run fetches the pinned tlx archive, or `tla2tools.jar` for TLC (Java 11 or later), into `formal/.tools/` and checks its SHA-256. Each run writes `formal/vpn-detection/.out/<name>/tlx.out` or `tlc.out`, and a tlx violation also `trace.json`. tlx names the temporal property it finds violated, so a liveness mutant must violate exactly the one it expects.

Pull requests and pushes to `main` that change either override module or the shared `check.py`, `ci.py` or `progress.py` run this spec at default bounds with mutants on tlx alone. Changing either checker's version, target or digest also runs the TLC reference and platform jobs, as does unreadable history ([decision 0070](../../../docs/decisions/0070-tlx-on-pull-requests-and-main.md)). Preview the plan with `python3 formal/vpn-detection/check.py --ci-plan pull_request origin/main`.

Run `--full=override --mutants` locally when `--full-for origin/main` names this spec. Nightly runs compare both engines at full bounds for the specs selected against the last green nightly. Manual and tag builds compare both full tiers. See the [verification log](../../../formal/CHANGELOG.md) for the release checks and their bounds.

The override checks run together on tlx. The independent TLC jobs split them across `rest`, `liveness` and `helper-faults`, with `relay-safety` added at full bounds. Run `check.py --matrix override --full` to see the direct shards. The macOS arm64 and Linux arm64 platform jobs also compare the override spec at default bounds. The [comparison](../../../formal/vpn-detection/ci.py) requires reports for the same commit and workflow attempt. Rerun the whole workflow if a producer needs a retry.

Full runs also try [the progress proof](../../../formal/vpn-detection/VPNDNSOverrideProgress.tla) beside the ordinary temporal checks. Reproduce it with `python3 formal/vpn-detection/progress.py override`. Each selected action must remain individually weakly fair. If the proof fails, run `check.py --engine both --full --only <check>` for the direct temporal verdict before diagnosing the product. See [decision 0071](../../../docs/decisions/0071-parallel-vpn-model-checks.md).

Read every result with the `/statechart` skill: give it the spec and the config from `.out/<name>/`, and it shows a violation as its shortest path in plain words. Replay a path against the Swift, one step per action, in a publisher test over the fake session store and probe, a relay test, or a pm-sim scenario over `FakeMachine`.

## What it checks

Each property's comment in the spec says what it guarantees.

- `KeyAnswered`. Whenever Conduit's key is in the store, the helper and its relay run and the VPN publishes usable servers, every lookup is answered by Conduit or by the VPN's servers. The one exception is `Unnoticed`: a forwarder that answers the probe name and loses real queries over a half, before a tick or an arm has seen the loss there. Harm: every system-resolved name hangs (experiment 2 in the decision).
- `BoundHeld`. A published key never goes more than `UnverifiedTicks` (30 s) without a confirmed answer, whether or not a tick runs. Harm: a command that holds the helper's loop keeps a key in front of a Conduit nobody has confirmed.
- `VPNKeyUntouched`. Nothing Conduit does writes the VPN's DNS key. Harm: Conduit fights the client over its own state, as the rewrite did.
- `NoLoopbackTarget`. The relay never fails a lookup over to a loopback server taken from the VPN's key. Harm: the lookup loops or reaches a server that is not the VPN's.
- `ArmsOnlyWhileFollowing`. Once `dns.followVPNResolvers` is off, the app sends no arm, whether an arm was out when it went off or a reading still names the tunnel. Two guards keep it, the followed reading (`Want`'s `a.follow`) and the servers in use, so no single-switch mutant breaks it. Harm: resolver #1 in front of a VPN whose servers Conduit no longer serves.
- `RestartLeavesPass`. A DNS section edit's restart that ends with the override disarmed, when a pass would arm it, leaves that pass asked for (`app.due`) until a pass runs after it (`app.ended`). A pass during the rebind disarms (`relay_not_serving`), because the forwarder is not running. Harm: the VPN's resolver stays first until the next health reading, up to 30 s, and public names fail on a VPN whose servers answer only internal ones (#403).
- `ArmsOnlyWhileDNSOn`. After a DNS Stop, until the next DNS Start, the app sends no new arm, also when the Stop kept the relay serving (8a29485). An arm in flight when the Stop begins is not new. Harm: resolver #1 comes back behind a Stop the user made.
- `KeyWithdrawn`. Once the helper has handled every pending event (the owner's exit, the VPN's store notifications, a cleanup the store refused), Conduit's key exists only while its owner is alive and the VPN publishes usable servers. Harm: resolver #1 outlives Conduit or the VPN.
- `InternalNamesServed`. While the relay sends the key's lookups to a serving Conduit, and the helper has handled the VPN's last change, Conduit's live set is the VPN's current servers. Harm: internal names fail.
- `NoSelfReference`. The reading, the live set and a held set never hold `127.0.0.1`. Harm: the forwarder queries itself.
- `EventuallyWithdrawn` (liveness, under weak fairness of the helper's steps; the app and the client are not assumed fair). A key that a live, serving Conduit does not stand behind is withdrawn, unless Conduit serves again. Harm: the key lasts on failover alone.
- `KeyReturns` (liveness). While Conduit could serve (owner alive, armed servers matching the VPN's key, relay up, probe passing), a key that is gone, after a flap or a configd restart, is published again. Harm: the override silently stops.

## Mutants

Each must be caught. The `swift` text in `check.py` names the change in the code that it mirrors.

- `ov-no-per-query-failover` (`KeyAnswered`). The relay fails over only when a tick switches its mode.
- `ov-key-points-at-conduit` (`KeyAnswered`). The key names Conduit's forwarder instead of the relay.
- `ov-failover-to-loopback` (`NoLoopbackTarget`). The relay keeps a loopback server from the VPN's key.
- `ov-key-kept-after-owner-exit` (`KeyWithdrawn`). `NOTE_EXIT` stops the watch but leaves the key.
- `ov-no-note-exit` (`KeyWithdrawn`). No owner watch.
- `ov-no-republish-after-configd-restart` (`KeyReturns`). The helper does not watch its own key.
- `ov-writes-vpn-key` (`VPNKeyUntouched`). Publishing also writes `127.0.0.1` into the VPN's key.
- `ov-reads-own-key` (`NoSelfReference`). The parser reads Conduit's key as a pushed resolver.
- `ov-kept-stop-rearms` (`ArmsOnlyWhileDNSOn`). `dnsStopping` reads only the health timer, which a kept Stop rearms, so the next pass arms again.
- `ov-arm-before-live-set` (`InternalNamesServed`). The policy arms before the live set has the VPN's servers.
- `ov-set-dropped-before-disarm` (`InternalNamesServed`). A new set is applied while the key may be armed.
- `ov-unconfirmed-arm-kept` (`InternalNamesServed`). An arm whose reply was lost is not treated as armed.
- `ov-tick-ignores-refused`, `ov-tick-ignores-silent` (`EventuallyWithdrawn`). The probe streaks never withdraw, and the 30 s bound is removed too, in the tick and in `hold`, since it alone still withdraws.
- `ov-stop-ignores-pending-cleanup` (`KeyAnswered`). `stop-dns-relay` stops the relay while a refused removal leaves the key naming it.
- `ov-pending-cleanup-forgotten` (`KeyWithdrawn`). A refused removal is reported done, so a key the closed session still holds is never removed.
- `ov-failed-probe-keeps-key` (`EventuallyWithdrawn`). A failing probe socket keeps the key with nothing bounding the time since the last confirmed answer.
- `ov-real-query-failure-per-interval` (`EventuallyWithdrawn`). The real-query check is judged one interval at a time, so once the relay is on the VPN's servers an answered probe sends the lookups back to a probe-only forwarder, and the key is never withdrawn.
- `ov-relay-stopped-after-publish` (`KeyAnswered`). A relay stop deferred for a pending cleanup runs after the event that completed the cleanup, unheld and not cancelled by a Start, so a key an arm published meanwhile names a stopped relay.
- `ov-no-expiry-watchdog` (`BoundHeld`). No watchdog: a command that holds the loop keeps the key past the bound.
- `ov-no-age-gate` (`BoundHeld`). `hold` does not check the age of the last confirmed answer, so the sync after a held loop republishes the key the watchdog removed.
- `ov-recheck-over-udp` (`EventuallyWithdrawn`). One real-query failure for both halves, rechecked over UDP, so a forwarder that drops only TCP lookups gets them back on the next answered probe and keeps the key.
- `ov-watchdog-gives-up-after-refusal` (`BoundHeld`). The watchdog clears the deadline before a removal the store refuses, so nothing tries it again while the loop is held.
- `ov-restart-leaves-no-pass` (`RestartLeavesPass`). The host asks for no pass once a DNS section edit's restart has rebound, so a pass during the rebind leaves the override disarmed until the next health reading (#403). Its shortest path: a reading's take asks for a pass, a DNS edit's restart begins, that pass runs during the rebind and finds nothing to do (`AppPassIdle`), the rebind lands, and nothing asks for another. `RuntimeHostVPNDNSOverrideTests.testAPassDuringADNSEditsRebindDisarmsAndTheRestartsEndArmsAgain` replays the variant with a disarm.

Retired with the rewrite, because the combined design has no write to the client's key, no restore and no record file: `ov-release-no-compare`, `ov-apply-gone-no-compare`, `ov-removes-key-without-ipv4`, `ov-apply-no-service-check`, `ov-failed-restore-forgotten`, `ov-record-kept-at-start` (no record survives the helper); `ov-parser-no-substitution` (no substitution); `ov-same-servers-capped`, `ov-refusals-capped`, `ov-refusal-retries-at-once`, `ov-suspension-never-expires`, `ov-refusals-count-as-applies`, `ov-same-rewrite-kept`, `ov-confirmed-apply-uncounted`, `ov-hold-reads-live-set` (the caps, spacing, suspensions, rewrite detection and override hold are retired); `ov-held-set-applied-unchecked` and `ov-apply-before-status` (the app's pass is one step here, and a disarm is idempotent); `ov-exits-after-connection` (a relaunched app's arm replaces the owner, so the order no longer matters). Retired with them: the properties `NoClobber`, `NoServerlessDefault`, `ReleaseBeforeUnset`, `NoLoopbackWithoutService`, `ClientKeyKept` (now `VPNKeyUntouched`, which is stronger), `LandedNoted`, `OneRefusalPerTrigger`, `NeverSuspended`, `NeverLost` and `SuspensionEnds`, and the checks `override-flaps`, `override-same-rewrite`, `override-same-endless`, `override-suspension-expires`, `override-store-faults` and `override-store-faults-liveness`. A relay-stop mutant (`stop-dns-relay` leaving the key) is not kept: the app always disarms before it stops the relay, so no path reaches the helper's own withdrawal on stop.

## Residual risk

`KeyAnswered` assumes the helper is up, not hung, and its relay thread alive. A hung helper with its key published hangs every lookup until it is killed; the model has no hung helper. A dead relay thread (`relay = "dead"`) is exempt until the helper restarts it; a restart that cannot bind is left out. The probe is one outcome per tick from the forwarder's state; a probe that fails over one half only and a forwarder that alternates refusing and going silent are not modelled (the 30 s bound that covers the alternation is checked by `VPNDNSOverridePublisherTests`). The real-query check is modelled per half, as a forwarder that loses real queries over both halves (`probeOnly`) or over TCP only (`tcpLost`) while the relay sends them to it: every such interval has lookups on each half, and the recheck over a half answers exactly when the forwarder does there. The lookups of that first interval wait out their lifetime on Conduit before the relay asks the VPN's servers; `Answers` does not track that delay, so the window is exempt (`Unnoticed`), and `DNSFailoverRelayTests` and `dns-own-key-conduit-probe-only` check that the first lookup is answered. The watchdog removes the key only between the loop's steps and ends the publication with it; a refused removal stays due for its next wake. A key another session adds at the path after the watchdog's removal is not modelled; `VPNDNSOverridePublisherTests` checks that the loop leaves it alone. An unreadable read of the VPN's key (the publisher keeps its last servers and withdraws) is not modelled; `VPNDNSOverridePublisherTests` and `dns-own-key-cleanup-pending` check it. A refused removal is a bounded store fault (`MaxRemovalRefusals`). The resolver order itself is assumed: Conduit's key is resolver #1 while it exists (experiment 1 and configd's source), and a macOS change to it is reported by Conduit's check, not modelled. Lookups scoped to the tunnel's interface are outside the model.

## Bounds

Every check starts from `OVERRIDE_NONE` (one server list, no fault) and adds one class of trouble:

- `override-safety-client` (`OVERRIDE_CLIENT`): three lists, a disconnect, a gate flap, an IPv4 flap, a loopback list, a configd restart, a DNS Stop.
- `override-safety-process` (`OVERRIDE_PROCESS`): two lists, a disconnect, an IPv4 flap, an app exit, a helper crash or SIGTERM, a DNS Stop, a lost arm reply, a refused removal.
- `override-safety-relay` (`OVERRIDE_RELAY`): two lists, a disconnect, a gate flap, a loopback list, a relay death, a forwarder fault, a DNS Stop.
- `override-liveness` (`OVERRIDE_LIVE`): two lists, a disconnect, an IPv4 flap, a configd restart, an app exit, a relay death, a forwarder fault; checks both liveness properties.
- `override-dns-edit` (`OVERRIDE_DNS_EDIT`): two lists, a gate flap, a lost arm reply, a DNS Stop, two DNS section edits and following turned off. `--full` adds a disconnect and a forwarder fault (with an app exit as well, multi-worker TLC reports a depth one more than tlx and single-worker TLC, which the engine comparison rejects). The other checks keep `MaxDNSEdits` and `MaxFollowOffs` at 0, so their state spaces did not change.
- `override-helper-faults` (`OVERRIDE_HELPER_FAULTS`): one list, a disconnect, an app exit, a forwarder fault, a DNS Stop, a refused removal, a failing probe socket, a command that holds the loop; checks the safety and liveness properties together. `--full` adds a relay death and an IPv4 flap: 2.6M distinct states in 332 s.

`--full` adds a list to each safety check and an app exit or a configd restart; the liveness check adds a gate flap and a lost reply. Safety mutants run at `OVERRIDE_MUTANT`; the others at the bound named in `check.py`.

Measured on a 12-core laptop: the default tier (`--spec override --mutants`) took about 3 min wall: client 1.4M distinct states in 6 s, process 0.9M in 4 s, relay 4.6M in 17 s, liveness 1.5M in 47 s, helper faults 1.0M in 36 s, `ov-real-query-failure-per-interval` 4 s and every other mutant 1 s. The full-tier figures below predate the helper-faults check and the pending-cleanup and probe-bound state. The full tier (`--full=override --mutants`) took 16 min wall: client 7.9M in 30 s, process 3.2M in 13 s, relay 25.2M in 146 s, liveness 9.8M in 768 s, every mutant 1 s. With the kept Stop modelled (`dns = "kept"`, `ArmsOnlyWhileDNSOn`), the full tier's state counts are client 9.0M, process 10.0M, relay 67.6M and liveness 21.5M; that run shared a loaded machine, so its times are not comparable.

With `override-dns-edit` and its mutant (#403), on the same laptop under load from other work: the default tier took 10.3 s wall with tlx (9.8 s before), the new check 268K distinct states in under 1 s (TLC 3 s); the full tier took 139 s wall with tlx (130 s before), the new check 23.0M distinct states in 9 s (TLC 99 s). The other checks' state counts did not change.

On a four-core GitHub runner the nightly full-tier reference took TLC 111 s for client, 115 s for process, 821 s for relay, 2513 s for liveness and 4637 s for helper faults, and tlx about 5 min for everything: about 140 min as one job. A release runner ran TLC about 1.5 times slower and timed out at 180 min, so liveness and helper faults now run in shards of their own.

## Coverage record

Reviewed through `bbaf9775` for 0.8.1. Compare every covered declaration before advancing the reference above.

- A kept Stop remains disarmed with the relay serving (`dns = "kept"`). A later Start reconciles that relay. `AppTdRelay` describes the physical outcome. The Stop's permission to save the resulting value belongs to the Swift workflow. `RuntimeModuleIntentTests.testStopSaveClaimsAndReceiptsAgreeWithAdmissionOrderAcrossQuit` checks both owners and both values across Quit and counter exhaustion (#463, decision 0053).
- `AppFollowOff` stops new arms even when the network observer still reads resolvers for trusted-network matching. The override consumes `followedReading`. Only a permitted pass can arm again. `RestartLeavesPass` checks that a DNS edit's rebind requests a fresh pass (#403).
- `AppRestartRelay` also stands for `RuntimeHost.followForwarderWithRelay`, which starts a relay that already runs when a DNS edit moved the forwarder's port (#451, decision 0073), so it no longer waits for the relay to be down. The health timer's generation drops a reading taken before **Manage system DNS** went off and on; the model has no switch, and the reading it drops could only have sent the same start. The port itself stays outside the model.
- A restart whose configured port is taken now rebinds the forwarder on the port it closed (#451), inside the same `dnsLifecycle` effect, so it is still one `AppRestartBegin` and one `AppRestartEnd`. The model has no ports and its restart always ends with a serving forwarder, which this makes true of one more case.
- A DNS Stop that cannot give a shared resolver file back to its split-DNS entry owes it to the split-DNS repair (#450). That follows the relay's stop in `tearDownDNS`, so `AppTdDisarm` and `AppTdRelay` are unchanged.
- `HStart` brings the relay back when the helper's record names a Conduit that still runs (`app.recorded`, decision 0077): `HelperDaemon.resumeDNSRelay` starts it and calls `relayStarted`, because Conduit's health check finds port 53 answering and sends no start. The arm died with the helper, so nothing is published before the next one. The record is written by `start-dns-relay`, removed by `stop-dns-relay`, and survives a helper that dies. The port 53 relay and its fallback stay outside the model: the key never names them, and they share no listener or server list with this relay.
- The loop now watches two owners, the arm's and the port 53 relay's (`followOwners`, `OwnerExitWatch`). Each exit goes to `VPNDNSOverridePublisher.ownerExited`, which ignores a pid that holds no arm, so `HOwnerExit` is unchanged. A store notification also reaches `DNSRelayKeeper`, after `sync`. `DNSFailoverRelay`'s new `answersProbe` is false only for the port 53 fallback.
- Reporting a failed DNS repair (#398) changes the host's diagnostic state. It leaves `SystemDNSManager.clear`, relay ownership and the override's arm conditions unchanged.

In #435, `ProxyOrchestrator.applyConfigChange` rejects duplicate enabled tunnel IDs before it publishes a configuration or restarts DNS. A rejected edit leaves the forwarder and the override unchanged. Accepted DNS edits still take `AppRestartBegin` and `AppRestartEnd` and request the same pass after the rebind.

| Model | Code |
| --- | --- |
| `vkey`, `svc`, `ver`, `ClientRewrite`, `ClientLoopback`, `ClientDelete`, `ClientPublishDNS`, `ClientPublishIPv4`, `ClientIPv4Flap`, `ClientIPv4Back` | the VPN client writing `State:/Network/Service/<id>/DNS` and `/IPv4` (another process) |
| `vgate`, `GateFlap`, `GateBack` | `SplitDNSVPNGate.entriesWanted` (its chain is `VPNDetection.tla`) |
| `okey`, `ConfigdRestart` | Conduit's temporary key in the helper's session store; configd dropping temporary keys on restart |
| `h.armN`, `h.owner`, `h.pub`, `h.seen`, `Ready`, `AgeGate`, `HSync`, `NoticesOwnKey`, `WritesVPNKey` | `Sources/HelperSupport/VPNDNSOverridePublisher.swift`: `hold` (Ready; `confirmedWithinBound` is `AgeGate`, `relayStopPending` the stop hold), `sync` (publish, withdraw, republish when `ownKeyState` reads absent), `withdraw` (a refused removal closes the session); the store in `Sources/ConduitHelper/VPNDNSOverrideAdapters.swift`, whose notifications reach `HelperEventLoop`'s `storeChanged` |
| `HAccept` | `Sources/ConduitHelper/HelperDaemon.swift` `processRequest`: the publisher's `arm`, `disarm`, `relayStarted` from `startDNSRelay`, and `.stopDNSRelay` (`disarm(.relayStopped)`, then stop) |
| `HTick`, `h.probeOK`, `h.refused`, `h.silent`, `h.unverified`, `UnverifiedTicks`, `ProbeBounded` | `VPNDNSOverridePublisher.tick`: `relay.probe()`, `refusedTicksToWithdraw`, `silentTicksToWithdraw`, `unverifiedSecondsToWithdraw` over `tickSeconds`, `lastConfirmed`, `relay.setMode` |
| `h.failing`, `Lost`, `LosesOn`, `RecheckOver`, `SticksRealQueryFailure`, `RechecksPerTransport`, `Partial`, `Unnoticed` | `VPNDNSOverridePublisher.tick` and `arm` (`failing`, `consumeProgress`, `screened`, `toConduit`); `DNSFailoverRoute.conduitProgress(_:)` (`lastUnanswered`, per `DNSFailoverTransport`), `DNSFailoverUDPRelay` and `DNSFailoverTCPRelay.answerFirstFromConduit` counting, `DNSFailoverRelay.recheck(_:)` over `ask` or `askTCP` |
| `h.busy`, `h.wdOff`, `HBusy`, `HBusyEnd`, `Elapse`, `Watchdog`, `RetriesExpiry`, `BoundHeld` | a request `HelperDaemon.processRequest` serves on the loop; `Sources/HelperSupport/VPNDNSOverrideExpiry.swift` (`step`, which every publisher entry point runs under, sets the deadline; `expire` keeps a refused removal due); `VPNDNSOverridePublisher.step` retiring the publication the watchdog removed; `VPNDNSOverrideWatchdog` in `VPNDNSOverrideAdapters.swift`; `VPNDNSOverridePublisher.checkExpiry` after every loop event |
| `h.sockFails`, `ProbeSocketFails`, `ProbeSocketRecovers` | `DNSFailoverRelay.probeUDP` / `probeTCP` returning `.failed`, read by `tick` as no confirmation |
| `h.pending`, `Refusals`, `Removed`, `PendingMode`, `HCleanup`, `TracksPendingCleanup`, `KeepsRelayWhilePending` | `VPNDNSOverridePublisher.withdraw` (`cleanupPending`, the relay put on the VPN's servers), `sync` and `tick` retrying it, `toConduit` |
| `h.stopPending`, `StopsBeforePublish`, `HDeferredStop` | `VPNDNSOverridePublisher.stopRelay` (`relayStopPending`), `withdraw` stopping the relay as the cleanup completes, `relayStarted` cancelling it; called from `HelperDaemon.stopDNSRelay`. `HDeferredStop` is reachable only in `ov-relay-stopped-after-publish` |
| `HOwnerExit`, `ExitPending`, `HelperFree`, `WatchOwner`, `WithdrawsOnExit` | `HelperDaemon.followOwners` and `ownerExited`, over `Sources/HelperSupport/OwnerExitWatch.swift`, calling `VPNDNSOverridePublisher.ownerExited`; `Sources/ConduitHelper/HelperEventLoop.swift` `ordered` |
| `HelperDown`, `HStart` | the helper killed or stopped (configd's `cleanupSession` removing its key); launchd starting it, and `HelperDaemon.resumeDNSRelay` over the record (`app.recorded`) |
| `relay`, `RelayDies`, `HRelayRestart`, `FailoverTarget`, `FiltersLoopback`, `Answers`, `PerQueryFailover`, `KeyTargetsRelay` | `Sources/ProxyKernel/Network/DNSFailoverRelay.swift`: `DNSFailoverRoute` (mode, `setServers` through `DNSFailoverServers.usable`), `DNSFailoverUDPRelay` (`receiveFromConduit`, `expire`), `DNSFailoverTCPRelay.serve`, `DNSFailoverRelay.restartDeadHalves` with `HelperDaemon.restartDeadFailoverHalves` and the publisher's `relayRestarted`; the key's `ServerPort` from `ownKey(port: relay.listeningPort)`. The unused relay status getters and unassigned `onConfigChange` callback have gone. Neither drove a relay restart or requested an override pass. |
| `ReadingOf`, `IgnoresOwnKey`, `AppRead`, `Snap` | `Sources/PlatformMac/PushedResolver.swift` `PushedResolverReading.parse` (Conduit's key skipped by `HelperConstants.vpnDNSOverrideServiceID`); `Sources/PlatformMac/PushedResolverMonitor.swift` (a notified read, a retry, and `requestReconcile`) |
| `Want`, `ServersInUse`, `MayArm`, `ReleasesUnconfirmed`, `AppPass`, `AppPoll` | `Sources/PlatformMac/VPNResolverOverridePolicy.swift` `decide`, `wanted`; `Sources/PlatformMac/VPNResolverOverrideController.swift` `mayArm`, `decide` (`unconfirmed ?? armed`), `pass`, `arm`, `disarm`, `status`, `confirm` |
| `AppTake`, `NewSet`, `HoldBeforeDisarm` | `Sources/ConduitRuntime/RuntimeHostSplitDNSDetection.swift` `applyPendingSplitDNSDetection`, also called by `networkReadLanded` while a trust hold waits (decision 0061), where a take with no new set is a stutter and its override request an `AppPass`; `Sources/ConduitRuntime/RuntimeHostVPNDNSOverride.swift` |
| `AppRestartRelay`, `AppStartDNS`, `AppStop`, `AppTdDisarm`, `AppTdRelay`, `AppCallFails` | `RuntimeHost.handleDNSHealthResult` and `followForwarderWithRelay`, `startDNSModule` (over a forwarder a kept Stop left serving it only reconciles: `AppStartDNS` from `kept`), `RuntimeHostLifecycle.tearDownDNS` (`vpnDNSOverride.disarm(.stop)`, then `SystemDNSManager.clear(keepingRelayWhileInUse:)`: `AppTdRelay` stops the relay or keeps it, `dns = "kept"`, with the health timer rearmed); a call while the helper is down |
| `app.follow`, `AppFollowOff`, `NewSet`'s and `Want`'s `follow`, `ghost.armUnfollowed` | `RuntimeHostSplitDNSDetection.reconcileSplitDNSDetection`: `LiveSplitDNSDetection.follow(_:)` and the take in one turn; `vpnDNSOverrideInputs` reading `followedReading` |
| `app.restarting`, `app.ended`, `app.due`, `AppRestartBegin`, `AppRestartEnd`, `AppPassIdle`, `PassesAfterRestart`, `TracksPasses` | `ProxyOrchestrator.applyConfigChange` and `restartDNS` (listeners closed, `dnsRunState` not `.running` until the rebind, the admission kept); `RuntimeHost.applyConfigChange` asking for a pass after a DNS section edit; `vpnDNSOverrideRelayServing` reading `dnsRunState == .running`; `runVPNDNSOverride` running again for a request made while it runs (`vpnDNSOverrideWanted`) |
| `ghost.armStopped`, `ArmsOnlyWhileDNSOn`, `Want`'s `dns = "on"` | `RuntimeHostVPNDNSOverride.vpnDNSOverrideInputs`: `dnsStopping: dnsHealthTimer == nil \|\| workflow.dnsIntent.fenced`. Removing the unused Foundation import from `RuntimeHostVPNDNSOverride.swift` leaves the stopping predicate and all inputs to `Want` unchanged. |
| `OwnerExit`, `AppLaunch`, `ForwarderFault`, `ForwarderRecovers` | the environment |
| `LoopFree` | `HelperEventLoop`: one event at a time, none while a request is served |

The property list adapter still reads an empty array as `.strings([])` because its string array cast runs before the integer path. No value that reaches the publisher changes. Dropping the unused Foundation import in `VPNResolverOverridePolicy.swift` leaves `Want` and `MayArm` unchanged.

## Semantic choices

1. Each helper event is one step: the helper serves one event at a time, and each store call is atomic. The model's helper never interleaves with itself.
2. configd removes a dead session's temporary key as the session's port dies, in the same step as the helper going down. A gap between the two is left out; launchd's restart throttle is longer than it.
3. A removal of Conduit's key always succeeds: the publisher closes its session when the store refuses one.
4. The VPN's servers answer while the VPN publishes them (`VPNUsable`): its service is up and its key holds a list that is not loopback. A disconnect, a flap or a loopback-only list is the baseline's problem as much as the override's, so `KeyAnswered` does not ask for an answer then.
5. Per-query failover is abstracted to `Answers`: a lookup the relay sends to a Conduit that refuses or is silent is answered by the VPN's servers. Its timing (1 s, a 500 ms probe) and caps (1,024 pending queries, three servers) belong to the relay tests.
6. A healthy monitor reads on a store notification, and on the host's request after a wake, a material path change or a settled one (`requestReconcile`, #387, decision 0061); two changes between reads are one reading. `AppRead` takes a reading whenever the store differs from the last one taken, which covers both, and a read that finds the store unchanged delivers nothing (`lastDelivered`). Conduit's own key notifies it only in `ov-reads-own-key`.
7. Arming is intent: the helper accepts every arm, and publishing is its own decision. A lost arm reply leaves the app's arm unconfirmed (`unArm`) until a status.
8. The app's pass is one step, and a set that arrives while the key may be armed is held until the disarm returns. Only where a restart can happen (`TracksPasses`, `MaxDNSEdits > 0`) does the model track which passes are asked for (`app.due`: by every take and by the restart's end) and run a pass that finds nothing to do (`AppPassIdle`); elsewhere any pass may run at any time, as before.
9. The app's `relayServing` sees that its Start succeeded and the relay runs (`RelayUp /\ rwant` in `Want`), not the relay's mode: an app may arm while the relay is on the VPN's servers, as during a cleanup that a Start found pending.
10. Time passes in ticks. While a command holds the loop, `Elapse` stands for each tick that does not run.
11. A DNS section edit's restart is a window in which the forwarder refuses (`fwd = "refuses"`) and the app's `relayServing` is false, so `Want` is false. Following turned off is its own step, because the code applies it in the reconcile that a snapshot delivery or the reload runs, before, during or after the rebind.

## What it leaves out

A DNS Stop during a DNS section edit's restart, and a forwarder fault or a recovery during one; following turned back on, which takes the reading again as any new set does. Two VPN services and split tunnels; the primary-service lag behind a reading; fields other than `ServerAddresses`; the relay's port; reboots; a hung helper; a relay that cannot re-bind; the resolver order and the app's `not_first` check (`Sources/PlatformMac/ResolverOrder.swift`); the legacy record's check (`VPNDNSOverrideLegacyCheck`), which only reports at start a record a helper from the rewrite left, and writes nothing; DoH and the forwarder's own routing.

One difference from `HAccept`: the model's arm takes `probeOK` from the forwarder's state at once, while the code probes through the relay, so an arm made before `start-dns-relay` publishes only after the next answered tick. It delays a publish and cannot publish a key the model would not.

## A real bug or a modeling error?

When a check fails, read the path with `/statechart`, then:

1. Map each step to the code through the coverage record. If a step does something the code cannot do, the model is wrong: fix the action and say why in the commit.
2. If every step is possible, replay it in a publisher test, a relay test or a pm-sim scenario. A replay that shows the harm is a bug: report it with the path in the code's words, and record it as a `bug-` entry with its fix in `OVERRIDE.fixes`. Do not weaken the property or the model to make it pass, and do not fix product code as part of a model change.
3. A path that is possible but harmless means the property is too strong for what the owner decided; ask the owner before changing it.

## When the code changes on purpose

Change the action that stands for the code, keep the property, and run `check.py --spec override --mutants`. Every mutant must still be caught; a mutant whose text no longer matches the spec makes `check.py` stop with the text it looked for. Each mutant's `swift` text in `check.py` names the change it mirrors, by function. Add a mutant for each bug you fix. Then update the coverage record and move the sync commit.
