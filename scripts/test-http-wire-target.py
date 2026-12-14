#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Assert exact HTTP/Upgrade request targets against ephemeral loopback peers."""
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import traceback

BINARY = Path(sys.argv[1] if len(sys.argv) > 1 else ".build/debug/pm-proxy").resolve()
CASES = [
    ("", "/"), ("?", "/?"), ("/?", "/?"),
    ("/a%2Fb/%3F/%23/%25", "/a%2Fb/%3F/%23/%25"),
    ("/a%2fb?key=1&key=2&next=%2F%3F&empty=", "/a%2fb?key=1&key=2&next=%2F%3F&empty="),
    ("/safe%20HTTP/1.1%0D%0AX-Injected:%20yes", "/safe%20HTTP/1.1%0D%0AX-Injected:%20yes"),
    ("/caf%C3%A9?q=%0D%0A#discard", "/caf%C3%A9?q=%0D%0A"),
    ("/#discard", "/"),
]

# Why each rule exists, where its reasoning is recorded, and how to fix a failure. A failed assertion prints these for
# the rule it guards, so whoever hits it can fix it cleanly, or see that the rule no longer serves its intent.
WHY = {
    "wire-target": (
        "The direct HTTP and Upgrade paths rebuilt the request target from decoded URL parts, so an encoded delimiter "
        "such as %2F or %3F changed meaning at the origin; a literal CR or LF in a target must be refused before "
        "parsing, or it injects a header (8dc92ef, #53).",
        "#53 (8dc92ef)",
        "write the request line from the percent-encoded target components, drop only the fragment, and reject literal "
        "control characters before URL parsing"),
    "host-header": (
        "RFC 9112 section 3.2.2 requires a proxy to replace the Host of an absolute-form request with the target's "
        "authority. Direct forwarding kept the client's Host, so GET http://a/ with Host: b was routed by a's rules and "
        "served by the origin as b, and a request without Host went out without one (2ccd9cb, #53).",
        "#53 (2ccd9cb); RFC 9112 section 3.2.2",
        "send exactly one Host header, the absolute target's authority, whatever the client sent"),
    "direct-scheme": (
        "A GET https://host/ that routing sent DIRECT was rewritten to origin form and written over plain TCP, to port "
        "80 unless the URL named one, with its Cookie and Authorization headers (df913a4, #214).",
        "#214 (df913a4); docs/events.md (routing.direct_scheme_rejected)",
        "on the direct path accept only http and ws absolute targets; answer any other scheme with 400 before dialling "
        "and emit routing.direct_scheme_rejected"),
}

