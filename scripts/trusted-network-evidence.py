# SPDX-License-Identifier: Apache-2.0
"""Read Conduit's state for validate-trusted-network.sh. Only plan() emits private values."""
import ipaddress
import json
from pathlib import Path
import re
import sys
import time
from urllib.parse import urlsplit


def normalized(raw):
    return raw.strip().lower().rstrip(".")


def domain(raw):
    name = normalized(raw)
    if len(name) <= 253 and all(re.fullmatch(r"(?!-)[a-z0-9_-]{1,63}(?<!-)", part) for part in name.split(".")):
        return name


def fingerprint(servers, domains):
    # PushedResolver.networkResolver and networkDomains, in the order reported by the primary service.
    valid = []
    for server in servers.split():
        try:
            ip = ipaddress.ip_address(server)
        except ValueError:
            continue
        if not (getattr(ip, "ipv4_mapped", None) or ip).is_loopback and server not in valid:
            valid.append(server)
            if len(valid) == 4:
                break
    names = []
    for raw in domains.split():
        name = domain(raw)
        if name and name not in names:
            names.append(name)
            if len(names) == 8:
                break
    return set(valid), set(names)


def matches(entry, servers, domains):
    # TrustedNetwork.domain: *.corp needs the dot. *corp also matches corp and mycorp.
    def accepts(pattern):
        pattern = normalized(pattern)
        if pattern.startswith("*"):
            return any(name.endswith(pattern[1:]) for name in domains)
        return pattern in domains

    allowed = entry.get("dnsServers", [])
    patterns = entry.get("domains", [])
    return (entry.get("enabled", True) and bool(servers) and (not allowed or servers.issubset(allowed))
            and (not patterns or any(map(accepts, patterns))))


def plan(config, snapshot, expect, servers, domains):
    """Refuse a stale fingerprint before allowing even a trusted-only PAC fetch."""
    if not servers:
        sys.exit("The primary network has no usable DNS servers.")
    trust = snapshot["networkTrust"]
    network = trust["network"]
    if set(network["servers"]) != servers or set(map(normalized, network["domains"])) != domains:
        sys.exit("The primary network and Conduit's DNS fingerprint disagree. Wait for a fresh reading.")
    source = trust.get("matchedSource")
    identity = trust.get("matchedID")
    entries = [e for e in config["dnsTrustedNetworks"] if matches(e, servers, domains)]
    if expect == "trusted":
        if source not in ("user", "managed", "cisco") or not identity:
            sys.exit("Conduit has no matching trusted network.")
        if source == "user" and not any(e.get("id", "").lower() == identity.lower() for e in entries):
            sys.exit("The matched user entry does not fit the current network.")
    elif source or identity or any(not e.get("httpsProbe") for e in entries):
        sys.exit("A trusted network matches where none was expected.")

    proxy, dns = (snapshot["bindings"][key] for key in ("proxyPort", "dnsPort"))
    if not all(type(port) is int and 1 <= port <= 65535 for port in (proxy, dns)):
        sys.exit("Conduit must be listening on both the proxy and DNS ports.")
    hosts = [u["host"] for u in config.get("upstreams", []) if u.get("enabled", True)][:3]
    pac = config.get("pacURL") if config.get("pacRoutingEnabled") else None
    if pac:
        url = urlsplit(pac)
        if url.scheme not in ("http", "https") or not url.hostname or any(c in pac for c in "\r\n\t"):
            sys.exit("Supply a web PAC URL for this validation.")
        hosts.append(url.hostname)
    names = list(dict.fromkeys(domain(h) for h in hosts))
    if not names or None in names:
        sys.exit("Supply an enabled upstream or PAC with a valid DNS name.")
    return proxy, dns, source or "none", pac, names


def records(path, start):
    """Writers rotate once. Stream both generations, including a rotation during the wait."""
    end = time.time()
    for generation in (Path(str(path) + ".1"), path):
        try:
            stream = generation.open("rb")
        except FileNotFoundError:
            continue
        with stream:
            for line in stream:
                row = json.loads(line)
                stamp = row["timestamp"]
                if start <= stamp <= end:
                    yield row


def report(result, label, detail):
    print(result, label, detail, sep="\t")


