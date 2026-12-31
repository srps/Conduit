# 0077: DNS keeps answering after Conduit dies

- Date: 2026-12-30
- Decision: accepted (owner, 2026-12-30, #584)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

## Context

With **Manage system DNS** on, each network service names `127.0.0.1` as its DNS server. The helper's relay answers on port 53 there and forwards to Conduit. If Conduit crashes or is killed, the helper and its relay stay up, but the relay forwards to nothing. Every lookup on the Mac fails until Conduit starts again and repairs the settings ([0041](0041-dns-recovery-from-helper-relay-witness.md)).

[#274](https://github.com/srps/Conduit/issues/274) asks the helper to restore the earlier DNS servers when its owner dies. It leaves three choices open: the timing, whether the helper may hold those servers although [0002](0002-daemon-first-ownership.md) keeps it narrow, and how this fits the leases of [#48](https://github.com/srps/Conduit/issues/48) and the writer rule of [0017](0017-exclusive-state-directory-writer.md).

The owner added a requirement on 2026-12-30: the helper and the daemon need to be durable. For DNS, that means a crash or a restart of either one, or of the Mac, must not leave lookups failing.

Three facts found in the code bear on this:

- The helper can already watch a process for exit, and does so for the VPN override ([0049](0049-take-the-default-resolver-back-from-a-full-tunnel.md)).
- It already has a relay that sends lookups to other servers when Conduit is gone, over UDP and TCP, with fixed bounds. It serves only the VPN override, on port 15353.
- macOS keeps the network's own DNS servers in `State:/Network/Service/<id>/DNS`, apart from the `127.0.0.1` that Conduit writes to `Setup:`. The forwarder already uses that source ([0050](0050-ask-the-network-resolver-when-doh-is-silent.md)).

## Decision

When Conduit dies, the relay on port 53 sends lookups to the network's own DNS servers. The helper changes no setting.

1. **The trigger is the owner's exit.** The helper watches the process that started the relay and switches when the kernel reports its exit. There is no lease, renewal or timeout. If the helper cannot watch the process, the relay works as it does today and the helper logs why.
2. **The servers are read live.** The relay uses the servers of the primary network service, and follows a network change. Loopback addresses are never used.
3. **Manual DNS servers are the exception.** A service with a fixed DNS server and no DHCP has nothing in `State:`. For it, Conduit passes its recorded servers when it starts the relay. The helper keeps at most 4, checked as IP addresses. The owner agreed on 2026-12-30 to this and to the file of item 7.
4. **A slow Conduit is not a dead one.** While the owner lives, every lookup goes to Conduit, however slow. Otherwise the network could answer for a proxy's name while Conduit still sends credentials to it, which 0050 item 8 forbids.
5. **The next start takes over.** A new `start-dns-relay` returns the relay to Conduit. Launch recovery is unchanged: the helper still reports the dead target as `refused`, so recovery restores the recorded servers as it does today.
6. **The relay never answers Conduit's reserved probe name while the owner is gone.** 0041 kept an orphaned relay from answering because the older port 53 probe reads any reply as a live session. This replaces only that sentence of 0041.

7. **A restart keeps the fallback.** When the relay starts, the helper writes a small root-only file with the relay's port and the manual servers of item 3. `stop-dns-relay` removes it. launchd starts the helper at boot and after a crash. If the file is there, the helper starts the relay in the fallback at once. Uninstalling the helper removes the file.

This settles the open choices of #274. No timing is needed. The helper holds at most a few addresses, in memory and in that file. No lease is needed for DNS, because nothing is written. The helper touches neither the network preferences nor Conduit's journal, so 0017 is unaffected. #48 still needs leases for the system proxy setting.

How this meets the durability requirement:

| What fails | Lookups | What brings Conduit back |
| --- | --- | --- |
| Conduit, in the app today | The relay's fallback, as soon as it sees the exit | The user, or the next login if **Launch at login** is on |
| The daemon, once it runs production | The same | launchd restarts it after a crash (0002) |
| The helper | Down until launchd restarts it. It then resumes the fallback, or Conduit's health check starts the relay again | Not affected |
| The Mac | The fallback from the helper's start at boot | As for the first two rows |

The daemon does not serve the machine yet. Moving production to it is Stage 6 of the roadmap and is not part of this decision.

## Alternatives

- **Restore the earlier servers when the owner dies, as #274 describes.** It has one real advantage: the Mac no longer depends on the helper, so DNS also survives a helper that is removed or cannot start. It costs more. The helper must store the earlier servers for every service and location on disk, compare before each write, and share that record with Conduit's journal. That needs the authority design of #48 first. It also changes settings with no app running to report a failure.
- **Fall back without the file of item 7.** The first version of this proposal. Rejected: after a restart of the Mac or of the helper, DNS would be down until Conduit ran.
- **Point each service at `127.0.0.1` and at the network's server.** Rejected: macOS may ask either one while Conduit is healthy, so names could skip Conduit's rules.
- **Lease with a 30 s limit, renewed every 10 s.** Rejected for DNS: it leaves up to 30 s without lookups, and a Mac that sleeps or stalls can lose a healthy lease.
- **Fail over whenever Conduit is slow, as the VPN relay does.** Rejected here for the reason in item 4.
- **Do nothing.** DNS stays down until Conduit starts again.

## Consequences

- After a crash, lookups work again as soon as the helper sees the exit. Conduit's proxy is still down, so this helps only traffic that can go direct.
- Lookups after a crash are plaintext to the network's server, as on a Mac without Conduit.
- The answers the system cached during the gap can outlast it, a proxy's name included. A restore would have the same effect.
- The helper must be updated for this to work. An older helper behaves as today.

Known limits:

- A helper that is deleted by hand or cannot start leaves DNS down until Conduit starts, as today.
- Names with a DNS intercept file stay down during the gap. That file names Conduit's own port, not the relay.
- A hung Conduit is not covered. A hung helper is [#335](https://github.com/srps/Conduit/issues/335).

## Invariants and verification

- With the owner gone, a lookup through port 53 is answered by the network's server over UDP and TCP.
- While the owner lives, no lookup reaches the network's server through the relay, even when Conduit does not answer.
- The next launch restores the recorded servers, with the failover active.
- A helper that restarts during the gap, or at boot, answers without Conduit. After a normal Stop or Quit it starts no relay.
- A second Conduit that takes over the relay is not affected by the first one's exit.

Each needs a unit test and a `pm-sim` scenario. The VPN override model covers the relay's start and stop, so it needs a check too. One owner check on a real Mac remains: end a development owner process and measure the gap. It must not use the serving Conduit.

The design is disproved if a lookup on port 53 hangs after the exit while the network's server answers directly, or if launch recovery stops restoring the settings.

## Implementation evidence

- [`DNSRelayKeeper`](../../Sources/HelperSupport/DNSRelayKeeper.swift) is the policy: who has the relay, when the fallback starts, which servers it uses, and what a restarted helper does (items 1 to 5 and 7).
- [`SystemDNSRelay`](../../Sources/ProxyKernel/Network/SystemDNSRelay.swift) owns port 53. The listeners that serve Conduit are given no server at all, so a lookup cannot reach the network while Conduit lives (item 4). The fallback has listeners of its own, and only one of the two pairs is open at a time.
- The fallback is the VPN override's relay ([0049](0049-take-the-default-resolver-back-from-a-full-tunnel.md)) with one addition: it drops lookups for the reserved probe name (item 6).
- [`DNSRelayRecordFile`](../../Sources/HelperSupport/DNSRelayRecord.swift) is the file of item 7, `dns-relay.json` beside the helper's caller pin. [`RootOwnedFile`](../../Sources/ConduitShared/RootOwnedFile.swift) reads and writes it, and refuses one that anyone but root could have changed. [`uninstall-helper.sh`](../../uninstall-helper.sh) removes it.
- The file also holds the process ID and start time of the Conduit that started the relay, which item 7 does not list. A helper can restart while Conduit runs. Without them it would send lookups to the network although Conduit lives, against item 4. With them it goes back to Conduit.
- The manual servers of item 3 come from the active location. The primary service's are first, so the servers of an unplugged service cannot use up the four places. Conduit sends the list again after each network change. After a crash the list no longer changes, so a move from one service with manual servers to another can leave DNS down until Conduit starts.
- When a helper restarts under a running Conduit, it also starts the VPN override's relay again. Conduit's health check finds port 53 answering and would no longer ask for it.

Evidence:

- [`pm-sim dns-after-crash`](../../Sources/pm-sim/DNSAfterCrashScenarios.swift) and its three companions (`-restarts`, `-networks`, `-next-launch`) cover each invariant above. They use the real relay and policy, real sockets on free ports, and real processes killed with `SIGKILL` and watched through the kernel. In a run on 2026-12-31 the first answer came about 1 ms after the kill. The network settings and the helper's file are fakes there.
- [`DNSRelayKeeperTests`](../../Tests/ConduitTests/DNSRelayKeeperTests.swift) cover the policy, the file and the watch, failures included. `SystemDNSRelayTests` in [`DNSFailoverRelayTests`](../../Tests/ConduitTests/DNSFailoverRelayTests.swift) cover the two routes over UDP and TCP.
- [`VPNDNSOverride.tla`](../../formal/vpn-detection/VPNDNSOverride.tla) now has the helper's restart under a Conduit that still runs. Every property holds at full bounds, and every mutant is caught.

Does not prove: the installed helper on a real Mac, on port 53, with launchd and macOS's own resolver. That is the owner check above.

## Open questions

None.
