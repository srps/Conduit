#!/usr/bin/env python3
"""Model-check the VPN detection chain (VPNDetection.tla) and the DNS entry of 0049 and 0082
(VPNDNSOverride.tla) with tlx, and with TLC as the independent reference (decision 0057).

    python3 formal/vpn-detection/check.py            # the checks CI runs
    python3 formal/vpn-detection/check.py --mutants  # also show each property catching its bug
    python3 formal/vpn-detection/check.py --only safety-core
    python3 formal/vpn-detection/check.py --spec override --mutants  # one spec's checks and mutants
    python3 formal/vpn-detection/check.py --full --mutants  # larger bounds, the `--full` checks and mutants
    python3 formal/vpn-detection/check.py --full=override --mutants  # the full tier for one spec only
    python3 formal/vpn-detection/check.py --spec detection --shard orchestrator --mutants  # one CI shard
    python3 formal/vpn-detection/check.py --engine both --mutants  # tlx and TLC side by side, compared
    python3 formal/vpn-detection/check.py --matrix detection  # the CI shard matrix, as JSON
    python3 formal/vpn-detection/check.py --ci-plan pull_request origin/main  # preview CI's model jobs
    python3 formal/vpn-detection/check.py --changed origin/main  # the covered files a branch changes
    python3 formal/vpn-detection/check.py --full-for origin/main # the specs those files belong to

`--engine auto` (the default) runs tlx where a pinned build exists (macOS arm64, Linux
x86_64 and arm64 with glibc) and says so; elsewhere it says it falls back to TLC.
`--engine tlx` or `--engine tlc` insists on one; `--engine both` runs each check and
mutant with both and fails on any difference in verdict, or in generated and distinct
states and depth for a completed search.

tlx is fetched from its GitHub release into formal/.tools/ and checked against the pinned
SHA-256 of the archive and of the binary; it runs in TLC-compatible mode (`-tlc`). TLC is
the pinned tla2tools.jar, fetched the same way, and needs Java 11 or later. Output lands in
formal/vpn-detection/.out/<check>/tlx.out or tlc.out; a tlx violation also writes
trace.json there.
"""
import argparse
import ast
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parent / ".tools"
OUT = HERE / ".out"

TLA_VERSION = "1.7.4"
TLA_URL = f"https://github.com/tlaplus/tlaplus/releases/download/v{TLA_VERSION}/tla2tools.jar"
TLA_SHA256 = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"

# tlx v0.2.1, the release decision 0057 benchmarked. Each archive's digest is the one the
# release's SHA256SUMS and GitHub's asset digest both give; the binary's is what that archive
# holds, so a binary changed after extraction is fetched again.
TLX_VERSION = "0.2.1"
TLX_URL = f"https://github.com/tlaplus-x/tlx/releases/download/v{TLX_VERSION}/tlx-{{target}}-v{TLX_VERSION}.tar.gz"
TLX_BUILDS = {  # (system, machine) -> (target, archive SHA-256, binary SHA-256)
    ("Darwin", "aarch64"): ("aarch64-apple-darwin",
                          "63dc9297a47bb00e691827dc1fcea13dfe8176778489d4d8ba11141df7430337",
                          "09d642492672f8a1833b755095365e92aadc67cc6b68316b753e9f764e674d70"),
    ("Linux", "aarch64"): ("aarch64-unknown-linux-gnu",
                           "4c4df4011865f4b5e5839616704d610bbb2bb1c7fc2634d1d7012f2bf5a3de2d",
                           "367f1fd629a92a2b3f97b010a9bf0d347204b29608d7244ee988290ad435308f"),
    ("Linux", "x86_64"): ("x86_64-unknown-linux-gnu",
                          "a9b9bed5fa82dd88e197c327d6ac5cf5aeff41eace1dbde646c45b32b4a9e7ce",
                          "874bdab610df32ee947b62e16ce8d718dc12f2d6e4c57ed7f2eb5e51f07d3af9"),
}
ENGINES = ("auto", "tlx", "tlc", "both")

# The code each spec covers. The release notes and the nightly run ask for a spec's full tier when any of it changed
# (`--full-for`); `scripts/check-model-drift.py` holds each change to it against the model (decision 0067).
COVERAGE = json.loads((HERE / "coverage.json").read_text())
HARNESS = "formal/vpn-detection/check.py"
SHARED = [HARNESS, "formal/vpn-detection/ci.py", "formal/vpn-detection/progress.py"]
MODEL = [*SHARED, "formal/vpn-detection/VPNDetection.tla", "formal/vpn-detection/VPNDetectionProgress.tla",
         ".claude/skills/vpn-detection-model/"]
OVERRIDE_MODEL = [*SHARED, "formal/vpn-detection/VPNDNSOverride.tla", "formal/vpn-detection/VPNDNSOverrideProgress.tla",
                  ".claude/skills/vpn-dns-override-model/"]


class Spec:
    def __init__(self, name, module, covered, model, constants, shards=("all",), full_shards=()):
        self.name, self.module, self.covered, self.model = name, module, covered, model
        self.constants = constants
        # The CI shards: one job each. A check names its shard; a mutant runs in its check's,
        # or in the first one. Every shard must select something in each tier it runs in, and a
        # `full_shards` one nothing in the default tier (`validate`).
        self.shards = list(shards) + list(full_shards)
        self.full_shards = list(full_shards)
        # Open bugs as (old, new) edits: checks run with the fix; the spec's text runs as a `bug-` mutant that must fail.
        self.fixes = []

    def text(self):
        text = (HERE / f"{self.module}.tla").read_text()
        for old, new in self.fixes:
            if text.count(old) != 1:
                sys.exit(f"{self.name}: open-bug fix {old!r} is no longer in the spec exactly once; "
                         "if the code was fixed, flip the switch in the spec and turn the bug into a mutant")
            text = text.replace(old, new)
        return text


# safety-orchestrator is the slowest default check; its own shard runs beside the rest.
# At full bounds the two helper outage searches and relay safety each warrant a runner.
# `combined` holds the full-tier check that needs a larger tlx budget than the others.
DETECTION = Spec("detection", "VPNDetection", list(COVERAGE["detection"]), MODEL, {"GatewayUnderManagedDomain": "TRUE"},
                 shards=("rest", "orchestrator"), full_shards=("helper-liveness", "helper-safety", "combined"))
# TLC's full tier of liveness and helper-faults is most of the override's time; each runs beside the rest.
OVERRIDE = Spec("override", "VPNDNSOverride", list(COVERAGE["override"]), OVERRIDE_MODEL, {},
                shards=("rest", "liveness", "helper-faults"), full_shards=("relay-safety",))
SPECS = {spec.name: spec for spec in (DETECTION, OVERRIDE)}

SAFETY = ["TypeOK", "NoEntryFilesOffVPN", "GateFollowsLastPublished", "NothingPublishedAfterStop",
          "OrchestratorOnlyFromReadings", "SweepsNotHeldWhenDefinite", "OrchestratorAfterEntryFiles",
          "OrchestratorFollowsLastPublished", "ApplyOnlyFromCurrentSession", "PromptRead"]
LIVENESS = ["NoStuckUnknown", "FilesFollowVPN", "VPNReconnects"]
OVERRIDE_SAFETY = ["TypeOK", "KeyHasRelay", "KeyAnswered", "VPNKeyUntouched", "NoLoopbackTarget", "KeyWithdrawn",
                   "InternalNamesServed", "NoSelfReference", "BoundHeld", "OffVPNOnlyConduit", "AsksOnlyWhileDNSOn",
                   "StopEndsEntry", "NamesOnlyWhileFollowing", "AsksKeepUp", "LatestSetWins"]
OVERRIDE_LIVENESS = ["EventuallyWithdrawn", "KeyReturns"]
TEMPORAL = set(LIVENESS) | set(OVERRIDE_LIVENESS)

# The bounds: how much the environment may do in one behaviour. Every check runs two Starts,
# one of whose Stops may take the proxy alone down, one tunnel drop and one store outage;
# each adds one more kind of trouble, because all of them at once is more states than a CI
# run affords.
BASE = dict(MaxStarts=2, MaxProxyStops=1, MaxTunnelDrops=1, MaxSilentChanges=0, MaxStoreBreaks=1, MaxCancelFailures=0,
            MaxHelperOutages=0, MaxCallbackRestarts=0, MaxPrompts=0, WithOrchestrator="FALSE")
CORE = dict(BASE, MaxCancelFailures=1, MaxCallbackRestarts=1)
# Here the one tunnel change is the one whose notification is lost, and the host may ask for a reading
# (a wake or a settled path change, U5) that finds it.
LOST_NOTIFICATION = dict(BASE, MaxTunnelDrops=0, MaxSilentChanges=1, MaxPrompts=1)
HELPER = dict(BASE, MaxHelperOutages=1)
ORCHESTRATOR = dict(BASE, WithOrchestrator="TRUE")
# A request for a reading carried through to the orchestrator: an unnotified change and two requests,
# so two can share one queued reading, beside a Stop of the proxy alone. No notified drop or store
# outage, so it stays small.
ORCHESTRATOR_PROMPTS = dict(ORCHESTRATOR, MaxTunnelDrops=0, MaxSilentChanges=1, MaxStoreBreaks=0, MaxPrompts=2)
SAFETY_BOUNDS = BASE
LIVENESS_BOUNDS = BASE


