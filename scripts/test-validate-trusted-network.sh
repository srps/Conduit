#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Runs validate-trusted-network.sh against stubbed system tools and a scratch state directory, one VPN state per case,
# and checks the verdict and exit status. A run with a VPN up must never report PASS: on 2026-12-26 one did, and it had
# tested the tunnel's DNS and not the network's (decision 0061's evidence).
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/validate-trusted-network.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/validate-stubs.XXXXXX")"
trap 'rm -rf "$work"' EXIT
stubs="$work/bin"; state="$work/state"
mkdir -p "$stubs" "$state"
export FAKE_LISTS="$work/lists"

stub() { { echo '#!/bin/bash'; cat; } >"$stubs/$1"; chmod +x "$stubs/$1"; }
# FAKE_VPN: off, on, or late (up only from the second time the services are listed).
stub scutil <<'SH'
read -r request
case "$request" in
    "show State:/Network/Global/IPv4") printf '  PrimaryInterface : en0\n  PrimaryService : HOME\n' ;;
    "show State:/Network/Service/HOME/DNS") printf '  ServerAddresses : <array> {\n    0 : 192.0.2.1\n  }\n' ;;
    "list "*) echo x >>"$FAKE_LISTS"
              echo '  subKey [0] = State:/Network/Service/HOME/IPv4'
              if [ "$FAKE_VPN" = on ] || { [ "$FAKE_VPN" = late ] && [ "$(wc -l <"$FAKE_LISTS")" -gt 1 ]; }; then
                  echo '  subKey [1] = State:/Network/Service/VPN/IPv4'
              fi ;;
    "show State:/Network/Service/HOME/IPv4") echo '  InterfaceName : en0' ;;
    "show State:/Network/Service/VPN/IPv4") echo '  InterfaceName : utun7' ;;
esac
SH
stub pgrep <<<'exit 0'
stub dig <<<'echo ";; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1"'
stub curl <<<'printf %s "$FAKE_HTTP"'

echo '{"dnsTrustedNetworks": [], "upstreams": [{"host": "proxy.example.com"}]}' >"$state/config.json"
echo '{}' >"$state/snapshot.json"
: >"$state/events.ndjson"

failures=0
check() { # <label> <vpn> <http> <want exit> <want verdict>
    local rc=0 out
    : >"$FAKE_LISTS"
    out="$(PATH="$stubs:$PATH" CONDUIT_STATE_DIR="$state" FAKE_VPN="$2" FAKE_HTTP="$3" \
        zsh "$script" --expect untrusted --wait 1 --report "$work/report.md" 2>&1)" || rc=$?
    if [ "$rc" -eq "$4" ] && grep -q "^$5: " <<<"$out" && grep -q "(#364): $5\$" "$work/report.md"; then
        echo "ok    $1"
    else
        echo "FAIL  $1: expected exit $4 and verdict '$5', got exit $rc:"
        sed 's/^/      /' <<<"$out"
        failures=$((failures + 1))
    fi
}
check "no VPN and every check holds: PASS" off 200 0 "PASS"
check "a VPN up from the start is not a pass" on 200 3 "NOT TESTED"
check "a VPN that connects during the run is not a pass" late 200 3 "NOT TESTED"
check "a failed check without a VPN: FAIL" off 000 2 "FAIL"
check "a failed check outranks NOT TESTED" on 000 2 "FAIL"

if [ "$failures" -ne 0 ]; then
    echo "$failures failure(s). A run with a VPN up tests the tunnel's DNS, so scripts/validate-trusted-network.sh must" >&2
    echo "report NOT TESTED (exit 3), or FAIL (exit 2) when a check fails, and PASS only without a VPN (decision 0061)." >&2
    exit 1
fi
echo "all trusted-network validation checks passed"
