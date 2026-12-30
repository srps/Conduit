----------------------- MODULE UpstreamSelection -----------------------
(***************************************************************************)
(* The upstream selection and retry design for #310, in                    *)
(* docs/design-upstream-selection.md. It describes the design, not code    *)
(* that exists; UpstreamSelectionToday.tla has the chooser it replaces.    *)
(*                                                                         *)
(* One pool, the standing of each upstream address, and a few concurrent   *)
(* requests. A request owns a route: the upstreams it has not asked yet.   *)
(* Asking one takes it off the route. An upstream that gives no answer     *)
(* steps back: it is ranked last until a timer ends or it answers. A       *)
(* CONNECT that hears nothing for a while also asks the next upstream, and *)
(* the first tunnel to open wins. The silent one steps back only if it has *)
(* answered nobody since that attempt began (decision 0076).               *)
(*                                                                         *)
(* Latency scores are not modelled: a scored route may take any upstream   *)
(* of the best standing, which covers every way of scoring them. Durations *)
(* are not modelled: a timer has ended or not, and an attempt has been     *)
(* silent for a while or not.                                              *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS N,               \* upstreams, in configured (and PAC) order
          R,               \* concurrent requests
          Kinds,           \* "connect": may be asked twice. "post": may not be once sent (#430)
          Routes,          \* "scored" (automatic) or "fixed" (PAC order)
          Modes,           \* what an address can do, see `path`
          MaxModeChanges, MaxEdits

Upstreams == 1..N
Requests == 1..R
None == 0
Endpoints == {0, 1}

VARIABLES
    path,       \* [Upstreams -> [Endpoints -> mode]]: "alive" answers, soon or late; "refusing" fails the
                \* dial, here or there; "resets" takes the request and closes; "error" answers a CONNECT
                \* with an error status; "hung" never answers
    endpoint,   \* the address each upstream's configuration names now
    standing,   \* [Upstreams -> [Endpoints -> "front", "back" (its timer runs) or "due" (it ended)]]
    req,        \* see Idle
    changes, edits
vars == <<path, endpoint, standing, req, changes, edits>>

(* st: "idle", "running", "done". `run` is what each of its attempts is doing, `ep` the address each
   dialed, `quiet` the attempts silent for a while, `proved` the attempts whose address has answered another
   request since they began, `errors` the upstreams that replied with an error.
   For the properties: `named` is the upstream its latest failover event named, `sent` how often a
   "post" was sent, `up` the upstreams that worked all through it, `by` the one that served it. *)
Idle == [st |-> "idle", kind |-> "connect", route |-> "scored", remaining |-> {}, dialed |-> <<>>,
         run |-> [u \in Upstreams |-> "off"], ep |-> [u \in Upstreams |-> 0], quiet |-> {}, proved |-> {}, errors |-> {},
         named |-> None, result |-> "none", sent |-> 0, up |-> {}, by |-> None]

Init ==
    /\ path \in [Upstreams -> {[e \in Endpoints |-> IF e = 0 THEN m ELSE "alive"] : m \in Modes}]
    /\ endpoint = [u \in Upstreams |-> 0]
    /\ standing \in [Upstreams -> {[e \in Endpoints |-> IF e = 0 THEN s ELSE "front"] : s \in {"front", "back", "due"}}]
    /\ req = [r \in Requests |-> Idle]
    /\ changes = 0 /\ edits = 0

Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Running(q) == {u \in Upstreams : q.run[u] # "off"}
Works(u) == path[u][endpoint[u]] = "alive"
Now(u) == standing[u][endpoint[u]]
Doing(r, u) == path[u][req[r].ep[u]]

(***************************************************************************)
(* Selection. One step under the pool's lock.                              *)
(***************************************************************************)
(* Once an upstream has replied, the ones that stepped back are left alone: the request has an answer. *)
Candidates(r) ==
    LET left == req[r].remaining
        able == {u \in left : Now(u) # "back"}
        pick == IF able # {} THEN able ELSE IF req[r].errors # {} THEN {} ELSE left
    IN IF req[r].route = "fixed" /\ pick # {} THEN {Min(pick)} ELSE pick

(* The request asks the next upstream when no attempt is running, or when all of them are silent. *)
WantsNext(r) ==
    /\ req[r].st = "running"
    /\ Running(req[r]) \subseteq req[r].quiet

(* What the failover event names, given the upstream about to be dialed. *)
EventNames(r, u) == u

(* The first request to take an upstream whose timer ended puts it back, so the others go elsewhere
   until it answers. No claim, no owner: the timer ends again by itself. *)
Taken(s) == IF s = "due" THEN "back" ELSE s

(* Requests differ only in their numbers, so they start in order. *)
Start(r) ==
    /\ req[r].st = "idle"
    /\ r > 1 => req[r - 1].st # "idle"
    /\ \E k \in Kinds, t \in Routes :
         req' = [req EXCEPT ![r] = [Idle EXCEPT !.st = "running", !.kind = k, !.route = t,
                                                !.remaining = Upstreams, !.up = {u \in Upstreams : Works(u)}]]
    /\ UNCHANGED <<path, endpoint, standing, changes, edits>>

Select(r) ==
    /\ WantsNext(r)
    /\ \E u \in Candidates(r) :
         LET left == req[r].remaining \ {u} IN
         /\ standing' = [standing EXCEPT ![u][endpoint[u]] = Taken(@)]
         /\ req' = [req EXCEPT ![r].remaining = left, ![r].dialed = Append(@, u), ![r].run[u] = "dialing",
                               ![r].ep[u] = endpoint[u],
                               ![r].named = IF req[r].dialed = <<>> THEN None ELSE EventNames(r, u)]
    /\ UNCHANGED <<path, endpoint, changes, edits>>

GiveUp(r) ==
    /\ WantsNext(r) /\ Running(req[r]) = {} /\ Candidates(r) = {}
    /\ req' = [req EXCEPT ![r].st = "done", ![r].result = "exhausted"]
    /\ UNCHANGED <<path, endpoint, standing, changes, edits>>

(***************************************************************************)
(* An attempt.                                                             *)
(***************************************************************************)
Dials(r, u) ==
    /\ req[r].run[u] = "dialing" /\ Doing(r, u) # "refusing"
    /\ req' = [req EXCEPT ![r].run[u] = "asked", ![r].sent = IF req[r].kind = "post" THEN @ + 1 ELSE @]
    /\ UNCHANGED <<path, endpoint, standing, changes, edits>>

(* An attempt ended and left the request without a response. *)
Ended(r, u, goesOn) ==
    [req EXCEPT ![r].run[u] = "off", ![r].quiet = @ \ {u}, ![r].proved = @ \ {u}, ![r].ep[u] = 0,
                ![r].st = IF goesOn THEN "running" ELSE "done", ![r].result = IF goesOn THEN "none" ELSE "failed"]

(* No answer: the dial failed, here or there, or the connection closed before a reply. *)
GivesNoAnswer(r, u) ==
    /\ \/ req[r].run[u] = "dialing" /\ Doing(r, u) = "refusing"
       \/ req[r].run[u] = "asked" /\ Doing(r, u) \in {"resets", "refusing"}
    /\ standing' = [standing EXCEPT ![u][req[r].ep[u]] = "back"]
    /\ req' = Ended(r, u, req[r].kind = "connect" \/ req[r].run[u] = "dialing")
    /\ UNCHANGED <<path, endpoint, changes, edits>>

(* The attempts to blame when another upstream opens the tunnel: silent all this while, at an address that
   has answered nobody in that time. If it answered others, the silence is about the site. One that replied
   with an error is not among them: a blocked site says nothing about the upstream that blocks it. *)
Beaten(r, u) == (req[r].quiet \ req[r].proved) \ {u}

(* Upstream u answered request r, which becomes `mine`. Every other attempt under way at that address has
   seen it work. In code: the address keeps the time of its last answer, and an attempt the time it began. *)
Heard(r, u, mine) == [s \in Requests |->
    IF s = r THEN mine
    ELSE IF req[s].run[u] # "off" /\ req[s].ep[u] = req[r].ep[u] THEN [req[s] EXCEPT !.proved = @ \cup {u}]
    ELSE req[s]]

(* What a request keeps once it is served or its client left: no property reads more. *)
Over(result, u) == [Idle EXCEPT !.st = "done", !.result = result, !.by = u]

(* The first response wins. The other attempts are closed in the same step. *)
Serves(r, u) ==
    /\ req[r].run[u] = "asked"
    /\ Doing(r, u) = "alive" \/ (Doing(r, u) = "error" /\ req[r].kind = "post")
    /\ standing' = [v \in Upstreams |-> [e \in Endpoints |->
                      IF v = u /\ e = req[r].ep[u] THEN "front"
                      ELSE IF v \in Beaten(r, u) /\ e = req[r].ep[v] THEN "back" ELSE standing[v][e]]]
    /\ req' = Heard(r, u, Over("served", u))
    /\ UNCHANGED <<path, endpoint, changes, edits>>

(* An error reply to a CONNECT. The upstream is there, and the request moves on. *)
RepliesError(r, u) ==
    /\ req[r].run[u] = "asked" /\ Doing(r, u) = "error" /\ req[r].kind = "connect"
    /\ standing' = [standing EXCEPT ![u][req[r].ep[u]] = "front"]
    /\ req' = Heard(r, u, [req[r] EXCEPT !.run[u] = "off", !.quiet = @ \ {u}, !.proved = @ \ {u}, !.ep[u] = 0,
                                          !.errors = @ \cup {u}])
    /\ UNCHANGED <<path, endpoint, changes, edits>>

