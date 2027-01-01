# Decision records

A decision record says which choice the owner made, who authorized it and how far it has got. `ROADMAP.md` stays the only execution queue, `docs/planning.md` the rationale and `docs/design-*.md` the subsystem designs; a record links to them instead of repeating them. The format follows overalls' [ADR-0001](https://github.com/ghuntley/overalls/blob/trunk/docs/architecture/decisions/0001-architecture-governance.md), with a separate validation status (#185).

## Status

Each record carries three statuses, because merged does not mean it works:

- **Decision:** `proposed`, `accepted`, `rejected` or `superseded`. An accepted or superseded decision names its authorization in parentheses: who, the date, and the issue, PR or commit that records it. A chat session is never a source.
- **Implementation:** `planned`, `partial` or `implemented`. `partial` and `implemented` link to evidence outside `docs/`: code, tests, scripts or pm-sim scenarios.
- **Validation:** `none`, `pending` or `passed`. This is the owner or real-machine check that unit tests and pm-sim cannot give. `none` means no such check has been recorded or is due yet; `pending` means one is due and has not passed; `passed` needs a paragraph starting `Validation:` in Implementation evidence that links where the result is recorded: a GitHub issue, PR or comment, or a file in the repository.

`Supersedes` and `Superseded by` name record IDs or `none`, and are kept reciprocal. A superseded record names its successor.

## Rules

