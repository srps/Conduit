----------------------- MODULE UpstreamSelection -----------------------
(***************************************************************************)
(* The upstream selection, retry and breaker design proposed for #310, in  *)
(* docs/design-upstream-selection.md. It describes the design, not code    *)
(* that exists; UpstreamSelectionToday.tla has the chooser it replaces.    *)
(*                                                                         *)
(* One pool, its breakers, and a few concurrent requests. A request owns a *)
(* route: the upstreams it has not asked yet. Each selection takes one off *)
(* the route and returns a lease, which is settled exactly once. The       *)
(* environment changes what each endpoint does, edits an upstream's        *)
(* endpoint, resets the breakers (a VPN flap) and takes clients away.      *)
(*                                                                         *)
(* Latency scores are not modelled: a scored route may take any eligible   *)
(* upstream, which covers every way of scoring them. "Longest open first"  *)
(* is likewise any upstream in backoff. Instants are not modelled: a       *)
(* backoff is either due or not. A generation number is one bit per lease, *)
(* `fresh`, cleared for every lease on an upstream when its breaker's      *)
(* generation moves.                                                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS N,               \* upstreams, in configured (and PAC) order
          R,               \* concurrent requests
          Origins,         \* the destinations they ask for
          Kinds,           \* "connect": may ask again after sending. "post": may not (#430)
          Routes,          \* "scored" (automatic) or "fixed" (PAC order)
          Modes,           \* what an endpoint can do, see `path`
          Threshold,       \* counted failures that open a breaker
          TimeoutRule,     \* the owner's choice for a CONNECT response timeout: "counted", "always", "never"
          MaxModeChanges, MaxEdits, MaxResets,
          WithAuth,        \* whether an upstream asks for credentials, whose first step can hang
          WithLate         \* whether a callback of an exchange that ended may still land

Upstreams == 1..N
Requests == 1..R
None == 0
Endpoints == {0, 1}

VARIABLES
    path,       \* [Upstreams -> [Endpoints -> mode]]: "alive" answers; "refusing" fails the dial;
                \* "local" is a dial this Mac refuses (no route); "resets" takes the request and
                \* closes; "error" answers a CONNECT with an error status; "hung" never answers
    endpoint,   \* the endpoint each upstream's configuration names now
    breaker,    \* see Closed; `due` and `wide` are the Open state's, kept while it is probed
    req,        \* see Idle
    late,       \* leases whose exchange ended while a callback was still on its way
    changes, edits, resets
vars == <<path, endpoint, breaker, req, late, changes, edits, resets>>

Closed == [st |-> "closed", fails |-> 0, due |-> FALSE, wide |-> FALSE, holder |-> None, silent |-> {}]
OpenBreaker(due, wide, silent) ==
    [st |-> "open", fails |-> 0, due |-> due, wide |-> wide, holder |-> None, silent |-> silent]

(* `stale` is a record for the properties, not part of the design: the upstream was edited or the
   breakers were reset since this lease was taken. The design has only `fresh`. *)
NoLease == [u |-> None, ep |-> 0, fresh |-> FALSE, probe |-> FALSE, stale |-> FALSE]

(* st: "idle", "choosing", "dialing", "auth", "asked", "streaming", "done".
   `last` is how its latest attempt ended, `named` the upstream its latest failover event named,
   `sent` how often a "post" was sent, `up` the upstreams that answered all through this request. *)
Idle == [st |-> "idle", kind |-> "connect", route |-> "scored", origin |-> None, remaining |-> {}, dialed |-> <<>>,
         lease |-> NoLease, answered |-> FALSE, named |-> None, last |-> "none", result |-> "none", sent |-> 0, up |-> {}]

Init ==
    /\ path \in [Upstreams -> {[e \in Endpoints |-> IF e = 0 THEN m ELSE "alive"] : m \in Modes}]
    /\ endpoint = [u \in Upstreams |-> 0]
    /\ breaker \in [Upstreams ->
           {[Closed EXCEPT !.fails = f] : f \in 0..(Threshold - 1)}
           \cup {OpenBreaker(due, FALSE, {}) : due \in BOOLEAN}]
    /\ req = [r \in Requests |-> Idle]
    /\ late = [r \in Requests |-> NoLease]
    /\ changes = 0 /\ edits = 0 /\ resets = 0

Active(r) == req[r].st \in {"choosing", "dialing", "auth", "asked"}
Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Works(u) == path[u][endpoint[u]] = "alive"

(* Leases on `u` other than `r`'s no longer match its breaker's generation. *)
Aged(q, u, r, edited) == [s \in Requests |->
    IF s # r /\ q[s].lease.u = u
    THEN [q[s] EXCEPT !.lease.fresh = FALSE, !.lease.stale = @ \/ edited] ELSE q[s]]

(***************************************************************************)
(* The breaker: a pure function from an outcome to the next state.         *)
(***************************************************************************)
Counted == {"refused", "reset", "error", "silence"}   \* the upstream's failure
NoVerdict == {"local", "gone", "auth", "quiet"}       \* says nothing about the upstream

(* A silence is the upstream's failure only once two origins met one (#197). *)
SilenceKind(b, l, origin) ==
    IF l.fresh /\ Cardinality(b.silent \cup {origin}) > 1 THEN "silence" ELSE "quiet"

Holds(b, r, l) == b.st = "probing" /\ b.holder = r /\ l.fresh

Released(b, r, l) == IF Holds(b, r, l) THEN OpenBreaker(b.due, b.wide, b.silent) ELSE b

Charged(b, r, l) ==
    CASE b.st = "closed" /\ b.fails + 1 < Threshold -> [b EXCEPT !.fails = @ + 1]
      [] b.st = "closed" /\ b.fails + 1 >= Threshold -> OpenBreaker(FALSE, FALSE, b.silent)
      [] b.st = "probing" /\ Holds(b, r, l) -> OpenBreaker(FALSE, TRUE, b.silent)
      [] OTHER -> b

After(u, r, l, outcome, origin) ==
    LET b == breaker[u]
        heard == IF outcome = "error" THEN [b EXCEPT !.silent = {}]
                 ELSE IF outcome \in {"silence", "quiet"} /\ l.fresh THEN [b EXCEPT !.silent = @ \cup {origin}] ELSE b
    IN IF outcome = "ok"
       THEN IF l.ep = endpoint[u] THEN Closed ELSE b
       ELSE IF outcome \in Counted
       THEN IF l.fresh THEN Charged(heard, r, l) ELSE b
       ELSE Released(heard, r, l)

(***************************************************************************)
(* Selection.                                                              *)
(***************************************************************************)
Eligible(u) == breaker[u].st = "closed" \/ (breaker[u].st = "open" /\ breaker[u].due)

Candidates(r) ==
    LET left == req[r].remaining
        able == {u \in left : Eligible(u)}
        backoff == {u \in left : breaker[u].st = "open"}
        probed == {u \in left : breaker[u].st = "probing"}
    IN IF able # {} THEN (IF req[r].route = "fixed" THEN {Min(able)} ELSE able)
       ELSE IF req[r].answered THEN {}
       ELSE IF backoff # {} THEN backoff
       ELSE probed

(* What the failover event names, given the upstream the lease is for. *)
EventNames(r, u) == u

(* Requests differ only in their numbers, and so do origins, so requests start in order and the
   first one's origin is 1. That drops renamings of the same behaviour and nothing else. *)
Start(r) ==
    /\ req[r].st = "idle"
    /\ r > 1 => req[r - 1].st # "idle"
    /\ \E k \in Kinds, t \in Routes, o \in {o \in Origins : o <= r} :
         req' = [req EXCEPT ![r] = [Idle EXCEPT !.st = "choosing", !.kind = k, !.route = t, !.origin = o,
                                                !.remaining = Upstreams, !.up = {u \in Upstreams : Works(u)}]]
    /\ UNCHANGED <<path, endpoint, breaker, late, changes, edits, resets>>

(* One step under the pool's lock: it takes the upstream off the route, takes the claim, makes the lease. *)
Select(r) ==
    /\ req[r].st = "choosing" /\ Candidates(r) # {}
    /\ \E u \in Candidates(r) :
         LET claims == breaker[u].st = "open"
             left == req[r].remaining \ {u}
             lease == [u |-> u, ep |-> endpoint[u], fresh |-> TRUE, probe |-> claims, stale |-> FALSE]
             aged == IF claims THEN Aged(req, u, r, FALSE) ELSE req
         IN /\ breaker' = IF claims THEN [breaker EXCEPT ![u].st = "probing", ![u].holder = r] ELSE breaker
            /\ req' = [aged EXCEPT ![r].st = "dialing", ![r].remaining = left, ![r].lease = lease,
                                   ![r].dialed = Append(@, u),
                                   ![r].named = IF req[r].dialed = <<>> THEN None ELSE EventNames(r, u)]
    /\ UNCHANGED <<path, endpoint, late, changes, edits, resets>>

GiveUp(r) ==
    /\ req[r].st = "choosing" /\ Candidates(r) = {}
    /\ req' = [req EXCEPT ![r].st = "done", ![r].result = "exhausted"]
    /\ UNCHANGED <<path, endpoint, breaker, late, changes, edits, resets>>

(***************************************************************************)
(* An attempt.                                                             *)
(***************************************************************************)
Retries(r, outcome) ==
    CASE outcome \in {"refused", "local"} -> TRUE          \* nothing was sent
      [] outcome \in {"reset", "error"} -> req[r].kind = "connect"
      [] outcome = "silence" -> req[r].kind = "connect" /\ TimeoutRule # "never"
      [] outcome = "quiet" -> req[r].kind = "connect" /\ TimeoutRule = "always"
      [] OTHER -> FALSE

(* What is left of a request that got its response, or whose client left: no property reads more. *)
Over(st, outcome, result) == [Idle EXCEPT !.st = st, !.last = outcome, !.result = result]

(* The lease is gone with its settlement, so nothing can settle it twice. *)
Settle(r, outcome, st, result) ==
    LET l == req[r].lease
        b == After(l.u, r, l, outcome, req[r].origin)
        moved == b.st # breaker[l.u].st
        aged == IF moved THEN Aged(req, l.u, r, FALSE) ELSE req
    IN /\ breaker' = [breaker EXCEPT ![l.u] = b]
       /\ req' = IF result \in {"served", "gone"} THEN [aged EXCEPT ![r] = Over(st, outcome, result)]
                  ELSE [aged EXCEPT ![r].st = st, ![r].lease = NoLease, ![r].last = outcome, ![r].result = result,
                                    ![r].answered = @ \/ outcome = "error"]

Fail(r, outcome) ==
    IF Retries(r, outcome) THEN Settle(r, outcome, "choosing", "none") ELSE Settle(r, outcome, "done", "failed")

Doing(r) == path[req[r].lease.u][req[r].lease.ep]

Send(r) == req' = [req EXCEPT ![r].st = "asked", ![r].sent = IF req[r].kind = "post" THEN @ + 1 ELSE @]

DialEnds(r) ==
    /\ req[r].st = "dialing"
    /\ CASE Doing(r) = "refusing" -> Fail(r, "refused")
         [] Doing(r) = "local" -> Fail(r, "local")
         [] OTHER -> /\ UNCHANGED breaker
                     /\ IF WithAuth THEN req' = [req EXCEPT ![r].st = "auth"] ELSE Send(r)
    /\ UNCHANGED <<path, endpoint, late, changes, edits, resets>>

AuthDone(r) ==
    /\ req[r].st = "auth" /\ Send(r)
    /\ UNCHANGED <<path, endpoint, breaker, late, changes, edits, resets>>

(* The deadline on the first authentication step, which has none today (#280). *)
AuthExpires(r) ==
    /\ req[r].st = "auth"
    /\ late' = [late EXCEPT ![r] = IF WithLate THEN req[r].lease ELSE NoLease]
    /\ Settle(r, "auth", "done", "failed")
    /\ UNCHANGED <<path, endpoint, changes, edits, resets>>

(* The response head arrived, or did not. The lease ends here, not when the stream does. *)
Answered(r) ==
    /\ req[r].st = "asked"
    /\ CASE Doing(r) = "alive" -> Settle(r, "ok", "streaming", "served")
         [] Doing(r) = "error" /\ req[r].kind = "post" -> Settle(r, "ok", "streaming", "served")
         [] Doing(r) = "error" -> Fail(r, "error")
         [] Doing(r) = "hung" -> Fail(r, SilenceKind(breaker[req[r].lease.u], req[r].lease, req[r].origin))
         [] OTHER -> Fail(r, "reset")
    /\ UNCHANGED <<path, endpoint, late, changes, edits, resets>>

StreamEnds(r) ==
    /\ req[r].st = "streaming"
    /\ req' = [req EXCEPT ![r].st = "done"]
    /\ UNCHANGED <<path, endpoint, breaker, late, changes, edits, resets>>

ClientLeaves(r) ==
    /\ Active(r)
    /\ IF req[r].lease.u = None
       THEN /\ req' = [req EXCEPT ![r] = Over("done", "gone", "gone")] /\ UNCHANGED <<breaker, late>>
       ELSE /\ Settle(r, "gone", "done", "gone") /\ late' = [late EXCEPT ![r] = IF WithLate THEN req[r].lease ELSE NoLease]
    /\ UNCHANGED <<path, endpoint, changes, edits, resets>>

(* A dial error, a timer or an authentication result that lands after its exchange ended finds
   the lease settled and does nothing. *)
LateCallback(r) ==
    /\ late[r] # NoLease
    /\ late' = [late EXCEPT ![r] = NoLease]
    /\ UNCHANGED <<breaker, req>>
    /\ UNCHANGED <<path, endpoint, changes, edits, resets>>

(***************************************************************************)
(* The environment.                                                        *)
(***************************************************************************)
BackoffElapses(u) ==
    /\ breaker[u].st = "open" /\ ~breaker[u].due
    /\ breaker' = [breaker EXCEPT ![u].due = TRUE]
    /\ UNCHANGED <<path, endpoint, req, late, changes, edits, resets>>

ModeChanges(u, e) ==
    /\ changes < MaxModeChanges
    /\ e = endpoint[u] \/ \E r \in Requests : req[r].lease.u = u /\ req[r].lease.ep = e
    /\ \E m \in Modes \ {path[u][e]} : path' = [path EXCEPT ![u][e] = m]
    /\ changes' = changes + 1
    /\ req' = [r \in Requests |-> [req[r] EXCEPT !.up = @ \ {u}]]
    /\ UNCHANGED <<endpoint, breaker, late, edits, resets>>

(* The user points an upstream at another host. Toggling between two endpoints covers a change
   and a change back. The breaker starts afresh, and no lease on the old one matches it. *)
Edit(u) ==
    /\ edits < MaxEdits
    /\ edits' = edits + 1
    /\ endpoint' = [endpoint EXCEPT ![u] = 1 - @]
    /\ \E m \in Modes : path' = [path EXCEPT ![u][1 - endpoint[u]] = m]
    /\ breaker' = [breaker EXCEPT ![u] = Closed]
    /\ req' = [r \in Requests |-> [Aged(req, u, None, TRUE)[r] EXCEPT !.up = @ \ {u}]]
    /\ UNCHANGED <<late, changes, resets>>

(* A VPN flap recovered: every breaker of the pool starts afresh. *)
ResetAll ==
    /\ resets < MaxResets
    /\ resets' = resets + 1
    /\ breaker' = [u \in Upstreams |-> Closed]
    /\ req' = [r \in Requests |-> IF req[r].lease.u = None THEN req[r]
                                  ELSE [req[r] EXCEPT !.lease.fresh = FALSE, !.lease.stale = TRUE]]
    /\ UNCHANGED <<path, endpoint, late, changes, edits>>

Step(r) == Start(r) \/ Select(r) \/ GiveUp(r) \/ DialEnds(r) \/ AuthDone(r) \/ AuthExpires(r) \/ Answered(r)
           \/ StreamEnds(r) \/ ClientLeaves(r) \/ LateCallback(r)
Next == \/ \E r \in Requests : Step(r)
        \/ \E u \in Upstreams : BackoffElapses(u) \/ Edit(u) \/ \E e \in Endpoints : ModeChanges(u, e)
        \/ ResetAll

(* Nothing obliges a client to leave, a stream to end or an authentication step to finish. *)
Fairness ==
    /\ \A r \in Requests : WF_vars(Select(r) \/ GiveUp(r)) /\ WF_vars(DialEnds(r)) /\ WF_vars(AuthExpires(r))
                           /\ WF_vars(Answered(r))
    /\ \A u \in Upstreams : WF_vars(BackoffElapses(u))
Spec == Init /\ [][Next]_vars /\ Fairness

(***************************************************************************)
(* What must hold.                                                         *)
(***************************************************************************)
TypeOK ==
    /\ \A u \in Upstreams : /\ breaker[u].st \in {"closed", "open", "probing"}
                            /\ breaker[u].fails < Threshold
                            /\ (breaker[u].st = "probing") = (breaker[u].holder # None)
    /\ \A r \in Requests : (req[r].lease.u # None) = (req[r].st \in {"dialing", "auth", "asked"})

(* A probe claim belongs to one running attempt on that upstream, and that attempt knows it. *)
ClaimHasOwner == \A u \in Upstreams : breaker[u].st = "probing" =>
    LET r == breaker[u].holder IN req[r].lease.u = u /\ req[r].lease.probe /\ req[r].lease.fresh

AskedOnce == \A r \in Requests : \A i, j \in 1..Len(req[r].dialed) : i # j => req[r].dialed[i] # req[r].dialed[j]

FailoverNamesDial == \A r \in Requests :
    req[r].lease.u # None /\ req[r].named # None => req[r].named = req[r].lease.u

(* A request that may not be repeated is sent at most once. *)
NotReplayed == \A r \in Requests : req[r].sent <= 1

(* Nothing is sent for a request that has ended (#280). *)
NothingAfterEnd == \A r \in Requests : req[r].st = "asked" => req[r].result = "none"

(* A request that ran out of upstreams passed over none that worked throughout, unless another had
   already answered it with an error and this one was in backoff when the request gave up. *)
ReachesLive == \A r \in Requests : req[r].result = "exhausted" =>
    (req[r].up \cap req[r].remaining = {} \/ req[r].answered)
(* A request stops short of its route only for one of these. *)
StopsForAReason == \A r \in Requests : req[r].result = "failed" =>
    \/ req[r].last \in {"quiet", "auth"}
    \/ req[r].last = "silence" /\ (req[r].kind = "post" \/ TimeoutRule = "never")
    \/ req[r].last = "reset" /\ req[r].kind = "post"

(* One origin that never answers does not send its request round every upstream. *)
SlowOriginStays == \A r \in Requests : TimeoutRule # "always" /\ req[r].last = "quiet" => req[r].st = "done"

(* The step ended `r`'s attempt on `u`. *)
Ended(r, u) == req[r].lease.u = u /\ req[r].lease # NoLease /\ req'[r].lease = NoLease
Restarted == edits' # edits \/ resets' # resets
Took(r, u) == req[r].lease = NoLease /\ req'[r].lease.u = u

(* Only a failure of the upstream itself, seen by an attempt on this endpoint since the last edit and
   reset, counts against it. *)
ChargedOnFailure == [][\A u \in Upstreams :
    (breaker'[u].fails > breaker[u].fails \/ (breaker[u].st = "closed" /\ breaker'[u].st = "open")
     \/ (breaker'[u].wide /\ ~breaker[u].wide))
    => \E r \in Requests : Ended(r, u) /\ req'[r].last \in Counted /\ ~req[r].lease.stale]_vars

(* Only an answer from the endpoint the configuration names now clears failures. *)
ClearedByAnswer == [][\A u \in Upstreams :
    ((breaker[u].fails > 0 \/ breaker[u].st # "closed") /\ breaker'[u].st = "closed" /\ breaker'[u].fails = 0)
    => Restarted \/ \E r \in Requests : Ended(r, u) /\ req'[r].last = "ok" /\ req[r].lease.ep = endpoint[u]]_vars

(* A probe is decided by the request that holds it. *)
HolderDecides == [][\A u \in Upstreams :
    breaker[u].st = "probing" /\ breaker'[u].st = "open" => Ended(breaker[u].holder, u)]_vars

(* An attempt without a verdict leaves the breaker as the claim found it. *)
NoVerdictNeutral == [][\A r \in Requests, u \in Upstreams :
    Ended(r, u) /\ req'[r].last \in NoVerdict =>
        /\ breaker'[u].fails = breaker[u].fails /\ breaker'[u].due = breaker[u].due /\ breaker'[u].wide = breaker[u].wide
        /\ breaker'[u].st = IF breaker[u].holder = r THEN "open" ELSE breaker[u].st]_vars

(* An upstream in backoff, or being probed by another, is asked only when the route has nothing better
   and no upstream has answered this request. *)
BackoffRespected == [][\A r \in Requests, u \in Upstreams :
    Took(r, u) /\ ~Eligible(u) => ~req[r].answered /\ \A v \in req[r].remaining : ~Eligible(v)]_vars

(* A PAC route is asked in its order, passing over only what is in backoff. *)
PACOrderKept == [][\A r \in Requests, u \in Upstreams :
    Took(r, u) /\ req[r].route = "fixed" /\ Eligible(u) => \A v \in req[r].remaining : v < u => ~Eligible(v)]_vars

(* Every request ends or gets its response, whatever the upstreams and the credentials do. *)
RequestEnds == \A r \in Requests : Active(r) ~> ~Active(r)
(* No claim is held for good, however long the stream that follows it. *)
ClaimEnds == \A u \in Upstreams : (breaker[u].st = "probing") ~> (breaker[u].st # "probing")
(* No backoff outlasts its interval. *)
BackoffEnds == \A u \in Upstreams : (breaker[u].st = "open" /\ ~breaker[u].due) ~> (breaker[u].st # "open" \/ breaker[u].due)
=============================================================================