class Budget:
    """What one tlx run may take: `maxmem` is tlx's internal budget (the process's resident size
    runs about a third above it), `maxdisk` its spill files. A run that needs more stops with exit
    255, which fails. `memory_gib` and `disk_gib`, when set, are what the machine must have before
    the run starts, so a runner too small for it fails at once and says why."""

    def __init__(self, maxmem="4G", maxdisk="8G", memory_gib=0, disk_gib=0):
        self.maxmem, self.maxdisk, self.memory_gib, self.disk_gib = maxmem, maxdisk, memory_gib, disk_gib


# The budget decision 0057 measured every check at: the default and full tiers complete within it.
BUDGET = Budget()
TLX_ONLY = ("tlx",)
BOTH_ENGINES = ("tlx", "tlc")


class Check:
    def __init__(self, name, bounds, invariants=(), properties=(), full=None, spec=DETECTION, shard=None,
                 budget=BUDGET, engines=BOTH_ENGINES, why_tlx_only=None, full_shard=None):
        self.name, self.bounds = name, bounds  # None: a `--full` check only
        self.full = full or bounds  # the bounds `--full` runs
        self.invariants, self.properties = list(invariants), list(properties)
        self.spec = spec
        self.shard = shard or spec.shards[0]
        self.full_shard = full_shard or self.shard
        self.budget = budget
        # The engines that can finish it. TLC skips a tlx-only check and says why, so a run with
        # TLC alone checks what it always did and a run with both compares what both can finish.
        self.engines, self.why_tlx_only = engines, why_tlx_only

    def shard_for(self, full):
        return self.full_shard if full else self.shard

    def bounds_for(self, full, only):
        """The bounds this run uses, or None when the tier does not run this check."""
        if full:
            return self.full
        return self.full if self.bounds is None and only == self.name else self.bounds

    def config(self, next_action="Next"):
        lines = ["SPECIFICATION Spec" if self.properties else f"INIT Init\nNEXT {next_action}", "CONSTANTS"]
        lines += [f"  {k} = {v}" for k, v in {**self.bounds, **self.spec.constants}.items()]
        if self.invariants:
            lines.append("INVARIANTS " + " ".join(self.invariants))
        if self.properties:
            lines.append("PROPERTIES " + " ".join(self.properties))
        return "\n".join(lines) + "\n"


CHECKS = [
    Check("safety-core", CORE, invariants=SAFETY),
    # Every safety invariant and every liveness property at the same bounds, in one run: the
    # invariants are checked on the states the liveness run explores anyway.
    Check("lost-notification", LOST_NOTIFICATION, invariants=SAFETY, properties=LIVENESS),
    # The outcomes of operations queued around a helper outage, recorded in any order, are the
    # costliest interleavings: one Start by default, two with `--full`.
    Check("safety-helper-outage", dict(HELPER, MaxStarts=1), invariants=SAFETY, full=HELPER,
          full_shard="helper-safety"),
    Check("safety-orchestrator", ORCHESTRATOR, invariants=SAFETY, shard="orchestrator"),
    Check("orchestrator-prompts", ORCHESTRATOR_PROMPTS, invariants=SAFETY, shard="orchestrator"),
    Check("liveness", LIVENESS_BOUNDS, invariants=["TypeOK"], properties=LIVENESS),
    # By default one Start and no store outage. `--full` adds the store outage: the repair must
    # then remove the files while the proxy runs and the gate stays .unknown.
    Check("liveness-helper-outage", dict(HELPER, MaxStarts=1, MaxStoreBreaks=0), invariants=["TypeOK"],
          properties=LIVENESS, full=dict(HELPER, MaxStarts=1), full_shard="helper-liveness"),
    # Two Starts with the helper outage and no store outage: after a Stop of the proxy alone the
    # monitor runs on, so a report landing while the next Start applies queues a correction,
    # which can fail while the helper is down. `--full` only; the next check adds the store outage.
    Check("liveness-restart-helper-outage", None, invariants=["TypeOK"], properties=LIVENESS,
          full=dict(HELPER, MaxStoreBreaks=0)),
    # The same with the store outage as well: every fault budget of the full `safety-helper-outage`,
    # whose graph it shares, under fair liveness. TLC ran past 70 minutes and 12 GB of state on a
    # 12-core laptop without finishing it, before the proxy-alone Stop was in the model; tlx finished
    # it. At 745a08a tlx did: 28.4M distinct states, depth 66, 275 s with 4 workers on an M5 Max,
    # 7.97 GB resident at -maxmem 6G and 5.5 GiB of spill files (decision 0057). `--full` only,
    # on tlx alone, in its own shard, with room to spare on a 16 GB runner.
    Check("liveness-restart-helper-store-outage", None, invariants=["TypeOK"], properties=LIVENESS,
          full=HELPER, shard="combined", engines=TLX_ONLY,
          budget=Budget(maxmem="6G", maxdisk="24G", memory_gib=12, disk_gib=26),
          why_tlx_only="TLC ran past 70 minutes and 12 GB without finishing"),
]

# Each override safety check takes one class of trouble: all of them at once exhausts TLC's memory.
OVERRIDE_NONE = dict(MaxVersions=1, MaxDisconnects=0, MaxGateFlaps=0, MaxIPv4Flaps=0, MaxLoopbackLists=0,
                     MaxConfigdRestarts=0, MaxOwnerExits=0, MaxHelperCrashes=0, MaxRelayDeaths=0,
                     MaxForwarderFaults=0, MaxDNSStops=0, MaxLostReplies=0, MaxRemovalRefusals=0,
                     MaxProbeSocketFailures=0, MaxBusyCommands=0, MaxDNSEdits=0, MaxFollowOffs=0)
OVERRIDE_CLIENT = dict(OVERRIDE_NONE, MaxVersions=3, MaxDisconnects=1, MaxGateFlaps=1, MaxIPv4Flaps=1,
                       MaxLoopbackLists=1, MaxConfigdRestarts=1, MaxDNSStops=1)
OVERRIDE_PROCESS = dict(OVERRIDE_NONE, MaxVersions=2, MaxDisconnects=1, MaxIPv4Flaps=1, MaxOwnerExits=1,
                        MaxHelperCrashes=1, MaxDNSStops=1, MaxLostReplies=1, MaxRemovalRefusals=1)
OVERRIDE_RELAY = dict(OVERRIDE_NONE, MaxVersions=2, MaxDisconnects=1, MaxLoopbackLists=1,
                      MaxRelayDeaths=1, MaxForwarderFaults=1, MaxDNSStops=1)
OVERRIDE_LIVE = dict(OVERRIDE_NONE, MaxVersions=2, MaxDisconnects=1, MaxIPv4Flaps=1, MaxConfigdRestarts=1,
                     MaxOwnerExits=1, MaxRelayDeaths=1, MaxForwarderFaults=1)
OVERRIDE_HELPER_FAULTS = dict(OVERRIDE_NONE, MaxVersions=1, MaxDisconnects=1, MaxOwnerExits=1, MaxForwarderFaults=1,
                              MaxDNSStops=1, MaxRemovalRefusals=1, MaxProbeSocketFailures=1, MaxBusyCommands=1)
# A DNS section edit's restart and following turned off (#403), with a lost reply and a gate flap to vary the arm.
OVERRIDE_DNS_EDIT = dict(OVERRIDE_NONE, MaxVersions=2, MaxGateFlaps=1, MaxLostReplies=1, MaxDNSStops=1,
                         MaxDNSEdits=2, MaxFollowOffs=1)
CHECKS += [
    Check("override-safety-client", OVERRIDE_CLIENT, invariants=OVERRIDE_SAFETY,
          full=dict(OVERRIDE_CLIENT, MaxVersions=4, MaxOwnerExits=1), spec=OVERRIDE),
    Check("override-safety-process", OVERRIDE_PROCESS, invariants=OVERRIDE_SAFETY,
          full=dict(OVERRIDE_PROCESS, MaxVersions=3, MaxConfigdRestarts=1), spec=OVERRIDE),
    Check("override-safety-relay", OVERRIDE_RELAY, invariants=OVERRIDE_SAFETY,
          full=dict(OVERRIDE_RELAY, MaxGateFlaps=1, MaxOwnerExits=1), spec=OVERRIDE, full_shard="relay-safety"),
    Check("override-liveness", OVERRIDE_LIVE, invariants=["TypeOK"], properties=OVERRIDE_LIVENESS,
          full=dict(OVERRIDE_LIVE, MaxGateFlaps=1), spec=OVERRIDE, shard="liveness"),
    # The second fault of the full tier apart, here and in the next two: with both, each search passed 40M states, and
    # the largest liveness search TLC has finished on a hosted runner has 27M.
    Check("override-liveness-lost-reply", None, invariants=["TypeOK"], properties=OVERRIDE_LIVENESS,
          full=dict(OVERRIDE_LIVE, MaxLostReplies=1), spec=OVERRIDE, shard="liveness"),
    Check("override-helper-faults", OVERRIDE_HELPER_FAULTS, invariants=OVERRIDE_SAFETY, properties=OVERRIDE_LIVENESS,
          full=dict(OVERRIDE_HELPER_FAULTS, MaxRelayDeaths=1), spec=OVERRIDE, shard="helper-faults"),
    Check("override-helper-faults-ipv4-flap", None, invariants=OVERRIDE_SAFETY, properties=OVERRIDE_LIVENESS,
          full=dict(OVERRIDE_HELPER_FAULTS, MaxIPv4Flaps=1), spec=OVERRIDE, shard="helper-faults"),
    Check("override-dns-edit", OVERRIDE_DNS_EDIT, invariants=OVERRIDE_SAFETY,
          full=dict(OVERRIDE_DNS_EDIT, MaxDisconnects=1), spec=OVERRIDE),
    Check("override-dns-edit-forwarder-fault", None, invariants=OVERRIDE_SAFETY,
          full=dict(OVERRIDE_DNS_EDIT, MaxForwarderFaults=1), spec=OVERRIDE),
]

