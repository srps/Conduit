#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise pm-proxy startup/reload boundaries using only a scratch directory.

Build all products first, then run: python3 scripts/test-security-boundaries.py
No company settings, credentials, or privileged operations are used.
"""
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import traceback


BINARY = Path(sys.argv[1] if len(sys.argv) > 1 else ".build/debug/pm-proxy").resolve()

FIXES = "docs/security-fixes-2026-09-09.md"
# Why each rule exists, where its reasoning is recorded, and how to fix a failure. A failed assertion prints these for
# the rule it guards, so whoever hits it can fix it cleanly, or see that the rule no longer serves its intent.
WHY = {
    "config-rejection": (
        "A configuration that cannot be read or decoded used to be replaced silently with defaults, so the proxy ran a "
        "policy nobody configured and a later save could overwrite the user's file (S02, #26). Defaults are only for a "
        "genuine first run or an explicit --minimal; pm-dns leaves no state that could tell a first run apart, so it "
        "always needs configuration or --minimal.",
        f"{FIXES} (S02); #26",
        "keep a load failure an error: emit config.load_rejected, start nothing and leave the file untouched"),
    "loopback-bind": (
        "Outside gateway mode the listeners serve this machine only; a LAN bind would offer the proxy, and the "
        "upstream credentials it presents, to anyone on the network. `localhost` is pinned to 127.0.0.1 so ambient "
        "DNS cannot turn it into a LAN bind, and DNS, which has no client filter, needs loopback even in gateway mode "
        "(S03, #26).",
        f"{FIXES} (S03); #26",
        "validate the bind address in ConfigValidation.swift and at listener startup: 127/8, ::1, or localhost "
        "resolved to 127.0.0.1"),
    "reload-preservation": (
        "A rejected reload, by the control socket or SIGHUP, keeps the previous configuration and generation, so the "
        "running proxy never serves a policy that no valid file describes (S02, #26).",
        f"{FIXES} (S02); #26",
        "validate the whole candidate before applying any of it, and report the rejection with config.reload_rejected"),
    "orderly-stop": (
        "pm-proxy's SIGINT and SIGTERM share one handler; a stop that traps instead of exiting would otherwise be "
        "hidden by this script's cleanup. No record gives more than that comment.",
        "c8547b7 (the comment above the assertion)",
        "make the shared signal handler stop the runtime and exit 0"),
}

CHANGE_THE_RULE = (
    f"These rules carry out the trust boundaries in {FIXES} (#26). If one no longer serves them, change the rule, "
    "this script and that record together. Do not get past a rule by loosening the assertion or adding a startup "
    "flag that skips the boundary."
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


def control(directory, command):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(str(directory / "control.sock"))
        client.sendall(json.dumps({"protocolVersion": 1, "command": command}).encode() + b"\n")
        response = bytearray()
        while b"\n" not in response:
            chunk = client.recv(8192)
            if not chunk:
                break
            response.extend(chunk)
            assert len(response) < 1_048_576, "Unbounded control response"
        return json.loads(response)


def wait_until(predicate, description):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.025)
    raise AssertionError(f"Timed out: {description}")


def startup(directory, args, succeeds=False):
    result = subprocess.run(
        [str(BINARY), "--state-dir", str(directory), "--port", "0", "--exit-after-ready", *args],
        capture_output=True, text=True, timeout=15,
    )
    expected = "start" if succeeds else "be refused"
    assert (result.returncode == 0) == succeeds, \
        f"pm-proxy {' '.join(args) or '(no flags)'} should {expected}, exited {result.returncode}\n{result.stderr}"
    if succeeds:
        assert '"kind":"ready"' in result.stdout, result.stdout
    else:
        assert '"kind":"ready"' not in result.stdout, result.stdout
    return result


def standalone_dns():
    binary = BINARY.with_name("pm-dns")
    with tempfile.TemporaryDirectory(prefix="conduit-dns-sec-", dir="/tmp") as temporary:
        directory = Path(temporary)
        config_file = directory / "config.json"
        command = [str(binary), "--state-dir", str(directory), "--port", "0"]

        def rejects(args=()):
            result = subprocess.run([*command, *args], capture_output=True, text=True, timeout=10)
            assert result.returncode != 0 and "config.load_rejected" in result.stderr, result

        def starts(args=()):
            log = directory / "dns.log"
            with log.open("w") as output:
                process = subprocess.Popen([*command, *args], stdout=output, stderr=output)
                try:
                    wait_until(lambda: "pm-dns running" in log.read_text() or process.poll() is not None,
                               "standalone DNS startup")
                    assert process.poll() is None, log.read_text()
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()

        guarding("config-rejection")
        rejects()  # Absent state must not imply permission for public defaults.
        starts(["--minimal"])
        config_file.write_text(json.dumps({"localHost": "127.0.0.1", "dnsForwarderPort": 0}))
        starts()
        config_file.unlink()
        rejects()  # A prior configured run creates no persistent policy marker.
        config_file.write_text("{")
        rejects()
        assert config_file.read_text() == "{"
        starts(["--minimal"])  # Explicitly file-free even if saved policy is broken.
        rejects(["--minimal", "--config", str(config_file)])


def main():
    standalone_dns()
    with tempfile.TemporaryDirectory(prefix="conduit-sec-", dir="/tmp") as temporary:
        directory = Path(temporary)
        config_file = directory / "config.json"
        guarding("config-rejection")
        for args in [["--config-json", "{"], ["--config", str(directory / "missing.json")]]:
            result = startup(directory, args)
            assert '"event":"config.load_rejected"' in result.stderr
        config_file.write_text("{")
        startup(directory, [])
        assert config_file.read_text() == "{"
        config_file.unlink()
        startup(directory, [], succeeds=True)  # Genuine first run.
        startup(directory, [])  # Reused runtime state is no longer a first run.
        startup(directory, ["--minimal"], succeeds=True)
        guarding("loopback-bind")
        for host in ["192.0.2.1", "10.0.0.1", "::", "host.example.test"]:
            startup(directory, ["--minimal", "--host", host])
        startup(directory, ["--minimal", "--host", "localhost", "--dns-port", "0", "--socks-port", "0"], succeeds=True)
        bindings = json.loads((directory / "ready.json").read_text())
        assert all(bindings[name] == "127.0.0.1" for name in ["proxyHost", "socksHost", "dnsHost"]), bindings
        guarding(None)

        config = {
            "profileName": "Security regression original",
            "localPort": 0,
            "health": {"checkInterval": 3600},
            "upstreams": [{"id": "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", "name": "Synthetic",
                           "host": "127.0.0.1", "port": 9, "enabled": True, "priority": 0}],
        }
        config_file.write_text(json.dumps(config))
        (directory / "ready.json").unlink(missing_ok=True)
        with (directory / "stdout.log").open("w") as stdout, (directory / "stderr.log").open("w") as stderr:
            process = subprocess.Popen([str(BINARY), "--state-dir", str(directory), "--port", "0"],
                                       stdout=stdout, stderr=stderr)
            try:
                wait_until(lambda: (directory / "ready.json").exists(), "runtime startup")
                guarding("reload-preservation")
                original = control(directory, "status")["status"]
                assert original["configGeneration"] == 0
                assert original["profileName"] == config["profileName"]
                assert original["directModeCause"] != "noUpstreamsConfigured"

                def unchanged():
                    current = control(directory, "status")["status"]
                    for field in ["configGeneration", "profileName", "bindings", "isDirectMode", "directModeCause", "activeUpstream"]:
                        assert current.get(field) == original.get(field), (field, current, original)

                for invalid in ["{", json.dumps({"localPort": "broken"}), json.dumps({"localHost": "192.0.2.1"})]:
                    config_file.write_text(invalid)
                    response = control(directory, "reload")
                    assert not response["success"] and response["errorCode"] == "invalid_request", response
                    unchanged()
                    assert config_file.read_text() == invalid
                config_file.unlink()
                assert not control(directory, "reload")["success"]
                unchanged()
                events_file = directory / "events.ndjson"

                def rejections():
                    return events_file.read_text().count('"event":"config.reload_rejected"') if events_file.exists() else 0

                wait_until(lambda: rejections() >= 4, "control rejection events")
                count = rejections()
                os.kill(process.pid, signal.SIGHUP)
                wait_until(lambda: rejections() > count, "SIGHUP rejection event")
                unchanged()
                config["profileName"] = "Security regression repaired"
                config_file.write_text(json.dumps(config))
                assert control(directory, "reload")["success"]
                repaired = control(directory, "status")["status"]
                assert repaired["configGeneration"] == 1
                assert repaired["profileName"] == config["profileName"]
                assert repaired["directModeCause"] == original["directModeCause"]
                # SIGINT and SIGTERM share one handler: a stop that traps instead of exiting would be hidden by the cleanup below.
                guarding("orderly-stop")
                os.kill(process.pid, signal.SIGTERM)
                code = process.wait(timeout=10)
                assert code == 0, f"SIGTERM stop exited {code}"
            finally:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        print("PASS: standalone DNS policy, rejected startup, first run, loopback binds, failed control/SIGHUP reload preservation, repaired reload, SIGTERM stop")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as error:
        if guarded["rule"] is None:
            raise
        traceback.print_exc()
        sys.exit(explained(error))
