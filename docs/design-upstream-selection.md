# Choosing an upstream

Status: accepted, for #310, in [decision 0075](decisions/0075-how-a-request-chooses-its-upstream.md) and [0076](decisions/0076-a-silent-upstream-that-answers-others.md). The first three migration steps have landed. The model is in [`formal/upstream-selection/`](../formal/upstream-selection/check.py).

When an upstream dies, the next request must reach a live one. At e86b6b87 it often does not, because the retry asks the dead upstream again. This document says what is wrong, what replaces it, and in what order.

## What is wrong at e86b6b87

This is the status of every problem listed in #310, and of the related ones in #280. "Seen" means that a scratch program ran the real `ProxyKernel` against loopback upstreams and showed it.

| Problem | Status | Ended by |
| --- | --- | --- |
| A CONNECT retry asks the failed upstream again, after logging a switch to another | Present, seen | The route |
| Plain HTTP without PAC never fails over: with one dead upstream of two, a GET got a 502 | Present, seen | The route |
| Dials that this Mac refuses count against the upstream | Present, seen (`EADDRNOTAVAIL`) | Rule 1: stepping back stops nothing |
| An outcome from an edited endpoint credits or charges the new one | Present, seen. Fixed for silences, 64576f11 | Entries are keyed by address |
| An error reply to a CONNECT counts as a failure, so opening a blocked site can take a healthy upstream out of use | Present, read (`recordExchangeError`) | Rule 1: an error reply is an answer |
| The breaker's backoff is wall-clock time | Present, read | A monotonic clock |
| Any failure reopens a half-open breaker, not only the probe's | Present, read | There is no half-open state |
| The first authentication step has no deadline (#280) | Present, read | One deadline from the dial on |
| An authentication result that lands after an HTTP exchange ended still sends the request (#280) | Present, read | Migration step 7 |
| Every CONNECT response timeout moves to the next upstream, 45 s later (#280) | Present, read | Rule 3 |
| A CONNECT whose client left keeps trying upstreams | Fixed for the transparent proxy in 38dac31e (#436), and for HTTP CONNECT, SOCKS and tunnels in #580 | Migration step 3 |
| The latency that ranks upstreams includes the download | Present, read | Latency is the time to an open tunnel or a response head |
| The displayed active upstream can be one that no request used | Present, read | The pool is its only writer |
| Probe slots kept by a failed dial, a long stream or a stalled 407. Failures from before a VPN reset. A replay that is not safe | Fixed: #279, #343, #430 | |

### How one request asks U1 twice

There were two upstreams. U1 answered once and then died. The next three requests all failed this way:

```
asked U1: CONNECT after0.test:443 -> connection closed
log: Upstream failed for after0.test:443, switching to 127.0.0.1:60365 (attempt 2/2).      <- U0
asked U1: CONNECT after0.test:443 -> connection closed
tunnel after0.test:443: FAILED
```

`switchToNextUpstream()` moves an index and logs. The next `selectProxy` advances its own counter, compares two candidates by latency, and picks U1 again, because U1 has a latency and U0 has none. The breaker does not help. It opens after five failures that span ten seconds, so a dead upstream stays a candidate for at least that long.

[`UpstreamSelectionToday.tla`](../formal/upstream-selection/UpstreamSelectionToday.tla) has the chooser's arithmetic. The checker finds the same trace in two steps.

## The design

Two values hold everything.

- A **route** belongs to one request: the upstreams it has asked. No upstream can be asked twice, and the failover event is made from the choice that is about to be dialed.
- The **standings** belong to one pool: for each address, when it may come back to the front, when it last answered, and how fast it answers.

```swift
/// One address: the host lowercased, and the port. An edited upstream is another address.
package struct UpstreamEndpoint: Hashable, Sendable { let host: String; let port: Int }

/// No lock, no NIO, and the clock is passed in. ConnectionPool keeps it under its lock.
package struct UpstreamStandings: Sendable {
    private var steppedBack: [UpstreamEndpoint: ContinuousClock.Instant]   // until when
    private var lastAnswer: [UpstreamEndpoint: ContinuousClock.Instant]    // an open tunnel, a response or an error reply
    private var latency: [UpstreamEndpoint: Double]                        // average time to open a tunnel or get a response

    mutating func next(on route: inout UpstreamRoute, now: ContinuousClock.Instant) -> UpstreamProxy?
    mutating func served(_ endpoint: UpstreamEndpoint, after: Duration, now: ContinuousClock.Instant)
    mutating func repliedError(_ endpoint: UpstreamEndpoint, now: ContinuousClock.Instant)   // no duration, so it cannot change the ranking
    mutating func gaveNoAnswer(_ endpoint: UpstreamEndpoint, now: ContinuousClock.Instant)
    /// Another upstream opened the tunnel first. Steps back only if nobody was answered since the attempt began.
    mutating func stayedSilent(_ endpoint: UpstreamEndpoint, since began: ContinuousClock.Instant, now: ContinuousClock.Instant)
}
```

An address with no `steppedBack` time is in front. One whose time is still to come is at the back. One whose time has passed is due.

This deletes the breaker and its settings, the probe's identity and release, the reset epoch, the silent-origin ledger, the list of local errors, the preferred index, the selection counter, and `switchToNextUpstream()` with its wrappers.

### Choosing

`next` looks at the upstreams that the route has not asked, under the pool's lock:

1. If any of them is in front or due, it takes the best one: the lowest latency, then the ones with no latency yet, then configured order. A PAC route takes the first in PAC order.
2. If all of them are at the back, it takes the best of those. If an upstream already replied to this request with an error, it takes none, and the client gets that reply.
3. If none is left, the request ends with its last error.

Taking one that is due puts it at the back for another 30 seconds (rule 2). Other requests go elsewhere until it answers. Nothing has to be released: if the request that took it never finishes, the time passes and the next request tries.

### What each outcome does

| Outcome | This upstream | This request |
| --- | --- | --- |
| Tunnel open, or a response to plain HTTP with any status | Front | Served |
| Error reply to a CONNECT | Front. Its latency does not change | Next upstream |
| The dial failed, for any reason, here or there | Back | Next upstream |
| Closed or reset before a reply, or a reply that does not parse | Back | Next upstream, if the request may be repeated |
| Silent while another upstream opened the tunnel, and it answered nobody since this attempt began | Back | Served by the other |
| The same, but it answered another request meanwhile | No change | Served by the other |
| Response timeout, and no other upstream did better | No change | A CONNECT asks the next upstream. HTTP fails |
| The upstream refuses the sign-in | [Open question 2](decisions/0075-how-a-request-chooses-its-upstream.md#open-questions) | As today |
| No credentials for this upstream, or a 407 with Authentication set to None | No change | As today |
| Client left, VPN sweep, or a local limit | No change | Ends |

"May be repeated" is #430's rule, unchanged. A CONNECT may. A request that was never sent may. One that was sent may only if its method is idempotent.

An error reply never counts against an upstream, and never for it in the ranking. A 403 for a blocked site often comes back faster than a tunnel opens. If its time counted, opening a blocked site would pull other requests towards the upstream that blocks it.

A dial that this Mac refuses steps the upstream back like any other. If the network is down, all of them step back together, the order stays as it was, and each request still asks them all. That is why no list of local errors is needed.

### Silence

The clock for rule 3 starts at the dial, so it covers the connection, each authentication step and the wait for the reply.

- After 5 s of silence, the request asks the next upstream and keeps the first attempt running. If that one is silent too, the third is asked 5 s later.
- The first tunnel to open wins. The others are closed in the same turn.
- The silent one steps back only if it answered nobody since its attempt began. If it did answer someone, the silence is about the site, and the upstream keeps its place ([decision 0076](decisions/0076-a-silent-upstream-that-answers-others.md)). Data on tunnels that are already open is not an answer.
- An attempt that fails while another runs just ends. The next upstream is asked when every running attempt is silent.
- Each attempt has one deadline, `upstreamResponseTimeout`, from the dial on. It covers the first authentication step, which has none today (#280).

A second attempt costs a sign-in from the handshake limiter. If the limiter is full, the request waits for the first attempt instead.

Plain HTTP gets no company, because a request that was sent may not be sent again to find out.

### Addresses, pools and time

- **Edits.** An edit moves the upstream to another entry. An old result changes the old entry only. A rename changes nothing.
- **Bound.** The pool keeps entries for the configured addresses, and for at most 16 more that only PAC names, dropping the least recently used. The bound is needed because a PAC script chooses those names.
- **Pools stay separate**, so that one kind of traffic cannot step back an upstream for another (#306).
- **Clock.** `ContinuousClock` cannot be set back, and it counts through sleep. An upstream that stepped back in the evening is due in the morning.
- **VPN.** When the VPN comes back, every address returns to the front. An attempt from before that can still step one back, for 30 seconds.

### What the user sees

- `upstream.stepped_back` (`upstream=`, `endpoint=`, `reason=`) and `upstream.returned` replace the `upstream.circuit_*`, `upstream.silence_counted`, `upstream.probe_released` and `upstream.stale_failure_dropped` events.
- `upstream.failover` says which upstream a request moved to, and why. #576 adds it.
- The app shows an upstream as in use, stepped back or due, where it shows the circuit's state now.
- The failure threshold and failure window leave Settings. The file keys for them and for the open intervals are ignored when read and no longer written.

### Working with the rest

- **Health check (#181, #207).** One check is one request with a route, so it fails only when no upstream answers. The `switchUpstream` recovery step goes, because a check already asks them all.
- **Tunnels (#250).** If the shared tunnel pool is split, each part gets its own standings.
- **Client gone.** HTTP CONNECT, SOCKS, tunnels and the transparent proxy stop asking when the client leaves. They pass the client's channel to `connectUpstreamTunnel`, which checks it before each CONNECT and before each retry.

## #310's invariants

| #310 | Here | Properties in the model |
| --- | --- | --- |
| 1. A request asks each upstream at most once, and a switch names the one dialed | Kept | `AskedOnce`, `FailoverNamesDial` |
| 2. A probe claim has one owner and always ends | Not needed: there is no claim. One request tries a returning upstream | `ReturnsByOne`, `BackEnds` |
| 3. An attempt without a verdict changes nothing | Kept, except that the request that tries a returning upstream has already stepped it back | `BlamedForCause`, `WorkIsNoted` |
| 4. An outcome counts only for the endpoint and reset it ran under | Kept for the endpoint. After a reset, an old failure can cost 30 seconds at the back | `BlamedForCause`, `FrontByAnswer` |
| 5. Upstreams in backoff are asked only when nothing better is left | Kept, and only if no upstream has replied to this request | `BackIsLast`, `LiveOneServes` |
| 6. A local path failure does not count against an upstream | Replaced: it steps the upstream back, which changes only the order | `LiveOneServes` |

The model also has `NotReplayed` (#430), `NothingAfterEnd` (#280), `CompanyInSilence`, `UnsentMovesOn`, `SentPostEnds`, `PACOrderKept` and `RequestEnds`.

## What the model checks

[`UpstreamSelection.tla`](../formal/upstream-selection/UpstreamSelection.tla) has one pool and a few concurrent requests. Each upstream starts alive, refusing, resetting, replying with errors or hung, and in front, at the back or due. A scored route may take any upstream that qualifies, so the properties hold for every way of ranking them. Each search is complete within its bounds:

| Check | Bounds | Distinct states | Depth |
| --- | --- | --- | --- |
| `outcomes-scored` | 2 upstreams, 2 requests, every behaviour and request kind, 1 change of behaviour | 1,236,700 | 24 |
| `outcomes-pac` | The same in PAC order | 1,009,327 | 24 |
| `three-upstreams` | 3 upstreams, 1 request, scored and PAC, 1 change | 3,176,475 | 19 |
| `three-upstreams-shared` | 3 upstreams, 2 CONNECTs, alive or hung | 14,823,288 | 33 |
| `identity` | 2 upstreams, 2 CONNECTs, 2 edits | 11,311,284 | 25 |
| `return` | 1 upstream, 3 requests, 2 changes | 193,659 | 21 |
| `progress` | As `outcomes-scored`, with the two properties that something ends | 1,236,700 | 24 |

Each of the 23 mutants makes one mistake in the design, several of them today's bugs, and is caught by the property it should break.

```sh
python3 formal/upstream-selection/check.py --mutants                 # tlx, about a minute
python3 formal/upstream-selection/check.py --mutants --engine both   # with TLC beside it, about 13 minutes
```

What it does not show:

- **It checks the design, not code.** Nothing ties it to Swift until the last migration step.
- **Durations.** The 5, 30 and 45 seconds are not in it. A request gets to a live upstream, but the model does not say how soon.
- **Whether the ranking is good**, or whether 5 seconds is.
- **Larger numbers**, the bound on PAC-only addresses, upstreams added or removed during a request, the reset when the VPN returns, idle connections, the handshake limiter, and several pools.

## Limits

- Plain HTTP alone never learns that an upstream is hung. Each request that chooses it waits for the timeout. CONNECT traffic on the same pool steps it back within seconds.
- The 5 seconds are a guess, because there were no logs to measure. Too short costs extra sign-ins for slow sites. Too long costs waiting when an upstream hangs.
- An upstream that answers with errors at once, because its own link is down, keeps its place. Each request that starts there pays one extra round trip. Counting such replies would also count blocked sites, which the owner ruled out.
- A site blocked by a closed connection looks like a failure, and steps the upstream back for 30 seconds. One blocked by silence does so only if the upstream answers nobody else in those seconds, as on a quiet Mac.
- An attempt that began before an upstream hung may have seen it answer, so it does not step it back. The next one does, about 5 seconds later.

## Migration

Each step lands on its own, and the repository works after each. New events go to `docs/events.md` in the step that adds them.

| # | Change | Tests | pm-sim scenario |
| --- | --- | --- | --- |
| 1 | The route, for CONNECT with and without PAC, and `upstream.failover`. Done in #576 | Each upstream is asked once. The event names the one asked next | `failover-connect` |
| 2 | An error reply to a CONNECT no longer counts as a breaker failure. Done | Repeated 403s leave the upstream closed and first. A dead upstream still opens | `blocked-site` |
| 3 | HTTP CONNECT, SOCKS and tunnels stop when the client leaves. Done in #580 | A client that leaves stops the retries | `connect-abandoned-no-retry` |
| 4 | Plain HTTP without PAC uses the route | A GET moves on. A sent POST does not. An unsent POST does | `failover-http` |
| 5 | `UpstreamStandings` replaces the breaker (rules 1 and 2). Its events, display and settings change with it | The outcome table on the pure value, every row. An edit during an attempt. A clock that jumps. Old settings files load | `upstream-returns`, `local-path-loss` |
| 6 | Measure how long CONNECTs take, then rule 3 | A hung upstream costs the wait once. A slow site costs one extra tunnel. The attempts that lost are closed. A silent site does not move an upstream that answers others | `hung-upstream`, `silent-site` |
| 7 | The deadline from the dial on, and no request sent after its exchange ended (#280) | A provider that never answers. A result after the deadline sends nothing | `auth-first-step-hangs` |
| 8 | The health check uses a route. `switchToNextUpstream` and its recovery step go. The pool is the only writer of the active upstream | A check passes when one of two upstreams answers | `failover`, without the switch call |
| 9 | The model joins the drift check, as `formal/vpn-detection` has | `scripts/check-model-drift.py` | |

Step 5 removes more code than it adds, and is the largest.
