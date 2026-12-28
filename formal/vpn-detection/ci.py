#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run the VPN checkers on separate CI runners and join their evidence (decision 0071).

Each successful job uploads one report. Reconstruct the expected searches from this checkout,
independently of the matrix, and read the actual checker output with check.py's local verdict
rules. The small reports include every counterexample and timing, but no state directories.
"""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import sys

import check
import progress


def fail(reason):
    sys.exit(f"VPN comparison: {reason}. Inspect the model jobs and rerun the complete workflow after fixing "
             "the inputs. Every expected search needs matching evidence from this attempt (decision 0071).")


def release_matrix():
    """The same independent runners as a manual full run, including the tlx-only check."""
    tlc = check.reference_matrix(check.SPECS, full=True)["include"]
    tlx = check.matrix("detection", full=True)["include"] + [{"spec": "override", "shard": "all"}]
    return {"include": [dict(row, engine=engine) for engine, rows in (("tlc", tlc), ("tlx", tlx)) for row in rows]}


def identity(engine):
    """Both the producing job and the comparing job use the checked-out commit and verified tool pins."""
    if not os.environ.get("GITHUB_RUN_ID") or not os.environ.get("GITHUB_RUN_ATTEMPT"):
        fail("missing GitHub run or attempt. Use check.py or progress.py for local checks")
    if engine == "tlx":
        build, error = check.tlx_build()
        if error:
            fail(error)
        version, digest = check.TLX_VERSION, build[2]
    elif engine == "tlc":
        version, digest = check.TLA_VERSION, check.TLA_SHA256
    else:
        fail(f"unknown engine {engine!r}")
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=check.HERE, text=True).strip()
    return dict(commit=commit, run=os.environ["GITHUB_RUN_ID"], attempt=os.environ["GITHUB_RUN_ATTEMPT"],
                engine=engine, version=version, sha256=digest)


def inputs(files):
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def report(job, results):
    engine = job["engine"]
    cases = []
    for search, run in results:
        if run.engine != engine or run.timed_out or run.got is None:
            fail(f"{search.name} did not finish on {engine}")
        actual = {name: (run.work / name).read_text() for name in search.files}
        cases.append(dict(name=search.name, inputs=inputs(actual), code=run.code,
                          output=run.output, seconds=round(run.elapsed, 2)))
    return dict(identity=job, cases=cases)


def job_searches(engine, spec, shard, full):
    if shard == "progress":
        if not full or engine != "tlc":
            fail("progress trials require TLC and the full tier")
        return progress.searches(check.SPECS[spec])
    return check.searches(*check.select(spec=spec, shard=None if shard == "all" else shard, mutants=True,
                                        full_specs={spec} if full else set()))


def run(args):
    selected = job_searches(args.engine, args.spec, args.shard, args.full)
    job = identity(args.engine)
    results = check.run_searches(selected, [args.engine], args.timeout)
    Path("vpn-results.json").write_text(json.dumps(report(job, results)))


def expected(specs, full):
    """Derive the obligations without looking at which shards ran or which reports arrived."""
    required = {}
    for spec in specs:
        direct = check.searches(*check.select(spec=spec, mutants=True, full_specs={spec} if full else set()))
        searches = list(direct)
        if full:
            searches.extend(progress.searches(check.SPECS[spec]))
        for search in searches:
            for engine in search.engines:
                key = (engine, search.name)
                if key in required:
                    fail(f"duplicate planned search {key}")
                required[key] = search
    if not required:
        fail("no model was selected")
    return required


def read_reports(directory, required):
    """Keep downloads separate. Merging artifacts into one directory could overwrite a duplicate."""
    identities = {engine: identity(engine) for engine in check.BOTH_ENGINES}
    runs = {}
    for path in sorted(directory.glob("*/vpn-results.json")):
        try:
            data = json.loads(path.read_text())
            engine = data["identity"]["engine"]
            if engine not in identities or data["identity"] != identities[engine]:
                fail(f"{path} has a different commit, run, attempt or checker")
            if not isinstance(data["cases"], list) or not data["cases"]:
                fail(f"{path} contains no checks")
            for case in data["cases"]:
                key = engine, case["name"]
                if key not in required or key in runs:
                    fail(f"unexpected or duplicate result {key} in {path}")
                search = required[key]
                if case["inputs"] != inputs(search.files):
                    fail(f"{key} ran a different module or configuration in {path}")
                seconds = case["seconds"]
                if (type(case["code"]) is not int or not isinstance(case["output"], str)
                        or type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds < 0):
                    fail(f"invalid result for {key} in {path}")
                result = check.Run(engine, case["output"], case["code"], seconds, path.parent)
                if not search.accepts(result):
                    fail(f"{key} in {path} expected {search.expect}, got {result.got} (exit {result.code})")
                runs[key] = result
        except (OSError, ValueError, TypeError, KeyError, OverflowError) as exc:
            fail(f"cannot read {path} ({exc})")
    if missing := required.keys() - runs.keys():
        fail(f"missing results {sorted(missing)}")
    return runs


def compare(directory, specs, full):
    required = expected(specs, full)
    runs = read_reports(directory, required)
    lines = ["| Search | tlx (s) | TLC (s) | Progress (s) | Generated | Distinct | Depth |",
             "| --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for (engine, name), search in required.items():
        if engine != "tlx":
            continue
        tlx = runs[engine, name]
        tlc = runs.get(("tlc", name))
        # A proof control must reject its own named lemma. Only positive proofs
        # complete the graph and can be compared with the direct searches.
        trial = runs.get(("tlc", f"progress-{name}")) if search.expect == "pass" else None
        for label, other in (("TLC", tlc), ("progress", trial)):
            if other and (diff := check.parity(tlx, other)):
                fail(f"{name} disagrees with {label} ({diff})")
        if search.expect == "pass":
            generated, distinct, depth, _ = tlx.counts()
            lines.append(f"| {name} | {tlx.elapsed} | {tlc.elapsed if tlc else '—'} "
                         f"| {trial.elapsed if trial else '—'} | {generated:,} | {distinct:,} | {depth} |")
    text = f"Verified all {len(runs)} VPN results for {', '.join(specs)}.\n\n" + "\n".join(lines)
    print(text)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a") as out:
            print(text, file=out)


def main():
    # Keep successful searches visible while the next one is still running.
    sys.stdout.reconfigure(line_buffering=True)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("release-matrix")
    job = commands.add_parser("run")
    job.add_argument("engine", choices=check.BOTH_ENGINES)
    job.add_argument("spec", choices=check.SPECS)
    job.add_argument("shard")
    job.add_argument("--timeout", type=int, default=0)
    join = commands.add_parser("compare")
    join.add_argument("directory", type=Path)
    for name in check.SPECS:
        join.add_argument(f"--{name}", choices=("true", "false"), required=True)
    for command in (job, join):
        command.add_argument("--full", choices=("true", "false"), required=True)
    args = parser.parse_args()
    check.validate()
    if args.command == "release-matrix":
        print(json.dumps(release_matrix(), separators=(",", ":")))
    elif args.command == "run":
        args.full = args.full == "true"
        run(args)
    else:
        specs = [name for name in check.SPECS if getattr(args, name) == "true"]
        compare(args.directory, specs, args.full == "true")


if __name__ == "__main__":
    main()
