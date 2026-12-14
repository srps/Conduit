# Conduit Roadmap

The execution queue and sole tracker of product-work status. Reviewed against the
checkout and open issues on 2026-12-14. Conduit remains a macOS-native Swift corporate proxy manager;
no rewrite or cross-platform port is planned.

Implementation rationale, dependencies, and acceptance criteria live in
[`docs/planning.md`](./docs/planning.md). Shipped history lives in
[`CHANGELOG.md`](./CHANGELOG.md). Owner decisions, with their decision,
implementation and validation status, are recorded in
[`docs/decisions/`](./docs/decisions/README.md); items link to them instead of
repeating their rationale. Later features do not block the current work.

Pillars: **[Rel]** Reliability, **[Sec]** Security, **[Eff]** Efficiency,
**[Obs]** Observability, **[UI]** Great UI, **[Dmn]** Daemon-first,
**[Sim]** Simulators & demos, **[OSS]** Open-source readiness.
`[ ]` means planned; `[~]` means partially implemented; `[x]` means implemented,
with remaining validation called out separately. An item needs a pillar fit.

See also [Product Pillars](./CONTRIBUTING.md#product-pillars), [`AGENTS.md`](./AGENTS.md),
and [`docs/STYLE.md`](./docs/STYLE.md).

## Current (2026-12-14)

[0.7.0](https://github.com/srps/Conduit/releases/tag/v0.7.0) is the latest
release. It brought level-triggered VPN detection (decisions 0047 and 0048,
modelled in [`formal/vpn-detection/`](./formal/vpn-detection/)), split DNS that
follows the resolvers a VPN pushes (0044), the full-tunnel default-resolver
override (0049), the network-resolver fallback (0050), upstream proxy names
resolved through the tunnel (0051), no DoH route through the upstream (0052),
trusted networks (0058) and the first loop-confined channel handler (0056).
0.6.2 and 0.6.1 are summarized in [`CHANGELOG.md`](./CHANGELOG.md).

Owner acceptance is a separate lane. Do not add happy-path tests merely to
declare these items closed:

- **Kerberos KDC recovery ([#99](https://github.com/srps/Conduit/issues/99))**
  needs a real KDC-failure recurrence on an installed build.
- **Self-update ([#111](https://github.com/srps/Conduit/issues/111))** needs the
  negative paths, platform coverage and key and certificate backup evidence
  ([decision 0010](./docs/decisions/0010-self-update.md)).
- **Path-based socket sweeps** need split-tunnel and released-build checks on a
  real VPN ([decision 0011](./docs/decisions/0011-vpn-path-based-socket-sweeps.md)).
- **0.7.0 real-network checks:** sleep, wake and process death on a real
  full-tunnel VPN for the resolver override
  ([0049](./docs/decisions/0049-take-the-default-resolver-back-from-a-full-tunnel.md));
  the network-resolver fallback on an office LAN
  ([0050](./docs/decisions/0050-ask-the-network-resolver-when-doh-is-silent.md));
  the Cisco import, the prompt's domain rule, the after-wake option and an MDM
  profile for trusted networks
  ([0058](./docs/decisions/0058-trust-a-named-network-for-the-proxies-names.md)).
  Decisions 0043, 0044, 0045 and 0052 also carry a pending owner check; the
  [decision index](./docs/decisions/README.md) lists each one.
- **Runtime isolation acceptance ([#47](https://github.com/srps/Conduit/issues/47))**:
  Stop and status stay responsive with a slow or stuck helper, Quit at the
  10 s expiry, and no authentication prompt during drain.

## Release scope

**0.6 core (stages 1–4), shipped in 0.6.1:** typed runtime contracts, one shared
`RuntimeHost`, a single AppState activation and RuntimeActor isolation. See
[CHANGELOG 0.6.1](./CHANGELOG.md#061) and decisions 0013–0039.

**Stage 5 — strengthen the shared implementation.** Separately scoped
follow-ups, each in its own issue; none gates a release:

1. **Applied state per surface ([#194](https://github.com/srps/Conduit/issues/194)).**
   A per-surface desired, durable and applied record with typed outcomes;
   reconcile the login item at launch; test the direct system-PAC repoint; an
   ordering model.
2. **Scheduling primitive ([#181](https://github.com/srps/Conduit/issues/181)).**
   A single-flight scheduler with an injected clock that drops overlapping
   ticks, coalesces requests and fences pool effects on Stop; move
   `HealthChecker` onto it with a bounded model.
3. **Journal envelope ([#182](https://github.com/srps/Conduit/issues/182)).**
   Write the v1 envelope and `platform.journal_migrated`; one release later
   remove the ISO-8601 reader and the 0.1.x importer.
4. **Upstream selection and timeouts.** The failover, probe and breaker
   redesign is specified and model-checked before any change
   ([#310](https://github.com/srps/Conduit/issues/310)). The remaining timeout
   semantics ([#280](https://github.com/srps/Conduit/issues/280)) and a stalled
   407 body with no deadline ([#343](https://github.com/srps/Conduit/issues/343))
   follow it.
5. **Liveness-audit follow-ups:** the direct-connect cache
   ([#196](https://github.com/srps/Conduit/issues/196)), the DNS cache
   generation check and origin-cache clear
   ([#200](https://github.com/srps/Conduit/issues/200)), and a wake with the
   client listener stopped ([#314](https://github.com/srps/Conduit/issues/314);
   the monitor half shipped in 0.7.0).
6. **DNS follow-ups:** the Settings toggle for VPN-pushed resolvers (0044 unit
   4, [#290](https://github.com/srps/Conduit/issues/290)); the network
   fingerprint with `dnsFollowVPNResolvers` off
   ([#367](https://github.com/srps/Conduit/issues/367)); DoH after a fixed-port
   change ([#340](https://github.com/srps/Conduit/issues/340)); the lease kept
   after a failed DNS Start ([#348](https://github.com/srps/Conduit/issues/348));
   relay and launch-recovery gaps ([#281](https://github.com/srps/Conduit/issues/281));
   a helper that refuses the app's identity
   ([#282](https://github.com/srps/Conduit/issues/282)); a hung helper's
   resolver key ([#335](https://github.com/srps/Conduit/issues/335)); the
   helper restoring system DNS when its session dies
   ([#274](https://github.com/srps/Conduit/issues/274)). DNS forwarding in
   gateway mode ([#206](https://github.com/srps/Conduit/issues/206)) is
   deferred by the owner.
7. **Events and diagnostics:** typed event families
   ([#180](https://github.com/srps/Conduit/issues/180), under Now), the gaps
   seen in a VPN flap outage ([#333](https://github.com/srps/Conduit/issues/333)),
   `events.ndjson` rotation that drops all history
   ([#329](https://github.com/srps/Conduit/issues/329)) and the unreachable
   recovery-failure branch ([#255](https://github.com/srps/Conduit/issues/255)).
8. **Concurrency and isolation:** loop confinement for the remaining channel
   handlers (decision 0056 units 2–8,
   [#361](https://github.com/srps/Conduit/issues/361)); removing the 0054
   suppression once the toolchain stops reproducing it
   ([#118](https://github.com/srps/Conduit/issues/118)); the registration path
   check off the event loop ([#163](https://github.com/srps/Conduit/issues/163));
   runtime-scoped auth failure memories
   ([#31](https://github.com/srps/Conduit/issues/31)); runtime-owned request-body
   spooling ([#81](https://github.com/srps/Conduit/issues/81), with paths
   coordinated with [#82](https://github.com/srps/Conduit/issues/82),
   [decision 0006](./docs/decisions/0006-module-boundaries.md)); tunnel cleanup
   that spares transparent-proxy connections
   ([#250](https://github.com/srps/Conduit/issues/250)); and the small patch-review
   follow-ups ([#283](https://github.com/srps/Conduit/issues/283)). Any new
   user-facing limit or incompatible rejection needs an explicit compatibility
   decision.
9. **Configuration:** bypass-list validation and CIDR entries
   ([#172](https://github.com/srps/Conduit/issues/172)), and changed defaults
   reaching existing configs ([#173](https://github.com/srps/Conduit/issues/173)).
10. **Test reliability:** helpers that dial an unowned upstream
    ([#318](https://github.com/srps/Conduit/issues/318)), helper Settings
    lifecycle coverage ([#20](https://github.com/srps/Conduit/issues/20)), and the
    flaky or sanitizer-sensitive tests
    [#288](https://github.com/srps/Conduit/issues/288),
    [#294](https://github.com/srps/Conduit/issues/294),
    [#322](https://github.com/srps/Conduit/issues/322),
    [#323](https://github.com/srps/Conduit/issues/323),
    [#326](https://github.com/srps/Conduit/issues/326),
    [#355](https://github.com/srps/Conduit/issues/355),
    [#356](https://github.com/srps/Conduit/issues/356),
    [#366](https://github.com/srps/Conduit/issues/366) and
    [#368](https://github.com/srps/Conduit/issues/368).
11. **App icon ([#285](https://github.com/srps/Conduit/issues/285)):** re-export
    it with an alpha channel and the macOS icon shape.

**Stage 6 — production daemon/client transition (after the shared host).** Next
1–3 remain a separate milestone: exclusive process ownership/readiness, durable
owner-death recovery ([#48](https://github.com/srps/Conduit/issues/48), with
[#32](https://github.com/srps/Conduit/issues/32) and
[#76](https://github.com/srps/Conduit/issues/76)), production socket and LaunchAgent
lifecycle, and real user-session Keychain/Kerberos/CFNetwork validation. Sharing
one implementation does not establish one production owner. Preserve later
external settings; retire the AppleScript second-writer path as part of that
authority contract. API approval and the necessary ADRs precede implementation.

**Later product work.** Named profiles and location switching
([#114](https://github.com/srps/Conduit/issues/114),
[#115](https://github.com/srps/Conduit/issues/115)), the remaining module moves
([#78](https://github.com/srps/Conduit/issues/78),
[#80](https://github.com/srps/Conduit/issues/80)) and broad kernel splitting
([#85](https://github.com/srps/Conduit/issues/85),
[decision 0007](./docs/decisions/0007-kernel-file-split-first.md)) follow the
ownership work. Refactor size alone does not require a minor version.

## Now

1. [x] **Network-location-safe recovery ([#110](https://github.com/srps/Conduit/issues/110))** — active-location observation independent of path/VPN signals, stable location/service journal identity, compare-and-write helper v5, inactive-location cleanup, conservative legacy migration, and shared app/daemon reconciliation are implemented with unit and simulator coverage. External edits, renames/deletion, failed reapply, loginwindow cleanup, and stale active-location writes are covered. Shipped in 0.4.0 and validated with helper v5 and the corporate VPN client on macOS 26; macOS 27 was waived for that release and remains untested. Same-location drift repair is bounded against programs that keep rewriting proxy settings ([#116](https://github.com/srps/Conduit/issues/116)). Profile associations ([#114](https://github.com/srps/Conduit/issues/114)) and opt-in switching ([#115](https://github.com/srps/Conduit/issues/115)) follow later. See [`docs/design-network-location-recovery.md`](./docs/design-network-location-recovery.md). [Rel, Obs, UI, Sim]
2. [~] **Secure GitHub Releases updating ([#111](https://github.com/srps/Conduit/issues/111))** — implemented for 0.5: Sparkle 2 in a nested updater process, an EdDSA-signed appcast per release, a project-held release certificate the helper pin admits ([`docs/release-signing.md`](./docs/release-signing.md)), events and simulator coverage. Candidate helper/installation preflight and fixed staging bounds shipped in 0.5.3; owner-installed 0.5.3→0.5.4 logged a successful authenticated preflight and replacement. Owner-installed 0.5.0→0.5.1→0.5.2 updates have logged proxy restoration, relaunch, readiness-before-reapply and resumed authentication on the current macOS 26 Apple Silicon machine (`docs/validation-0.5.3.md`). Remaining: new-preflight/negative-path/platform validation and key-backup evidence. Original scope: manual and opt-in automatic checks, release notes, and explicit Install Update and Restart. Prefer Sparkle 2 with Ed25519-authenticated archives and an embedded verification key. Preserve config/state, preflight helper identity compatibility, restore proxy/DNS before shutdown, and reapply only after readiness. Keep downloads/staging/retries bounded and recover from verification/replacement/launch failures. A brief interruption is acceptable; Developer ID/notarization and zero-downtime handoff do not gate this feature. See [decision 0010](./docs/decisions/0010-self-update.md). [OSS, Rel, Sec, UI, Obs, Sim]
3. [~] **Owner-death recovery and one mutation authority ([#48](https://github.com/srps/Conduit/issues/48))** — app and daemon launch recovery exist. A separate production-daemon milestone after shared-host convergence, not a gate for the 0.6 core extraction. Remaining: exclusive ownership of platform mutations and durable recovery when no replacement runtime starts. Coordinate journal authority, authenticated helper sessions, and any helper-owned leases; preserve later external changes. This is a production daemon-migration gate. [Rel, Sec, Dmn, Sim]
4. [~] **Request-body replay bounds and isolation ([#81](https://github.com/srps/Conduit/issues/81))** — per-body bounded spooling exists. Remaining: runtime-owned private spool storage, aggregate disk/queued-write budgets, replay backpressure tied to downstream completion/writability, off-event-loop cleanup, and structured failure reporting. Cover slow origins, disk failures, cancellation, and concurrent runtimes. [Rel, Sec, Eff, Sim]
5. [~] **Typed event contracts ([#180](https://github.com/srps/Conduit/issues/180))** — migrate complete families alongside each owner that changes. Closed typed payloads derive stable names, categories, fields and human detail; compatibility and redaction cross the same codec/control bridge. Status: lifecycle, configuration-workflow, runtime-service and proxy-recovery families are typed. About 178 `detail: "k=v"` producer sites remain in ProxyKernel; migrate them per owner, generate `docs/events.md` from the types, and show typed fields in `pmctl`. [Obs, Rel, Sim]
6. [~] **Model-based verification ([#183](https://github.com/srps/Conduit/issues/183))** — independent reference models, bounded exhaustive exploration for small finite state spaces, and seeded/shrunk sequences for larger inputs. Begin with lifecycle/subscription ordering; add applied-state and scheduler models when those owners change. Fail on exhausted exploration budgets and show sensitivity to injected bugs. Status: lifecycle, workflow, store, editor and runtime-service models are implemented, and VPN detection is checked in TLA+ ([`formal/vpn-detection/`](./formal/vpn-detection/), decision 0057). Remaining: a seeded ConfigDiff model, the #181 and #194 models with their owners, and a shared bounded explorer. The breaker model belongs to [#310](https://github.com/srps/Conduit/issues/310). [Rel, Sim]

## Next

Implement the daemon work in the order below
([decision 0002](./docs/decisions/0002-daemon-first-ownership.md)). Named profiles,
demo UI, and advanced metrics do not block the first usable daemon/client slice.

1. [~] **Production control socket** — protocol, bridge, `DaemonClient`, `pmctl`, versioning, metadata, config generation, and stable error codes exist; `pm-proxy` has an isolated server. Wire a bounded server into `ConduitDaemon` for status/start/stop/reload and event access, then upstream tests. Define subscription limits, cancellation, disconnects, and version mismatch behavior. [Dmn, Obs, Rel]
2. [~] **User-session daemon and LaunchAgent lifecycle** — `ConduitDaemon` owns an explicit runtime host, platform managers, credential-store seam, launch recovery, and observable files. Remaining: production install/uninstall/upgrade lifecycle, exclusive-owner startup/readiness, state-dir checks, stale-state repair, restart policy, and crash-restart evidence. Confirm logged-in-user Keychain, Kerberos, and CFNetwork behavior. `pm-proxy` stays side-effect-free. [Dmn, Rel, Sec, Sim]
3. [ ] **App and menu bar adopt the daemon client** — replace app ownership of listeners, monitors, and platform mutations with commands and snapshot/event subscriptions. Bootstrap the LaunchAgent when needed; reconnect after UI restart. Keep any in-process fallback dev-only and remove it from production before 1.0. After the one-runtime-host stages ([decision 0001](./docs/decisions/0001-one-runtime-host.md)), this swaps the in-process host for `DaemonClient`. [Dmn, UI, Rel, Sim]
4. [~] **Reload and observability parity** — section diffing, reload paths, capped `events.ndjson`, atomic `snapshot.json`, and offline diagnostics exist. Verify supported unrelated changes preserve active HTTP/CONNECT/SOCKS5/DNS/tunnel sessions. The shared host now uses the guarded, bounded connection-audit sink with actual-host tests and simulator coverage; its local workflow passes, with local and exact-head hosted checks passed in PR257. [Dmn, Rel, Sec, Obs, Sim]
5. [~] **Release and daily-driver evidence** — Full debug tests, simulator CI, and cold-start/throughput gates exist. ZIP/DMG packaging, optimized PAC checks, and helper upgrade/rollback guidance ship with 0.4.0; packages are Apple Silicon only after 0.4.1. Remaining: representative release-build latency, idle CPU/RSS and sustained-growth baselines, crash/restart/upgrade evidence, human accessibility validation, and a recorded 90-day reliability window for 1.0. [Rel, Eff, UI, OSS]
6. [ ] **Release trust and installation** — Developer ID signing/notarization for app and helper, documented identities/upgrade/rollback behavior, and clean-machine installation validation. Local caller-identity signing and the self-signed release certificate CI signs releases with ([`docs/release-signing.md`](./docs/release-signing.md)) are foundations, not completion of public release trust. [OSS, Sec]
7. [ ] **Configuration and architecture documentation** — document every config field's units/defaults/validation in `docs/configuration.md`; refresh `docs/architecture.md` for the actual target graph, both hosts, and daemon/client migration. Add release guidance covering installation, signing, updates, and rollback. [OSS, Obs]

## Later

### Reliability and security

- [~] **Kerberos KDC recovery ([#99](https://github.com/srps/Conduit/issues/99))** — bounded independent service-ticket acquisition and one parent retry on a freshly confirmed KDC-unreachable initial leg, structured outcomes, retained probe diagnostics, unit tests and `kerberos-kdc-recovery` simulator are implemented. Installed corporate-SSO recurrence and cache-notification validation remain outstanding; see `docs/threat-model.md`. [Rel, Obs, Sim]
- [ ] **Kerberos credential expiry** — explicit mid-session expiry/renewal/fallback contract and scenario coverage, including unavailable renewal and absent NTLM credentials. [Rel, Sec, Sim]
- [ ] **Tunnel health probes** — bounded per-tunnel probes; failures mark warning without tearing down active sessions; add `tunnel-flap`. [Rel, Obs, Sim]
- [ ] **Upstream selection strategies** — retain draggable priority order; optionally add automatic stable selection with measured EWMA/hysteresis behavior. [Rel, Obs, UI]
- [ ] **Isolated crash cleanup** — verify `pm-proxy` restart after `SIGKILL` repairs its own socket/spool state without manual intervention or host side effects. [Rel, Sim]
- [~] **HTTP standards hygiene** — `Expect: 100-continue` and pooled response trailers exist; remaining: `421 Misdirected Request` handling on reused connections. [Rel]
- [ ] **Graceful upgrade and connection draining** — design listener handoff plus outgoing-runtime session draining, deadlines, rollback, and platform-ownership transfer. Listener FD handoff alone does not preserve active sessions; validate each supported protocol before claiming zero downtime. [Rel, Dmn, Sim]
- [ ] **Inbound gateway admission/authentication** — define explicit client admission and auth policy, then supported Negotiate/NTLM server-side mechanisms. Keep `strictMode` as routing policy; it is not client authentication. [Sec, Sim]
- [ ] **SOCKS5 auth hardening** — username/password mode alongside no-auth, with explicit per-client-CIDR admission for gateway deployments. [Sec, Sim]
- [ ] **Secure upstream transport, then optional pinning** — model transport kind, hostname/trust validation, handshake deadlines, auth binding, and downgrade refusal before adding per-upstream SPKI pins and rotation windows. [Sec, Rel, Sim]
- [ ] **Control-socket capability scopes** — demand-gated observe/control/configure authorization for a multi-client model, after the production owner-only socket contract. [Sec, Dmn]
- [~] **Credential-bearing string audit** — in-memory boundaries and durable sinks are covered; document lifecycle-bound one-shot HTTP header strings and verify cleanup/redaction. [Sec]
- [~] **Keychain isolation** — device-bound accessibility exists; design caller restrictions and Data Protection Keychain migration with signing/access-group and upgrade compatibility tests. [Sec, UI]

### Daily UI and profiles

- [ ] **Named profiles and quick switching** — storage, validation, credential identity, and transactional switch behavior; then `set-profile`, menu-bar profile header, and optional location-to-profile associations ([#114](https://github.com/srps/Conduit/issues/114)). [UI, Dmn, Rel]
- [ ] **Opt-in location switching ([#115](https://github.com/srps/Conduit/issues/115))** — only after location-safe recovery and profiles; respect manual overrides and brief VPN flaps, with macOS/VPN compatibility and recovery validation. [Rel, UI, Sim]
- [ ] **Event inspector** — live, bounded, filterable, copyable/exportable events, plus an upstream detail sheet with latency history, recent auth outcomes, test-now, and temporary disable. [UI, Obs]
- [~] **Accessibility and HIG validation** — existing VoiceOver labels/grouping need listening tests; audit text scaling, high contrast, keyboard access, and remaining views. [UI]
- [~] **Floating status surface** — keep-on-top exists; a minimal status-only window remains optional. [UI]
- [ ] **Gateway onboarding** — Docker/VM settings that explain binding, admission/auth policy, and recovery. [UI, Sec]
- [~] **Config backup/restore** — schema versioning and normalization exist; remaining: user-facing export/import and explicit migration hooks. [UI, OSS]
- [ ] **Connection/tunnel metrics** — bounded, redacted bytes, uptime, protocol, activity, route/upstream/auth data over the control plane and in the UI. [Obs, Dmn]

### Measurement and demonstrations

- [~] **Allocation and performance analysis** — add Instruments allocation stacks and drift baselines to existing gates. Parser/header-interning changes follow measured bottlenecks. [Eff]
- [~] **Scenario coverage completion** — audit behavioral coverage before adding named scenarios: auth expiry, PAC fallback, DNS poison rejection, tunnel rotation, mixed HTTP/SOCKS, gateway admission, and tunnel health. Network transitions, connection flood, auth storm, and upstream flap already have scenarios. [Rel, Sec, Sim]
- [ ] **Chaos demo and recording** — dev-only SwiftUI state/events/fault UI over fake credentials and isolated resources; a short recovery demonstration after the daemon/client path works. [Sim, UI, Obs, OSS]

### Distribution and demand-gated integrations

- [ ] **Homebrew tap** and documented SemVer/migration policy. [OSS]
- [ ] **Signed helper lifecycle** — evaluate `SMAppService` installation/removal after public signing is established; treat any DNS Network Extension as a separate entitlement/distribution design. [OSS, Sec]
- [~] **TLS-inspection diagnostics** — `pm-tls-check` exists; remaining: control/UI integration and an event on inspection-CA change. [Sec, Obs, UI]
- [ ] **SASE coexistence** — demand-gated injectable agent/listener detection and documented endpoint presets; automatic profile changes depend on profiles and verified routing behavior. [Rel, Obs, OSS]
- [ ] **Identity-aware auth extensions** — real-deployment demand required; separate processes over the control plane. [Sec, Dmn]
- [ ] **Enterprise integrations (post-1.0)** — managed preferences ([#174](https://github.com/srps/Conduit/issues/174)), managed update policy, silent `.pkg` deployment, opt-in telemetry export, and helper-binary integrity checks. None delay the daily-driver queue. [Sec, OSS, Obs]

## Implemented foundations

This is a baseline for planning, not a replacement for the changelog.

- [x] Module split, protocol seams, STYLE, threat model, `SecretBytes`, credential/log redaction, and bundled JSON presets. [Sec, OSS]
- [x] Native CFNetwork PAC evaluation; JavaScriptCore migration is complete. [Rel, Sec]
- [x] Explicit upstream circuit-breaker states, transition events, tests, and `upstream-flap`. [Rel, Obs, Sim]
- [x] Network-transition, connection-flood, and auth-storm scenarios; scenario outcomes and full-suite CI gates. [Rel, Sim]
- [x] Settings redesign with inline validation, Liquid Glass menu chrome, VPN interface display, keep-on-top, and the General launch-at-login toggle. [UI, Obs]
- [x] App/daemon launch recovery and serialized platform work; helper caller-identity support with local signing. Production installation/soak evidence remains tracked above. [Rel, Sec]
- [x] Full debug tests, simulator CI, and cold-start/throughput performance gates. ARM/Intel release packaging and optimized PAC checks ship with 0.4.0. [OSS, Eff]

## Out of scope

- Rewrites, cross-platform ports, and iOS/iPadOS support.
- Packet-tunnel VPNs and in-process third-party plugins.
- A stabilized C ABI for external embedders; clients use the versioned control protocol.
- HTTP/3/QUIC/MASQUE and a client-facing HTTP/2 listener without a demonstrated deployment need.
- A unified verbose-log mode as the primary diagnostic surface; structured events remain the contract.

Scope changes require a documented decision in [`docs/planning.md`](./docs/planning.md).
The dated ecosystem research is [archived](./docs/archive/planning-research-2026-04.md).
