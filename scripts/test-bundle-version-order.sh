#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# The bundle versions bundle-app.sh writes, ordered by the Sparkle comparator
# the updater links: a local build is offered the published release of its
# own VERSION and nothing older, a build past that release's tag is not
# offered it, and a local build of an unreleased VERSION is never offered the
# last release. Builds ConduitUpdater for Sparkle.framework.
#
#   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer scripts/test-bundle-version-order.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$ROOT_DIR"
xcrun swift build --product ConduitUpdater >/dev/null
BIN="$(xcrun swift build --show-bin-path)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bundle-version-order.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The suffix bundle-app.sh appends to a build that is not the published package.
suffix="$(sed -n 's/^    BUNDLE_VERSION="\${APP_VERSION}\([A-Za-z]*\)"$/\1/p' bundle-app.sh)"
if [ -z "$suffix" ]; then
    echo "FAIL  no BUNDLE_VERSION=\"\${APP_VERSION}<letters>\" line in bundle-app.sh; update this test with the new scheme" >&2
    exit 1
fi

cat > "$WORK/order.swift" <<'SWIFT'
import Foundation
import Sparkle

// Arguments: triples of <older> <newer> <label>; a label starting "not " expects the opposite.
let args = Array(CommandLine.arguments.dropFirst())
let comparator = SUStandardVersionComparator.default
var failures = 0
for i in stride(from: 0, to: args.count, by: 3) {
    let (older, newer, label) = (args[i], args[i + 1], args[i + 2])
    let below = comparator.compareVersion(older, toVersion: newer) == .orderedAscending
    if below != label.hasPrefix("not ") {
        print("ok    \(label): \(older) \(below ? "<" : ">=") \(newer)")
    } else {
        print("FAIL  \(label): Sparkle orders \(older) \(below ? "below" : "not below") \(newer)")
        failures += 1
    }
}
exit(failures == 0 ? 0 : 1)
SWIFT
xcrun swiftc -F "$BIN" -framework Sparkle -Xlinker -rpath -Xlinker "$BIN" "$WORK/order.swift" -o "$WORK/order"

version="$(cat VERSION)"
IFS=. read -r major minor patch <<<"$version"
next="$major.$minor.$((patch + 1))"
cases=("$version$suffix" "$version" "a local build is offered the release of its own VERSION")
if [ "$patch" -gt 0 ]; then
    cases+=("$major.$minor.$((patch - 1))" "$version$suffix" "a local build is not offered an earlier patch release")
fi
if [ "$minor" -gt 0 ]; then
    cases+=("$major.$((minor - 1)).99" "$version$suffix" "a local build is not offered an earlier minor release")
fi
if [ "$major" -gt 0 ]; then
    cases+=("$((major - 1)).99.99" "$version$suffix" "a local build is not offered an earlier major release")
fi

if ! "$WORK/order" "${cases[@]}" \
    "$version" "$next$suffix" "a local build of an unreleased VERSION is not offered the last release" \
    "$next$suffix" "$next" "that build is offered its own release once published" \
    "$version" "$next" "releases keep their order" \
    "$version-$suffix" "$version" "not below with a dash: Sparkle drops everything from a '-' on" \
    "$version.0" "$version" "not offered: a build at the release tag equals that release" \
    "$version" "$version.1" "a build past the release tag is not offered that release" \
    "$version.9" "$version.10" "builds past the tag order by commit count" \
    "$version.999" "$next" "a build past the release tag is offered the next release" \
    "$version.999" "$next$suffix" "a build of the next VERSION orders above one past the last tag"; then
    echo "" >&2
    echo "Sparkle compares CFBundleVersion with the feed's sparkle:version. bundle-app.sh gives a build whose history" >&2
    echo "contains the v<VERSION> tag VERSION.<commits since the tag>, so it is never offered the release it holds," >&2
    echo "and any other build except the published package VERSION plus '$suffix', so it is offered the published" >&2
    echo "release of the same VERSION. Choose a scheme Sparkle orders as above: letters straight after the last number." >&2
    exit 1
fi
echo "all bundle version order checks passed"
