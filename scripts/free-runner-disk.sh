#!/usr/bin/env bash
# Free disk on a GitHub-hosted Ubuntu runner for a model check whose tlx budget
# spills to disk (formal/vpn-detection/check.py, `Budget.disk_gib`). It removes
# SDKs no Conduit job on Linux uses and prints the free space before and after;
# check.py's preflight then fails the run at once if it is still too small.
# Only for CI: it refuses to run anywhere but a GitHub Actions Linux runner.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "$(uname -s)" != Linux ]; then
  echo "free-runner-disk.sh: only for a GitHub Actions Linux runner" >&2
  exit 2
fi
df -h /
sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /usr/local/.ghcup \
  /opt/hostedtoolcache/CodeQL /usr/local/share/boost /usr/share/swift
df -h /