(* Nothing for a few seconds, from the dial on. A slow answer looks the same as none. *)
FallsSilent(r, u) ==
    /\ req[r].kind = "connect" /\ req[r].run[u] # "off" /\ u \notin req[r].quiet
    /\ Doing(r, u) \in {"alive", "hung", "error"}
    /\ req' = [req EXCEPT ![r].quiet = @ \cup {u}]
    /\ UNCHANGED <<path, endpoint, standing, changes, edits>>

(* The response timeout. No other upstream did better, so it says nothing about this one. *)
TimesOut(r, u) ==
    /\ req[r].run[u] = "asked" /\ Doing(r, u) = "hung"
    /\ req[r].kind = "connect" => u \in req[r].quiet
    /\ req' = Ended(r, u, req[r].kind = "connect")
    /\ UNCHANGED <<path, endpoint, standing, changes, edits>>

ClientLeaves(r) ==
    /\ req[r].st = "running"
    /\ req' = [req EXCEPT ![r] = Over("gone", None)]
    /\ UNCHANGED <<path, endpoint, standing, changes, edits>>

(***************************************************************************)
(* The environment.                                                        *)
(***************************************************************************)
TimerEnds(u, e) ==
    /\ standing[u][e] = "back"
    /\ standing' = [standing EXCEPT ![u][e] = "due"]
    /\ UNCHANGED <<path, endpoint, req, changes, edits>>

