#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# No network or installed app. Stubs append evidence while the command under test is running (#486).
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/validate-trusted-network.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/validate-stubs.XXXXXX")"
trap 'rm -rf "$work"' EXIT
stubs="$work/bin"
state="$work/state"
mkdir -p "$stubs" "$state"
export CONDUIT_STATE_DIR="$state" CALLS="$work/calls" LISTS="$work/lists"

stub() { { echo '#!/bin/zsh'; echo 'zmodload zsh/datetime'; cat; } >"$stubs/$1"; chmod +x "$stubs/$1"; }
stub scutil <<'SH'
read -r request
case "$request" in
    "show State:/Network/Global/IPv4") printf '  PrimaryInterface : en0\n  PrimaryService : HOME\n' ;;
    "show State:/Network/Service/HOME/DNS")
        if [[ "$CASE" == roam && -s "$CALLS" ]]; then DOMAIN=different.example; fi
        printf '  ServerAddresses : <array> {\n    0 : 192.0.2.1\n  }\n  DomainName : %s.\n' "$DOMAIN" ;;
    "list "*) echo x >>"$LISTS"
              echo '  subKey [0] = State:/Network/Service/HOME/IPv4'
              if [[ "$CASE" == (vpn|vpn-failed) || ( "$CASE" == late && $(wc -l <"$LISTS") -gt 1 ) ]]; then
                  echo '  subKey [1] = State:/Network/Service/VPN/IPv4'
              fi ;;
    "show State:/Network/Service/HOME/IPv4") echo '  InterfaceName : en0' ;;
    "show State:/Network/Service/VPN/IPv4") echo '  InterfaceName : utun7' ;;
esac
SH
stub pgrep <<<'exit 0'
stub plutil <<<'echo 0.8.1'
stub sw_vers <<<'echo fixture'
stub sleep <<<'exit 0'
stub dig <<'SH'
echo "dig $*" >>"$CALLS"
while [[ $# -gt 0 && $1 != -q ]]; do shift; done
name=$2
file="$CONDUIT_STATE_DIR/events.ndjson"
event() { printf '{"timestamp":%s,"event":"%s","detail":"%s"}\n' "$stamp" "$1" "$2" >>"$file"; }
stamp=$EPOCHREALTIME
kind=dns.network_resolver_fallback
outcome=proxy_host
if [[ $EXPECT == trusted ]]; then kind=dns.proxy_host_via_trusted_network; outcome=answered; fi
case "$CASE" in
    stale) stamp=1 ;;
    future) stamp=9999999999 ;;
    mixed) if [[ $name == pac.* ]]; then outcome=not_asked; fi ;;
    missing-pac) if [[ $name == pac.* ]]; then file=/dev/null; fi ;;
    changed) event dns.trusted_network_changed 'source=user network=Another' ;;
    malformed) echo '{broken' >>"$file" ;;
    unrelated) name=other.invalid ;;
    rotated) file="$file.1" ;;
    silent|not_asked|answered) kind=dns.proxy_host_via_trusted_network; outcome="$CASE" ;;
    fallback) outcome=silent ;;
    suppressed) event dns.trusted_network_suggested 'outcome=suppressed' ;;
    suggestion) event dns.trusted_network_suggested 'outcome=shown' ;;
    dig-failed) exit 9 ;;
esac
if [[ "$CASE" != (missing|empty|suppressed) ]]; then
    event "$kind" "name=$name network=Office servers=1 outcome=$outcome suppressed=0"
fi
echo ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1'
echo "$name. 60 IN A 192.0.2.3"
SH
stub curl <<'SH'
echo "curl $*" >>"$CALLS"
url="${@[-1]}"
host="${${url#https://}%%/*}"
if [[ $host != pac.corp.example && $CASE != no-audit ]]; then
    target="$host:443"
    stamp=$EPOCHREALTIME
    route="proxy.corp.example:8080"
    method=',"authMethod":"Negotiate"'
    case "$CASE" in
        direct) route=DIRECT; method='' ;;
        # A proposed upstream can survive PAC fallback to DIRECT and still say success (#434).
        provisional) if [[ $host == www.google.com ]]; then method=''; fi ;;
        no-sign-in) method=',"authMethod":"none"' ;;
        wrong-target) target=example.invalid:443 ;;
        old-audit) stamp=1 ;;
    esac
    row="{\"timestamp\":$stamp,\"scheme\":\"connect\",\"target\":\"$target\",\"chosenUpstream\":\"$route\"$method,\"outcome\":{\"kind\":\"success\"}}"
    echo "$row" >>"$CONDUIT_STATE_DIR/audit.ndjson"
    if [[ $CASE == ambiguous ]]; then echo "$row" >>"$CONDUIT_STATE_DIR/audit.ndjson"; fi
fi
printf 200
if [[ "$CASE" == (partial|vpn-failed) || ( "$CASE" == pac-error && $host == pac.corp.example ) ]]; then exit 18; fi
exit 0
SH

