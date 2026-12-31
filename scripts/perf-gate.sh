#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SWIFT="${SWIFT:-xcrun swift}"
READY_BUDGET_MS="${PM_READY_BUDGET_MS:-200}"
# A busy machine only ever adds time, so one launch within the budget shows that startup fits it. Ten CI runs took 35 to
# 107 ms and the next took 250 ms on the same Swift code (run 52971962056). Startup work that does not fit is over the
# budget in every launch, except work that only the first launch after a build does.
READY_ATTEMPTS=5
MAX_RSS_BYTES="${PM_PERF_MAX_RSS_BYTES:-209715200}"
MAX_WALL_SECONDS="${PM_PERF_MAX_WALL_SECONDS:-20}"

cd "$ROOT_DIR"

# Xcode when no toolchain is chosen and it is installed; a Command Line Tools machine keeps its own.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
$SWIFT build --product pm-proxy --product pm-sim
# The directory the build wrote, as the other CI steps find it, rather than the `.build/debug` symlink.
BIN_DIR="$($SWIFT build --show-bin-path)"
export BIN_DIR

state_dir="$(mktemp -d /tmp/pm-perf-XXXXXX)"
trap 'rm -rf "$state_dir"' EXIT

# A failing step does not stop the script here: the last step explains every failure.
for ((attempt = 1; attempt <= READY_ATTEMPTS; attempt++)); do
  ready_status=0
  ready_output="$(
    "$BIN_DIR/pm-proxy" \
      --minimal \
      --state-dir "$state_dir/$attempt" \
      --port 0 \
      --exit-after-ready \
      --assert-ready-under-ms "$READY_BUDGET_MS"
  )" || ready_status=$?
  echo "$ready_output"
  # Only a slow launch is tried again. Any other failure, such as a crash or a refused start, counts at once.
  if ! [[ "$ready_output" =~ \"startupMilliseconds\":([0-9]+) && "${BASH_REMATCH[1]}" -gt "$READY_BUDGET_MS" ]]; then break; fi
done

perf_status=0
perf_output="$(
  python3 - <<'PY'
import os
import subprocess
import sys

try:
    result = subprocess.run(
        [os.path.join(os.environ["BIN_DIR"], "pm-sim"), "--perf-baseline"],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=60,
        check=False,
    )
except subprocess.TimeoutExpired as error:
    output = error.stdout or ""
    sys.stdout.write(output)
    sys.stderr.write("pm-sim --perf-baseline exceeded 60s watchdog\n")
    sys.exit(124)

sys.stdout.write(result.stdout)
sys.exit(result.returncode)
PY
)" || perf_status=$?

echo "$perf_output"

PERF_OUTPUT="$perf_output" PERF_STATUS="$perf_status" READY_STATUS="$ready_status" READY_BUDGET_MS="$READY_BUDGET_MS" \
  READY_ATTEMPTS="$READY_ATTEMPTS" \
  MAX_RSS_BYTES="$MAX_RSS_BYTES" MAX_WALL_SECONDS="$MAX_WALL_SECONDS" python3 - <<'PY'
import json
import os
import sys

ORIGIN = (
    "The budgets came with the first public release (8bee0bd) and no record gives a reason for their values. "
    "CONTRIBUTING.md names this gate as CI's check on the Efficiency pillar, whose own targets (under 40 MB RSS idle, "
    "under 3% CPU idle) are stricter and are not what this gate measures."
)
WHY = {
    "ready-budget": (
        "Conduit serves the machine's proxy and DNS, so until it is ready after a launch, a restart or a recovery, "
        "every connection waits. " + ORIGIN,
        "CONTRIBUTING.md (Efficiency); pm-proxy --help (--assert-ready-under-ms)"),
    "sim-clients": (
        "pm-sim multi-100 drives 100 concurrent CONNECT clients through LocalProxyServer, a fake upstream and a fake "
        "origin. A client that never opens, never gets its first byte or is closed early is a dropped connection under "
        "load, which no resource number would show.",
        "CONTRIBUTING.md (Reliability, Efficiency)"),
    "resources": ("A daily-driver proxy stays small and quick under load. " + ORIGIN, "CONTRIBUTING.md (Efficiency)"),
    "harness": (
        "The gate reads pm-sim's PERF_NDJSON and SIM_NDJSON lines. Without them, or when the run hangs, it has measured "
        "nothing and must not pass.",
        "Sources/pm-sim/Main.swift (--perf-baseline)"),
}

CHANGE_THE_RULE = (
    "These budgets have no recorded reason. If one no longer serves the Efficiency pillar, for example because a "
    "release baseline replaces the debug build, change it here in a commit that records the measurement behind the "
    "new value. Do not raise a budget, or its PM_* override in CI, to get a change through."
)


def problem(rule, what, fix):
    why, see = WHY[rule]
    return f"[{rule}] {what}\n  fix: {fix}\n  why: {why}\n  see: {see}"


perf = None
sim = None
for line in os.environ["PERF_OUTPUT"].splitlines():
    if line.startswith("PERF_NDJSON "):
        perf = json.loads(line[len("PERF_NDJSON "):])
    if line.startswith("SIM_NDJSON "):
        sim = json.loads(line[len("SIM_NDJSON "):])

failures = []
ready_status = int(os.environ["READY_STATUS"])
if ready_status != 0:
    failures.append(problem(
        "ready-budget",
        f"pm-proxy --minimal did not reach ready within {os.environ['READY_BUDGET_MS']} ms: it was slow in "
        f"{os.environ['READY_ATTEMPTS']} launches, or failed otherwise (exit {ready_status}); its own messages are above",
        "profile startup (pm-proxy --minimal --verbose) and move the new work off the path before the ready event"))
perf_status = int(os.environ["PERF_STATUS"])
if perf_status == 124:
    failures.append(problem(
        "harness", "pm-sim --perf-baseline exceeded its 60s watchdog",
        "run `pm-sim multi-100` alone and find the step that hangs; its events name it"))
elif perf_status != 0:
    failures.append(problem(
        "sim-clients", f"pm-sim --perf-baseline exited {perf_status}",
        "run `pm-sim multi-100` alone and fix the assertion it reports as failed"))

if perf is None or sim is None:
    failures.append(problem(
        "harness", "missing PERF_NDJSON or SIM_NDJSON output",
        "run `pm-sim --perf-baseline` and restore the line it no longer prints"))
else:
    client_fix = "run `pm-sim multi-100` and find where the dropped clients stall; the scenario's events name the step"
    if sim["opened"] != sim["clients"]:
        failures.append(problem("sim-clients", f"opened {sim['opened']}/{sim['clients']} clients", client_fix))
    if sim["firstByte"] != sim["clients"]:
        failures.append(problem("sim-clients", f"firstByte {sim['firstByte']}/{sim['clients']} clients", client_fix))
    if sim["earlyClose"] != 0:
        failures.append(problem("sim-clients", f"earlyClose={sim['earlyClose']}", client_fix))

    max_rss = int(os.environ["MAX_RSS_BYTES"])
    if int(perf["maxResidentSetSizeBytes"]) > max_rss:
        failures.append(problem(
            "resources", f"max RSS {perf['maxResidentSetSizeBytes']} exceeded {max_rss} bytes",
            "profile `pm-sim multi-100` with Instruments Allocations and bound what grows; a new buffer, cache or "
            "queue needs a fixed capacity (AGENTS.md, Ask first)"))

    max_wall = float(os.environ["MAX_WALL_SECONDS"])
    if float(perf["wallSeconds"]) > max_wall:
        failures.append(problem(
            "resources", f"wallSeconds {perf['wallSeconds']:.2f} exceeded {max_wall:.2f}s",
            "profile `pm-sim multi-100` with Instruments Time Profiler and take the new work off the relay path"))

if failures:
    for failure in failures:
        sys.stderr.write(f"perf gate failed: {failure}\n")
    sys.stderr.write(f"\n{CHANGE_THE_RULE}\n")
    sys.exit(1)

print(
    "perf gate passed: "
    f"wall={perf['wallSeconds']:.2f}s "
    f"rss={perf['maxResidentSetSizeBytes']} bytes "
    f"cpu={perf['cpuPercent']:.1f}%"
)
PY