ModeChanges(u, e) ==
    /\ changes < MaxModeChanges
    /\ e = endpoint[u] \/ \E r \in Requests : req[r].run[u] # "off" /\ req[r].ep[u] = e
    /\ \E m \in Modes \ {path[u][e]} : path' = [path EXCEPT ![u][e] = m]
    /\ changes' = changes + 1
    /\ req' = [r \in Requests |-> [req[r] EXCEPT !.up = @ \ {u}]]
    /\ UNCHANGED <<endpoint, standing, edits>>

(* The user points an upstream at another host, or back. *)
Edit(u) ==
    /\ edits < MaxEdits
    /\ edits' = edits + 1
    /\ endpoint' = [endpoint EXCEPT ![u] = 1 - @]
    /\ \E m \in Modes : path' = [path EXCEPT ![u][1 - endpoint[u]] = m]
    /\ req' = [r \in Requests |-> [req[r] EXCEPT !.up = @ \ {u}]]
    /\ UNCHANGED <<standing, changes>>

Attempt(r, u) == Dials(r, u) \/ GivesNoAnswer(r, u) \/ Serves(r, u) \/ RepliesError(r, u) \/ TimesOut(r, u)
Next == \/ \E r \in Requests : \/ Start(r) \/ Select(r) \/ GiveUp(r) \/ ClientLeaves(r)
                               \/ \E u \in Upstreams : Attempt(r, u) \/ FallsSilent(r, u)
        \/ \E u \in Upstreams : Edit(u) \/ \E e \in Endpoints : TimerEnds(u, e) \/ ModeChanges(u, e)

(* Nothing obliges a client to leave or a slow answer to be slow. *)
Fairness ==
    /\ \A r \in Requests : /\ WF_vars(Select(r) \/ GiveUp(r))
                           /\ \A u \in Upstreams : WF_vars(Attempt(r, u)) /\ WF_vars(FallsSilent(r, u))
    /\ \A u \in Upstreams, e \in Endpoints : WF_vars(TimerEnds(u, e))
Spec == Init /\ [][Next]_vars /\ Fairness

(***************************************************************************)
(* What must hold.                                                         *)
(***************************************************************************)
TypeOK == \A r \in Requests :
    /\ req[r].quiet \cup req[r].proved \subseteq Running(req[r])
    /\ req[r].st = "idle" => Running(req[r]) = {}

AskedOnce == \A r \in Requests : \A i, j \in 1..Len(req[r].dialed) : i # j => req[r].dialed[i] # req[r].dialed[j]