CHECK_NAMED = {check.name: check for check in CHECKS}
# Names a check had before it was merged into another; `--only` runs the one it is now part of.
RENAMED = {"safety-lost-notification": "lost-notification", "liveness-lost-notification": "lost-notification"}


class Mutant:
    """A historical bug, mirrored in the spec. `swift` names the scratch change in the product code."""

    def __init__(self, name, swift, edits, expect, bounds=None, check=None, spec=DETECTION):
        self.name, self.swift, self.edits, self.expect = name, swift, edits, expect
        self.spec = spec
        live = expect in TEMPORAL
        # `check`: the check that catches it, at that check's bounds in each tier (`bounds_for`).
        self.check = check
        self.bounds = bounds or (LIVENESS_BOUNDS if live else SAFETY_BOUNDS)

    def text(self):
        text = self.spec.text()
        for old, new in self.edits:
            if text.count(old) != 1:
                sys.exit(f"mutant {self.name}: the spec no longer has exactly one copy of {old!r}; update it")
            text = text.replace(old, new)
        return text

    def shard_for(self, full):
        return CHECK_NAMED[self.check].shard_for(full) if self.check else self.spec.shards[0]

    def bounds_for(self, full, only):
        """The bounds this run uses, or None when the tier does not run this mutant."""
        if not self.check:
            return self.bounds
        check = CHECK_NAMED[self.check]
        return check.full if full or (only and check.bounds is None) else check.bounds


MUTANTS = [
    Mutant("a1-no-prime",
           "VPNStatusMonitor.start: the queued block makes the session but never calls attempt(generation)",
           [("    THEN /\\ sess' = NewSession(g)\n         /\\ Attempt(g, NewSession(g))",
             "    THEN /\\ sess' = NewSession(g)\n         /\\ mon' = mon /\\ UNCHANGED <<lc, liveSubs>>")],
           "NoStuckUnknown"),
    Mutant("a2-no-retry",
           "VPNStatusMonitor.reconcile: `case .failed` sets readDue = nil instead of retry.due",
           [("ReadDue(reading) == TRUE", "ReadDue(reading) == reading # \"failed\"")],
           "NoStuckUnknown"),
    Mutant("b1-publish-after-stop",
           "VPNStatusMonitor.reconcile: the isCurrent checks inside barrier.deliver removed (before 54a5f254)",
           [("EnterCheck == IsCurrent(mon.gen)", "EnterCheck == TRUE"),
            ("VerdictCheckOK == IsCurrent(mon.gen)", "VerdictCheckOK == TRUE")],
           "NothingPublishedAfterStop"),
    Mutant("b2-stop-ignores-barrier",
           "VPNStatusMonitor.stop: the teardown runs outside barrier.stop",
           [("StopWaitsForBarrier == mon.pc \\notin BarrierPCs", "StopWaitsForBarrier == TRUE")],
           "NothingPublishedAfterStop"),
    Mutant("b3-failure-before-stop-dropped",
           "RuntimeHost.handleVPNStateChange: `guard networkPathObserving else { return }` (the 179b477f shape), "
           "so a report that lands after a whole-host Stop never reaches the orchestrator: a store failure "
           "published just before the Stop leaves it on the last definite verdict",
           [("HostTakesReports == TRUE", "HostTakesReports == ObserversRunning")],
           "OrchestratorFollowsLastPublished", check="safety-orchestrator"),
    Mutant("c-unknown-keeps-files",
           "SplitDNSVPNGate.entriesWanted: `.unknown` returns true (before 0048, c9df90bb)",
           [("Wanted(v) == v \\in {\"connected\", \"reasserting\"}",
             "Wanted(v) == v \\in {\"connected\", \"reasserting\", \"unknown\"}")],
           "NoEntryFilesOffVPN"),
    Mutant("c-bootstrap-deadlock",
           "SplitDNSVPNGate.entriesWanted: `.unknown` returns true, on a store that stays unreadable",
           [("Wanted(v) == v \\in {\"connected\", \"reasserting\"}",
             "Wanted(v) == v \\in {\"connected\", \"reasserting\", \"unknown\"}")],
           "VPNReconnects"),
    Mutant("ac-stuck-unknown-deadlock",
           "Both: no prime at start and `.unknown` keeps the files (July 2026, 853021fc)",
           [("    THEN /\\ sess' = NewSession(g)\n         /\\ Attempt(g, NewSession(g))",
             "    THEN /\\ sess' = NewSession(g)\n         /\\ mon' = mon /\\ UNCHANGED <<lc, liveSubs>>"),
            ("Wanted(v) == v \\in {\"connected\", \"reasserting\"}",
             "Wanted(v) == v \\in {\"connected\", \"reasserting\", \"unknown\"}")],
           "VPNReconnects"),
    Mutant("order-unchecked",
           "RuntimeHost.handleVPNStateChange: the gate takes every report, without splitDNSGateOrder.admit (#155)",
           [("GateAdmitsAt(r, applied) == r.seq > applied", "GateAdmitsAt(r, applied) == TRUE")],
           "GateFollowsLastPublished"),
    Mutant("u5-wake-guesses-connected",
           "ProxyOrchestrator.handleSystemWake: put back recoverStaleReassertingAfterWake, which wrote `.connected` over a "
           "stale `.reasserting` when the upstream answered while the monitor could read (before U5, #314)",
           [("    /\\ orch' = orch\n",
             "    /\\ orch' = IF host.started /\\ orch.definite = \"reasserting\" /\\ ~orch.blind\n"
             "              THEN [orch EXCEPT !.definite = \"connected\", !.sweeps = \"running\"] ELSE orch\n")],
           "OrchestratorOnlyFromReadings", check="orchestrator-prompts"),
    Mutant("u5-prompt-reads-nothing",
           "VPNStatusMonitor.requestReconcile: returns without queuing `attempt`, so a wake or a settled path change "
           "leaves the verdict to the next notification or the 60 s audit (#314)",
           [("              ELSE Append(monQ, [kind |-> \"prompt\", gen |-> lc.generation, cur |-> FALSE])\n",
             "              ELSE monQ\n")],
           "PromptRead", check="lost-notification"),
    Mutant("blinded-keeps-sweeps",
           "VPNReactionHistory.record: `wasBlind ||` dropped from the confirmed guard, so the same definite "
           "verdict after a blind reading returns nil and the held sweeps never resume",
           [("ConfirmsAfterBlind(o) == o.blind", "ConfirmsAfterBlind(o) == FALSE")],
           "SweepsNotHeldWhenDefinite", check="safety-orchestrator"),
    Mutant("repair-takes-stale-outcome",
           "SplitDNSEntryFileRepair.record: the `startedAt < generation` guard removed, so an older success "
           "recorded after a newer failure forgets the failure",
           [("RecordKeeps(o) == ~(o.place < repair.generation)", "RecordKeeps(o) == TRUE")],
           "NoEntryFilesOffVPN", bounds=HELPER),
    Mutant("started-after-observers",
           "RuntimeHost.applyProxySurfaces: `runtimeStarted = true` moved after startObservers, so a report "
           "landing while the DNS and tunnel members start acts as for a stopped proxy",
           [("StartedAtSurfaces == TRUE", "StartedAtSurfaces == FALSE")],
           "FilesFollowVPN"),
    Mutant("orchestrator-before-files",
           "RuntimeHost.handleVPNStateChange: orchestrator.handleVPNStateChange called before "
           "`await reconcileEntryFiles`",
           [("OrchestratorAfterFiles == TRUE", "OrchestratorAfterFiles == FALSE")],
           "OrchestratorAfterEntryFiles", check="safety-orchestrator"),
    Mutant("orchestrator-order-unchecked",
           "ProxyOrchestrator.handleVPNStateChange: the `vpnObservations.admit` check removed (#155)",
           [("OrchAdmits(r) == r.seq > orch.seq", "OrchAdmits(r) == TRUE")],
           "OrchestratorFollowsLastPublished", check="safety-orchestrator"),
    Mutant("retry-skips-unknown",
           "SplitDNSEntryFileRepair.desiredOperation returns nil for an `.unknown` gate, so planRetry runs "
           "nothing: a removal that failed while the gate is .unknown, after a Stop or on an unreadable store, "
           "is never retried",
           [("    /\\ repair.pending /\\ helperUp /\\ ~repair.inFlight\n",
             "    /\\ repair.pending /\\ helperUp /\\ ~repair.inFlight /\\ host.gate # \"unknown\"\n")],
           "FilesFollowVPN", check="liveness-helper-outage"),
    Mutant("correction-failure-dropped",
           "RuntimeHost.applyProxySurfaces: the gate-moved correction runs its operation but does not "
           "record a failure, so nothing is pending and no retry comes",
           [("    LET keep    == RecordKeeps(o)\n",
             "    LET keep    == RecordKeeps(o) /\\ (o.ok \\/ o.owner # \"correction\")\n")],
           "FilesFollowVPN", check="liveness-restart-helper-outage"),
    Mutant("u4-gate-kept-at-stop",
           "RuntimeHost.stopVPNMonitor: `splitDNSGate = SplitDNSVPNGate()` removed, so the next Start applies "
           "entry files from the stopped session's verdict (before #324)",
           [("GateForgetsAtStop == TRUE", "GateForgetsAtStop == FALSE")],
           "ApplyOnlyFromCurrentSession"),
    Mutant("u4-no-fence-at-stop",
           "RuntimeHost.stopVPNMonitor: `splitDNSGateOrder.skip(through: vpnSequencer.issued)` removed, so a "
           "report stamped before the stop lands after it and restores the verdict",
           [("FenceAtStop == TRUE", "FenceAtStop == FALSE")],
           "ApplyOnlyFromCurrentSession"),
    Mutant("stop-gate-reset-before-dns-teardown",
           "RuntimeHostLifecycle.tearDown: reset `splitDNSGate` beside `runtimeStarted = false`, before the "
           "awaited DNS teardown, while the monitor still runs, so a report landing in between restores the "
           "stopped session's verdict (the order c9bfbd1 made reachable)",
           [("""    /\\ host' = [host EXCEPT !.phase = IF whole THEN "stopWhole" ELSE "stopProxy", !.started = FALSE]
    /\\ UNCHANGED <<store, monVars, platQ, done, files, helperUp, repair, orchVars, ghost>>""",
             """    /\\ host' = [host EXCEPT !.phase = IF whole THEN "stopWhole" ELSE "stopProxy", !.started = FALSE,
                            !.gate = IF whole THEN "unknown" ELSE @]
    /\\ ghost' = [ghost EXCEPT !.forgot = @ \\/ whole]
    /\\ UNCHANGED <<store, monVars, platQ, done, files, helperUp, repair, orchVars>>"""),
            ("""!.gate = IF whole /\\ GateForgetsAtStop THEN "unknown" ELSE @,""", """!.gate = @,""")],
           "GateFollowsLastPublished"),
]


