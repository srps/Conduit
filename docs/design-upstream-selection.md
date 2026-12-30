# Upstream selection, retry and the circuit breaker

Status: proposed, for #310. Nothing here is implemented. The owner's choices are in [decision 0073](decisions/0073-one-route-per-request-one-breaker-per-address.md), which is not accepted yet. The model is in [`formal/upstream-selection/`](../formal/upstream-selection/check.py).

When an upstream dies, the next request must reach a live one. Today it often does not, because the retry asks the dead upstream again. This document says what is wrong at e86b6b87, what replaces it, and in what order.

## What is wrong today

Status of every problem listed in #310, and of the related ones in #280, at e86b6b87. "Seen" means a scratch program ran the real `ProxyKernel` against loopback upstreams and showed it. The program is not in the repository; the migration's tests replace it.

| Problem | Status | Where |
| --- | --- | --- |
| A CONNECT retry asks the failed upstream again, after logging a switch to another | Present, seen | `ConnectionPool.selectProxy` (1236) and `chooseProxyLocked` (1647), `CONNECTHandler.swift:121` |
| A failed tunnel dial counts nothing and keeps the probe slot | Fixed, 48491167 and f81d9eea (#279) | |
| A long stream or a stalled 407 holds the probe | Fixed, 30221d87 (#279) and da6bfa88 (#343) | |
| Dials this Mac refuses count against the upstream | Present, seen (`EADDRNOTAVAIL`) | `isLocalNonUpstreamFailure` (ConnectionPool.swift:127), `recordExchangeError` (1463) |
| The breaker's backoff is wall-clock time | Present, read | `UpstreamCircuitBreaker.recordFailure(now: Date…)`, `selectProxy` |
| An outcome from an edited endpoint credits or charges the new one | Present for successes and for failures (seen). Fixed for silences, 64576f11 | `recordSuccess` (1442), `recordFailure` (1512) |
| Failures from before a VPN reset reopen breakers | Fixed, 4832853a and 0ac6413c | |
| One slow origin reopens a half-open breaker | Fixed, c573a471 | |
| A PAC retry can replay a request that is not safe to replay | Fixed, 04266c21 (#430) | |
| Any failure reopens a half-open breaker, not only the probe's | Present, read | `UpstreamCircuitBreaker.recordFailure`, `.halfOpen` |
| The first authentication step has no deadline (#280) | Present, read | `HTTPExchangeHandler.start` (ConnectionPool.swift:2005), `CONNECTHandler.swift:381` |
| An authentication result that lands after an HTTP exchange ended still sends the request (#280) | Present, read | The `eventLoop.execute` blocks in `HTTPExchangeHandler.start` |
| Every CONNECT response timeout moves to the next upstream (#280) | Present, read | `CONNECTHandler.swift:95` |
| A CONNECT whose client left keeps trying upstreams | Fixed for the transparent proxy, 38dac31e (#436). Present for HTTP CONNECT, SOCKS and tunnels | `SOCKS5Server.swift:566`, `TunnelForwarder.swift:700` pass no `whileNeeded` |

Three more turned up while reading:

- **Plain HTTP without PAC never fails over.** `forwardHTTP` retries along the PAC chain, and without PAC there is no chain. With one dead upstream of two, a GET got a 502 (seen).
- **The latency that ranks upstreams includes the download.** `streamingExchange` records it when the stream ends, so an upstream that served one large file looks slow.
- **The displayed active upstream can be one that no request used.** The orchestrator writes it from the prober's summary in several places.

### How one request asks U1 twice

The scratch program, two upstreams, U1 answered once and then died. All three following requests failed the same way:

```
asked U1: CONNECT after0.test:443 -> connection closed
log: Upstream failed for after0.test:443, switching to 127.0.0.1:60365 (attempt 2/2).      <- U0
asked U1: CONNECT after0.test:443 -> connection closed
tunnel after0.test:443: FAILED
```

`switchToNextUpstream()` moves an index and logs. The next `selectProxy` advances its own counter, compares two candidates by latency, and picks U1 again, because U1 has a latency and U0 has none. The breaker does not help: it opens after five failures that span ten seconds, so a dead upstream stays a candidate for at least that long.

[`UpstreamSelectionToday.tla`](../formal/upstream-selection/UpstreamSelectionToday.tla) has the chooser's arithmetic. The checker finds the same trace in two steps: dialed `<<1, 1>>`, announced `<<0>>`, U0 live, request failed. With three upstreams and no history it finds the order in the owner's report.

## The design

Two values replace seven fields and an index.

- A **route** belongs to one request. It lists the upstreams the request has not asked yet.
- A **selector** belongs to one pool. It holds one breaker for each address.

Selecting takes an upstream off the route and returns a **lease**. The attempt settles the lease once, with an **outcome**. No upstream can be asked twice, because asking removes it. No event can name the wrong upstream, because the event is made from the lease.

```swift
/// The address a breaker is about, its host lowercased. An edited upstream is another address.
package struct UpstreamEndpoint: Hashable, Sendable { let host: String; let port: Int }

/// The upstreams one request may still ask. A value the retry loop owns.
package struct UpstreamRoute: Sendable {
    package enum Order: Sendable { case scored, pac }
    let order: Order
    private(set) var remaining: [UpstreamProxy]    // the enabled upstreams, or the PAC chain without repeats
    private(set) var asked: [UpstreamEndpoint]
    var answered: Bool                             // an upstream refused this request with a status
}

/// Every breaker of one pool. No lock, no clock, no NIO: ConnectionPool keeps it under its lock.
package struct UpstreamSelector: Sendable {
    mutating func next(on route: inout UpstreamRoute, policy: BreakerPolicy, now: ContinuousClock.Instant) -> Selection?
    mutating func settle(_ lease: UpstreamLease, _ outcome: AttemptOutcome, policy: BreakerPolicy, now: ContinuousClock.Instant) -> Settlement
    mutating func reset(_ reason: ResetReason) -> [Transition]
    mutating func retain(configured: Set<UpstreamEndpoint>)
    func statuses(now: ContinuousClock.Instant) -> [UpstreamEndpoint: Status]
}

/// Settled once. A second `settle` does nothing; `deinit` unsettled is a bug, asserted in debug
/// and settled without a verdict in release, so a lost lease cannot keep a claim.
package final class UpstreamLease: Sendable {
    let proxy: UpstreamProxy
    let endpoint: UpstreamEndpoint
    let generation: UInt64
    let isProbe: Bool
}

struct Entry {
    var breaker: Breaker
    var silentOrigins: [ExchangeOrigin]            // at most two, as today
    var latency: Double?                           // EWMA of the time to a response head or an open tunnel
    var avoidUntil: ContinuousClock.Instant?       // ranks it last for a while; never makes it ineligible
    var generation: UInt64
}

enum Breaker {
    case closed(Run?)                              // Run: how many failures in a row, and when the first was
    case open(Backoff)                             // Backoff: until, interval, openedAt
    case probing(from: Backoff)                    // one lease holds the claim: the one with this generation and isProbe
}
```

This deletes `breakers`, `silences`, `upstreamIdentities`, `preferredProxyIndex`, `selectionCounter`, `lastSelectedUpstreamID`, `breakerResetEpoch`, the probe's UUID, the half-open state that nobody holds, and `switchToNextUpstream()` with its wrappers.

### 1. Selection

`next` looks at what is left on the route, under the pool's lock, in this order:

| What is left | It takes | Claim |
| --- | --- | --- |
| An eligible upstream: closed, or open with its backoff over | `scored`: not being avoided, then lowest latency, then no latency yet, then configured order. `pac`: the first in PAC order | If it was open |
| None eligible, and an upstream already answered this request | Nothing. The request ends with that answer | |
| None eligible, some in backoff | The one open longest | Yes |
| Only upstreams another request is probing | The first of them, as a passenger | No |
| Nothing | Nothing. The request ends with the last error | |

- `CONNECT`, plain HTTP and the health check all use it, with and without PAC. SOCKS and tunnels use it through CONNECT.
- `avoidUntil` is set for one breaker window (10 s) after any failed dial or counted failure, and cleared by an answer. Without it, every request in the first ten seconds of an outage would ask the dead upstream first and wait out its 5 s dial. It only ranks.
- Traffic goes to the best upstream. Today's rule compares two of them and spreads some load when there are three or more. The best one's latency rises if it slows, so the choice corrects itself.
- The route is taken when the request starts. An upstream removed or disabled since is skipped. One added since is not asked.
- A PAC chain that repeats an address asks it once.
- A retry on a fresh connection to the same upstream, after an idle one proved dead, stays inside its lease. That is a connection problem, not a choice of upstream.

A move to another upstream emits `upstream.failover` (`target=`, `from=`, `to=`, `reason=`, `attempt=`), made from the new lease. It is rate limited like the other per-target events. `routing.http_pac_retry` stays for the move to DIRECT.

The active upstream becomes the one that last answered on the listener's pool, or the one `next` would take when none has. The pool is its only writer.

### 2. The breaker

| State | Success, same address | Counted failure, current generation | No verdict | Backoff over | Reset |
| --- | --- | --- | --- | --- | --- |
| Closed | Failures cleared | One more. Opens at the threshold once the run spans the window | No change | | Failures cleared |
| Open | Closed | Cannot happen: a lease on it is a claim | | Eligible | Closed |
| Probing, from the holder | Closed | Open, interval doubled up to the maximum | Open again exactly as it was | | Closed |
| Probing, from a passenger | Closed | No change | No change | | Closed |

Thresholds and intervals stay as configured today. Success clears silent origins, and so does an error status. An attempt settles when the response head arrives or the tunnel opens, not when the stream ends. A stream that breaks later says something about the path to the origin at least as often as about the upstream, so it no longer counts.

### 3. Identity

An entry is keyed by address. An edit moves the upstream to another entry, so an old outcome has nowhere wrong to go. A rename keeps the breaker.

An address can be edited away and back, or reset, while an attempt runs. The generation covers that. It is one counter for the pool, and an entry takes a new value when it is created, opens, is claimed, closes or is reset.

- A **failure** counts only if the lease's generation is the entry's. An old failure says the path was bad, not that it is.
- A **success** counts for its address whatever the generation. The answer arrived now.

The pool keeps entries for the configured addresses, and for at most 16 more that only PAC names, dropping the least recently used. An evicted one starts closed. Today a PAC-only proxy gets a new UUID for every plan, so its failures are never remembered. The bound is needed because a PAC script chooses those names.

Pools stay separate. The same upstream can fail for one kind of traffic only, and #306 showed one consumer's error statuses opening another's breaker.

### 4. Failures on this Mac

Each outcome is one of three kinds, decided in one place from the error:

| Outcome | Kind | Next upstream? |
| --- | --- | --- |
| Response head, or tunnel open | Success | |
| Dial refused, dial timed out, `EHOSTUNREACH` | Counted | Yes |
| Closed or reset before a response head | Counted | If the request may be repeated |
| Error status to a CONNECT, response that does not parse | Counted, as today | If the request may be repeated |
| No response, and a second origin was silent too | Counted | [Question 1](#questions-for-the-owner) |
| No response, first silent origin | No verdict | [Question 1](#questions-for-the-owner) |
| `ENETUNREACH`, `ENETDOWN`, `EADDRNOTAVAIL`, `EMFILE`, `ENFILE`, `ENOBUFS`, `ENOMEM` on every address tried | No verdict | Yes |
| The upstream's name does not resolve | No verdict | Yes |
| No credentials for this upstream | No verdict | As today: a CONNECT yes, HTTP no |
| The first authentication step passed its deadline | No verdict | No |
| Client gone, VPN sweep, handshake limit, tracking full, 407 under None | No verdict, as today | No |

"May be repeated" is #430's rule, unchanged: a CONNECT may, a request that was never sent may, and one that was sent may only if its method is idempotent.

There is no gate that remembers "the path is down". The dial already reads the path, fails at once, and reads it again next time. A remembered value could only be out of date. With the route, a refused dial costs one system call and the request moves on. If every upstream is refused, the client hears the local error.

### 5. Time

`next` and `settle` take a `ContinuousClock.Instant`. The pool gets the clock injected, as `VPNFlapClock` does. It cannot be set back, and it counts through sleep, so a backoff that ended overnight is over at wake. `NIODeadline` stops during sleep, so it would hold a breaker open after a wake. Snapshots turn the remaining time into a `Date` for display only.

### 6. When every upstream is in backoff

The request asks them all, longest open first, one at a time. Each is a claim, so concurrent requests do not pile onto one. A request that finds only claimed ones goes along as a passenger, and its failure cannot reopen the breaker. If an upstream has already refused this request with a status, the ones in backoff are left alone: the request has an answer.

### 7. Timeouts

A dial timeout always moves on, because nothing was sent. The response timeout is [question 1](#questions-for-the-owner). The first authentication step gets `upstreamResponseTimeout` as its deadline, for CONNECT and HTTP. When it passes, the attempt ends without a verdict and the request fails: a step that hung this long would probably hang for the next upstream too, and the client has waited long enough. A result that lands later finds the exchange over and sends nothing. The prober and DNS timeouts of #280 are not part of this.

### 8. Working with the rest

- **VPN flap.** `resetUpstreamCircuitsAfterFlap` resets every pool. Attempts from before the flap have an old generation and cannot charge anything. A route is not reset: a request does not go back to an upstream it asked before the flap.
- **Health check (#181, #207).** One check is one request with a scored route, so it fails only when no upstream answers. Its run fence becomes its `whileNeeded`, so an overtaken check does not select again. Whatever deadline #181 gives a check covers the whole route. The `switchUpstream` recovery step goes, because a check already asks every upstream.
- **Tunnels (#250).** The tunnel pool is shared with the transparent proxy. If #250 splits it, each part gets its own selector, and all of them belong in the one reset list. `retain(configured:)` is called from the orchestrator's `config` setter, so an idle pool hears of an edit too.
- **Client gone.** HTTP CONNECT, SOCKS and tunnels pass `whileNeeded`, as the transparent proxy does.
- **Network change without a VPN.** Breakers are not reset, as today. Section 6 means an open breaker cannot stop a request.

## Invariants

#310's six, as this design keeps them:

| #310 | Here | Properties in the model |
| --- | --- | --- |
| 1. A request asks each upstream at most once, and a switch names the one dialed | Kept, by construction | `AskedOnce`, `FailoverNamesDial` |
| 2. A probe claim has one owner and always ends | Kept | `ClaimHasOwner`, `HolderDecides`, `ClaimEnds` |
| 3. An attempt without a verdict changes nothing | Amended: the breaker returns to the state the claim was taken from. There is no half-open state without a holder | `NoVerdictNeutral` |
| 4. An outcome counts only for the endpoint and reset it ran under | Amended: a success counts for its address after a reset too | `ChargedOnFailure`, `ClearedByAnswer` |
| 5. Upstreams in backoff are asked only when nothing better is left | Amended: and only if no upstream has answered this request | `BackoffRespected`, `ReachesLive` |
| 6. A local path failure does not count against an upstream | Amended: and it does not stop the request or gate the next one | `ChargedOnFailure`, `StopsForAReason` |

Added: `NotReplayed` (#430), `NothingAfterEnd` (#280), `SlowOriginStays` (question 1), `PACOrderKept`, and the progress properties `RequestEnds` and `BackoffEnds`.

## What the model checks

[`UpstreamSelection.tla`](../formal/upstream-selection/UpstreamSelection.tla) has one pool and a few concurrent requests. Endpoints start in any state, and breakers start closed, with one failure, in backoff, or due. Two failures open a breaker. Each search is complete within its bounds:

| Check | Bounds | Distinct states | Depth |
| --- | --- | --- | --- |
| `outcomes-scored` | 2 upstreams, 2 requests, every endpoint behaviour, repeatable and unrepeatable requests, 1 change of behaviour | 5,696,208 | 21 |
| `outcomes-pac` | The same in PAC order | 4,096,023 | 22 |
| `three-upstreams` | 3 upstreams, 2 requests, scored and PAC together, 4 behaviours, no change under way | 12,983,646 | 30 |
| `identity` | 1 upstream, 3 requests, 2 edits, 1 reset, 1 change | 1,666,983 | 21 |
| `identity-two-upstreams` | 2 upstreams, 2 requests, 2 edits, 1 reset, 1 change | 1,079,399 | 21 |
| `progress` | 2 upstreams, 2 requests, authentication that can hang, late callbacks, 1 change | 1,287,800 | 21 |
| `timeouts-always`, `timeouts-never` | 2 upstreams, 2 requests, 1 change, options A and B of question 1 | 1,072,770 and 647,612 | 20 and 19 |

Every check has all nine invariants and six step properties. `progress` adds the three progress properties. tlx 0.2.1 and TLC 1.7.4 agree on every verdict, and on generated states, distinct states and depth for every completed search. Each of the 22 mutants makes one mistake in the design, several of them today's bugs, and is caught by the property it should break.

```sh
python3 formal/upstream-selection/check.py --mutants                 # tlx, about 3 minutes with 6 workers
python3 formal/upstream-selection/check.py --mutants --engine both   # with TLC beside it, about 20 minutes
```

What it does not show:

- **It checks the design, not code.** Nothing ties it to Swift until step 8 of the migration.
- **Larger numbers.** Four upstreams, more requests at once, or three upstreams with a change under way.
- **Which upstream ranks best.** A scored route may take any eligible one, so every property holds for any ranking, `avoidUntil` included. That the ranking is good is not checked. Neither is "longest open first".
- **Durations.** A backoff is due or not. The failure window, the doubling beyond one step, and the 5 s and 45 s budgets are not there.
- **The bounded table of PAC-only addresses, upstreams added or removed during a request, idle connections, the authentication handshake after its first step, and several pools.**
- **That a dead upstream is always reached past in time for the client.** It shows that a request gets there, not how long that takes.

## Alternatives

**Exclude the failed upstream and change nothing else.** `selectProxy(excluding:)` fixes the owner's symptom in a few lines, and it is the first step of the migration. As the whole answer it leaves three separate ways to tell an old outcome from a current one, wall-clock backoffs, and plain HTTP without failover.

**Make the whole list once, when the request starts.** The PAC path works like this, and automatic requests could reuse it. Rejected because a retry can come 5 to 45 seconds later. By then the list is old, and it never asks the breaker, so it dials upstreams that opened meanwhile and takes no claim on one that is half-open. The mutant `backoff-ignored` is this design. The route keeps the list of who is left and decides the order at each step.

**Dial two upstreams at once and keep the first.** This hides a dead upstream without any waiting. Rejected because each dial through a corporate proxy costs a Kerberos or NTLM handshake against a limited budget, it doubles connections in normal use, and the loser is neither a success nor a failure.

**One table of upstream health for the whole runtime.** Fewer probes, and a tunnel would learn from the listener. Rejected because of #306: one kind of traffic can get error statuses that say nothing about another.

## Questions for the owner

**1. Does a response timeout move a request to the next upstream?** The timeout is 45 s by default.

| Option | Consequence |
| --- | --- |
| A. Always, as CONNECT does today | One slow site makes each request wait 45 s per upstream. With three upstreams that is over two minutes, for a site that is simply slow |
| B. Never | A hung upstream costs every request 45 s and a failure until its breaker opens |
| C. One deadline for the whole request | Bounded, but the first upstream uses it all, so in practice B |
| **D. Only when the silence counted, that is, two origins got no answer from this upstream** | One slow site stays its own problem. The first request to a hung upstream fails after 45 s, and later ones move on. Recommended |

D also covers an idempotent HTTP request on a PAC chain, which today moves on after any timeout. The model holds under A, B and D, so the choice can change later without changing the rest.

**2. May a PAC route pass over an upstream in backoff?** Today a PAC chain ignores the breakers, so while its first proxy is dead every request waits for that dial. Recommended: pass over it and keep the order of the others. It is still asked if nothing else is left. DIRECT is still used only after every proxy on the chain. The alternative is to follow the PAC order to the letter.

**3. Should plain HTTP without PAC fail over?** It never has. Recommended: yes, under #430's rule. A POST that was already sent still fails.

**4. When every upstream is in backoff, how many does a request ask?** Recommended: all, one at a time, as today. Asking one makes the outcome depend on luck. Failing at once is fastest, but the first request after an outage would fail although an upstream is back.

Not asked, because nothing changes: an error status to a CONNECT, such as a 403 for a forbidden site, still counts as a failure. #306 found no harm from it on the listener's pool. If it becomes a problem, one row of the table in section 4 changes.

## Migration

Each step lands on its own, and the repository works after each. New events go to `docs/events.md` in the step that adds them.

| # | Change | Tests | pm-sim scenario |
| --- | --- | --- | --- |
| 1 | `UpstreamRoute` and the ranking of section 1, for CONNECT without PAC. `upstream.failover`. `whileNeeded` for HTTP CONNECT, SOCKS and tunnels. This fixes the owner's symptom | The two traces above, asserted on what each upstream was asked. The event names the upstream asked next. A client that leaves stops the retries | `failover-connect`: a used upstream dies, the next CONNECT gets through |
| 2 | Plain HTTP without PAC uses the route (question 3) | GET moves on. A sent POST does not. An unsent POST does | `failover-http` |
| 3 | `UpstreamSelector`, leases, generations, address keys and the injected clock replace the seven fields. PAC routes use it (question 2) | The table of section 2 on the pure value, every row. An edit away and back. Clock moves. The existing breaker, probe and silence tests move over unchanged in what they assert | `upstream-edit-in-flight`; the existing breaker scenarios still pass |
| 4 | The outcome table of section 4, with `avoidUntil` | Each errno. A name that does not resolve. An unreachable upstream is not preferred for good | `local-path-loss`: all dials refused, then the path returns and no breaker is open |
| 5 | The deadline on the first authentication step, and the check for a finished exchange in both handlers (#280) | A provider that never answers. A result after the deadline sends nothing | `auth-first-step-hangs` |
| 6 | The health check uses a route. `switchToNextUpstream` and the recovery step go. The pool becomes the only writer of the active upstream | A check passes when one of two upstreams answers. The displayed upstream is the one that answered | `failover`, rewritten without the switch call |
| 7 | The response timeout rule (question 1) | One silent origin fails without a second upstream. After two, the request moves on | `hung-upstream` |
| 8 | The model joins the drift check: a coverage record, a CI job and a skill, as `formal/vpn-detection` has | `scripts/check-model-drift.py` | |

Step 1 comes first because it helps at once and nothing later undoes it. Step 3 is the largest. It should not wait behind 2, and can be reviewed as the pure value first and its use in the pool second.
