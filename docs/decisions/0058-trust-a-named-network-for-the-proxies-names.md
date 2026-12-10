# 0058: Trust a named network to answer for the proxies' names

- Date: 2026-12-10
- Decision: proposed
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

The owner chose the design in [#364](https://github.com/srps/Conduit/issues/364): a network fingerprint the user or an administrator names, checked before the proxies' names are asked of the network's own DNS server. The real office-network check is pending, in #364.

## Context

Decision 0050 asks the network's own DNS server for a name when DoH is silent and no internal server can be asked. Its item 8 never asks that server for a credential host: an upstream proxy's host, a `PROXY` host a PAC answer named, or the PAC URL's host, nor any of them with a search domain appended. That answer is unauthenticated plaintext, and Conduit sends `Proxy-Authorization` and answers NTLM challenges at the address an upstream's name resolves to.

Observed on a company LAN without the VPN: direct egress is blocked, so DoH is silent. The network's DNS server knows the proxies' and the PAC file's names, and the user's config has no split-DNS entry for the company's domain. Item 8 refuses those names, so the PAC does not load and every upstream fails its probe. Conduit is unusable on the network where it should work best. Decision 0051 covers the same names on a full tunnel, through the pushed servers. With no tunnel there are no pushed servers.

The one explicit way 0050 offers, a split-DNS entry for the company's domain, trusts the named server on every network and also makes it the first server for public names everywhere. It does not cover a proxy or PAC host outside that domain.

### What the owner wants

These goals bind this record. A later change that breaks one needs a new decision record.

1. **Works on the company network without the VPN, out of the box** wherever the existing configuration allows: an administrator's profile, or one click by the user.
2. **Administrators configure it centrally** through MDM (for example Jamf Pro), with no step for the user.
3. **Automatic detection only where the trust signal is authenticated**: an entry an MDM profile forces, or a passing pinned HTTPS probe (item 9).
4. **Never trusts silently.** An unverified network is not trusted until a person says so (item 11: a one-click prompt).
5. **Outside a trusted network, item 8 of 0050 protects as strongly as before.**

## Decision

1. **A trusted network.** `dns.trustedNetworks` (flat `dnsTrustedNetworks`) lists up to 16 entries: `id`, `name`, `enabled`, `dnsServers` (1 to 4 IP literals, not loopback, unique) `domains` (0 to 8 valid domain names, lowercase, no trailing dot, unique; `*.x` stands for any name under `x`) and an optional `httpsProbe` (item 9). A missing key reads as an empty list. The bounds are decision 0046's, in [`DomainResourceLimits.swift`](../../Sources/ConduitShared/DomainResourceLimits.swift), and one validator, `TrustedNetwork.problem`, serves the config file, the profile reader and Settings. A bad entry is reported and never used; it does not stop the proxy.
2. **The network's fingerprint.** The network reader already reads the primary service's DNS servers (0050). It also reads the service's `DomainName` and then its `SearchDomains`, validated, lowercased, deduped and capped at 8.
3. **The match.** An entry matches when it is enabled, the network reports at least one server, every server the network reports is among the entry's (an imported entry that names no server skips this), and the entry lists no domain or the network reports one of them. So an entry that names both servers and domains needs both, as Cisco Secure Client does. The first trusted match wins: an entry with a probe trusts only once its probe passed (item 9), and an imported entry with no pin never trusts (item 10). Profile entries come first, then Cisco's, then the user's. The function is pure, in [`TrustedNetwork.swift`](../../Sources/ProxyKernel/Models/TrustedNetwork.swift) (`TrustedNetworks.evaluate`).
4. **The lookup.** While a trusted network matches and no pushed servers are in use, a credential host (the item-8 set, search-expanded forms included) under no split-DNS rule is asked of the matched network's servers first, as 0051 asks pushed servers: every server, each with the internal-domain timeout, within the stage budget, behind the shared circuit breaker, first reply wins including NXDOMAIN, total silence answers SERVFAIL, never DoH, never cached. With pushed servers in use, 0051 applies unchanged. Untrusted, item 8 refuses as before; its refusal now says how to fix it: trust the network under Settings > DNS > Trusted networks.
5. **Events.** `dns.trusted_network_changed` (`network=` the entry's name as one token, or `none`; `source=managed|cisco|user|none`; `servers=` and `domains=` counts) and `dns.proxy_host_via_trusted_network` (`name=`, `network=`, `servers=`, `outcome=answered|silent|not_asked`, `suppressed=`), one per outcome per minute. Never an address. [`events.md`](../events.md) catalogues both.
6. **Settings and the snapshot.** The runtime snapshot and the control protocol carry the fingerprint (capped as the reader caps it) and the matched entry by id and source, never its name. Settings > DNS lists the profile's entries read-only, labelled "Managed by your organization", and the user's entries with name, servers, domains, an enable switch and remove. It marks the entry that matches now. **Trust Current Network** adds an entry prefilled from the live fingerprint, named for its first domain or else `Network <first server>`, and is disabled when there is no fingerprint.
7. **MDM.** A configuration profile for the preferences domain `io.github.srps.Conduit` can force `TrustedNetworks`, an array of dictionaries with `Name`, `DNSServers`, optional `Domains`, optional `Enabled` (default true) and optional `HTTPSProbe` (`Host`, `Port` default 443, `CertificateSHA256` a string or 1 to 4 strings), `AllowUserTrustedNetworks` (default true) and `ImportCiscoTrustedNetworks` (item 10). Only forced values count, so a value written with `defaults write` is not taken for the organization's. Each entry passes the same validator; a bad entry is dropped and counted, and the list is capped at 16. The host reads the profile when the network observer starts and with each network reading. Profile entries are never written to `config.json`. With `AllowUserTrustedNetworks` false the user's entries are ignored and Settings disables adding them, with the reason. `config.managed_trusted_networks` reports `count=`, `dropped=` and `user_entries=allowed|ignored`. A sample profile and a Jamf Pro schema are in [`docs/mdm`](../mdm/README.md).
8. **Diagnostics.** `scripts/probe-network.sh` prints the network's fingerprint, read-only, without sudo.
9. **Pinned HTTPS probe.** Any entry may name `httpsProbe {host, port (default 443), certificateSHA256 [1...4]}`, each pin the lowercase hex SHA-256 of the leaf certificate's DER. Such an entry is trusted only when its fingerprint matches and the probe passed on this network. The probe is a direct TLS handshake, never through a proxy: an IP literal is used as is, a name is resolved through the network's own DNS servers (A records). It compares the leaf's hash with the pins, ignores the chain's trust, sends no HTTP request and gives up after 3 s. It runs when the entry first matches and again after each network change; the outcome is held until the network changes, and a late outcome is dropped. It lives in PlatformMac (`SystemTrustedNetworkProbe`, Network.framework with a `sec_protocol` verify block) behind `TrustedNetworkProbing`, so the kernel imports neither Network nor Security. Event `network.trust_probe` (`network=`, `outcome=passed|pin_mismatch|unreachable|timeout`), never an address or a hash. While a probe runs, the prompt (item 11) waits.
10. **Cisco Secure Client import.** With `dns.importCiscoTrustedNetworks` (flat `dnsImportCiscoTrustedNetworks`, default true; a profile's `ImportCiscoTrustedNetworks` wins) the host reads the `*.xml` profiles in `/opt/cisco/secureclient/vpn/profile/` and the legacy `/opt/cisco/anyconnect/profile/`, at most 8 files of at most 1 MiB, with `XMLParser` behind `CiscoProfileDirectoryReading`. From `AutomaticVPNPolicy` it takes `TrustedDNSDomains` and `TrustedDNSServers` (comma-separated) and the first `TrustedHttpsServer` (`Address`, `Port`, `CertificateHash`) as the probe; further hashes for the same server become extra pins. Each profile with a setting becomes one read-only entry, shown as "From Cisco Secure Client (<file name>)". The validator accepts an imported entry with no server when it names a domain. An imported entry with a pin is trusted once its probe passes; without one it is never trusted and only adds "Cisco Secure Client marks this network as trusted" to the prompt. The files are read at the observer's start and with each network reading, and parsed again only when the listing's modification times change. `config.cisco_trusted_networks` reports `profiles=`, `entries=`, `dropped=`.
11. **One-click prompt.** When item 8 refuses a credential host on a network that has a fingerprint, matches no trusted entry, runs no probe, and allows the user's entries, the forwarder sends one test query for that name to the network's server, at most once per network change. The answer is never cached and never sent to a client. If it is NOERROR with an address, the snapshot marks the network `suggested`, and the popover and a notification ask "This network's DNS knows your proxies. Trust it?" with Trust (adds a user entry from the live fingerprint), Not now (until the next network change, in the app) and Never for this network (kept in `dns.dismissedNetworks`, at most 16, so the runtime suppresses the test; Settings > DNS has Forget Dismissed Networks). `dns.trusted_network_suggested` reports `servers=`, `domains=`, `cisco=matched|none` and `outcome=shown|no_answer|dismissed|suppressed`.

## Alternatives

- **A. A network fingerprint the user or an administrator names (chosen).** It works where the existing failure happens, without new infrastructure, and keeps item 8 everywhere else.
- **B. Kerberos only on the network's answer.** Rejected as the sole fix: a Kerberos ticket is encrypted for the real proxy, but Conduit's negotiated mode can fall back to NTLM when no ticket is available, and that response is exposed to a spoofed address. It stays an open question as an extra condition.
- **C. Pin the last good addresses.** Rejected: stale after any proxy move, and the first use on a new machine still fails.
- **D. IP literals for the upstreams.** Rejected: it does not cover the PAC host or the `PROXY` hosts a PAC names, and breaks when the proxies move.
- **E. macOS network locations.** Rejected: a location is the user's own configuration choice, not a statement about the network, the same rule as #114. A location condition stays an open question through #114.
- **Trusted Network Detection elsewhere.** Cisco Secure Client matches DNS domain and servers and can pin an HTTPS server's certificate. Zscaler Client Connector and Palo Alto GlobalProtect use similar DNS-server or reachable-host checks, often with a certificate or internal host. Apple VPN On Demand matches DNS domain, server and SSID. Intune configures a DNS-suffix condition. All of them treat DNS-only detection as spoofable and add a certificate check where it matters, which items 9 and 10 follow.
- **Verify through VPN history.** Rejected: that the VPN once pushed these servers does not show that this network is the company's.
- **802.1X Wi-Fi detection.** Rejected: it does not cover wired networks or networks without 802.1X, and reading it needs entitlements Conduit does not hold.

## Consequences

- On a trusted network without the VPN, the PAC and the upstreams' names resolve through the network's DNS servers, so routing and the PAC recover where 0050 left them refused.
- **Residual risk.** A DNS-only fingerprint can be copied: a hostile network that reports the same DNS servers and domains is trusted too by an entry with no probe, and could answer the proxies' names and collect an NTLMv2 response or Basic credentials. Settings says so. Kerberos is not exposed. The pinned probe (item 9) closes this gap for entries that use it: a copy would also need the pinned server's private key. The prompt (item 11) creates entries without a probe; the user adds one in Settings.
- The prompt's test query sends one credential host's name to an untrusted network's server, once per network change. The name, not a credential, leaves the machine, and the answer is discarded.
- Trust and Never edit the DNS settings, so the forwarder restarts, as for any DNS edit.
- An administrator can roll the fix out without the user's involvement, and can stop users from trusting networks of their own.
- Server addresses are compared as written; an IPv6 address the network reports in another spelling does not match.
- The control snapshot grows by at most 4 servers and 8 domains.

## Invariants and verification

- Untrusted, no credential host is ever asked of the network's server (0050 item 8). A network with an extra server, or with none of an entry's domains, does not match. The table and forwarder tests below check both.
- No event carries a server address, a probe host's address or a pin.
- An entry with a probe never trusts before its probe passed on the current network. An imported entry with no pin never trusts.
- The prompt's test answer never reaches a client or the cache, and at most one test runs per network change.
- A bad profile entry never stops the proxy and never matches.
- The failure that would disprove the design: a credential host answered from a network that matches no enabled entry.

The real-network check is [`scripts/validate-trusted-network.sh`](../../scripts/validate-trusted-network.sh), pending on an office network.

## Implementation evidence

- Config, bounds and validator: [`TrustedNetwork.swift`](../../Sources/ProxyKernel/Models/TrustedNetwork.swift), [`ConfigValidation.swift`](../../Sources/ProxyKernel/Models/ConfigValidation.swift), [`TrustedNetworkTests.swift`](../../Tests/ConduitTests/TrustedNetworkTests.swift) (validator, match table, round trip, ceiling).
- Reading: [`PushedResolver.swift`](../../Sources/PlatformMac/PushedResolver.swift) (`networkDomains`), [`NetworkResolverParseTests.swift`](../../Tests/ConduitTests/NetworkResolverParseTests.swift).
- Lookup and events: [`LocalDNSForwarder.swift`](../../Sources/ProxyKernel/Network/LocalDNSForwarder.swift) (`trustedNetworkRoute`, `reportProxyHostViaTrustedNetwork`), [`ProxyOrchestrator.swift`](../../Sources/ProxyKernel/Proxy/ProxyOrchestrator.swift) (`evaluateNetworkTrust`), [`DNSForwarderNetworkResolverTests.swift`](../../Tests/ConduitTests/DNSForwarderNetworkResolverTests.swift).
- MDM: [`ManagedTrustedNetworksReader.swift`](../../Sources/PlatformMac/ManagedTrustedNetworksReader.swift), [`ManagedTrustedNetworksReaderTests.swift`](../../Tests/ConduitTests/ManagedTrustedNetworksReaderTests.swift), [`RuntimeHostSplitDNSTests.swift`](../../Tests/ConduitTests/RuntimeHostSplitDNSTests.swift).
- Snapshot and Settings: [`ControlNetworkTrustTests.swift`](../../Tests/ConduitTests/ControlNetworkTrustTests.swift), [`DNSSettingsView.swift`](../../Sources/Conduit/Views/Settings/DNSSettingsView.swift).
- Probe (item 9): [`NetworkTrustCoordinator.swift`](../../Sources/ProxyKernel/Proxy/NetworkTrustCoordinator.swift), [`TrustedNetworkHTTPSProbe.swift`](../../Sources/PlatformMac/TrustedNetworkHTTPSProbe.swift), `FakeTrustedNetworkProbe` in [`PlatformFakes.swift`](../../Sources/PlatformMac/PlatformFakes.swift), [`TrustedNetworkDetectionTests.swift`](../../Tests/ConduitTests/TrustedNetworkDetectionTests.swift) (validator, pass, mismatch, timeout, unreachable, late outcome dropped, held per network, the system probe against loopback sockets).
- Cisco import (item 10): [`CiscoTrustedNetworks.swift`](../../Sources/PlatformMac/CiscoTrustedNetworks.swift), [`RuntimeHostSplitDNSDetection.swift`](../../Sources/ConduitRuntime/RuntimeHostSplitDNSDetection.swift) (`applyTrustedNetworkSources`), [`CiscoTrustedNetworksTests.swift`](../../Tests/ConduitTests/CiscoTrustedNetworksTests.swift) (a placeholder profile, wildcards, missing fields, oversize and invalid files dropped, the 8-file cap, the modification-time cache, both criteria, the profile switch), merge order in `TrustedNetworkDetectionModelTests`.
- Prompt (item 11): `testWhetherTheNetworkKnows` in [`LocalDNSForwarder.swift`](../../Sources/ProxyKernel/Network/LocalDNSForwarder.swift), `TrustSuggestionGate` in `NetworkTrustCoordinator.swift`, [`TrustedNetworkPromptNotice.swift`](../../Sources/Conduit/Views/TrustedNetworkPromptNotice.swift), [`AppState.swift`](../../Sources/Conduit/App/AppState.swift) (`trustPrompt`), [`DNSForwarderNetworkResolverTests.swift`](../../Tests/ConduitTests/DNSForwarderNetworkResolverTests.swift) (one test query, its answer reaches no client and no cache, no answer, suppressed), `NetworkTrustCoordinatorTests` (once per network change, Never, `AllowUserTrustedNetworks` false, Trust).
- Scenario: `dns-proxy-names-via-trusted-network` in [`TrustedNetworkScenarios.swift`](../../Sources/pm-sim/TrustedNetworkScenarios.swift): untrusted refused and tested once, offered, trusted by the user's and then the profile's entry resolved, another network tested, dismissed with Never and then suppressed, a pinned profile entry untrusted on a mismatch and trusted once its probe passes.

Does not prove: behaviour on a real office network, a real pinned server's handshake (the pass and mismatch paths run through the fake), real Cisco Secure Client profiles, the notification and popover on screen, that macOS reports the office's servers and domains as the fingerprint expects, that an MDM profile arrives as forced values, or the end-to-end CONNECT by name: the simulator's upstream dial uses the system resolver, so the scenario checks that the answered address reaches the upstream.

## Open questions

- Whether a network location should be an extra condition, through #114.
- Whether a trusted network should offer a Kerberos-only option that refuses NTLM and Basic on its answers.
- Whether Trust from the prompt should offer to add a probe when a Cisco profile names one.