def override_mutant(name, swift, edits, expect, bounds=None):
    live = expect in TEMPORAL
    check = "override-liveness" if live and not bounds else None
    bounds = bounds or (None if live else OVERRIDE_MUTANT)
    return Mutant(name, swift, edits, expect, bounds=bounds, check=check, spec=OVERRIDE)


OVERRIDE_MUTANT = dict(OVERRIDE_NONE, MaxVersions=2, MaxDisconnects=1, MaxGateFlaps=1, MaxIPv4Flaps=1,
                       MaxOwnerExits=1, MaxHelperCrashes=1, MaxDNSStops=1, MaxForwarderFaults=1)
OVERRIDE_FORWARDER_ONLY = dict(OVERRIDE_NONE, MaxVersions=2, MaxForwarderFaults=1)
OVERRIDE_LOOPBACK = dict(OVERRIDE_NONE, MaxVersions=2, MaxLoopbackLists=1, MaxForwarderFaults=1)
# A key the store will not let go of, so the relay turns to whatever servers it was given.
OVERRIDE_LOOPBACK_REFUSED = dict(OVERRIDE_NONE, MaxVersions=1, MaxLoopbackLists=1, MaxRemovalRefusals=1)
OVERRIDE_CONFIGD = dict(OVERRIDE_NONE, MaxVersions=2, MaxConfigdRestarts=1)
OVERRIDE_LOST_REPLY = dict(OVERRIDE_NONE, MaxVersions=2, MaxGateFlaps=1, MaxLostReplies=1)
OVERRIDE_REFUSED_STOP = dict(OVERRIDE_NONE, MaxVersions=1, MaxDNSStops=1, MaxRemovalRefusals=1)
OVERRIDE_REFUSED_EXIT = dict(OVERRIDE_NONE, MaxVersions=1, MaxOwnerExits=1, MaxRemovalRefusals=1)
OVERRIDE_SOCKET_FAILS = dict(OVERRIDE_NONE, MaxVersions=1, MaxForwarderFaults=1, MaxProbeSocketFailures=1)
OVERRIDE_BUSY = dict(OVERRIDE_NONE, MaxVersions=1, MaxBusyCommands=1)
OVERRIDE_BUSY_REFUSED = dict(OVERRIDE_BUSY, MaxRemovalRefusals=1)
OVERRIDE_RESTART = dict(OVERRIDE_NONE, MaxVersions=1, MaxDNSEdits=1)
OVERRIDE_DISCONNECT = dict(OVERRIDE_NONE, MaxVersions=1, MaxDisconnects=1)

