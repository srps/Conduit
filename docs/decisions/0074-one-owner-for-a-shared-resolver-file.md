# 0074: A shared resolver file is the intercept's while DNS serves it

- Date: 2026-12-30
- Decision: accepted (owner, 2026-12-30, #572)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

`/etc/resolver/<domain>` holds one file for each domain. Two parts of Conduit write there. A split-DNS entry names the VPN's servers, and its file belongs to the running proxy while the VPN is connected. An intercept rule names Conduit's forwarder, and its file belongs to the DNS module while the forwarder and the transparent proxy listen.

The two did not know about each other (#450):

- A Stop of the proxy alone removed the intercept files that DNS still served.
- An entry edited while only DNS ran was written, although no proxy was running.
- When an entry and a rule named the same domain, each removed or overwrote the other's file. A VPN drop took the intercept's file, and a DNS Stop took the entry's.

The configuration accepts a domain in both places, and the two features are useful together: intercept the domain while DNS runs, and resolve it over the VPN otherwise.

## Decision

- While DNS serves an intercept rule, the rule holds the domain's file. Otherwise the file is the split-DNS entry's, under the entry's own conditions.
- The holder is recorded only after its write succeeds. When the intercept ends, the entry's file is written in its place, or the file is removed if no entry is wanted then.
- A VPN change, a proxy Start and a repair leave a file that an intercept holds. A Stop of the proxy alone keeps the intercept files. A Stop of both modules removes every file.
- Entry files are written only for a running proxy, on a configuration change as on every other path.
- Domains compare without case.
- A change of holder emits `platform.resolver_owner_changed`. When a DNS Stop cannot give a file back to its entry, the split-DNS repair writes it once the helper answers.

## Alternatives

- **Refuse a configuration that names one domain twice.** Rejected: it breaks configurations that load today, and it removes a useful combination.
- **Let the entry win.** Rejected: an enabled intercept rule would silently do nothing whenever the VPN is connected.
- **Record the holder in the journal.** Not needed: after a crash nothing is served, so the next start writes entries and sweeps intercept files from the configuration, as before.

## Consequences

- With DNS running, a shared domain resolves through the intercept, and its entry's servers are not asked by the system resolver.
- The state is in memory, in `DNSManager`, under the lock its operations already share.

## Invariants and verification

- Each resolver file matches its holder after a reload, a VPN change, a Stop of either module and a Start of either: `pm-sim dns-resolver-owners`, and the "One file, two owners" tests in `DNSManagerOwnershipTests`.
- An edit under DNS alone writes no entry: `DaemonRuntimeHostTests.testAnEntryEditedWhileOnlyDNSRunsIsNotWritten`.
- A refused return is retried: `DaemonRuntimeHostTests.testARefusedReturnToTheEntryIsRetriedOnceTheHelperAnswers`.

The design is disproved by a file that names the forwarder after DNS stopped with the helper answering, or by a served intercept with no file.

## Implementation evidence

- [`DNSManager.swift`](../../Sources/PlatformMac/DNSManager.swift): `ResolverFileOwners`. [`RuntimeHost.swift`](../../Sources/ConduitRuntime/RuntimeHost.swift): `reapplyConfigDrivenSurfaces`. [`RuntimeHostLifecycle.swift`](../../Sources/ConduitRuntime/RuntimeHostLifecycle.swift): `tearDownDNS`, `tearDownProxy`.
- [`DNSPublicationScenarios.swift`](../../Sources/pm-sim/DNSPublicationScenarios.swift), [`DNSManagerOwnershipTests.swift`](../../Tests/ConduitTests/DNSManagerOwnershipTests.swift), [`DaemonRuntimeHostTests.swift`](../../Tests/ConduitTests/DaemonRuntimeHostTests.swift).

Does not prove: which file the system resolver reads on a real Mac while a holder changes.

## Open questions

None.
