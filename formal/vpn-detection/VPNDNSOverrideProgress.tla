------------------------ MODULE VPNDNSOverrideProgress ------------------------
\* SPDX-License-Identifier: Apache-2.0
EXTENDS VPNDNSOverride

\* Unlike detection, the override can keep working forever. A violation
\* of []<>Q has a suffix where Q stays false. Updating the key ends that
\* suffix, because withdrawal and return require opposite values of okey.
\* The controls isolate one obligation at a time (decision 0071).
CONSTANT Target
Stuck == CASE Target = "all" -> IF okey THEN ~WithdrawalOK ELSE ~ReturnOK
           [] Target = "EventuallyWithdrawn" -> ~WithdrawalOK
           [] Target = "KeyReturns" -> ~ReturnOK

\* Each selected action is individually weakly fair in VPNDNSOverride.
Block == IF h.busy THEN 6 ELSE IF ExitPending THEN 5 ELSE IF h.pending THEN 4
         ELSE IF h.stopPending THEN 3 ELSE IF relay = "dead" THEN 2 ELSE 0
Choice == IF Block # 0 THEN Block ELSE IF (IF okey THEN h.probeOK /\ h.armN # NONE ELSE ~Ready) THEN 1 ELSE 0
Owed == CASE Choice = 6 -> HBusyEnd [] Choice = 5 -> HOwnerExit [] Choice = 4 -> HCleanup
          [] Choice = 3 -> HDeferredStop [] Choice = 2 -> HRelayRestart
          [] Choice = 1 -> HTick [] Choice = 0 -> HSync
CanProgress == ~Stuck \/ ENABLED <<Owed>>_vars

\* An IPv4 flap has two steps. While blocked, only the blockage stage
\* matters below the fault budgets. Once free, rank the missing key by
\* readiness and the present key by arm, socket, reset and probe state.
Fuel == 2 * budget.v4flaps + (IF budget.inflap THEN 1 ELSE 0) + budget.disc + budget.flaps
       + budget.lb + budget.cfg + budget.exits + budget.crashes + budget.relay + budget.fwd
       + budget.stops + budget.lost + budget.refusals + budget.sock + budget.busy + budget.edits + budget.unfollow
OneReset == fwd \in Partial /\ relay # "conduit" /\ Lost = {}

\* On a tie the same fair action stays enabled and is not taken. A finite
\* descending rank eventually stops changing, so an infinite bad suffix
\* would then contradict weak fairness of that action.
Waiting == Choice' = Choice /\ ~Owed
MakesProgress ==
    IF ~Stuck \/ okey' # okey \/ ~Stuck' THEN TRUE
    ELSE IF budget' # budget THEN Fuel' < Fuel
    ELSE IF Block' # Block THEN Block' < Block
    ELSE IF Block > 0 THEN Waiting
    ELSE IF ~okey THEN IF Ready' # Ready THEN Ready' ELSE Waiting
    ELSE IF (app.req = "arm") # (app'.req = "arm") THEN app.req = "arm"
    ELSE IF h.sockFails' # h.sockFails THEN h.sockFails
    ELSE IF OneReset' # OneReset THEN OneReset
    ELSE IF h.probeOK' # h.probeOK THEN h.probeOK
    ELSE IF h.probeOK /\ h.unverified' # h.unverified THEN h.unverified' > h.unverified
    ELSE Waiting

ProgressProof == [][MakesProgress]_vars

=============================================================================