# The DNS entry (0082, with 0049's rules under a full tunnel): each `swift` text names the change in the code that breaks it.
MUTANTS += [
    override_mutant(
        "ov-no-per-query-failover",
        "DNSFailoverUDPRelay.receiveFromConduit and .expire, DNSFailoverTCPRelay.serve: fail over to the VPN's "
        "servers only when the publisher's tick sets the mode, so a lookup to a forwarder that refuses or stays "
        "silent goes unanswered until the next probe",
        [("PerQueryFailover == TRUE", "PerQueryFailover == FALSE")],
        "KeyAnswered", bounds=OVERRIDE_FORWARDER_ONLY),
    override_mutant(
        "ov-key-points-at-conduit",
        "DNSEntryPublisher.ownKey: name the forwarder's port instead of the relay's, so a forwarder that is gone or "
        "silent leaves every lookup unanswered",
        [("KeyTargetsRelay == TRUE", "KeyTargetsRelay == FALSE")],
        "KeyAnswered", bounds=OVERRIDE_FORWARDER_ONLY),
    override_mutant(
        "ov-failover-to-loopback",
        "DNSFailoverRoute.setServers and DNSEntryValidation.failoverServers: keep the loopback servers, so a "
        "failed-over lookup is sent to a loopback address",
        [("FiltersLoopback == TRUE", "FiltersLoopback == FALSE")],
        "NoLoopbackTarget", bounds=OVERRIDE_LOOPBACK_REFUSED),
    override_mutant(
        "ov-servers-kept-off-vpn",
        "DNSEntryPublisher.updateRoute: delete `relay.setFailoverServers([])` for a primary service that is no full "
        "tunnel, so after a disconnect a slow Conduit's lookups go to the VPN's old servers",
        [("ForgetsServersOffVPN == TRUE", "ForgetsServersOffVPN == FALSE")],
        "OffVPNOnlyConduit", bounds=OVERRIDE_DISCONNECT),
    override_mutant(
        "ov-unusable-vpn-list-matches",
        "DNSEntryPublisher.updateRoute: drop `tunnel != nil`, so a full tunnel whose DNS key lists no usable server "
        "matches a request that names no tunnel, and the entry comes before that VPN's own DNS",
        [("WithholdsUnnamed == TRUE", "WithholdsUnnamed == FALSE")],
        "KeyWithdrawn", bounds=OVERRIDE_LOOPBACK),
    override_mutant(
        "ov-servers-come-late",
        "DNSEntryPublisher.updateRoute: drop the `setMode(.vpn)` for servers that come after Conduit lost lookups, so "
        "the entry is published with the relay still sending them to Conduit until the next tick",
        [("TurnsWhenServersCome == TRUE", "TurnsWhenServersCome == FALSE")],
        "KeyAnswered", bounds=OVERRIDE_LOOPBACK),
    override_mutant(
        "ov-key-kept-after-owner-exit",
        "DNSEntryPublisher.ownerExited: do nothing, so the key stays published",
        [("WithdrawsOnExit == TRUE", "WithdrawsOnExit == FALSE")],
        "KeyWithdrawn"),
    override_mutant(
        "ov-no-note-exit",
        "HelperDaemon: delete `watchOwner(...)`, so the key outlives an owner that exited",
        [("WatchOwner == TRUE", "WatchOwner == FALSE")],
        "KeyWithdrawn"),
    override_mutant(
        "ov-no-republish-after-configd-restart",
        "DNSEntryPublisher.reconcile: `guard !published || store.ownKeyState() == .absent` becomes `guard !published`, "
        "so after configd restarts and drops the key it stays gone while the helper believes it published",
        [("NoticesOwnKey == TRUE", "NoticesOwnKey == FALSE")],
        "KeyReturns", bounds=OVERRIDE_CONFIGD),
    override_mutant(
        "ov-writes-vpn-key",
        "DNSEntryPublisher.reconcile: also write 127.0.0.1 into the VPN's own `State:/Network/Service/<id>/DNS`",
        [("WritesVPNKey == FALSE", "WritesVPNKey == TRUE")],
        "VPNKeyUntouched"),
    override_mutant(
        "ov-reads-own-key",
        "PushedResolverReading.parse: delete `where serviceID != HelperConstants.dnsEntryServiceID`, "
        "so Conduit's own key is read as a pushed resolver and 127.0.0.1 enters the live split-DNS set",
        [("IgnoresOwnKey == TRUE", "IgnoresOwnKey == FALSE")],
        "NoSelfReference"),
    override_mutant(
        "ov-kept-stop-asks",
        "RuntimeHostDNSEntry.endSystemDNS: `setDNSServing(.entry)` instead of `.relay` for a Stop that kept the relay "
        "serving, so Conduit takes the Mac's DNS again behind the Stop (8a29485)",
        [('app\' = IF app.dns = "on" THEN Sent(app, "serve"', 'app\' = IF TRUE THEN Sent(app, "serve"')],
        "AsksOnlyWhileDNSOn"),
    override_mutant(
        "ov-named-before-live-set",
        "DNSEntryPolicy.tunnel: delete `tunnel.servers.allSatisfy(input.serversInUse.contains)`, "
        "so the tunnel is named before the live set has the VPN's servers",
        [("ServersInUse == TRUE", "ServersInUse == FALSE")],
        "InternalNamesServed"),
    override_mutant(
        "ov-set-dropped-before-release",
        "RuntimeHostSplitDNSDetection.applyPendingSplitDNSDetection: apply a new set while "
        "`dnsEntryReleases(before:)` holds, before the helper let go of the tunnel",
        [("HoldsForRelease == TRUE", "HoldsForRelease == FALSE")],
        "InternalNamesServed"),
    override_mutant(
        "ov-stop-drops-set-first",
        "RuntimeHostDNSEntry.dnsEntryReleases: return false when there is nothing to ask, so a disconnect during a Stop "
        "drops the VPN's servers while the helper still sends their names to Conduit",
        [("HoldsWithNothingToAsk == TRUE", "HoldsWithNothingToAsk == FALSE")],
        "InternalNamesServed"),
    override_mutant(
        "ov-held-set-outlives-newer",
        "RuntimeHostSplitDNSDetection.applyPendingSplitDNSDetection: drop `dnsEntryHeldSet != nil`, so a set that needs "
        "no release is applied past a held one, and the older held set then replaces it",
        [("HoldsBehindHeld == TRUE", "HoldsBehindHeld == FALSE")],
        "LatestSetWins", bounds=OVERRIDE_LOST_REPLY),
    override_mutant(
        "ov-failed-request-counts",
        "DNSEntryController.heldTunnel: take the last request's tunnel for the helper's, so one that never reached the "
        "helper releases the VPN's servers",
        [("TracksUnconfirmed == TRUE", "TracksUnconfirmed == FALSE")],
        "InternalNamesServed", bounds=OVERRIDE_LOST_REPLY),
    override_mutant(
        "ov-tick-ignores-refused",
        "DNSEntryPublisher.confirm: a refusal never clears `probeOK`, so the streak of "
        "`refusedTicksToWithdraw` (2) never withdraws the key, with the `unverifiedSecondsToWithdraw` "
        "backstop removed too, in `confirm` and in `hold`, since it alone would still withdraw",
        [("!.probeOK = @ /\\ hh.refused + 1 < 2", "!.probeOK = @"), ("ProbeBounded == TRUE", "ProbeBounded == FALSE"),
         ("AgeGate == TRUE", "AgeGate == FALSE")],
        "EventuallyWithdrawn", bounds=OVERRIDE_FORWARDER_ONLY),
    override_mutant(
        "ov-tick-ignores-silent",
        "DNSEntryPublisher.confirm: a silence never clears `probeOK`, so the streak of "
        "`silentTicksToWithdraw` (3) never withdraws the key, with the `unverifiedSecondsToWithdraw` "
        "backstop removed too, in `confirm` and in `hold`, since it alone would still withdraw",
        [("!.probeOK = @ /\\ hh.silent + 1 < 3", "!.probeOK = @"), ("ProbeBounded == TRUE", "ProbeBounded == FALSE"),
         ("AgeGate == TRUE", "AgeGate == FALSE")],
        "EventuallyWithdrawn", bounds=OVERRIDE_FORWARDER_ONLY),
    override_mutant(
        "ov-stop-ignores-pending-cleanup",
        "DNSEntryPublisher.endRelay: stop the relay even while `cleanupPending`, so a key whose removal the store "
        "refused names a relay that is gone",
        [("KeepsRelayWhilePending == TRUE", "KeepsRelayWhilePending == FALSE")],
        "KeyHasRelay", bounds=OVERRIDE_REFUSED_STOP),
    override_mutant(
        "ov-pending-cleanup-forgotten",
        "DNSEntryPublisher.removeKey: after a refused removal and `closeSession`, report the key withdrawn "
        "without a read showing it gone, so a key the closed session still holds is never removed",
        [("TracksPendingCleanup == TRUE", "TracksPendingCleanup == FALSE")],
        "KeyHasRelay", bounds=OVERRIDE_REFUSED_EXIT),
    override_mutant(
        "ov-failed-probe-keeps-key",
        "DNSEntryPublisher.confirm: a `.failed` probe keeps `probeOK` and nothing bounds the time since the "
        "last confirmed answer, in `confirm` or in `hold`, so a helper whose probe socket keeps failing holds the key "
        "for a silent Conduit",
        [("ProbeBounded == TRUE", "ProbeBounded == FALSE"),
         ("AgeGate == TRUE", "AgeGate == FALSE")],
        "EventuallyWithdrawn", bounds=OVERRIDE_SOCKET_FAILS),
    override_mutant(
        "ov-real-query-failure-per-interval",
        "DNSEntryPublisher.consumeProgress: judge the real queries one interval at a time, so once the relay is on the "
        "VPN's servers the next answered probe sends the lookups back to a forwarder that answers only the probe name, "
        "and the key is never withdrawn",
        [("SticksRealQueryFailure == TRUE", "SticksRealQueryFailure == FALSE")],
        "EventuallyWithdrawn"),
    override_mutant(
        "ov-relay-stopped-after-publish",
        "DNSEntryPublisher.endRelay and .removeKey: stop a relay deferred for a pending cleanup after the event that "
        "completed the cleanup, with no hold on publishing and no cancel by a Start, so a key published meanwhile names "
        "a relay that is then stopped",
        [("StopsBeforePublish == TRUE", "StopsBeforePublish == FALSE")],
        "KeyHasRelay", bounds=OVERRIDE_REFUSED_STOP),
    override_mutant(
        "ov-no-expiry-watchdog",
        "HelperDaemon.run: delete `DNSEntryWatchdog.start`, so a command that holds the loop keeps a key past "
        "`unverifiedSecondsToWithdraw` with no confirmed answer",
        [("Watchdog == TRUE", "Watchdog == FALSE")],
        "BoundHeld", bounds=OVERRIDE_BUSY),
    override_mutant(
        "ov-no-age-gate",
        "DNSEntryPublisher.hold: `guard probeOK, confirmedWithinBound` becomes `guard probeOK`, so the sync "
        "after a held loop republishes the key the watchdog removed, on an answer older than the bound",
        [("AgeGate == TRUE", "AgeGate == FALSE")],
        "BoundHeld", bounds=OVERRIDE_BUSY),
    override_mutant(
        "ov-recheck-over-udp",
        "DNSEntryPublisher.screened and DNSFailoverRelay.recheck: one real-query failure for both halves, "
        "rechecked over UDP, so a forwarder that answers UDP lookups and drops TCP ones ends the TCP failure with a "
        "UDP answer, gets the lookups back on the next answered probe, and keeps the key",
        [("RechecksPerTransport == TRUE", "RechecksPerTransport == FALSE")],
        "EventuallyWithdrawn"),
    override_mutant(
        "ov-watchdog-gives-up-after-refusal",
        "DNSEntryExpiry.expire: clear the deadline before `remove()`, so a removal the store refuses is not "
        "tried again while the command still holds the loop",
        [("RetriesExpiry == TRUE", "RetriesExpiry == FALSE")],
        "BoundHeld", bounds=OVERRIDE_BUSY_REFUSED),
    override_mutant(
        "ov-restart-leaves-no-pass",
        "RuntimeHost.applyConfigChange: delete the `requestDNSEntry` after a DNS section edit, so the relay keeps the "
        "port the forwarder left until the next periodic check (#403, #451)",
        [("PassesAfterRestart == TRUE", "PassesAfterRestart == FALSE")],
        "AsksKeepUp", bounds=OVERRIDE_RESTART),
]


