# 0073: The DNS relay follows the forwarder to a new port

- Date: 2026-12-30
- Decision: accepted (owner, 2026-12-30, #572)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

[0053](0053-keep-dns-serving-while-a-service-uses-it.md) tried to point the helper's relay at the forwarder's new port after a reload, and reverted it. It recorded a port change under **Manage system DNS** as a known limit: services stay on `127.0.0.1`, the relay forwards to the old port, and the health probe restarts it there. Every lookup on the Mac then fails until DNS is stopped and started (#451).

0053 gave two reasons. The relay's target had to be tracked apart from the journal, for a relay kept for a service the journal has no record of. A target generation had to be checked against health readings delivered late. It left both to a DNS-ownership redesign, which has not been recorded.

`SystemDNSManager` has since gained the target of the last relay start, for its log line. The health timer runs exactly while the relay is wanted, which includes a kept Stop and a kept switch-off.

## Decision

- After a DNS edit that leaves the forwarder on another port, the host starts the relay at the bound port, before it writes resolver files. It does so while the health timer is armed, whether or not the journal has a record.
- The host emits `dns.relay_retargeted` first. A refused start is reported as a failed system DNS apply, and the next failed health reading tries again.
- The health timer holds no port. A restart uses the port the forwarder is bound to when the reading lands.
- Each arming of the timer has a generation. A reading or a restart result from an earlier arming changes nothing. Turning **Manage system DNS** off and on takes no lifecycle lane, so the lane's token alone cannot tell the two apart.
- Intercept resolver files name the bound port, not the configured one.

This replaces the "Point the relay at the forwarder's new port after a reload" alternative of 0053 and the first half of its port-change limit. The rest of 0053 stands.

## Alternatives

- **Wait for the DNS-ownership redesign.** Rejected: an edit to the port or to a DoH provider can take down every lookup on the Mac today.
- **Stop and start the DNS module on a port change.** Rejected: it restores and rewrites every service's DNS servers for a change none of them can see.
- **Let the next failed health reading move the relay.** Rejected: lookups fail for up to 30 seconds. It stays as the retry.

## Consequences

- A port edit interrupts lookups only for the rebind and one helper call.
- An edit that moves the relay returns once the move is done. The move waits behind any helper call already on `platformWork`, such as an arm of the VPN resolver override, as an edit's resolver-file writes already do.
- The helper restarts its `:53` relay on a new target, so lookups in flight at that moment are lost and retried by the client.

Known limits:

- When another process holds the new port, the forwarder goes back to the port it had, so the relay's target stays valid, and DNS shows a notice. If that port was taken during the rebind too, the forwarder is down and there is no port to follow.
- A relay kept only for a service the journal has no record of follows a port edit, but the health probe still does not restart it (0053).

## Invariants and verification

- While DNS is managed and the forwarder runs, the relay's target is the forwarder's bound port after every reload and every health restart: `RuntimeHostDNSHealthTests.testTheRelayFollowsTheForwarderToANewPort`, `testARefusedRelayMoveIsRetriedByTheHealthTimer` and `pm-sim dns-port-follows-forwarder`.
- An edit onto a port another process holds leaves the forwarder and the relay on the old one: `pm-sim dns-port-taken`.
- A reading asked for before **Manage system DNS** went off and on restarts nothing: `pm-sim dns-port-follows-forwarder`.
- An intercept resolver file names the bound port: `DNSManagerVPNGatingTests.testApplyInterceptFilesWritesTheForwarderAddress` and `pm-sim dns-port-follows-forwarder`, which runs on configured port 0.
- A start sent to a relay that already runs breaks no property of the VPN override model: `AppRestartRelay` in `VPNDNSOverride.tla`.

The design is disproved by a running forwarder with a relay whose last successful start named another port once the reload has returned.

## Implementation evidence

[0082](0082-one-temporary-dns-entry.md) replaced the relay start, its event and the health timer: after a DNS edit the host asks for the entry again, with the port the forwarder is bound to, in [`RuntimeHostDNSEntry.swift`](../../Sources/ConduitRuntime/RuntimeHostDNSEntry.swift). `RuntimeHostDNSEntryTests` and `pm-sim dns-port-follows-forwarder` check the same rule. The resolver-file part is unchanged. Links below to removed files go to the code before 0082.

- [`RuntimeHost.swift`](../../Sources/ConduitRuntime/RuntimeHost.swift): `followForwarderWithRelay`, `startDNSHealthTimer`, `handleDNSHealthResult`.
- [`SystemDNSManager.swift`](https://github.com/srps/Conduit/blob/9e1d9022/Sources/PlatformMac/SystemDNSManager.swift): `startedRelayTarget`. [`DNSManager.swift`](../../Sources/PlatformMac/DNSManager.swift): `refreshInterceptFiles`.
- [`DNSPublicationScenarios.swift`](../../Sources/pm-sim/DNSPublicationScenarios.swift), [`RuntimeHostDNSHealthTests.swift`](https://github.com/srps/Conduit/blob/9e1d9022/Tests/ConduitTests/RuntimeHostDNSHealthTests.swift).

Does not prove: a port edit on an installed build with the real helper, which binds port 53.

## Open questions

None.
