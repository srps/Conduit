#!/usr/bin/env python3
"""Model-check the upstream selection design proposed for #310 (docs/design-upstream-selection.md).

    python3 formal/upstream-selection/check.py                    # today's bug, then the design
    python3 formal/upstream-selection/check.py --mutants          # also show each property catching its bug
    python3 formal/upstream-selection/check.py --engine both      # tlx and TLC, compared
    python3 formal/upstream-selection/check.py --only identity
    python3 formal/upstream-selection/check.py --jobs 3 --workers 2   # searches at once, workers in each

UpstreamSelectionToday.tla is the chooser at e86b6b87. Its three checks must FAIL: they reproduce the
bug. UpstreamSelection.tla is the design, which no code implements yet, so nothing here runs in CI.

The engines, their pins and how their output is read are formal/vpn-detection/check.py's. Output
lands in formal/upstream-selection/.out/<check>/.
"""
import argparse
import importlib.util
import os
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("vpn_check", HERE.parent / "vpn-detection" / "check.py")
shared = importlib.util.module_from_spec(_spec)
sys.modules["vpn_check"] = shared
_spec.loader.exec_module(shared)
shared.OUT = HERE / ".out"

SAFETY = ["TypeOK", "ClaimHasOwner", "AskedOnce", "FailoverNamesDial", "NotReplayed", "NothingAfterEnd",
          "ReachesLive", "StopsForAReason", "SlowOriginStays"]
ACTIONS = ["ChargedOnFailure", "ClearedByAnswer", "HolderDecides", "NoVerdictNeutral", "BackoffRespected",
           "PACOrderKept"]
PROGRESS = ["RequestEnds", "ClaimEnds", "BackoffEnds"]
shared.TEMPORAL.update(PROGRESS)

ALL_MODES = '{"alive", "refusing", "local", "resets", "error", "hung"}'
BASE = dict(N=2, R=2, Origins="{1, 2}", Kinds='{"connect"}', Routes='{"scored"}', Modes=ALL_MODES, Threshold=2,
            TimeoutRule='"counted"', MaxModeChanges=0, MaxEdits=0, MaxResets=0, WithAuth="FALSE", WithLate="FALSE")
CHECKS = {  # name -> (bounds, properties)
    # Every outcome and request kind on two upstreams, with one endpoint changing under way. A scored
    # route may take any eligible upstream, so it covers what a PAC route does to the breakers too.
    "outcomes-scored": (dict(BASE, Kinds='{"connect", "post"}', MaxModeChanges=1), []),
    "outcomes-pac": (dict(BASE, Kinds='{"connect", "post"}', Routes='{"fixed"}', MaxModeChanges=1), []),
    # Three upstreams, so a retry has a choice: dead, unreachable and refusing ones in every arrangement.
    "three-upstreams": (dict(BASE, N=3, Origins="{1}", Routes='{"scored", "fixed"}',
                             Modes='{"alive", "refusing", "local", "error"}'), []),
    # One upstream's breaker under three requests, edits there and back, and a reset.
    "identity": (dict(BASE, N=1, R=3, Modes='{"alive", "refusing", "hung"}', MaxModeChanges=1, MaxEdits=2,
                      MaxResets=1), []),
    # The same trouble while two upstreams share the requests.
    "identity-two-upstreams": (dict(BASE, Modes='{"alive", "refusing"}', Origins="{1}", MaxModeChanges=1, MaxEdits=2,
                                    MaxResets=1), []),
    # Everything ends, with credentials whose first step can hang.
    "progress": (dict(BASE, Modes='{"alive", "refusing", "local", "hung"}', MaxModeChanges=1, WithAuth="TRUE", WithLate="TRUE"),
                 PROGRESS),
    # The two timeout rules the owner could choose instead keep every other property.
    "timeouts-always": (dict(BASE, Modes='{"alive", "refusing", "hung"}', Kinds='{"connect", "post"}', MaxModeChanges=1,
                             TimeoutRule='"always"'), []),
    "timeouts-never": (dict(BASE, Modes='{"alive", "refusing", "hung"}', Kinds='{"connect", "post"}', MaxModeChanges=1,
                            TimeoutRule='"never"'), []),
}