def fetch(url, dest, sha256, what):
    """Download `url` to `dest` through a partial file, and keep it only if its SHA-256 is `sha256`."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    partial = dest.with_name(dest.name + ".partial")
    print(f"fetching {url}", flush=True)
    try:
        with urllib.request.urlopen(url, timeout=120) as response, open(partial, "wb") as out:
            shutil.copyfileobj(response, out)
    except OSError as error:
        partial.unlink(missing_ok=True)
        sys.exit(f"could not fetch {what} from {url}: {error}")
    digest = sha256_of(partial)
    if digest != sha256:
        partial.unlink()
        sys.exit(f"{what} checksum mismatch: got {digest}, pinned {sha256}")
    partial.replace(dest)
    return dest


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def tla_jar():
    jar = TOOLS / f"tla2tools-{TLA_VERSION}.jar"
    if jar.exists() and sha256_of(jar) == TLA_SHA256:
        return jar
    return fetch(TLA_URL, jar, TLA_SHA256, "tla2tools.jar")


def tlx_build(system=None, machine=None, libc=None):
    """The pinned tlx build for this machine as (target, archive SHA-256, binary SHA-256), or
    None with the reason there is none. tlx v0.2.1 ships macOS arm64 and glibc Linux only."""
    system = system or platform.system()
    machine = (machine or platform.machine()).lower()
    machine = {"amd64": "x86_64", "arm64": "aarch64"}.get(machine, machine)
    build = TLX_BUILDS.get((system, machine))
    if build is None:
        return None, f"tlx {TLX_VERSION} has no build for {system} {machine}"
    if system == "Linux":
        libc = libc if libc is not None else platform.libc_ver()[0]
        if libc != "glibc":
            return None, f"tlx {TLX_VERSION} has no build for Linux {machine} without glibc ({libc or 'unknown libc'})"
    return build, None


def tlx_binary():
    """The verified tlx binary, fetched and unpacked on first use. An archive or a binary whose
    digest is not the pinned one is never run."""
    build, why = tlx_build()
    if build is None:
        sys.exit(f"--engine tlx: {why}; run with --engine tlc")
    target, archive_sha, binary_sha = build
    home = TOOLS / f"tlx-{TLX_VERSION}-{target}"
    binary = home / "tlx"
    if binary.is_file() and sha256_of(binary) == binary_sha:
        return binary
    archive = fetch(TLX_URL.format(target=target), TOOLS / f"tlx-{target}-v{TLX_VERSION}.tar.gz", archive_sha,
                    f"the tlx {TLX_VERSION} archive for {target}")
    member = f"tlx-{target}-v{TLX_VERSION}/tlx"
    with tempfile.TemporaryDirectory(dir=TOOLS) as scratch, tarfile.open(archive) as tar:
        try:
            info = tar.getmember(member)
        except KeyError:
            sys.exit(f"{archive}: no {member} in the archive")
        if not info.isfile():
            sys.exit(f"{archive}: {member} is not a regular file")
        unpacked = Path(scratch) / "tlx"
        with tar.extractfile(info) as src, open(unpacked, "wb") as dst:
            shutil.copyfileobj(src, dst)
        if (digest := sha256_of(unpacked)) != binary_sha:
            sys.exit(f"{archive}: the tlx binary's checksum is {digest}, pinned {binary_sha}")
        unpacked.chmod(0o755)
        home.mkdir(parents=True, exist_ok=True)
        unpacked.replace(binary)
    archive.unlink()
    return binary


def physical_memory_gib():
    if sys.platform == "darwin":
        return int(subprocess.check_output(["/usr/sbin/sysctl", "-n", "hw.memsize"])) / 2**30
    return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30


def combined_disk_ready():
    """Before installing the tools, reserve one extra GiB for downloads and extraction.
    The normal preflight still checks the actual space and memory just before launch."""
    checks, _ = selects(DETECTION, "combined", full=True)
    needed = max(c.budget.disk_gib for c in checks) + 1
    return shutil.disk_usage(OUT if OUT.exists() else HERE).free >= needed * 2**30


def preflight(name, budget):
    """Exit when this machine cannot give a tlx run the memory and disk its budget asks for."""
    try:
        memory = physical_memory_gib()
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"{name}: unable to measure physical memory on {sys.platform}: {exc}. "
                 "Restore the system memory query or rerun on a supported runner so tlx's "
                 "resource budget can be checked before launch (decision 0057).")
    OUT.mkdir(parents=True, exist_ok=True)
    disk = shutil.disk_usage(OUT).free / 2**30
    if memory < budget.memory_gib or disk < budget.disk_gib:
        sys.exit(f"{name} needs {budget.memory_gib} GiB of memory and {budget.disk_gib} GiB of free disk "
                 f"(tlx -maxmem {budget.maxmem} -maxdisk {budget.maxdisk}); this machine has {memory:.1f} GiB "
                 f"and {disk:.1f} GiB free under {OUT}")


class Run:
    """One model-checker run: what it printed, how it ended and where its files are."""

    def __init__(self, engine, output, code, elapsed, work, timed_out=False):
        self.engine, self.output, self.code, self.elapsed, self.work = engine, output, code, elapsed, work
        self.timed_out = timed_out
        self.got = None if timed_out else outcome(output, code)

    @property
    def log(self):
        return self.work / f"{self.engine}.out"

    def counts(self):
        """(generated, distinct, depth) of a completed search, from its final statistics."""
        return final_counts(self.output)

    def why_unfinished(self, timeout):
        if self.timed_out:
            return f"timed out after {timeout} s"
        return unfinished(self.output, self.code)


@dataclass(frozen=True)
class Search:
    """One effective model and configuration, shared by local execution and the CI comparison."""
    name: str
    module: str
    files: dict
    expect: str = "pass"
    budget: Budget = BUDGET
    engines: tuple = BOTH_ENGINES
    why_tlx_only: str = ""
    final_liveness: bool = False
    swift: str = ""

    def accepts(self, run):
        if self.expect == "pass":
            return run.code == EXIT_SUCCESS and run.got == "pass"
        temporal = self.expect in TEMPORAL or self.expect.startswith("action:")
        if run.code != (EXIT_LIVENESS if temporal else EXIT_SAFETY):
            return False
        # Only TLC omits the name of a violated temporal property.
        return (run.engine == "tlc" or run.got != "temporal") and caught(run.got, self.expect)

    def prepare(self):
        work = OUT / self.name
        shutil.rmtree(work, ignore_errors=True)
        work.mkdir(parents=True)
        for filename, text in self.files.items():
            (work / filename).write_text(text)
        return work


def searches(checks, mutants):
    """Expand the selected tier and apply each historical bug in isolation."""
    for check, bounds in checks:
        module = check.spec.module
        cfg = Check(check.name, bounds, check.invariants, check.properties, spec=check.spec).config()
        yield Search(check.name, module, {f"{module}.tla": check.spec.text(), f"{module}.cfg": cfg},
                     budget=check.budget, engines=check.engines, why_tlx_only=check.why_tlx_only,
                     final_liveness=bool(check.properties))

    for mutant, bounds in mutants:
        module = mutant.spec.module
        live = mutant.expect in TEMPORAL
        cfg = Check(mutant.name, bounds, invariants=[] if live else [mutant.expect],
                    properties=[mutant.expect] if live else [], spec=mutant.spec).config()
        budget = CHECK_NAMED[mutant.check].budget if mutant.check else BUDGET
        yield Search(f"mutant-{mutant.name}", module, {f"{module}.tla": mutant.text(), f"{module}.cfg": cfg},
                     mutant.expect, budget, swift=mutant.swift)


def run_engine(engine, tool, work, module, budget, timeout, *, final_liveness=False):
    """Run one engine on the files `prepare` wrote. The output goes to <engine>.out as it comes, so
    a long run can be followed and a killed one still leaves what it printed."""
    states = work / f"states-{engine}"
    if engine == "tlx":
        cmd = [str(tool), "check", "-tlc", "-workers", os.environ.get("TLX_WORKERS", "auto"),
               "-maxmem", budget.maxmem, "-maxdisk", budget.maxdisk, "-metadir", str(states),
               "-dumpTrace", "json", "trace.json", "-config", f"{module}.cfg", f"{module}.tla"]
        # The native-code cache sits beside the binary; tlx keeps it under 1 GiB (TLX_CACHE_MB).
        env = dict(os.environ, TLX_CACHE=str(TOOLS / "tlx-cache"))
    else:
        # Java takes a quarter of the machine by default. That ran out in override-helper-faults' liveness
        # check on a 16 GiB runner (release run 50205674920). tlx has already exited, so TLC may have more.
        # Rechecking a growing graph costs minutes on the full tier. For a passing liveness
        # search, check the complete graph once. Mutants keep early counterexamples.
        liveness = ["-lncheck", "final"] if final_liveness else []
        cmd = ["java", "-XX:+UseParallelGC", "-XX:MaxRAMPercentage=60", "-Xss16m", "-cp", str(tool), "tlc2.TLC",
               *liveness, "-workers", os.environ.get("TLC_WORKERS", "auto"), "-cleanup",
               "-metadir", str(states), "-config", f"{module}.cfg", f"{module}.tla"]
        env = None
    log = work / f"{engine}.out"
    started = time.monotonic()
    timed_out = False
    with open(log, "w") as out:
        process = subprocess.Popen(cmd, cwd=work, stdout=out, stderr=subprocess.STDOUT, env=env,
                                   start_new_session=True)
        try:
            code = process.wait(timeout=timeout or None)
        except (KeyboardInterrupt, subprocess.TimeoutExpired) as exc:
            # The checker and its workers are in their own session and do not receive terminal Ctrl-C.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass  # The group already exited between wait() and killpg().
            code = process.wait()
            if isinstance(exc, KeyboardInterrupt):
                shutil.rmtree(states, ignore_errors=True)
                raise
            timed_out = True
    elapsed = time.monotonic() - started
    shutil.rmtree(states, ignore_errors=True)
    return Run(engine, log.read_text(errors="replace"), code, elapsed, work, timed_out)


def final_counts(output):
    """(generated, distinct, depth) from the statistics a completed search prints last; None
    when they are missing. Progress lines have the same shape, so the last match is the one."""
    states = re.findall(r"^(\d[\d,]*) states generated, (\d[\d,]*) distinct states found, (\d[\d,]*) states left on queue",
                        output, re.MULTILINE)
    depth = re.findall(r"The depth of the complete state graph search is (\d+)", output)
    if not states or not depth:
        return None
    generated, distinct, left = (int(n.replace(",", "")) for n in states[-1])
    return generated, distinct, int(depth[-1]), left


def summary(output):
    counts = final_counts(output)
    if counts is None:
        return "no final statistics"
    generated, distinct, depth, _ = counts
    return f"{generated:,} generated, {distinct:,} distinct, depth {depth}"


# The exit statuses TLC (tlc2.output.EC.ExitStatus in tla2tools 1.7.4) and tlx share.
EXIT_SUCCESS, EXIT_DEADLOCK, EXIT_SAFETY, EXIT_LIVENESS = 0, 11, 12, 13


def outcome(output, returncode):
    """What the checker found: "pass", the invariant it reports violated, the temporal properties
    tlx names (comma-separated when one behaviour violates several), "temporal" for TLC's unnamed
    temporal violation, or "deadlock". None when its exit status and its output do not agree
    on one of those, which counts as not finishing: a crash, a parse error, a resource limit,
    or an evaluation error mid-run. A pass needs the final
    statistics with nothing left on the queue."""
    if m := re.search(r"^Error: Invariant (\w+) is violated", output, re.MULTILINE):
        return m.group(1) if returncode == EXIT_SAFETY else None
    # An action lemma failing in a progress control is never a temporal counterexample.
    if m := re.search(r"^Error: Action property (\w+) is violated\.", output, re.MULTILINE):
        return "action:" + m.group(1) if returncode == EXIT_LIVENESS else None
    if m := re.search(r"^Error: Temporal property (\w+) was violated", output, re.MULTILINE):
        return m.group(1) if returncode == EXIT_LIVENESS else None
    if m := re.search(r"^Error: Temporal properties (\w+(?:, \w+)* and \w+) were violated", output, re.MULTILINE):
        return ", ".join(re.findall(r"\w+", m.group(1).replace(" and ", ", "))) if returncode == EXIT_LIVENESS else None
    if re.search(r"^Error: Temporal properties were violated", output, re.MULTILINE):
        return "temporal" if returncode == EXIT_LIVENESS else None
    if re.search(r"^Error: Deadlock reached", output, re.MULTILINE):
        return "deadlock" if returncode == EXIT_DEADLOCK else None
    counts = final_counts(output)
    if ("Model checking completed. No error has been found." in output and returncode == EXIT_SUCCESS
            and counts is not None and counts[3] == 0):
        return "pass"
    return None


def caught(got, expect):
    """Whether a run's outcome is the violation of `expect`. TLC does not name the temporal
    property it found violated; a mutant's configuration holds only the one it expects."""
    if got == "temporal":
        return expect in TEMPORAL
    return got is not None and expect in got.split(", ")


