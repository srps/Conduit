#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Conduit"
APP_VERSION="$(cat "$SCRIPT_DIR/VERSION")"
if [[ ! "$APP_VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
    echo "VERSION must contain a version such as 0.3.4." >&2
    exit 1
fi
BUNDLE_ID="io.github.srps.Conduit"
# `--dev` (#23) builds Conduit Dev.app beside the installed app: its own
# identifiers and name, ad-hoc signed, and the debug composition over a fake
# machine (DevLaunch.swift). The executable keeps the name Conduit.
DEV_BUNDLE_ID="io.github.srps.Conduit.dev"
DEV_DISPLAY_NAME="Conduit Dev"
APP_DIR="$SCRIPT_DIR/$APP_NAME.app"
INSTALL_DIR="/Applications/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"
MACOS="$CONTENTS/MacOS"
HELPERS="$CONTENTS/Library/LaunchServices"
UPDATER_NAME="Conduit Updater"
# The update feed (#111): each published release attaches its own
# appcast.xml, and "latest" resolves to the newest published one.
FEED_URL="https://github.com/srps/Conduit/releases/latest/download/appcast.xml"

ARCH="$(uname -m)"
BUILD_CONFIG="debug"
INSTALL=false
SHARE=false
DEV=false
RELEASE=false
PUBLISHED=false
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=true ;;
        --release) BUILD_CONFIG="release"; RELEASE=true ;;
        --share) SHARE=true ;;
        --dev) DEV=true ;;
        --published) PUBLISHED=true ;;
        *) echo "Unknown argument: $arg" >&2; exit 1 ;;
    esac
done

# Refused before anything is built, signed or installed. A dev bundle is a
# local test build; the other three make or install the app that ships.
if $DEV && ($INSTALL || $SHARE || $RELEASE); then
    echo "--dev builds $DEV_DISPLAY_NAME.app for local testing; it cannot be combined with --install, --share or --release." >&2
    exit 1
fi

if $PUBLISHED && ! $SHARE; then
    echo "--published marks the package scripts/package-release.sh publishes; it needs --share." >&2
    exit 1
fi
# The updater (Sparkle) compares CFBundleVersion. Only the published package
# carries VERSION itself. A build whose history contains the v<VERSION> tag
# already holds that release, so it gets VERSION.<commits since the tag>,
# which Sparkle orders above it and below the next release. Any other build
# appends a letter suffix, which Sparkle orders below the release of the same
# VERSION and above every earlier one, so it is offered its own version's
# release. Not '-': Sparkle ignores everything from a '-' on, so "0.7.0-local"
# equals 0.7.0 (scripts/test-bundle-version-order.sh).
RELEASE_TAG="v$APP_VERSION"
if $PUBLISHED; then
    BUNDLE_VERSION="$APP_VERSION"
elif git -C "$SCRIPT_DIR" merge-base --is-ancestor "$RELEASE_TAG^{commit}" HEAD 2>/dev/null; then
    BUNDLE_VERSION="$APP_VERSION.$(git -C "$SCRIPT_DIR" rev-list --count "$RELEASE_TAG..HEAD")"
else
    BUNDLE_VERSION="${APP_VERSION}local"
fi

if $SHARE; then
    if $INSTALL; then
        echo "--share cannot be combined with --install." >&2
        exit 1
    fi
    BUILD_CONFIG="release"
    APP_DIR="$SCRIPT_DIR/.build/share/$APP_NAME.app"
    CONTENTS="$APP_DIR/Contents"
    MACOS="$CONTENTS/MacOS"
    HELPERS="$CONTENTS/Library/LaunchServices"
fi
DISPLAY_NAME="$APP_NAME"
if $DEV; then
    BUNDLE_ID="$DEV_BUNDLE_ID"
    DISPLAY_NAME="$DEV_DISPLAY_NAME"
    APP_DIR="$SCRIPT_DIR/$DEV_DISPLAY_NAME.app"
    CONTENTS="$APP_DIR/Contents"
    MACOS="$CONTENTS/MacOS"
    HELPERS="$CONTENTS/Library/LaunchServices"
fi
# After the mode: the updater's identifier follows the app's, so a dev bundle
# has its own.
UPDATER_ID="$BUNDLE_ID.Updater"
UPDATER_APP="$CONTENTS/Helpers/$UPDATER_NAME.app"

