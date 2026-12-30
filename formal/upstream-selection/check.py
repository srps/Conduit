#!/usr/bin/env python3
"""Model-check the upstream selection design for #310 (docs/design-upstream-selection.md).

    python3 formal/upstream-selection/check.py                    # today's bug, then the design
    python3 formal/upstream-selection/check.py --mutants          # also show each property catching its bug
    python3 formal/upstream-selection/check.py --engine both      # tlx and TLC, compared
    python3 formal/upstream-selection/check.py --only identity
    python3 formal/upstream-selection/check.py --jobs 3 --workers 2   # searches at once, workers in each

UpstreamSelectionToday.tla is the chooser at e86b6b87. Its three checks must FAIL: they reproduce the
bug. UpstreamSelection.tla is the design. Most of it is not built
yet, so nothing here runs in CI.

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

SAFETY = ["TypeOK", "AskedOnce", "FailoverNamesDial", "NotReplayed", "NothingAfterEnd", "CompanyInSilence",
          "LiveOneServes", "UnsentMovesOn", "SentPostEnds"]
ACTIONS = ["BlamedForCause", "WorkIsNoted", "FrontByAnswer", "ReturnsByOne", "BackIsLast", "PACOrderKept"]
PROGRESS = ["RequestEnds", "BackEnds"]
shared.TEMPORAL.update(PROGRESS)

BASE = dict(N=2, R=2, Kinds='{"connect", "post"}', Routes='{"scored"}',
            Modes='{"alive", "refusing", "resets", "error", "hung"}', MaxModeChanges=1, MaxEdits=0)
CHECKS = {  # name -> (bounds, properties)
    # Every outcome and request kind on two upstreams, with one of them changing under way.
    "outcomes-scored": (BASE, []),
    "outcomes-pac": (dict(BASE, Routes='{"fixed"}'), []),
    # Three upstreams, so three attempts can run at once and a retry has a choice.
    "three-upstreams": (dict(BASE, N=3, R=1, Routes='{"scored", "fixed"}'), []),
    "three-upstreams-shared": (dict(BASE, N=3, Kinds='{"connect"}', Modes='{"alive", "hung"}',
                                    MaxModeChanges=0), []),
    # Edits there and back while attempts on the old address still run.
    "identity": (dict(BASE, Kinds='{"connect"}', Modes='{"alive", "refusing", "hung"}', MaxModeChanges=0,
                      MaxEdits=2), []),
    # Three requests after one upstream whose timer ends.
    "return": (dict(BASE, N=1, R=3, MaxModeChanges=2), []),
    # Everything ends.
    "progress": (BASE, PROGRESS),
}

TODAY = dict(N=2, Cold=9, Scores="{1, 2}", MaxCounter=6)
TODAY_CHECKS = {  # name -> (bounds, the property today's chooser breaks)
    "today-asks-twice": (TODAY, "AskedOnce"),
    "today-names-another": (TODAY, "SwitchNamesDial"),
    "today-misses-the-live-one": (TODAY, "LiveOneReached"),
    "today-asks-twice-of-three": (dict(TODAY, N=3, Scores="{}"), "AskedOnce"),
}

MUTANTS = [  # (name, what the code would do, edits, property, check whose bounds catch it)
    ("selected-again", "a retry chooses among all upstreams, the failed one included: today's bug",
     [("LET left == req[r].remaining \\ {u} IN", "LET left == req[r].remaining IN")], "AskedOnce", "outcomes-scored"),
    ("event-predicts", "the failover event names the next upstream in order, not the one selected: today's bug",
     [("EventNames(r, u) == u", "EventNames(r, u) == Min(req[r].remaining)")], "FailoverNamesDial", "three-upstreams"),
    ("post-repeated", "a request that may not be repeated is retried after it was sent",
     [('Ended(r, u, req[r].kind = "connect" \\/ req[r].run[u] = "dialing")', "Ended(r, u, TRUE)")],
     "NotReplayed", "outcomes-scored"),
    ("post-gets-company", "a request that may not be repeated also asks the next upstream when it is silent",
     [('/\\ req[r].kind = "connect" /\\ req[r].run[u] # "off" /\\ u \\notin req[r].quiet',
       '/\\ req[r].run[u] # "off" /\\ u \\notin req[r].quiet')], "NotReplayed", "outcomes-scored"),
    ("everyone-at-once", "a request asks the next upstream without waiting for silence",
     [("/\\ Running(req[r]) \\subseteq req[r].quiet\n\n", "\n\n")], "CompanyInSilence", "outcomes-scored"),
    ("loser-runs-on", "the attempts that lost are not closed",
     [('Heard(r, u, Over("served", u))', 'Heard(r, u, [Over("served", u) EXCEPT !.run = [req[r].run EXCEPT ![u] = "off"], !.ep = req[r].ep])')],
     "NothingAfterEnd", "outcomes-scored"),
    ("silence-waits", "a hung upstream keeps the request until its timeout, which fails it: #310's question 1, option B",
     [("/\\ Running(req[r]) \\subseteq req[r].quiet\n\n", "/\\ Running(req[r]) = {}\n\n"),
      ('    /\\ req\' = Ended(r, u, req[r].kind = "connect")\n', "    /\\ req' = Ended(r, u, FALSE)\n")],
     "LiveOneServes", "outcomes-scored"),
    ("back-is-refused", "a request gives up while an upstream it has not asked has stepped back",
     [("ELSE IF req[r].errors # {} THEN {} ELSE left", "ELSE {}")], "LiveOneServes", "outcomes-scored"),
    ("failed-dial-ends", "a failed dial ends a request that was never sent",
     [('Ended(r, u, req[r].kind = "connect" \\/ req[r].run[u] = "dialing")', 'Ended(r, u, req[r].kind = "connect")')],
     "SentPostEnds", "outcomes-scored"),
    ("silence-blames", "a response timeout steps the upstream back although no other did better",
     [('    /\\ req\' = Ended(r, u, req[r].kind = "connect")\n    /\\ UNCHANGED <<path, endpoint, standing, changes, edits>>',
       '    /\\ req\' = Ended(r, u, req[r].kind = "connect")\n    /\\ standing\' = [standing EXCEPT ![u][req[r].ep[u]] = "back"]\n'
       '    /\\ UNCHANGED <<path, endpoint, changes, edits>>')], "action:BlamedForCause", "outcomes-scored"),
    ("winner-blames-all", "every attempt that lost steps back, the one just started included",
     [("Beaten(r, u) == (req[r].quiet \\ req[r].proved) \\ {u}", "Beaten(r, u) == (Running(req[r]) \\ req[r].proved) \\ {u}")],
     "action:BlamedForCause", "outcomes-scored"),
    ("silent-site-blames", "a silent attempt blames its upstream although others were answered meanwhile (decision 0076)",
     [("Beaten(r, u) == (req[r].quiet \\ req[r].proved) \\ {u}", "Beaten(r, u) == req[r].quiet \\ {u}")],
     "action:BlamedForCause", "outcomes-scored"),
    ("work-unnoticed", "an error reply is not taken as a sign that the upstream works",
     [("/\\ req' = Heard(r, u, [req[r] EXCEPT", "/\\ req' = [req EXCEPT ![r] = [req[r] EXCEPT"),
      ("!.errors = @ \\cup {u}])\n", "!.errors = @ \\cup {u}]]\n")], "action:WorkIsNoted", "outcomes-scored"),
    ("old-address-proves", "an answer from the address before an edit clears an attempt at the new one",
     [('req[s].run[u] # "off" /\\ req[s].ep[u] = req[r].ep[u] THEN', 'req[s].run[u] # "off" THEN')],
     "action:WorkIsNoted", "identity"),
    ("error-blames", "an error reply steps the upstream back, so a blocked site moves traffic off it: today's bug",
     [('standing\' = [standing EXCEPT ![u][req[r].ep[u]] = "front"]', 'standing\' = [standing EXCEPT ![u][req[r].ep[u]] = "back"]')],
     "action:BlamedForCause", "outcomes-scored"),
    ("old-address-blames", "a failure on the address before an edit steps the new one back: today's bug",
     [("/\\ standing' = [standing EXCEPT ![u][req[r].ep[u]] = \"back\"]\n    /\\ req' = Ended",
       "/\\ standing' = [standing EXCEPT ![u][endpoint[u]] = \"back\"]\n    /\\ req' = Ended")],
     "action:BlamedForCause", "identity"),
    ("old-address-credits", "an answer from the address before an edit puts the new one in front: today's bug",
     [("IF v = u /\\ e = req[r].ep[u] THEN \"front\"", "IF v = u /\\ e = endpoint[u] THEN \"front\"")],
     "action:FrontByAnswer", "identity"),
    ("return-is-open", "every request may take an upstream whose timer ended, before it has answered one",
     [('Taken(s) == IF s = "due" THEN "back" ELSE s', "Taken(s) == s")], "action:ReturnsByOne", "return"),
    ("back-ignored", "a retry walks a list made at the start and never asks who stepped back",
     [('able == {u \\in left : Now(u) # "back"}', "able == left")], "action:BackIsLast", "outcomes-scored"),
    ("back-after-reply", "an upstream that stepped back is asked although another replied",
     [("ELSE IF req[r].errors # {} THEN {} ELSE left", "ELSE left")], "action:BackIsLast", "outcomes-scored"),
    ("pac-reordered", "a PAC route is scored like an automatic one",
     [('IF req[r].route = "fixed" /\\ pick # {} THEN {Min(pick)} ELSE pick', "pick")], "action:PACOrderKept", "outcomes-pac"),
    ("no-timeout", "a silent attempt has no deadline, as the first authentication step has none today (#280)",
     [('/\\ req[r].run[u] = "asked" /\\ Doing(r, u) = "hung"\n', "/\\ FALSE\n")], "RequestEnds", "progress"),
    ("wall-clock", "the timer's end is a wall-clock time, and the clock is set back: today's bug",
     [('    /\\ standing[u][e] = "back"\n', "    /\\ FALSE\n")], "BackEnds", "progress"),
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