# What a run that did not finish ended with, by exit status (tlx's docs/usage.md section 10.3,
# the same as TLC's).
UNFINISHED = {2: "a command-line error", 10: "a false ASSUME", 14: "a failed Assert", 75: "an evaluation error",
              76: "an invariant that failed to evaluate", 77: "a tautological temporal property",
              150: "a parse or semantic error", 151: "a configuration error",
              255: "a resource or system limit (memory, spill disk, fingerprint set)",
              101: "an internal error of the checker"}


def unfinished(output, code):
    """Why a run gave no verdict, in a line: the kind of failure and the checker's own error."""
    if code < 0:
        kind = f"killed by signal {-code}"
    elif "OutOfMemoryError" in output or "Java ran out of memory" in output:
        kind = "the Java heap ran out"
    elif code in UNFINISHED:
        kind = UNFINISHED[code]
    elif code in (EXIT_SUCCESS, EXIT_DEADLOCK, EXIT_SAFETY, EXIT_LIVENESS):
        kind = f"exit {code} without the matching verdict in its output"
    else:
        kind = f"exit {code}"
    errors = [line.strip() for line in output.splitlines() if line.startswith("Error:")
              and "behavior up to this point" not in line and "counter-example" not in line]
    return kind + (f": {errors[0]}" if errors else "")


def parity(tlx_run, tlc_run):
    """None when the two runs agree, else what differs. Completed searches must agree on generated
    and distinct states and depth (tlx's -tlc contract); a violation only on its name, because
    with several workers TLC stops wherever its first worker finds one."""
    named_temporal = tlx_run.got is not None and set(tlx_run.got.split(", ")) <= TEMPORAL
    if tlx_run.got != tlc_run.got and not (tlc_run.got == "temporal" and named_temporal):
        return f"verdicts differ: tlx {tlx_run.got}, TLC {tlc_run.got}"
    if tlx_run.got == "pass" and tlx_run.counts()[:3] != tlc_run.counts()[:3]:
        return f"counts differ: tlx {summary(tlx_run.output)}, TLC {summary(tlc_run.output)}"
    return None


def changed(ref, specs=SPECS.values()):
    """The covered and model files of `specs` that differ between `ref` and the working tree."""
    root = HERE.parent.parent
    paths = []
    for spec in specs:
        for path in spec.covered:
            if not (root / path).is_file():
                sys.exit(f"{path} is in {spec.name}'s coverage list but does not exist; "
                         "update the coverage record and the list")
        paths += [p for p in spec.covered + spec.model if p not in paths]
    result = subprocess.run(["git", "diff", "--name-only", ref, "--", *paths],
                            cwd=root, capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"git diff {ref} failed: {result.stderr.strip()}")
    return result.stdout.split()


def select(only=None, spec=None, shard=None, full_specs=frozenset(), mutants=False):
    """The (check, bounds) and (mutant, bounds) pairs a run makes. A selection that names
    something unknown, or that runs nothing, exits: a typo in CI must not pass as green."""
    if spec is not None and spec not in SPECS:
        sys.exit(f"--spec: unknown spec {spec!r}; known: {', '.join(sorted(SPECS))}")
    if shard is not None:
        if spec is None:
            sys.exit("--shard needs --spec: shard names belong to one spec")
        if shard not in SPECS[spec].shards:
            sys.exit(f"--shard: {spec} has no shard {shard!r}; it has {', '.join(SPECS[spec].shards)}")
    if unknown := set(full_specs) - set(SPECS):
        sys.exit(f"--full: unknown spec {', '.join(sorted(unknown))}")
    if only in RENAMED:
        print(f"{only} is now part of {RENAMED[only]}, which runs instead")
        only = RENAMED[only]
    if only is not None and only not in CHECK_NAMED and only not in {m.name for m in MUTANTS}:
        sys.exit(f"--only: no check or mutant is named {only!r}")

    def wanted(item):
        return ((only is None or only == item.name) and (spec is None or spec == item.spec.name)
                and (shard is None or shard == item.shard_for(item.spec.name in full_specs)))

    checks = [(c, b) for c in CHECKS if wanted(c)
              and (b := c.bounds_for(c.spec.name in full_specs, only)) is not None]
    chosen = [(m, b) for m in MUTANTS if (mutants or only == m.name) and wanted(m)
              and (b := m.bounds_for(m.spec.name in full_specs, only)) is not None]
    if not checks and not chosen:
        named = ", ".join(f"{k}={v}" for k, v in
                          dict(only=only, spec=spec, shard=shard, full=",".join(sorted(full_specs)) or None).items()
                          if v)
        sys.exit(f"the selection ({named or 'everything'}) runs no check and no mutant")
    return checks, chosen


def selects(spec, shard, full):
    """The checks and mutants one shard runs in one tier, or nothing (without exiting)."""
    checks = [c for c in CHECKS if c.spec is spec and c.shard_for(full) == shard
              and c.bounds_for(full, None) is not None]
    mutants = [m for m in MUTANTS if m.spec is spec and m.shard_for(full) == shard
               and m.bounds_for(full, None) is not None]
    return checks, mutants


def validate():
    """Every check and mutant belongs to a shard its spec declares, every shard runs something
    in each tier it is in, so no shard job passes by running nothing, and a full-only shard runs
    nothing in the default tier, so no work hides in a shard the default matrix leaves out."""
    for item in CHECKS + MUTANTS:
        for full in (False, True):
            shard = item.shard_for(full)
            if shard not in item.spec.shards:
                sys.exit(f"{item.name}: shard {shard!r} is not one of {item.spec.name}'s {item.spec.shards}. "
                         "Declare it on the spec so the CI matrix includes this work (decision 0071).")
    for check in CHECKS:
        if not set(check.engines) <= set(BOTH_ENGINES) or "tlx" not in check.engines:
            sys.exit(f"{check.name}: engines {check.engines} must include tlx and name only tlx and tlc")
        if (check.engines == TLX_ONLY) != bool(check.why_tlx_only):
            sys.exit(f"{check.name}: a tlx-only check says why TLC skips it, and only such a check does")
    for spec in SPECS.values():
        for shard in spec.shards:
            for full in (False, True):
                checks, mutants = selects(spec, shard, full)
                if not full and shard in spec.full_shards:
                    if checks or mutants:
                        sys.exit(f"{spec.name} shard {shard} is full-only but runs "
                                 f"{', '.join(i.name for i in checks + mutants)} in the default tier")
                elif not checks:
                    sys.exit(f"{spec.name} shard {shard} runs no check{' with --full' if full else ''}")


def models_for(files):
    """The specs whose state machine, bounds or mutants these files can change."""
    return [spec.name for spec in SPECS.values()
            if any(path in files and path.endswith((".tla", ".py")) for path in spec.model)]


def full_for(ref, report=False):
    """The specs whose covered or model files changed, with the paths for the nightly log."""
    specs = []
    for spec in SPECS.values():
        files = changed(ref, [spec])
        if files:
            specs.append(spec.name)
            if report:
                print(f"{spec.name} full tier for {', '.join(files)}", file=sys.stderr)
    return specs


