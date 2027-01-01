# Conduit roadmap

Conduit should keep traffic flowing through VPN changes and upstream
failures. If the app stops, it should leave the Mac with working network
settings or explain which settings still need repair.

Reviewed 28 December 2026. This is the execution queue. [GitHub issues](https://github.com/srps/Conduit/issues)
hold individual cases. A [P1 label](https://github.com/srps/Conduit/issues?q=is%3Aissue%20is%3Aopen%20label%3A%22priority%3A%20P1%22) marks high impact. The order below
also accounts for dependencies, the risk of changing a live Mac and how we
can verify a fix. See [planning](docs/planning.md) for acceptance criteria,
[decisions](docs/decisions/README.md) for owner choices and
[the changelog](CHANGELOG.md) for shipped work.

The [product pillars](CONTRIBUTING.md#product-pillars) guide priorities.
The tags below cover reliability (Rel), security (Sec), efficiency (Eff),
observability (Obs), user experience (UI), daemon ownership (Dmn),
simulation (Sim) and open-source readiness (OSS).

## Current release

[0.8.1](CHANGELOG.md#081) is the published baseline. If you already use the
helper, [refresh it after upgrading](docs/release-installation.md#privileged-helper)
to get the resolver cleanup fix. Both helper builds report protocol version 5.

[Unreleased](CHANGELOG.md#unreleased) tracks fixes merged since 0.8.1,
including resolver recovery, `pmctl` destination checks and the stricter
trusted-network validation script.

Check the [Homebrew cask](https://github.com/srps/homebrew-tap/blob/main/Casks/conduit.rb)
against each published disk image, including its version and checksum.

## Now

### Stage 5 · Keep the shared runtime reliable [Rel, Sec, Sim]

The app and daemon share a `RuntimeHost`. The app still runs it in process.
Start with network changes. A delayed result must belong to the network
and configuration that requested it. Reproduce each race with isolated
fixtures and cover new runtime behaviour in `pm-sim`. Keep installed-Mac
checks in [Owner and release checks](#owner-and-release-checks).

### Next fixes in the shared runtime [Rel, UI, Obs]

1. **Network changes.** After a VPN or path change, prevent old probes
   from restoring direct routes ([#196](https://github.com/srps/Conduit/issues/196)).
   Hold each old operation across the change and complete it last.
2. **Settings.** Stop dismissed setup flows from saving new drafts or
   testing settings that never took effect ([#472](https://github.com/srps/Conduit/issues/472)).
   Verify the configuration the running proxy actually uses.
3. **Restoration.** Leave a valid host and port together during location
   cleanup ([#448](https://github.com/srps/Conduit/issues/448)). Give split-DNS entries and intercepts distinct owners on
   reload and Stop ([#450](https://github.com/srps/Conduit/issues/450)). Publish the bound DNS port and check the relay
   target across restarts ([#451](https://github.com/srps/Conduit/issues/451)). Keep the [managed DNS recovery rule](docs/decisions/0053-keep-dns-serving-while-a-service-uses-it.md)
   when a service still relies on Conduit.
4. **Independent lifetimes.** Keep transparent traffic flowing across native
   tunnel Stop ([#250](https://github.com/srps/Conduit/issues/250)). In `pm-proxy`, preserve another session’s control path
   and complete shutdown with a blocked status reader ([#483](https://github.com/srps/Conduit/issues/483)). Exercise both
   replacement and failure paths before reusing this code in the daemon.

### Design alongside the fixes [Rel, Sim]

- **Platform state ([#194](https://github.com/srps/Conduit/issues/194)).** Start with one resolver write succeeding while
  another fails. Model the desired, saved and applied values and the repair
  still owed for each. Extend the approach to relay shutdown, environment
  and login items after proving retries and inverse edits on that first case.
- **Upstream choice ([#310](https://github.com/srps/Conduit/issues/310)).** Specify and model which upstream each retry
  actually dials, who owns a half-open probe and how a late result settles
  after an endpoint edit. Retain the shipped probe-release and stalled-407
  fixes as regression cases. Settle failover policy before changing the
  related timeouts ([#280](https://github.com/srps/Conduit/issues/280)). During a health check, drop periodic ticks,
  combine explicit requests into one follow-up and discard work from a
  previous run after restart ([#181](https://github.com/srps/Conduit/issues/181)).
- **DNS after a failure.** Distinguish a failed launch repair ([#281](https://github.com/srps/Conduit/issues/281)),
  a dead runtime with a live helper ([#274](https://github.com/srps/Conduit/issues/274)) and a hung helper ([#335](https://github.com/srps/Conduit/issues/335)).
  [0082](docs/decisions/0082-one-temporary-dns-entry.md) settles the dead runtime: Conduit's DNS entry goes with it, and no DNS
  setting is changed. Check it on an installed build, then extend the DNS entry model for the hung helper.

### Engineering follow-ups [Eff, Obs, Sim]

- **Command-line options.** `pmctl` validates explicit destinations before
  contacting the daemon. Finish [#482](https://github.com/srps/Conduit/issues/482)
  in the daemon, headless tools and diagnostics. Reject missing values and
  invalid ports before choosing defaults. Preserve port zero where supported.
- **Test reliability.** Keep host tests off unowned upstreams ([#318](https://github.com/srps/Conduit/issues/318)), replace
  timing and temporary-port assumptions ([#381](https://github.com/srps/Conduit/issues/381), [#391](https://github.com/srps/Conduit/issues/391), [#413](https://github.com/srps/Conduit/issues/413)), and make CI and
  simulator checks fail when required work never ran ([#489](https://github.com/srps/Conduit/issues/489), [#494](https://github.com/srps/Conduit/issues/494)).
  Check model selection against changed Swift code ([#490](https://github.com/srps/Conduit/issues/490)) and verify planned
  jobs can run ([#491](https://github.com/srps/Conduit/issues/491)). Track the [test backlog](https://github.com/srps/Conduit/issues?q=is%3Aissue%20is%3Aopen%20label%3A%22area%3A%20Tests%22)
  by the component being changed.
- **Bound request replay ([#81](https://github.com/srps/Conduit/issues/81)).** Request bodies already have individual
  limits. Measure queued writes and total disk use with several slow origins,
  then isolate spool storage per runtime and move cleanup off the event loop.
  Coordinate path defaults with [#82](https://github.com/srps/Conduit/issues/82). Any new user-facing limit needs an explicit compatibility decision.
- **Improve diagnostics where the decision happens.** Report SOCKS5
  connection failures and bound addresses accurately, and check final
  delivery to slow readers ([#442](https://github.com/srps/Conduit/issues/442)).
  Distinguish a delayed failure summary from a new outage ([#333](https://github.com/srps/Conduit/issues/333)).
  Migrate event families with their producers ([#180](https://github.com/srps/Conduit/issues/180)). Investigate the
  remaining recovery notification ([#255](https://github.com/srps/Conduit/issues/255)) when touching that path.
- **Check state transitions.** Add a seeded configuration-diff model and
  bounded scheduling and applied-state checks ([#183](https://github.com/srps/Conduit/issues/183)). Migrate channel handlers one group at a time under [decision 0056](docs/decisions/0056-loop-confined-channel-handlers.md)
  ([#361](https://github.com/srps/Conduit/issues/361)). The [verification log](formal/CHANGELOG.md) distinguishes the VPN
  models, their bounds and the Swift tests.
- **Keep smaller tasks with their component.** Cover helper Settings ([#20](https://github.com/srps/Conduit/issues/20)),
  move socket path checks off the event loop ([#163](https://github.com/srps/Conduit/issues/163)) and scope authentication
  retry state to its runtime ([#31](https://github.com/srps/Conduit/issues/31)). Recheck the remaining patch follow-ups
  ([#283](https://github.com/srps/Conduit/issues/283)) against current code. Retire the sanitizer suppression only when
  its original control stops reproducing ([#118](https://github.com/srps/Conduit/issues/118)).

## Owner and release checks

Record outcomes in the relevant issue or [decision record](docs/decisions/README.md).
Keep these checks separate from the next patch’s scope.

- **Installed app.** Verify Stop, status and the ten-second Quit deadline
  with a stalled helper ([#47](https://github.com/srps/Conduit/issues/47)), Kerberos recovery on a real recurrence ([#99](https://github.com/srps/Conduit/issues/99))
  and updater failure paths, platform coverage and signing key backups ([#111](https://github.com/srps/Conduit/issues/111)).
  Exercise first launch with real proxies ([0060](docs/decisions/0060-first-run-setup.md))
  and check corporate SSO, Kerberos key exchange and proxy proofs across worker rotation. Measure
  the installed app and its workers together over a day of Kerberos use
  ([0083](docs/decisions/0083-retire-kerberos-workers.md),
  [0084](docs/decisions/0084-restore-kerberos-key-exchange.md)).
- **Real networks.** Check split-tunnel socket sweeps (0011), internal DNS
  and VPN-provided resolvers (0043, 0044), authentication prompts and DoH
  reachability (0045, 0052), full-tunnel sleep, wake and process death (0049),
  the DNS entry on an installed build and an upgrade from 0.8.1 (0082)
  and office DNS fallback (0050). Repeat trust checks on moves both onto and
  away from a trusted network (0058, 0061). Follow the [validation procedure](docs/decisions/0058-trust-a-named-network-for-the-proxies-names.md#invariants-and-verification)
  with the VPN off and connection auditing enabled. Record any inconclusive
  result separately from a pass.
- **Hosted model checks.** Investigate the one-level difference in reported
  search depth ([#383](https://github.com/srps/Conduit/issues/383)).
  Keep the comparison required by [0057](docs/decisions/0057-check-the-vpn-models-with-tlx.md).
  Verify scheduling for a model change, its push to main and the next nightly
  run ([0070](docs/decisions/0070-tlx-on-pull-requests-and-main.md)) separately
  from the [parallel comparison run](docs/decisions/0071-parallel-vpn-model-checks.md).

## Next

### Stage 6 · One production owner [Dmn, Rel, Sec]

[Decision 0002](docs/decisions/0002-daemon-first-ownership.md) sets the order.
Get API approval and record ownership and compatibility decisions before
the migration. Quitting and reopening the UI must leave existing traffic flowing
and reconnect the UI to the same runtime.

1. **Production control socket.** Serve status, commands and bounded
   subscriptions from `ConduitDaemon`, over one protocol for the app, `pmctl`
   and `pm-proxy` ([0078](docs/decisions/0078-one-control-protocol.md)). Define operation phases ([#375](https://github.com/srps/Conduit/issues/375)),
   resolve lost Quit replies within their deadline ([#468](https://github.com/srps/Conduit/issues/468)) and reject pages
   from a different host ([#470](https://github.com/srps/Conduit/issues/470)). `ConduitDaemon`, `pm-proxy` and `pmctl` already use it. Keep `pm-proxy` isolated from macOS settings.
2. **User-session LaunchAgent.** Establish exclusive ownership ([#48](https://github.com/srps/Conduit/issues/48)),
   readiness, installation, upgrade and crash recovery. Preserve external
   changes and retire the AppleScript writer. Review helper boundaries ([#32](https://github.com/srps/Conduit/issues/32), [#76](https://github.com/srps/Conduit/issues/76))
   and verify Keychain, Kerberos and CFNetwork in the logged-in user session. [`signin-lab`](scripts/signin-lab/lab.py)
   covers a made-up network; a corporate network and a start at login are still to verify.
3. **App and menu bar.** Move production to the daemon client, with a Quit
   that leaves the proxy running ([0079](docs/decisions/0079-quit-with-the-daemon.md)). Exercise
   disconnect, reconnect and host replacement ([#476](https://github.com/srps/Conduit/issues/476)). Keep the fake-machine
   development app and remove the production in-process fallback before 1.0.
4. **Reload and diagnostics.** Prove that unrelated edits preserve live
   HTTP, CONNECT, SOCKS5, DNS and tunnel sessions. Compare what the UI,
   `pmctl` and offline diagnostics report about the same host.

### Before 1.0 [Rel, Eff, UI, OSS]

- Start recording the build, configuration and any incidents now for the
  [90-day reliability check](docs/planning.md#release-evidence-and-the-10-gate). A regression requiring
  a manual restart resets the 90-day window after its fix.
- Run the full CI suite, optimized behaviour checks and daemon, crash and
  location scenarios. Verify that service resumes after upgrades and rollback.
- Measure release-build latency, idle CPU and memory, open descriptors and
  sustained growth. Recheck the Tunnels editor at 64 and 128 rows and after
  closing it ([#385](https://github.com/srps/Conduit/issues/385)). Test VoiceOver, keyboard navigation, scaling and contrast.
- Verify Developer ID signing, notarization and installation on a clean Mac.
  Keep the [architecture](docs/architecture.md) and
  [installation guide](docs/release-installation.md) current. Add a field
  reference with configuration units, defaults and validation rules.

## Later

- **After recovery is reliable.** Expose VPN-provided resolvers in Settings
  ([#290](https://github.com/srps/Conduit/issues/290)). Check rollback before writing the v1 journal envelope.
  Keep the old readers for at least one release after that change ([#182](https://github.com/srps/Conduit/issues/182)).
  Handle bypass validation ([#172](https://github.com/srps/Conduit/issues/172)) and
  configuration migrations ([#173](https://github.com/srps/Conduit/issues/173)) separate from profile switching.
- **After ownership is settled.** Named profiles precede location associations
  ([#114](https://github.com/srps/Conduit/issues/114)) and automatic switching ([#115](https://github.com/srps/Conduit/issues/115)). Defer broad kernel and target
  restructuring ([#78](https://github.com/srps/Conduit/issues/78), [#80](https://github.com/srps/Conduit/issues/80), [#85](https://github.com/srps/Conduit/issues/85)). Revisit helper installation via
  `SMAppService` after public signing.
- **Build on existing features.** Exercise tunnel warning and recovery
  without ending a live session. Add structured event inspection and richer
  connection metrics where the existing Events and Connections views fall
  short. Configuration import and export already ship.
- **Protocol follow-ups.** Specify mid-session Kerberos expiry, 421 responses
  on reused HTTP connections and isolated crash cleanup in `pm-proxy`.
  Preserve the [later feature contracts](docs/planning.md#later-feature-contracts)
  for secure upstream transport, gateway authentication, graceful upgrades,
  profile switching and Keychain changes.
- **When a deployment needs them.** Revisit adaptive selection, additional
  control permissions, gateway onboarding, a compact status window, a demo
  and integrations. Gateway DNS ([#206](https://github.com/srps/Conduit/issues/206)) remains deferred by the owner.
  Managed preferences ([#174](https://github.com/srps/Conduit/issues/174)) and enterprise deployment remain post-1.0.

## Out of scope

Keep the native macOS app and Swift runtime. Rewrites, cross-platform or
mobile ports, packet-tunnel VPNs, in-process plugins and a stable C ABI stay
out of scope. HTTP/3, QUIC, MASQUE and a client-facing HTTP/2 listener need
a demonstrated deployment requirement. Structured events remain the primary
diagnostic contract. Record scope changes in [planning](docs/planning.md#scope-decisions).