TODAY = dict(N=2, Cold=9, Scores="{1, 2}", MaxCounter=6)
TODAY_CHECKS = {  # name -> (bounds, the property today's chooser breaks)
    "today-asks-twice": (TODAY, "AskedOnce"),
    "today-names-another": (TODAY, "SwitchNamesDial"),
    "today-misses-the-live-one": (TODAY, "LiveOneReached"),
    "today-asks-twice-of-three": (dict(TODAY, N=3, Scores="{}"), "AskedOnce"),
}

RETIRED = "![r].remaining = left"
LATE = "    /\\ UNCHANGED <<breaker, req>>\n"
MUTANTS = [  # (name, what the code would do, edits, property, check whose bounds catch it)
    ("selected-again", "a retry chooses among all upstreams, the failed one included: today's bug",
     [(RETIRED, "![r].remaining = @")], "AskedOnce", "outcomes-scored"),
    ("event-predicts", "the failover event names the next upstream in order when the attempt fails, not the one selected",
     [("EventNames(r, u) == u", "EventNames(r, u) == Min(req[r].remaining)")], "FailoverNamesDial", "three-upstreams"),
    ("post-repeated", "a request that may not be repeated is retried after it was sent",
     [('[] outcome \\in {"reset", "error"} -> req[r].kind = "connect"',
       '[] outcome \\in {"reset", "error"} -> TRUE')], "NotReplayed", "outcomes-scored"),
    ("late-auth-sends", "an authentication result that lands after its deadline still sends the request (#280)",
     [(LATE, "    /\\ breaker' = breaker\n    /\\ req' = [req EXCEPT ![r].st = IF @ = \"done\" THEN \"asked\" ELSE @, "
             "![r].lease = late[r]]\n")], "NothingAfterEnd", "progress"),
    ("backoff-fails-fast", "a request gives up while an upstream it has not asked is in backoff",
     [("ELSE IF backoff # {} THEN backoff", "ELSE IF backoff # {} THEN {}")], "ReachesLive", "outcomes-scored"),
    ("local-failure-ends", "a dial this Mac refuses ends the request instead of moving on",
     [('CASE outcome \\in {"refused", "local"} -> TRUE', 'CASE outcome \\in {"refused"} -> TRUE')],
     "StopsForAReason", "outcomes-scored"),
    ("slow-origin-fails-over", "one origin's silence sends the request round every upstream",
     [('[] outcome = "quiet" -> req[r].kind = "connect" /\\ TimeoutRule = "always"',
       '[] outcome = "quiet" -> req[r].kind = "connect"')], "SlowOriginStays", "outcomes-scored"),
    ("claim-kept", "an attempt without a verdict keeps its probe claim",
     [("Released(b, r, l) == IF Holds(b, r, l) THEN", "Released(b, r, l) == IF FALSE THEN")],
     "ClaimHasOwner", "outcomes-scored"),
    ("settled-twice", "a dial error that lands after the client left charges the upstream again",
     [(LATE, "    /\\ breaker' = [breaker EXCEPT ![late[r].u] = After(late[r].u, r, late[r], \"refused\", req[r].origin)]\n"
             "    /\\ req' = req\n")], "action:ChargedOnFailure", "progress"),
    ("local-failure-charged", "a dial this Mac refuses counts against the upstream: today's bug",
     [('Counted == {"refused",', 'Counted2 == {"local", "refused",'),
      ('NoVerdict == {"local",', 'Counted == {"refused", "reset", "error", "silence"}\nNoVerdict == {"local",'),
      ("ELSE IF outcome \\in Counted\n", "ELSE IF outcome \\in Counted2\n")], "action:ChargedOnFailure", "outcomes-scored"),
    ("old-endpoint-charges", "a failure on the endpoint before an edit counts against the new one: today's bug",
     [("Aged(req, u, None, TRUE)[r] EXCEPT !.up", "Aged(req, u, None, TRUE)[r] EXCEPT !.lease.fresh = "
       "(req[r].lease.u # None /\\ req[r].lease.fresh), !.up")], "action:ChargedOnFailure", "identity"),
    ("endpoint-compared-only", "leases carry the endpoint and no generation, so an edit there and back hides itself",
     [("Aged(req, u, None, TRUE)[r] EXCEPT !.up", "Aged(req, u, None, TRUE)[r] EXCEPT !.lease.fresh = "
       "(req[r].lease.u # None /\\ req[r].lease.fresh), !.up"),
      ("THEN IF l.fresh THEN Charged(heard, r, l) ELSE b",
       "THEN IF l.fresh /\\ l.ep = endpoint[u] THEN Charged(heard, r, l) ELSE b")], "action:ChargedOnFailure", "identity"),
    ("reset-forgets-attempts", "a failure from before a VPN reset counts after it",
     [("!.lease.fresh = FALSE, !.lease.stale = TRUE]]\n    /\\ UNCHANGED <<path, endpoint, late, changes, edits>>",
       "!.lease.stale = TRUE]]\n    /\\ UNCHANGED <<path, endpoint, late, changes, edits>>")],
     "action:ChargedOnFailure", "identity"),
    ("old-endpoint-credits", "an answer from the endpoint before an edit closes the new one's breaker: today's bug",
     [("THEN IF l.ep = endpoint[u] THEN Closed ELSE b", "THEN Closed")], "action:ClearedByAnswer", "identity"),
    ("passenger-reopens", "any failure reopens a half-open breaker, not only the probe's: today's rule",
     [('[] b.st = "probing" /\\ Holds(b, r, l) ->', '[] b.st = "probing" ->')], "action:HolderDecides", "outcomes-scored"),
    ("no-verdict-backs-off", "a probe without a verdict starts a new, longer backoff",
     [("IF Holds(b, r, l) THEN OpenBreaker(b.due, b.wide, b.silent)",
       "IF Holds(b, r, l) THEN OpenBreaker(FALSE, b.wide, b.silent)")], "action:NoVerdictNeutral", "outcomes-scored"),
    ("backoff-ignored", "a retry walks a list made at the start and never asks the breaker",
     [("able == {u \\in left : Eligible(u)}", "able == IF req[r].dialed = <<>> THEN {u \\in left : Eligible(u)} ELSE left")],
     "action:BackoffRespected", "outcomes-scored"),
    ("backoff-after-answer", "an upstream in backoff is asked although another answered the request",
     [("ELSE IF req[r].answered THEN {}", "ELSE IF FALSE THEN {}")], "action:BackoffRespected", "outcomes-scored"),
    ("pac-reordered", "a PAC route is scored like an automatic one",
     [('IF req[r].route = "fixed" THEN {Min(able)} ELSE able', "able")], "action:PACOrderKept", "outcomes-pac"),
    ("auth-without-deadline", "the first authentication step has no deadline: today's bug",
     [("WF_vars(DialEnds(r)) /\\ WF_vars(AuthExpires(r))", "WF_vars(DialEnds(r))")], "RequestEnds", "progress"),
    ("claim-held-by-stream", "the probe is settled when the stream ends, not at the response head (before 30221d87)",
     [('CASE Doing(r) = "alive" -> Settle(r, "ok", "streaming", "served")',
       'CASE Doing(r) = "alive" -> /\\ UNCHANGED breaker\n'
       '                                 /\\ req\' = [req EXCEPT ![r].st = "streaming", ![r].last = "ok", ![r].result = "served"]')],
     "ClaimEnds", "progress"),
    ("wall-clock", "the backoff's end is a wall-clock time, and the clock is set back: today's bug",
     [("    /\\ breaker[u].st = \"open\" /\\ ~breaker[u].due\n", "    /\\ FALSE\n")], "BackoffEnds", "progress"),
]


