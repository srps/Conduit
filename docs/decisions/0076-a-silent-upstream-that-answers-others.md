# 0076: A silent upstream that answers others keeps its place

- Date: 2026-12-30
- Decision: accepted (owner, 2026-12-30, #579)
- Implementation: planned
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

Rule 3 of [0075](0075-how-a-request-chooses-its-upstream.md) is about silence. When a CONNECT hears nothing for about 5 seconds, the next upstream is asked too. If the second opens the tunnel while the first is still silent, the first steps back for 30 seconds.

Some proxies block a site by not replying. Rule 3 as written steps such a proxy back each time someone opens that site, although it works for everything else. The owner had already ruled this out for blocks that send an error reply.

The owner pointed out that a Mac keeps many connections going. While one waits on a blocked site, the same proxy answers others. That tells a blocked site from a dead proxy.

## Decision

A silent upstream steps back only if it has answered nobody since that attempt began. This narrows rule 3 of 0075. The rest of 0075 stands.

- An answer is an open tunnel, a response to plain HTTP, or an error reply such as 403. It counts whichever request got it.
- Only an answer from the same address counts. After an edit, the old address says nothing about the new one.
- The request itself does not change. It asks the next upstream after about 5 seconds, and the first tunnel to open wins.

## Alternatives

- **Rule 3 as 0075 wrote it.** One silently blocked site moves all new requests off a healthy proxy, for 30 seconds each time.
- **Never step back for silence.** A proxy that hangs keeps its place, so every new CONNECT that starts there waits about 5 seconds.
- **Step back after silence for two different sites, with no answer in between.** The circuit breaker counts silence this way today. It is slower to notice a proxy that hangs, and two blocked sites on a quiet Mac still pass the test.

## Consequences

- On a busy Mac, a silently blocked site costs its own connection about 5 seconds. If another upstream can open it, it opens. Other requests stay where they are.
- A proxy that hangs still steps back, because it answers nobody.
- An attempt that began before the proxy hung may have seen it answer. It does not step the proxy back. The next silent attempt does.
- On a quiet Mac, nothing else may be answered in those seconds. The proxy then steps back for 30 seconds, as 0075 accepts.
- Data on tunnels that are already open is not an answer. A proxy can keep those going while it opens no new ones.
- A proxy that blocks a site by closing the connection still steps back, under rule 1.
- Each address keeps the time of its last answer.

## Invariants and verification

- Silence steps an upstream back only if its address answered no request since the attempt began (`BlamedForCause`).
- Each answer is noted for every other attempt at that address, and for no attempt at another (`WorkIsNoted`).

The TLA+ model in [formal/upstream-selection](../../formal/upstream-selection/check.py) states both. It describes the design, not code. The mutants `silent-site-blames`, `work-unnoticed` and `old-address-proves` each break one of them.

The step that builds rule 3 adds unit tests and a pm-sim scenario with a silently blocked site beside ordinary traffic. The decision is wrong if a proxy that hangs keeps its place because something other than a reply counts as an answer.

## Implementation evidence

None yet. Rule 3 is step 6 of the [migration](../design-upstream-selection.md#migration).

## Open questions

None.
