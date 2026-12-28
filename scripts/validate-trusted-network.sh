#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Validate trusted networks on a Mac running Conduit (#364, decisions 0058 and 0061).
# Usage: ./scripts/validate-trusted-network.sh [--expect trusted|untrusted] [--name-index N] [--wait SECONDS] [--report FILE]
#   --expect trusted    (default) Check credential DNS, the PAC fetch if enabled and upstream web transfers.
#                       Turn on connection auditing at startup. Each transfer needs an upstream handshake record.
#   --expect untrusted  Check for a current policy refusal. Only ask Conduit for credential names.
#                       A separate trust suggestion probe by the app is reported independently.
#   --name-index N      Check one name when event reporting is rate limited. Names are the first three enabled
#                       upstream hosts, then the PAC host, with duplicates removed. Numbering starts at 1.
#   --wait SECONDS      How long to wait for Conduit's evidence after the checks (default 5).
#   --report FILE       Summary path (default under $TMPDIR). The report omits private names and addresses.
# CONDUIT_STATE_DIR overrides ~/Library/Application Support/Conduit. Keep the VPN off throughout the run.
# Exit 0 for PASS, 2 for FAIL, 3 for NOT TESTED (VPN or incomplete evidence), 64 for a usage error.
# A cached answer or the one-minute event limit can leave no current evidence. Retry after the limit.
emulate -L zsh
setopt pipefail
zmodload zsh/datetime || exit 2

expect=trusted
wait_seconds=5
name_index=0
report=""
while (( $# )); do
    case "$1" in
        --expect) [[ "${2:-}" == (trusted|untrusted) ]] || { echo "--expect takes trusted or untrusted" >&2; exit 64 }
                  expect="$2"; shift 2 ;;
        --name-index) [[ "${2:-}" == <1-4> ]] || { echo "--name-index takes 1 to 4" >&2; exit 64 }
                      name_index="$2"; shift 2 ;;
        --wait) [[ "${2:-}" == <1-120> ]] || { echo "--wait takes 1 to 120 seconds" >&2; exit 64 }
                wait_seconds="$2"; shift 2 ;;
        --report) [[ -n "${2:-}" && "$2" != -* ]] || { echo "--report needs a file" >&2; exit 64 }; report="$2"; shift 2 ;;
        -h|--help) sed -n '3,/^emulate/{ /^#/s/^# \{0,1\}//p; }' "$0"; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 64 ;;
    esac
done

state_dir="${CONDUIT_STATE_DIR:-$HOME/Library/Application Support/Conduit}"
[[ -n "$report" ]] || report="${TMPDIR:-/tmp}/conduit-trusted-network-$(date +%Y%m%d-%H%M%S).md"
reader="${0:A:h}/trusted-network-evidence.py"
typeset -a summary windows
failures=0
incomplete=0

record() {
    printf '%-7s %-32s %s\n' "${1:u}" "$2" "$3"
    summary+=("| $2 | $1 | $3 |")
    case "$1" in
        fail) (( ++failures )) ;;
        unknown) (( ++incomplete )) ;;
    esac
}

# Query the same primary service as PushedResolver. Check again at the end so a roam cannot mix networks.
fingerprint() {
    local service dns
    service="$(print 'show State:/Network/Global/IPv4' | scutil | awk '/PrimaryService/ {print $3}')" || return 1
    [[ -n "$service" ]] || return 1
    dns="$(print "show State:/Network/Service/$service/DNS" | scutil)" || return 1
    servers="$(print -r -- "$dns" | awk '/ServerAddresses/ {f=1; next} f && /}/ {f=0} f && /: / {print $NF}')"
    domains="$(print -r -- "$dns" | awk '/DomainName/ {print $3} /SearchDomains/ {f=1; next} f && /}/ {f=0} f && /: / {print $NF}')"
    [[ -n "$servers" ]]
}

check_vpn() {
    local keys key info
    keys="$(print 'list State:/Network/Service/[^/]+/IPv4' | scutil | awk '/State:\/Network\/Service\// {print $NF}')"
    if [[ -z "$keys" ]]; then
        record unknown "VPN tunnel" "cannot determine tunnel state"
        return
    fi
    for key in ${(f)keys}; do
        info="$(print "show $key" | scutil)" || { record unknown "VPN tunnel" "service read failed"; return }
        if [[ "$info" == *"InterfaceName : utun"<->* ]]; then
            record unknown "VPN tunnel" "disconnect the VPN and repeat the entire check"
            return
        fi
    done
}

read_state() {
    python3 -I "$reader" "$1" "$state_dir" "$expect" "$servers" "$domains" "$name_index" "${@:2}"
}

