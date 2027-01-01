------------------------- MODULE VPNDetectionProgress -------------------------
\* SPDX-License-Identifier: Apache-2.0
EXTENDS VPNDetection

\* A second, sufficient test of the temporal properties. The ordinary Spec
\* and all its fair temporal checks still run independently (decision 0071).
\* The controls isolate one obligation at a time.
CONSTANT Target

FairStep == MonStep \/ Enter \/ VerdictCheck \/ Call \/ WakeFire
            \/ HostTakesReport \/ HostRecords \/ HStartSurfaces \/ HStartObservers \/ HStopFinish
            \/ PlatformRun \/ Retry \/ SweepsDone \/ AgeLoss \/ HelperUp \/ VPNConnect

\* A constant suffix is fair iff no individually fair action can change the
\* state. On such a suffix the recurrence and stabilization goals all reduce
\* to their state predicates. There is deliberately no fairness for StoreHeal.
SuffixOK ==
    \/ CASE Target = "all" -> TunnelUp /\ GateSettled /\ FilesMatch
         [] Target = "NoStuckUnknown" -> GateSettled
         [] Target = "FilesFollowVPN" -> FilesMatch
         [] Target = "VPNReconnects" -> TunnelUp
    \/ ENABLED <<FairStep>>_vars

\* A strict lexicographic descent on every non-stuttering edge leaves no
\* nontrivial cycle in the finite graph. Earlier decreases allow later
\* components to reset. A recovery and a Start count as progress.
Fuel == budget.drops + budget.silent + budget.breaks + budget.cancelFails
        + budget.outages + budget.restarts + budget.prompts + budget.proxyStops + budget.connects
PhaseRank == CASE host.phase = "opening" -> 7 [] host.phase = "applying" -> 6 [] host.phase = "correcting" -> 5
               [] host.phase = "members" -> 4 [] host.phase = "running" -> 3
               [] host.phase \in StopPhases -> 2 [] host.phase = "clearing" -> 1
               [] host.phase = "stopped" -> 0

\* A decision may already carry the timer it will install on Enter.
\* Charge that future timer first, then any change still to be committed.
TimerCost(t) == IF t.loss = "debounce" THEN 2 ELSE IF t.loss = "grace" THEN 1
                ELSE IF t.counted /\ store.tunnel = "lost" /\ t.loss = "none" /\ store.ok THEN 3 ELSE 0
Actual == TimerCost(sess.timer)
Future == IF mon.pc = "decided" /\ IsCurrent(mon.gen) THEN TimerCost(mon.next.timer) ELSE Actual
Uncommitted == IF Actual # Future THEN 1 + Actual ELSE 0
StaleDecision == mon.pc = "decided" /\ ~mon.fresh
WakeDue == wakeTask.sleeping /\ ~ghost.fresh
PC == CASE mon.pc = "decided" -> 3 [] mon.pc = "emitted" -> 2
        [] mon.pc = "calling" -> 1 [] mon.pc = "idle" -> 0

\* A queued operation becomes a result and is then recorded. While a
\* retry is outstanding, its stage breaks ties in the operation count.
Outstanding == Len(platQ) + Cardinality(done) + (IF repair.inFlight THEN 0 ELSE 1)
RetryCost == IF ~repair.inFlight THEN (IF helperUp /\ repair.pending THEN 3 ELSE 0)
             ELSE IF \E o \in done : o.owner = "retry"
             THEN IF helperUp /\ (\E o \in done : o.owner = "retry" /\ (~o.ok \/ ~RecordKeeps(o))) THEN 4 ELSE 1
             ELSE 2

Decreases ==
    IF budget' # budget THEN Fuel' < Fuel
    ELSE IF store'.ok # store.ok THEN store'.ok
    ELSE IF helperUp' # helperUp THEN helperUp'
    ELSE IF host'.starts # host.starts THEN host'.starts > host.starts /\ host'.starts <= MaxStarts
    ELSE IF host'.phase # host.phase THEN PhaseRank' < PhaseRank
    ELSE IF Future' # Future THEN Future' < Future
    ELSE IF Uncommitted' # Uncommitted THEN Uncommitted' < Uncommitted
    ELSE IF StaleDecision' # StaleDecision THEN StaleDecision
    ELSE IF WakeDue' # WakeDue THEN WakeDue
    ELSE IF Len(monQ') # Len(monQ) THEN Len(monQ') < Len(monQ)
    ELSE IF mon'.pc # mon.pc THEN PC' < PC
    ELSE IF Cardinality(inbox') # Cardinality(inbox) THEN Cardinality(inbox') < Cardinality(inbox)
    ELSE IF Outstanding' # Outstanding THEN Outstanding' < Outstanding
    ELSE IF RetryCost' # RetryCost THEN RetryCost' < RetryCost
    ELSE IF Len(platQ') # Len(platQ) THEN Len(platQ') < Len(platQ)
    ELSE orch.sweeps = "running" /\ orch'.sweeps = "idle"

Settles == [][Decreases]_vars

\* Negative control only. Both states are initial states, so this also
\* checks that TLC examines edges to states it has already seen.
CycleNext ==
    \/ Next
    \/ /\ Init
       /\ store' = [store EXCEPT !.tunnel = IF @ = "up" THEN "none" ELSE "up"]
       /\ UNCHANGED <<budget, monVars, hostVars, orchVars, ghost>>

=============================================================================
