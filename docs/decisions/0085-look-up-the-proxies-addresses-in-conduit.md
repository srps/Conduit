# 0085: Conduit looks up its proxies' addresses itself

- Date: 2026-12-31
- Decision: accepted (owner, 2027-01-01, #596; item 2's rule for a start added and accepted the same day)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

## Context

With **Manage system DNS** on, macOS asks Conduit first through one temporary entry ([0082](0082-one-temporary-dns-entry.md)). The entry goes when Conduit's DNS hangs for about 30 s, and while the helper is down. The network's own DNS then answers for the whole Mac.

Conduit is one of the programs that ask macOS. It looks up an upstream proxy's name with `getaddrinfo`. So during that time the network answers the proxy's name too, and Conduit sends its sign-in to the address it gets. On a hostile network, a false answer can collect an NTLMv2 response or a Basic password. A Kerberos ticket is encrypted for the real proxy, so it is not exposed ([0058](0058-trust-a-named-network-for-the-proxies-names.md)).

Conduit's own DNS never allows this. It does not ask an untrusted network for a proxy's name ([0050](0050-ask-the-network-resolver-when-doh-is-silent.md), item 8). It does ask a network the user or an administrator trusts (0058). The fallback goes around both rules.

Before 0082, a hang left the Mac without DNS, so the network could not answer. The exposure during a hang comes with 0082. The owner kept the fallback, and asked for a way that leaves the user more in control.

Asking macOS also costs time after every VPN connect. macOS keeps a "no such name" for at least a minute, whatever time the answer carries, and a VPN that connects does not clear it ([#599](https://github.com/srps/Conduit/pull/599)). On 2027-01-01 a corporate Mac asked for its proxies' names as the VPN came up, before the VPN's servers were in use. The VPN was up at 04:56:03 and the proxies could be reached at 04:57:17, 74 seconds later. Programs that wait longer after each failure took longer still. Conduit's own DNS already had the VPN's servers after 0.2 seconds.

Four principles follow from what the owner asked for:

- The Mac always has DNS.
- Conduit decides who may answer for a proxy's name, and macOS's fallback does not change that.
- What a server can prove counts for more than what DNS says. Kerberos and a certificate prove who the server is. An address does not.
- The user decides once which networks to trust, and can see when it matters.

## Decision

**The Mac may fall back to the network's DNS. Conduit's own sign-in does not: Conduit looks up its proxies' addresses itself, by the rules the user already set.**

1. **Which names.** The names 0050 item 8 protects: every upstream proxy, every proxy a PAC answer names, and the PAC file's host. Every connection to a proxy uses the lookup, health checks and retries included.
2. **When.** While **Manage system DNS** is on and Conduit runs its DNS, whether the entry is there or not. With either off, lookups go to macOS as today.
   - **While it starts.** The proxy starts before DNS. In between, a proxy's name is asked of nobody: a request for it waits, at most 10 s. The PAC file and the first check of the proxies wait for DNS too, and the proxy's start does not wait for them.
   - **If it cannot start.** Lookups go to macOS, as with **Manage system DNS** off, and the DNS error is shown. Otherwise a port that another program took would also cost the user the proxies, and on many VPNs every public site with them.
   - **If it stops answering later.** Item 5 holds. Restarting Conduit or switching **Manage system DNS** off gives the lookups back to macOS.
3. **Who answers.** The first of these that applies. An address written as numbers needs no lookup.
   1. `/etc/hosts`. Only an administrator can change that file.
   2. The longest matching rule for the name's domain. The rules are Conduit's split DNS, the VPN's own (already followed, unless `dns.followVPNResolvers` is off), and other tools' rules from item 4. For the same domain, Conduit's own rule comes first.
   3. Conduit's own forwarder, asked inside the process. A VPN's servers, trusted networks and DNS over HTTPS apply as they do to a lookup that arrives through the entry.
4. **Other tools' rules.** macOS sends some domains to a server that another tool named, in a file in `/etc/resolver` or in a network service's DNS settings. Conduit follows such a rule for a proxy's name only if the server is one of these:
   - on this Mac (a loopback address);
   - reached through a VPN tunnel. Conduit then asks it through that tunnel only;
   - on a network that is trusted now.

   A rule can stay behind after its tool or its network is gone, and a hostile network can own the address it names. Any other rule is skipped, and an event says so. A rule that points at Conduit itself is ignored.
5. **No answer means no sign-in.** If nobody in item 3 answers, no new connection to that proxy starts. Conduit never asks macOS instead. The request fails as it does for a proxy that cannot be reached. Connections already open stay open.
6. **A lookup never waits for its own proxy.** DNS over HTTPS goes direct for these names, not through a proxy. Requests that need the same name at the same time share one lookup. Conduit keeps an answer for as long as the answer allows, at most 60 s. It drops all of them when the network, the VPN, the trusted network or the rules change. It never keeps a "no such name" or a failed lookup, so the next attempt asks again.
7. **The PAC file.** Over `https`, its server proves itself with a certificate, so nothing changes. Over `http`, Conduit connects to the address from item 3. Without one, it keeps the PAC file it has and tries again later.
8. **The user is told.** If the entry has been gone for 10 s while Conduit still wants it, one notification says that the Mac uses the network's DNS, and that Conduit still checks its proxies' addresses itself. It is not repeated until the entry has come back. The menu bar shows the same for as long as it lasts. A Stop, a Quit or switching **Manage system DNS** off says nothing.
9. **Events.** `dns.proxy_host_lookup_failed` says that a proxy's name got no answer, with the reason. `dns.proxy_host_rule_skipped` says which domain's rule was not followed, and why. Neither carries an address, and each is limited like the other `dns.proxy_host_*` events.

What the user controls is which networks are trusted, in **Settings > DNS > Trusted networks**. There is no new setting.

## Alternatives

- **Never fall back.** The proxies' names are safe, but a hang leaves the Mac without DNS until someone quits Conduit. That breaks the first principle.
- **A setting to choose between the two.** Each choice gives up something this decision keeps.
- **Ask the user when it happens.** The Mac has no DNS until they answer, and a hung Conduit may not be able to ask.
- **Keep asking macOS, and refuse to sign in while the entry is gone.** Smaller. But macOS keeps answers for a while, so a false address can outlast the fallback. It also stops sign-ins on trusted networks.
- **Remember the last good address.** Rejected in 0058: it goes stale when a proxy moves.
- **Start DNS before the proxy.** No wait is needed then. But the DNS that comes with a proxy Start is decided only once the proxy runs ([0036](0036-conditional-dns-activation.md)).
- **Refuse macOS also when Conduit's DNS cannot start.** Safer on a hostile network, which cannot normally cause that failure. But nothing starts DNS again by itself, so the proxies stay lost until the user changes a setting.
- **Follow no rule of another tool.** Simpler. But a proxy whose name only such a tool knows works today and would stop.
- **Follow every rule of another tool, as macOS does.** A rule left behind can name an address that a hostile network owns. That is the exposure this decision closes.
- **Read the rules from `scutil --dns`.** It prints what macOS uses, but its format is not documented. The files are documented in `resolver(5)`, and Conduit already reads the network services' DNS settings.

## Consequences

- While Conduit's DNS hangs, new proxy connections stop on every network, a trusted one included, because the forwarder is what would ask the trusted network. An answer kept under item 6 and a rule of another tool still work. Other programs keep their DNS.
- A request in the first moment after a start waits for DNS. Until the PAC file has loaded, requests go to the configured proxies, as after every VPN change.
- If Conduit's DNS cannot start, a network can answer a proxy's name, as today.
- While only the helper is down, proxies keep working wherever Conduit's own DNS can find them.
- A lookup no longer passes through the relay and macOS, so it does not depend on the helper. What macOS remembers from before a VPN connects no longer holds up the proxies.
- Conduit now chooses among rules as macOS does. If the two ever differ, a proxy can get another address in Conduit than in other programs, or none.
- A proxy can stop working if only another tool's rule finds it, and that rule's server is a plain address on a network that is not trusted. Trusting the network, or a split-DNS entry in Conduit, brings it back. How many setups this affects is not known.
- A proxy's name without dots gets the search domains of a VPN or a trusted network, and no others. A name found only by Bonjour (`.local`) needs a rule.
- With **Manage system DNS** off, a network can still answer a proxy's name, as today.

## Invariants and verification

- While item 2 holds, no address from macOS's DNS is used for a name in item 1.
- With the entry gone on an untrusted network, no sign-in is sent to an address that network gave, directly or through a rule left behind.
- With the entry there, each proxy gets the same address as before this change, except where item 4 skips a rule.
- A lookup of a proxy's name never starts another one through that proxy.
- A "no such name" from before a VPN connects does not stop the first attempt after the VPN's servers are in use.
- One fallback gives at most one notification.
- From a start until Conduit's DNS has started or failed to, no proxy's name is asked of macOS. Every way a start can end also ends the wait. When another DNS start is in flight, that one ends it.
- A Stop of DNS and the proxy fails every lookup until both are down, so none ends up with macOS on the way.
- Before the first check of the proxies, a start does not go direct because the VPN is off.

Each needs a unit test. The second also needs a `pm-sim` scenario, with a network DNS server that gives a false address for the proxy, and a stand-in at that address that records what it receives. The fourth needs one with DNS over HTTPS and a proxy that has a name. The fifth extends `dns-name-missed-before-vpn-servers`.

The owner checks on the corporate Mac: the proxies connect with the VPN, without it on the office network, and after a wake. The same session lists the rules in `/etc/resolver` and in macOS's DNS settings that cover a proxy's name.

The design is disproved if a sign-in reaches an address that an untrusted network's DNS gave, or if a proxy on the corporate Mac works today and stops working with this change.

## Implementation evidence

- The lookup: [`ProxyAddressLookup.swift`](../../Sources/ProxyKernel/Network/ProxyAddressLookup.swift) decides who answers, shares lookups and keeps answers. [`LocalDNSForwarder.swift`](../../Sources/ProxyKernel/Network/LocalDNSForwarder.swift) answers it inside the process, with DNS over HTTPS direct. The connection pool, its IPv4 fallback and the health checks use it.
- The Mac's rules: [`MachineNameRules.swift`](../../Sources/PlatformMac/MachineNameRules.swift) reads `/etc/hosts`, `/etc/resolver` and the network services' DNS settings for each lookup. On one Mac with nine rules that took 0.2 ms.
- The PAC file: [`CurlPACFetcher.swift`](../../Sources/PlatformMac/CurlPACFetcher.swift) connects to the address it is given.
- The switch and the notification: [`RuntimeHostDNSEntry.swift`](../../Sources/ConduitRuntime/RuntimeHostDNSEntry.swift).

| Invariant | Unit tests | `pm-sim` |
| --- | --- | --- |
| No address from macOS | `ProxyAddressLookupTests.testWhileOffAProxysNameIsAskedOfMacOSAndWhileOnItNeverIs`, `testWithTheForwarderStoppedALookupFailsAndDoesNotAskMacOS`, `PinnedPACFetchTests` | |
| No sign-in to an address an untrusted network gave | `testAnUntrustedNetworksServerIsNeverAskedAndATrustedOneIs`, `testARuleOnAnUntrustedNetworkIsSkippedAndFollowedOnceTheNetworkIsTrusted` | `dns-proxy-address-hostile-network`, `dns-proxy-address-office` |
| The same address as before | `testTheLongestRuleWinsAndConduitsOwnComesFirstForOneDomain`, `testARuleBehindATunnelIsAskedThroughThatTunnelOnly`, `MachineNameRulesTests` | |
| No lookup through its own proxy | `testDNSOverHTTPSGoesDirectAndNeverThroughTheLocalProxy` | `dns-proxy-address-over-doh` |
| No wait after a VPN connects | `testANameThatDoesNotExistIsAskedAgainEachTime`, `testALookupInFlightWhenItIsSwitchedOffGivesNothing` | `dns-name-missed-before-vpn-servers` |
| Nobody is asked during a start | `testWhileConduitsDNSStartsNobodyIsAskedAndThenTheOneItBecomesIs`, `testAStartThatNeverSettlesFailsALookupAndDoesNotAskMacOS`, `RuntimeHostDNSEntryTests.testAStartAsksMacOSForNoProxyBeforeItsDNSRuns`, `testAProxyStartWithItsDNSCompanionWaitsTheSameWay`, `testADNSThatCannotStartLeavesTheProxiesNamesToMacOS`, `testAProxyThatCannotBindEndsTheWait`, `testAProxyStartBesideADNSStartInFlightLeavesTheWaitToIt`, `testALookupThatSettlesBeforeTheListenerRunsLosesNothing` | `dns-proxy-address-at-start` |
| No lookup ends up with macOS during a Stop | `RuntimeHostDNSEntryTests.testAStopWhileDNSStartsFailsWhatWaitsAndAsksMacOSForNothing`, `ProxyAddressLookupTests.testALookupThatAStopEndsFailsWithoutAReport` | |
| Nothing goes direct before the first check | `RuntimeHostDNSEntryTests.testAStartWithTheVPNOffSendsNothingDirectBeforeItsFirstCheck` | |
| One notification | `RuntimeHostDNSEntryTests.testAMissingEntryIsToldOnceUntilItWasBack`, `testAStopDuringAGapTellsNothing`, `AppStateHarnessTests.testAMissingDNSEntryPostsOneNotificationOnceItHasLasted` | |

The code settles nine points that the decision leaves open:

- With `dns.followVPNResolvers` off, a rule in the VPN's own DNS settings is still followed for a proxy's name, through the VPN's tunnel, as macOS did before. Otherwise the third invariant would not hold.
- A redirect from an `http` PAC address is followed at most 10 times, and each host name on the way is looked up the same way.
- A full-tunnel VPN whose own DNS stays first is not a missing entry, so it gives no notification.
- After DNS has started, lookups also wait for the first reading of the network's and the VPN's servers, at most 1 s. A lookup before it would go to DNS over HTTPS.
- While Conduit's DNS restarts, a lookup waits for it for at most 2 s.
- A lookup takes at most 10 s in all, and fetching the PAC file at most 15 s.
- The PAC file is fetched as soon as its host's IPv4 address is known. An IPv6 address that takes more than 250 ms longer is not used for that fetch.
- A DNS answer cut off before its first address counts as no answer. Conduit does not ask again over TCP.
- The PAC preview in Settings still asks macOS. Its script routes nothing.

A second review, of the rule for a start, found seven more. Six are fixed. The seventh stays: a wake or a VPN change during a start can check the proxies twice, which costs one extra request without a sign-in.

An independent review of the first version found ten defects, all fixed with tests where one could be written. The points about the 10 s limit and the cut-off answer come from it.

Real-machine check, partial (2027-01-01, a local build of #596 on the corporate Mac):

- A VPN connect from a home network: the proxies' names were answered through the tunnel 1.4 s after the connect, and requests went through the proxies. Before this change that took 74 s.
- The PAC file took 9.7 s more. The VPN's server had no IPv6 address for its host, and the fetch waited for that half of the lookup, which goes on to DNS over HTTPS and gets no answer on this VPN. Fixed, with `testAnIPv6LookupThatGetsNoAnswerDoesNotHoldUpTheFetch`.
- A wake after which the VPN client dropped its tunnel: the proxies' names had no answer and macOS was not asked. Requests went direct about 3.6 s after the wake. This VPN's policy ends the session at sleep, so a wake with the tunnel still up cannot be seen here; another VPN may keep it.
- With the VPN down, no rule of another tool covers a proxy's name on this Mac.

Office rehearsal (2027-01-01, a throwaway program over the same VPN): the runtime ran with the office's real DNS servers, PAC file and proxies and a real Kerberos ticket. Every effect on the Mac, the missing VPN and the reading of the network were faked, and no password was stored.

- Woken at the office with the network already trusted: the PAC file, a proxy and a sign-in were ready within 0.5 s.
- Each of the three enabled proxies passed a request alone, with Kerberos. Requests also passed after a wake on the office network and with the DNS entry gone. Once the network was no longer trusted, no new sign-in was sent.
- When Conduit starts, its proxy starts before its DNS. In the first three runs the PAC file's host and the proxies were looked up through macOS in between, and a sign-in went to an address found that way. Item 2's rule for a start closes that: with it, no sign-in came before DNS, which was ready 0.03 s after the proxy (one run).
- After a network is trusted while Conduit is in direct mode, the proxies are tried again only at the next 60 s check.

Does not prove: that macOS reports the office network as the rehearsal did, a wake with the VPN staying up, or a hostile network. The `pm-sim` network, tunnel and proxy are stand-ins on one Mac. The exposure was found by reading the code and has not been reproduced on a real network. The owner's check of the office network is open.

## Open questions

One possible follow-up needs its own decision: let a proxy that signs in with Kerberos connect even without a safe answer, with NTLM and Basic off for that connection. Kerberos proves the proxy, so a false address gets no usable sign-in.