FailoverNamesDial == \A r \in Requests :
    req[r].named # None => req[r].named = req[r].dialed[Len(req[r].dialed)]

(* A request that may not be repeated is sent at most once. *)
NotReplayed == \A r \in Requests : req[r].sent <= 1

(* No attempt goes on for a request that has ended (#280). *)
NothingAfterEnd == \A r \in Requests : req[r].st = "done" => Running(req[r]) = {}

(* Two attempts run at once only when the earlier ones are silent, and only for a CONNECT. *)
CompanyInSilence == \A r \in Requests : Cardinality(Running(req[r])) > 1 =>
    /\ req[r].kind = "connect"
    /\ Running(req[r]) \ {req[r].dialed[Len(req[r].dialed)]} \subseteq req[r].quiet

(* A CONNECT fails only when no upstream worked throughout, or when one replied with an error and those
   that worked had stepped back. A hung upstream is not a reason. *)
LiveOneServes == \A r \in Requests : req[r].kind = "connect" /\ req[r].result \in {"exhausted", "failed"} =>
    req[r].up = {} \/ (req[r].errors # {} /\ req[r].up \subseteq req[r].remaining)

(* A request that may not be repeated moves on until it is sent. *)
UnsentMovesOn == \A r \in Requests : req[r].result = "exhausted" /\ req[r].errors = {} => req[r].remaining = {}
SentPostEnds == \A r \in Requests : req[r].kind = "post" /\ req[r].result = "failed" => req[r].sent = 1

Took(r, u) == req'[r].dialed # req[r].dialed /\ req'[r].run[u] = "dialing" /\ req[r].run[u] = "off"
On(r, u, e) == req[r].run[u] # "off" /\ req[r].ep[u] = e
StepsBack(u, e) == standing[u][e] # "back" /\ standing'[u][e] = "back"

(* An address steps back only when it gave no answer, when another upstream served a request it was
   asked first and left waiting, or when it is given its one try. *)
BlamedForCause == [][\A u \in Upstreams, e \in Endpoints : StepsBack(u, e) =>
    \E r \in Requests :
       \/ Took(r, u) /\ standing[u][e] = "due" /\ endpoint[u] = e
       \/ On(r, u, e) /\ req'[r].run[u] = "off" /\ path[u][e] \in {"refusing", "resets"}
       \/ /\ On(r, u, e) /\ u \in req[r].quiet \ req[r].proved
          /\ req'[r].result = "served" /\ req'[r].by # u]_vars

(* An answer is noted for every other attempt at that address, and for no attempt elsewhere. *)
Answers(r, u, e) == On(r, u, e) /\ (req'[r].by = u \/ (u \in req'[r].errors /\ u \notin req[r].errors))
WorkIsNoted == [][\A s \in Requests, u \in Upstreams, e \in Endpoints :
    On(s, u, e) /\ req'[s].run[u] # "off" =>
        (u \in req'[s].proved <=> u \in req[s].proved \/ \E r \in Requests \ {s} : Answers(r, u, e))]_vars

(* Only an answer from this address puts it in front. *)
FrontByAnswer == [][\A u \in Upstreams, e \in Endpoints :
    standing[u][e] # "front" /\ standing'[u][e] = "front" =>
        \E r \in Requests : On(r, u, e) /\ req'[r].run[u] = "off" /\ path[u][e] \in {"alive", "error"}]_vars

(* An upstream whose timer ended gets one request, not all of them. *)
ReturnsByOne == [][\A r \in Requests, u \in Upstreams :
    Took(r, u) => standing'[u][endpoint[u]] # "due"]_vars

(* An upstream that stepped back is asked only when nothing better is left and none has replied. *)
BackIsLast == [][\A r \in Requests, u \in Upstreams :
    Took(r, u) /\ Now(u) = "back" => req[r].errors = {} /\ \A v \in req[r].remaining : Now(v) = "back"]_vars

(* A PAC route is asked in its order, passing over only what stepped back. *)
PACOrderKept == [][\A r \in Requests, u \in Upstreams :
    Took(r, u) /\ req[r].route = "fixed" =>
        \A v \in req[r].remaining : v < u => Now(v) = "back" /\ Now(u) # "back"]_vars

RequestEnds == \A r \in Requests : (req[r].st = "running") ~> (req[r].st # "running")
(* No verdict, right or wrong, outlasts the timer. *)
BackEnds == \A u \in Upstreams, e \in Endpoints : (standing[u][e] = "back") ~> (standing[u][e] # "back")
=============================================================================
