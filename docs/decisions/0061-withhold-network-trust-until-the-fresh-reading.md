# 0061: Withhold network trust after a wake or a path change until the network's fresh reading lands

- Date: 2026-12-16
- Decision: accepted (owner, 2026-12-16, #399)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

The owner chose option 1 of [#399](https://github.com/srps/Conduit/issues/399) on 2026-12-16: after a wake, Conduit withholds the trusted-network match of [0058](0058-trust-a-named-network-for-the-proxies-names.md) until the wake's own reading of the network's DNS lands, for a short fixed time at most, and never falls back to the previous match. It is implemented in [#400](https://github.com/srps/Conduit/pull/400). This record adds to 0058, which stays accepted and points here.

## Context

The trusted match is evaluated on the network's fingerprint, which the pushed-resolver observer reads from the dynamic store (decisions 0050, 0058, 0059). Since #387 the host asks the observer for a reading on a wake and on a settled path change, but the reading is asynchronous. Until it lands, the match is the one the previous network's reading made. Two routes send plaintext DNS to the matched network's servers:

- 0058 item 4: an upstream proxy's or the PAC file's name is asked of the matched network's servers.
- 0058 item 12: with `dns.trustedNetworkDNSFirstAfterWake` on, for 30 s after a transports reset with `source=system_wake` or `source=network_change`, a public name is asked of the matched network's server first. The kernel's wake pass opens that window.

So right after a wake onto another network, a lookup could go to the previous network's DNS server over the new network, on the strength of a match that no longer holds (#399, found by the Codex cross-check of #396).

A path change has the same shape, and a longer window. Its leading edge resets the transports with `source=network_change`, which opens item 12's window, and trust follows only a store notification or the reading the host asks for when the burst settles, 2 to 4 s later (`NetworkPathSettle`). So this record applies to a material path change as well.

## Decision

1. **What is withheld.** While a hold is in place the forwarder does not use the trusted match for item 4 or item 12, and the trust prompt (0058 item 11) sends no test query. The match itself is still evaluated, and the snapshot and Settings show it.
2. **When.** The host withholds the match and asks the observer for a reading (`requestReconcile`) in the same owner turn, at three points. A wake has a pass of its own for it, so it is never queued behind a kernel pass still waiting on a PAC fetch, and the kernel pass places it instead if it runs first, before the transports reset that opens item 12's window. A material path change withholds as it arrives, before `invalidateNetworkPath` resets the transports. A settled path withholds again with its request. The host withholds only while the observer runs. A stopped observer leaves no network to trust, and its next start reads the store afresh.
3. **What ends it.** The observer numbers each read of the store before it begins (`readsBegun`) and reports the number once the read has ended and its reading, if it changed, was delivered (`setOnRead`). The host notes `readsBegun` when it withholds. The hold ends when a read with a higher number has been applied, whether or not the reading changed: a reading that equals the last one still confirms the network. A notification read that begins after the hold ends it too.
4. **Lookups wait, bounded.** A lookup that would use the match waits for the hold to end, at most `NetworkTrustHold.freshReadingWait` (2 s, `DNSForwarderTuning.networkTrustHoldWait`) from the last withholding. Each new withholding restarts the wait, so a path burst waits from its last change. The expiry runs off the owner, so a busy owner does not stretch it. A lookup woken by a reading that a new withholding has already overtaken waits again. A requested read lands in milliseconds, so the PAC refresh and the probe that follow a wake or a settled path wait only that long, and are not refused. When the reading lands, the waiting lookups read the match that reading made.
5. **Fail closed.** If no such reading lands within the bound, or the observer stops, the hold expires: the match stays withheld, and lookups go on at once as on an untrusted network. A credential host is refused as 0050 item 8 refuses it, and a public name takes its usual path. The match is used again only once a reading lands. The previous reading's match is never used.
6. **Events.** `dns.network_trust_withheld`, `dns.network_trust_restored` and `dns.network_trust_hold_expired`, each with `reason=system_wake|network_path` and `network=` the entry's name as one token or `none`, and `waited_ms=` on the expiry. Never an address. [`events.md`](../events.md) catalogues them.

## Alternatives

- **Order the trust-sensitive wake work after the reading (#399 option 2).** It couples the kernel's wake path to the observer, and it does not cover a path change or item 4's lookups from other callers.
- **Accept the window and document it (#399 option 3).** The owner rejected it: the window sends plaintext lookups to the wrong network's server.
- **Refuse at once while withheld, without waiting.** The PAC refresh and the probe of a wake or a settled path would then find the PAC host refused on a trusted office network every time, and back off.
- **Withhold the match in the evaluation itself.** Every wake and path change would report the match dropped and made again (`dns.trusted_network_changed`), and Settings would flicker. Withholding where the forwarder uses the match changes only what the forwarder does.
- **A per-lookup timeout with no shared expiry.** There would be no single moment to report, and each lookup would wait the whole bound after the reading was already late.

## Consequences

- After each wake and each material path change, item 4's and item 12's lookups wait for one store read, normally a few milliseconds.
- A reading that never comes costs those lookups up to 2 s, then a refused credential host or a public name over DoH, until a reading lands. On a trusted office network that is a refused PAC fetch, never a lookup sent to another network's server.
- Each material path change in a burst asks for one more read, coalesced by the observer. `dns.network_reading_requested reason=network_path` now also comes as each change arrives, not only when the burst settles.
- The wake's request to the pushed-resolver observer moved from the wake callback to the wake's trusted-network pass, one owner hop later. The VPN monitor's request stays in the callback (design unit U5).
- A lookup, a breaker probe or a prompt test that passed its trust check just before a hold began is already on its way and is not recalled. The window is the one between that check and the send, as for a lookup sent just before the wake.
- Not covered, as before this record: decision 0050's untrusted fallback asks the network's servers from the newest reading when DoH is silent. Before the fresh reading lands, those are the previous network's servers. It is not trust, and its privacy terms are 0050's.
- The VPN side (#386, U5) has the same asynchronous shape: the pushed resolvers and the VPN verdict stay as they were until their readings land. Within that window split DNS can still ask the previous tunnel's pushed servers. This record does not change VPN detection.

## Invariants and verification

- With a hold in place, no item 4 or item 12 lookup is sent to the matched network's servers until a reading that began after the hold has been applied.
- An expired hold never uses the match.
- A hold ends only through a reading, never through time.
- A lookup the hold released routes on the split-DNS table read after the wait, and the hold opens only once the ending reading's pushed rules are applied, after the 0049 pass when that pass holds the set (an expiry still fails closed if it stalls), so a name those rules cover goes to the tunnel's servers.
- The failure that would disprove the design: a lookup sent to a network's server on a match made from a reading taken before the last wake or material path change.

## Implementation evidence

Since [0082](0082-one-temporary-dns-entry.md) the pass that holds a set is `runDNSEntry` in [`RuntimeHostDNSEntry.swift`](../../Sources/ConduitRuntime/RuntimeHostDNSEntry.swift). Links below to removed files go to the code before 0082.

- Hold: [`NetworkTrustHold.swift`](../../Sources/ProxyKernel/Proxy/NetworkTrustHold.swift) (`freshReadingWait`, `trustInEffect`), `withhold`, `restore` and the expiry in [`NetworkTrustCoordinator.swift`](../../Sources/ProxyKernel/Proxy/NetworkTrustCoordinator.swift), the one wait in `attempt`, before it reads the table it routes on, for a lookup `trustedNetworkRoute` or `networkFirstAfterWake` would send to the network, in [`LocalDNSForwarder.swift`](../../Sources/ProxyKernel/Network/LocalDNSForwarder.swift).
- Reads: `readsBegun` and `setOnRead` on `PushedResolverObserving` in [`PushedResolverMonitor.swift`](../../Sources/PlatformMac/PushedResolverMonitor.swift); `FakePushedResolverObserver.holdsRequestedReads` in [`PlatformFakes.swift`](../../Sources/PlatformMac/PlatformFakes.swift).
- Host: `withholdNetworkTrust` and the release in `applyPendingSplitDNSDetection` (or in `openNetworkTrustWithTheHeldSet`, from `runVPNDNSOverride` in [`RuntimeHostVPNDNSOverride.swift`](https://github.com/srps/Conduit/blob/9e1d9022/Sources/ConduitRuntime/RuntimeHostVPNDNSOverride.swift), when the 0049 pass holds the set) in [`RuntimeHostSplitDNSDetection.swift`](../../Sources/ConduitRuntime/RuntimeHostSplitDNSDetection.swift), called from the wake's `networkTrust` and `kernel` passes in [`RuntimeHostWake.swift`](../../Sources/ConduitRuntime/RuntimeHostWake.swift), and from `receiveNetworkPath` (before `invalidateNetworkPath`, through `networkPathChangeIsMaterial`) and `settleNetworkPath` in [`RuntimeHost.swift`](../../Sources/ConduitRuntime/RuntimeHost.swift).
- Tests: [`NetworkTrustHoldTests.swift`](../../Tests/ConduitTests/NetworkTrustHoldTests.swift) (open, landed, expired, an expiry a later hold overtook, a lookup woken by an overtaken open, cancellation before or during a wait, and concurrent holds and opens with no expiry [#453](https://github.com/srps/Conduit/issues/453)); `PushedResolverMonitorTests.testEachReadIsNumberedAndReportedOnceItEndedEvenWhenItChangedNothing`; in [`RuntimeHostSplitDNSTests.swift`](../../Tests/ConduitTests/RuntimeHostSplitDNSTests.swift), `testAfterAWakeNoNameGoesToTheNetworkBeforeTheWakesReadingLandsAndTrustReturnsWhenItMatches`, `testAfterAWakeOnAnotherNetworkTheOldNetworksServerIsNeverAsked` and `testAHoldWithNoReadingExpiresUntrustedAndTheReadingRestoresTrustLater`, each shown to fail with the forwarder's wait removed, `testAProxyNameWaitingOnTheHoldGoesToTheServersTheEndingReadingPushed` and `testANameWaitingToAskTheNetworkFirstGoesToTheServersTheEndingReadingPushed`, each shown to fail when the lookup keeps the table it read before the wait, `testAHoldEndedByAReadingWhoseSetThe0049PassHoldsOpensOnlyOnceThatSetIsApplied`, shown to fail when the hold opens before the held set is applied, and the path change's hold in `testASettledPathChangeReadsTheNetworkAndMatchesItAfresh`.
- Scenario: pm-sim `dns-trusted-network-withheld-after-wake` in [`TrustedNetworkScenarios.swift`](../../Sources/pm-sim/TrustedNetworkScenarios.swift): woken elsewhere, woken on the office, and an expired hold restored by a late reading. It fails with the forwarder's wait removed.

Real-machine check, partial (2026-12-16, [#399 comment](https://github.com/srps/Conduit/issues/399#issuecomment-7789239759)): after a real wake on the same trusted network, the hold began in the same millisecond as the wake, before the transports reset, and the requested read restored trust about 1 ms later. The dark wake's path changes were each held and restored within 5 ms.

Real-machine check, partial (2026-12-26, the published 0.8.0): the Mac slept on a phone hotspot with the VPN up and woke on a home network with the VPN down. Neither network is trusted.

- The wake's hold began 0.5 ms before the transports reset, and its reading restored trust 1.2 ms after the hold began.
- Path changes before and after the wake each began a hold. All 18 holds in the two and a half minutes around the wake ended with a reading, the slowest after 131 ms, and none expired.
- No entry matched, and no proxy or PAC name was asked of a trusted network's servers.
- `scripts/validate-trusted-network.sh --expect untrusted` passed on the home network with the VPN down. An earlier run, with the VPN up, had passed too although it tested only the tunnel's DNS; the script now ends such a run as `NOT TESTED`.

The December 26 run predates [the stricter evidence checks in #486](https://github.com/srps/Conduit/issues/486). Its script verdict alone cannot establish that the network received no credential lookup. The measured hold timings still stand.

Does not prove: a wake or roam onto or away from a trusted network, where a match would be made or dropped, or a lookup waiting on a real hold.

## Open questions

- Whether the VPN side's window (#386) needs a decision of its own.