export PATH="$stubs:$PATH"
check() { # case, expectation, verdict, optional domain, pattern
    export CASE="$1" EXPECT="$2" DOMAIN="${4:-Office.Corp.Example}"
    local want="$3" pattern="${5:-*.corp.example}" status=0 rc=0 output report="$work/report.md"
    local match='' audit=true route='proxy.corp.example:8080' cause=none name_count=2
    set -- --expect "$EXPECT" --wait 1
    if [ "$CASE" = indexed ]; then set -- "$@" --name-index 2; name_count=1; fi
    case "$want" in
        FAIL) status=2 ;;
        "NOT TESTED") status=3 ;;
    esac
    : >"$CALLS"; : >"$LISTS"
    rm -f "$report" "$state"/events.ndjson* "$state"/audit.ndjson*
    if [ "$EXPECT" = trusted ]; then
        match=',"matchedID":"entry","matchedSource":"user"'
    else
        route=DIRECT; cause=vpnDisconnected
    fi
    if [ "$CASE" = audit-off ]; then audit=false; fi
    if [ "$CASE" = blank-upstream ]; then route=''; fi
    if [ "$CASE" = report ]; then report="$work/no-parent/report.md"; fi
    if [ "$CASE" = empty ]; then : >"$state/events.ndjson"; fi
    cat >"$state/config.json" <<JSON
{"dnsTrustedNetworks":[{"id":"entry","name":"Office","domains":["$pattern"],"dnsServers":["192.0.2.1"]}],
 "upstreams":[{"host":"proxy.corp.example"}],"pacRoutingEnabled":true,"pacURL":"https://pac.corp.example/file",
 "auditLogEnabled":$audit}
JSON
    cat >"$state/snapshot.json" <<JSON
{"runtimeStatus":{"state":"running","activeUpstream":"$route"},"directModeCause":"$cause",
 "bindings":{"proxyPort":3128,"dnsPort":5053},
 "networkTrust":{"network":{"servers":["192.0.2.1"],"domains":["$DOMAIN"]}$match}}
JSON
    if [ "$CASE" = empty-snapshot ]; then echo '{}' >"$state/snapshot.json"; fi
    output="$(zsh "$script" "$@" --report "$report" 2>&1)" || rc=$?
    if [ "$rc" != "$status" ] || ! grep -q "^$want: " <<<"$output" ||
       { [ "$CASE" != report ] && ! grep -q "(#364): $want\$" "$report"; }; then
        echo "FAIL $CASE/$EXPECT expected $want ($status), got exit $rc. Fix the evidence and verdict rules in validate-trusted-network.sh (#486, decision 0061)." >&2
        echo "$output" >&2
        exit 1
    fi
    if [ "$CASE" != report ] && grep -Eiq 'corp\.example|192\.0\.2\.|Office|proxy\.corp' "$report"; then
        echo "FAIL $CASE exposed a private name or address in the shareable report (#486)." >&2; exit 1
    fi
    if [ "$EXPECT" = untrusted ] && { grep '^dig ' "$CALLS" | grep -qv '@127\.0\.0\.1 ' ||
        grep '^curl ' "$CALLS" | grep -qv -- '--noproxy  -x http://127\.0\.0\.1:3128 '; }; then
        echo "FAIL $CASE sent a direct query or allowed a proxy bypass. Keep untrusted probes on loopback (#486)." >&2; exit 1
    fi
    if [ "$want" = PASS ] && { [ "$(grep -c '^dig ' "$CALLS")" != "$name_count" ] || [ "$(grep -c '^curl .* -x ' "$CALLS")" != 2 ]; }; then
        echo "FAIL $CASE skipped a credential name or web transfer. Exercise both before passing (#486)." >&2; exit 1
    fi
    if [ "$CASE" = indexed ] && { ! grep -q 'index 2 only' "$report" || ! grep -q ' -q pac.corp.example ' "$CALLS"; }; then
        echo "FAIL --name-index must select and disclose the same name when the event gate limits coverage (#486)." >&2; exit 1
    fi
    if [ "$CASE" = suggestion ] && ! grep -q "Suggestion probes" "$report"; then
        echo "FAIL distinguish the app's permitted suggestion probe from credential DNS (decision 0058 item 11)." >&2; exit 1
    fi
    echo "ok $CASE/$EXPECT $want"
}

# TrustedNetwork.domain: a star-dot needs another label. A leading star alone can match inside one.
check apex untrusted PASS Corp.Example
check child trusted PASS
check no-sign-in trusted PASS
check provisional trusted "NOT TESTED"
check same-label trusted PASS EvilCORP.example '*corp.example'
check literal trusted PASS CORP.EXAMPLE corp.example
check wrong-suffix trusted FAIL Other.Example
for case_name in empty missing stale future unrelated missing-pac mixed suppressed not_asked vpn late; do
    check "$case_name" untrusted "NOT TESTED" home.example
done
for case_name in silent answered fallback dig-failed changed malformed roam vpn-failed partial empty-snapshot report; do
    check "$case_name" untrusted FAIL home.example
done
check rotated untrusted PASS home.example
check indexed untrusted PASS home.example
check indexed trusted PASS
check suggestion untrusted PASS home.example
for case_name in missing mixed missing-pac not_asked audit-off no-audit ambiguous wrong-target old-audit; do
    check "$case_name" trusted "NOT TESTED"
done
for case_name in silent partial pac-error direct blank-upstream empty-snapshot; do
    check "$case_name" trusted FAIL
done