check_name() {
    local out st=timeout answers
    if ! out="$(HOME=/var/empty dig +time=3 +tries=1 +noall +comments +answer -p "$dns_port" @127.0.0.1 -q "$1" -t A 2>&1)"; then
        record fail "Credential name $2" "the local DNS query did not complete"
        return
    fi
    [[ "$out" =~ 'status: ([A-Z]+)' ]] && st="$match[1]"
    answers="$(print -r -- "$out" | awk '!/^;/ && $4 == "A" { n++ } END { print n + 0 }')"
    if [[ "$expect" == untrusted ]]; then
        record note "Credential name $2" "$st, $answers address(es)"
    elif [[ "$st" == NOERROR && "$answers" -gt 0 ]]; then
        record pass "Credential name $2" "$answers address(es)"
    else
        record fail "Credential name $2" "$st, $answers address(es)"
    fi
}

transfer() {
    local label="$1" url="$2" code
    shift 2
    # Ignore .curlrc and explicitly override NO_PROXY for requests through Conduit.
    if ! code="$(curl -q -s -o /dev/null --max-time 15 -w '%{http_code}' "$@" -- "$url" 2>/dev/null)"; then
        record fail "$label" "transfer did not complete"
    elif [[ "$code" == 200 || ( "$label" != "PAC file fetch" && "$code" == [23][0-9][0-9] ) ]]; then
        record pass "$label" "HTTP $code"
    else
        record fail "$label" "unexpected HTTP status"
    fi
}

validate() {
    local initial_servers initial_domains plan current t0 begin url host rows kind label detail proxy_port dns_port source pac_url
    local -a fields names
    pgrep -qx Conduit || { record fail "Conduit running" "start Conduit and run this again"; return }
    check_vpn
    fingerprint || { record fail "Network fingerprint" "cannot read primary DNS"; return }
    initial_servers="$servers"
    initial_domains="$domains"
    plan="$(read_state plan)" || { record fail "Network and state" "no usable current configuration, fingerprint or bindings"; return }
    fields=("${(@f)plan}")
    read -r proxy_port dns_port source <<<"$fields[1]"
    pac_url="$fields[2]"
    names=("${fields[@]:2}")
    record pass "Network fingerprint" "matches the running snapshot, trust source $source"
    if (( name_index )); then record note "DNS scope" "credential name index $name_index only"; fi
    t0="$EPOCHREALTIME"
    local i=0
    for host in "$names[@]"; do
        check_name "$host" "$((++i))"
    done
    if [[ "$expect" == trusted && "$pac_url" != "-" ]]; then
        transfer "PAC file fetch" "$pac_url" --noproxy '*'
    fi
    for url in https://www.apple.com/ https://www.google.com/generate_204; do
        host="${${url#https://}%%/*}"
        begin="$EPOCHREALTIME"
        transfer "Web via Conduit ($host)" "$url" --noproxy '' -x "http://127.0.0.1:$proxy_port"
        windows+=("$host $begin $EPOCHREALTIME")
    done

    sleep "$wait_seconds"
    check_vpn
    if ! fingerprint || [[ "$initial_servers" != "$servers" || "$initial_domains" != "$domains" ]] ||
       ! current="$(read_state plan)" || [[ "$plan" != "$current" ]]; then
        record fail "Network and state" "network, bindings or configuration changed during the check"
        return
    fi
    if ! rows="$(read_state evidence "$t0" "$windows[@]")"; then
        record fail "Conduit evidence" "cannot read the current snapshot, DNS events or connection audit"
        return
    fi
    while IFS=$'\t' read -r kind label detail; do
        record "$kind" "$label" "$detail"
    done <<<"$rows"
}

validate
verdict=PASS
(( incomplete )) && verdict="NOT TESTED"
(( failures )) && verdict=FAIL
version="$(plutil -extract CFBundleShortVersionString raw /Applications/Conduit.app/Contents/Info.plist 2>/dev/null || echo unknown)"
if ! printf '%s\n' "### Trusted network validation (#364): $verdict" "" \
    "Expectation $expect, Conduit $version, macOS $(sw_vers -productVersion), $(date -u +%Y-%m-%dT%H:%MZ)." "" \
    "| Check | Result | Detail |" "| --- | --- | --- |" "$summary[@]" > "$report"; then
    echo "FAIL: cannot write the report to $report" >&2
    exit 2
fi
echo "$verdict: $failures failing check(s), $incomplete inconclusive. Summary for #364: $report"
case "$verdict" in
    FAIL) exit 2 ;;
    "NOT TESTED") exit 3 ;;
    PASS) exit 0 ;;
esac
