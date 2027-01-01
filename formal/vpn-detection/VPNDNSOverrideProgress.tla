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

\* Each selected action is individually weakly fair in VPNDNSOverride. Once
\* nothing blocks the loop, the key and Ready differ for HSync to settle, or
\* agree, and only another probe can change Ready.
Settled == okey = Ready(h, relay)
Block == IF h.busy THEN 5 ELSE IF ExitPending THEN 4 ELSE IF h.pending THEN 3
         ELSE IF h.stopPending THEN 2 ELSE IF relay = "dead" THEN 1 ELSE 0
Choice == IF Block # 0 THEN Block ELSE IF Settled THEN 6 ELSE 0
Owed == CASE Choice = 5 -> HBusyEnd [] Choice = 4 -> HOwnerExit [] Choice = 3 -> HSync
          [] Choice = 2 -> HDeferredStop [] Choice = 1 -> HRelayRestart
          [] Choice = 6 -> HTick [] Choice = 0 -> HSync
CanProgress == ~Stuck \/ ENABLED <<Owed>>_vars

\* An IPv4 flap, and a VPN that connects, have two steps. While blocked,
\* only the blockage stage matters below the fault budgets.
Fuel == 2 * budget.v4flaps + (IF budget.inflap THEN 1 ELSE 0) + budget.disc + budget.flaps
       + budget.lb + budget.cfg + budget.exits + budget.crashes + budget.relay + budget.fwd
       + budget.stops + budget.lost + budget.refusals + budget.sock + budget.busy + budget.edits + budget.unfollow
       + 2 * (MaxVersions - ver) + (IF ~svc /\ ~budget.inflap /\ vkey \in Versions THEN 1 ELSE 0)
OneReset == svc /\ Conduit \in Partial /\ relay # "conduit" /\ Lost(h, relay) = {}

\* On a tie the same fair action stays enabled and is not taken. A finite
\* descending rank eventually stops changing, so an infinite bad suffix
\* would then contradict weak fairness of that action.
Waiting == Choice' = Choice /\ ~Owed
MakesProgress ==
    IF ~Stuck \/ okey' # okey \/ ~Stuck' THEN TRUE
    ELSE IF Fuel' # Fuel THEN Fuel' < Fuel
    ELSE IF Block' # Block THEN Block' < Block
    ELSE IF Block > 0 THEN Waiting
    ELSE IF Ready(h, relay)' # Ready(h, relay) THEN Ready(h, relay)'
    ELSE IF HelperCurrent' # HelperCurrent THEN HelperCurrent'
    ELSE IF h.sockFails' # h.sockFails THEN h.sockFails
    ELSE IF OneReset' # OneReset THEN OneReset
    ELSE IF h.unverified' # h.unverified THEN h.unverified' > h.unverified
    ELSE Waiting

ProgressProof == [][MakesProgress]_vars

=============================================================================
