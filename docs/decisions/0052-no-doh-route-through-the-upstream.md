# 0052: No DoH route through the upstream; a full tunnel that drops direct DoH is covered only where its resolvers answer public names

- Date: 2026-11-27
- Decision: accepted (owner, 2026-11-30, #349)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

The owner chose this on 2026-11-27, after a review of the unmerged #306 branches. The owner accepted the record, with its rationale corrected, on 2026-11-30, in #349.

## Context

Decision 0045 removed the DoH route that sent lookups straight to an upstream proxy. CFNetwork answered that proxy's 407 by itself, and on a first VPN connect macOS prompted the user for a proxy password. 0045 accepted a gap until "a DoH route through the upstream that authenticates with Conduit's own path" landed. Here is the gap. A full-tunnel VPN drops direct 443. The client rules send the DoH providers DIRECT, through a PAC DIRECT answer, a bypass entry or direct mode. The listener route then goes direct too, so both DoH routes fail.

Part C of #306 built that upstream route, but it never merged. It is about 3,000 lines:
- a loopback SOCKS route that only the DoH sessions may use, with an admission check on the provider hostname so that no other local client can reach the upstream through it;
- its own connection pool;
- a stop fence;
- rate-limited events.

The code is on the local branch `claude/doh-306-round7-wip` and the remote `claude/doh-no-proxy-auth-prompt`.

Decision 0049 changes what DNS depends on while a full tunnel is up. Conduit's helper publishes its own DNS key, so the Mac resolves through Conduit. The relay behind that key fails over to the servers the VPN pushed, inside the tunnel, but only when Conduit stops answering. On a full tunnel whose servers resolve public names, DoH is no longer the only path for them.

The owner's VPN is not such a tunnel. Its pushed servers answer NXDOMAIN for public names (0049, Context), and did again on 2026-11-30 for `www.apple.com` and `api.anthropic.com`. For a public name the forwarder asks the table's first server once and, unless that server resolves the name, DoH. When DoH is unanswered, it replies with that server's reply, NXDOMAIN on the owner's VPN, or SERVFAIL when the server was silent ([`LocalDNSForwarder.swift`](../../Sources/ProxyKernel/Network/LocalDNSForwarder.swift)). 0049's relay ends a query at the first matching reply, so it does not fail over while the forwarder replies within the relay's 10 s lifetime ([`DNSFailoverRelay.swift`](../../Sources/ProxyKernel/Network/DNSFailoverRelay.swift)). On 2026-11-30, what resolved public names on the owner's VPN was DoH through Conduit's own listener (`dns.doh_route_changed route=proxy_and_direct`).

## Decision

1. Conduit adds no DoH route through an upstream proxy. DoH keeps the two routes of 0045 and #339: direct, and Conduit's own listener. The listener route is skipped while client traffic routes directly.
2. Conduit accepts a coverage gap. When neither DoH route reaches a provider and the forwarder's single attempt on the table's first server gives no usable answer, the client gets that server's reply (NXDOMAIN on the owner's VPN), or SERVFAIL when it was silent. On a VPN with no manual split-DNS entry that names servers, that server is the first pushed one. 0049's relay does not fail over, because the forwarder answered. On a VPN whose servers answer NXDOMAIN for public names, as the owner's does (0049, Context), the gap covers every public name. There, DoH through Conduit's own listener is what resolves them, and it fails when the client rules route the DoH providers DIRECT, when the listener is down, or when the upstream cannot reach a provider.
3. The #306 part C branch stays as reference and is not ported.

## Alternatives

- Port #306 part C. It would close the gap in item 2, with or without 0049, but it adds a second authenticated path to the upstream and a new local port that needs its own admission fence. That is about 3,000 lines to maintain.
- Let CFNetwork answer the upstream's 407 again. 0045 rejected this, because it brings back the macOS proxy-password prompt.

## Consequences

- One fewer authenticated route to the upstream, and no new local port.
- On a full tunnel, public names depend on DoH reaching a provider, or on the table's first server resolving them. 0049 withdraws its key when Conduit stops answering, not when the tunnel's servers fail or answer with a DNS error.
- Without 0049, a full tunnel that drops direct 443 while the providers route DIRECT still leaves DoH with no working route. That happens when the override is off or its helper is not installed. macOS then uses the tunnel's own resolver configuration, which answers those names only where the tunnel's servers resolve public names. On the owner's VPN they answer NXDOMAIN.

## Invariants and verification

- DoH never sends a lookup straight to an upstream proxy: `DoHSessionFactoryTests.testRoutesAreDirectAndTheListenerNeverTheUpstream`.
- The listener route is skipped while client traffic routes directly (`DoHRoute.directOnly`, off the VPN with direct mode for `vpnDisconnected` or `noUpstreamsConfigured`), for the forwarder and the transparent proxy's origin resolver alike: `ProxyChallengeRefusalTests.testADirectOnlyRouteNeverAsksTheLocalProxy` with its control `testAProxyAndDirectRouteAsksTheLocalProxy`, `testTheDoHRouteFollowsWhereClientTrafficGoes`, `OriginResolverTests.testADirectOnlyRouteNeverAsksTheLocalProxy`, `VPNReconnectRoutingTests.testTheDoHRouteFollowsTheVPN` and pm-sim `vpn-reconnect-reprobe`. A route change emits `dns.doh_route_changed`.
- While 0049's key is published, public names reach the forwarder, which asks the table's first server once and, unless that server resolves the name, DoH. When DoH is unanswered, the server's negative reply stands in and is not cached: `DNSForwarderTests.testAnInternalNXDOMAINServedBecauseDoHFailedIsNotCached`. The relay does not fail over while Conduit answers: `DNSFailoverRelayTests.testAQueryGoesToConduitWhileItAnswers` and `testASlowConduitThatAnswersTheProbeIsNotRaced`.
- Disproved by: on a full tunnel with 0049's key published, a public name that fails while DoH through Conduit's listener reaches a provider, or while the table's first server resolves it.

## Implementation evidence

No upstream route is built. The two routes and `DoHRoute` are in [`DoHSessionFactory.swift`](../../Sources/ProxyKernel/Network/DoHSessionFactory.swift) (#339), and the orchestrator recomputes the route on every VPN or direct-mode change. On a full tunnel, 0049's relay brings public names to the forwarder, and DoH through the listener answers them where the tunnel's servers do not.

Does not prove: how the gap in item 2 behaves on a real full-tunnel VPN whose PAC sends the DoH providers DIRECT. That check is the pending validation.

## Open questions

None.