echo "Building ($BUILD_CONFIG, $ARCH)..."
cd "$SCRIPT_DIR"
# Do not set SWIFTCI_USE_LOCAL_DEPS here. That flag makes swift-nio depend on
# sibling path checkouts (../swift-atomics, etc.), which SPM treats as
# unstable and rejects when the root package uses a versioned swift-nio dep.
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
swift build --disable-sandbox -c "$BUILD_CONFIG"

# Ask SwiftPM where it put the products rather than assuming
# `.build/<arch>-apple-macosx/<config>`. Xcode 27's build system writes to
# `.build/out/Products/<Config>` and leaves the old directory untouched, so
# the assumed path kept a binary from 2026-09-06 that every install since
# shipped, helper included, while the build above succeeded.
BUILD_DIR="$(swift build --disable-sandbox -c "$BUILD_CONFIG" --show-bin-path)"
for product in "$APP_NAME" ConduitHelper pm-dns ConduitUpdater; do
    if [[ ! -x "$BUILD_DIR/$product" ]]; then
        echo "Built product missing: $BUILD_DIR/$product" >&2
        exit 1
    fi
done
if [[ ! -d "$BUILD_DIR/Sparkle.framework" ]]; then
    echo "Built product missing: $BUILD_DIR/Sparkle.framework" >&2
    exit 1
fi
echo "Products: $BUILD_DIR"

echo "Creating app bundle..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS" "$CONTENTS/Resources" "$HELPERS"

cp "$BUILD_DIR/$APP_NAME" "$MACOS/$APP_NAME"
cp "$BUILD_DIR/ConduitHelper" "$HELPERS/$BUNDLE_ID.Helper"
cp "$BUILD_DIR/pm-dns" "$MACOS/pm-dns"

# The updater (#111): Sparkle runs in this nested app, never in Conduit; see
# UpdaterContract.swift and Resources/ConduitUpdater.entitlements.
mkdir -p "$UPDATER_APP/Contents/MacOS" "$UPDATER_APP/Contents/Frameworks"
cp "$BUILD_DIR/ConduitUpdater" "$UPDATER_APP/Contents/MacOS/$UPDATER_NAME"
ditto "$BUILD_DIR/Sparkle.framework" "$UPDATER_APP/Contents/Frameworks/Sparkle.framework"
# The XPC services are for sandboxed hosts; the updater is not sandboxed.
rm -rf "$UPDATER_APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" \
    "$UPDATER_APP/Contents/Frameworks/Sparkle.framework/XPCServices"
cat > "$UPDATER_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>$UPDATER_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$UPDATER_ID</string>
    <key>CFBundleName</key>
    <string>$UPDATER_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>$BUNDLE_VERSION</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

# Without the public update key (scripts/create-release-identity.sh) the app
# reports updates as unavailable rather than trusting an unsigned feed. A dev
# bundle never gets a feed: its updater refuses a host without one, so nothing
# can hand off to the production feed from a dev instance (#23).
SPARKLE_KEYS=""
if [ -f "$SCRIPT_DIR/Resources/sparkle-public-ed-key" ] && ! $DEV; then
    SPARKLE_PUBLIC_KEY="$(tr -d '[:space:]' < "$SCRIPT_DIR/Resources/sparkle-public-ed-key")"
    SPARKLE_KEYS="    <key>SUFeedURL</key>
    <string>$FEED_URL</string>
    <key>SUPublicEDKey</key>
    <string>$SPARKLE_PUBLIC_KEY</string>"
fi
# Only the production app is a candidate for a helper preflight (UpdatePreflight.swift).
PREFLIGHT_KEYS=""
if ! $DEV; then
    PREFLIGHT_KEYS="    <key>ConduitUpdatePreflightVersion</key>
    <integer>1</integer>"
fi
cp "$SCRIPT_DIR/install-helper.sh" "$CONTENTS/Resources/install-helper.sh"
chmod 755 "$CONTENTS/Resources/install-helper.sh"
cp "$SCRIPT_DIR/uninstall-helper.sh" "$CONTENTS/Resources/uninstall-helper.sh"
chmod 755 "$CONTENTS/Resources/uninstall-helper.sh"
# The published release certificate, next to install-helper.sh, which adds
# it to the helper's pin so a GitHub release update stays admitted.
if [ -f "$SCRIPT_DIR/Resources/release-signing.pem" ]; then
    cp "$SCRIPT_DIR/Resources/release-signing.pem" "$CONTENTS/Resources/release-signing.pem"
fi
echo -n "APPL????" > "$CONTENTS/PkgInfo"

if [ -f "$SCRIPT_DIR/Resources/AppIcon.icns" ]; then
    cp "$SCRIPT_DIR/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
