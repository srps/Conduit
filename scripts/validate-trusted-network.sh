#!/bin/zsh
# Real-network validation for trusted networks (#364, decision 0058). Run it on the network under test with the
# installed Conduit running. Read-only: it changes no setting, needs no sudo, and never quits Conduit.
#
# Usage: ./scripts/validate-trusted-network.sh [--expect trusted|untrusted] [--wait SECONDS] [--report FILE]
#   --expect trusted    (default) On the corporate network without VPN. The proxies' and the PAC file's names must
#                       resolve through Conduit, by way of a trusted network's DNS, and web requests must go through
#                       the upstream proxy instead of direct mode.
#   --expect untrusted  On any other network (home, hotspot). No trusted network may match, and the network's DNS
#                       server must never be asked for a credential host.
#   --wait SECONDS      How long to wait for Conduit's events after the checks (default 5).
#   --report FILE       Where to write the summary (default: a file under $TMPDIR, printed at the end).
# The summary names no address, hostname or domain, so it can be pasted into a public issue. The console output
# does show them, for your own diagnosis.
# CONDUIT_STATE_DIR names another state directory (default ~/Library/Application Support/Conduit).
# Either way the VPN must be off: with a tunnel up its DNS stands in for the network's, so the run says nothing about
# this network and ends as NOT TESTED (decision 0061's evidence of 2026-12-26).
# Exit status: 0 when every check matches the expectation, 2 when one fails, 3 when none fails but the VPN was up
# (NOT TESTED), 64 on a usage error.
emulate -L zsh
setopt pipefail

expect=trusted
wait_seconds=5
report=""
while (( $# )); do
    case "$1" in
        --expect) [[ "${2:-}" == (trusted|untrusted) ]] || { echo "--expect takes trusted or untrusted" >&2; exit 64 }
                  expect="$2"; shift 2 ;;
        --wait) [[ "${2:-}" == <1-120> ]] || { echo "--wait takes 1 to 120 seconds" >&2; exit 64 }
                wait_seconds="$2"; shift 2 ;;
        --report) [[ -n "${2:-}" ]] || { echo "--report needs a file" >&2; exit 64 }; report="$2"; shift 2 ;;
        -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 64 ;;
    esac
done

state_dir="${CONDUIT_STATE_DIR:-$HOME/Library/Application Support/Conduit}"
config="$state_dir/config.json"
snapshot="$state_dir/snapshot.json"
events="$state_dir/events.ndjson"
[[ -n "$report" ]] || report="${TMPDIR:-/tmp}/conduit-trusted-network-$(date +%Y%m%d-%H%M%S).md"

typeset -a summary failures
pass() { printf 'PASS  %-38s %s\n' "$1" "$2"; summary+=("| $1 | pass | ${3:-$2} |") }
fail() { printf 'FAIL  %-38s %s\n' "$1" "$2"; summary+=("| $1 | **fail** | ${3:-$2} |"); failures+=("$1") }
note() { printf 'NOTE  %-38s %s\n' "$1" "$2"; summary+=("| $1 | note | ${3:-$2} |") }

# JSON reads go through python3 -I so nothing in the working directory is imported.
json() { /usr/bin/python3 -I -c "$1" "${@:2}" }

# ---------------------------------------------------------------- Conduit itself
echo "== Conduit"
if ! pgrep -qx Conduit; then
    fail "Conduit running" "Conduit.app is not running; start it and run this again"
    print -l "${summary[@]}"; exit 2
fi
version="$(plutil -extract CFBundleShortVersionString raw /Applications/Conduit.app/Contents/Info.plist 2>/dev/null || echo unknown)"
pass "Conduit running" "version $version" "version $version"
[[ -r "$config" && -r "$snapshot" ]] || { fail "State readable" "cannot read $config or $snapshot"; exit 2 }

read -r proxy_port dns_port <<<"$(json '
import json, sys
s = json.load(open(sys.argv[1])); c = json.load(open(sys.argv[2]))
b = s.get("bindings", {})
print(b.get("proxyPort") or c.get("localPort") or 3128, b.get("dnsPort") or c.get("dnsForwarderPort") or 5053)
' "$snapshot" "$config")"

