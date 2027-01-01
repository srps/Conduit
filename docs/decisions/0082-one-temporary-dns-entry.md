# 0082: One temporary DNS entry instead of changed network settings

- Date: 2026-12-31
- Decision: accepted (owner, 2026-12-31, #592)
- Implementation: implemented
- Validation: none
- Supersedes: 0077
- Superseded by: none

## Context

With **Manage system DNS** on, Conduit writes `127.0.0.1` over the DNS servers of every network service. It keeps the earlier servers in its journal and writes them back on Stop, on Quit and at the next launch. Most of the DNS repair work follows from that write:

- After a crash, the Mac's DNS points at a relay with nothing behind it ([0041](0041-dns-recovery-from-helper-relay-witness.md), [0077](0077-dns-keeps-answering-after-a-crash.md)).
- A failed restore leaves a service on `127.0.0.1`. [0053](0053-keep-dns-serving-while-a-service-uses-it.md) keeps DNS serving then, and calls itself the safety fix until DNS ownership is redesigned.
- Each network location has its own settings to write and restore.
- Servers set by hand are gone from the settings, so 0077 has to copy them to the helper. Its implementation ([#591](https://github.com/srps/Conduit/pull/591)) keeps at most four and cannot follow every move after a crash.

The owner's requirements stand: the helper and the daemon are durable, and no path through Conduit leaves the Mac with dead DNS.

For a full-tunnel VPN, Conduit already works without that write. The helper publishes a temporary entry in macOS's dynamic store, and macOS asks it before the VPN's servers ([0049](0049-take-the-default-resolver-back-from-a-full-tunnel.md)). When the process that added the entry dies, macOS removes it.

### What was measured

The owner approved a test on 2026-12-31. It ran on a Mac with macOS 27.3.1, on Wi-Fi, with Tailscale connected and not carrying all traffic. A process added the 0049 entry with no port, so on port 53. A test server answered there and passed other names on.

| Question | Result |
| --- | --- |
| Is the entry asked first? | Yes, within 0.1 s, before Tailscale's servers and the Wi-Fi's |
| Which lookups follow it? | `getaddrinfo`, Network.framework, `curl`, `curl --interface en0`, and `dig`, which reads `/etc/resolv.conf` |
| Which do not? | Lookups tied to `en0`, through Network.framework's `requiredInterface` or `dns-sd -i en0` |
| Do names in Tailscale's own domain still go to Tailscale? | Yes |
| Does the primary network service change? | No |
| What happens when the entry's process is killed? | macOS removes the entry. All DNS state read back equal to the state before the test |
| What if the server on port 53 dies at the same moment? | 108 lookups in the next 6 s each ended within 0.1 s |
| And if only the entry goes? | Lookups left the test server within about 0.1 s |

The timing runs count a lookup as ended when it returned. They do not tell "no such name" from another quick error.

0049 records the same entry coming first with the owner's Cisco full tunnel, on macOS 27.2.

## Decision

**Conduit no longer writes DNS servers into the network settings. While Conduit serves DNS, the helper publishes one temporary entry, and macOS asks it first. When Conduit stops, for any reason, the entry goes and the user's own settings apply again.**

1. **The entry.** It is 0049's: `State:/Network/Service/io.github.srps.Conduit.dns-relay/DNS`, with `127.0.0.1`, an empty match domain and match order 0. It names no port, because `/etc/resolv.conf` cannot carry one. The helper adds it as a temporary value of its own store session.
2. **One entry and one relay, with or without a VPN.** The relay listens on `127.0.0.1:53`. The second relay on port 15353 goes.
3. **When it is published.** While all of these hold:
   - Conduit asked for it, and that process still runs. The helper watches it for exit, as 0049 does.
   - The relay listens over UDP and TCP.
   - Conduit answers its reserved probe name, by 0049's rules: the entry goes after two refusals or three silences in a row, 10 s apart, or 30 s without an answer.
   - No full-tunnel VPN is primary, or one is and 0049's conditions for it hold. Until Conduit has that VPN's servers, the VPN's own DNS stays first, as today.
4. **Where lookups go.** Outside a full tunnel, the relay knows only Conduit. It never sends a lookup to another server, however slow Conduit is. Inside one, 0049's failover to the VPN's servers is unchanged.
5. **A slow Conduit keeps the entry, a hung one loses it.** The forwarder answers the probe name itself, at once, so slow lookups do not count. A Conduit that stops answering even that name loses the entry within about 30 s, and DNS works without it. 0077 left this case out.
6. **Stop and Quit remove the entry.** There is nothing to restore. If the store refuses the removal, the helper closes its session, as in 0049.
7. **The helper keeps no file.** After a restart of the helper or the Mac there is no entry, and DNS works. If Conduit still runs, it notices that its entry is gone and asks again at once.
8. **Conduit checks the result.** After each publication it reads the resolver order, as 0049 item 10 does for a VPN. If another resolver is first, it says so in the status and in an event.
9. **Existing installs are put back once.** When Conduit starts DNS and its journal still holds DNS servers it replaced, it publishes the entry first and then writes those servers back, for every location. A write that fails keeps its record and is tried again at the next start. Until the journal is empty, 0053's rule for a Stop still holds. A service on `127.0.0.1` with no record may be the user's own resolver, so Conduit reports it and leaves it, as today. This step stays for at least two minor releases after the one that ships it.
10. **An older helper gets no fallback to the old way.** Conduit restores the settings, leaves the Mac's DNS alone, and says that **Manage system DNS** needs the helper update.

What this replaces:

- 0077, whole. #591 closes without a merge.
- 0041's recovery of DNS at launch, and 0053's rules for a kept Stop and for uninstalling, except for the settings of item 9.
- 0049's port 15353 and its limit to full tunnels. Its rules for a VPN stand.

The system proxy setting is not part of this. It is still written, journaled and restored, and [#48](https://github.com/srps/Conduit/issues/48) still covers it.

## Alternatives

- **0077: keep the write, and let the relay fall back to the network's servers.** It works, and #591 implements it. It keeps every problem in the Context and adds a file, a copied server list and a second set of listeners. DNS still fails while the helper is down.
- **Keep the write, and let the helper restore the settings when Conduit dies** ([#274](https://github.com/srps/Conduit/issues/274)). The helper would need the earlier servers of every service and location on disk, and one authority for them with Conduit's journal.
- **Point the entry at Conduit's own port, with no relay.** Programs that read `/etc/resolv.conf` would ask port 53 and find nothing. Conduit cannot open port 53 without root.
- **Let the relay ask the network's servers when Conduit is slow.** Rejected in 0077 item 4: the network could answer a proxy's name while Conduit sends credentials to it.
- **Keep the entry while Conduit hangs.** This is what 0077 accepted. Rejected here, because removing the entry is safe and needs no new code. The cost is under Consequences.
- **Keep the old way for an older helper.** Rejected: all the code this removes would stay, for a helper that Settings can update.
- **A DNS proxy system extension.** The documented way, and it could also see lookups tied to an interface. It needs an Apple entitlement, a new signing path and the user's approval. It stays possible later.

## Consequences

For the user:

- DNS works after a crash of Conduit, a crash of the helper, a restart of the Mac, or an uninstall, with nothing to repair.
- System Settings shows the user's own DNS servers while Conduit runs.
- **Lookups tied to one interface skip Conduit** and use that network's servers. VPN clients and Wi-Fi sign-in windows are likely examples; no such app was tested. Whether those lookups reach Conduit today was not measured.
- Conduit comes before any other tool that asks to be first for all names, such as Tailscale with DNS servers of its own. Names in that tool's own domains still go to it. Today such a tool comes before Conduit.
- After the app updates, **Manage system DNS** does nothing until the helper is updated too.

Costs and risks:

- Apple does not document this order. If it changes, lookups skip Conduit and DNS still works. Item 8 reports it.
- When the entry is gone while Conduit runs, the network's servers answer every name, a proxy's name included. That is so for as long as the helper is down or Conduit hangs, and it is how a Mac works with **Manage system DNS** off.
- A hung helper with its entry published still blocks every lookup ([#335](https://github.com/srps/Conduit/issues/335)), as today.
- Conduit relies on one mechanism for all DNS, where the write is a second one today.
- macOS drops an answer it keeps when the server for that name changes. The entry never changes, so an answer from before a VPN connects or disconnects is used until its time is up. Found after the merge ([#599](https://github.com/srps/Conduit/pull/599)).

For the code: the DNS half of the settings journal, its restore at launch, on Stop and per location, and the uninstall check remain only for item 9, and go with it.

## Invariants and verification

- Conduit writes no DNS servers into the network settings. Item 9 only puts back what an older version replaced.
- Whenever the entry exists and the helper responds, its relay runs, and Conduit answered its probe within the last 30 s.
- Outside a full tunnel, no lookup reaches another server through the relay.
- After Conduit or the helper dies, the entry is gone and lookups are answered without either.
- With a full tunnel, 0049's invariants hold unchanged.
- An existing install ends with the servers it had before Conduit, in every location, also when Conduit or the helper dies during that step.

Each needs a unit test and a `pm-sim` scenario. The scenarios of 0077 carry over where the case still exists. The VPN override model gains the entry without a VPN, and its properties must hold with it.

On a real Mac, with an installed build, the owner checks:

- a killed Conduit, a killed helper and a restart of the Mac, with names that exist
- the Cisco full tunnel: connect, disconnect and sleep
- a change between two networks, and a network with servers set by hand
- an upgrade from 0.8.1, with the DNS settings compared before and after
- a lookup tied to an interface, before and after the change

The design is disproved if macOS asks another resolver first on a supported network, or if a lookup hangs after the entry is gone while the network's server answers directly.

## Implementation evidence

- The helper: [`DNSEntryPublisher.swift`](../../Sources/HelperSupport/DNSEntryPublisher.swift) decides when the entry is published, [`DNSEntryExpiry.swift`](../../Sources/HelperSupport/DNSEntryExpiry.swift) bounds the time without an answer, [`DNSEntryAdapters.swift`](../../Sources/ConduitHelper/DNSEntryAdapters.swift) holds it in the store, and [`DNSFailoverRelay.swift`](../../Sources/ProxyKernel/Network/DNSFailoverRelay.swift) is the one relay. One request, `serve-dns` in [`HelperContract.swift`](../../Sources/ConduitShared/HelperContract.swift), starts the relay and asks for the entry. The commands that wrote DNS servers and that armed the VPN override are gone.
- Conduit: [`DNSEntryPolicy.swift`](../../Sources/PlatformMac/DNSEntryPolicy.swift) says what to ask for, [`DNSEntryController.swift`](../../Sources/PlatformMac/DNSEntryController.swift) asks and reports the `dns.entry_*` events, and [`RuntimeHostDNSEntry.swift`](../../Sources/ConduitRuntime/RuntimeHostDNSEntry.swift) asks again after each change and every 30 s.
- Existing installs (item 9): [`ReplacedDNSSettings.swift`](../../Sources/PlatformMac/ReplacedDNSSettings.swift). The code that wrote and repaired DNS settings, `SystemDNSManager` and the second relay are gone.
- The model, [`VPNDNSOverride.tla`](../../formal/vpn-detection/VPNDNSOverride.tla), covers the entry with and without a VPN. It found five faults in the first version of this code. Each is fixed, and has a test and a mutant (see the [verification log](../../formal/CHANGELOG.md)).
- Two independent reviews found thirteen more. Ten are fixed, with tests. Three are left. A resolver of the user's own on port 53 stops the relay from starting, and Conduit reports that failure without naming the service that uses it. The other two are in 0.8.1 as well. After a put-back that fails, a Quit or a crash leaves that service on `127.0.0.1` with no relay until the next start (0053, kept by item 9). When a call to the helper fails just as a VPN disconnects, Conduit keeps that VPN's servers until a call succeeds. One fix needed a choice that item 4 does not spell out. If macOS refuses to remove an entry that should be gone, and no full tunnel is up, the relay asks the network's own servers until the entry is gone. Without that, every lookup would ask a Conduit that has stopped. A server whose reading fails is kept only for the network it came from. While Conduit wants the entry, item 4 holds as written.

| Invariant | Unit tests | `pm-sim` |
| --- | --- | --- |
| No DNS servers written | `RuntimeHostDNSEntryTests.testADNSStartPublishesTheEntryAndWritesNoNetworkSettings` | `dns-entry-without-vpn` |
| A relay and a recent answer behind the entry | `DNSEntryPublisherTests.testWithoutAVPNAHungForwarderLosesTheEntryAfterThreeTicksAndGetsItBack`, `testTheWatchdogRemovesTheKeyAtTheBoundWhileTheLoopIsHeld`, `testARefusedRemovalNobodyCanConfirmStaysPendingUntilAReadShowsTheKeyGone` | `dns-entry-conduit-hung`, `dns-own-key-cleanup-pending` |
| No other server outside a full tunnel | `DNSEntryPublisherTests.testWithoutAVPNOneAskStartsTheRelayAndPublishes`, `testWithoutAVPNARequestAfterALingeringKeyKnowsOnlyConduitAgain` | `dns-entry-without-vpn`, `dns-vpn-override-split-tunnel` |
| Lookups answered behind an entry macOS will not remove | `DNSEntryPublisherTests.testWithoutAVPNALingeringKeyIsServedByTheNetworksOwnServersUntilItIsGone`, `testAnIPv6OnlyNetworksServersAnswerBehindALingeringKey`, `testTheNetworksServersNeverSeeTheNamesOfAVPNWhoseKeyIsUnreadable` | `dns-entry-removal-refused` |
| The VPN's own DNS while Conduit cannot answer for it | `DNSEntryPublisherTests.testAVPNWithoutAUsableServerKeepsItsOwnDNSFirst` | `dns-entry-vpn-without-usable-server` |
| Gone after a death | `HelperDNSEntryTests.testTheOwnersExitLeavesNothingBehind`, `testTheHelpersDeathTakesTheEntryAndAnAskOfTheNextOneBringsItBack`, `RuntimeHostDNSEntryTests.testAHelperThatDiedIsAskedAgainAtOnce` | `dns-entry-conduit-gone`, `dns-own-key-helper-dies` |
| 0049 under a full tunnel | [`DNSEntryPublisherTests.swift`](../../Tests/ConduitTests/DNSEntryPublisherTests.swift), [`RuntimeHostDNSEntryTests.swift`](../../Tests/ConduitTests/RuntimeHostDNSEntryTests.swift) | the `dns-own-key-*` and `dns-vpn-override-*` scenarios |
| Existing installs get their servers back | [`ReplacedDNSSettingsTests.swift`](../../Tests/ConduitTests/ReplacedDNSSettingsTests.swift), `RuntimeHostDNSEntryTests.testARefusedRestoreIsTriedAgainAtTheNextDNSStart` | `dns-entry-puts-servers-back` |

The scenarios are in [`DNSEntryScenarios.swift`](../../Sources/pm-sim/DNSEntryScenarios.swift) and [`DNSEntryWithoutVPNScenarios.swift`](../../Sources/pm-sim/DNSEntryWithoutVPNScenarios.swift).

A kept answer, found on a real VPN after the merge ([#599](https://github.com/srps/Conduit/pull/599)): a proxy's name asked 22 ms before the VPN's servers were in use stayed "no such name" in macOS, and Conduit stayed in direct mode until the owner cleared macOS's cache by hand. The forwarder now cuts the time of a public "no such name" to 5 s (`DNSForwarderHealthTests.testAPublicNXDOMAINHasAShortTTL`, `pm-sim dns-name-missed-before-vpn-servers`). macOS has its own minimum: Apple's published mDNSResponder source takes at least 60 s for a negative answer and adds a margin, 77 s in all, and a Mac on 27.3.1 kept one that said 30 s for between 70 and 80 s. Every other answer from before a connect or a disconnect still keeps its own time. Clearing macOS's cache needs root.

Does not prove: anything else about an installed build. The unit tests and `pm-sim` use a stand-in for macOS's store and settings. The test on a real Mac used a stand-in server, one Mac and one network. The owner's checks above are open.

## Open questions

None. On 2026-12-31 the owner accepted one exception to item 4 (#593): behind an entry that macOS refuses to remove, the relay may ask the network's own servers until the entry is gone. The owner kept the fallback of item 5, and asked for a decision of its own on how Conduit looks up a proxy's address while the network's DNS answers for the Mac.

The owner accepted three choices by name: lookups tied to an interface skip Conduit, a hung Conduit loses the entry (item 5), and with an older helper Conduit leaves the Mac's DNS alone (item 10).
