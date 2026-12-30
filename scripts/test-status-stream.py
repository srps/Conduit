#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""A tiny status interval stays quiet at rest and publishes writer-only changes. A stdout pipe nobody reads never holds up a Stop."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import traceback

BINARY = Path(sys.argv[1] if len(sys.argv) > 1 else ".build/debug/pm-proxy").resolve()

RECORD = "docs/fix-resource-bounds-2026-09-10.md (Bounded observability writers; PR #29 review follow-ups)"
WHY = {
    "status-bound": (
        "The status heartbeat wrote a row on every tick whether or not anything changed, so a tiny --status-interval "
        "flooded stdout and the owner with timer work (found in review of #29). Status output is emitted only on a "
        "change and at no more than 10 Hz, the orchestrator's own publication ceiling.",
        RECORD,
        "keep the 100 ms minimum interval and the changed-value check in pm-proxy's startStatusStream"),
    "writer-visible": (
        "Suppressing unchanged rows must not hide observability loss: writer statistics are how a host exposes dropped "
        "or failed records, so a writer-only change is still published, and it must not rewrite the runtime snapshot.",
        RECORD,
        "compare writer statistics as well as the snapshot before suppressing a row, and submit the snapshot only when "
        "it changed"),
    "stalled-output": (
        "The owner that writes status rows also runs a Stop. A synchronous write to a full pipe blocked it, so SIGTERM and pmctl stop "
        "never finished while the reader stalled (#483).",
        "#483",
        "keep stdout behind pm-proxy's bounded statusWriter, and keep the wait for it at shutdown bounded"),
}

CHANGE_THE_RULE = (
    f"These rules carry out {RECORD}. If one no longer serves it, change the rule, this script and that record "
    "together. Do not get past a rule by raising the row allowance or the rate slack."
)

guarded = {"rule": None}


def guarding(rule):
    """The assertions that follow guard `rule` until the next call."""
    guarded["rule"] = rule


def explained(error):
    """The failure's first line, with the fix, reason and record of the rule it broke; the traceback has the rest."""
    why, see, fix = WHY[guarded["rule"]]
    what = (str(error).splitlines() or ["assertion failed"])[0][:300]
    return f"FAIL [{guarded['rule']}] {what}\n  fix: {fix}\n  why: {why}\n  see: {see}\n\n{CHANGE_THE_RULE}"


def wait_for(predicate, description):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.025)
    raise AssertionError("Timed out: " + description)


def stalled_reader():
    """The pipe is full before pm-proxy starts, so its first row can never be written."""
    guarding("stalled-output")
    for stop in ("SIGTERM", "pmctl stop"):
        with tempfile.TemporaryDirectory(prefix="conduit-status-", dir="/tmp") as temporary:
            directory = Path(temporary)
            reader, writer = os.pipe()
            os.set_blocking(writer, False)
            try:
                while True:
                    os.write(writer, b"x" * 4096)
            except BlockingIOError:
                pass
            os.set_blocking(writer, True)
            with (directory / "stderr.log").open("w") as stderr:
                process = subprocess.Popen([str(BINARY), "--minimal", "--state-dir", str(directory), "--port", "0"], stdout=writer, stderr=stderr)
            os.close(writer)
            try:
                wait_for(lambda: (directory / "ready.json").exists(), "readiness with a full stdout pipe")
                if stop == "SIGTERM":
                    process.send_signal(signal.SIGTERM)
                else:
                    subprocess.run([str(BINARY.with_name("pmctl")), "stop", "--state-dir", str(directory)], check=True, timeout=8,
                                   stdout=subprocess.DEVNULL)
                code = process.wait(timeout=8)
                assert code == 0, f"{stop} with a stalled reader exited {code}"
            except subprocess.TimeoutExpired:
                raise AssertionError(f"{stop} did not finish while stdout was full")
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)
                os.close(reader)


def main():
    stalled_reader()
    guarding(None)
    with tempfile.TemporaryDirectory(prefix="conduit-status-", dir="/tmp") as temporary:
        directory = Path(temporary)
        config = directory / "config.json"
        config.write_text(json.dumps({"localHost": "127.0.0.1", "localPort": 0, "upstreams": []}))
        output = directory / "stdout.log"

        def rows():
            assert output.stat().st_size < 512_000, "Tiny interval flooded status output"
            complete = output.read_bytes().split(b"\n")[:-1]
            return [json.loads(line) for line in complete if line]

        with output.open("w") as stdout, (directory / "stderr.log").open("w") as stderr:
            process = subprocess.Popen([str(BINARY), "--state-dir", str(directory), "--port", "0",
                                        "--status-interval", "0.000001"], stdout=stdout, stderr=stderr)
            try:
                wait_for(lambda: any(row["kind"] == "ready" for row in rows()), "ready status")
                # Allow startup logging and its asynchronous writer drain to settle.
                time.sleep(0.6)
                guarding("status-bound")
                before = rows()
                time.sleep(0.5)
                assert rows() == before, "Unchanged snapshot and writer statistics emitted more status rows"
                assert len(before) <= 8, "Requested tiny interval bypassed the 10 Hz ceiling"
                snapshot = before[-1]["snapshot"]
                previous_written = before[-1]["observability"]["events"]["writtenRecords"]

                guarding("writer-visible")
                # A rejected reload emits logs/events while keeping the runtime
                # snapshot intact. Writer-only changes must still be published.
                config.write_text("{invalid-json")
                process.send_signal(signal.SIGHUP)
                wait_for(lambda: any(row["observability"]["events"]["writtenRecords"] > previous_written
                                     for row in rows()[len(before):]), "writer-only status change")
                after = rows()
                assert all(row["snapshot"] == snapshot for row in after[len(before):]), \
                    "Rejected reload unexpectedly changed runtime snapshot"

                guarding("status-bound")
                # Sustained writer changes still cannot schedule more than 10
                # heartbeat writes per second, even at a microsecond request.
                count_before_burst = len(after)
                burst_started = time.monotonic()
                for _ in range(30):
                    process.send_signal(signal.SIGHUP)
                    time.sleep(0.01)
                elapsed = time.monotonic() - burst_started
                # Allow one boundary tick and scheduling jitter on busy CI hosts.
                assert len(rows()) - count_before_burst <= int(elapsed / 0.1) + 2, \
                    "Writer changes bypassed heartbeat rate bound"
                guarding(None)
                process.send_signal(signal.SIGTERM)
                assert process.wait(timeout=8) == 0, "Proxy did not stop normally"
                print("PASS: microsecond status request stays quiet unchanged, publishes writer-only changes, respects 10 Hz, and stops with a stalled reader")
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)


if __name__ == "__main__":
    try:
        main()
    except AssertionError as error:
        if guarded["rule"] is None:
            raise
        traceback.print_exc()
        sys.exit(explained(error))