# The credential hosts: enabled upstreams and the PAC URL's host.
typeset -a proxy_hosts
proxy_hosts=(${(f)"$(json '
import json, sys, urllib.parse
c = json.load(open(sys.argv[1]))
hosts = [u["host"] for u in c.get("upstreams", []) if u.get("enabled", True)]
pac = urllib.parse.urlparse(c.get("pacURL") or "").hostname if c.get("pacRoutingEnabled") else None
seen = []
for h in hosts[:3] + ([pac] if pac else []):
    if h and h not in seen: seen.append(h)
print("\n".join(seen))
' "$config")"})
pac_url="$(json 'import json,sys; c=json.load(open(sys.argv[1])); print(c.get("pacURL","") if c.get("pacRoutingEnabled") else "")' "$config")"
if grep -q '"dnsTrustedNetworks"' "$config"; then
    pass "Build has trusted networks" "config.json carries dnsTrustedNetworks"
else
    fail "Build has trusted networks" "config.json has no dnsTrustedNetworks key: install the #364 build and save settings once"
fi

# ---------------------------------------------------------------- The network
echo "== Network"
primary="$(print 'show State:/Network/Global/IPv4' | scutil | awk '/PrimaryService/ {print $3}')"
primary_if="$(print 'show State:/Network/Global/IPv4' | scutil | awk '/PrimaryInterface/ {print $3}')"
dns_dump="$(print "show State:/Network/Service/$primary/DNS" | scutil 2>/dev/null)"
net_servers=(${(f)"$(print -r -- "$dns_dump" | awk '/ServerAddresses/ {f=1; next} f && /}/ {f=0} f && /[0-9a-fA-F:.]+$/ {print $NF}')"})
net_domains=(${(f)"$(print -r -- "$dns_dump" | awk '/DomainName/ {print tolower($3)} /SearchDomains/ {f=1; next} f && /}/ {f=0} f && /: / {print tolower($NF)}' | sort -u)"})
echo "      primary interface $primary_if, DNS servers: ${net_servers[*]:-none}, domains: ${net_domains[*]:-none}"
if (( ${#net_servers} )); then
    pass "Network fingerprint" "${#net_servers} server(s), ${#net_domains} domain(s) on $primary_if" \
        "${#net_servers} server(s), ${#net_domains} domain(s)"
else
    fail "Network fingerprint" "the primary service reports no DNS server; nothing can be trusted"
fi
tunnel_up() {
    local key
    for key in ${(f)"$(print 'list State:/Network/Service/[^/]+/IPv4' | scutil | awk '{print $NF}')"}; do
        print "show $key" | scutil | grep -q 'InterfaceName : utun' && return 0
    done
    return 1
}
vpn_up=0
tunnel_up && vpn_up=1
note "VPN tunnel" "$([[ $vpn_up == 1 ]] && echo "up: this network is not being tested" || echo none)"

# Trust sources configured on this Mac.
user_entries="$(json 'import json,sys; c=json.load(open(sys.argv[1])); print(len(c.get("dnsTrustedNetworks") or []))' "$config")"
managed_entries=0
if [[ -r "/Library/Managed Preferences/io.github.srps.Conduit.plist" ]]; then
    managed_entries="$(plutil -extract TrustedNetworks raw "/Library/Managed Preferences/io.github.srps.Conduit.plist" 2>/dev/null || echo 0)"
fi
cisco_tnd=0
for f in /opt/cisco/secureclient/vpn/profile/*.xml(N) /opt/cisco/anyconnect/profile/*.xml(N); do
    grep -qE '<Trusted(DNSDomains|DNSServers|HttpsServerList)>' "$f" && (( cisco_tnd++ ))
done
note "Trust sources" "user entries $user_entries, managed entries $managed_entries, Cisco TND profiles $cisco_tnd"

# Which user entries match the live fingerprint, by the decision 0058 rule (servers a subset, a domain shared).
user_match="$(json '
import json, sys
c = json.load(open(sys.argv[1]))
servers = set(filter(None, sys.argv[2].split()))
domains = set(filter(None, sys.argv[3].split()))
def dmatch(pattern):
    if pattern.startswith("*."):
        return any(d.endswith(pattern[1:]) or d == pattern[2:] for d in domains)
    return pattern in domains
for e in c.get("dnsTrustedNetworks") or []:
    if not e.get("enabled", True): continue
    es, ed = set(e.get("dnsServers") or []), e.get("domains") or []
    if es and (not servers or not servers <= es): continue
    if ed and not any(dmatch(p) for p in ed): continue
    if not es and not ed: continue
    print(e.get("name", "unnamed")); break
' "$config" "${net_servers[*]}" "${net_domains[*]}")"
if [[ "$expect" == trusted ]]; then
    if [[ -n "$user_match" || "$managed_entries" != 0 || "$cisco_tnd" != 0 ]]; then
        # The entry's name defaults to the network's domain, so only the console line names it.
        if [[ -n "$user_match" ]]; then
            note "Fingerprint vs entries" "user entry '$user_match' matches" "a user entry matches"
        else
            note "Fingerprint vs entries" "no user entry matches; relying on managed, Cisco or a probe" "no user entry matches"
        fi
    else
        fail "Fingerprint vs entries" "no trust source: Settings > DNS > Trusted networks > Trust current network"
    fi
else
    [[ -z "$user_match" ]] && pass "Fingerprint vs entries" "no user entry matches, as expected" \
        || fail "Fingerprint vs entries" "user entry '$user_match' matches a network that should be untrusted" "a user entry matches"
fi

# ---------------------------------------------------------------- Live checks
echo "== Lookups and requests"
t0="$(date +%s)"

dns_status() { # <server> <port> <name> -> "STATUS COUNT"
    local out
    out="$(HOME=/var/empty dig +time=3 +tries=1 +noall +comments +answer -p "$2" "@$1" -q "$3" -t A 2>&1)"
    local st=timeout
    [[ "$out" =~ 'status: ([A-Z]+)' ]] && st="$match[1]"
    print "$st $(print -r -- "$out" | awk '!/^;/ && $4 == "A" { n++ } END { print n + 0 }')"
}

i=0
for h in $proxy_hosts; do
    (( i++ ))
    read -r st n <<<"$(dns_status 127.0.0.1 "$dns_port" "$h")"
    ns=skipped
    (( ${#net_servers} )) && ns="$(dns_status "$net_servers[1]" 53 "$h")"
    label="Proxy name $i via Conduit"
    if [[ "$expect" == trusted ]]; then
        [[ "$st" == NOERROR && "$n" -gt 0 ]] && pass "$label" "$h: $st, $n address(es); network DNS: $ns" "$st, $n address(es)" \
            || fail "$label" "$h: $st, $n address(es); network DNS alone: $ns" "$st, $n address(es); network DNS: ${ns%% *}"
    else
        note "$label" "$h: $st, $n address(es)" "$st, $n address(es)"
    fi
done
(( i )) || fail "Proxy names" "config.json names no enabled upstream and no PAC host"

if [[ -n "$pac_url" ]]; then
    code="$(curl -s -o /dev/null --noproxy '*' --max-time 10 -w '%{http_code}' "$pac_url" 2>/dev/null)"
    if [[ "$expect" == trusted ]]; then
        [[ "$code" == 200 ]] && pass "PAC file fetch" "HTTP $code" || fail "PAC file fetch" "HTTP ${code:-none} from $pac_url" "HTTP ${code:-none}"
    else
        note "PAC file fetch" "HTTP ${code:-none}"
    fi
fi

for url in https://www.apple.com/ https://www.google.com/generate_204; do
    code="$(curl -s -o /dev/null -x "http://127.0.0.1:$proxy_port" --max-time 15 -w '%{http_code}' "$url" 2>/dev/null)"
    label="Web via Conduit (${${url#https://}%%/*})"
    [[ "$code" == (2|3)<-> ]] && pass "$label" "HTTP $code" || fail "$label" "HTTP ${code:-none}"
done

# ---------------------------------------------------------------- Conduit's own account
echo "== Conduit events (waiting ${wait_seconds}s)"
sleep "$wait_seconds"
event_report="$(json '
import json, sys, collections
path, t0, expect = sys.argv[1], float(sys.argv[2]), sys.argv[3]
since, latest_change, recent = collections.Counter(), None, []
lines = []
# events.ndjson.1 holds the events before the oldest in events.ndjson.
for generation in (path + ".1", path):
    try:
        lines += open(generation, encoding="utf-8", errors="replace").readlines()
    except OSError:
        pass
lines = lines[-20000:]
for line in lines:
    try: e = json.loads(line)
    except ValueError: continue
    name, detail, ts = e.get("event", ""), e.get("detail", ""), e.get("timestamp", 0)
    fields = dict(p.split("=", 1) for p in detail.split() if "=" in p)
    if name == "dns.trusted_network_changed":
        latest_change = (ts, fields.get("network", "?"), fields.get("source", "?"))
    if ts < t0: continue
    if name == "dns.proxy_host_via_trusted_network": since["via_trusted:" + fields.get("outcome", "?")] += 1
    elif name == "dns.network_resolver_fallback" and fields.get("outcome") == "proxy_host": since["refused_proxy_host"] += 1
    elif name == "network.trust_probe": since["probe:" + fields.get("outcome", "?")] += 1
    elif name == "dns.trusted_network_suggested": since["suggested:" + fields.get("outcome", "?")] += 1
    elif name == "connectivity.reprobe_completed": since["reprobe_reachable:" + fields.get("reachable", "?")] += 1
match = latest_change[1] if latest_change else "no event yet"
source = latest_change[2] if latest_change else "-"
print(f"MATCH\t{match}\t{source}")
for k, v in sorted(since.items()): print(f"COUNT\t{k}\t{v}")
' "$events" "$t0" "$expect")"
matched="$(print -r -- "$event_report" | awk -F'\t' '$1=="MATCH"{print $2}')"
source="$(print -r -- "$event_report" | awk -F'\t' '$1=="MATCH"{print $3}')"
count() { print -r -- "$event_report" | awk -F'\t' -v k="$1" '$1=="COUNT" && $2==k {print $3}' | grep . || echo 0 }

answered="$(count via_trusted:answered)"; refused="$(count refused_proxy_host)"
counts="$(print -r -- "$event_report" | awk -F'\t' '$1=="COUNT"{printf "%s=%s ", $2, $3}')"
note "Event counts since start" "${counts:-none}"
if [[ "$expect" == trusted ]]; then
    [[ "$matched" != (none|"no event yet") ]] && pass "Trusted network matched" "entry '$matched' (source $source)" "source $source" \
        || fail "Trusted network matched" "latest dns.trusted_network_changed: $matched"
    [[ "$refused" == 0 ]] && pass "No item-8 refusals" "no outcome=proxy_host since start" \
        || fail "No item-8 refusals" "$refused refusal(s) since start: the trusted path did not take the credential hosts"
    (( answered > 0 )) && pass "Proxy names via trusted DNS" "$answered answered" \
        || note "Proxy names via trusted DNS" "no answered event since start (rate-limited to one per minute; a fresh one may be held)"
else
    [[ "$matched" == (none|"no event yet") ]] && pass "No trusted match" "latest: $matched" \
        || fail "No trusted match" "entry '$matched' matched on a network expected to be untrusted" "an entry matched"
    (( answered == 0 )) && pass "Network DNS not asked" "no dns.proxy_host_via_trusted_network since start" \
        || fail "Network DNS not asked" "$answered credential-host answer(s) came from an untrusted network's DNS"
fi

read -r cause upstream <<<"$(json '
import json, sys
s = json.load(open(sys.argv[1]))
print(s.get("directModeCause") or "none", (s.get("runtimeStatus") or {}).get("activeUpstream") or "?")
' "$snapshot")"
if [[ "$expect" == trusted ]]; then
    [[ "$upstream" != DIRECT ]] && pass "Routing mode" "upstream in use, direct cause: $cause" "upstream in use" \
        || fail "Routing mode" "direct mode ($cause): Conduit still thinks the proxies are unreachable" "direct mode ($cause)"
else
    note "Routing mode" "active upstream ${upstream:l}, direct cause $cause" "${${upstream:#DIRECT}:+upstream}${(M)upstream:#DIRECT} ($cause)"
fi

# ---------------------------------------------------------------- Report
# The VPN client can reconnect by itself while the checks run.
if (( ! vpn_up )) && tunnel_up; then
    vpn_up=1
    note "VPN tunnel at the end" "up: it connected while the checks ran"
fi
verdict=PASS
(( vpn_up )) && verdict="NOT TESTED"
(( ${#failures} )) && verdict=FAIL
{
    print "### Trusted network validation (#364): $verdict"
    print
    print "Expectation: \`$expect\`; Conduit $version; $(sw_vers -productVersion 2>/dev/null | sed 's/^/macOS /'); $(date -u +%Y-%m-%dT%H:%MZ)."
    print
    print "| Check | Result | Detail |"
    print "| --- | --- | --- |"
    print -l "${summary[@]}"
    (( ${#failures} )) && { print; print "Failed: ${(j:, :)failures}." }
    (( vpn_up )) && { print; print "A VPN tunnel was up, so this run does not test the network under it." }
} > "$report"
echo
echo "$verdict: ${#failures} failing check(s). Summary for #364 (no addresses or names): $report"
if (( vpn_up )); then
    echo "A VPN tunnel was up, so its DNS stood in for this network's and the checks above do not test this network."
    echo "Disconnect the VPN, keep it off for the whole run, and run this again."
fi
case "$verdict" in
    FAIL) exit 2 ;;
    "NOT TESTED") exit 3 ;;
esac
