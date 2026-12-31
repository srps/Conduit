## Install Conduit

Use an Apple Silicon Mac with macOS 26 or later. No Xcode or Swift installation
is needed. If Conduit is already serving your Mac, use **Check for Updates…**
in its menu. See [update compatibility](#update-compatibility-and-limits)
before replacing an older copy by hand.

1. Download `Conduit-<version>-macOS26-arm64.dmg`. The ZIP contains the same app.
   To verify either download, get the matching `.sha256` file and follow the
   [checksum instructions](https://github.com/srps/Conduit/blob/main/docs/quick-start.md#verify-a-download).
2. Open the disk image and drag **Conduit.app** into **Applications**.
3. Launch Conduit from Applications. If macOS blocks it, open **System Settings >
   Privacy & Security** and choose **Open Anyway**. Published packages carry
   [Conduit's self-signed release certificate](https://github.com/srps/Conduit/blob/main/docs/release-signing.md)
   and are not notarized.
4. Follow **Set Up Conduit**. See the [quick start](https://github.com/srps/Conduit/blob/main/docs/quick-start.md)
   for sign-in, port conflicts and a test request.

## Privileged helper

The local proxy can run without the helper. **Manage macOS proxy settings**
and **Manage system DNS** require helper v5.

**Upgrading to 0.8.1 with the helper installed?** Open **Settings > General**
and choose **Reinstall Helper** or **Update Helper**, whichever is shown.
This replaces the service with the version that reports resolver removal
failures. The protocol is still v5, so the helper may already say
**Installed and running**. Updating the app alone leaves the previous
binary in place.

**Upgrading from 0.8.1 or earlier with Manage system DNS on?** Reinstall
or update the helper the same way. Until you do, Conduit leaves the Mac's
DNS alone and says so in DNS. Earlier versions replaced the DNS servers in
your network settings. The first DNS start puts them back, for every
network location.

On a new installation, choose **Install Helper** if you need either feature.

If an old helper refuses the new app because of its signing pin, an
administrator can also run the installer bundled in the installed app.

```sh
sudo /Applications/Conduit.app/Contents/Resources/install-helper.sh --source installed
```

The bundled installer and the Settings button use the same policy. The pin
identifies certificates and bundle identifiers, so moving the app does not
change who is admitted. A helper pinned only to a local build can refuse a
release until reinstalled. Once the release certificate is pinned, later
releases signed with it remain admitted.

After installing the helper, Conduit retries failed managed proxy application
when it detects helper availability or receives a VPN/path report. The macOS PAC
URL should point at Conduit's **Currently serving** local PAC URL when adaptive
local PAC is enabled.

## Updates and rollback

Use **Check for Updates…** in the Conduit menu or menu bar popover.
**General > Updates** also offers automatic checks. You choose when to
install. Installing quits the app, restores the proxy and DNS settings it
managed and relaunches the new version. Versions before 0.5 need a manual
install.

For a manual replacement or rollback, quit Conduit and let it restore the
network settings first. Keep the configuration and recovery journal. Older
clients may not understand location-scoped records.

## Update compatibility and limits

Choosing Install first downloads and authenticates a preflight copy of the
candidate. It verifies the actual bundle identifier/version, arm64 executable,
minimum macOS, code signature and writable app/destination directory. A
root-owned helper pin is evaluated against that candidate; then the candidate's
early read-only worker pings the installed helper to confirm its actual loaded
admission policy and protocol. The worker composes no app runtime and invokes no
privileged operation besides ping. A missing helper is supported; an outdated,
unresponsive or refusing helper blocks installation. Preflight never installs,
re-pins or weakens the helper. Read-only/root-owned destinations require a manual
administrator install rather than an automatic elevation fallback.

The updater serializes each host with its existing ownership lock. Preflight
and Sparkle's subsequent download each have a 120-second total deadline and
256 MiB progress/final-size ceiling. An authenticated preflight ZIP is limited
to 16,384 entries and 1 GiB uncompressed; its inspection/extraction/worker
commands have 30-second deadlines and 4 KiB output limits. There is one private
staging directory per user/host (under the user's temporary directory), removed
on success/failure and reset before the next attempt after a crash. No automatic
retry occurs inside an install choice; automatic checks remain daily. Progress
callbacks can exceed a byte ceiling by one callback's data before cancellation.
Sparkle independently downloads and authenticates the same signed archive;
Conduit uses public APIs and does not depend on Sparkle's private staging paths.

These checks run in the updater shipped with 0.5.3 and later. An update
started from 0.5.2 still uses that version's Sparkle flow.

After preflight passes, Sparkle replaces and relaunches the app. Disk
errors, a changed helper policy or Gatekeeper can still interrupt the update.
Before retrying, check the installed version and `lifecycle.version_changed`.
If relaunch fails, preserve the recovery journal and configuration. Launch
the installed bundle manually and check that the proxy and DNS are ready
before enabling integrations. If replacement failed, reinstall the last
known working signed archive. Check the older version's support for your
saved configuration and journal before rolling back.