def config(bounds, invariants=(), properties=()):
    temporal = any(p in PROGRESS for p in properties)
    lines = ["SPECIFICATION Spec" if temporal else "INIT Init\nNEXT Next", "CONSTANTS"]
    lines += [f"  {k} = {v}" for k, v in bounds.items()]
    lines += ["INVARIANTS " + " ".join(invariants)] if invariants else []
    lines += ["PROPERTIES " + " ".join(properties)] if properties else []
    return "\n".join(["CHECK_DEADLOCK FALSE", *lines]) + "\n"


def search(name, module, text, cfg, expect="pass", why="", final_liveness=False):
    return shared.Search(name, module, {f"{module}.tla": text, f"{module}.cfg": cfg}, expect, swift=why,
                         final_liveness=final_liveness)


def searches(mutants):
    today = (HERE / "UpstreamSelectionToday.tla").read_text()
    for name, (bounds, expect) in TODAY_CHECKS.items():
        yield search(name, "UpstreamSelectionToday", today, config(bounds, [expect]), expect,
                     "reproduces #310 in today's chooser, so it must fail")
    design = (HERE / "UpstreamSelection.tla").read_text()
    for name, (bounds, progress) in CHECKS.items():
        yield search(name, "UpstreamSelection", design, config(bounds, SAFETY, ACTIONS + progress),
                     final_liveness=bool(progress))
    for name, why, edits, expect, check in MUTANTS if mutants else []:
        text = design
        for old, new in edits:
            if text.count(old) != 1:
                sys.exit(f"mutant {name}: UpstreamSelection.tla has {text.count(old)} copies of {old!r}, not one; "
                         "update the mutant so it still makes the mistake it describes")
            text = text.replace(old, new)
        prop = expect.removeprefix("action:")
        cfg = config(CHECKS[check][0], *(([prop], []) if prop in SAFETY else ([], [prop])))
        yield search(f"mutant-{name}", "UpstreamSelection", text, cfg, expect, why)


