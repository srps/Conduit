--------------------------- MODULE VPNDNSOverride ---------------------------
(***************************************************************************)
(* Decision 0049's resolver override: the helper's own temporary key in   *)
(* front of a full-tunnel VPN's resolver, served by a fail-safe relay.    *)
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
Versions == 1..MaxVersions
NEVER == <<ABSENT, FALSE, FALSE>>

KeyTargetsRelay == TRUE
PerQueryFailover == TRUE
FiltersLoopback == TRUE
NoticesOwnKey == TRUE
WritesVPNKey == FALSE
WithdrawsOnExit == TRUE
WatchOwner == TRUE
IgnoresOwnKey == TRUE
ServersInUse == TRUE
HoldBeforeDisarm == TRUE
ReleasesUnconfirmed == TRUE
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
\* Which passes are asked for is tracked only where a restart can happen, so the other checks' state spaces stay as they were.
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
    rwant,
    fwd,
    app,
    budget,
    ghost

vars == <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, app, budget, ghost>>

HFresh(up, seen) == [up |-> up, pub |-> FALSE, armN |-> NONE, owner |-> 0, seen |-> seen,
                     probeOK |-> FALSE, refused |-> 0, silent |-> 0, unverified |-> 0,
                     pending |-> FALSE, sockFails |-> FALSE, failing |-> {}, stopPending |-> FALSE,
                     busy |-> FALSE, wdOff |-> FALSE]
\* `recorded`: the helper's record of the port 53 relay names this Conduit as its owner (0077). It outlives the helper.
FreshApp(id, dns) == [alive |-> TRUE, id |-> id, dns |-> dns, view |-> NONE, snap |-> NEVER,
                      live |-> NONE, held |-> NOHELD, taken |-> NONE, known |-> NONE, unArm |-> NONE,
                      req |-> "none", reqN |-> NONE, follow |-> TRUE, restarting |-> FALSE,
                      due |-> FALSE, ended |-> FALSE, recorded |-> FALSE]

Init ==
    /\ vkey = 1 /\ svc = TRUE /\ ver = 1 /\ vgate = TRUE /\ okey = FALSE
    /\ h = HFresh(TRUE, <<1, TRUE>>) /\ watch = FALSE
    /\ relay = "conduit" /\ rwant = TRUE /\ fwd = "answers"
    /\ app = [FreshApp(1, "on") EXCEPT !.recorded = TRUE]
    /\ budget = [disc |-> MaxDisconnects, flaps |-> MaxGateFlaps, v4flaps |-> MaxIPv4Flaps, inflap |-> FALSE,
                 lb |-> MaxLoopbackLists, cfg |-> MaxConfigdRestarts, exits |-> MaxOwnerExits,
                 crashes |-> MaxHelperCrashes, relay |-> MaxRelayDeaths, fwd |-> MaxForwarderFaults,
                 stops |-> MaxDNSStops, lost |-> MaxLostReplies, refusals |-> MaxRemovalRefusals,
                 sock |-> MaxProbeSocketFailures, busy |-> MaxBusyCommands, edits |-> MaxDNSEdits,
                 unfollow |-> MaxFollowOffs]
    /\ ghost = [vwritten |-> FALSE, armStopped |-> FALSE, armUnfollowed |-> FALSE]

OwnerAlive == app.alive /\ app.id = h.owner
ExitPending == watch /\ ~OwnerAlive
\* The helper's one loop, unless a command holds it.
LoopFree == h.up /\ ~h.busy
HelperFree == LoopFree /\ ~ExitPending
HelperCurrent == h.seen = <<vkey, svc>>
RelayUp == relay \in {"conduit", "vpn"}
ConduitServes == fwd = "answers"
VPNUsable == svc /\ vkey \in Versions
\* The relay reads the VPN's servers live from its key and drops loopback ones.
FailoverTarget ==
    IF vkey \in Versions THEN vkey ELSE IF ~FiltersLoopback /\ vkey = LB THEN LB ELSE NONE
Failover == "vpn"
ToFailover == relay' = IF RelayUp THEN Failover ELSE relay
\* A forwarder that answers the probe name but loses real queries: all of them ("probeOnly"), or those over TCP
\* ("tcpLost"). It passes the relay's own probe, so those lookups wait on it.
Transports == {"udp", "tcp"}
Partial == {"probeOnly", "tcpLost"}
LosesOn(t) == fwd = "probeOnly" \/ (fwd = "tcpLost" /\ t = "tcp")
RecheckOver(t) == IF RechecksPerTransport THEN t ELSE "udp"
\* The halves still failing once the helper has read the relay's counts and rechecked: those whose lookups were lost
\* while the relay sent them to Conduit, and those already failing whose recheck goes unanswered.
Lost == {t \in Transports :
            \/ relay = "conduit" /\ LosesOn(t)
            \/ SticksRealQueryFailure /\ t \in h.failing /\ LosesOn(RecheckOver(t))}
\* A query the relay sends to a Conduit that refuses or stays silent goes to the VPN's servers instead.
UsingFailover ==
    \/ relay = "vpn"
    \/ (relay = "conduit" /\ fwd \in {"refuses", "silent"} /\ PerQueryFailover)
Answers ==
    IF ~KeyTargetsRelay THEN ConduitServes
    ELSE CASE relay = "vpn" -> FailoverTarget \in Versions
           [] relay = "conduit" -> ConduitServes \/ (PerQueryFailover /\ fwd \notin Partial /\ FailoverTarget \in Versions)
           [] OTHER -> FALSE
Serving == h.up /\ relay = "conduit" /\ ConduitServes
Ready ==
    /\ h.armN \in Versions /\ vkey = h.armN /\ svc /\ RelayUp /\ h.probeOK
    /\ (~AgeGate \/ h.unverified < UnverifiedTicks)
    /\ ~(StopsBeforePublish /\ h.stopPending)
Snap == IF IgnoresOwnKey THEN <<vkey, svc, FALSE>> ELSE <<vkey, svc, okey>>
AppAwake == app.alive /\ fwd # "silent"

-----------------------------------------------------------------------------

MayArm(a) == a.known # NONE \/ (ReleasesUnconfirmed /\ a.unArm # NONE) \/ a.req = "arm"
Want(a) ==
    /\ a.dns = "on" /\ a.follow /\ vgate /\ a.view \in Versions /\ (a.live = a.view \/ ~ServersInUse)
    /\ RelayUp /\ rwant /\ fwd = "answers" /\ a.held = NOHELD

Done(a) == [a EXCEPT !.req = "none", !.reqN = NONE]
ArmOK(a) == Done([a EXCEPT !.known = a.reqN, !.unArm = NONE])
ArmUnknown(a) == Done([a EXCEPT !.unArm = a.reqN])
DisarmOK(a) == Done([a EXCEPT !.known = NONE, !.unArm = NONE,
                              !.dns = IF @ = "stop_wait_disarm" THEN "stop_relay" ELSE @])
RelayStopped(a) == Done([a EXCEPT !.dns = "off", !.live = NONE, !.held = NOHELD, !.taken = NONE, !.view = NONE])
Failed(a) == CASE a.req = "arm" -> ArmUnknown(a)
               [] a.req = "disarm" -> Done([a EXCEPT !.dns = IF @ = "stop_wait_disarm" THEN "stop_relay" ELSE @])
               [] a.req = "stopRelay" -> RelayStopped(a)
               [] OTHER -> Done(a)

Withdrawn(hh) == [hh EXCEPT !.armN = NONE, !.owner = 0, !.pub = FALSE]

\* A removal the store refuses, which closing the session does not complete either, leaves the key in place and
\* the cleanup pending until a later try succeeds or a read shows the key gone.
Refusals == IF okey /\ budget.refusals > 0 THEN BOOLEAN ELSE {FALSE}
Spend(r) == IF r THEN [budget EXCEPT !.refusals = @ - 1] ELSE budget
Removed(hh, r) == [Withdrawn(hh) EXCEPT !.pending = r /\ TracksPendingCleanup]
\* A key that should be gone but is not keeps naming the relay; its lookups go to the VPN's servers, as without it.
PendingMode(r) == relay' = IF r /\ TracksPendingCleanup /\ RelayUp THEN Failover ELSE relay
\* An unanswered tick counts toward the bound whatever it says; the bound alone withdraws a key whose probe socket fails.
Unverified(hh) == IF hh.unverified < UnverifiedTicks THEN hh.unverified + 1 ELSE hh.unverified
WithinBound(hh) == ~ProbeBounded \/ hh.unverified + 1 < UnverifiedTicks

-----------------------------------------------------------------------------

ClientRewrite ==
    /\ svc /\ vkey # ABSENT /\ ver < MaxVersions
    /\ ver' = ver + 1 /\ vkey' = ver + 1
    /\ UNCHANGED <<svc, vgate, okey, h, watch, relay, rwant, fwd, app, budget, ghost>>

ClientLoopback ==
    /\ svc /\ vkey \in Versions /\ budget.lb > 0
    /\ vkey' = LB /\ budget' = [budget EXCEPT !.lb = @ - 1]
    /\ UNCHANGED <<svc, ver, vgate, okey, h, watch, relay, rwant, fwd, app, ghost>>

ClientDelete ==
    /\ svc /\ budget.disc > 0
    /\ svc' = FALSE /\ vkey' = ABSENT /\ vgate' = FALSE
    /\ budget' = [budget EXCEPT !.disc = @ - 1]
    /\ UNCHANGED <<ver, okey, h, watch, relay, rwant, fwd, app, ghost>>

ClientPublishDNS ==
    /\ ~svc /\ ~budget.inflap /\ vkey = ABSENT /\ ver < MaxVersions
    /\ ver' = ver + 1 /\ vkey' = ver + 1
    /\ UNCHANGED <<svc, vgate, okey, h, watch, relay, rwant, fwd, app, budget, ghost>>

ClientPublishIPv4 ==
    /\ ~svc /\ ~budget.inflap /\ vkey \in Versions
    /\ svc' = TRUE /\ vgate' = TRUE
    /\ UNCHANGED <<vkey, ver, okey, h, watch, relay, rwant, fwd, app, budget, ghost>>

ClientIPv4Flap ==
    /\ svc /\ vkey # ABSENT /\ budget.v4flaps > 0
    /\ svc' = FALSE /\ budget' = [budget EXCEPT !.v4flaps = @ - 1, !.inflap = TRUE]
    /\ UNCHANGED <<vkey, ver, vgate, okey, h, watch, relay, rwant, fwd, app, ghost>>

ClientIPv4Back ==
    /\ budget.inflap
    /\ svc' = TRUE /\ budget' = [budget EXCEPT !.inflap = FALSE]
    /\ UNCHANGED <<vkey, ver, vgate, okey, h, watch, relay, rwant, fwd, app, ghost>>

GateFlap ==
    /\ vgate /\ budget.flaps > 0
    /\ vgate' = FALSE /\ budget' = [budget EXCEPT !.flaps = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, okey, h, watch, relay, rwant, fwd, app, ghost>>

GateBack ==
    /\ ~vgate /\ svc
    /\ vgate' = TRUE
    /\ UNCHANGED <<vkey, svc, ver, okey, h, watch, relay, rwant, fwd, app, budget, ghost>>

\* configd drops every temporary key when it restarts; the client writes its own keys back unchanged.
ConfigdRestart ==
    /\ okey /\ budget.cfg > 0
    /\ okey' = FALSE /\ budget' = [budget EXCEPT !.cfg = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, h, watch, relay, rwant, fwd, app, ghost>>

-----------------------------------------------------------------------------

OwnerExit ==
    /\ app.alive /\ budget.exits > 0
    /\ app' = [FreshApp(app.id, "off") EXCEPT !.alive = FALSE, !.follow = app.follow]
    /\ fwd' = "refuses" /\ budget' = [budget EXCEPT !.exits = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, ghost>>

AppLaunch ==
    /\ ~app.alive
    /\ app' = [FreshApp(app.id + 1, "off") EXCEPT !.follow = app.follow]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget, ghost>>

\* A crash or SIGTERM. configd removes a dead session's temporary keys as the session's port dies.
HelperDown ==
    /\ h.up /\ budget.crashes > 0
    /\ h' = HFresh(FALSE, h.seen) /\ okey' = FALSE /\ relay' = "off" /\ rwant' = FALSE /\ watch' = FALSE
    /\ budget' = [budget EXCEPT !.crashes = @ - 1]
    /\ app' = IF app.alive /\ app.req # "none" THEN Failed(app) ELSE app
    /\ fwd' = IF app.alive /\ app.req = "stopRelay" THEN "refuses" ELSE fwd
    /\ UNCHANGED <<vkey, svc, ver, vgate, ghost>>

RelayDies ==
    /\ RelayUp /\ budget.relay > 0
    /\ relay' = "dead" /\ budget' = [budget EXCEPT !.relay = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, rwant, fwd, app, ghost>>

ForwarderFault(f) ==
    /\ app.alive /\ app.dns # "off" /\ fwd = "answers" /\ budget.fwd > 0
    /\ fwd' = f /\ budget' = [budget EXCEPT !.fwd = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, app, ghost>>

\* A synchronous command holds the helper's loop: no tick, sync or request runs until it ends, but time passes.
HBusy ==
    /\ HelperFree /\ budget.busy > 0
    /\ h' = [h EXCEPT !.busy = TRUE] /\ budget' = [budget EXCEPT !.busy = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, rwant, fwd, app, ghost>>

HBusyEnd ==
    /\ h.up /\ h.busy
    /\ h' = [h EXCEPT !.busy = FALSE, !.wdOff = FALSE]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, rwant, fwd, app, budget, ghost>>

\* A tick's worth of time while the loop is held. The watchdog thread removes a published key once it has gone the
\* bound without a confirmed answer, between the loop's steps, and the publication ends with it. A removal the store
\* refuses stays due, and the next wake, 250 ms later and so within the same tick, tries it again.
Elapse ==
    /\ h.up /\ h.busy /\ h.armN # NONE /\ h.unverified <= UnverifiedTicks
    /\ LET due == Watchdog /\ okey /\ h.pub /\ ~h.wdOff /\ h.unverified + 1 >= UnverifiedTicks
       IN \E r \in (IF due THEN Refusals ELSE {FALSE}) :
            LET removed == due /\ (~r \/ RetriesExpiry)
            IN /\ h' = [h EXCEPT !.unverified = @ + 1, !.pub = @ /\ ~removed, !.wdOff = @ \/ (r /\ ~removed)]
               /\ okey' = IF removed THEN FALSE ELSE okey
               /\ budget' = Spend(r)
    /\ UNCHANGED <<vkey, svc, ver, vgate, watch, relay, rwant, fwd, app, ghost>>

\* The helper's own probe socket fails (EMFILE, say) until it recovers; the environment is not fair.
ProbeSocketFails ==
    /\ h.up /\ ~h.sockFails /\ budget.sock > 0
    /\ h' = [h EXCEPT !.sockFails = TRUE] /\ budget' = [budget EXCEPT !.sock = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, rwant, fwd, app, ghost>>

ProbeSocketRecovers ==
    /\ h.up /\ h.sockFails
    /\ h' = [h EXCEPT !.sockFails = FALSE]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, relay, rwant, fwd, app, budget, ghost>>

ForwarderRecovers ==
    /\ app.alive /\ app.dns # "off" /\ fwd # "answers" /\ ~app.restarting
    /\ fwd' = "answers"
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, app, budget, ghost>>

-----------------------------------------------------------------------------

\* Arming records intent only; the helper publishes in HSync once Ready holds.
HAccept(lost) ==
    /\ HelperFree /\ app.alive /\ app.req # "none"
    /\ lost => (app.req = "arm" /\ budget.lost > 0)
    /\ CASE app.req = "arm" ->
              \* The arm reads the relay's counts and screens its probe as a tick does; a loss it finds takes the relay
              \* off Conduit.
              /\ LET seen == ~h.sockFails /\ fwd \in Partial
                     failing == CASE seen -> Lost [] ~h.sockFails /\ fwd = "answers" -> {} [] OTHER -> h.failing
                 IN /\ h' = [h EXCEPT !.armN = app.reqN, !.owner = app.id,
                                      !.probeOK = ~h.sockFails /\ (fwd = "answers" \/ (seen /\ Lost = {})),
                                      !.failing = failing, !.refused = 0, !.silent = 0, !.unverified = 0]
                    /\ relay' = IF failing # {} /\ RelayUp THEN Failover ELSE relay
              /\ watch' = WatchOwner
              /\ app' = IF lost THEN ArmUnknown(app) ELSE ArmOK(app)
              /\ budget' = IF lost THEN [budget EXCEPT !.lost = @ - 1] ELSE budget
              /\ UNCHANGED <<okey, rwant, fwd>>
         [] app.req = "disarm" ->
              /\ \E r \in Refusals : h' = Removed(h, r) /\ okey' = r /\ budget' = Spend(r) /\ PendingMode(r)
              /\ watch' = FALSE /\ app' = DisarmOK(app)
              /\ UNCHANGED <<rwant, fwd>>
         [] app.req = "startRelay" ->
              \* A Start supersedes a stop deferred for a pending cleanup.
              /\ relay' = IF (h.armN # NONE /\ h.owner # app.id) \/ h.pending \/ h.failing # {} THEN Failover ELSE "conduit"
              /\ h' = IF StopsBeforePublish THEN [h EXCEPT !.stopPending = FALSE] ELSE h
              /\ rwant' = TRUE /\ app' = Done([app EXCEPT !.recorded = TRUE])
              /\ UNCHANGED <<okey, watch, fwd, budget>>
         [] app.req = "stopRelay" ->
              \* A key whose cleanup is pending keeps the relay up on the VPN's servers until the cleanup completes.
              /\ \E r \in Refusals :
                   /\ LET kept == r /\ TracksPendingCleanup /\ KeepsRelayWhilePending
                      IN /\ h' = [Removed(h, r) EXCEPT !.stopPending = kept]
                         /\ relay' = IF kept THEN (IF relay = "dead" THEN "dead" ELSE Failover) ELSE "off"
                   /\ okey' = r /\ budget' = Spend(r)
              /\ rwant' = FALSE /\ app' = RelayStopped([app EXCEPT !.recorded = FALSE]) /\ fwd' = "refuses" /\ watch' = FALSE
    /\ UNCHANGED <<vkey, svc, ver, vgate, ghost>>

\* A store notification, or any event that changes Ready: publish, republish or withdraw the own key.
\* Nothing is published while a cleanup is pending; HCleanup finishes it first.
HSync ==
    /\ HelperFree /\ ~h.pending
    /\ \/ ~HelperCurrent
       \/ h.pub # Ready
       \/ (NoticesOwnKey /\ h.pub /\ ~okey)
    /\ \E r \in (IF Ready THEN {FALSE} ELSE Refusals) :
         /\ h' = [h EXCEPT !.seen = <<vkey, svc>>, !.pub = Ready, !.pending = r /\ TracksPendingCleanup]
         /\ okey' = CASE Ready /\ (~h.pub \/ NoticesOwnKey) -> TRUE
                      [] Ready -> okey
                      [] OTHER -> r
         /\ budget' = Spend(r) /\ PendingMode(r)
    /\ vkey' = IF WritesVPNKey /\ Ready /\ ~h.pub THEN LO ELSE vkey
    /\ ghost' = [ghost EXCEPT !.vwritten = @ \/ (WritesVPNKey /\ Ready /\ ~h.pub)]
    /\ UNCHANGED <<svc, ver, vgate, watch, rwant, fwd, app>>

\* The relay's mode follows each probe; the key is withdrawn after two refused or three silent ticks.
\* A failed probe socket leaves the streaks and the mode alone but confirms nothing.
\* Real queries a partial forwarder lost while the relay sent them to it count the tick as silent, and so does every
\* later answered probe until the recheck, a real question asked of the forwarder directly over the half that lost it,
\* is answered.
HTick ==
    /\ HelperFree /\ h.armN # NONE
    /\ LET probe == CASE h.sockFails -> "failed" [] fwd \in Partial -> IF Lost # {} THEN "silent" ELSE "answers"
                      [] OTHER -> fwd
       IN CASE probe = "failed" ->
              /\ h' = [h EXCEPT !.unverified = Unverified(h), !.probeOK = @ /\ WithinBound(h)]
              /\ relay' = relay
         [] probe = "refuses" ->
              /\ h' = [h EXCEPT !.refused = IF @ < 2 THEN @ + 1 ELSE 2, !.silent = 0, !.unverified = Unverified(h),
                                !.probeOK = @ /\ h.refused + 1 < 2 /\ WithinBound(h)]
              /\ ToFailover
         [] probe = "silent" ->
              /\ h' = [h EXCEPT !.silent = IF @ < 3 THEN @ + 1 ELSE 3, !.refused = 0, !.unverified = Unverified(h),
                                !.probeOK = @ /\ h.silent + 1 < 3 /\ WithinBound(h),
                                !.failing = IF fwd \in Partial THEN Lost ELSE IF SticksRealQueryFailure THEN @ ELSE {}]
              /\ ToFailover
         [] OTHER ->
              /\ h' = [h EXCEPT !.refused = 0, !.silent = 0, !.unverified = 0, !.probeOK = TRUE, !.failing = {}]
              /\ relay' = IF RelayUp /\ ~h.pending THEN "conduit" ELSE relay
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, rwant, fwd, app, budget, ghost>>

\* Each tick while a cleanup is pending tries the removal again; once it is done, a relay stop deferred for it runs
\* in the same step, before anything can be published.
HCleanup ==
    /\ LoopFree /\ h.pending
    /\ \E r \in Refusals :
         /\ LET stops == ~r /\ h.stopPending /\ StopsBeforePublish
            IN /\ h' = [h EXCEPT !.pending = r, !.stopPending = IF stops THEN FALSE ELSE @]
               /\ relay' = IF stops /\ RelayUp THEN "off" ELSE relay
         /\ okey' = r /\ budget' = Spend(r)
    /\ UNCHANGED <<vkey, svc, ver, vgate, watch, rwant, fwd, app, ghost>>

\* Without StopsBeforePublish: the helper stopped a deferred relay after the event that completed the cleanup,
\* whatever that event had published, and a Start did not cancel it.
HDeferredStop ==
    /\ LoopFree /\ h.stopPending /\ ~h.pending
    /\ h' = [h EXCEPT !.stopPending = FALSE]
    /\ relay' = IF RelayUp THEN "off" ELSE relay
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, rwant, fwd, app, budget, ghost>>

HRelayRestart ==
    /\ LoopFree /\ relay = "dead"
    /\ relay' = IF h.armN # NONE \/ h.pending \/ h.failing # {} THEN Failover ELSE IF rwant THEN "conduit" ELSE "off"
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, rwant, fwd, app, budget, ghost>>

HOwnerExit ==
    /\ LoopFree /\ ExitPending
    /\ watch' = FALSE
    /\ IF WithdrawsOnExit
       THEN \E r \in Refusals : h' = Removed(h, r) /\ okey' = r /\ budget' = Spend(r) /\ ToFailover
       ELSE UNCHANGED <<h, okey, relay, budget>>
    /\ UNCHANGED <<vkey, svc, ver, vgate, rwant, fwd, app, ghost>>

\* The Conduit the record names finds the relay as it left it, with no start of its own (0077). Its arm is gone with the
\* helper that held it, so nothing is published before the next one.
HStart ==
    /\ ~h.up
    /\ h' = HFresh(TRUE, <<vkey, svc>>)
    /\ rwant' = (app.alive /\ app.recorded)
    /\ relay' = IF rwant' THEN "conduit" ELSE "off"
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, watch, fwd, app, budget, ghost>>

-----------------------------------------------------------------------------

\* The monitor reads the VPN's own key as it is; the parser ignores Conduit's key by its service id.
ReadingOf ==
    IF ~IgnoresOwnKey /\ okey THEN LO
    ELSE IF svc /\ vkey \in Versions THEN vkey ELSE NONE

AppRead ==
    /\ AppAwake /\ app.dns # "off" /\ app.snap # Snap
    /\ app' = [app EXCEPT !.view = ReadingOf, !.snap = Snap]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget, ghost>>

\* A kept Stop keeps the monitor and the live set (c9bfbd1).
NewSet == IF app.dns \notin {"on", "kept"} \/ ~vgate \/ ~app.follow THEN NONE
          ELSE IF app.view # NONE THEN app.view
          ELSE app.taken

\* While the own key may be armed, a new set waits for the disarm. Every take asks for a pass.
Take(a, set) ==
    LET hold == HoldBeforeDisarm /\ MayArm(a)
    IN [a EXCEPT !.taken = set, !.held = IF hold THEN set ELSE @, !.live = IF hold THEN @ ELSE set, !.due = TracksPasses]

AppTake ==
    /\ AppAwake /\ NewSet # app.taken
    /\ app' = Take(app, NewSet)
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget, ghost>>

\* `dns.followVPNResolvers` turned off: the detection stops following and the empty set is taken in the same turn.
AppFollowOff ==
    /\ AppAwake /\ app.follow /\ budget.unfollow > 0
    /\ app' = Take([app EXCEPT !.follow = FALSE], NONE)
    /\ budget' = [budget EXCEPT !.unfollow = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, ghost>>

\* A DNS section edit restarts the forwarder: its listeners close and rebind while it stays admitted, so the monitor,
\* the live set and a held set stay, and the relay's lookups to Conduit are refused until the rebind.
AppRestartBegin ==
    /\ AppAwake /\ app.dns = "on" /\ ~app.restarting /\ fwd = "answers" /\ budget.edits > 0
    /\ app' = [app EXCEPT !.restarting = TRUE] /\ fwd' = "refuses"
    /\ budget' = [budget EXCEPT !.edits = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, ghost>>

\* The rebind lands and the reload asks for a pass. `ended`: a restart ended and no pass has run since. `due`: a pass
\* was asked for and has not run; a pass that was running when it was asked for runs again.
AppRestartEnd ==
    /\ app.alive /\ app.restarting
    /\ app' = [app EXCEPT !.restarting = FALSE, !.ended = TRUE,
                                !.due = @ \/ PassesAfterRestart] /\ fwd' = "answers"
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, budget, ghost>>

AppPass ==
    /\ AppAwake /\ app.req = "none"
    /\ ghost' = [ghost EXCEPT !.armStopped = @ \/ (Want(app) /\ app.known # app.view /\ app.dns # "on"),
                              !.armUnfollowed = @ \/ (Want(app) /\ app.known # app.view /\ ~app.follow)]
    /\ CASE Want(app) /\ app.known # app.view ->
              app' = [app EXCEPT !.req = "arm", !.reqN = app.view, !.due = FALSE, !.ended = FALSE]
         [] ~Want(app) /\ MayArm(app) ->
              app' = [app EXCEPT !.req = "disarm", !.due = FALSE, !.ended = FALSE]
         [] OTHER ->
              /\ ~MayArm(app) /\ app.held # NOHELD
              /\ app' = [app EXCEPT !.live = app.held, !.held = NOHELD, !.due = FALSE, !.ended = FALSE]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget>>

\* A pass asked for that finds nothing to do, during a restart's rebind for one.
AppPassIdle ==
    /\ AppAwake /\ app.due /\ app.req = "none"
    /\ ~(Want(app) /\ app.known # app.view) /\ ~(~Want(app) /\ MayArm(app)) /\ ~(~MayArm(app) /\ app.held # NOHELD)
    /\ app' = [app EXCEPT !.due = FALSE, !.ended = FALSE]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget, ghost>>

AppPoll ==
    /\ AppAwake /\ app.req = "none" /\ MayArm(app) /\ HelperFree
    /\ app' = [app EXCEPT !.known = IF h.owner = app.id /\ h.armN \in {app.known, app.unArm} \ {NONE}
                                    THEN h.armN ELSE NONE,
                          !.unArm = NONE]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget, ghost>>

AppCallFails ==
    /\ app.alive /\ app.req # "none" /\ ~h.up
    /\ app' = Failed(app)
    /\ fwd' = IF app.req = "stopRelay" THEN "refuses" ELSE fwd
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, budget, ghost>>

\* A kept Stop rearms the health timer, whose result can restart the relay. A DNS edit that moved the forwarder's port
\* starts a relay that already runs, to move it (#451).
AppRestartRelay ==
    /\ AppAwake /\ app.dns \in {"on", "kept"} /\ app.req = "none"
    /\ app' = [app EXCEPT !.req = "startRelay"]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget, ghost>>

\* A Start over a forwarder a kept Stop left serving only reconciles: no start-dns-relay (fa381f0).
AppStartDNS ==
    /\ AppAwake /\ app.dns \in {"off", "kept"} /\ app.req = "none"
    /\ IF app.dns = "off"
       THEN /\ app' = [app EXCEPT !.dns = "on", !.req = "startRelay", !.snap = NEVER]
            /\ fwd' = "answers"
       ELSE /\ app' = [app EXCEPT !.dns = "on"]
            /\ UNCHANGED fwd
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, budget, ghost>>

AppStop ==
    /\ AppAwake /\ app.dns \in {"on", "kept"} /\ ~app.restarting /\ budget.stops > 0
    /\ app' = [app EXCEPT !.dns = "stop_disarm"] /\ budget' = [budget EXCEPT !.stops = @ - 1]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, ghost>>

AppTdDisarm ==
    /\ AppAwake /\ app.dns = "stop_disarm" /\ app.req = "none"
    /\ app' = IF MayArm(app) THEN [app EXCEPT !.dns = "stop_wait_disarm", !.req = "disarm"]
              ELSE [app EXCEPT !.dns = "stop_relay"]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget, ghost>>

\* tearDownDNS after the disarm: SystemDNSManager.clear(keepingRelayWhileInUse:) stops the relay, or,
\* when a restore fails while a service still uses the relay (8395495), keeps it and the forwarder
\* serving and sends no stop-dns-relay. The kept Stop is fenced: `Want` needs `dns = "on"` (8a29485).
AppTdRelay ==
    /\ AppAwake /\ app.dns = "stop_relay" /\ app.req = "none"
    /\ \/ app' = [app EXCEPT !.dns = "stop_wait_relay", !.req = "stopRelay"]
       \/ app' = [app EXCEPT !.dns = "kept"]
    /\ UNCHANGED <<vkey, svc, ver, vgate, okey, h, watch, relay, rwant, fwd, budget, ghost>>

-----------------------------------------------------------------------------

ClientNext == ClientRewrite \/ ClientLoopback \/ ClientDelete \/ ClientPublishDNS \/ ClientPublishIPv4
              \/ ClientIPv4Flap \/ ClientIPv4Back \/ GateFlap \/ GateBack \/ ConfigdRestart
EnvNext == OwnerExit \/ AppLaunch \/ HelperDown \/ RelayDies \/ ForwarderRecovers
           \/ ForwarderFault("refuses") \/ ForwarderFault("silent") \/ ForwarderFault("probeOnly")
           \/ ForwarderFault("tcpLost")
           \/ ProbeSocketFails \/ ProbeSocketRecovers \/ HBusy \/ Elapse
HelperNext == HAccept(FALSE) \/ HAccept(TRUE) \/ HSync \/ HTick \/ HCleanup \/ HDeferredStop \/ HRelayRestart
              \/ HOwnerExit \/ HStart \/ HBusyEnd
AppNext == AppRead \/ AppTake \/ AppPass \/ AppPoll \/ AppCallFails \/ AppRestartRelay
           \/ AppStartDNS \/ AppStop \/ AppTdDisarm \/ AppTdRelay \/ AppFollowOff \/ AppRestartBegin \/ AppRestartEnd
           \/ AppPassIdle

Terminal == ~ENABLED (ClientNext \/ EnvNext \/ HelperNext \/ AppNext) /\ UNCHANGED vars

Next == ClientNext \/ EnvNext \/ HelperNext \/ AppNext \/ Terminal

\* Only the helper is fair: a crashed or stalled app may never act.
Fairness ==
    /\ WF_vars(HSync) /\ WF_vars(HTick) /\ WF_vars(HCleanup) /\ WF_vars(HRelayRestart) /\ WF_vars(HOwnerExit)
    /\ WF_vars(HStart) /\ WF_vars(HBusyEnd) /\ WF_vars(HDeferredStop)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------

TypeOK ==
    /\ vkey \in {ABSENT, LB} \cup Versions /\ svc \in BOOLEAN /\ ver \in Versions /\ vgate \in BOOLEAN
    /\ okey \in BOOLEAN /\ h.up \in BOOLEAN /\ h.pub \in BOOLEAN /\ h.armN \in {NONE} \cup Versions
    /\ h.refused \in 0..2 /\ h.silent \in 0..3 /\ h.unverified \in 0..(UnverifiedTicks + 1)
    /\ h.pending \in BOOLEAN /\ h.sockFails \in BOOLEAN /\ h.failing \subseteq Transports /\ h.stopPending \in BOOLEAN
    /\ h.busy \in BOOLEAN /\ h.wdOff \in BOOLEAN
    /\ relay \in {"off", "conduit", "vpn", "dead"} /\ rwant \in BOOLEAN
    /\ fwd \in {"answers", "refuses", "silent", "probeOnly", "tcpLost"}
    /\ app.dns \in {"on", "stop_disarm", "stop_wait_disarm", "stop_relay", "stop_wait_relay", "kept", "off"}
    /\ app.req \in {"none", "arm", "disarm", "startRelay", "stopRelay"}
    /\ app.follow \in BOOLEAN /\ app.restarting \in BOOLEAN
    /\ app.due \in BOOLEAN /\ app.ended \in BOOLEAN /\ app.recorded \in BOOLEAN

\* Whenever the own key is in the store, the helper and its relay run and the VPN publishes servers,
\* every lookup is answered by Conduit or by the VPN's servers. A dead relay is the helper's fault, like a crash.
\* Lookups a partial forwarder loses wait on it until the next tick sees the loss: that window is the one exception.
Unnoticed == relay = "conduit" /\ \E t \in Transports : LosesOn(t) /\ t \notin h.failing
KeyAnswered == (okey /\ h.up /\ relay # "dead" /\ VPNUsable /\ ~Unnoticed) => Answers

\* A published key never outlives the bound without a confirmed answer, ticks or none.
BoundHeld == (okey /\ h.pub) => h.unverified <= UnverifiedTicks

VPNKeyUntouched == ~ghost.vwritten

\* After a DNS Stop, until the next DNS Start, the app sends no new arm: a Stop that kept the relay
\* serving stays disarmed (8a29485, RuntimeHostVPNDNSOverrideTests). An arm already in flight when the
\* Stop begins is not new; the Stop's disarm follows it. Harm: resolver #1 returns behind a Stop.
ArmsOnlyWhileDNSOn == ~ghost.armStopped

NoLoopbackTarget == (okey /\ UsingFailover) => FailoverTarget # LB

\* Once following is off, the app sends no arm: the empty set waits for the disarm, and nothing arms on the reading
\* the monitor still takes. Harm: resolver #1 in front of a VPN whose servers Conduit no longer serves.
ArmsOnlyWhileFollowing == ~ghost.armUnfollowed

\* A restart that ends with the override disarmed, when a pass would arm it, leaves that pass asked for. A pass
\* during the rebind disarms, since the forwarder is not running. Harm: the VPN's resolver stays first until the
\* next health reading, up to 30 s, and public names fail on a VPN whose servers answer only internal ones.
RestartLeavesPass == ~(app.ended /\ ~app.due /\ app.req = "none" /\ ~MayArm(app) /\ Want(app))

\* Once the helper has handled every event, a pending cleanup included, its key is in the store only for a live
\* owner and a usable VPN.
KeyWithdrawn == (h.up /\ HelperCurrent /\ ~ExitPending /\ ~h.pending /\ okey) => (OwnerAlive /\ VPNUsable)

\* While the relay sends the key's lookups to Conduit, Conduit's set in use has the VPN's servers.
InternalNamesServed == (okey /\ Serving /\ HelperCurrent /\ ~ExitPending) => app.live = vkey

NoSelfReference == app.view # LO /\ app.live # LO /\ app.held # LO

\* For withdrawal a bad key was the trigger. For return it was CanServe.
\* In both P ~> Q obligations, ~Q implies P, so from every state either Q
\* holds now or P forces Q later. TLC can check both []<>Q in one branch.
WithdrawalOK == ~okey \/ (ConduitServes /\ OwnerAlive)
EventuallyWithdrawn == []<>WithdrawalOK

CanServe ==
    /\ h.up /\ OwnerAlive /\ h.armN \in Versions /\ vkey = h.armN /\ svc /\ RelayUp /\ h.probeOK
    /\ fwd = "answers"
ReturnOK == okey \/ ~CanServe
KeyReturns == []<>ReturnOK

=============================================================================
