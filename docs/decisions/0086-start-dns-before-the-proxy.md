# 0086: Start Conduit's DNS before its proxy

- Date: 2027-01-01
- Decision: accepted (owner, 2027-01-01, #601)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

## Context

With **Manage system DNS** on, Conduit looks up its proxies' names itself while its DNS runs ([0085](0085-look-up-the-proxies-addresses-in-conduit.md)). But a Start brought up the proxy first. The proxy fetches its PAC file, checks its upstreams and signs in before it listens, so at each start those names went to macOS, where a hostile network can answer. A rehearsal saw a sign-in go to an address found that way in each of three runs.

A first attempt kept the order and put that work off until DNS ran. Two reviews found fourteen defects in it: each Stop, restart and VPN change in the gap was one more case to get right. It was reverted before it was merged.

## Decision

1. **DNS's forwarder starts first.** A Start that brings up the proxy and DNS, with **Manage system DNS** on, starts the forwarder before anything of the proxy. This holds for DNS as a member of the Start and as the conditional companion of [0036](0036-conditional-dns-activation.md). It changes when that companion runs, and nothing else of 0036. A Start of the proxy beside another Start that brings DNS up waits for that DNS, for at most 2 s, and looks again at what DNS is doing until then. The daemon's own Starts ([0081](0081-the-daemon-keeps-running-what-should-run.md)) follow the same rule.
2. **The proxy waits for the first reading of the network**, for at most 1 s. It brings the DNS servers of a VPN or a trusted network.
3. **The Mac's DNS moves last.** The helper is asked for the DNS entry only once the proxy is up, as before.
4. **macOS is asked for a proxy's name only when** **Manage system DNS** is off, DNS is stopped, or DNS could not start. DNS that cannot start does not stop the proxy, and its error is shown.
5. **A Start that fails takes down the DNS it started.** A proxy that cannot bind leaves DNS as it was before the Start.

Without **Manage system DNS**, the order is as it was: the proxy, then DNS.

## Alternatives

- **Keep the order and put the proxy's first work off.** Tried and reverted, as above.
- **Listen first and refuse requests until DNS runs.** The PAC fetch and the first check would still need a place to wait.
- **Leave it.** A hostile network would get one sign-in at each start.

## Consequences

- A Start can take up to 1 s longer when the network cannot be read. Otherwise the wait is a few milliseconds.
- Where no DNS that Conduit trusts answers, such as a network that blocks DNS over HTTPS, the proxy comes up later: after 7 s in the rehearsal, when its first check and PAC fetch had given up. Before, macOS's answer, from whoever gave it, ended that wait.
- A DNS Stop while the proxy starts ends the DNS that already runs. As before, its saved disable also holds a proxy that has not bound yet (0037).
- A Start that carries changed settings leaves the PAC file to the proxy's own start, which comes after DNS. Every other change of the settings still fetches it at once.
- A DNS Start that needs a settings pass of its own can wait for the proxy's Start to end. The proxy then waits the whole 2 s, and its names go to macOS.
- During a Stop of both, DNS still goes first, so a proxy's name asked in between goes to macOS.

## Invariants and verification

| Invariant | Tests |
|---|---|
| No PAC fetch or check of a proxy before DNS runs | `testAStartRunsDNSBeforeTheProxyAndTheEntryAfterIt`, `testAProxyStartRunsItsDNSCompanionFirst`, `testAProxyStartBesideADNSStartInFlightWaitsForItsDNS`, `testAProxyStartBesideAStartOfDNSAndTunnelsWaitsForItsDNS`, `testARestartDuringAStartOpensItsOwnDNS`, `testTheDaemonsLaunchRunsDNSBeforeTheProxy`, `testAStartWithAnEditedPACFileFetchesItAfterDNS` |
| The VPN's servers are in use by then | `testTheProxyStartsWithTheVPNsServersInUse` |
| DNS that cannot start leaves a working proxy | `testDNSThatCannotStartLeavesTheProxiesNamesToMacOS` |
| A failed or stopped Start leaves nothing up | `testAProxyThatCannotBindTakesItsDNSDownToo`, `testAStopBetweenDNSAndTheProxyLeavesNothingUp`, `testADNSStopBetweenDNSAndTheProxyLeavesNothingUp` |
| A Start that fails leaves a newer owner of DNS alone | `testAProxyThatCannotBindLeavesTheNewerDNSStartsMissingEntryNotice` |
| Nothing changes without **Manage system DNS** | `testWithoutManageSystemDNSTheProxyStillStartsFirst` |

## Implementation evidence

The tests are in [`RuntimeHostDNSEntryTests`](../../Tests/ConduitTests/RuntimeHostDNSEntryTests.swift). `pm-sim dns-proxy-address-at-start` runs the actual host at a stand-in office. The code is `openForwarderFirst` and `openForwarder` in [`RuntimeHostLifecycle`](../../Sources/ConduitRuntime/RuntimeHostLifecycle.swift).

Both VPN models have the new order: [`VPNDetection.tla`](../../formal/vpn-detection/VPNDetection.tla) starts the monitor before the proxy's surfaces (`HStartDNSFirst`), and [`VPNDNSOverride.tla`](../../formal/vpn-detection/VPNDNSOverride.tla) has DNS open before the helper is asked (`AppOpenDNS`).

Office rehearsal (2027-01-01, the program of 0085 over the same VPN): no sign-in during the start, and every later check passed, with Kerberos through each of the three proxies. Woken at the office, a request passed after about 5 s, as on the `main` of that day; one run in four took 9 s, when the wake came during a PAC fetch that was waiting for DNS over HTTPS.

Does not prove: a start on the real office network, or on a hostile one.

## Open questions

None.