def run(item, engines, tools, timeout):
    """(ok, report) of one search on each engine, with the counts compared when both ran."""
    work = item.prepare()
    runs = [shared.run_engine(e, tools[e], work, item.module, item.budget, timeout, final_liveness=item.final_liveness)
            for e in engines]
    lines, good = [], True
    for r in runs:
        ok = item.accepts(r)
        good &= ok
        got = r.got or f"did not finish: {r.why_unfinished(timeout)}"
        wanted = "" if ok else f", expected {item.expect}"
        verdict = "pass" if r.got == "pass" else f"{got.removeprefix('action:')} violated" if r.got else got
        lines.append(f"{'ok  ' if ok else 'FAIL'} {item.name}: {verdict}{wanted} "
                     f"({shared.summary(r.output)}, {r.elapsed:.0f} s, {r.engine})")
    if good and len(runs) == 2 and (differs := shared.parity(*runs)):
        good = False
        lines.append(f"FAIL {item.name}: tlx and TLC disagree: {differs}")
    if item.swift:
        lines.append(f"     {item.swift}")
    if not good:
        lines.append(f"     see {work}")
    return good, "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--mutants", action="store_true", help="also run every mutant; each must be caught")
    parser.add_argument("--only", action="append", help="run only the named check or mutant (repeatable)")
    parser.add_argument("--engine", choices=shared.ENGINES, default="auto")
    parser.add_argument("--jobs", type=int, default=3, help="searches at once (default 3)")
    parser.add_argument("--workers", type=int, default=2, help="checker workers per search (default 2)")
    parser.add_argument("--timeout", type=int, default=0, metavar="SECONDS", help="fail a run that takes longer")
    args = parser.parse_args()
    sys.stdout.reconfigure(line_buffering=True)
    os.environ["TLX_WORKERS"] = os.environ["TLC_WORKERS"] = str(args.workers)

    selected = list(searches(args.mutants or bool(args.only)))
    if args.only:
        wanted = {n.removeprefix("mutant-") for n in args.only}
        if unknown := wanted - {s.name.removeprefix("mutant-") for s in selected}:
            sys.exit(f"no such check or mutant: {', '.join(sorted(unknown))}")
        selected = [s for s in selected if s.name.removeprefix("mutant-") in wanted]
    engines = shared.engines_for(args.engine)
    tools = {e: shared.tlx_binary() if e == "tlx" else shared.tla_jar() for e in engines}
    with ThreadPoolExecutor(args.jobs) as pool:
        results = []
        for item, future in [(s, pool.submit(run, s, engines, tools, args.timeout)) for s in selected]:
            good, report = future.result()
            print(report)
            results.append((item.name, good))
    if failed := [name for name, good in results if not good]:
        sys.exit(f"failed: {', '.join(failed)}")
    print(f"{len(results)} searches gave the expected result")


if __name__ == "__main__":
    main()