- Copy [`template.md`](template.md) to the next free number. IDs are never reused, and records are never deleted: a rejected or superseded record stays.
- An accepted decision is never edited into a different one. Replacing it takes a new record and supersession links. Facts and evidence are corrected in place.
- A change that makes or replaces an owner decision adds or updates a record in the same PR. A change that implements part of one, or records a validation result, updates its statuses and evidence.
- Update the index below in the same change.
- `scripts/check-decisions.py` checks the structure in CI (#177): IDs, and from git history that no record was deleted or its ID reused; statuses and authorization dates, the index, supersession links, implementation and validation evidence, and relative links. It cannot judge whether the evidence is enough; review does that.

## Index

| ID | Title | Decision | Implementation | Validation |
| --- | --- | --- | --- | --- |
| [0001](0001-one-runtime-host.md) | One runtime host for the app and the daemon | superseded | planned | none |
| [0002](0002-daemon-first-ownership.md) | Daemon-first runtime ownership | accepted | partial | pending |
| [0003](0003-thin-appstate-harness.md) | Thin AppState harness over FakeMachine | accepted | implemented | none |
| [0004](0004-staged-host-policy-sharing.md) | Share app and daemon platform policy piece by piece | superseded | implemented | none |
| [0005](0005-kernel-import-fence.md) | Kernel import fence, Linux paused | accepted | implemented | none |
| [0006](0006-module-boundaries.md) | Module boundaries for the helper, shared contracts, Keychain codec, spool and paths | accepted | partial | none |
| [0007](0007-kernel-file-split-first.md) | Split large kernel files before any target split | accepted | planned | none |
| [0008](0008-pac-no-usable-answer-and-strict-mode.md) | PAC answers with no usable entry and strict mode | accepted | implemented | none |
| [0009](0009-helper-caller-identity.md) | Helper caller identity by code signature | accepted | implemented | passed |
| [0010](0010-self-update.md) | Self-update with a nested Sparkle updater | accepted | implemented | pending |
| [0011](0011-vpn-path-based-socket-sweeps.md) | Path-based socket sweeps for VPN transitions | accepted | implemented | pending |
| [0012](0012-commit-attribution.md) | Optional attribution trailers, no session URLs | accepted | implemented | none |
| [0013](0013-runtime-module-isolation.md) | Shared runtime modules and control isolation | superseded | implemented | none |
| [0014](0014-runtime-client-stream.md) | Async runtime client and bounded observation contract | accepted | implemented | none |
| [0015](0015-save-before-apply.md) | Save durable intent before apply, with Stop and Quit exceptions | accepted | implemented | none |
| [0016](0016-isolated-development-bundle.md) | Isolated ad-hoc development app bundle | accepted | implemented | passed |
| [0017](0017-exclusive-state-directory-writer.md) | Exclusive writer authority per state directory | accepted | implemented | none |
| [0018](0018-private-configuration-request.md) | Private configuration request with frozen explicit values | accepted | partial | none |
| [0019](0019-private-configuration-frame-budget.md) | One private configuration frame capped at eight MiB | superseded | partial | none |
| [0020](0020-canonical-runtime-writer-root.md) | Keep runtime persistence within one canonical writer root | superseded | implemented | none |
| [0021](0021-bounded-configuration-at-all-boundaries.md) | Bound configuration resources at update and startup boundaries | accepted | implemented | none |
| [0022](0022-configuration-identity-path-and-host-bounds.md) | Complete identity, path and host configuration bounds | accepted | implemented | none |
| [0023](0023-exact-schema-two-persistence.md) | Keep schema two and refuse inexact committed durations | accepted | implemented | none |
| [0024](0024-strict-configuration-file-grammar.md) | Strict syntax and Unicode throughout configuration files | accepted | implemented | none |
| [0025](0025-hold-mixed-configuration-apply.md) | Hold a mixed configuration apply until required inputs verify | accepted | implemented | none |
| [0026](0026-bounded-platform-and-preferences-files.md) | Bound platform and preferences files through the shared file contract | accepted | implemented | none |
| [0027](0027-refuse-external-configuration-edits.md) | Refuse ordinary saves over changed configuration files | accepted | implemented | none |
| [0028](0028-fixed-writable-state-filenames.md) | Fixed writable state filenames within the canonical root | accepted | partial | none |
| [0029](0029-bound-runtime-display-text.md) | Bound runtime display text with explicit notices | accepted | implemented | none |
| [0030](0030-ordinary-runtime-reply-frame-cap.md) | Ordinary v2 replies and stream frames capped at 64 KiB | accepted | implemented | none |
| [0031](0031-incremental-runtime-development-single-activation.md) | Incremental runtime development with one AppState activation | accepted | implemented | passed |
| [0032](0032-explicit-reload-and-reconcile.md) | Explicit configuration reload adopts and reconciles eligible changes | accepted | implemented | none |
| [0033](0033-headless-real-host-simulation.md) | Headless real-host simulation with explicit effect injection | accepted | implemented | none |
| [0034](0034-private-editor-reply-frame-cap.md) | Complete private editor replies capped at eight MiB | accepted | implemented | none |
| [0035](0035-whole-request-lifecycle-validation.md) | Validate combined editor lifecycle intent as one request | accepted | implemented | none |
| [0036](0036-conditional-dns-activation.md) | Explicit host-checked conditional DNS activation | accepted | implemented | none |
| [0037](0037-saved-command-preparation-capture.md) | Capture saved command input once at preparation | accepted | implemented | passed |
| [0038](0038-bounded-runtime-collection-capture.md) | Bound complete runtime collection captures independently of live connections | accepted | implemented | none |
| [0039](0039-total-app-quit-budget.md) | Bound the in-process app's complete Quit wait to ten seconds | accepted | implemented | passed |
| [0040](0040-proxy-endpoint-witness.md) | Witness a port-0 session's advertised proxy endpoint in the state root | accepted | implemented | none |
| [0041](0041-dns-recovery-from-helper-relay-witness.md) | Decide DNS launch recovery from the helper's relay witness | accepted | implemented | passed |
| [0042](0042-fall-back-to-the-probe-and-a-notice.md) | Fall back to the liveness probe and a notice when no evidence decides launch recovery | accepted | implemented | none |
| [0043](0043-split-dns-names-fall-back-to-doh-on-silence.md) | Split-DNS names fall back to public DoH when the internal server is silent | accepted | implemented | pending |
| [0044](0044-split-dns-follows-vpn-pushed-resolvers.md) | Split DNS follows the resolvers a connected VPN pushes | accepted | partial | pending |
| [0045](0045-doh-never-asks-macos-for-proxy-credentials.md) | DoH skips the upstream, and Conduit's DoH and PAC sessions never hand a proxy challenge to macOS | accepted | implemented | pending |
| [0046](0046-bound-what-grows.md) | Bound what grows, validate what a trusted local source replaces | accepted | implemented | none |
| [0047](0047-vpn-blind-gap-and-local-captures.md) | A blind gap is measured from the last good VPN reading, and store captures stay local | accepted | implemented | none |
| [0048](0048-store-read-schedule.md) | Retry a failed store reading with backoff, audit a healthy one every 60 s, and withhold split DNS while blind | accepted | implemented | none |
| [0049](0049-take-the-default-resolver-back-from-a-full-tunnel.md) | Take the default resolver back from a full-tunnel VPN through the helper | accepted | implemented | pending |
| [0050](0050-ask-the-network-resolver-when-doh-is-silent.md) | Ask the network's own DNS server once when DoH is silent and no internal server can be asked | accepted | implemented | pending |
| [0051](0051-resolve-upstream-proxy-names-through-the-tunnel.md) | Resolve upstream proxy hostnames under no split-DNS rule through the tunnel's servers, not DoH | accepted | implemented | none |
| [0052](0052-no-doh-route-through-the-upstream.md) | No DoH route through the upstream; a full tunnel that drops direct DoH is covered only where its resolvers answer public names | accepted | implemented | pending |
| [0053](0053-keep-dns-serving-while-a-service-uses-it.md) | Keep DNS serving while a service still uses it, and fence Uninstall Helper | accepted | implemented | none |
| [0054](0054-suppress-the-continuation-handoff-report.md) | Suppress the TSan continuation-handoff report in NIO's `get()` | accepted | implemented | none |
| [0055](0055-upstream-channels-on-the-client-loop.md) | Dial each upstream channel on its client's event loop | accepted | implemented | none |
| [0056](0056-loop-confined-channel-handlers.md) | Check that channel handlers stay on their event loop | accepted | partial | none |
| [0057](0057-check-the-vpn-models-with-tlx.md) | Check the VPN models with tlx, and keep TLC as the independent reference | accepted | implemented | pending |
| [0058](0058-trust-a-named-network-for-the-proxies-names.md) | Trust a named network to answer for the proxies' names | accepted | implemented | pending |
| [0059](0059-read-the-network-whether-or-not-vpn-resolvers-are-followed.md) | Read the network's DNS whether or not the VPN's resolvers are followed | accepted | implemented | none |
| [0060](0060-first-run-setup.md) | First-run setup: when it appears, and a held port is never taken | accepted | implemented | pending |
| [0061](0061-withhold-network-trust-until-the-fresh-reading.md) | Withhold network trust after a wake or a path change until the network's fresh reading lands | accepted | implemented | pending |
| [0062](0062-one-required-check-on-main.md) | Require one CI verdict before a merge to main | accepted | implemented | none |
| [0063](0063-documentation-skips-the-mac-jobs.md) | A documentation-only pull request skips the Mac jobs | accepted | implemented | none |
| [0064](0064-one-list-of-checks.md) | One list of checks, run by CI and before a push | accepted | implemented | none |
| [0065](0065-a-start-waits-for-the-store.md) | A saved Start waits briefly for the configuration store | accepted | implemented | none |
| [0066](0066-verify-the-proxys-kerberos-proof.md) | Verify the proxy's Kerberos proof, and turn off the key exchange that leaks | superseded | implemented | pending |
| [0067](0067-ci-runs-what-a-change-needs.md) | CI runs what a change needs, and code cannot leave its model behind | accepted | implemented | none |
| [0068](0068-pull-requests-start-from-mains-build.md) | Pull requests start from main's build | accepted | implemented | none |
| [0069](0069-build-tests-once-per-run.md) | Build ConduitTests once and share the test bundle across CI shards | accepted | implemented | passed |
| [0070](0070-tlx-on-pull-requests-and-main.md) | Use tlx alone for routine pull requests and pushes to main | accepted | implemented | pending |
| [0071](0071-parallel-vpn-model-checks.md) | Run the VPN checkers in parallel and test progress proofs alongside TLC | accepted | implemented | passed |
| [0072](0072-release-packages-on-tags-and-dispatch.md) | Build release packages on version tags and manual runs | accepted | implemented | none |
| [0073](0073-the-relay-follows-the-forwarder.md) | The DNS relay follows the forwarder to a new port | accepted | implemented | none |
| [0074](0074-one-owner-for-a-shared-resolver-file.md) | A shared resolver file is the intercept's while DNS serves it | accepted | implemented | none |
| [0075](0075-how-a-request-chooses-its-upstream.md) | How a request chooses its upstream | accepted | partial | none |
| [0076](0076-a-silent-upstream-that-answers-others.md) | A silent upstream that answers others keeps its place | accepted | planned | none |
| [0077](0077-dns-keeps-answering-after-a-crash.md) | DNS keeps answering after Conduit dies | superseded | planned | none |
| [0078](0078-one-control-protocol.md) | One control protocol, and the daemon saves the NTLM hash | accepted | partial | none |
| [0079](0079-quit-with-the-daemon.md) | Quit leaves the proxy running, and the menu says so | accepted | planned | none |
| [0080](0080-stop-and-start-everything.md) | `pmctl stop` stops everything for now, and `start` brings it back | accepted | implemented | none |
| [0081](0081-the-daemon-keeps-running-what-should-run.md) | The daemon keeps running what should run | accepted | implemented | none |
| [0082](0082-one-temporary-dns-entry.md) | One temporary DNS entry instead of changed network settings | accepted | implemented | none |
| [0083](0083-retire-kerberos-workers.md) | Retire Kerberos workers to reclaim Heimdal allocations | accepted | implemented | pending |
| [0084](0084-restore-kerberos-key-exchange.md) | Restore Kerberos key exchange and keep proxy proof checks | accepted | implemented | pending |
| [0085](0085-look-up-the-proxies-addresses-in-conduit.md) | Conduit looks up its proxies' addresses itself | accepted | implemented | pending |
| [0086](0086-start-dns-before-the-proxy.md) | Start Conduit's DNS before its proxy | accepted | implemented | pending |