fi

# Apache-2.0 and MIT both require their notices to travel with the binaries
# (#187). The check runs here, not only in CI, so every bundle — release,
# install or dev — compares the vendored texts with the checkouts it was
# built from.
python3 "$SCRIPT_DIR/scripts/check-third-party-notices.py" --require-checkouts "$SCRIPT_DIR"
cp "$SCRIPT_DIR/LICENSE" "$SCRIPT_DIR/NOTICE" "$CONTENTS/Resources/"
cp -R "$SCRIPT_DIR/Resources/ThirdPartyLicenses" "$CONTENTS/Resources/"
# Heimdal reads this name from the main bundle's Resources, for this process only (decision 0066).
cp "$SCRIPT_DIR/Resources/com.apple.Kerberos.plist" "$CONTENTS/Resources/"

# SwiftPM's generated Bundle.module accessor looks in the app's Resources.
# Ship dependency resources too (including NIO's privacy manifest), so the
# installed app never depends on a checkout or build directory.
for resource_bundle in "$BUILD_DIR"/*.bundle(N); do
    cp -R "$resource_bundle" "$CONTENTS/Resources/"
done

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleName</key>
    <string>$DISPLAY_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$DISPLAY_NAME</string>
$PREFLIGHT_KEYS
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>$BUNDLE_VERSION</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
$SPARKLE_KEYS
    <key>SUEnableAutomaticChecks</key>
    <false/>
    <key>SUAllowsAutomaticUpdates</key>
    <false/>
    <key>SUAutomaticallyUpdate</key>
    <false/>
    <key>SUVerifyUpdateBeforeExtraction</key>
    <true/>
</dict>
</plist>
PLIST

# The privileged helper admits only callers signed by the certificate
# install-helper.sh pinned (#46), so the app is signed with the local identity
# scripts/create-signing-identity.sh makes, and with the hardened runtime:
# without it, anyone running as you could start this signed app with
# DYLD_INSERT_LIBRARIES and speak to the helper through its signature.
# Ad-hoc remains the fallback so a fresh checkout still builds; such an app
# is refused by a helper that enforces the pin.
SIGNING_NAME="Conduit Local Signing"
SIGNING_HASH=""
# A dev bundle is ad-hoc and never needs the Keychain, so the personal identity
# is not even looked up: the lookup itself can prompt (#23).
if ! $DEV; then
    SIGNING_HASH="$(security find-identity -p codesigning 2>/dev/null \
        | awk -v name="\"$SIGNING_NAME\"" 'index($0, name) { print $2; exit }' || true)"
fi
RELEASE_IDENTITY="${CONDUIT_RELEASE_SIGNING_IDENTITY:-}"

# Inside out, never --deep: --deep would give every nested binary the app's
# options and drop the updater's entitlement. Identifiers are explicit, since
# left to itself codesign names "$BUNDLE_ID.Helper" "$BUNDLE_ID" (it drops
# what looks like an extension), and the caller pin admits that identifier.
sign_bundle() { # <identity> <hardened runtime: yes|no>
    local identity="$1" runtime="$2"
    local options=(--force --timestamp=none --sign "$identity")
    [ "$runtime" = yes ] && options+=(--options runtime)
    local sparkle="$UPDATER_APP/Contents/Frameworks/Sparkle.framework"
    # One codesign run per distinct option set: with the local identity each
    # run is one more keychain "Allow" prompt. Paths are signed in order.
    codesign "${options[@]}" "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle"
    codesign "${options[@]}" --identifier "$UPDATER_ID" \
        --entitlements "$SCRIPT_DIR/Resources/ConduitUpdater.entitlements" "$UPDATER_APP"
    codesign "${options[@]}" --identifier "$BUNDLE_ID.Helper" "$HELPERS/$BUNDLE_ID.Helper"
    codesign "${options[@]}" --identifier "$BUNDLE_ID.pm-dns" "$MACOS/pm-dns"
    codesign "${options[@]}" "$APP_DIR"
    codesign --verify --strict --deep "$APP_DIR"
}

if $DEV; then
    echo "Signing dev build ad-hoc, without the personal signing identity..."
    sign_bundle - no
elif $SHARE && [ -n "$RELEASE_IDENTITY" ]; then
    # Release CI (scripts/import-release-identity.sh): every published build
    # carries the one certificate helpers pin, with the hardened runtime the
    # helper requires.
    echo "Signing with \"Conduit Release Signing\" ($RELEASE_IDENTITY), hardened runtime..."
    sign_bundle "$RELEASE_IDENTITY" yes
elif $SHARE && [ -n "${CONDUIT_REQUIRE_RELEASE_SIGNING:-}" ]; then
    echo "CONDUIT_REQUIRE_RELEASE_SIGNING is set but CONDUIT_RELEASE_SIGNING_IDENTITY is not; refusing to publish an ad-hoc release." >&2
    exit 1
elif $SHARE; then
    # A local self-signed certificate is for helper identity pinning on the
    # builder's Mac. Shared test builds must not depend on that Mac's trust.
    echo "Signing shared test build ad-hoc..."
    sign_bundle - no
elif [ -n "$SIGNING_HASH" ]; then
    echo "Signing with \"$SIGNING_NAME\" ($SIGNING_HASH), hardened runtime..."
    sign_bundle "$SIGNING_HASH" yes
else
    echo "Signing ad-hoc..."
    sign_bundle - no
    echo "" >&2
    echo "WARNING: \"$SIGNING_NAME\" is not in your keychain, so this app is signed ad-hoc." >&2
    echo "WARNING: A helper installed with caller identity enforced will REFUSE it." >&2
    echo "WARNING: Run scripts/create-signing-identity.sh once, then rerun this script." >&2
    echo "" >&2
fi

echo ""
echo "Built: $APP_DIR"

if $SHARE; then
    SHARE_ZIP="$SCRIPT_DIR/.build/share/Conduit-$APP_VERSION-macOS26-$ARCH.zip"
    rm -f "$SHARE_ZIP"
    ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$SHARE_ZIP"
    echo "Shared test build: $SHARE_ZIP"
    echo "Requires macOS 26 or later, architecture $ARCH. Not notarized."
    if [ -z "$RELEASE_IDENTITY" ]; then
        echo "Signed ad-hoc: a helper that enforces a caller pin refuses it."
    fi
    exit 0
fi

if $INSTALL; then
    echo ""
    echo "Installing to /Applications..."
    osascript -e "tell application \"$APP_NAME\" to quit" 2>/dev/null || true
    for _ in {1..20}; do
        if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done
    if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
        echo "Existing $APP_NAME process is still running; terminating it before replacing the app bundle..."
        pkill -x "$APP_NAME" 2>/dev/null || true
        for _ in {1..30}; do
            if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then
                break
            fi
            sleep 0.1
        done
    fi
    if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
        echo "Could not terminate the running $APP_NAME process. Quit it from Activity Monitor and rerun this installer." >&2
        exit 1
    fi

    rm -rf "$INSTALL_DIR"
    cp -R "$APP_DIR" "$INSTALL_DIR"

    LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"
    if [ -x "$LSREGISTER" ]; then
        "$LSREGISTER" -f "$INSTALL_DIR"
    fi

    echo "Installed to $INSTALL_DIR"
    echo ""
    echo "You can now:"
    echo "  - Find it in Spotlight (Cmd+Space, type Conduit)"
    echo "  - Open from Launchpad or Finder > Applications"
    echo "  - Pin it to the Dock by right-clicking its Dock icon > Options > Keep in Dock"
    echo ""
    echo "To install the privileged helper (eliminates repeated admin prompts):"
    echo "  sudo ./install-helper.sh"
    echo ""
    echo "First launch: if macOS shows \"cannot verify the developer\", right-click the"
    echo "app > Open, then click Open in the dialog. This is only needed once."
elif $DEV; then
    echo ""
    echo "Dev instance, not installed. It runs over FakeMachine with scratch state (by default"
    echo "under \$TMPDIR/conduit-dev). Helper, credentials, updater, login items, resolver and VPN"
    echo "are fakes; notifications and network-path observation are real. Run it beside the installed app with:"
    echo "  open -n \"$APP_DIR\""
    echo "Dev flags follow --args, for example: --args --section dns --vpn utun4"
else
    echo ""
    echo "Bundled binaries:"
    echo "  Main app:  $MACOS/$APP_NAME"
    echo "  pm-dns:    $MACOS/pm-dns"
    echo "  Helper:    $HELPERS/$BUNDLE_ID.Helper"
    echo ""
    echo "Run with: open $APP_DIR"
    echo "Or directly: $MACOS/$APP_NAME"
    echo ""
    echo "To install as a regular app in /Applications:"
    echo "  ./bundle-app.sh --install"
    echo ""
    echo "For a release build:"
    echo "  ./bundle-app.sh --release --install"
fi
