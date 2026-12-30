# 0075: How a request chooses its upstream

- Date: 2026-12-30
- Decision: proposed
- Implementation: planned
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

The owner uses Conduit every day with several upstream proxies. When one dies, the next request must reach a live one. #310 reports that a CONNECT retry can announce a switch to one upstream and then dial the failed one again. The real pool did that at e86b6b87.

#306 tried to fix this and related problems one at a time, and was closed. #310 asked for a design first. The first design kept the circuit breaker and gave each attempt a lease on it. The owner asked for a simpler one, and this record holds it.

[docs/design-upstream-selection.md](../design-upstream-selection.md) has the full design, the status of each reported problem and the migration.

## Decision

Proposed, and open until the owner accepts it. Each request keeps a list of the upstreams it has not asked. Asking one removes it. Three rules do the rest:

1. **No answer means step back.** If a dial fails, or the connection closes before a reply, that upstream goes to the back of the order for 30 seconds. An error reply such as 403 is an answer. The request moves on, and the upstream keeps its place.
2. **Returning takes one request.** After 30 seconds, the first request to try the upstream steps it back again until it answers.
3. **Silence gets company.** A CONNECT that hears nothing for about 5 seconds also asks the next upstream. The first tunnel to open wins. If the second opens while the first is still silent, the first steps back. If both stay silent, neither does.

They replace the circuit breaker. Three choices come with them:

- With a PAC script, a proxy that stepped back is asked last among the proxies, and still before DIRECT.
- Plain HTTP without PAC also moves to the next upstream, when #430's rule says the request may be repeated. Rule 3 is for CONNECT only.
- When every upstream has stepped back, a request asks them all.

## Alternatives

- **The circuit breaker, with leases and generations.** This was the first form of this record. It needs states, thresholds, a claim that must always be released, and proof that an old result is not counted. All of that protects a verdict that can last minutes. A verdict that lasts 30 seconds and only changes the order needs none of it.
- **Only exclude the upstream that failed.** This fixes the reported symptom and is the first migration step. Alone, it leaves each new request to ask the dead upstream first.
- **Dial two upstreams at once, always.** Every request would pay for a second sign-in. Rule 3 pays only when the first upstream is silent.
- **One health table for all traffic.** #306 showed that one kind of traffic can fail where another works.

## Consequences

- The breaker's failure threshold, failure window and open intervals stop having an effect. Their settings go, and files that still have them load.
- A slow site costs an extra sign-in and tunnel attempt.
- A hung upstream still costs plain HTTP its full response timeout, 45 seconds by default, unless CONNECT traffic has stepped it back.
- A wrong verdict can put a good upstream last. It lasts 30 seconds and stops no request.
- A stream that breaks after its response head no longer counts against the upstream.

## Invariants and verification

- One request asks an upstream at most once, and `upstream.failover` names the one it asks next.
- A request that may not be repeated is sent at most once.
- A CONNECT fails only when no upstream worked throughout, or when one replied with an error and the ones that worked had stepped back.
- An upstream steps back only for a reason in rules 1 to 3, and only on the address that gave the reason.
- No verdict outlasts its 30 seconds without a new reason.

The TLA+ model in [formal/upstream-selection](../../formal/upstream-selection/check.py) states these. It describes the design, not code. Each migration step adds unit tests and a pm-sim scenario. The design is wrong if a CONNECT fails while an upstream that worked throughout was never asked and none replied.

## Implementation evidence

None yet. #576 has the first migration step.

## Open questions

1. **Should an error reply count against an upstream when another then opens the same tunnel?** Rule 1 says no. Then an upstream whose own internet link is down, and which answers 502 at once, keeps its place. Each request that starts there pays one extra round trip for as long as that lasts. Recommended: yes, step it back for 30 seconds. The model holds either way.
2. **Is 5 seconds right?** It is a guess. The first step of rule 3 is to measure how long real CONNECTs take.
