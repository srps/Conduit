--------------------------- MODULE VPNDNSOverride ---------------------------
(***************************************************************************)
(* The helper's DNS entry (decision 0082): one temporary key of its own   *)
(* that makes macOS ask Conduit first, with or without a full-tunnel VPN, *)
(* served by a relay that fails over to a VPN's servers (decision 0049).  *)
(* SKILL.md maps actions to the Swift. Each helper event is one step: the *)
(* helper serves one event at a time, and each store call is atomic.      *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxVersions,
    MaxDisconnects,
    MaxGateFlaps,
    MaxIPv4Flaps,
    MaxLoopbackLists,
    MaxConfigdRestarts,
    MaxOwnerExits,
    MaxHelperCrashes,
    MaxRelayDeaths,
    MaxForwarderFaults,
    MaxDNSStops,
    MaxLostReplies,
    MaxRemovalRefusals,
    MaxProbeSocketFailures,
    MaxBusyCommands,
    MaxDNSEdits,
    MaxFollowOffs

ABSENT == 0
NONE == 0
LO == 100
LB == 101
NOHELD == 102
UNSURE == 103
\* The servers macOS asks without a full tunnel and without the entry.
NET == 104
Versions == 1..MaxVersions
NEVER == <<ABSENT, FALSE, FALSE>>

KeyTargetsRelay == TRUE
PerQueryFailover == TRUE
FiltersLoopback == TRUE
ForgetsServersOffVPN == TRUE
ServesLingeringKey == TRUE
WithholdsUnnamed == TRUE
TurnsWhenServersCome == TRUE
NoticesOwnKey == TRUE
WritesVPNKey == FALSE
WithdrawsOnExit == TRUE
WatchOwner == TRUE
IgnoresOwnKey == TRUE
ServersInUse == TRUE
HoldsForRelease == TRUE
HoldsBehindHeld == TRUE
TracksUnconfirmed == TRUE
HoldsWithNothingToAsk == TRUE
TracksPendingCleanup == TRUE
KeepsRelayWhilePending == TRUE
ProbeBounded == TRUE
SticksRealQueryFailure == TRUE
StopsBeforePublish == TRUE
AgeGate == TRUE
Watchdog == TRUE
RetriesExpiry == TRUE
RechecksPerTransport == TRUE
PassesAfterRestart == TRUE
\* Which passes are asked for is tracked only where a restart can happen, which keeps the other checks' state spaces small.
TracksPasses == MaxDNSEdits > 0
\* unverifiedSecondsToWithdraw over tickSeconds: the ticks a key may go without a confirmed answer.
UnverifiedTicks == 3

VARIABLES
    vkey,
    svc,
    ver,
    vgate,
    okey,
    h,
    watch,
    relay,
    fwd,
    app,
    budget,
    ghost

vars == <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, app, budget, ghost>>

HFresh(up, seen) == [up |-> up, pub |-> FALSE, want |-> FALSE, tun |-> NONE, owner |-> 0, port |-> 0, seen |-> seen,
                     srv |-> NONE, probeOK |-> FALSE, refused |-> 0, silent |-> 0, unverified |-> 0,
                     pending |-> FALSE, sockFails |-> FALSE, failing |-> {}, stopPending |-> FALSE,
                     busy |-> FALSE, wdOff |-> FALSE]
\* `asked`: the tunnel the helper may still answer for, NONE when it holds none, UNSURE until a reply says which.
FreshApp(id, dns) == [alive |-> TRUE, id |-> id, dns |-> dns, view |-> NONE, snap |-> NEVER,
                      live |-> NONE, held |-> NOHELD, taken |-> NONE, asked |-> NONE,
                      req |-> "none", reqN |-> NONE, follow |-> TRUE, port |-> 0, askedPort |-> 0,
                      restarting |-> FALSE, due |-> TracksPasses]

Init ==
    /\ \/ vkey = 1 /\ svc = TRUE /\ ver = 1 /\ vgate = TRUE
       \/ vkey = ABSENT /\ svc = FALSE /\ ver = 0 /\ vgate = FALSE
    /\ okey = FALSE
    /\ h = HFresh(TRUE, <<vkey, svc>>) /\ watch = FALSE
    /\ relay = "off" /\ fwd = "answers"
    /\ app = FreshApp(1, "opening")
    /\ budget = [disc |-> MaxDisconnects, flaps |-> MaxGateFlaps, v4flaps |-> MaxIPv4Flaps, inflap |-> FALSE,
                 lb |-> MaxLoopbackLists, cfg |-> MaxConfigdRestarts, exits |-> MaxOwnerExits,
                 crashes |-> MaxHelperCrashes, relay |-> MaxRelayDeaths, fwd |-> MaxForwarderFaults,
                 stops |-> MaxDNSStops, lost |-> MaxLostReplies, refusals |-> MaxRemovalRefusals,
                 sock |-> MaxProbeSocketFailures, busy |-> MaxBusyCommands, edits |-> MaxDNSEdits,
                 unfollow |-> MaxFollowOffs]
    /\ ghost = [vwritten |-> FALSE, askedStopped |-> FALSE, askedUnfollowed |-> FALSE]

OwnerAlive == app.alive /\ app.id = h.owner
ExitPending == watch /\ ~OwnerAlive
\* The helper's one loop, unless a command holds it.
LoopFree == h.up /\ ~h.busy
HelperFree == LoopFree /\ ~ExitPending
HelperCurrent == h.seen = <<vkey, svc>>
Up(rl) == rl \in {"conduit", "vpn"}
RelayUp == Up(relay)
\* What the relay finds on the port it was given: an edit can have moved the forwarder to another one.
Conduit == IF fwd # "silent" /\ h.port # app.port THEN "refuses" ELSE fwd
ConduitServes == Conduit = "answers"
\* A full tunnel is primary (`svc`) and publishes servers it can be asked on.
VPNUsable == svc /\ vkey \in Versions
\* A forwarder that answers the probe name but loses real queries: all of them ("probeOnly"), or those over TCP
\* ("tcpLost"). It passes the relay's own probe, so those lookups wait on it.
Transports == {"udp", "tcp"}
Partial == {"probeOnly", "tcpLost"}
LosesOn(t) == Conduit = "probeOnly" \/ (Conduit = "tcpLost" /\ t = "tcp")
RecheckOver(t) == IF RechecksPerTransport THEN t ELSE "udp"
\* A query the relay sends to a Conduit that refuses or stays silent goes to the VPN's servers instead, when it has any.
UsingFailover == h.srv # NONE /\ (relay = "vpn" \/ (relay = "conduit" /\ Conduit \in {"refuses", "silent"} /\ PerQueryFailover))
Answers ==
    IF ~KeyTargetsRelay THEN ConduitServes
    ELSE CASE relay = "vpn" -> h.srv = vkey
           [] relay = "conduit" -> ConduitServes \/ (UsingFailover /\ h.srv = vkey)
           [] OTHER -> FALSE
AppAwake == app.alive /\ fwd # "silent"

-----------------------------------------------------------------------------

\* The publisher's own steps, over a record of what it may change: [h, relay, okey].
Pub(hh, rl, ok) == [h |-> hh, relay |-> rl, okey |-> ok]

\* F(v), with v worked out once. Under ENABLED, which the fairness and `Terminal` use, TLC works out an argument again
\* at each use. The steps below take one another's results, so without this TLC needs over ten times as long.
Once(v, F(_)) == CHOOSE y \in {F(x) : x \in {v}} : TRUE

\* `setMode`: the VPN's servers can be turned to only while there are some.
ToVPN(hh, rl) == IF Up(rl) /\ hh.srv # NONE THEN "vpn" ELSE rl
ToConduit(hh, rl) == IF Up(rl) /\ ~hh.pending /\ hh.failing = {} THEN "conduit" ELSE rl

\* Without a full tunnel the relay knows no server but Conduit, except behind a key that should be gone: its lookups go to
\* the network's own servers, as they would without it.
DirectServers(hh) == IF hh.pending /\ ServesLingeringKey THEN NET ELSE NONE
\* The same as a cleanup begins or ends, by the network the helper last saw.
Redirected(hh) == IF hh.seen[2] \/ ~ForgetsServersOffVPN THEN hh ELSE [hh EXCEPT !.srv = DirectServers(hh)]

\* The relay gets a full tunnel's servers, without loopback ones. It turns to them at once when Conduit already missed a
\* probe or lost lookups, or behind a key that should be gone.
Routed(before) == Once(before, LAMBDA p :
    LET srv == CASE svc /\ vkey \in Versions -> vkey
                 [] svc /\ vkey = LB /\ ~FiltersLoopback -> LB
                 [] ~svc /\ ~ForgetsServersOffVPN -> p.h.srv
                 [] ~svc -> DirectServers(p.h)
                 [] OTHER -> NONE
        hh == [p.h EXCEPT !.seen = <<vkey, svc>>, !.srv = srv, !.failing = IF svc THEN @ ELSE {}]
        missed == hh.pending \/ hh.refused > 0 \/ hh.silent > 0 \/ hh.failing # {}
    IN [p EXCEPT !.h = hh, !.relay = CASE srv = NONE /\ @ = "vpn" -> "conduit"
                                       [] TurnsWhenServersCome /\ missed -> ToVPN(hh, @)
                                       [] OTHER -> @])

\* No full tunnel, or the one Conduit named, with the servers it named. A key without a usable server names nothing.
Named(hh) == \/ ~svc
             \/ hh.tun # NONE /\ hh.tun = vkey
             \/ ~WithholdsUnnamed /\ hh.tun = NONE /\ vkey = LB
Ready(hh, rl) ==
    /\ hh.want /\ Named(hh) /\ Up(rl) /\ hh.probeOK
    /\ (~AgeGate \/ hh.unverified < UnverifiedTicks)
    /\ ~(StopsBeforePublish /\ hh.stopPending)

\* The halves still failing once the helper has read the relay's counts and rechecked: those whose lookups were lost
\* while the relay sent them to Conduit, and those already failing whose recheck goes unanswered. Without a VPN's
\* servers a lookup may just be slow, so none counts.
Lost(hh, rl) == IF ~svc THEN {} ELSE
    {t \in Transports : \/ rl = "conduit" /\ LosesOn(t)
                        \/ SticksRealQueryFailure /\ t \in hh.failing /\ LosesOn(RecheckOver(t))}

\* One probe, `dt` ticks after the last. The key is withdrawn after two refused or three silent ticks, or at the bound.
\* A failed probe socket leaves the streaks and the mode alone but confirms nothing.
\* Real queries a partial forwarder lost while the relay sent them to it count the tick as silent, and so does every
\* later answered probe until the recheck, a real question asked of the forwarder directly over the half that lost it,
\* is answered.
Confirmed(before, dt) == Once(before, LAMBDA p :
    LET hh == p.h
        lost == Lost(hh, p.relay)
        probe == CASE ~Up(p.relay) -> "notRunning" [] hh.sockFails -> "failed"
                   [] Conduit \in Partial -> IF lost # {} THEN "silent" ELSE "answers" [] OTHER -> Conduit
        aged == IF hh.unverified + dt < UnverifiedTicks THEN hh.unverified + dt ELSE UnverifiedTicks
        within == ~ProbeBounded \/ hh.unverified + dt < UnverifiedTicks
    IN CASE probe \in {"notRunning", "failed"} ->
              [p EXCEPT !.h = [@ EXCEPT !.unverified = aged, !.probeOK = @ /\ within]]
         [] probe = "refuses" ->
              [p EXCEPT !.h = [@ EXCEPT !.refused = IF @ < 2 THEN @ + 1 ELSE 2, !.silent = 0, !.unverified = aged,
                                        !.probeOK = @ /\ hh.refused + 1 < 2 /\ within],
                        !.relay = ToVPN(hh, @)]
         [] probe = "silent" ->
              [p EXCEPT !.h = [@ EXCEPT !.silent = IF @ < 3 THEN @ + 1 ELSE 3, !.refused = 0, !.unverified = aged,
                                        !.probeOK = @ /\ hh.silent + 1 < 3 /\ within,
                                        !.failing = IF Conduit \in Partial THEN lost ELSE IF SticksRealQueryFailure THEN @ ELSE {}],
                        !.relay = ToVPN(hh, @)]
         [] OTHER ->
              LET ok == [hh EXCEPT !.refused = 0, !.silent = 0, !.unverified = 0, !.probeOK = TRUE, !.failing = {}]
              IN [p EXCEPT !.h = ok, !.relay = ToConduit(ok, @)])

\* A removal the store refuses, which closing the session does not complete either, leaves the key in place and the
\* cleanup pending until a later try succeeds. Such a key keeps naming the relay, which turns to the VPN's servers.
\* A relay stop deferred for it runs as the cleanup completes, before anything can be published.
Removed(p, r) ==
    IF ~(p.h.pub \/ p.h.pending) THEN p
    ELSE IF r /\ p.okey
         THEN LET kept == Redirected([p.h EXCEPT !.pub = FALSE, !.pending = TracksPendingCleanup])
              IN [h |-> kept, relay |-> IF TracksPendingCleanup THEN ToVPN(kept, p.relay) ELSE p.relay, okey |-> TRUE]
         ELSE LET stops == p.h.stopPending /\ StopsBeforePublish
                  gone == Redirected([p.h EXCEPT !.pub = FALSE, !.pending = FALSE, !.stopPending = @ /\ ~stops])
              IN [h |-> gone, okey |-> FALSE,
                  relay |-> IF stops THEN "off" ELSE IF gone.srv = NONE /\ p.relay = "vpn" THEN "conduit" ELSE p.relay]

\* Publishes, republishes or withdraws the key to match what holds. Nothing is published while a cleanup is pending.
Reconciled(before, r) == Once(before, LAMBDA p :
    LET q == IF p.h.pending THEN Removed(p, r) ELSE p
    IN IF q.h.pending THEN q
       ELSE IF ~Ready(q.h, q.relay) THEN Removed(q, r)
       ELSE [q EXCEPT !.h = [@ EXCEPT !.pub = TRUE], !.okey = @ \/ ~q.h.pub \/ NoticesOwnKey])

Dropped(p, r) == Removed([p EXCEPT !.h = [@ EXCEPT !.want = FALSE, !.tun = NONE, !.owner = 0, !.probeOK = FALSE,
                                                   !.refused = 0, !.silent = 0, !.unverified = 0]], r)
\* `endRelay`: a key whose cleanup is pending keeps the relay up until the cleanup completes.
Ended(p, r) ==
    LET q == Dropped(p, r)
    IN IF q.h.pending /\ KeepsRelayWhilePending
       THEN [q EXCEPT !.h = [@ EXCEPT !.stopPending = TRUE], !.relay = ToVPN(q.h, @)]
       ELSE [q EXCEPT !.h = [@ EXCEPT !.stopPending = FALSE], !.relay = "off"]
\* `startRelay` on the forwarder's port, for whoever asks.
Started(p) ==
    [p EXCEPT !.h = [@ EXCEPT !.port = app.port, !.stopPending = @ /\ ~StopsBeforePublish],
              !.relay = IF Up(@) THEN @ ELSE "conduit"]
Serve(p, r) ==
    LET same == p.h.want /\ p.h.owner = app.id /\ Up(p.relay) /\ p.h.port = app.port
        asked == Routed([Started(p) EXCEPT
                     !.h = [@ EXCEPT !.want = TRUE, !.tun = app.reqN, !.owner = app.id, !.probeOK = @ /\ same,
                                     !.refused = IF same THEN @ ELSE 0, !.silent = IF same THEN @ ELSE 0,
                                     !.unverified = IF same THEN @ ELSE 0]])
    IN Reconciled(IF asked.h.probeOK THEN asked ELSE Confirmed(asked, 0), r)
RelayOnly(p, r) == LET q == Routed(Dropped(Started(p), r)) IN [q EXCEPT !.relay = ToConduit(q.h, @)]

\* One step of the publisher. `r`: the store refuses the removal it makes, if it makes one.
Step(P(_), extra) ==
    \E r \in (IF okey /\ budget.refusals > 0 THEN BOOLEAN ELSE {FALSE}) :
        \E p \in {P(r)} :
            /\ r => (p.okey /\ ~p.h.pub)
            /\ h' = p.h /\ relay' = p.relay /\ okey' = p.okey
            /\ budget' = [extra EXCEPT !.refusals = IF r THEN @ - 1 ELSE @]
            /\ LET writes == WritesVPNKey /\ svc /\ p.h.pub /\ ~h.pub
               IN vkey' = (IF writes THEN LO ELSE vkey) /\ ghost' = [ghost EXCEPT !.vwritten = @ \/ writes]
Now == Pub(h, relay, okey)

-----------------------------------------------------------------------------

\* The tunnel a request names: the one whose servers are all in `use`.
AskTun(a, use) == IF a.dns = "on" /\ a.follow /\ vgate /\ a.view \in Versions /\ (use = a.view \/ ~ServersInUse)
                  THEN a.view ELSE NONE
\* A held set takes the servers it drops out of use before it is applied.
CurTun(a) == IF a.held \in {NOHELD, a.view} \/ ~ServersInUse THEN AskTun(a, a.live) ELSE NONE
CanAsk(a) == a.dns \in {"on", "kept"} /\ ~a.restarting
\* Whether the helper must first let go of a tunnel that `set` stops serving. With nothing to ask, in a Stop or a restart,
\* that waits for the Stop's answer or for the next request.
Releases(a, set) ==
    /\ HoldsForRelease /\ a.asked # NONE
    /\ IF CanAsk(a) THEN a.asked = UNSURE \/ a.asked # AskTun(a, set) ELSE HoldsWithNothingToAsk

Sent(a, req, tun) == [a EXCEPT !.req = req, !.reqN = tun, !.due = FALSE, !.askedPort = a.port,
                               !.asked = IF ~TracksUnconfirmed THEN tun ELSE IF @ = tun THEN @ ELSE UNSURE]
\* A gate change or a reading asks for a pass, whatever set it leads to.
Told(a) == [a EXCEPT !.due = @ \/ (TracksPasses /\ a.alive /\ a.dns # "off")]
Done(a) == [a EXCEPT !.req = "none", !.reqN = NONE]
\* A Stop ends with the forwarder down, whether or not the helper answered.
Stopped(a) == Done([a EXCEPT !.dns = "off", !.live = NONE, !.held = NOHELD, !.taken = NONE, !.view = NONE, !.asked = NONE])
Replied(a) == IF a.req = "stop" THEN Stopped(a) ELSE Done([a EXCEPT !.asked = a.reqN])
Failed(a) == IF a.req = "stop" THEN Stopped(a) ELSE Done(a)

-----------------------------------------------------------------------------

ClientRewrite ==
    /\ svc /\ vkey # ABSENT /\ ver < MaxVersions
    /\ ver' = ver + 1 /\ vkey' = ver + 1
    /\ UNCHANGED <<svc, vgate, okey, h, watch, relay, fwd, app, budget, ghost>>

ClientLoopback ==
    /\ svc /\ vkey \in Versions /\ budget.lb > 0
    /\ vkey' = LB /\ budget' = [budget EXCEPT !.lb = @ - 1]
    /\ UNCHANGED <<svc, ver, vgate, okey, h, watch, relay, fwd, app, ghost>>

ClientDelete ==
    /\ svc /\ budget.disc > 0
    /\ svc' = FALSE /\ vkey' = ABSENT /\ vgate' = FALSE /\ app' = Told(app)
    /\ budget' = [budget EXCEPT !.disc = @ - 1]
    /\ UNCHANGED <<ver, okey, h, watch, relay, fwd, ghost>>

ClientPublishDNS ==
    /\ ~svc /\ ~budget.inflap /\ vkey = ABSENT /\ ver < MaxVersions
    /\ ver' = ver + 1 /\ vkey' = ver + 1
    /\ UNCHANGED <<svc, vgate, okey, h, watch, relay, fwd, app, budget, ghost>>

ClientPublishIPv4 ==
    /\ ~svc /\ ~budget.inflap /\ vkey \in Versions
    /\ svc' = TRUE /\ vgate' = TRUE /\ app' = Told(app)
    /\ UNCHANGED <<vkey, ver, okey, h, watch, relay, fwd, budget, ghost>>

ClientIPv4Flap ==
    /\ svc /\ vkey # ABSENT /\ budget.v4flaps > 0
    /\ svc' = FALSE /\ budget' = [budget EXCEPT !.v4flaps = @ - 1, !.inflap = TRUE]
    /\ UNCHANGED <<vkey, ver, vgate, okey, h, watch, relay, fwd, app, ghost>>

ClientIPv4Back ==
    /\ budget.inflap
    /\ svc' = TRUE /\ budget' = [budget EXCEPT !.inflap = FALSE]
    /\ UNCHANGED <<vkey, ver, vgate, okey, h, watch, relay, fwd, app, ghost>>

GateFlap ==
    /\ vgate /\ budget.flaps > 0
    /\ vgate' = FALSE /\ budget' = [budget EXCEPT !.flaps = @ - 1] /\ app' = Told(app)
    /\ UNCHANGED <<vkey, svc, ver, okey, h, watch, relay, fwd, ghost>>

GateBack ==
    /\ ~vgate /\ svc
    /\ vgate' = TRUE /\ app' = Told(app)
    /\ UNCHANGED <<vkey, svc, ver, okey, h, watch, relay, fwd, budget, ghost>>

\* configd drops every temporary key when it restarts; the client writes its own keys back unchanged.
ConfigdRestart ==
    /\ okey /\ budget.cfg > 0
    /\ okey' = FALSE /\ budget' = [budget EXCEPT !.cfg = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, h, watch, relay, fwd, app, ghost>>

-----------------------------------------------------------------------------

OwnerExit ==
    /\ app.alive /\ budget.exits > 0
    /\ app' = [FreshApp(app.id, "off") EXCEPT !.alive = FALSE, !.follow = app.follow, !.port = app.port]
    /\ fwd' = "refuses" /\ budget' = [budget EXCEPT !.exits = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, ghost>>

AppLaunch ==
    /\ ~app.alive
    /\ app' = [FreshApp(app.id + 1, "off") EXCEPT !.follow = app.follow, !.port = app.port]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, budget, ghost>>

\* A crash or SIGTERM. configd removes a dead session's temporary keys as the session's port dies. The helper keeps no
\* file, so it comes back with nothing published and no relay.
HelperDown ==
    /\ h.up /\ budget.crashes > 0
    /\ h' = HFresh(FALSE, h.seen) /\ okey' = FALSE /\ relay' = "off" /\ watch' = FALSE
    /\ budget' = [budget EXCEPT !.crashes = @ - 1]
    /\ app' = IF app.alive /\ app.req # "none" THEN Failed(app) ELSE app
    /\ fwd' = IF app.alive /\ app.req = "stop" THEN "refuses" ELSE fwd
    /\ UNCHANGED <<vkey, svc, ver, vgate, ghost>>

RelayDies ==
    /\ RelayUp /\ budget.relay > 0
    /\ relay' = "dead" /\ budget' = [budget EXCEPT !.relay = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, fwd, app, ghost>>

ForwarderFault(f) ==
    /\ app.alive /\ app.dns # "off" /\ fwd = "answers" /\ budget.fwd > 0
    /\ fwd' = f /\ budget' = [budget EXCEPT !.fwd = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, app, ghost>>

\* A synchronous command holds the helper's loop: no tick, sync or request runs until it ends, but time passes.
HBusy ==
    /\ HelperFree /\ budget.busy > 0
    /\ h' = [h EXCEPT !.busy = TRUE] /\ budget' = [budget EXCEPT !.busy = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, fwd, app, ghost>>

HBusyEnd ==
    /\ h.up /\ h.busy
    /\ h' = [h EXCEPT !.busy = FALSE, !.wdOff = FALSE]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, fwd, app, budget, ghost>>

\* A tick's worth of time while the loop is held. The watchdog thread removes a published key once it has gone the
\* bound without a confirmed answer, between the loop's steps, and the publication ends with it. A removal the store
\* refuses stays due, and the next wake, 250 ms later and so within the same tick, tries it again.
Elapse ==
    /\ h.up /\ h.busy /\ h.want /\ h.unverified <= UnverifiedTicks
    /\ LET due == Watchdog /\ okey /\ h.pub /\ ~h.wdOff /\ h.unverified + 1 >= UnverifiedTicks
       IN \E r \in (IF due /\ budget.refusals > 0 THEN BOOLEAN ELSE {FALSE}) :
            LET removed == due /\ (~r \/ RetriesExpiry)
            IN /\ h' = [h EXCEPT !.unverified = @ + 1, !.pub = @ /\ ~removed, !.wdOff = @ \/ (r /\ ~removed)]
               /\ okey' = IF removed THEN FALSE ELSE okey
               /\ budget' = IF r THEN [budget EXCEPT !.refusals = @ - 1] ELSE budget
    /\ UNCHANGED <<vkey, svc, ver, vgate, watch, relay, fwd, app, ghost>>

\* The helper's own probe socket fails (EMFILE, say) until it recovers; the environment is not fair.
ProbeSocketFails ==
    /\ h.up /\ ~h.sockFails /\ budget.sock > 0
    /\ h' = [h EXCEPT !.sockFails = TRUE] /\ budget' = [budget EXCEPT !.sock = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, fwd, app, ghost>>

ProbeSocketRecovers ==
    /\ h.up /\ h.sockFails
    /\ h' = [h EXCEPT !.sockFails = FALSE]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, fwd, app, budget, ghost>>

ForwarderRecovers ==
    /\ app.alive /\ app.dns # "off" /\ fwd # "answers" /\ ~app.restarting
    /\ fwd' = "answers"
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, app, budget, ghost>>

-----------------------------------------------------------------------------

\* A request, served whole: a `serve-dns` that finds Conduit answering returns with the key published. `lost`: the reply
\* does not reach the app.
HAccept(lost) ==
    /\ HelperFree /\ app.alive /\ app.req # "none"
    /\ lost => (app.req # "stop" /\ budget.lost > 0)
    /\ LET P(r) == CASE app.req = "serve" -> Serve(Now, r)
                     [] app.req = "relay" -> RelayOnly(Now, r)
                     [] OTHER -> Ended(Now, r)
       IN Step(P, IF lost THEN [budget EXCEPT !.lost = @ - 1] ELSE budget)
    /\ watch' = (WatchOwner /\ app.req = "serve")
    /\ app' = IF lost THEN Failed(app) ELSE Replied(app)
    /\ fwd' = IF app.req = "stop" THEN "refuses" ELSE fwd
    /\ UNCHANGED <<svc, ver, vgate>>

\* A store notification, or any event of the loop while something is left to do, a pending cleanup included.
HSync ==
    /\ HelperFree
    /\ \/ ~HelperCurrent
       \/ h.pending
       \/ h.pub # Ready(h, relay)
       \/ (NoticesOwnKey /\ h.pub /\ ~okey)
    /\ LET P(r) == Reconciled(Routed(Now), r) IN Step(P, budget)
    /\ UNCHANGED <<svc, ver, vgate, watch, fwd, app>>

HTick ==
    /\ HelperFree /\ h.want
    /\ LET P(r) == Reconciled(Confirmed(Routed(Now), 1), r) IN Step(P, budget)
    /\ UNCHANGED <<svc, ver, vgate, watch, fwd, app>>

\* Without StopsBeforePublish: the helper stopped a deferred relay after the event that completed the cleanup,
\* whatever that event had published, and a Start did not cancel it.
HDeferredStop ==
    /\ LoopFree /\ h.stopPending /\ ~h.pending
    /\ h' = [h EXCEPT !.stopPending = FALSE] /\ relay' = "off"
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, fwd, app, budget, ghost>>

\* Until the next answered probe the lookups wait on the VPN's servers, when there are any.
HRelayRestart ==
    /\ LoopFree /\ relay = "dead"
    /\ LET q == Routed([Now EXCEPT !.relay = "conduit"])
           P(r) == Reconciled(IF h.want \/ h.pending \/ h.failing # {} THEN [q EXCEPT !.relay = ToVPN(q.h, @)] ELSE q, r)
       IN Step(P, budget)
    /\ UNCHANGED <<svc, ver, vgate, watch, fwd, app>>

HOwnerExit ==
    /\ LoopFree /\ ExitPending
    /\ watch' = FALSE
    /\ LET P(r) == IF WithdrawsOnExit THEN Ended(Now, r) ELSE Now IN Step(P, budget)
    /\ UNCHANGED <<svc, ver, vgate, fwd, app>>

HStart ==
    /\ ~h.up
    /\ h' = HFresh(TRUE, <<vkey, svc>>)
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, fwd, app, budget, ghost>>

-----------------------------------------------------------------------------

Snap == IF IgnoresOwnKey THEN <<vkey, svc, FALSE>> ELSE <<vkey, svc, okey>>
\* The monitor reads the VPN's own key as it is; the parser ignores Conduit's key by its service id.
ReadingOf ==
    IF ~IgnoresOwnKey /\ okey THEN LO
    ELSE IF svc /\ vkey \in Versions THEN vkey ELSE NONE

AppRead ==
    /\ AppAwake /\ app.dns # "off" /\ app.snap # Snap
    /\ app' = [app EXCEPT !.view = ReadingOf, !.snap = Snap, !.due = TracksPasses]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, budget, ghost>>

\* A kept Stop keeps the monitor and the live set (c9bfbd1); any other Stop ends them as it begins.
NewSet == IF app.dns \notin {"opening", "on", "kept"} \/ ~vgate \/ ~app.follow THEN NONE
          ELSE IF app.view # NONE THEN app.view
          ELSE app.taken

\* A set that takes a tunnel's servers out of use waits until the helper has let go of that tunnel, one that lands while
\* a request is out waits for its reply, and one behind a held set replaces it. Every take asks for a pass.
Take(a, set) ==
    LET hold == a.req \in {"serve", "relay"} \/ Releases(a, set) \/ (HoldsBehindHeld /\ a.held # NOHELD)
    IN [a EXCEPT !.taken = set, !.held = IF hold THEN set ELSE @, !.live = IF hold THEN @ ELSE set, !.due = TracksPasses]

AppTake ==
    /\ AppAwake /\ NewSet # app.taken
    /\ app' = Take(app, NewSet)
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, budget, ghost>>

\* `dns.followVPNResolvers` turned off: the detection stops following and the empty set is taken in the same turn.
AppFollowOff ==
    /\ AppAwake /\ app.follow /\ budget.unfollow > 0
    /\ app' = Take([app EXCEPT !.follow = FALSE], NONE)
    /\ budget' = [budget EXCEPT !.unfollow = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, ghost>>

\* A DNS section edit restarts the forwarder: its listeners close and rebind while it stays admitted, so the monitor,
\* the live set and a held set stay, and the relay's lookups to Conduit are refused until the rebind.
AppRestartBegin ==
    /\ AppAwake /\ app.dns = "on" /\ ~app.restarting /\ fwd = "answers" /\ budget.edits > 0
    /\ app' = [app EXCEPT !.restarting = TRUE] /\ fwd' = "refuses"
    /\ budget' = [budget EXCEPT !.edits = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, ghost>>

\* The rebind lands, on the same port or another one, and the reload asks for a pass.
AppRestartEnd ==
    /\ app.alive /\ app.restarting
    /\ \E port \in {0, 1} :
        app' = [app EXCEPT !.restarting = FALSE, !.port = port, !.due = @ \/ PassesAfterRestart]
    /\ fwd' = "answers"
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, budget, ghost>>

\* A pass, asked for or periodic: it says again what Conduit wants now. Asking for what the helper does is free.
AppAsk ==
    /\ AppAwake /\ app.req = "none" /\ CanAsk(app)
    /\ app' = IF app.dns = "on" THEN Sent(app, "serve", CurTun(app)) ELSE Sent(app, "relay", NONE)
    /\ ghost' = [ghost EXCEPT !.askedStopped = @ \/ (app'.req = "serve" /\ app.dns # "on"),
                              !.askedUnfollowed = @ \/ (app'.reqN # NONE /\ ~app.follow)]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, budget>>

AppApplyHeld ==
    /\ AppAwake /\ app.req = "none" /\ app.held # NOHELD /\ ~Releases(app, app.held)
    /\ app' = [app EXCEPT !.live = app.held, !.held = NOHELD, !.due = TracksPasses]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, budget, ghost>>

\* A pass asked for that finds nothing it can ask.
AppPassIdle ==
    /\ AppAwake /\ app.due /\ app.req = "none" /\ ~CanAsk(app)
    /\ app' = [app EXCEPT !.due = FALSE]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, budget, ghost>>

\* A call that never reaches the helper: it is down, or, for a request that asks for something, it served others too long.
AppCallFails ==
    /\ app.alive /\ app.req # "none"
    /\ ~h.up \/ (app.req # "stop" /\ budget.lost > 0)
    /\ app' = Failed(app)
    /\ budget' = IF h.up THEN [budget EXCEPT !.lost = @ - 1] ELSE budget
    /\ fwd' = IF app.req = "stop" THEN "refuses" ELSE fwd
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, ghost>>

\* openForwarder: the forwarder is up and the monitor reads, so the VPN's servers can be in use, and the helper is asked
\* for nothing yet. A Start of the proxy with DNS stays here until the proxy is up (decision 0086).
AppOpenDNS ==
    /\ AppAwake /\ app.dns = "off" /\ app.req = "none"
    /\ app' = [app EXCEPT !.dns = "opening", !.snap = NEVER] /\ fwd' = "answers"
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, budget, ghost>>

\* serveSystemDNS: the first request. It names the tunnel at once when its servers are in use.
AppStartDNS ==
    /\ AppAwake /\ app.dns \in {"opening", "kept"} /\ app.req = "none"
    /\ LET on == [app EXCEPT !.dns = "on"] IN app' = Sent(on, "serve", CurTun(on))
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, budget, ghost>>

\* A Stop, or a Start whose proxy cannot bind, which takes down the DNS it opened.
AppStop ==
    /\ AppAwake /\ app.dns \in {"opening", "on", "kept"} /\ ~app.restarting /\ budget.stops > 0
    /\ app' = [app EXCEPT !.dns = "stopping"] /\ budget' = [budget EXCEPT !.stops = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, ghost>>

\* endSystemDNS: `stop-dns-relay`, after any request still out; or, while a service an older version left on 127.0.0.1
\* could not be put back, the relay alone, with the forwarder serving on (decision 0053).
AppEndDNS ==
    /\ AppAwake /\ app.dns = "stopping" /\ app.req = "none"
    /\ \/ app' = [Sent(app, "stop", NONE) EXCEPT !.dns = "stop_wait"]
       \/ app' = [Sent(app, "relay", NONE) EXCEPT !.dns = "kept"]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, fwd, budget, ghost>>

-----------------------------------------------------------------------------

ClientNext == ClientRewrite \/ ClientLoopback \/ ClientDelete \/ ClientPublishDNS \/ ClientPublishIPv4
              \/ ClientIPv4Flap \/ ClientIPv4Back \/ GateFlap \/ GateBack \/ ConfigdRestart
EnvNext == OwnerExit \/ AppLaunch \/ HelperDown \/ RelayDies \/ ForwarderRecovers
           \/ ForwarderFault("refuses") \/ ForwarderFault("silent") \/ ForwarderFault("probeOnly")
           \/ ForwarderFault("tcpLost")
           \/ ProbeSocketFails \/ ProbeSocketRecovers \/ HBusy \/ Elapse
HelperNext == HAccept(FALSE) \/ HAccept(TRUE) \/ HSync \/ HTick \/ HDeferredStop \/ HRelayRestart
              \/ HOwnerExit \/ HStart \/ HBusyEnd
AppNext == AppRead \/ AppTake \/ AppAsk \/ AppApplyHeld \/ AppPassIdle \/ AppCallFails
           \/ AppOpenDNS \/ AppStartDNS \/ AppStop \/ AppEndDNS \/ AppFollowOff \/ AppRestartBegin \/ AppRestartEnd

Terminal == ~ENABLED (ClientNext \/ EnvNext \/ HelperNext \/ AppNext) /\ UNCHANGED vars

Next == ClientNext \/ EnvNext \/ HelperNext \/ AppNext \/ Terminal

\* Only the helper is fair: a crashed or stalled app may never act.
Fairness ==
    /\ WF_vars(HSync) /\ WF_vars(HTick) /\ WF_vars(HRelayRestart) /\ WF_vars(HOwnerExit)
    /\ WF_vars(HStart) /\ WF_vars(HBusyEnd) /\ WF_vars(HDeferredStop)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------

TypeOK ==
    /\ vkey \in {ABSENT, LB} \cup Versions /\ svc \in BOOLEAN /\ ver \in {0} \cup Versions /\ vgate \in BOOLEAN
    /\ okey \in BOOLEAN /\ h.up \in BOOLEAN /\ h.pub \in BOOLEAN /\ h.want \in BOOLEAN /\ h.tun \in {NONE} \cup Versions
    /\ h.srv \in {NONE, LB, NET} \cup Versions /\ h.port \in {0, 1}
    /\ h.refused \in 0..2 /\ h.silent \in 0..3 /\ h.unverified \in 0..(UnverifiedTicks + 1)
    /\ h.pending \in BOOLEAN /\ h.sockFails \in BOOLEAN /\ h.failing \subseteq Transports /\ h.stopPending \in BOOLEAN
    /\ h.busy \in BOOLEAN /\ h.wdOff \in BOOLEAN
    /\ relay \in {"off", "conduit", "vpn", "dead"}
    /\ fwd \in {"answers", "refuses", "silent", "probeOnly", "tcpLost"}
    /\ app.dns \in {"opening", "on", "stopping", "stop_wait", "kept", "off"}
    /\ app.req \in {"none", "serve", "relay", "stop"} /\ app.asked \in {NONE, UNSURE} \cup Versions
    /\ app.follow \in BOOLEAN /\ app.restarting \in BOOLEAN /\ app.due \in BOOLEAN /\ app.port \in {0, 1}

\* A key in the store has a relay behind it, always; a dead one is the helper's fault, like a crash.
KeyHasRelay == (okey /\ h.up) => relay # "off"

\* Under a full tunnel, once the helper has seen the VPN's last change, every lookup is answered by Conduit or by the
\* VPN's servers. Lookups a partial forwarder loses wait on it until the next tick sees the loss: that window is the
\* one exception. Without a full tunnel Conduit alone answers, within the bound below.
Unnoticed == relay = "conduit" /\ \E t \in Transports : LosesOn(t) /\ t \notin h.failing
KeyAnswered == (okey /\ h.up /\ relay # "dead" /\ HelperCurrent /\ VPNUsable /\ ~Unnoticed) => Answers

\* A published key never outlives the bound without a confirmed answer, ticks or none.
BoundHeld == (okey /\ h.pub) => h.unverified <= UnverifiedTicks

\* Without a full tunnel the relay of a key that is wanted knows no server but Conduit, however slow Conduit is. Harm: the
\* network answers a proxy's name while Conduit sends credentials to it.
OffVPNOnlyConduit == (h.up /\ HelperCurrent /\ ~svc /\ ~h.pending) => (h.srv = NONE /\ relay # "vpn")

\* Behind a key that should be gone, the network's own servers answer. Harm: after a Stop or a crash every lookup asks a
\* forwarder that is gone, for as long as the store refuses the removal.
LingeringKeyServed == (okey /\ h.up /\ h.pending /\ HelperCurrent /\ ~svc /\ relay # "dead") => (h.srv = NET /\ relay = "vpn")

VPNKeyUntouched == ~ghost.vwritten

\* After a DNS Stop, until the next DNS Start, the app asks for no entry, also when the Stop kept the relay serving.
\* Harm: Conduit takes the Mac's DNS again behind a Stop.
AsksOnlyWhileDNSOn == ~ghost.askedStopped

\* A Stop the helper answered leaves nothing wanted, and no key unless the store refused its removal.
StopEndsEntry == (app.alive /\ app.dns = "off" /\ h.up /\ ~ExitPending /\ budget.crashes = MaxHelperCrashes)
                 => (~h.want /\ (okey => h.pending))

NoLoopbackTarget == (okey /\ UsingFailover) => h.srv # LB

\* Once following is off, the app names no tunnel. Harm: the entry in front of a VPN whose servers Conduit no longer serves.
NamesOnlyWhileFollowing == ~ghost.askedUnfollowed

\* While no pass is asked for and none runs, the last request said what a new one would: the forwarder's port, and the
\* tunnel, once every change is taken. Harm: after an edit moved the forwarder, or a VPN came during the rebind, macOS asks
\* a port nobody serves, or the VPN's own DNS stays first, until the next periodic check, up to 30 s.
AsksKeepUp == (TracksPasses /\ AppAwake /\ app.dns = "on" /\ ~app.restarting /\ app.req = "none" /\ ~app.due
               /\ NewSet = app.taken /\ budget.lost = MaxLostReplies)
              => (app.askedPort = app.port /\ app.asked = CurTun(app))

\* Once the helper has handled every event, a pending cleanup included, its key is in the store only for a live
\* owner, and under a full tunnel only for the servers Conduit named.
KeyWithdrawn == (h.up /\ HelperCurrent /\ ~ExitPending /\ ~h.pending /\ okey)
                => (OwnerAlive /\ (svc => vkey \in Versions /\ h.tun = vkey))

\* While the relay sends the key's lookups to Conduit under a full tunnel, Conduit's set in use has the VPN's servers.
InternalNamesServed == (okey /\ h.up /\ ~h.pending /\ relay = "conduit" /\ ConduitServes /\ svc /\ HelperCurrent /\ ~ExitPending)
                       => app.live = vkey

\* The set in use, or held for the helper, is the last one taken. Harm: a VPN's servers from before a flap come back.
LatestSetWins == app.alive => (IF app.held = NOHELD THEN app.live ELSE app.held) = app.taken

NoSelfReference == app.view # LO /\ app.live # LO /\ app.held # LO

\* For withdrawal a bad key was the trigger. For return it was CanServe.
\* In both P ~> Q obligations, ~Q implies P, so from every state either Q
\* holds now or P forces Q later. TLC can check both []<>Q in one branch.
\* Without a full tunnel, lookups that Conduit's probe answer does not vouch for may just be slow, and keep the key.
WithdrawalOK == ~okey \/ (OwnerAlive /\ (ConduitServes \/ (~svc /\ Conduit \in Partial)))
EventuallyWithdrawn == []<>WithdrawalOK

CanServe ==
    /\ h.up /\ h.want /\ OwnerAlive /\ (svc => vkey \in Versions /\ h.tun = vkey) /\ RelayUp /\ h.probeOK
    /\ ConduitServes
ReturnOK == okey \/ ~CanServe
KeyReturns == []<>ReturnOK

=============================================================================