def checker_pins_changed(ref):
    """Compare the pinned versions and artifacts without executing the base revision's Python.

    Both models share check.py. Editing a bound or a mutant there needs tlx, while changing
    even one platform's pinned binary also needs the independent comparison (decision 0070).
    """
    pins = {"TLA_VERSION": TLA_VERSION, "TLA_SHA256": TLA_SHA256,
            "TLX_VERSION": TLX_VERSION, "TLX_BUILDS": TLX_BUILDS}
    path = f"{ref}:{HARNESS}"
    result = subprocess.run(["git", "show", path], cwd=HERE.parent.parent, capture_output=True, text=True)
    if result.returncode:
        print(f"Cannot read {path} ({result.stderr.strip()}). Comparing both engines.", file=sys.stderr)
        return True
    try:
        before = {node.targets[0].id: ast.literal_eval(node.value)
                  for node in ast.parse(result.stdout).body
                  if isinstance(node, ast.Assign) and len(node.targets) == 1
                  and isinstance(node.targets[0], ast.Name) and node.targets[0].id in pins}
    except (SyntaxError, ValueError, TypeError) as error:
        print(f"Cannot read checker pins in {path} ({error}). Comparing both engines.", file=sys.stderr)
        return True
    return before != pins


def ci_plan(event, base):
    """Plan swift.yml's tlx jobs and the independent TLC comparison separately (0067, 0070)."""
    full = event in ("schedule", "workflow_dispatch")
    if not full and event not in ("pull_request", "push"):
        sys.exit(f"Unknown VPN model event {event!r}. Update ci_plan and its selection tests before adding "
                 "a trigger to swift.yml so CI cannot skip a required comparison (decision 0070).")
    specs = list(SPECS)
    compare = True
    if event == "workflow_dispatch":
        reason = "manual full run"
    elif not base or subprocess.run(["git", "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}"],
                                    cwd=HERE.parent.parent, stdout=subprocess.DEVNULL).returncode:
        # Without a base we cannot rule out a checker change.
        reason = f"no readable base ({base or 'missing'}), checking both models"
    elif full:
        specs = full_for(base, report=True)
        reason = f"covered or model files changed since nightly {base}"
    else:
        files = changed(base)
        specs = models_for(files)
        compare = HARNESS in files and checker_pins_changed(base)
        reason = f"checker pins changed or unknown since {base}" if compare else f"model changes since {base}"

    names = ",".join(specs)
    print(f"VPN models ({reason}): {names or 'none'}. TLC reference: {names if compare and names else 'none'}.",
          file=sys.stderr)
    return {"full": full, "detection": "detection" in specs, "override": "override" in specs,
            "detection-matrix": matrix("detection", full=full),
            "reference-matrix": reference_matrix(specs, full) if compare and names else None}


def reference_matrix(specs, full):
    """Direct TLC shards, plus a separate proof trial for each full model."""
    jobs = matrix(",".join(specs), full=full, reference=True)
    if full:
        # Offer the long searches first when runner slots are scarce. Correctness
        # and the comparison do not depend on GitHub honoring this order.
        long_searches = {"helper-liveness", "helper-safety", "liveness", "helper-faults", "relay-safety"}
        jobs["include"].sort(key=lambda row: row["shard"] not in long_searches)
        jobs["include"].extend({"spec": name, "shard": "progress"} for name in specs)
    return jobs


def matrix(specs, full=False, reference=False):
    """The CI matrix: one entry per shard of each named spec that runs something in this tier.
    With `reference`, only the shards with something TLC can finish, for the TLC reference jobs."""
    names = list(SPECS) if specs == "all" else [s for s in specs.split(",") if s]
    if not names or set(names) - set(SPECS):
        sys.exit(f"--matrix: unknown or no spec in {specs!r}; known: {', '.join(sorted(SPECS))}")
    include = []
    for name in names:
        spec = SPECS[name]
        for shard in spec.shards:
            if not full and shard in spec.full_shards:
                continue
            checks, mutants = selects(spec, shard, full)
            if reference and not mutants and all("tlc" not in c.engines for c in checks):
                continue
            include.append({"spec": name, "shard": shard})
    return {"include": include}


def engines_for(choice):
    """The engines a run uses, in the order it runs them; `auto` says which it chose and why."""
    if choice != "auto":
        return ["tlx", "tlc"] if choice == "both" else [choice]
    build, why = tlx_build()
    if build is None:
        print(f"engine: TLC {TLA_VERSION}, because {why} (pass --engine tlc to say so)")
        return ["tlc"]
    print(f"engine: tlx {TLX_VERSION} ({build[0]}) in TLC-compatible mode")
    return ["tlx"]


def verify(search, engines, tools, timeout, failures):
    """Run a search and require its expected verdict on each engine, with parity when paired."""
    name, budget, expect = search.name, search.budget, search.expect
    label = name.replace("mutant-", "mutant ", 1) if search.swift else name
    work = search.prepare()
    runs = []
    for engine in engines:
        if engine == "tlx" and (budget.memory_gib or budget.disk_gib):
            preflight(label, budget)
        run = run_engine(engine, tools[engine], work, search.module, budget, timeout,
                         final_liveness=search.final_liveness)
        runs.append(run)
        took = f"{summary(run.output)}, {run.elapsed:.0f} s, {engine}"
        if run.got is None:
            print(f"FAIL {label}: {engine} did not finish: {run.why_unfinished(timeout)} ({took})")
        elif expect == "pass":
            print(f"{'ok  ' if run.got == 'pass' else 'FAIL'} {label}: "
                  f"{'pass' if run.got == 'pass' else f'FAIL, {run.got} violated'} ({took})")
        else:
            ok = search.accepts(run)
            print(f"{'ok  ' if ok else 'FAIL'} {label}: {expect} "
                  f"{'caught' if ok else f'NOT caught ({run.got}, exit {run.code})'} ({took})")
    good = all(search.accepts(r) for r in runs)
    if good and len(runs) == 2 and (differs := parity(*runs)):
        print(f"FAIL {label}: tlx and TLC disagree: {differs}")
        good = False
    if not good:
        failures.append(name)
        for run in runs:
            print(f"     see {run.log}")
        if (work / "trace.json").exists():
            print(f"     tlx's counterexample as JSON: {work / 'trace.json'}")

    return runs


def run_searches(selected, engines, timeout):
    """Install only the engines the selection needs. Never return incomplete or failed results."""
    selected = list(selected)
    needed = [e for e in engines if any(e in search.engines for search in selected)]
    if not needed:
        sys.exit(f"the selection runs nothing on {' and '.join(engines)}: "
                 + "; ".join(f"{s.name}: {s.why_tlx_only}" for s in selected))
    tools = {e: tlx_binary() if e == "tlx" else tla_jar() for e in needed}
    failures, results = [], []
    for search in selected:
        usable = [e for e in engines if e in search.engines]
        for engine in engines:
            if engine not in usable:
                print(f"skip {search.name} on {engine}: {search.why_tlx_only}")
        if usable:
            for run in verify(search, usable, tools, timeout, failures):
                results.append((search, run))
        if search.swift:
            print(f"     {search.swift}")
    if failures:
        sys.exit(f"failed: {', '.join(failures)}")
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--mutants", action="store_true", help="also run every historical-bug mutant")
    parser.add_argument("--only", help="run only the named check or mutant")
    parser.add_argument("--spec", choices=sorted(SPECS), help="run only this spec's checks and mutants")
    parser.add_argument("--shard", help="with --spec, run only that spec's checks and mutants in this CI shard")
    parser.add_argument("--full", nargs="?", const="all", metavar="SPECS",
                        help="run the checks at their larger bounds, the `--full` checks, and with --mutants their "
                             "mutants; `--full=override` (comma-separated spec names) does so for those specs only")
    parser.add_argument("--engine", choices=ENGINES, default="auto",
                        help="tlx, TLC, or both compared; auto: tlx where a pinned build exists, else TLC")
    parser.add_argument("--timeout", type=int, default=0, metavar="SECONDS",
                        help="stop and fail any one model-checker run that takes longer (default: no limit)")
    parser.add_argument("--changed", metavar="REF",
                        help="print the covered and model files changed since REF, and run nothing")
    parser.add_argument("--full-for", metavar="REF",
                        help="print the specs (comma-separated) whose covered or model files changed since REF")
    parser.add_argument("--models-changed", metavar="REF",
                        help="print the specs (comma-separated) whose spec or checks changed since REF")
    parser.add_argument("--ci-plan", nargs=2, metavar=("EVENT", "BASE"),
                        help="print swift.yml's model job outputs for EVENT and BASE (empty for a manual run)")
    parser.add_argument("--matrix", nargs="?", const="all", metavar="SPECS",
                        help="print the CI shard matrix of these specs (comma-separated, default all) as JSON; "
                             "with --full the full tier's shards, with --engine tlc or both only shards TLC runs")
    args = parser.parse_args()
    sys.stdout.reconfigure(line_buffering=True)
    validate()
    if args.changed:
        print("\n".join(changed(args.changed)))
        return
    if args.full_for:
        print(",".join(full_for(args.full_for)))
        return
    if args.models_changed:
        print(",".join(models_for(changed(args.models_changed))))
        return
    if args.ci_plan:
        for key, value in ci_plan(*args.ci_plan).items():
            # An explicit skip survives GitHub's omission of empty outputs. A missing plan must fail.
            encoded = "none" if value is None else json.dumps(value, separators=(",", ":"))
            print(f"{key}={encoded}")
        return
    if args.matrix:
        reference = args.engine in ("tlc", "both")
        print(json.dumps(matrix(args.matrix, full=args.full is not None, reference=reference),
                         separators=(",", ":")))
        return
    full_specs = set(SPECS) if args.full == "all" else set((args.full or "").split(",")) - {""}
    checks, mutants = select(args.only, args.spec, args.shard, full_specs, args.mutants)

    run_searches(searches(checks, mutants), engines_for(args.engine), args.timeout)


if __name__ == "__main__":
    main()
