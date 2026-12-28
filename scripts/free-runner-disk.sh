#!/usr/bin/env bash
# Free disk on a GitHub-hosted Ubuntu runner for a model check whose tlx budget
# spills to disk (formal/vpn-detection/check.py, `Budget.disk_gib`). Only remove
# unused SDKs if space is tight. Print the free space before and after cleanup.
# check.py's preflight then fails the run at once if it is still too small.
# Only for CI: it refuses to run anywhere but a GitHub Actions Linux runner.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "$(uname -s)" != Linux ]; then
  echo "free-runner-disk.sh: only for a GitHub Actions Linux runner" >&2
  exit 2
fi
df -h /
# On roomy runners removing the SDKs can cost two minutes with no benefit.
# Check the same filesystem and full-tier budget as check.py's preflight.
decision="$(cd "$(dirname "$0")/../formal/vpn-detection" &&
  python3 -c 'import check; print("skip" if check.combined_disk_ready() else "clean")')"
case "$decision" in
  skip) echo "The combined model already has room for its spill files and tools. Skipping SDK removal."; exit 0 ;;
  clean) ;;
  *) echo "Unexpected disk decision in free-runner-disk.sh. Check the combined budget in check.py before removing runner SDKs (decision 0057)." >&2; exit 1 ;;
esac
sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /usr/local/.ghcup \
  /opt/hostedtoolcache/CodeQL /usr/local/share/boost /usr/share/swift
df -h /
