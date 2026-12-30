# 0075: One route per request, one breaker per address

- Date: 2026-12-30
- Decision: proposed
- Implementation: planned
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

The owner uses Conduit every day with several upstream proxies. When one dies, the next request must reach a live one. #310 reports that a CONNECT retry can announce a switch to one upstream and then dial the failed one again. That is still so at e86b6b87, and it was seen by running the real pool against loopback upstreams.

#306 tried to fix this and related problems one at a time, and was closed. #310 asked for a design first, with six invariants to start from.

[docs/design-upstream-selection.md](../design-upstream-selection.md) has the status of each reported problem, the full design and the migration.

## Decision

Proposed, and open until the owner accepts it:

1. A request owns a route: the upstreams it has not asked yet. Selecting one removes it. CONNECT, plain HTTP and the health check use it, with and without PAC.
2. Each pool keeps one breaker per upstream address. An attempt holds a lease with the breaker's generation and settles it once, when the response head arrives or the tunnel opens.
3. A failure counts only if it is the upstream's own and the lease's generation is current. A success counts for its address.
4. A dial this Mac refuses, and a name that does not resolve, do not count, and the request moves on to the next upstream.
5. Backoffs use a continuous monotonic clock.
6. `upstream.failover` reports a move, made from the lease that is about to be dialed.

The four choices under [Open questions](#open-questions) are the owner's.

## Alternatives

- Exclude the failed upstream and change nothing else. It is the first step of the migration. Alone, it leaves plain HTTP without failover and the identity and clock problems.
- Make the whole list once, when the request starts. It is out of date by the time of a retry, and never asks the breaker.
- Dial two upstreams at once. It doubles the authentication handshakes in normal use.
- Share one table of upstream health between all pools. #306 showed one kind of traffic opening another's breaker.

## Consequences

- One state replaces seven fields, and `switchToNextUpstream` goes, with the recovery step that used it.
- Traffic goes to the best-ranked upstream. Today's rule spreads some of it when there are three or more.
- A stream that breaks after its response head no longer counts against the upstream.
- PAC-only proxies get breakers that last between requests, at most 16 of them.
- Plain HTTP without PAC gains a retry it never had, limited by the replay rule of #430.

## Invariants and verification

- One request asks an upstream at most once, and `upstream.failover` names the one it asks next.
- A request that may not be repeated is sent at most once.
- A probe claim has one running owner and always ends.
- Only the upstream's own failure, from the current generation, counts against it.
- A request fails for want of an upstream only after it asked every one, unless one already answered it.

The TLA+ model in [formal/upstream-selection](../../formal/upstream-selection/check.py) states these. It describes the design, not code. Each migration step adds unit tests and a pm-sim scenario. The design is wrong if a request fails while an upstream that worked throughout was never asked, for a reason other than those in the design's outcome table.

## Implementation evidence

None yet.

## Open questions

1. Does a response timeout move a request to the next upstream? Recommended: only when two origins got no answer from this upstream.
2. May a PAC route pass over an upstream in backoff? Recommended: yes, keeping the order of the others, and DIRECT still last.
3. Should plain HTTP without PAC fail over? Recommended: yes, under #430's rule.
4. When every upstream is in backoff, how many does a request ask? Recommended: all, one at a time.