def dns_evidence(path, start, trusted, names):
    confirmed = set()
    refused = unanswered = asked = not_asked = suppressed = suggestions = 0
    unexpected_match = unexpected_fallback = False
    for event in records(path, start):
        kind = event["event"]
        fields = dict(p.split("=", 1) for p in (event.get("detail") or "").split() if "=" in p)
        outcome = fields.get("outcome")
        if kind == "dns.trusted_network_changed":
            expected_sources = ("user", "managed", "cisco") if trusted else ("none",)
            if fields.get("source") not in expected_sources:
                unexpected_match = True
        if kind == "dns.trusted_network_suggested":
            if outcome in ("shown", "no_answer"):
                suggestions += 1
            elif outcome == "suppressed":
                suppressed += 1
        via = kind == "dns.proxy_host_via_trusted_network"
        if not via and kind != "dns.network_resolver_fallback":
            continue
        name = normalized(fields.get("name", ""))
        if not via and name not in names:
            continue
        suppressed += int(fields.get("suppressed", 0))
        if outcome == "not_asked":
            not_asked += 1
        elif via and outcome in ("answered", "silent"):
            asked += 1
            if outcome == "silent":
                unanswered += 1
            elif trusted and name in names:
                confirmed.add(name)
        elif not via and outcome == "proxy_host":
            refused += 1
            if not trusted:
                confirmed.add(name)
        elif not via and outcome in ("answered", "silent"):
            unexpected_fallback = True
    if not path.exists() and not Path(str(path) + ".1").exists():
        report("note", "Event files", "no current or rotated event file")
    if unexpected_match:
        report("fail", "Network trust changed", "a new match contradicted the expectation during the check")
    if suggestions:
        report("note", "Suggestion probes", f"{suggestions} separate app checks allowed by decision 0058 item 11")
    if suppressed or not_asked:
        report("note", "DNS event limits", f"{suppressed} earlier reports suppressed, {not_asked} not_asked")
    if unexpected_fallback:
        report("fail", "Credential DNS", "an ordinary network fallback queried a credential host")
    elif not trusted and asked:
        report("fail", "Credential DNS", f"trusted DNS was asked {asked} time(s), including {unanswered} silent")
    elif trusted and (unanswered or refused):
        report("fail", "Credential DNS", f"{unanswered} silent, {refused} refused")
    elif len(confirmed) != len(names) or not_asked:
        # The rate limit is per outcome across names, so one event cannot establish what happened to the next name.
        report("unknown", "Credential DNS", f"current decisions for {len(confirmed)} of {len(names)} names, "
               f"{not_asked} not_asked. Retry one name at a time with --name-index after the one-minute limit")
    else:
        action = "trusted answer" if trusted else "explicit network fallback refusal"
        report("pass", "Credential DNS", f"{action} for each of {len(names)} tested name(s)")


def upstream(value):
    if not isinstance(value, str):
        return False
    host, _, port = value.rpartition(":")
    return bool(host.strip()) and port.isdecimal() and 1 <= int(port) <= 65535


def route_evidence(state, config, snapshot, trusted, windows):
    runtime = snapshot["runtimeStatus"]
    active, cause = runtime.get("activeUpstream"), snapshot["directModeCause"]
    if (runtime["state"] not in ("running", "degraded") or not (active == "DIRECT" or upstream(active))
            or cause not in ("none", "vpnDisconnected", "transientNetworkChange", "noUpstreamsConfigured", "upstreamsUnreachable")):
        report("fail", "Routing mode", "no usable current route in the running proxy snapshot")
    elif trusted and (active == "DIRECT" or cause != "none"):
        report("fail", "Routing mode", "expected an upstream, found direct or degraded routing")
    else:
        report("note", "Routing mode", "direct" if active == "DIRECT" else "upstream selected")
    if not trusted:
        return
    if not config.get("auditLogEnabled"):
        report("unknown", "Web routes", "connection auditing is off. A snapshot alone cannot establish the route of a transfer")
        return
    audit = Path(config.get("auditLogPath") or state / "audit.ndjson")
    # The audit timestamp is the opening time. Reject ambiguous concurrent connections to the same target.
    counts = dict.fromkeys(windows, 0)
    confirmed = set()
    for row in records(audit, min(begin for begin, _ in windows.values())):
        target = row.get("target")
        if target not in windows or row.get("scheme") != "connect":
            continue
        begin, end = windows[target]
        if not begin <= row["timestamp"] <= end:
            continue
        counts[target] += 1
        if not upstream(row.get("chosenUpstream")) or row.get("outcome", {}).get("kind") != "success":
            report("fail", "Web routes", "a matching CONNECT used DIRECT, lacked an upstream or failed")
            return
        # A proposed upstream can survive a PAC fallback to DIRECT (#434). HTTPProxyHandler records the
        # mechanism only after the upstream CONNECT succeeds, including "none" for explicit no-sign-in.
        if row.get("authMethod") in ("Negotiate", "NTLM", "Basic", "none"):
            confirmed.add(target)
    if any(count != 1 for count in counts.values()):
        report("unknown", "Web routes", "missing or ambiguous CONNECT audit records for the test windows")
    elif len(confirmed) != len(windows):
        report("unknown", "Web routes", "the audit records do not confirm an upstream handshake for each transfer")
    else:
        report("pass", "Web routes", "one confirmed upstream CONNECT per test destination and transfer window")


def main():
    mode, directory, expect, servers, domains, index, *args = sys.argv[1:]
    state = Path(directory)
    config = json.loads((state / "config.json").read_bytes())
    snapshot = json.loads((state / "snapshot.json").read_bytes())
    proxy, dns, source, pac, names = plan(config, snapshot, expect, *fingerprint(servers, domains))
    if int(index):
        if int(index) > len(names):
            sys.exit("No configured credential name at this index.")
        names = [names[int(index) - 1]]
    if mode == "plan":
        print(proxy, dns, source)
        print(pac or "-")
        print(*names, sep="\n")
        return
    start, *probes = args
    windows = {}
    for probe in probes:
        host, begin, end = probe.split()
        windows[host + ":443"] = (float(begin), float(end))
    dns_evidence(state / "events.ndjson", float(start), expect == "trusted", names)
    route_evidence(state, config, snapshot, expect == "trusted", windows)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
        sys.exit(f"Cannot verify Conduit state or evidence ({type(error).__name__}). Check config, snapshot and NDJSON files.")