CHANGE_THE_RULE = (
    "These rules keep the proxy from changing, or leaking, what a client asked for. If one no longer serves that, "
    "change the rule and this script together and record why in the PR. Do not get past a rule by dropping a case "
    "from CASES or a scheme from the refusal list."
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


def read_headers(peer):
    data = bytearray()
    while b"\r\n\r\n" not in data:
        chunk = peer.recv(4096)
        assert chunk, "Peer closed before headers"
        data.extend(chunk)
        assert len(data) <= 16384, "Fixture header bound exceeded"
    return bytes(data)


def main():
    checked = 0
    with tempfile.TemporaryDirectory(prefix="conduit-wire-target-") as temporary:
        state = Path(temporary)
        with (state / "proxy.log").open("w") as log:
            process = subprocess.Popen(
                [str(BINARY), "--minimal", "--state-dir", temporary, "--port", "0"], stdout=log, stderr=log)
            try:
                ready = state / "ready.json"
                deadline = time.monotonic() + 10
                while not ready.exists():
                    assert process.poll() is None, (state / "proxy.log").read_text()
                    assert time.monotonic() < deadline, "Proxy startup timed out"
                    time.sleep(0.025)
                port = json.loads(ready.read_text())["proxyPort"]
                for upgrade in [False, True]:
                    for origin_form in [False, True]:
                        for suffix, expected in CASES:
                            if origin_form and not suffix.startswith("/"):
                                continue
                            with socket.socket() as origin:
                                origin.bind(("127.0.0.1", 0))
                                origin.listen(1)
                                origin.settimeout(5)
                                authority = f"127.0.0.1:{origin.getsockname()[1]}"
                                target = suffix if origin_form else f"http://{authority}{suffix}"
                                headers = "Connection: Upgrade\r\nUpgrade: websocket\r\n" if upgrade else "Connection: close\r\n"
                                # An absolute target's Host is ignored and replaced (RFC 9112 §3.2.2),
                                # whether the client sent a conflicting one or none.
                                if origin_form:
                                    host = f"Host: {authority}\r\n"
                                else:
                                    host = "" if len(suffix) % 2 else "Host: decoy.invalid\r\nHost: other.invalid\r\n"
                                with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
                                    client.sendall(f"GET {target} HTTP/1.1\r\n{host}{headers}\r\n".encode())
                                    try:
                                        accepted, _ = origin.accept()
                                    except TimeoutError as error:
                                        raise AssertionError(
                                            f"Origin not reached: upgrade={upgrade}, target={target!r}; "
                                            + (state / "proxy.log").read_text()
                                        ) from error
                                    with accepted as peer:
                                        peer.settimeout(5)
                                        received = read_headers(peer)
                                        guarding("wire-target")
                                        request_line = received.split(b"\r\n", 1)[0]
                                        assert request_line == f"GET {expected} HTTP/1.1".encode(), \
                                            f"{target!r} reached the origin as {request_line!r}, expected {expected!r}"
                                        assert b"\r\nX-Injected:" not in received, repr(received)
                                        assert received.count(b"\r\n\r\n") == 1, repr(received)
                                        guarding("host-header")
                                        hosts = [line for line in received.split(b"\r\n") if line.lower().startswith(b"host:")]
                                        assert hosts == [f"Host: {authority}".encode()], \
                                            f"{target!r} reached the origin with {hosts!r}, expected Host: {authority}"
                                        guarding(None)
                                        # A refusal still exercises Upgrade request serialization.
                                        peer.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                                        assert read_headers(client).startswith(b"HTTP/1.1 200")
                                    checked += 1
                # The direct path writes plaintext HTTP. An absolute target of
                # any other scheme is refused before anything is dialled, so
                # an https:// request's credentials never reach the wire.
                for upgrade in [False, True]:
                    for scheme in ["https", "HTTPS", "wss", "ftp"]:
                        with socket.socket() as origin:
                            origin.bind(("127.0.0.1", 0))
                            origin.listen(1)
                            origin.settimeout(0.5)
                            target = f"{scheme}://127.0.0.1:{origin.getsockname()[1]}/account"
                            headers = "Connection: Upgrade\r\nUpgrade: websocket\r\n" if upgrade else "Connection: close\r\n"
                            with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
                                client.sendall(
                                    f"GET {target} HTTP/1.1\r\nCookie: session=secret\r\n{headers}\r\n".encode())
                                guarding("direct-scheme")
                                try:
                                    response = read_headers(client)
                                except socket.timeout as error:
                                    raise AssertionError(
                                        f"{target!r} (upgrade={upgrade}) got no answer in 5s; a refusal is immediate"
                                    ) from error
                                status_line = response.split(b"\r\n", 1)[0]
                                assert response.startswith(b"HTTP/1.1 400"), \
                                    f"{target!r} (upgrade={upgrade}) was answered {status_line!r}, expected 400"
                            try:
                                accepted, _ = origin.accept()
                            except socket.timeout:  # TimeoutError from 3.10; this spelling works on both
                                pass
                            else:
                                accepted.close()
                                raise AssertionError(f"Origin dialled for {target!r}, upgrade={upgrade}")
                            checked += 1
                assert "routing.direct_scheme_rejected" in (state / "proxy.log").read_text(), \
                    "no routing.direct_scheme_rejected event for the refused targets"
                guarding(None)
            finally:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
    print(f"PASS: {checked} exact wire targets, Host fields and refused non-HTTP schemes across HTTP/Upgrade and absolute/origin forms")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as error:
        if guarded["rule"] is None:
            raise
        traceback.print_exc()
        sys.exit(explained(error))
