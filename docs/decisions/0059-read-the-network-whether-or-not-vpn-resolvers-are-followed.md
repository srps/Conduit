# 0059: Read the network's DNS whether or not the VPN's resolvers are followed

- Date: 2026-12-15
- Decision: accepted (owner, 2026-12-15, #367)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

This record replaces item 7 of [0044](0044-split-dns-follows-vpn-pushed-resolvers.md) and one consequence of [0050](0050-ask-the-network-resolver-when-doh-is-silent.md); the rest of both stands. A record is superseded only whole (`scripts/check-decisions.py`), so neither is marked superseded, and each points here.

## Context

The network's own DNS servers and domains, which decisions 0050 and 0058 use, come from the pushed-resolver observer: its reading carries the primary service's DNS beside the pushed resolvers, from the keys it already watches. Decision 0044 item 7 runs that observer only while `dns.followVPNResolvers` is on, and turning the option off cleared the reading. So with `dnsFollowVPNResolvers: false` in `config.json`:

- a configured trusted network never matched, and the proxies' names stayed refused on an office network without DoH;
- the 0050 fallback to the network's server was never asked.

The option defaults to on and has no Settings control yet (#290), so only a hand-edited `config.json` met this. The observer is part of the VPN-detection machinery (0044, 0048), so the change got its own design review rather than a patch to the release branch.

## Decision

1. **The observer runs whenever the DNS forwarder does.** It starts and stops with the forwarder's admission and run state, as before, but no longer with `dns.followVPNResolvers`. This replaces 0044 item 7's "Off, the monitor does not start".
2. **The option gates only what the pushed resolvers become.** On, as before: the pushed resolvers become split-DNS rules through `LiveSplitDNSPolicy`, and the reading feeds the 0049 override. Off: the policy sees no reading and holds nothing, the table holds the manual entries alone, no resolver enters the set or is reported as ignored, and 0049 sees an empty reading, so it never arms. The reading still carries the network's servers and domains to 0050 and 0058.
3. **One reading.** The newest reading stays in one place under one lock, and the owner takes the network and the policy's output from the same take, so the two never come from different readings. Every reading is still applied in arrival order, for flap retention, and only the hop to the owner coalesces.
4. **Turning the option on again** evaluates the newest reading at once, against the VPN verdict and live tunnels kept while it was off. The observer delivers only a reading that differs from the last, so nothing else would bring the tunnel's resolvers back. No second watcher, poll or one-off read is added.
5. **Turning it off** drops the held set and pushes the empty set with `reason=detection_off`. A full-tunnel override that is armed is disarmed before the set drops, as for any other set the override must release first. The network stays read; only a stop of the forwarder, or a failed reading, clears it.
6. **Store failures while off** keep decision 0048's schedule and reporting, worded for the network rather than split DNS: `dns.network_reading_failed` and `dns.network_reading_recovered`, with the same details as `dns.split_detection_failed` and `dns.split_detection_recovered`.
7. **VPN detection is unchanged.** The VPN gate, its order and the flap rules do not read the option. The network's fingerprint does not depend on the VPN verdict, and a tunnel as the primary service still gives no network server (0050 item 1).

## Alternatives

- **A second observer for the network alone.** It would duplicate the store session, the 0048 schedule and the stop barrier for keys the existing observer already reads, and could disagree with it about the store's state.
- **A one-off read when the option turns on.** It misses changes between reads and duplicates the subscription's recovery. Re-evaluating the reading already held does the same with no store call.
- **Keep the network tied to the option.** The defect stays: trusted networks and the 0050 fallback silently do nothing for a user who turned off only the VPN's split DNS.

## Consequences

- **Privacy.** With `dnsFollowVPNResolvers` off, Conduit now behaves as it already does with the option on, the default. The 0050 fallback can ask the network's own DNS server, in plaintext, for an ordinary name when DoH is silent. The 0058 trust prompt can send one credential host's name as a test query per network change. Configured trusted networks match, and a trusted match sends the proxies' names to that network's servers (0058 item 4), and public names after a wake when item 12 is on. Proxy and PAC hosts are still never asked of an untrusted network's server (0050 item 8). The owner accepted this on 2026-12-15 because it exposes strictly less than a typical corporate local-proxy helper, which leaves all DNS to the network's server in plaintext.
- **0050's consequence** "With it off, there is no network server and lookups behave as before" no longer holds. The fallback needs only the forwarder to run.
- **While a VPN is connected and the option is off,** no pushed server is in the table, so 0050 item 3 allows the fallback whenever DoH is silent and the network's server exists. That is the case only for a split tunnel, where the primary service is the physical network; a full tunnel is the primary service and gives none. Item 3 gates on the table, never on the VPN verdict, so this is consistent with it.
- The observer runs for users who turned the option off. It reads the store on a notification, on 0048's retries after a failure, and when the host asks after a wake or a settled path change (#387).
- A store failure is reported for users who turned the option off, in the network wording.
- A stale fingerprint after a wake or a path change, which predated this record and applied with the option on as well, was #387. The host now asks the observer for a reading at the two points where it asks the VPN monitor for one (design unit U5): its wake callback and a settled path change. `PushedResolverObserving.requestReconcile` coalesces as `VPNStatusMonitor.requestReconcile` does and emits `dns.network_reading_requested reason=system_wake|network_path`; a changed reading takes the normal path, so the network, the trusted match and their events follow from it. Since [0061](0061-withhold-network-trust-until-the-fresh-reading.md) the wake's request comes from the host's wake pass for the kernel rather than its wake callback, a material path change asks as it arrives as well as when it settles, and the trusted match waits for the reading.

## Invariants and verification

- With the option off and a reading that holds both a network and a tunnel, while connected: the network's servers reach the forwarder, a trusted entry matches, DoH's silence falls back to the network's server, the table holds no detected rule, the tunnel's server is never asked, and nothing arms the override. `RuntimeHostSplitDNSTests.testWithFollowingOffTheNetworkIsStillReadAndNoTunnelIsFollowed`.
- On, off and on again with no new reading puts the set back in use (`reason=detection_on`). `testFollowingOffAndOnAgainRestoresTheSetWithNoNewReading`, shown to fail with the re-evaluation removed. Turned back on with the VPN down, nothing is in use: `testFollowingOnAgainKeepsTheVerdictReportedWhileOff`.
- Network-only and domain-only changes reach the orchestrator, a failure clears the network and is reported in network terms, and a recovery restores it: `testWithFollowingOffEachNetworkChangeAndStoreFailureIsReportedInNetworkTerms`. A stop clears the network and the next start reads it again: `testWithFollowingOffAStopClearsTheNetworkAndTheNextStartReadsItAgain`. A reading taken just before a stop is not applied by a delivery queued behind it: `testAReadingQueuedBehindAStopDoesNotPutTheNetworkBack` and `LiveSplitDNSDetectionTests.testAStopDropsTheNetworkOfAReadingNotYetTaken`, both shown to fail with the stop's clear removed. `testNotFollowingKeepsTheNetworkAndHoldsNoResolver` checks the flag on its own.
- Turned off while an arm is out, the pass disarms before the set drops, and a later reading of the tunnel arms nothing: `RuntimeHostVPNDNSOverrideTests.testFollowingTurnedOffWhileAnArmIsOutDisarmsBeforeTheSetDropsAndNeverRearms`.
- With the option on, VPN detection, flap retention and every existing split-DNS and override test are unchanged.
- End to end through the actual host with the option off: pm-sim `dns-offvpn-network-resolver-not-following` and `dns-proxy-names-via-trusted-network-not-following` run 0050's and 0058's scenarios unchanged. Both fail on the code before this record.
- Disproved by: a rule from a pushed resolver, a `dns.split_detected` other than the `outcome=cleared` of turning the option off, or an override arm, while the option is off; a network server or trusted match missing while the option is off and the forwarder runs; or the set staying empty after the option turns back on with a tunnel connected.

## Implementation evidence

Since [0082](0082-one-temporary-dns-entry.md) the reading feeds the request for the DNS entry in [`RuntimeHostDNSEntry.swift`](../../Sources/ConduitRuntime/RuntimeHostDNSEntry.swift), tested in [`RuntimeHostDNSEntryTests.swift`](../../Tests/ConduitTests/RuntimeHostDNSEntryTests.swift). Links below to removed files go to the code before 0082.

- [`LiveSplitDNSDetection.swift`](../../Sources/PlatformMac/LiveSplitDNSDetection.swift): `follow(_:)`, the one newest reading, `followedReading` for 0049, and `take()` returning the network with the policy's output.
- [`RuntimeHostSplitDNSDetection.swift`](../../Sources/ConduitRuntime/RuntimeHostSplitDNSDetection.swift): `reconcileSplitDNSDetection` runs the observer with the forwarder and sets following from the option; the store events' wording.
- [`RuntimeHostVPNDNSOverride.swift`](https://github.com/srps/Conduit/blob/9e1d9022/Sources/ConduitRuntime/RuntimeHostVPNDNSOverride.swift): the override reads `followedReading`.
- Tests: [`RuntimeHostSplitDNSTests.swift`](../../Tests/ConduitTests/RuntimeHostSplitDNSTests.swift), [`RuntimeHostVPNDNSOverrideTests.swift`](https://github.com/srps/Conduit/blob/9e1d9022/Tests/ConduitTests/RuntimeHostVPNDNSOverrideTests.swift).
- Scenarios: the `following:` variants in [`NetworkResolverScenarios.swift`](../../Sources/pm-sim/NetworkResolverScenarios.swift) and [`TrustedNetworkScenarios.swift`](../../Sources/pm-sim/TrustedNetworkScenarios.swift).
- A reading on request (#387): `requestReconcile` in [`PushedResolverMonitor.swift`](../../Sources/PlatformMac/PushedResolverMonitor.swift), called from [`RuntimeHostWake.swift`](../../Sources/ConduitRuntime/RuntimeHostWake.swift) and `RuntimeHost.settleNetworkPath`. `PushedResolverMonitorTests` cover a request that reads an unnotified network change, a burst sharing one queued read and a request while stopped; `RuntimeHostSplitDNSTests.testATrustedMatchOnOneNetworkIsDroppedAfterWakingOnAnotherWithNoStoreNotification` and `testASettledPathChangeReadsTheNetworkAndMatchesItAfresh` cover the host, the first shown to fail with the wake's request removed. pm-sim `dns-trusted-network-refresh-on-wake` runs the real monitor over a store that never notifies in the actual host, and fails with the wake's request removed.

Does not prove: behaviour against a real `SCDynamicStore` with the option off, or the option's toggle from Settings, which has no control for it yet (#290).

## Open questions

None.
