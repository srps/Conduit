--------------------- MODULE UpstreamSelectionToday ---------------------
(***************************************************************************)
(* What the upstream chooser does at e86b6b87, to reproduce #310: one      *)
(* CONNECT without a PAC chain, its retries, and nothing else.             *)
(*                                                                         *)
(* The arithmetic is chooseProxyLocked's: two candidate indexes from       *)
(* preferredProxyIndex and selectionCounter, the lower EWMA latency wins,  *)
(* and an upstream with no sample scores as the slowest. No upstream       *)
(* reaches the breaker's five failures within one request, so every        *)
(* upstream stays a candidate and the breaker is left out.                 *)
(*                                                                         *)
(* This describes the code before the fix. It is a record of the bug, not  *)
(* a check: every invariant below is expected to fail.                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS N,           \* how many upstreams are enabled
          Cold,        \* the score of an upstream with no sample
          Scores,      \* the scores a sampled upstream may have
          MaxCounter   \* selectionCounter starts anywhere below this

Upstreams == 0..(N - 1)

VARIABLES score, live, preferred, counter,
          dialed,      \* the upstreams this request dialed, in order
          announced,   \* the upstreams its "switching to" log lines named
          result       \* "none", "open" or "failed"
vars == <<score, live, preferred, counter, dialed, announced, result>>

Init ==
    /\ score \in [Upstreams -> Scores \cup {Cold}]
    /\ live \in SUBSET Upstreams
    /\ live # {}
    /\ preferred \in Upstreams
    /\ counter \in 0..(MaxCounter - 1)
    /\ dialed = <<>> /\ announced = <<>> /\ result = "none"

(* chooseProxyLocked, with the counter already advanced. *)
Choice(pref, count) ==
    LET first == (pref + count) % N
        second == (pref + (count * 7) + 1) % N
    IN IF score[first] <= score[second] THEN first ELSE second

(* attemptTunnel: select, dial, and on failure switchToNextUpstream and go round again. *)
Attempt ==
    /\ result = "none"
    /\ LET u == Choice(preferred, counter + 1)
           next == (u + 1) % N
       IN /\ counter' = counter + 1
          /\ dialed' = Append(dialed, u)
          /\ IF u \in live
             THEN /\ result' = "open" /\ preferred' = u /\ UNCHANGED announced
             ELSE IF Len(dialed) + 1 < N
             THEN /\ preferred' = next /\ announced' = Append(announced, next) /\ UNCHANGED result
             ELSE /\ preferred' = u /\ result' = "failed" /\ UNCHANGED announced
    /\ UNCHANGED <<score, live>>

Next == Attempt

(* No upstream is asked twice by one request. *)
AskedOnce == \A i, j \in 1..Len(dialed) : i # j => dialed[i] # dialed[j]
(* The upstream a switch names is the one dialed next. *)
SwitchNamesDial == \A i \in 1..Len(announced) : i + 1 <= Len(dialed) => announced[i] = dialed[i + 1]
(* A request fails only when no upstream was live. *)
LiveOneReached == result # "failed"
=============================================================================
