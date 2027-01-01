# Changelog

All notable changes to Conduit. Unreleased work appears first, followed by
released versions. The early development history before the first public `0.1`
is grouped by theme.
Forward-looking plans live in [`ROADMAP.md`](./ROADMAP.md).

## Unreleased

### Proxy and tunnels

- The app and daemon periodically replace the process that makes Kerberos
  tokens. This releases memory that macOS keeps after each sign-in while
  established connections stay open (FB26136647). The app can again
  negotiate forward secrecy for Kerberos session keys with compatible proxies.
- When an upstream proxy dies, a new HTTPS connection moves to another one.
  Before, the retry could ask the dead proxy again and fail while a working
  one was available (#310).
- When an app gives up on a connection, Conduit stops trying more proxies
  for it. Before, each further try cost a sign-in for nobody (#310).
- Opening a site that an upstream proxy blocks no longer counts against
  that proxy. Before, repeated attempts could take a working proxy out of
  use for every site (#310).
- Conduit releases HTTP response observers when each exchange ends. An
  old exchange can no longer resume reads on a reused connection (#433).
- After you change the PAC address, requests no longer follow an answer
  from the old one. If the old address fails while you change it, Conduit
  goes on to load the new one instead of reporting a failure (#452).
- The PAC evaluator skips requests that timed out while waiting in the
  queue, leaving time for current requests (#438).
- Transparent TCP connections preserve the order of bytes sent while
  Conduit looks up the destination and opens the tunnel (#436).
- Restarting a tunnel gives the new listener its own connection limit
  and health history. Late results from the old listener stay with it (#437).
- A tunnel that does not answer its health check no longer delays the
  checks of the other tunnels by more than 2 seconds.

### Network settings and DNS

- **Manage system DNS** no longer changes your network settings. While
  Conduit serves DNS, macOS asks Conduit first through a temporary entry.
  When Conduit stops, quits or crashes, the entry goes and your own DNS
  servers answer again. Before, a crash could leave the Mac without DNS
  until Conduit started again. **This needs a new helper: choose
  Update Helper or Reinstall Helper in Settings.** Until then Conduit
  leaves the Mac's DNS alone and says so.
- The first DNS start after the upgrade puts back the DNS servers that
  earlier versions replaced, for every network location. If one cannot be
  put back, Conduit keeps serving it and tries again at the next start.
- If Conduit's DNS stops answering, macOS goes back to your own DNS servers
  within about 30 seconds, and to Conduit once it answers again.
- After a VPN connects, Conduit no longer stays in direct mode because macOS
  remembers that your proxies' names do not exist. macOS now keeps a "no such
  name" answer from public DNS for about a minute, not for hours.
- With **Manage system DNS** on, Conduit looks up its proxies' addresses
  itself instead of asking macOS. An untrusted network can no longer give a
  false address for a proxy while macOS uses the network's DNS. Proxies can
  also be reached as soon as a VPN's DNS servers are in use, not a minute
  later. If only another tool's DNS rule finds a proxy, and that rule's
  server is on a network you have not trusted, trust the network in
  **Settings > DNS** or add a split-DNS entry.
- If macOS has used the network's DNS for 10 seconds although
  **Manage system DNS** is on, Conduit tells you once.
- Programs that send their lookups through one chosen network interface now
  use that network's DNS servers instead of Conduit.
- Pending DNS lookups wait for the applicable trust decision, cancellation
  or expiry. A retired network probe can no longer resolve a replacement
  probe for the same network (#453).
- Trust actions check that the displayed network is still current. Cisco
  profiles with identical filenames in different directories now have
  distinct identities in Settings and trust checks (#474).
- After a network change, late DNS answers and connection results can no
  longer repopulate cleared caches (#200).
- Reload preserves edits made while it runs and explains when Conduit
  could not apply the saved settings (#471).
- Recovery preserves remote proxy and PAC hosts such as `127.example`.
  It recognizes numeric loopback addresses and `localhost` regardless
  of case, then checks whether the setting belongs to Conduit (#447).
- With **Manage system DNS** on, changing the DNS port no longer cuts off
  every lookup on the Mac. macOS's lookups and the intercept resolver
  files follow the port the forwarder is bound to (#451).
- Changing the DNS port to one another process holds leaves DNS on the
  port it had, with a notice. Before, DNS went down (#451).
- When the helper cannot open port 443 for DNS intercept, Conduit says so
  and turns intercepts off. Before, they showed as ready while every
  intercepted name failed (#451).
- Stopping only the proxy keeps the intercept resolver files that DNS
  still serves. A domain with both a split-DNS entry and an intercept rule
  uses the intercept while DNS runs and the entry otherwise (#450).
- If Conduit cannot inspect a resolver file during an upgrade, it records
  which names still need checking. A failed inspection also keeps split-DNS
  cleanup pending until Conduit can verify the result (#445).

### Logs and tools

- The opt-in [connection audit](docs/events.md#reading-the-connection-audit)
  records each HTTP request and tunnel separately, including the final
  route, elapsed time and transferred bytes. A proxy refusal now records a
  failure. A complete error response from the origin still counts as a
  successful transfer (#434).
- SOCKS5 activity and audit byte counts use the client's perspective (#442).
- Filtered logs, the result count and copied text stay in sync as new
  entries replace older ones (#478).
- `pmctl` rejects incomplete or ambiguous paths before contacting the daemon.
  A missing `--socket` or `--state-dir` value can no longer send Stop to
  the default socket (#482).
- **`pmctl` and `pm-proxy` have a new control protocol.** Use both from the
  same release. The fields of `pmctl status --json` and `pmctl test --json`
  changed, so update any script that reads them. For example,
  `configGeneration` is now `stamp.configRevision`, and `state` is now
  `proxyState`. The process ID is no longer in the status (#483).
- `pmctl stop` and `pmctl reload` now wait and report the result. Before,
  `stop` returned as soon as `pm-proxy` had received it.
- `pmctl` now controls `ConduitDaemon`. `pmctl stop` stops the proxy, DNS and
  tunnels and changes no saved setting. `pmctl start` starts them again. The
  daemon keeps running between the two. A stop lasts until the next start,
  also after a crash or a restart of the Mac.
- `ConduitDaemon` keeps running what the settings turn on. When one part
  cannot start, such as a proxy whose port is taken, the others run and the
  daemon tries that part again every 30 seconds.
- DNS turned off in the settings file while Conduit starts stays off. Before,
  the start could write it on again.
- DNS that you stop while Conduit starts stays off after a restart too.
  Before, the stop could fail to save.
- After a failed start, the menu and `pmctl status` go on showing the reason.
  Before, it was replaced by "Stopped" at once.
- `pmctl set-profile` is removed. It never worked.
- `pm-proxy` no longer takes over or removes a control socket that another
  process made. If an older `pm-proxy` crashed, it may have left a
  `control.sock` in its state directory. Remove that file once (#483).
- `pm-proxy` stops even when nothing reads its output. Before, a full pipe
  blocked it (#483).
- The [trusted-network check](scripts/validate-trusted-network.sh) requires
  current DNS evidence and completed transfers. On an untrusted network,
  the script sends credential lookups only to Conduit and skips the direct
  PAC fetch. Incomplete evidence gives `NOT TESTED` (#486).

## 0.8.1

This update fixes interrupted downloads, overlapping uploads and DNS
recovery. It keeps the macOS 26 minimum, Apple Silicon support and the
existing settings format.

**If you use the privileged helper**, open **Settings > General** after
updating and choose **Reinstall Helper** (or **Update Helper** if offered).
The helper protocol is still v5. Reinstalling applies the resolver cleanup
fix even when Settings says **Installed and running**.

### Proxy and sign-in

- Each HTTP request keeps its own upload, including while a large body is
  being written to disk. A failed write is reported separately from a
  cleanup error (#428).
- If a proxy loses the response to a POST, Conduit reports the failure
  without sending the POST again. A connection failure before sending
  still allows the next route in the PAC list (#430).
- A reset, VPN change or Stop that interrupts a download with no declared
  length now reaches the client as an interruption (#432).
- Simultaneous connections and changes to the pool limit could crash
  Conduit. Each connection now counts once, including while it connects
  (#429). On macOS 27, a socket still connecting could also be mistaken
  for one lost with the VPN and cause a 502 (#418).
- Conduit checks the Kerberos identity proof a proxy sends. An invalid
  proof closes the connection before a tunnel opens or a response reaches
  the client. A proxy that omits the proof can still connect (#422).
- If Keychain refuses a password update, the previous password stays in
  place. Setup stays open for a retry and keeps its DNS draft unapplied
  (#473).

### DNS and recovery

- A failed DNS repair after wake or a network change now appears as a
  DNS error and in Events. A successful repair clears it (#398).
- If the recovery journal cannot be read, Conduit preserves it and stops
  before replacing the network settings it would need to restore (#431).
- Split DNS and tunnels leave unrelated resolver files alone. A failed
  removal stays on record for retry, including when an older helper
  reports success but the file is still there (#443, #444).
- When macOS still depends on Conduit for DNS, an earlier Stop can no
  longer save a later Stop's temporary disable. The saved setting follows
  the result of the restore (#463).
- Two enabled tunnels with the same ID are now rejected before listeners
  change. If the error names two rows, disable one or recreate it with
  a new ID (#435).

### Settings and resource use

- A Settings edit that races a Start or Stop is retried right away (#515).
  A Start that needs to save can wait up to five seconds for the store.
  Quit observes its deadline even when its timer runs late and retires
  background checks and repair work (#419, #464, #465).
- The proxy uses up to four event loops and retains less memory after
  Kerberos sign-in. On macOS 27, the DNS forwarder also retains fewer
  requests after concurrent DNS-over-HTTPS lookups (#422, #543).
- The app and daemon measure memory hourly. A warning appears in Events
  at each new 50 MiB step above the first reading (#424).

### Building from source

Use Xcode 27.2 or later with Swift 6.4. A local build that includes the
release tag now appends its commit count to the bundle version, so the
updater skips the release already in that build (#409). Downloaded builds
require no developer tools.

## 0.8.0

This release closes a connection leak that could take the proxy down after a
few hours on a VPN that blocks direct traffic: a CONNECT abandoned by its
client while Conduit set up the upstream tunnel left that upstream socket
open, until the process ran out of file descriptors and every proxied
connection failed. It adds **Set Up Conduit**, a first-run setup that imports
a colleague's settings or asks for the proxy, sign-in and port and then tests
a real page load, and a **None** sign-in for proxies that ask for none. After
a wake or a network change, Conduit now waits for a fresh reading of the
network's DNS before it trusts a network again (decision 0061), and it re-reads
the VPN state and the network's DNS instead of assuming them. It also carries
the fixes staged as 0.7.1, which was never published.

**Compatibility.** `config.json` keeps schema two. A file that uses the new
`"authMode": "none"` cannot be read by 0.7.0 or earlier, which refuses the
whole file without changing it; choose Kerberos or NTLM before downgrading.
The helper is unchanged since 0.7.0, so no helper update is needed.

### Added

- **Set Up Conduit**, a setup window that opens at launch while no upstream
  and no PAC URL are configured, and from **Set Up Conduit…** in the menu
  (decision 0060, #389). It imports a colleague's exported file or asks for the
  organization's proxy or PAC URL, the sign-in (Kerberos with a ticket
  check, or NTLM) and the local port. It names a program that already
  holds the port and suggests a free one, and never stops that program.
  It then saves, starts the proxy and loads a page through it, and says
  which part failed when the test does not pass. Its decisions are
  `setup.*` events. Once skipped or finished, it opens only from the menu;
  `setup-state.json` remembers that, outside the exported configuration.
- [Quick start](docs/quick-start.md) for people installing a release, with
  switching from another local proxy on port 3128 and when the privileged
  helper is needed, and [agent setup](docs/agent-setup.md) for agents and
  scripts.
- The app bundle carries `uninstall-helper.sh` beside `install-helper.sh`,
  in `Conduit.app/Contents/Resources`.
- A **None** sign-in mode (`"authMode": "none"`, decision 0060, #390) for a proxy
  that asks for no sign-in. Conduit sends no credentials. If the upstream
  answers 407, the client gets the 407 and `auth.sign_in_required` suggests
  Kerberos or NTLM. The setup and Settings > Authentication offer it.
  **Compatibility:** Conduit 0.7.0 and earlier do not know `none`, and they
  refuse the whole file. The app starts nothing, keeps the file unchanged and
  shows "Cannot load …/config.json. The configuration is not valid Conduit
  JSON." An import into 0.7.0 is refused the same way. To downgrade, choose
  Kerberos or NTLM first.

### Changed

- With `dnsFollowVPNResolvers` off, trusted networks match and DoH's silence falls back to the network's own DNS server in plaintext, as with it on (decision 0059, #367).
- A new app icon in the macOS icon shape with real transparency, so the Dock, Finder and the disk image no longer show a checkerboard (#285). `scripts/make-app-icon.py` rebuilds it from `Resources/AppIconSource/artwork-1024.png`.
- The release's TLC check of the 0049 override model runs in three jobs,
  `rest`, `liveness` and `helper-faults`, instead of one that a slower runner
  timed out at 180 minutes. Every release still runs every check on tlx and
  TLC (decision 0057).
- `pm-sim multi-100`, the perf gate's scenario, no longer fails about one
  local run in six with connection resets (#366). A burst of half-open
  loopback connections switched a listener to SYN cookies; the scenario now
  opens at most 32 tunnels at once, and all 100 streams still run together.
- The compiler warnings in Conduit's own sources and tests are fixed, except
  the handler-isolation canary that CI requires (decision 0056).

### Fixed

- An HTTP CONNECT whose client hangs up after the upstream accepted the
  tunnel, but before Conduit answers the client, no longer leaves the
  upstream connection open. Nothing closed it, and with its reads paused it
  never saw the upstream close, so each one held a socket, a connection-pool
  slot and an outbound-registry entry until a VPN transition closed it.
  Through the corporate upstream proxies this leaked about 20 sockets a
  minute, until the process ran out of file descriptors and every new
  connection, including name lookups, failed. `pm-sim
  connect-abandoned-before-tunnel` covers the HTTP and SOCKS5 listeners.
- After a wake or a network change, Conduit no longer trusts the previous
  network's DNS server until it has read the new network's DNS (decision
  0061, #399). Before, the trusted-network match from before the change
  could send the proxies' names and, with trust-first-after-wake on, ordinary
  lookups to a server on a network the Mac had left. A lookup that would use
  the match waits at most 2 s for the reading, then goes on as on an
  untrusted network. New events: `dns.network_trust_withheld`,
  `dns.network_trust_restored` and `dns.network_trust_hold_expired`.
- Conduit re-reads the network's DNS on a wake and on a settled network
  change, so a missed system notification no longer leaves a stale
  trusted-network match (#387). The read emits
  `dns.network_reading_requested`.
- The VPN verdict is reconciled from a fresh reading on a wake and on a
  network change, instead of being assumed connected after a wake (#314,
  unit U5 of the level-triggered detection design).
- After a DNS settings change, the full-tunnel resolver override (decision
  0049) arms again as soon as the DNS forwarder has restarted. Before, a
  decision made during the restart turned it off until the next DNS health
  check, up to 30 s, with the VPN's resolver first (#403).
- Settings labels a privileged helper installed for a different build of
  Conduit "Installed for a different build" and offers **Reinstall Helper**;
  the DNS and Tunnels banners say it refuses this build (#282). While
  it refuses, Conduit asks it at most once a minute instead of on every
  command, and a system DNS or system proxy change it refused is reported as
  not applied (`platform.surface_not_applied`) rather than shown as active.
  New events: `auth.privilege_helper_refusal_held` and
  `auth.privilege_helper_refusal_released`.
- After a reload that changes only the proxy's fixed port while DNS runs, DoH
  lookups through the local proxy dial the new port (#340). Before, the
  forwarder kept the session it built for the old port, and on a VPN that
  blocks direct DoH every public lookup failed until something else reset the
  DNS transports. `dns.transports_reset source=proxy_started` now also marks
  this rebuild.
- A DNS Start that fails because its port is taken no longer leaves its
  socket and its lookup sessions open until Conduit exits (#348). The
  failed UDP bind left its channel registered, and the failed start kept its
  DoH sessions; both held the log and event writers, so the settings folder
  stayed locked after Quit until the process ended. The tunnel DNS responder
  had the same bind leak.

- A `407` from an upstream whose body never arrived held its request, and a
  half-open breaker's probe slot, with no deadline: the response timeout
  stopped at the challenge's head. The body now has
  `upstreamResponseTimeout` to arrive, and a stalled one fails as a response
  timeout, so the probe slot is given back (#343).
- `events.ndjson` no longer loses its history when it reaches its 1 MiB cap.
  A rotation used to empty the file; it now renames it to `events.ndjson.1`,
  replacing the one there, so the events before the cap stay readable. The
  two files together hold at most 2 MiB. `pmctl events` reads both, and
  `pmctl diag` bundles both. The connection audit file keeps one generation
  (#329).
- A Conduit built from source is now offered the published release of its own
  version. Every build had `VERSION` as its bundle version, so the updater
  never offered a local 0.7.0 the published 0.7.0. Only the published package
  keeps `VERSION`; every other build appends `local` (for example
  `0.7.0local`), which the updater orders just below that release and above
  every earlier one. The version shown in the app is unchanged.

## 0.7.0

This release makes Conduit's VPN on/off verdict, and the split DNS that depends
on it, follow what macOS reports even after a missed change notification, a
failed reading or a Stop and Start. Split DNS now follows the resolvers a
connected VPN pushes. On a full-tunnel VPN that takes the Mac's default
resolver, public names resolve again (decision 0049), and stopping DNS or
uninstalling the helper no longer leaves DNS dead. The release also stops DoH
from raising the macOS proxy-password dialog on the first full-tunnel VPN
connect, keeps an upstream in failover after a half-open probe that ended
without a verdict, and refuses SOCKS5 names and tunnel targets that could add
lines to an authenticated CONNECT or to `proxy.log`. On a corporate network
without the VPN, Conduit can now resolve its proxies' names through a network
you trust (decision 0058). The schema-two settings
files keep their format: `config.json` gains an optional
`dnsFollowVPNResolvers` key and the trusted-network keys, which 0.6.2 skips as
unknown keys. The
platform-state journal keeps its format, so 0.6.2 can still read the files
this version writes. The legacy v1 control protocol is unchanged, and the v2
runtime snapshot only gains the optional `detectedSplitDNS` field.

**Needs a helper update.** The full-tunnel resolver override runs in the
privileged helper, so it needs the helper from this release: reinstall it from
Settings → General → **Update Helper** (one admin prompt), or with
`sudo ./install-helper.sh` from a source checkout. Helper protocol v5 is
unchanged; a 0.6.2 helper keeps working, lacks the override, and the app then
leaves the resolver order alone. The new helper also refuses a DNS server
address with a NUL byte in it, which the app already refuses before it asks.

### Added

- Trusted networks (#364, decision 0058). On a corporate network without the
  VPN and without direct internet, Conduit could not resolve its own upstream
  proxies' or PAC file's names: DoH had no route, and decision 0050 never asks
  the network's DNS for a host that receives credentials. A network named as
  trusted, by its DNS servers and optionally its DNS domains, now answers those
  names; everywhere else the 0050 rule holds unchanged. A network can be
  trusted from Settings → DNS (**Trust Current Network**), from a
  configuration profile (Jamf/MDM; a sample profile and schema are in
  `docs/mdm/`), from Cisco Secure Client's trusted-network settings, or from a
  one-click prompt that is offered only for a network whose DNS domain matches
  the proxies' domain or that Cisco marks as trusted. An entry may carry an
  HTTPS probe with a pinned certificate; such an entry is trusted only once
  the probe passes. An opt-in setting, off by default, asks the trusted
  network's DNS first for 30 s after a wake or network change, trading a few
  seconds of failed lookups for those lookups going unencrypted to the
  organization's DNS. `config.json` gains the optional `dnsTrustedNetworks`,
  `dnsImportCiscoTrustedNetworks`, `dnsTrustedNetworkDNSFirstAfterWake` and
  `dnsDismissedNetworks` keys. New events: `dns.trusted_network_changed`,
  `dns.proxy_host_via_trusted_network`, `dns.trusted_network_suggested`,
  `dns.network_first_after_wake`, `network.trust_probe`,
  `config.managed_trusted_networks`, `config.cisco_trusted_networks`,
  `config.dns_first_after_wake_changed`. Validated on a real office network
  with a user entry; the Cisco import, the prompt's domain rule and the
  after-wake option are not yet validated on a real network. Trusted networks
  need `dnsFollowVPNResolvers` on, the default (#367).
- Split DNS follows the resolvers a connected VPN pushes (#290 part 2,
  decision 0044). While a tunnel is up, the DNS forwarder asks the servers the
  tunnel pushed for the domains it pushed them for, ahead of any manual entry
  for the same domain, and stops when the tunnel goes down. A VPN flap keeps
  the last set in use. While the VPN status is Unknown, the set is withheld. A
  dynamic store that cannot be read, created or subscribed to drops the set
  until a reading succeeds. Conduit tries again after 1, 2, 4, 8 and 16 s, then
  every 30 s (decision 0048, #304). No forwarder restart and no configuration
  write is involved, and manual entries work as before. `dnsFollowVPNResolvers: false` in
  `config.json` turns it off; Settings has no control for it yet. New events:
  `dns.split_table_changed`, `dns.split_detected`,
  `dns.split_resolver_ignored`, `dns.split_detection_failed`,
  `dns.split_detection_recovered`.
- On a full-tunnel VPN that takes the Mac's default resolver (seen with macOS
  27), public names resolve again. While "Manage system DNS" is on, the relay
  serves and live split DNS has the tunnel's servers in use, the helper
  publishes one DNS entry of its own that makes its relay on `127.0.0.1:15353`
  the Mac's first resolver; internal names keep going to the tunnel's servers.
  The helper never writes the VPN's DNS settings. Its entry is removed as soon
  as Conduit stops serving (Stop, Quit, "Manage system DNS" off, the app
  exiting, Conduit's forwarder refusing or not answering, the VPN changing or
  disconnecting), and the system removes it by itself if the helper dies. While
  the entry exists, the relay answers each lookup from Conduit, or from the
  VPN's own DNS servers within about 1.5 s when Conduit is gone or hung, so
  lookups are never worse off than without the override. Conduit reports when
  macOS stops putting the entry first (`dns.vpn_override_not_first`). The
  helper's DNS relays carry TCP as well as UDP. A helper that rewrote the VPN's
  DNS key in an earlier build of this change has its saved servers put back,
  retried with a bound while the key or its record cannot be read; a malformed
  record is set aside, not deleted (decision 0049). The helper checks Conduit
  through its relay over both UDP and TCP, as macOS reaches it, and withdraws
  its entry after 30 s without a confirmed answer, whatever the reason, or
  when Conduit answers the check but no real lookup. It takes the override only
  from an app whose exit it can watch. An entry whose removal the system
  refuses keeps the relay up on the VPN's servers until a later try removes it.
  A VPN DNS server the relay cannot reach is skipped and tried again with
  backoff instead of stalling every lookup.
- `scripts/probe-network.sh` checks each layer between the Mac and the
  internet using IP addresses only, so it works while DNS is down, and names
  the first one that fails. A network that has stopped passing traffic, such
  as a hotspot that lost its upstream, is reported as the network, so you know
  to switch networks instead of restarting the Mac or Conduit. It also asks your
  configured corporate proxies and internal DNS server, and guesses whether you
  are on the VPN, on a corporate network without it or outside. The guess is
  experimental and says unknown when the answers disagree. When only a proxy's
  login challenge shows the network works, it says it reached the proxy
  instead of calling the network healthy.
  Where something answers DNS sent to any address, as Cisco Secure Client's
  filter does off the VPN, the probe says so and counts no such answer as a
  server reached; its internal DNS check passes only when the internal server
  resolves one of your proxies' names.

### Changed

- VPN detection reads the whole VPN state from the dynamic store every time
  something prompts it, instead of applying each change notification on its
  own (decisions 0047 and 0048; #300, #303, #202). A change notification that
  never arrives no longer leaves the VPN status wrong until the next change:
  while readings succeed, Conduit also reads the store every 60 s, so the
  status corrects itself within about a minute. When the store cannot be
  read, the VPN status shows "Unknown" (it used to show "Not detected").
  Conduit then tries again after 1, 2, 4, 8 and 16 s, then every 30 s, and
  reports it as `vpn.store_failed` and, once a reading succeeds,
  `vpn.store_recovered`.
- While the VPN status is Unknown, Conduit installs and keeps no
  `/etc/resolver` entry file (decision 0048). A VPN that dropped while the
  store could not be read can no longer leave entry files that point at
  servers only the tunnel reaches. As a result, Start no longer writes the
  entry files itself: they follow the VPN monitor's first reading, a moment
  after Start.
- A tunnel lost while the store could not be read is dated from the last good
  reading (decision 0047). After a gap longer than the flap windows (Min
  Visible Flap and Flap Grace Window, 1 s and 5 s by default), the first good
  reading reports the disconnect at once, instead of a few seconds of
  "connected". A flap seen across a failed reading gets the same reaction it
  would have had without the failure. Each Start begins with no memory of an
  earlier flap, and a tunnel that went away while Conduit was stopped is no
  longer reported as connected after Start (#303).
- A VPN flap that went stale across a sleep now ends with the first reading
  after the wake, and that reading closes the tunnel pool's circuit breakers
  (the monitor half of #314).
- The DNS forwarder serves up to 256 lookups at once, up from 64. With the
  full-tunnel override every lookup on the Mac reaches it, and a reconnect
  burst went past 64 and was answered SERVFAIL (#328). Past the limit a lookup
  is still answered SERVFAIL, never queued.
- The upstream proxy hostnames a PAC answer named stop resolving through the
  VPN's servers once PAC is turned off, its URL changes or its script is
  replaced; an answer still being worked out at that moment no longer adds
  its proxy. Configured upstreams keep resolving through the tunnel
  (decision 0051).
- Off the VPN, when client traffic routes directly, DNS-over-HTTPS lookups,
  the transparent proxy's included, no longer also go through the corporate
  proxy. That route only repeated the direct attempt through one more hop that
  could fail. On the VPN, and on a corporate network without it, each lookup
  still asks the proxy and direct at the same time (`dns.doh_route_changed`).
- When every DNS-over-HTTPS provider fails and the CONNECT through Conduit's
  listener to one of them failed, the warning now names that listener and
  gives the upstream behind it refusing, blocking or failing to reach the
  provider as one possible cause. It used to call the providers unreachable.
- The transparent proxy's DNS-over-HTTPS lookups through Conduit's listener
  share one session per route, so a provider's two encodings can reuse one
  connection instead of opening one each. Each connection is a tunnel the
  corporate proxy authenticates, so a lookup can cost fewer authentications.

### Fixed

- After a wake with no network, or while the VPN is down and no interface is
  up, DNS lookups no longer stall on servers that cannot answer and then
  refuse the first lookups once the network is back (#292). While the network
  path is unsatisfied the forwarder answers SERVFAIL at once, except from an
  intercept rule or a fresh cache entry, and emits `dns.unsatisfied_path_servfail`.
  Every network change and confirmed VPN transition that resets the DNS
  transports now also cancels the lookups in flight, so their slots are free
  for the retries on the new path. Before, a burst of lookups started with no
  network held the forwarder's 64 slots for up to 10 s each, and a CLI request
  through the proxy right after Wi-Fi returned failed with a 502.
- With no enabled split-DNS entry, a public name no longer waits 1.5 s on a
  placeholder internal server before DoH (#296). It goes to DoH at once.
- A split-DNS server that gives no reply three times in a row has its circuit
  opened (#290): lookups skip it and go to the next server of the entry or to
  public DoH at once, instead of each waiting out the 2 s timeout, while one
  probe at a time asks the server; its reply closes the circuit, and so does
  every network change or confirmed VPN transition. `dns.internal_server_circuit_opened`
  and `_closed` report it. The servers of the entry a name matched are now
  asked in order (the second server was never used before), and the entry
  with the longest matching domain wins over one listed earlier. A public
  stand-in answer for a split-DNS name now carries a 5 s TTL, so macOS and
  browsers drop it soon after the VPN is up and the corporate answer takes
  over.
- The first full-tunnel VPN connect no longer makes macOS ask for the proxy
  password on Conduit's behalf (decision 0045). DoH lookups went straight to
  the upstream proxy as well as through Conduit's listener. The upstream
  answered 407, and macOS tried its saved proxy credential and then showed the
  dialog. DoH now goes direct or through the listener only. Conduit's DoH and
  PAC sessions refuse a proxy-authentication challenge instead of handing it
  to macOS, and DoH reports it as `auth.proxy_challenge_refused`. When the
  routing rules send the DoH providers direct (a PAC DIRECT answer, a bypass
  entry, or direct mode, including the brief one after a VPN connect) under a
  full-tunnel VPN that drops direct 443, public names can now fail to resolve
  over DoH until the rules send the providers to an upstream again.
  `pm-sim dns-doh-upstream-407` and the tests that let a loopback proxy answer
  407 first check that every session they will use cancels a proxy challenge,
  and stop with no request sent when one would not.
- A local client can no longer add lines to the authenticated CONNECT that
  Conduit sends an upstream. The SOCKS5 listener read a requested name as up
  to 255 bytes of anything and wrote it into the CONNECT request line and its
  `Host` header. The `Host` line comes before Conduit's own
  `Proxy-Authorization`, so a name with a CR and an LF in it added headers to
  that authenticated request. Every tunnel through an upstream now refuses a
  target that is not one token of visible ASCII (a CR, an LF, a space, a
  tab, a NUL, another control, DEL or a non-ASCII byte) before anything is
  dialled. The refusal is local: the client gets a failure, with no DIRECT
  fallback, no retry and no upstream failure reported. It is reported as
  `connection.tunnel_target_rejected`, at most once a minute with a count of
  the refusals held back. It gives the target's length but none of its text,
  which may hold credentials or line breaks. The HTTP listener's parser already
  closed the connection on these bytes in a CONNECT line.
- A local SOCKS5 client can no longer add lines to `proxy.log` or fields to
  an event, or put credentials in either, through the name it asks for (#309).
  The SOCKS5 listener wrote that name, up to 255 bytes of anything, into log
  lines and the `routing.socks5_force_proxy` event before any check, and a
  name such as `alice:s3cr3t@a.corp.example` also reached the upstream's
  CONNECT. The listener now refuses a name that is not an IP address or a
  domain name (letters, digits, `-` and `_` in labels of at most 63
  characters, with an optional trailing dot) when it parses the request,
  before any routing decision or log line. The client gets reply 0x01
  (general failure). It is reported as `connection.socks5_name_rejected`, at
  most once a minute with a count of the refusals held back, and it gives the
  name's length but none of its text. An address with a NUL and more text
  after it is no longer taken for an address anywhere Conduit checks one.
- Port tunnels and the transparent proxy use an upstream again as soon as the
  VPN comes back. A flap recovery, a reconnect after an outage and a wake
  recovery closed the circuit breakers of the client listener's upstream pool
  only. The pool that port tunnels and the transparent proxy share kept the
  breakers opened on the path the VPN had replaced, so their traffic stayed off
  an upstream that had recovered until the open interval ran out. A flap
  recovery and a reconnect now close that pool's breakers too, also when a
  proxy-only Stop has left port tunnels running. A wake that ends a stale flap
  closes them while the client listener runs. With the listener stopped, a wake
  leaves the VPN state alone, and the VPN monitor's own report of the recovery
  closes them.
- A Start after a full Stop no longer restores `/etc/resolver` entry files from
  the VPN state seen before the Stop (#324). If the VPN went down while
  Conduit was stopped, the entry files came back at Start and pointed at
  servers only the tunnel reaches. Every lookup under their domains then
  failed, the VPN gateway's own name included, until the VPN monitor's first
  reading. A Stop that leaves nothing running (the last of the proxy, DNS
  and port tunnel switches turned off, or Quit) now also forgets the VPN
  state, so the next Start behaves like a first launch:
  entry files and detected resolvers wait for the monitor's first reading,
  and none are written if the VPN is gone. A Stop of the proxy alone, which
  leaves DNS or port tunnels running, keeps the VPN monitor and its state,
  and the next proxy Start writes the entry files at once. At a full Stop,
  the detected set's withdrawal is now
  `dns.split_table_changed reason=vpn_observer_stopped`; it was
  `reason=detection_off`.
- An upstream no longer drops out of failover after a half-open probe that
  ended without a verdict (#279). A probe that ended in a local failure (pool
  exhausted, the authentication handshake limit, a VPN-transition sweep), or
  a CONNECT whose dial failed, kept the probe slot. Conduit then passed over
  that upstream whenever another one could be selected, until a restart or a
  VPN flap. Each request now owns the probe slot it takes and gives it back
  when it ends; a probe given back without a verdict emits
  `upstream.probe_released` with `ending=`. A CONNECT dial that is refused or
  times out now counts against the upstream's circuit breaker, as a failed
  request already did.
- A failure or silence from a request that started before a VPN flap recovery
  no longer reopens a circuit breaker that the recovery closed
  (`upstream.stale_failure_dropped`).
- A streamed response, such as a long download or an event stream, ends its
  upstream's half-open probe when the response head arrives, not when the
  stream ends, so the upstream is no longer passed over for the length of
  the stream.
- A CONNECT dial that lands after its tunnel's owner has been released, as
  when the proxy stops or a listener is rebuilt mid-dial, is closed and frees
  its pool slot (`connection.tunnel_abandoned`). Before, the connection stayed
  open and counted against the pool.
- A burst of proxy connections that fall back to NTLM while the saved
  password is still being read, as behind the Keychain prompt after an
  update, no longer stalls Conduit. Each handshake waits for that read off
  Swift's shared threads, so the rest of Conduit keeps running and every
  handshake gets the password once it arrives (#327).
- Uninstalling the helper no longer leaves DNS dead. With Manage system DNS
  on, your network services point at Conduit's resolver on 127.0.0.1, which
  the helper serves. Uninstall Helper in Settings now restores the DNS servers
  Conduit recorded first, in every location, and keeps the helper, saying
  what is left, when any service still points at Conduit.
  While it works, Conduit does not start DNS, reload or save Settings; your
  Settings changes stay in place to save once it ends. `uninstall-helper.sh`
  refuses while a service uses 127.0.0.1 for DNS, or when it cannot read the
  network settings, unless you pass `--force`. Both stop without deleting
  anything unless macOS confirms the helper is unloaded.
- Stopping DNS no longer leaves DNS dead when Conduit cannot restore your DNS
  settings. While a network service still uses Conduit's resolver, DNS keeps
  running, stays on after a relaunch, and Conduit says why; stop DNS again to
  retry. No other service is pointed at the resolver meanwhile.
- A DNS lookup in flight when a network change or VPN flap resets the DNS
  transports is now re-run once on the fresh transports within its lookup
  window, or left unanswered so the client asks again. It no longer gets
  SERVFAIL, which macOS caches, so a name could stay unresolvable well after
  the reset once every lookup on the Mac goes through Conduit.
  While the network path is unsatisfied, lookups are dropped instead of
  answered SERVFAIL (`dns.unsatisfied_path_dropped` replaces
  `dns.unsatisfied_path_servfail`). New event `dns.reset_lookup_rerun`.
- Off the VPN, on a corporate LAN that blocks public DNS-over-HTTPS, lookups
  now fall back to the network's own DNS server (the one DHCP gives the Mac)
  when DoH gets no answer and no split-DNS server covers the name, so the PAC,
  the upstream proxies' hostnames and public names resolve again without a
  manual split-DNS entry. While DoH answers, or while a VPN's pushed servers
  are in use, that server is never asked. When DNS starts answering again,
  Conduit retries the PAC and the upstream probe at once instead of after the
  PAC's failure backoff, and the DNS health check no longer restarts a relay
  that only had slow upstreams (decision 0050).
- A proxied port tunnel whose remote host is not a host name or IP address is
  flagged on its row in the tunnel editor. The tunnel start refuses that tunnel
  alone and starts the rest (`tunnel.start_refused`), and the tunnels' status
  says it was refused instead of calling it a bind failure. It used to bind and
  then fail every connection.
- A DNS Start while the forwarder was still serving, as after a Stop that kept
  DNS serving because a network service still used it, keeps the DNS health
  check running. The check used to stop, so a relay that died afterwards was
  not restarted and the full-tunnel override was not refreshed. That Start
  also points the restored network services at Conduit's resolver again
  (#346).
- Test DNS shows its result. Both buttons say "Testing…", then whether
  Conduit's resolver answered and when; a button stays disabled while its test
  runs. Test DNS also works while DNS shows a warning or has failed, when the
  check matters most (#342).
- A plain HTTP request sent direct no longer races its own finish (#352).
  The finish ran on the client connection's thread while the origin
  connection's own teardown ran on another, both touching the same request
  state; the sanitizer soak reported it as a data race. The finish now runs on
  the origin connection's thread.
- The connection to an origin or an upstream proxy now runs on the same thread
  as the client connection it serves (#354, decision 0055). A direct request,
  a SOCKS5 or port tunnel, a CONNECT tunnel and a new pooled connection are
  all opened there. The two halves of a relay no longer hand data and
  completions between threads, so a missed hand-back between them can no
  longer race. An idle pooled connection is still reused from any thread
  before a new one is opened, so the upstream sees no extra authentication
  handshakes and no more connections.

### Development

- `pm-vpn-check --pushed-dns` prints the resolvers and domains a connected VPN
  pushes, masked (#299).
- `pm-vpn-check --snapshot` and `--watch` print masked readings of the VPN
  keys in the dynamic store, to record what a VPN client writes as it
  connects, flaps and disconnects (#308). Captures stay on the machine that
  recorded them (decision 0047).
- A TLA+ model of VPN detection, from the dynamic store to the `/etc/resolver`
  entry files, runs in CI (`formal/vpn-detection/`, #321).
- A TLA+ model of the full-tunnel resolver override
  (`formal/vpn-detection/VPNDNSOverride.tla`) runs in CI beside the detection
  model, and the full tier of both runs before a release tag is drafted.
- The weekly sanitizer soak runs green (#352). One ThreadSanitizer report in
  NIO's `EventLoopFuture.get()` comes from the Swift runtime's continuation
  handoff, which the sanitizer cannot see, and is suppressed with its reasons
  (decision 0054, #118). Every other report still fails the soak.
- The VPN models' CI checks run sharded, and their state space is smaller
  with no behaviour of the code removed (#353).

## 0.6.2

This release makes recovery after a crash quiet and correct (with an updated
helper), stops a slow origin from tripping a healthy upstream's circuit
breaker, lets a VPN client resolve its gateway off the VPN when the gateway's
hostname is under a split-DNS domain, and makes the "choose a port" setting (port 0) advertise the port
actually bound. Helper protocol v5 is unchanged (one read-only command and two
optional reply fields are added within it), the schema-two settings files and
the platform-state journal keep their formats, and the v1 control protocol
only gains optional additions, so 0.6.1 can still read the files this version
writes. The new `platform-state.proxy-endpoint.json` exists only while a port-0
session runs, or after one crashed until the next launch's recovery; 0.6.1
ignores it.

Updating the helper is recommended: Settings → General shows it as
"Installed, update available" with **Update Helper**. A 0.6.1 helper keeps
working, but it cannot report its DNS relay's status. After a crash with
"Manage system DNS" on, the next launch then falls back to a liveness probe,
and while the old relay still holds port 53 it usually asks you to restore
DNS instead of restoring it on its own.

### Added

- The status menu, the Help menu and General settings link to the project on
  GitHub, so people who find Conduit useful can star it or report an issue.
  They are plain links; nothing is counted or remembered.
- The privileged helper can report what its DNS relay is doing: which port it
  forwards to, and whether that port refuses, answers or stays silent (#201).
  Update it once from Settings → General → **Update Helper** (one admin
  prompt), or with `sudo ./install-helper.sh` from a source checkout. An older
  helper keeps working and reports no status; Settings shows it as
  "Installed, update available".

### Fixed

- Off the VPN, a name under a split-DNS domain now resolves through public
  DNS (the configured DoH providers) when the corporate DNS server gives no
  answer at all. A VPN client such as Cisco Secure Client whose gateway
  hostname sits under that domain can connect again from a hotspot or a home
  network; before, the lookup failed until the VPN was up, which it never
  could be. A reply from the corporate server, NXDOMAIN included, is still the
  answer, and `.local` names never leave the machine. Only address lookups (A
  and AAAA) fall back; other types, such as SRV and PTR, get REFUSED off the
  network. Conduit does not cache the public answer, so its next lookup after
  the VPN comes up gets the corporate answer; macOS and browsers can keep the
  public one for its TTL. While the corporate server is out of reach, those
  names are sent to the DoH providers. Each fallback emits
  `dns.split_dns_doh_fallback`, at most once a minute per domain and outcome.
- After Conduit crashes with "Manage system DNS" on, the next launch puts the
  user's DNS back on its own and stops the helper's orphaned relay, with no
  notice and nothing to click (#201). It asks the helper, whose relay still
  holds port 53 after the crash: when the relay's target refuses on two
  readings, nothing serves it any more, and `platform.launch_recovery_restored`
  says `evidence=relay_target_refused`. The relay is stopped on that verdict
  even when the restore itself fails, as with an unreadable journal. A target
  that answers is a session still serving the machine, and recovery leaves it
  alone. When the helper cannot decide and the port probe does, the event
  names why in `witness=`.
- Launch recovery no longer restores the machine's DNS or proxy settings from
  under a session that is only slow to answer (#201). Where no evidence
  decides (a helper that predates the relay status, cannot be asked, or finds
  its target silent), a liveness probe that times out declines the restore
  with `platform.launch_recovery_declined reason=probe_inconclusive` and keeps
  the records; only a refused probe restores. The app then says so in a
  notification and in a notice on the menu and Overview, with Start DNS and
  Restore DNS Settings; either one clears it, as do Quit and a reboot. The
  network-location reconcile that runs as the app starts no longer undoes the
  declined restore one moment later.
- A slow origin behind a healthy upstream proxy no longer trips that proxy's
  circuit breaker (#197). A response timeout on its own leaves the breaker
  where it was; silence counts against an upstream only once it has left two
  distinct origins unanswered with no answer in between, and an answer from
  any origin, a 5xx or a 407 included, clears the pending silences. Connect
  failures, refused connects, connect timeouts and 5xx answers count exactly
  as before. A health check
  that gets no answer on an idle pooled connection asks once more on a fresh
  one, and only that silence counts. Each counted silence is an
  `upstream.silence_counted` event. A half-open probe that meets one slow
  origin frees its slot without a verdict (`upstream.probe_released`), so
  the next request probes again, and an upstream whose backoff ended but
  that lost the latency comparison stays eligible instead of waiting on a
  probe that never went out. Disabling and re-enabling an upstream, or
  editing its endpoint, drops its pending silences, and an idle connection to
  the old endpoint is never reused for the new one.
- With the proxy port set to 0 ("choose a port"), the system proxy, the shell
  profiles and the launchd `HTTP(S)_PROXY` variables now name the port the
  listener actually bound, instead of port 0 (#251). Start, config reapply,
  drift repair, retries and network-location reconciliation all take the
  advertised endpoint from the live bindings, and `config.client_endpoint_resolved`
  records the port chosen. The saved port stays 0, and fixed ports are unchanged.
- If a session with the proxy port set to 0 crashed and the recovery journal
  was then unreadable, the next launch left the system proxy pointing at the
  dead ephemeral port (#269). Conduit now keeps the advertised endpoint in
  `platform-state.proxy-endpoint.json` while such a session runs, and recovery
  clears only that exact host and port, so another tool's proxy on 127.0.0.1
  stays. `platform.location_residue_identity` records which endpoint recovery
  treated as Conduit's.
- With the proxy port set to 0, a recovery that rebinds the listener lands on
  a fresh port, and the status, `pmctl`, the system proxy, the shell profiles
  and the launchd variables now follow it instead of naming the old port
  (#269). DNS-over-HTTPS through Conduit's own proxy dials the port the
  listener holds; with the port set to 0 it used to dial port 0 and never
  worked (#266). The rebind is recorded as `proxy.listener_recycled`. Fixed
  ports are unchanged.
- VPN flap durations are measured on a monotonic clock, so a wall-clock change
  during a flap can no longer make the total flap time negative and leave the
  control status unavailable (#252). The recovery time shown for the last flap
  still uses the wall clock.
- A network change drops the cached PAC answers and resets the DNS-over-HTTPS
  connections as soon as it is seen, instead of 2 seconds after the network
  stops changing. While a network kept changing, as on a roam or a wake,
  answers worked out on the network it left stayed in use for as long as it
  changed. Only the PAC refetch still waits for the network to settle; a PAC
  fetch the change interrupts is not repeated until then (`pac.refresh_deferred`).
  Once it has settled, DNS answers that lookups started on the old network
  stored in the meantime are cleared again (`dns.response_cache_cleared`). Each
  change is recorded as `network.path_invalidated`; `network.path_changed` no longer
  carries `dns=`. (#198)
- A coalesced connect-failure summary no longer reads as a fresh failure
  (#293). After a VPN drop, routing can go direct within seconds while
  summaries of the upstream failures before it keep arriving for up to a
  minute, longer after a sleep. The summary's event now adds `summary=true`,
  `lastAt=` (when the last counted failure happened) and `lastSecondsAgo=`,
  and its log line reads `(summary: suppressed=7 in the last 60s, last 59s
  ago)`. `suppressed=` and `windowSeconds=` are unchanged.

## 0.6.1

[Published](https://github.com/srps/Conduit/releases/tag/v0.6.1) on 2026-10-29
at 22:40:28 UTC. The signed bundle is installed and serving after its
[scoped machine acceptance](./docs/archive/verification-release-0.6.1-2026-10-29.md):
Stop/Start/Quit/reopen, HTTPS, Kerberos and helper checks pass, with settings bytes
unchanged. Hosted and signed-package gates pass. The old 0.6.0 tag/draft remain
preserved. The separate Swift continuation/TSan finding stays open in #118;
its full failed run is not counted as passed.

The app now runs on the one runtime host that `ConduitDaemon` also uses (#186).
It is an app-only update: helper protocol v5 and the helper's behaviour are
unchanged, so it needs no helper reinstall. The schema-two settings files,
the platform-state journal format and the v1 control protocol are unchanged, so
0.5.8 can still read what this version writes. The production daemon and its
socket, the remaining event families and the follow-up hardening work are not
part of this release.

### Fixed

- Pool cleanup retires connections before closing them, so another request cannot
  acquire a connection already chosen for closure. Newly connected dedicated
  tunnels are classified before becoming visible to cleanup. An authentication
  reset during a buffered or streaming response remains effective for the next
  request on the same connection.
- NIO test fixtures respect thread confinement and close their owned resources.
  VPN re-sweep tests control their delays, and CI treats NIO threading and
  shutdown misuse as failures.

### Changed

- The proxy, DNS forwarder and tunnels run in one shared runtime host instead of
  the app's own copy. The app reaches it through typed clients; for the runtime
  it keeps edit drafts, presentation and UI policy, while composition, helper
  administration and updates stay with the app. Runtime control work runs off
  the main thread, so the menu, status and Stop stay responsive while the host
  is busy, for example while it builds a long Connections list. (#47, #79, #186)
- Lifecycle, configuration, runtime-service and proxy-recovery events come from
  typed values. Independent models check the lifecycle, admission/replay and
  verified-store owners; other event families are unchanged for now. (#180, #183)
- A settings change reaches the running proxy only after its save is confirmed
  on disk. A save that fails, or cannot be confirmed, is reported
  (`config.save_rejected`, `config.save_unverified`) and is not applied. A failed
  save cannot refuse Stop or Quit: Stop never waits for one, and Quit waits only
  within its ten-second total.
- If `config.json`, `platform.json` or `preferences.json` is changed outside
  Conduit, Settings no longer saves over it. It keeps your unsaved edit and asks
  you to reload. Reload checks the file and applies what it can, without
  overwriting the file. It discards unsaved Settings edits (#286).
- Start and Restart use the saved settings as they are when the Start begins
  preparing. A settings change saved after that can interrupt an unfinished
  Start. For example, enabling DNS while a proxy Start is applying can supersede
  that Start: DNS starts, the proxy Start clears what it had set up, and the app
  says the Start was interrupted. Conduit does not retry it; start the proxy
  again. 0.5.8 instead let that Start continue with the newer settings.
- Quit has one ten-second total for final saves and cleanup confirmation, and
  returns earlier when both finish. Final saves apply no new settings; cleanup
  that does not finish keeps its recovery records for the next launch.

### Compatibility

- Only one Conduit may use a settings folder at a time. A second app or
  `ConduitDaemon` on the same folder exits at launch without touching anything
  (`config.state_root_busy`). 0.5.8 and earlier do not take this lock, so quit
  the older app completely, and let it restore your proxy settings, before
  starting this version. Never run the two at once.
- Settings use fixed file names in the settings folder: `config.json`,
  `platform.json`, `preferences.json` and `platform-state.json`. The app already
  used these. `ConduitDaemon --config` still accepts a file named `config.json`,
  and uses its folder. A config file with any other name, or one outside an
  explicitly chosen folder, is now refused at launch
  (`config.state_root_refused`) with a message saying how to move or rename it.
  Nothing is copied or renamed, and the file is left as it was.
- Settings files are read strictly at launch and on reload: well-formed UTF-8
  JSON in the expected shape, at most 8 MiB for `config.json` and 128 KiB each
  for `platform.json` and `preferences.json`, with every list and value within
  its limit. Valid unknown fields are still accepted, and the first of a
  repeated key still wins. A file that fails is refused with a reason and kept unchanged;
  nothing in it is truncated or silently dropped. Files Conduit writes fit, but
  a hand-edited file that 0.5.8 accepted can now be refused.
- A runtime list, such as Connections, is captured whole up to 10,000 rows and
  4 MiB. A larger list shows as unavailable, with its total, instead of as a
  partial list.
- A settings save outside the app's Settings controls, such as a typed
  submission from a tool, refuses a probe timeout that is not a whole number of
  milliseconds or a direct-connect cache TTL that is not a whole number of
  minutes, instead of truncating it. The Settings fields already take whole
  units and are unchanged.

## 0.5.8

Settings fixes for 0.5.7 (#216). An app update through **Check for
Updates…**; the helper is unchanged and needs no reinstall.

### Fixed

- An edit that waits for its commit, such as adding a DoH provider or a DNS
  entry, shifted the whole app window: the sidebar got stuck scrolled, the
  section's scroll bar grew, and the "Listener changes apply…" note the edit
  brings up sat below the window edge. 0.5.7 placed the note as a bottom inset,
  which made the window content taller than the window. The note now floats over the bottom of the section. While it shows,
  the section leaves room under its last rows for the note's height, including
  when its text wraps.
- A "Configuration problem" warning on Overview stayed after the edit that
  caused it was fixed, until it was dismissed or Conduit restarted. A later save
  that validates now clears it; an error shown since is left alone.
- The Overview "active" counter read "Active 5 active". It now reads "5 active",
  or "5 (3 stalled) active" during a VPN flap.

## 0.5.7

Security fixes for the administrator prompt, the helper's DNS relay, direct
forwarding and the DNS forwarder (#213, #214); Settings that save as you edit
without rebinding the running proxy mid-edit (#176, #205); repair of a wiped
shell environment (#193); retries for platform writes that failed (#211, #212);
and fixes from the liveness audit (#207, #209, #210). An app update through
**Check for Updates…** plus a helper reinstall: helper protocol v5 is
unchanged, but the DNS relay fix is in the helper binary, so **reinstall it
once** from Settings → General → **Reinstall Helper** (one admin prompt), or
with `sudo ./install-helper.sh` from a source checkout. Until then the
installed helper keeps the old relay.

### Security

- Installing or removing the helper, and the password-prompt fallback used when
  the helper cannot be reached, wrote the privileged script to a temporary file
  and had the prompt run that file as root. Another program running as you
  could replace the file while the dialog was open. The script is now passed to
  `osascript` inline, so there is no file to replace. (#213)
- The helper's port-53 DNS relay accepted a reply from any sender that matched
  a pending relay ID, and the IDs were sequential. The relay's socket is now
  connected to its target, so the kernel drops other senders; IDs are random; a
  reply must match the question it answers; and a datagram that is not a
  single-question DNS query is not relayed. A refusal from a target that is down
  no longer drops the next query. Takes effect after the helper reinstall.
  (#213)
- A plain `GET https://…` request (not `CONNECT`) that routed DIRECT, through a
  No-proxy host, a PAC `DIRECT` or the DIRECT fallback, was sent in plaintext to
  port 80 with its cookies and `Authorization` header. Direct forwarding now
  takes only `http` and `ws` targets and answers anything else with 400 before
  dialling (`routing.direct_scheme_rejected`). `CONNECT` and upstream routing
  are unchanged. (#214)
- The DNS forwarder accepted an upstream UDP reply with any transaction ID as
  long as its question matched, so a forged answer could be served and cached.
  Each upstream query now carries a random ID, which is swapped back for the
  client's, and a reply must match the ID, the response flag, the opcode and the
  question. Anything else is dropped and logged as a possible spoof while the
  wait continues. (#214)

### Fixed

- Settings edits are saved once they pause for a second, not only when their
  section closes, so switching something off and on within one visit takes
  effect. An edit that would block a proxy start, such as a half-typed listen
  host, is held (`config.autosave_held`) until the next edit or until the
  section closes. Leaving a section saves at once, and a section close retries a
  platform change that did not land. Quit writes an unsaved edit without
  applying it, unless it would block the next start (`config.edit_discarded`).
  (#171, #176, #205)
- The running proxy sees only saved settings. Before, each keystroke reached it,
  so typing a listener port rebound the proxy at every pause, and a start
  between keystrokes bound the half-typed value. An edit that moves a listener
  (the proxy listener, DNS, the local PAC server or a tunnel) now waits,
  with a note and an **Apply** button, until you press Return, click Apply,
  leave the section or quit (`config.edit_committed`). Other edits keep the
  one-second autosave. (#205)
- The DNS forwarder always listens on 127.0.0.1, where the `/etc/resolver` files
  and the helper's relay send queries. A listen host of `::1` or `127.0.0.2` put
  it on an address nothing asked, so system DNS reached nothing. (#205)
- A wiped shell environment is noticed and repaired. Conduit's block in
  `~/.zshrc`, `~/.zprofile` and `~/.config/environment.d/proxy-manager.conf`,
  and the six launchd proxy variables, are compared with what was applied on
  wake, network, VPN and proxy-settings changes and every 5 minutes while the
  proxy runs with the switch on, and rewritten when they differ
  (`platform.environment_drift`, `platform.environment_repaired`), at most three
  times in 30 minutes.
  (#175, #193)
- Shell profiles are edited strictly: one that is unreadable, not UTF-8, over
  1 MiB, has ambiguous markers or changes during the write is left alone and
  reported (`platform.environment_file_skipped`). A launchd variable's prior
  value is recorded before it is overwritten, teardown leaves alone a variable
  Conduit never recorded unless it holds Conduit's own address, and each
  `launchctl` read gives up after 2 s. A No-proxy edit now reaches the
  environment and the manual-mode bypass list without a proxy restart
  (`config.advertised_bypass_changed`). (#192, #193)
- A system-proxy or environment write that fails, or lands only in part, after a
  settings change or a switch-on is reported (`config.reapply_failed`) and
  retried after 10 s, 60 s and 5 minutes. A retry never undoes a later
  switch-off or mode change. Moving the local PAC server repoints the system
  proxy at once instead of at the next drift repair
  (`config.advertised_pac_changed`). (#194, #212)
- A split-DNS entry file (`/etc/resolver/<domain>`) that could not be written or
  removed, for example while the helper refused callers, is retried once the
  helper answers again: at launch, after an install, on a Settings refresh, or
  from a status check that backs off from 60 s to 16 minutes while a repair is
  pending. This covers a VPN change, a start or stop, a config edit and the
  resolver switch, and a retry also removes files left for entries since
  deleted. A removal that failed while the VPN was down no longer leaves the
  domain pointed at servers only the tunnel reaches. A retry never falls back to
  a password prompt and waits out a busy helper (`platform.split_dns_failed`,
  `platform.split_dns_retry`, `platform.split_dns_repaired`). (#165, #211)
- A helper busy with another request is no longer reported as broken. A status
  check that times out reads as busy (`auth.privilege_helper_busy`): Settings
  keeps the last verdict, says it is checking again, re-reads after 15 s and
  offers no Repair button. (#197, #210)
- A health check still running when the health loop restarts can no longer free
  the new loop's slot, deliver its verdict or reschedule. A stale 503 could
  degrade a healthy runtime and start the recovery ladder
  (`health.result_superseded reason=restarted`). (#181, #207)
- Turning the transparent relay off while its periodic check was probing no
  longer brings it back (`tcp_relay.reassert_superseded`). (#199, #209)
- Platform-state journal failures are events, not only log lines: an unreadable
  journal (`platform.journal_unreadable`), a failed write
  (`platform.journal_write_failed`, `platform.journal_write_recovered`) and the
  0.1.x DNS-state import. (#191, #208)

### Changed

- The update preflight refuses a busy helper with exit 74 (`helper_busy`) and
  says to try again, instead of calling the helper unresponsive. An updater from
  0.5.6 or earlier, including the one that installs this release, does not know
  that code and shows its generic preflight failure; it still refuses, so try
  again once the helper is idle. (#210)
- The platform-state journal reads a versioned format and fails closed on a
  version it does not know: the file is kept as is, and writes and applies are
  refused. This release still writes the old format, so rolling back stays safe;
  a later release starts writing the new one. (#182, #208)
- CONNECT tunnel failure lines name their target. A timeout connecting to a
  cloud metadata address (`169.254.169.254`, `169.254.170.2`, `fd00:ec2::254`),
  which cloud SDKs probe every few minutes, logs at WARNING instead of ERROR and
  still emits `direct.connect_failed`. Coalesced failure summaries report the
  window they covered instead of always 60 s. (#170)
- The app bundle carries `LICENSE`, `NOTICE` and the license texts of SwiftNIO,
  Swift Collections, Atomics and System, and Sparkle, and `NOTICE` lists Sparkle.
  (#187, #188)
- Tests no longer touch the developer's shell profiles or launchd variables; a
  local `swift test` run had wiped Conduit's applied environment (#189, #190).

### Documentation

- `docs/events.md` lists every emitted event, and CI checks it against the
  sources (#179, #203). `docs/STYLE.md` gains the liveness rules, and
  `docs/liveness-audit.md` audits every time window against them (#178, #195).
  Owner decisions are recorded in `docs/decisions/`, also checked in CI (#177,
  #185, #204).

## 0.5.6

VPN transitions no longer leave dead connections behind (#153, #157, #162),
plus the fixes from the 0.5.5 log review (#150–#152, #154) and a faster,
steadier test suite (#166–#168). App-only update from 0.5.5: helper protocol
v5 and the helper's behaviour are unchanged, so it needs no reinstall.

### Fixed

- A confirmed VPN disconnect, reconnect or tunnel change now closes the
  connections it stranded at once, so clients reconnect along the new routing
  instead of waiting a minute or more for TCP to give up. A connection counts as
  stranded when its local address is gone or the kernel would now reach its peer
  through another interface; the check reads the kernel's routing without
  sending a packet. Sweeps run at once and again 2 s and 10 s later as routes
  settle, and a dial that completes over a removed path is closed on arrival
  (`connection.late_dial_retired`). A disconnect whose probe routes DIRECT still
  closes every upstream connection. Flaps keep every stream: sweeps wait out the
  flap, a transition's re-sweeps resume after it, and a flap with no re-sweeps
  owed closes only connections whose address did not come back. A split-tunnel
  reconnect keeps DIRECT connections that still go out over Wi-Fi. The first
  pass of a transition always emits `vpn.tunnels_migrated` with counts; later
  passes emit it when they close a connection or cannot check one.
- A connectivity probe, health check or recovery step that finishes after the
  VPN changed state no longer commits its stale verdict
  (`connectivity.probe_superseded`, `health.result_superseded`,
  `recovery.abandoned`), and a VPN report delivered out of order is dropped
  (`vpn.observation_stale`).
- A dial that completes after its connection pool was released is closed
  instead of leaking (#159), and a DIRECT HTTP request a sweep cut off is no
  longer counted as an origin failure (#161).
- The recovery ladder skips re-authentication while the upstreams are
  unreachable and names the real failure when it runs out of steps
  (`recovery.step_skipped`, `recovery.exhausted`) instead of suggesting the
  password changed (#152).
- A failed upstream exchange is reported once, naming its target and upstream
  (#151).
- `platform.location_restore` and related events keep location and service IDs
  readable instead of masking them as a token (#150).
- Startup prewarm no longer changes the active upstream: every upstream is
  prewarmed at once, and whichever dial landed last used to become the upstream
  the menu showed and failover started from (#164).

### Changed

- Expected failures log below error: a client-side reset or broken pipe on a
  tunnel logs at INFO and still emits `tunnel.relay_failed`. A DIRECT connect to
  a name that does not exist, an `.invalid` host or a refused loopback port,
  which logged at ERROR, now logs at WARNING and still emits
  `direct.connect_failed`; while DIRECT is expected (VPN off, no upstreams) it
  stays at INFO without an event, as before. The no-proxy
  defaults now include `169.254.*` and `172.16.*`–`172.31.*`; saved configs are
  not migrated (#154).
- NTLM computes its MD4 digest in Swift instead of CommonCrypto's deprecated
  `CC_MD4`, and the build is free of Swift 6.4 warnings (#166).
- The test suite runs in about 32 s instead of 207 s, and no test takes half a
  second (#167, #168). Timeouts and grace periods the tests waited out are
  injectable, with production defaults unchanged; host harnesses and the
  `--dev` instance no longer probe the machine's port 53; fixed sleeps became
  bounded waits on conditions, and several tests now check more than before.

## 0.5.5

VPN reconnect monitoring recovery (#140) and bounded PAC fallback chains
(#141). App-only update from 0.5.4; helper v5 is unchanged and needs no
reinstall.

### Fixed

- A failed first upstream probe after VPN reconnect or flap recovery now resumes
  connectivity monitoring instead of leaving health and retry loops stopped.
  The existing 15-second retry detects recovery without another VPN signal or
  an app restart. Strict upstream routing and established streams are retained.
  Structured retry scheduling/start/completion events make the recovery visible;
  `vpn-reconnect-reprobe` exercises the production timer and a live CONNECT.
- PAC routing now caps usable fallback entries with file-only `pacUsableRouteLimit`
  (default 32, validated 1–128). Excess routes are counted, never reordered or
  promoted into DIRECT, and diagnosed with coalesced `pac.routes_truncated`
  events. The cache keeps chains at the 128-route ceiling and each answer is
  trimmed to the limit configured when it is handed out, so changing the limit
  takes effect at once without invalidating answers or refetching the PAC; a
  limit-only config reload emits `config.pac_route_limit_changed`.
- NTLM fixed-width wire reads now tolerate unaligned `Data` storage. The
  sanitizer run exposed an alignment trap in the existing security-buffer
  regression; unaligned loads preserve endian and range-check behavior.

### Changed

- CI enforces the ProxyKernel import allowlist and `Process` ban with the
  compiler: imports come from `swiftc -emit-imported-modules` under debug and
  release conditions, naming `Process` in the kernel does not compile, and the
  built kernel object must not reference `NSTask`. The release workflow runs the
  check on the release build.
- `pac-slow-host` now observes gated evaluation and cache completion directly,
  joins background publication before clock advance, and treats deadline expiry
  as a failure instead of classifying cache misses from elapsed request time.

### Testing this release

- With the upstream proxy unreachable for the first probe after a VPN reconnect
  (for example, reconnect before the corporate network is fully up), Conduit
  should recover on its own within about 15 seconds of the upstream becoming
  reachable, without another VPN cycle or an app restart. The event log shows
  the retry being scheduled, started and completed.

## 0.5.4

VPN reconnect and Chrome stream recovery fixes from #138. App-only update
from 0.5.3; helper v5 is unchanged and needs no reinstall.

### Fixed

- Established upstream CONNECT and transparent tunnels observe outbound write
  failures and close the failed pair immediately. Fatal read errors also abort
  instead of waiting behind an unflushable peer queue, allowing clients to see
  EOF and perform their own reconnect. Healthy VPN-transition streams remain
  open; orderly remote EOF still drains queued response data, including when
  client bytes or read-flow callbacks race the closed socket. Client shutdown
  immediately releases blocked remote sockets and pool slots. Shared relay diagnostics
  include the failing operation and destination socket. The deterministic
  `vpn-existing-stream-failure` scenario reproduces both stale-socket paths on
  isolated TCP connections.

### Testing this release

- Keep Chrome open with an active download or streaming page, disconnect and
  reconnect VPN, then check both the existing page and fresh tabs without
  restarting Chrome or Conduit. Healthy connections should continue; a broken
  tunnel should close promptly so Chrome can retry or the page can be reloaded.
  Conduit cannot replay or resume an encrypted stream whose TCP socket failed.
- Repeat with a slow download and after closing its tab. Response tails should
  arrive intact, and canceled tabs should not leave blocked upstream sockets.
  Record VPN-cycle times and any stalls so they can be compared with Conduit's
  tunnel failure events. See [the usage test plan](docs/vpn-recovery-validation.md).

## 0.5.3

A release candidate for installed VPN/Chrome recovery, Kerberos KDC recovery
and safe update validation. App-only update; helper v5 is unchanged. This work
does not install or restart the serving app/helper.

### Added

- An explicit update install choice authenticates and preflights the actual
  candidate before Sparkle can stage installation: bounded ZIP expansion,
  bundle/version, Apple Silicon/minimum macOS, destination permissions, code
  signature, and the installed helper's caller policy and protocol. Failed
  checks keep the host running and have structured outcomes (#111).
- Preflight downloads have a 120-second resource deadline and 256 MiB ceiling;
  extraction is limited to 16,384 entries and 1 GiB, with one staging directory
  per host and no automatic retries. Interrupted preflight staging is replaced
  on the next attempt. Sparkle independently verifies its installation download.

### Fixed

- VPN reconnection revokes the old VPN-off DIRECT permission before PAC refresh or upstream probes await, so new intercepted/proxy-aware connections do not inherit stale routing. Existing tunnels remain open. `vpn-reconnect-routing` deterministically holds the probe and verifies an intercepted ClientHello uses the upstream before it completes.
- Browser PAC policy now follows configuration instead of VPN state. With enabled upstreams, a browser retaining its off-VPN PAC keeps entering Conduit, which makes the live direct/upstream decision; no enabled upstreams still advertise DIRECT. `browser-retained-pac` verifies fresh requests recover after reconnect without another PAC fetch. Old corporate PAC answers are invalidated before reconnect routing is published.
- Adding/re-enabling the first upstream or disabling/removing the last now refreshes the served browser PAC during hot reload, without restarting the listener. Local PAC reconciliation shares one dependency decision for routing, strict mode and enabled-upstream availability.
- CONNECT and transparent tunnel failures emit bounded `tunnel.relay_failed` diagnostics before their log: socket side, route/upstream, errno, relay age/idle time, observed bytes in each direction, and routing cause at attachment/failure. Transparent direct-connect failures also retain routing causes and dial duration.
- A confirmed Kerberos KDC-unreachable initial handshake can attempt bounded service-ticket acquisition in a fresh copy of the app/daemon, then retry once without restarting the serving runtime (#99). Failures retain NTLM fallback and emit recovery events. Cached raw-mechanism diagnostics now accompany independently rate-limited fallback logs without extra diagnostic requests. An undiagnosed minor-zero service-ticket failure explicitly reports `krb5_probe=unavailable`; credential absence remains identified by its fallback reason. Installed corporate-SSO recurrence validation remains outstanding.

## 0.5.2

An app-only update from 0.5.1 through **Check for Updates…**. The helper binary
is unchanged (v5), but **reinstall it once** from Settings → General →
**Reinstall Helper** (one admin prompt). A helper installed or reinstalled from
Settings before this release has no caller pin and accepts any program you run.
After the reinstall, Settings shows "Callers: Only Conduit builds signed like
this one…". A helper installed with `sudo ./install-helper.sh` already has
the pin.

### Fixed

- The first proxy start after an update asks for the Keychain password once,
  not twice. Each update is a new build that macOS asks about once, since the
  app is self-signed. An NTLM handshake could raise that prompt before the
  start read did, and the start read then dropped the answer and asked again.
  (#133)
- **Install Helper** in Settings pins the helper to the app, like the bundled
  installer. It used to copy the helper without writing the caller pin, so a
  helper installed only from Settings admitted any program of the console user,
  and reinstalling could not fix a pin that refused the running build. Settings
  now runs the app's own `install-helper.sh --source installed --app <this
  app>`, with one admin prompt. The pin is derived from the running app
  wherever it runs from, and a pin that would not accept that app is refused.
  "Not accepting this build" now offers **Reinstall Helper**, which re-pins;
  Settings shows who may use the helper after an install, and
  `helper.installed` records it. `install-helper.sh` gains `--app`. A dismissed
  password prompt on **Uninstall Helper** is now reported instead of read as
  success. (#121)

## 0.5.1

Bug fixes, and the first release delivered through **Check for Updates…**:
from 0.5.0 this is an app-only update. The helper is unchanged (v5) and needs
no reinstall.

### Fixed

- Plain-HTTP request bodies larger than the in-memory buffer (16 MB by default)
  reach the upstream whole. Before, a second chunk arriving while the spool file
  was still being created started a second spool, and the upstream received a
  truncated body. (#129)
- A client that hangs up after the upstream has answered is no longer counted
  as an upstream failure. Conduit used to answer it with a strict-mode No-proxy
  hint, a failure against the upstream's breaker and, with PAC
  `PROXY …; DIRECT`, a second copy of the request sent DIRECT. It is now one
  `request.client_closed` event. (#128)
- Strict mode no longer suggests a No-proxy entry when the upstream refused the
  request by policy (4xx) or proxy authentication failed, including a missing
  NTLM credential or Kerberos ticket. Hints stay for transport failures,
  timeouts, malformed responses and 5xx. Settings → Advanced says which
  failures qualify. (#130)
- Failures to create, write, finish or clean up a request-body spool file are
  reported as `request.body_spool_failed` and `request.body_spool_cleanup_failed`
  instead of being dropped. Stale spool files are swept off the event loop.
  (#81, #129)
- `pm-tls-check` exits 1 with an error on stderr when it cannot encode its JSON
  report, instead of printing nothing. (#126)

## 0.5.0

Conduit updates itself from GitHub Releases. Releases are Apple Silicon only
and signed with the project's release certificate, so the privileged helper can
pin them once and keep accepting later releases.

**Upgrading:** releases before 0.5 cannot update themselves, so install this one
by hand. Then run the bundled installer once so the helper pins the release
certificate:

```sh
sudo /Applications/Conduit.app/Contents/Resources/install-helper.sh --source installed
```

The helper itself is unchanged (v5); only the pin it is installed with is new.
Later releases arrive through **Check for Updates…**. See
[release installation](docs/release-installation.md).

### Added

- Self-update from GitHub Releases (#111). **Check for Updates…** in the app
  and menu bar menus, and an opt-in daily background check in General →
  Updates. Updates are Sparkle 2 archives, each verified against the Ed25519
  update key embedded in the app before it is unpacked. Installing is always
  your choice: Conduit quits through its normal path, which restores managed
  proxy and DNS settings, and Sparkle replaces and relaunches it. Sparkle runs
  only in the nested "Conduit Updater" process, which the helper's caller pin
  refuses. New events: `update.*`, `lifecycle.version_changed`; the app keeps
  `update-state.json` beside its config.

### Changed

- Release packages are Apple Silicon (arm64) only. Intel Macs are no longer
  supported; 0.4.1 is the last release with an x86_64 package.
- Releases are signed with the project's self-signed "Conduit Release Signing"
  certificate and the hardened runtime instead of ad-hoc, so a privileged
  helper can pin them. The pin `install-helper.sh` writes now admits the
  installed app's certificate or the release certificate, so a helper pinned
  once keeps accepting later GitHub releases, and locally signed builds keep
  working beside them. A helper pinned to a local build only needs one run of
  the bundled installer; **Install Helper** in Settings still writes no pin.
  See docs/release-signing.md for key custody, rotation and loss. (#111)

## 0.4.1

Bounds same-location repair of managed proxy settings, so Conduit cannot get
into a write loop with a VPN client or MDM profile that keeps re-applying its
own proxy settings. No helper change: the 0.4.0 helper v5 stays installed, and
only the app needs updating.

### Fixed

- Same-location repair of managed proxy settings is bounded. A VPN client or MDM
  profile that re-applies its own proxy settings after every Conduit write can no
  longer hold both in a write loop: past 4 repairs in 60 s per location, its
  settings stand and `platform.location_contended` reports the conflict once.
  One repair pass is scheduled for when the window reopens. A pass that wrote
  nothing does not count; a partial apply does, and services already applied are
  not rewritten, so a failing sibling service cannot loop. Start and stop are
  not limited. (#116)

### Documentation

- Network-location recovery is recorded as validated on macOS 26 with the
  corporate VPN client; macOS 27 remains untested. Profile associations (#114)
  and opt-in location switching (#115) are tracked separately.

## 0.4.0

Network-location-safe proxy/DNS recovery, helper v5, and recovery of managed
proxy settings after helper upgrades and VPN rewrites. Both runtime hosts share
the same policy; profiles and automatic location selection remain future work.

**Upgrading:** reinstall the privileged helper from this app before enabling
managed macOS proxy or system DNS settings. Helper v5 accepts legacy v3/v4
requests; new location-scoped writes require v5 and never fall back to
AppleScript or service-name commands. The installer is included in the app
resources; see [release installation](docs/release-installation.md).
Stop this version and complete proxy/DNS restoration before rolling back to an
older client while scoped journal records exist. Config and saved credentials
remain in their existing locations.

### Network location recovery

- Proxy and DNS prior state is keyed by stable location/service IDs. External
  location switches restore inactive locations and reconcile the active one while
  retaining existing VPN, direct-routing and split-DNS policy. Expected-value
  comparisons preserve later external edits; rename/deletion, interrupted recovery,
  failed reapplication and loginwindow cleanup remain recoverable and observable.
- Manual system-proxy bypass lists share the helper's bounds: 256 entries,
  253 UTF-8 bytes per entry, and 8 KiB encoded aggregate size. Configuration
  warnings identify oversized lists; routing and PAC proxying remain available.
- An unreadable journal triggers recognized loopback residue cleanup while keeping
  the corrupt file intact. Unknown prior state is surfaced, and new application
  waits for journal repair, including environment and resolver publication.
- Location observations wait for in-flight start/stop work before reconciling.
  Deferred loginwindow DNS restoration still stops the privileged relay.
- Legacy service-name records never restore their values into a guessed location.
  Exact Conduit loopback residue is removed across locations; ambiguous legacy DNS
  residue returns to DHCP. Profiles and automatic location selection remain later
  work. Controlled macOS 26/27 corporate-VPN checks are required before deployment.

### Fixed

- A failed proxy/PAC write at startup is retried when a compatible helper becomes
  available. VPN/path reports and wake also reconcile managed proxy settings even
  when the macOS location is unchanged. Corporate PAC rewrites can no longer
  silently leave applications bypassing Conduit's Kerberos/NTLM authentication.
  Matching settings cause no writes; pending work is coalesced and a later stop
  supersedes it. Existing listeners and active connections stay running.

### Distribution

- ARM and Intel ZIP/DMG workflows and optimized PAC checks are part of main.
  The downloaded app includes the helper installer for upgrades without Xcode.
  Packages remain ad-hoc signed and are not notarized; locally signed source
  builds can retain their existing helper caller pin.

## 0.3.4

**Upgrading:** this release changes the helper, so reinstall it. To also turn on caller
identity, in this order:

1. Run `scripts/create-signing-identity.sh` once, as yourself. It asks for a one-time
   transfer passphrase, and macOS asks for it again in its import dialog.
2. Rebuild and install the app with `./bundle-app.sh --release --install`. Answer
   "Allow", not "Always Allow", when `codesign` asks to use the key.
3. Run `sudo ./install-helper.sh`; its summary says `Callers: ENFORCED`.

Without the identity, the app is signed ad-hoc as before, and the new helper keeps the
console-user rule and logs that identity is unenforced. Once the pin is installed, the helper refuses any build not
signed with the pinned identity, including every earlier release, which was signed
ad-hoc; to roll back past this release, reinstall the older release's helper too, which
drops enforcement.

Routing changed in two ways worth watching after the upgrade (see Changed). With strict
mode on, the default, a host that used to go direct because it answered a direct probe
now goes through the upstream. A `routing.strict_direct_reachable` event names each host
that failed through the upstream but answers directly; add it to No-proxy hosts if it
should not use the proxy. A frequent `pac.no_usable_route` means the PAC answers in a
form Conduit cannot route by.

### Security

- The privileged helper can now require its callers to be Conduit, not merely a process
  of the console user. `install-helper.sh` pins the leaf certificate that signed
  `/Applications/Conduit.app`, with the app's and `ConduitDaemon`'s identifiers, in a
  root-owned `/Library/Application Support/io.github.srps.Conduit/helper-callers.req`. The
  helper reads each peer's audit token from the socket, checks its code against the pin
  with the Security framework before reading the request, and requires the hardened
  runtime so the genuine app cannot be injected into. A refused caller gets the existing
  `unauthorized` refusal with a message naming the fix, so older apps handle it too. A
  pin that is not root-owned or is writable by others refuses every caller rather than
  falling back to the uid rule. Every connection leaves one unified-log line with the
  caller's signing identifier, cdhash prefix, pid, command and outcome. The console-user
  rule, logout teardown and fast user switching are unchanged. (#46)
- `bundle-app.sh` signs with the "Conduit Local Signing" identity and the hardened
  runtime when that identity is in the keychain, and warns loudly when it falls back to
  ad-hoc. `scripts/create-signing-identity.sh` creates the identity without the private
  key or its passphrase ever touching disk or a command line unencrypted.
- Settings tells a build the helper's pin refuses apart from a user it refuses: it shows
  the helper's message and how to fix it, and no longer offers a "Reinstall Helper" that
  cannot change the pin.
- In gateway mode, outside strict mode, a request for a blocked metadata or loopback target
  no longer triggers a background direct probe of it before being refused. Every direct
  probe now resolves first, connects to nothing when any address is blocked, and emits
  `routing.probe_blocked`. A result found outside gateway mode is never reused in it, each
  resolved address is tried in turn, and one deadline covers the lookup and every connect.
  (#93)

### Changed

- Routing now fails closed to the upstream when PAC gives no usable answer. A PAC answer
  that is empty, holds only entries Conduit cannot use, fails, times out, is refused under
  load, comes from a PAC that has not loaded yet or was replaced mid-evaluation, now
  routes through the configured upstreams: no DIRECT, no direct-reachability shortcut and
  no PAC direct fallback. Before, the CFNetwork adapter turned an answer it had emptied
  into DIRECT, and the other failures let the reachability shortcut send the request
  DIRECT. CFNetwork silently drops Chrome-style `HTTPS`, `HTTP`, `SOCKS5` and `QUIC`
  directives, so a PAC returning only those used to bypass the proxy. The new
  `pac.no_usable_route` event says why, once a minute per reason. `SOCKS` entries are
  rejected as unsupported on every listener, a `DIRECT` left first only by removing
  rejected entries is used only where direct fallback is allowed, and `HTTP`, `HTTPS`,
  `SOCKS4` and `SOCKS5` directive strings are no longer mapped to a plain proxy or SOCKS.
  Explicit `DIRECT`, force-proxy and No-proxy rules route as before. (#49, #50)
- Strict mode no longer takes the direct-reachability shortcut: a host that answers a
  direct probe is no longer sent DIRECT, and strict mode makes no background probes. When
  a strict-mode request fails through the upstream, Conduit probes the host once and, if
  it answers, emits `routing.strict_direct_reachable` suggesting a No-proxy entry; the
  request is not retried directly. Outside strict mode the shortcut is unchanged. (#87)
- A PAC answer is now cached for 10 minutes instead of 60 seconds, and once it is a
  minute old it is served at once and evaluated again in the background, one evaluation
  per host at a time. A host whose PAC evaluation is slow (Outlook's EWS host took 0.5 to
  1.6 s) no longer makes a request wait for it about once a minute. A refresh that fetches
  the same script keeps the cached answers; a different script, a VPN transition or a
  material network-path change drops them. A path change keeps the loaded script, so
  requests are still routed by it while the PAC is fetched again. (#34)

### Fixed

- A Kerberos ticket that is present, with no service ticket to be had for the upstream
  proxy (the KDC unreachable over a degraded VPN, or no registered SPN), is no longer
  reported as a missing credential. macOS SPNEGO answers `GSS_S_BAD_MECH`, minor 0, for
  both, and Conduit took it for "no TGT": it told the user to run `kinit` or ask IT for
  the SSO profile, skipped automatic recovery, and let every queued handshake re-run the
  failing ticket request past the GSS gate's cooldown. On that code Conduit now asks GSS
  whether a default Kerberos credential exists. When one does, the failure names the
  service ticket and the likely causes, counts as unreachable so recovery runs, and cools
  the gate down; an NTLM fallback with a saved password answers at once instead of after
  the retry waits meant for a returning credential. (#73)
- Starting and stopping the proxy and the DNS forwarder no longer hold the main thread
  while the system proxy, environment variables, resolver files and system DNS are applied
  or cleared: 15 to 30 helper round trips and `networksetup` reads on a machine with
  several services, during which the menu and the window stopped drawing. The work runs on
  the host's serial platform queue in both the app and the daemon, in the same order as
  before. A stop issued while a start is applying lands after it, and the start stops at
  its next step and goes no further (no DNS forwarder, health timer, save or
  notification), recorded as `lifecycle.superseded`. A repeated start or stop while the
  same one is out joins it (`lifecycle.coalesced`) instead of queueing another teardown. A
  settings change or reload waits for a start or stop in flight and is reconciled after
  it. Quit waits at most 5 s for that work before it clears
  (`lifecycle.termination_drain_expired`). A restart that a stop overtakes no longer
  reports "Proxy Restarted". The proxy, resolver and environment managers serialise their
  own operations, as the system DNS manager already did. (#47)
- The daemon host now runs the app's launch crash recovery. A daemon killed with the
  system proxy or system DNS applied used to leave the machine pointed at its dead
  listeners, with the helper's `:53` relay forwarding to a dead forwarder, until its next
  start or stop, which in runtime-host mode might never come. Now it restores both from
  the journal at launch, off the main actor, before it touches any surface or reports
  ready, and adopts or removes resolver files an earlier release wrote. A daemon whose
  config fails to load still runs the journal restores before it exits, as the app does.
  (#17, #88)
- A network-path update that changes nothing material no longer resets the DNS
  forwarder's DoH transports or refetches the PAC. macOS reported such updates about
  every 75 s for hours with nothing moved, and each one dropped in-flight DNS queries.
  Status, the set of interfaces, the set of gateways and IPv4/IPv6/DNS support decide; a
  Wi-Fi roam to a new gateway still acts. Expensive and constrained (hotspot, Low Data
  Mode) do not, since they change no route. The system DNS reconcile still runs on every
  update, because a VPN client can rewrite service DNS without a material path change.
  (#101)
- A direct route whose origin fails (a host that does not resolve, refuses or times out)
  no longer counts toward the upstream error-rate alarm; one app retrying a PAC-DIRECT
  host that returned NXDOMAIN raised `error_rate.alarm` and re-probed the upstreams.
  Every failure still counts in the request metrics. A dial to a link-local address
  that another dial is still waiting on now joins it instead of opening a second
  two-second attempt. (#100)
- Connecting the VPN no longer keeps routing by the PAC answers from before it came up.
  A PAC loaded at login, before the VPN client connected, went on answering with its
  off-network proxies (`policy-detection…:80`, `localhost:80`) until the next network
  change or the 60 s route cache expired: a burst of failed CONNECTs, a high-error-rate
  alarm and false strict-mode hints on every reconnect. A VPN coming up, at cold start or
  after an outage, and a VPN going down for good now drop the cached routes, the loaded
  script and any evaluation or fetch in flight (`pac.routes_invalidated`), then fetch the
  PAC again whatever its failure backoff. Until it loads, requests go through the
  configured upstreams. A flap keeps the PAC as it is. Both the drop and the reload
  (`Reloaded PAC routing rules … after vpn_connected`) are logged at notice. (#96)
- A PAC refresh that finds another one running now waits for it to finish instead of
  returning at once, so proxy start, a configuration reload, a wake or a VPN transition
  continues with the new evaluator installed, or with its failure known. A cancelled
  caller stops waiting without cancelling the fetch the others wait on; the per-request
  background refresh still never waits. (#39)
- The NTLM fallback no longer reads the Keychain on every handshake (1,248 reads in one
  day of use), and a failed read is no longer silently ignored. The saved password is
  read once, at proxy start when one is saved, and kept in memory until it is saved or
  cleared, the proxy restarts, or the upstream rejects it. Any Keychain access prompt
  (expected after each update of the self-signed app) now appears once at start instead
  of in the middle of a burst of requests. A handshake waits at most 2 s for a read that
  is still out; past that it goes without NTLM, and the prompt no longer holds up the
  proxy. A read that fails is reported as `auth.credentials_unavailable` with a reason
  (`not_found`, `denied`, `interaction_not_allowed`, `invalid_payload`, `read_pending`,
  `status=<n>`), once a minute; a refused prompt is not shown again until you re-save the
  password or restart the proxy. (#98)
- Strict mode no longer suggests a No-proxy entry for a host that failed only because a
  VPN transition was settling. Every `routing.strict_direct_reachable` in three days of
  use came within seconds of a VPN connect or disconnect, and following them would have
  routed Microsoft 365 around the proxy. No hint probe runs during a flap hold, in direct
  mode, while a VPN change is being handled, or for 15 s after a VPN connect or
  disconnect or a direct-mode change such as upstreams recovering. (#97)

### Logging

- Launch recovery reports what it decided for each surface (system DNS, system proxy,
  legacy resolver files): `platform.launch_recovery_restored`, `_nothing_to_do`,
  `_declined` (a live listener still serves the recorded settings), `_discarded`,
  `_adopted`, `_skipped` and `_failed`, in both the app and the daemon. Until now the
  managers only logged. (#88)
- `auth.kerberos_failed` reports a Kerberos failure that has no NTLM answer to fall back
  on, on the initial handshake leg or a continuation GSS rejects, at most once a minute
  per upstream host and reason. (#75)
- "PAC evaluation took Nms for <host>" is reported at most once per host every 10
  minutes, with a count of the slow evaluations held back, and is derived from the new
  `pac.evaluation_slow` event. A failed background re-evaluation is
  `pac.revalidation_failed`. (#34)
- `network.path_changed` names the fields that changed (`changed=`, and one
  `field=old->new` token each) and how many unchanged updates came before it, and its log
  line moves from info to notice, so proxy.log says why the DNS transports were reset.
  Unchanged updates are counted in a coalesced `network.path_unchanged` (at counts 1, 2,
  4 … 64, then every 64th). (#101)
- Connect failures (`Direct connect to … failed`, `CONNECT tunnel failed`, `Proxy
  exchange failed`) are logged once per target and failure kind a minute, then as one
  summary line with `suppressed=N`; their events carry the same bound and a new `kind=`
  field. `direct.link_local_refused` is emitted once per remembered timeout. (#100)
- The "Kerberos unavailable for <host> (<reason>); falling back to NTLMv2." line and its
  `auth.kerberos_fallback_ntlm` event are reported at most once a minute per upstream host
  and reason instead of on every handshake, with `suppressed=` counting the fallbacks held
  back since the last one. On 2026-09-28 this line was 1,248 of the log's lines. Both
  events, and the line, now carry the GSS `major=` and `minor=` codes, and `krb5_error=`
  with the Kerberos error's name when the minor is one Conduit knows. (#99)
- SPNEGO reports a failed service-ticket request as `BAD_MECH` with minor 0, which says
  nothing about the cause. When that happens, Conduit now asks the Kerberos mech directly
  for the same service principal, at most once per host a minute. The answer appears as
  `krb5_major=`, `krb5_minor=` and `krb5_error=`, for example
  `KRB5KDC_ERR_S_PRINCIPAL_UNKNOWN` or `KRB5_KDC_UNREACH`. The extra request is diagnostic
  only and never changes whether the handshake uses Kerberos or NTLM. (#99)
- `routing.strict_direct_reachable_suppressed` records a strict-mode hint that was not
  probed because routing was changing (`reason=vpn_transition`, `flap` or `direct_mode`),
  once per reason and transition and then at most once a minute, with `suppressed=N`.
  (#97)

### Development

- The daemon host takes its credential store as an argument, as the app already did, so a
  daemon over `FakeMachine` in tests no longer reads or writes the login Keychain. (#83)
- `pm-sim` gains `lifecycle-stop-overtakes-start`, `helper-caller-identity`,
  `pac-unsupported-only` (a PAC with no usable answer routes through the upstream and
  never reaches the origin directly), `strict-direct-reachable`, `network-path-churn`
  (20 identical path updates reset nothing; a gateway roam resets once) and
  `direct-failure-storm`.

## 0.3.3

A maintenance release that finishes the bounds on the privileged helper: the child
processes it runs, and the app's wait for its reply. It also moves the first of the app's
helper work off the main thread, makes the port-0 DNS forwarder bind its UDP and TCP pair
together, and gives the app window its title bar back.

**Upgrading:** reinstall the helper (`sudo ./install-helper.sh`) to get the bound on its
child processes. The helper protocol did not change, so the 0.3.3 app works with a 0.3.2 or
0.3.1 helper in the meantime, and gives up on one that is held after 40 s instead of
waiting for good.

### Security

- The helper bounds the children a command runs (`networksetup`, `ifconfig`) with one
  monotonic deadline, 20 s for all of them together. It used `waitUntilExit`, so a child
  that never returned held the helper's single accept loop, and with it every later client,
  including the teardown that restores proxy settings at logout. Both pipes are read while
  the child runs, output past 64 KiB is dropped rather than left unread, and a child still
  there at the deadline gets `SIGTERM`, then `SIGKILL`, each wait bounded. A deadline fails
  the command, the lenient pre-protocol-4 ones included. Requires a helper reinstall. (#47)
- The app's side of a helper transaction has a deadline too: connect, request and reply
  run against one monotonic 40 s budget built from the helper's own worst case. Every step
  used to block unbounded on the calling thread, which for most callers is the main one. A
  transaction that runs out is unreachability: the command degrades to the admin-prompt
  fallback with `auth.privilege_helper_degraded` naming the timeout, and the helper's
  status reads "not responding". The app sends the helper one request at a time, so a
  request of its own never waits in the helper's backlog with its deadline running, and
  the wait for that turn has the same budget: a caller is held for 80 s at most. (#47)

### Fixed

- The DNS forwarder started on port 0 (`pm-proxy --dns-port 0`, `pm-sim`, the tests) binds
  UDP first and puts TCP on the number UDP got. An ephemeral UDP port does not reserve its
  TCP twin, so another socket could already hold it, and the forwarder warned and served UDP
  only, with `tcpListeningPort` nil. It now releases the UDP port and binds the pair again
  on a fresh one, up to eight times, and the start fails if none is free on both. A
  configured port keeps serving UDP only when its TCP side is taken. (#57)
- The app window's title sat on top of scrolled rows in Overview, Shell Environment, General
  and Advanced, the sections whose scroll view reaches the top of the pane. The window helper
  behind "Keep window on top" also made the title bar transparent and hid the title, which the
  0.1 dashboard needed and the single app window does not. The title bar is now the
  system's, with an opaque edge that rows scroll under.
- The DNS relay restart after a failed liveness probe, the system DNS reconcile that
  follows every wake, network change and VPN transition, and the helper install and
  uninstall ran on the main actor, so the window stopped drawing for as long as the helper,
  `networksetup` or the password dialog took. They run on a platform work queue now, one
  of each in flight. `SystemDNSManager` serialises its operations, and a relay restart that
  finds the surface released by a stop in the meantime starts nothing. The start and stop
  paths, the reconciler's flag actions, the VPN entry-file gate and quit cleanup still wait
  on the main actor, bounded by the deadlines above. (#47)

### Logging

- `dns.listener_port_retry` reports each port-0 pair that was given up, and
  `dns.tcp_listener_unavailable` reports a forwarder left without a TCP listener, whether it
  serves UDP only or failed to start. Until now the only trace was a warning line.
- `dns.listener_port_release_failed` reports a port-0 rebind that stopped because the UDP
  port it was giving up could not be closed. The start fails with that error rather than
  binding a second pair beside a socket that may still be answering.

### Development

- `pm-sim dns-ephemeral-pair-rebind` takes the TCP port in the gap between the two binds
  with a real listener and checks that the pair moves together, that one retry event names
  the port given up, and that both transports of the new pair answer.
- The app and the daemon host count their observer hops onto the main actor, and the
  orchestrator work those handlers start, in `ObserverDeliveries`, so a test awaits
  `deliveries.drain()` instead of polling the snapshot or sleeping 50 ms. Launch recovery's
  join is open to the harness as well: recovery restores the machine and then releases the
  journal, and `testLaunchRestoresTheProxyACrashedRunLeftBehind` polled for the first and
  asserted on the second, failing four runs in twenty. (#19)

## 0.3.2

A maintenance release from the September 17–19 source review: two ways a client or an
upstream could crash the proxy, request-line and CONNECT-framing hardening, lost
server-first tunnel bytes, an exchange that could hang for good, and descriptor-lifetime
fixes in both of the helper's relays. It also carries the soak-race and relay fixes that
followed the 0.3.1 triage.

**Upgrading:** reinstall the helper (`sudo ./install-helper.sh`). Both relays and the
helper's request handling changed, and the installed helper keeps the old code until it is
replaced. Nothing in the helper protocol changed, so the 0.3.2 app works with a 0.3.1
helper in the meantime.

### Security

- A CONNECT whose client sent tunnel bytes before the `200` could terminate the proxy:
  removing the HTTP decoder forwarded its leftover raw bytes into a typed handler that was
  still installed. Direct and upstream paths now remove the typed handlers and install both
  relays before the decoder releases anything. (#43)
- A malformed upstream CONNECT response could reach a trapping buffer operation, and the
  parser mixed character counts with byte offsets. The handshake now uses bounded,
  byte-oriented framing with checked lengths. It rejects malformed status lines and
  headers, signed or oversized lengths, duplicate or conflicting framing and unsupported
  transfer codings, emits `connection.upstream_invalid_response`, and fails the attempt
  with the pool slot released. Any `2xx` establishes the tunnel, and bytes after it are
  tunnel bytes, never parsed as a response.
- Direct HTTP and Upgrade forwarding decoded escaped path characters before writing the
  request line, so an encoded delimiter could become HTTP syntax at the origin. Both paths
  now write the encoded origin-form target as the client sent it; literal controls and
  spaces are refused before URL parsing. Query order, duplicates and empty delimiters are
  preserved.
- A direct forward of an absolute-form request sends the target's authority as `Host`
  (RFC 9112 §3.2.2). It used to keep the client's `Host`, so `GET http://a/` with `Host: b`
  was routed by `a`'s rules and served by the origin as `b`. Requests to an upstream proxy
  are unchanged, because that proxy applies the same rule.
- The helper bounds a whole request and a whole reply with a monotonic deadline, 5 s and
  1 MiB, over a nonblocking descriptor. The old 5 s receive timeout restarted with every
  byte, so a staff-group peer sending a byte every few seconds could hold the helper's
  single accept loop, and with it every other client. A peer whose refusal no command could
  change (root, not the console user, nobody remembered at the loginwindow) gets 1 s and
  64 KiB, and its request is never decoded. Requires a helper reinstall. (#47, helper side)
- The helper's UDP relay closed its sockets outside the lock while its loop could sit
  between `poll` and `recvfrom`/`sendto`. Descriptor numbers go to the next socket opened,
  so an evicted loop, running as root and relaying DNS, could read another socket's
  datagram and forward it to its own target. Every read and send now happens under the
  lifecycle lock after a generation check, and `stop()` closes under the same lock.
  Requires a helper reinstall.
- The TCP relay had the same defect: `stop()` closed registered sockets before the owning
  worker's last read or write, including a worker that had not started yet. Descriptors
  stay owned until their worker finishes. Requires a helper reinstall.

### Fixed

- An upstream that closed a kept-alive connection just as a request was written to it left
  the exchange pending for good. A clean close raises no error, the response timeout had
  already been cancelled, and nothing else completed the promise, so the caller never
  returned and the pool slot was never released. The exchange now fails with `.eof`, which
  the pool retries on a fresh connection for an idempotent request. A streamed response
  that ends with the upstream's close, which is how a response with no length ends, still
  completes normally.
- Bytes an origin sent first through an upstream CONNECT could be lost: those in the same
  read as the `2xx` were discarded with the handshake handler, and those arriving before
  the consumer's relay was installed fell off the pipeline. SSH banners and SMTP or FTP
  greetings through an upstream proxy were lost and the client hung, on HTTP CONNECT,
  SOCKS5, proxied port tunnels and the transparent proxy alike. A `2xx` now pauses upstream
  reads, and every consumer installs its relay through `CONNECTCoordinator.attachRelay`,
  which hands the held bytes over once and in order.
- Numeric IP addresses resolve without entering the blocking hostname-lookup queue, so a
  tunnel to a literal no longer waits behind slow DNS. An explicit IPv6 literal bypasses
  the global IPv6-availability check, which keeps loopback and scoped addresses usable
  without a routable IPv6 interface. An out-of-range port fails before the `UInt16`
  conversion.
- A streamed HTTP response through the upstream finished on the client channel's event
  loop while the upstream loop was removing the same handler; ThreadSanitizer reported the
  race in the scheduled soak. The finish now hops to the handler's loop.
- The helper's DNS and port-443 relays identified a loop that exited on its own by its
  descriptor numbers. `stop()` closes those and the next `start()` gets the same numbers
  back, so the evicted loop could close the fresh relay's sockets a moment after a restart.
  Each start now has a generation, the TCP relay's session tracker belongs to one start,
  and an accept that completes after `stop()` starts no session.
- The TCP relay's accept loop polls once a second instead of ten times, like the UDP
  relay. The interval only bounds how long an evicted loop lingers.
- `install-helper.sh --source` takes exactly one of `installed|local|release|debug`, refuses
  a missing or repeated value, and checks its arguments before the root check. The bare-word
  form is gone.

### Logging

- A network-path update emits one `network.path_changed` event carrying the path, whether
  it is satisfied, and both decisions (DNS transport reset, PAC refresh or skip) before the
  log line and the actions; `pac.refresh_skipped` is folded into it.
- An upstream CONNECT or exchange failure emits `upstream.tunnel_failed` or
  `upstream.exchange_failed`, and an unexpected direct-connect failure emits
  `direct.connect_failed`, before the error line. Expected failures (VPN off, a memo repeat,
  a transient path change) stay info lines with no event. `docs/events.md` catalogues these
  and the events 0.3.1 added without documenting.
- A request the pool refused locally reports `connection.pool_exhausted` and gets no
  upstream failure event, whatever the network cause around it.

### Development

- `pm-sim` results carry named assertions, and a failed or missing assertion, an empty
  result or a thrown setup error fails the process. `pm-sim all` runs every scenario from
  one list, 37 of them including the DNS scenario it used to omit, each under a watchdog,
  and is a CI step. Notes and early-close metrics no longer decide anything. (#51)
- New scenarios: `connect-early-direct`, `connect-early-upstream`, `server-first-connect`
  and `server-first-socks5`, each checking exact bytes and the selected route.
  `scripts/test-http-wire-target.py` checks request targets and `Host` on the wire.
- The `flood-slow-drain` fake origin half-closes after its burst. It used to close fully,
  the client's late request bytes drew a reset, and the fake upstream lost the unread part
  of the burst. The proxy delivered every byte it was given; the gate's first run on `main`
  caught the fixture.
- `pm-sim direct-mode-silence` asserts on the request outcome, the failure event and the
  log level instead of matching log text.
- Timing tests wait for observed events instead of fixed sleeps, and the DNS fixtures await
  teardown before their event loops shut down.

## 0.3.1

A maintenance release: the fixes from twelve days of the installed app's log, the
trust-boundary and resource-bound fixes from the September source review, and a dev
instance that runs beside the installed app. It also repairs the install scripts, which
had shipped a stale build since the Xcode 27 update.

**Upgrading:** reinstall the helper (`sudo ./install-helper.sh`) so a logout can tear the
proxy down. Credentials now go only to upstreams listed under Upstreams, so an endpoint a
PAC names but the list does not must be added there to authenticate. Outside gateway mode
the proxy binds only to loopback. A `config.json` that fails to load is no longer replaced
with defaults: the app opens on the error and waits for the file to be repaired.

### Fixed

Findings from twelve days of the installed app's `proxy.log` (2026-09-05 to 09-16).

- Upstream connects on the data path have their own budget, `upstreamConnectTimeoutSeconds`
  (default 5 s, floored at 500 ms), editable under Advanced > Failover & Circuit Breaker as
  "Upstream Connect Timeout". The pool used to borrow the probe timeout, and a profile tuned
  to 500 ms for snappy probes failed 56 CONNECTs in one day against a corporate proxy over
  VPN that merely took longer than that to answer a SYN. The probe field is now labelled
  "Probe Timeout" under "Probes & Direct Connect", with help text saying what it bounds.
- The helper lets the last console user undo at the loginwindow: remove resolver files,
  clear the system proxy, stop relays. A logout used to hit "waiting for a login session"
  on every teardown call, leaving the Wi-Fi proxy pointed at a listener that no longer
  existed until the next launch. Setting a value still waits for a session, so a restore
  at logout clears the proxy instead, and a redirected system DNS goes back to DHCP rather
  than staying on a stopped 127.0.0.1 relay; the recorded settings are restored at the next
  launch. A different user's process is still deferred. The helper seeds the console user
  at start, so one restarted mid-session admits the logout teardown too. Requires a helper
  reinstall.
- A Kerberos handshake whose credential is momentarily unavailable is retried twice at
  750 ms before failing; after a retried handshake still fails, further handshakes to that
  upstream fail at once for 30 s. The SSO extension takes a moment after a VPN reconnect
  to hand the ticket back, and every CONNECT in that window used to fail outright.
- The recovery ladder is not run for a missing credential. Closing connections, resetting
  auth, switching upstream and recycling the listener cannot supply a ticket, and the
  ladder ended by suggesting the password had changed. One warning names the state; the
  health loop keeps checking until a ticket appears.
- The error-rate alarm has a 30 s cooldown and spends the failures that raised it. It used
  to re-arm as soon as the probe returned, eight times in four seconds.
- Network-path updates are debounced for 2 s and carry whether the path is satisfied; an
  unsatisfied path still recycles the DoH transports but does not fetch the PAC. A dark
  wake produces several updates, each of which used to start a `curl`.
- A forced PAC refresh no longer overlaps one in flight, and a failed fetch backs off
  (30 s doubling to 10 min) for path-triggered refreshes. Wake, VPN reconnect and user
  action still fetch at once, and a changed URL always fetches.
- Direct connects to link-local literals (169.254/16, fe80::/10) get a 2 s budget instead
  of 10 s, and a timeout is remembered for 60 s so the next attempt fails at once. A cloud
  SDK probing the metadata endpoint held a connection for 10 s on each of 178 attempts.

### Security

Fixes from the source review of 2026-09-09 (`docs/archive/review-2026-09-09.md`), recorded in
`docs/archive/security-fixes-2026-09-09.md` and `docs/fix-resource-bounds-2026-09-10.md`.

- Credentials go only to configured upstreams. The authenticator is built for the upstream
  the request is going to, matched by host (case-insensitive) and port against the enabled
  entries in Upstreams; an endpoint a PAC names that is not listed emits
  `auth.upstream_not_trusted` and gets no handshake. There is no fallback to the first
  configured upstream.
- A configuration that fails to load is rejected, not replaced with defaults. Corrupt JSON,
  an unsupported future schema or an unreadable file stop `pm-proxy`, `pm-dns`, `pm-tunnel`
  and the daemon with `config.load_rejected`; a rejected reload keeps the previous
  configuration and generation. Defaults apply only on a genuine first run or with
  `--minimal`; a `config.json` deleted beside established state is rejected, and `pm-dns`
  always needs a configuration or `--minimal`. Journal-backed recovery of orphaned system
  proxy and DNS settings still runs after a load failure.
- Outside gateway mode the proxy binds only to loopback: `127/8`, `::1`, or `localhost`
  pinned to `127.0.0.1` so ambient DNS cannot turn it into a LAN bind. The DNS transports
  require loopback even in gateway mode. The advertised endpoint, the generated PAC and the
  environment URLs carry the normalized address.
- Observations are separated from wire inputs: query strings and fragments, origin-form
  targets and rejected CONNECT targets are redacted from logs, events, active records and
  audit targets, while the forwarded bytes are unchanged.
- SOCKS honours forced-proxy rules before the PAC, as HTTP and CONNECT already did, and
  force and bypass rules match equivalent IPv6 literals (compressed, bracketed) in both the
  router and the generated browser PAC.
- HTTP and SOCKS reserve from one inbound admission budget (`inboundConnectionMaxLimit`).
  SOCKS negotiation has a 10 s deadline and a 519-byte buffer bound, and a greeting reply is
  still sent before an oversized payload is rejected. Lowering the limit live stops new
  admissions without evicting connections; a nonpositive limit is rejected.
- PAC fetches are bounded to 256 KiB over HTTPS, HTTP and file sources, HTTPS redirects stay
  on HTTPS without credentials, and a candidate script is probed once before it is
  installed, so a failed fetch or a broken script keeps the last working evaluator.
- Event, audit and console writers share a bounded queue (4,096 records or 4 MiB pending,
  batches of 128 records or 256 KiB) that drops and counts on overflow instead of growing.
  Disk writers append batches rather than rewriting the file per record, flushes have a 2 s
  deadline, and shutdown drains once. Periodic status is written only on change, at most
  10 Hz.
- `pm-dns` keeps its signal sources for the process lifetime, so TERM and INT close the
  forwarder and exit normally instead of being dropped.

### Logging

- Transparent-proxy relay lines moved from notice to info; two hosts alone were half of the
  log file.
- A PAC fetch failure is logged once, by the engine, instead of twice.
- A CONNECT abandoned by the client before the upstream tunnel came up is logged at info
  as such, not as an ERROR `I/O on closed channel`.
- `IOError` text no longer carries NIO's stray parenthesis, and a resolver failure reads as
  `getaddrinfo`'s wording rather than a struct dump.

### Development

- `bundle-app.sh` and `install-helper.sh` ask SwiftPM where the products are instead of
  assuming `.build/<arch>-apple-macosx/<config>`. Xcode 27's build system writes to
  `.build/out/Products/<Config>` and leaves the old directory untouched, so every
  `make install` since the toolchain update rebuilt successfully and then shipped the app
  and helper from 2026-09-05/06. The script now fails if a product is missing.
  `install-helper.sh` installs the newer of the two build products when one exists, and
  falls back to the local bundle, then the installed app (it used to prefer the installed
  app whenever one existed, so a rebuilt helper stayed uninstalled, and a copied bundle's
  timestamp says nothing about its code); `--source installed|local|release|debug` picks one.
- Warning-free build: the pure decision functions on `WindowBehaviorView` are
  `nonisolated`, NUL-terminated C buffers decode through `String(nulTerminated:)`,
  the local PAC server adds its handlers synchronously, and the remaining Sendable and
  capture diagnostics in the kernel and tests are resolved. `CC_MD4` in NTLM stays: the
  protocol requires it.
- `Conduit --dev` (debug builds only, launched with `open -n … --args --dev`) runs the app
  over the harness's fake machine and a scratch state directory, with every port ephemeral
  and a "Popover preview" panel showing the menu bar popover, so a second instance runs
  beside the installed one for visual and VoiceOver checks with faked system settings,
  helper and credential operations. Notifications, network-path observation, scratch
  files and configured network requests remain real.
  It keeps a Dock icon and a dot badge on its menu bar glyph, and never registers the
  global shortcut system-wide. `--section`, `--vpn` and
  `--upstream` drive the states; `--dev-state-dir` puts the journal where an agent can
  read it. `FakeMachine`, `RecordingPrivilegeClient` and `FakeLoginItems` moved from the
  test target into `PlatformMac` for it.
- The helper's lifecycle (status, install, uninstall) and the credential store are seams on
  `AppState`, with a fake and an in-memory store in `PlatformMac`. The dev instance and the
  harness inject both, so neither the Settings helper controls nor the credential controls
  can reach the installed helper or the login Keychain from a fake host (#20, in part).
- The log file follows the state directory: an instance launched with `PM_CONFIG_DIR` or
  `--dev` appends to `proxy.log` beside its config instead of the installed app's
  `~/Library/Logs/Conduit/proxy.log`, which two instances used to interleave.

## 0.3.0

The three surfaces stop competing to be the whole app. The menu bar icon and popover answer
"is it working, and can I flip it" without scrolling; one app window with a sidebar holds
everything else; and Settings is no longer a separate thing but a group of sections in that
window, each pairing a subsystem's live state with its knobs.

**Upgrading:** the global shortcut is now off by default and, when enabled, is ⌃⌥⌘P rather than
⌘⇧P, which the previous default swallowed in every editor's command palette. A saved
`globalShortcutEnabled: true` is honoured; only the chord changes. The "Show menu bar icon"
toggle is gone — nothing read it, and the app has no Dock icon to fall back on.

### Menu bar

- The status item glyph carries the state: stopped, direct (VPN off or no upstreams),
  proxied, and needs attention (degraded, recovering, failed, or upstreams unreachable). The
  glyph choice lives in `MenuBarPresentation` next to the labels and has the same unit
  coverage.
- The popover is a fixed 320 pt panel that no longer scrolls: one state line ("Proxied via
  corp-eu-1", "Direct, VPN off", "Failed: port in use") with health, VPN and uptime under it;
  switches for the proxy, DNS forwarder and tunnels instead of buttons whose label had to be
  read to know the current state; the active upstream as a traffic-light row with the rest
  of the pool summarised as one line of counts ("4 fallbacks · 3 healthy · 1 open"), both
  opening the app on Upstreams; one activity line; the last three events; and Open Conduit, Restart Proxy, Copy
  Diagnostics and Quit. Fourteen controls became seven.
- First-run setup no longer waits for the popover to be opened. It is presented at launch as a
  sheet on the app window when NTLM is configured without saved credentials.
- The popover is Liquid Glass. It is chrome over the desktop, which is where the HIG puts the
  effect; the app window is content and stays on materials. The effect is applied once, to the
  panel, and the system handles Reduce Transparency on its own.
- The popover reads as one element per row under VoiceOver: "Proxy, Proxied via corp-eu-1,
  switch, on" with the health, VPN and uptime line as the hint, and "DNS forwarder,
  127.0.0.1:5353, Running, switch", instead of the state line, then the switch, then the state
  again as its value. The upstream rows say that they open Upstreams & Routing.

### App window

- One `Window` scene replaces the dashboard, Settings, Logs, Connections and Setup Wizard
  scenes, which were `WindowGroup`s and could each be opened several times. ⌘0 opens it on
  Overview; ⌘, opens it on the first Configure section. Closing it returns the app to the menu
  bar, decided by which windows the app registered rather than by sniffing private window
  class names.
- Overview is the old dashboard minus the duplication: three module rows with switches and
  status pills, a route card, one telemetry line, the richer upstream rows, and Restart Proxy,
  Test DNS, Open Test URL and Copy Diagnostics as ordinary buttons. Setup Wizard is no longer
  the most prominent button on a screen users see every day.
- Settings became eight sidebar sections that follow `ProxyConfig`: Proxy, Upstreams & Routing,
  Authentication, DNS, Tunnels, Shell Environment, General, Advanced. The "Network" grab bag is
  gone: launch at login and the shortcut moved to General, the test URLs to General >
  Diagnostics, the VPN flap sliders to Advanced. NO_PROXY and force-proxy lists moved from Env
  to Upstreams & Routing > Bypass Rules, next to the PAC that consumes them. Verbose and file
  logging, import/export and the privileged helper moved to General.
- Upstreams & Routing, DNS, Tunnels, Proxy and Authentication show a live status strip above
  their settings: route and per-upstream health with latency on each editable row; DNS
  queries, cache hit rate and DoH fallbacks with Test DNS; tunnel sessions and DNS override
  status; bindings; last auth handshake outcome.
- Every Configure section shows the config boundary's own validation next to the field it
  refuses, and lists cross-field conflicts it owns, instead of leaving them in the banner.
- "Detach" and "Detach Full UI" are "Open Conduit"; "Copy Summary" is "Copy Diagnostics";
  "Enable floating window mode" is "Keep window on top".
- The Overview VPN row names the tunnel: "Connected (utun4)". The VPN observer already tracked
  the interface; it now names the one carrying its verdict, the orchestrator keeps it on the
  snapshot next to the VPN state, and the diagnostics summary carries it too. The popover keeps
  the short form.
- "Failure Window" and "Connection Warn Threshold" in Advanced show the boundary's reason when
  refused, like every other field. The window must not be negative (0 still means no window),
  the threshold must be at least 1, and a threshold at or above "Connection Max Limit" is listed
  as a conflict, since connections past the limit are rejected before the threshold is checked
  and the warning could never fire.
- Validated fields line up again. Listen Host, the ports, the session limits and every number
  field in Advanced sat in a plain container that hid them from the grouped form's label
  column, so their titles wrapped onto two lines inside the field's own 220 pt frame and the
  fields did not share a trailing edge. Each is now a labelled row: title in the label column,
  field trailing at a fixed width, the boundary's reason under the field.
- The live status strips above Upstreams, DNS, Tunnels, Proxy and Authentication read label
  then value under VoiceOver ("DNS forwarder, running: queries 312, cache hit rate 84%") and
  keep their Test DNS button as a button. A refused field carries its reason as the hint as well
  as showing it underneath, decorative symbols are silent, and icon-only buttons (clear filter,
  copy log line, remove entry) are named.
- The log row's copy button is reachable again. Its accessibility description used
  `children: .ignore`, which hid the button along with the chips and message it had just
  labelled; the row now reads once through its own label while the button stays its own
  element. Hiding the upstream drag handle as decorative had taken away the only reorder
  affordance VoiceOver had, since a drag was never something it could perform — the handle is
  exposed again with Move Up and Move Down actions, one step at a time through the same
  ordering the drop delegate uses.

### Fixed

- Turning a platform integration off now undoes it. "Manage macOS proxy settings", "Manage
  shell proxy environment variables", the resolver files and "Manage system DNS" used to
  change a stored flag and nothing else while the proxy ran: the system proxy stayed pointed at
  Conduit, and because teardown checked the same flag, stopping or quitting left it there. A
  save now diffs the integration flags the way it already diffed the proxy config and applies
  or clears each surface on the spot, including a PAC/manual mode change and launch at login,
  which no longer waits for the next proxy start (#13).
- Quitting cleans up whatever Conduit applied, whatever the switches say now. Stop and
  termination clear a surface when its flag is on *or* when the prior-state journal shows it
  is ours, which covers a crash between the flip and the save and a config file edited by
  hand. Resolver files gain the journal's applied/released marker for this; the system proxy
  and the launchd environment already had one. The guard is the journal, not the machine: a
  proxy or resolver file the user set up themselves is never read as ours.
- A queued reconcile pass acts on the flags of the save that queued it. Two saves in quick
  succession, the first carrying a proxy edit plus "system proxy off" and the second turning it
  back on, used to re-apply the proxy, clear it, and apply it again: three admin-level writes
  and a transient flip for two saves. The chain of passes now lives in `RuntimeReconciler`,
  out of `AppState`, with tests for the save that lands while a pass is suspended, the pass
  that reads its own flags, and the failed action that is retried unless a later save moved
  the flag.
- The first launch after an upgrade names the resolver entry files it leaves in place. The
  scan adopts only intercept files, since an entry file's contents are exactly what a user
  writes by hand; the entry files it found for configured domains were not mentioned at all.
  The log now lists them and says to remove them by hand if an earlier release wrote them.
- Edits made while an earlier save was still being applied no longer get replaced by that
  save. The runtime echoed each applied config back into the editor, which was harmless while
  saves applied immediately and became a rollback once they queued behind one another.
- The daemon host has the same ownership guard as the app. It built its resolver manager
  without the journal, so a file it wrote was nobody's once the switch went off; a config
  reload that flipped a platform flag changed the stored value and nothing else; and its stop
  cleared only what the switches still named. `RuntimeReconciler` and the flag table move into
  `PlatformMac` and the daemon runs one pass per reload through them, so a flag flipped on disk
  applies or clears its surface at the reload, a clear the machine refused is retried by the
  next reload, and stop removes whatever the journal says is the daemon's whatever the switch
  says now (#13).
- "Manage system DNS" no longer redirects interfaces it could not capture. Every host treats a
  failed capture of the current DNS servers as non-fatal and goes on to point the interfaces at
  the relay, so one transient `networksetup` listing failure left them redirected with nothing
  to restore from, and the teardown's residue sweep then reset them to DHCP. The manager now
  refuses the redirect until a capture has landed, and redirects only the interfaces the capture
  recorded: one that appears in the window between the capture and the redirect is left for the
  next reconcile, which records an interface before it redirects it.
- The Overview VPN row could show a stale or wrong tunnel name. Both hosts read
  `connectedInterfaceName` after hopping to the main actor, so two transitions queued behind one
  another could both read whatever the monitor had already moved on to; and when the fused
  verdict stayed `.connected` while the tunnel carrying it changed (one interface gone, another
  still up), the monitor delivered nothing, leaving the old name in place indefinitely. The name
  is now read on the monitor's own delivery, and a name change re-delivers the unchanged verdict.
- The VPN observer callback held a strong reference to the monitor, and the monitor held the
  callback, so a stopped host kept its observer — and the state behind it — alive. Both captures
  are weak now.

### Testing

- `AppState` has a harness. The app's lifecycle composition — start and stop, the ownership
  guards, termination cleanup, the failed-start revert, the VPN handler and the wiring between
  the reconciler and the editor — ran only in the app until now; four of the bugs fixed above
  lived there. `AppState` takes its runtime environment, privilege client, command runner, home
  directory, resolver directory and login-item manager as parameters with production defaults,
  and the scenarios in `AppStateHarnessTests` run a real orchestrator on ephemeral ports over a
  `FakeMachine` that answers `networksetup` and `launchctl`, applies privileged writes to its own
  model and writes resolver files into a scratch directory. Assertions read the machine and the
  journal file, not `AppState` internals. One shared `RecordingPrivilegeClient` replaces the
  eight private copies the suite carried. The ownership scenarios also run against
  `DaemonRuntimeHost`, over the same fake machine; the first of them was written as a strict
  expected failure naming what the daemon lacked, and came out with the fix above.

## 0.2.0

Teardown now restores the machine to what it was instead of switching things off, the
privileged helper speaks a new protocol to make that possible, and the parts of the app
that talk to subprocesses, the helper and the log no longer have silent failure modes.

**Upgrading:** reinstall the helper (`sudo ./install-helper.sh`) — the helper protocol moved
from 3 to 4 to carry the restore operations. A `saved-dns.json` left by 0.1.x is imported into
the new journal on first launch and then removed, so a machine that crashed with system-DNS
management active gets its resolvers back after the upgrade. The helper accepts protocol 3 as well, so an
app rolled back to 0.1.x keeps working against the new helper. The helper's own log file
is gone; it now writes to the unified log, and one query reads both processes in order:
`/usr/bin/log show --predicate 'subsystem == "io.github.srps.Conduit"' --info --last 1d`.

### Restore, not erase

- Platform side effects record what the machine looked like before Conduit changed it —
  system proxy settings, system DNS, launchd proxy variables — in a prior-state journal, so
  teardown puts the user's own settings back instead of blanket-disabling them. A second
  teardown no longer wipes what the first restored, a restore that only partly lands keeps its
  records rather than losing them, and teardown decides from the machine's actual state rather
  than from an empty journal. The legacy DNS snapshot and the optional-journal mode are gone.
- The privileged helper gained restore operations, so on machines where `networksetup` needs
  admin rights the restore is a real restore rather than degrading to a clear. Conduit's own
  leftovers are no longer captured as the user's prior settings, and saved settings survive a
  privileged write that fails.
- Fixed a teardown that silently did nothing: every command in the system-proxy clear script
  ended in `2>/dev/null || true`, which forced a zero exit and discarded the `requires admin`
  text the privileged-helper fallback keys on. Stopping the proxy on such a machine cleared
  nothing while reporting success. Permission failures now surface instead of being hidden by
  a blanket clear.
- Teardown restores a recorded service that is listed but down — a VPN link, an unplugged
  adapter — rather than skipping it and forgetting its record, which left it pointed at a
  dead proxy (or at the stopped resolver) for whenever it came back. And a service whose
  current settings could not be read is neither recorded nor written: recording the empty
  default for it turned the next teardown into an erase.
- A failed start reverts its platform side effects in both hosts. Previously an error out of
  `startProxy` left the system PAC setting naming a dead port and `/etc/resolver` files naming
  a dead forwarder, breaking DNS and proxying for every client on the machine.
- Fixed listener recycling, which could never succeed: it bound a replacement accept socket
  before closing the old one, burned its retry budget on `EADDRINUSE` against its own socket,
  and surfaced a raw NIO `IOError`. It now no-ops on a healthy listener and closes-then-binds
  only when the socket is dead or on the wrong address.
- Port conflicts report themselves: a typed `ListenerBindError` names the process holding the
  address, resolved through `libproc` rather than by spawning `lsof` on an already-failing
  start path. Only failures a wait can resolve are retried, so a permissions error no longer
  stalls the start path for ten seconds.
- Split-DNS entry files are removed whenever the VPN is down, not only while the proxy runs,
  and a start with the VPN down sweeps files a previous run stranded. Both hosts previously
  skipped reconciliation entirely when the runtime was down — exactly the state a crashed or
  failed start leaves behind, with the overrides pointing into a tunnel that is gone.
- Launch-time crash recovery decides from liveness (is the forwarder answering) rather than
  from socket ownership, runs off the main actor, and is joined before anything depends on it.

### Subprocesses and batches

- `CommandRunner` drains the child's pipes while it waits instead of afterwards, so a child
  that writes more than a pipe buffer no longer deadlocks against a parent waiting for exit.
  The drain is cancellable, read errors are no longer mistaken for EOF, the cancel wait is
  bounded, and the output cap is per caller — the PAC fetch states its own ceiling with a
  reason, and a PAC that was too large or timed out no longer reads as "PAC unreachable".
- Resolver-file removal batches finish after a failure and then report it, validate inside
  the loop, and migrate even after a partial sweep. An unusable domain is warned about and
  skipped rather than counted as a failed teardown.
- A thrown DNS reconcile no longer skips the intercept-file refresh, which could leave the
  intercept files pointing at a pre-restart forwarder port.

### Configuration boundary

- Intercept rules are validated at the config boundary with one RFC-grounded domain grammar
  (underscores allowed, as in service records). A bad rule withholds the resolver files, not
  the listener; an empty pattern is unconfigured, not wrong; an intercept target has to be
  IPv4 because the synthesized answer is an A record; and `dns.transparentProxyIP` is checked
  at the field new rules copy it from. Settings show the validation on the field that is wrong
  and keep the rules on screen whenever the boundary can refuse one. The daemon logs the config
  errors its start gate deliberately ignores.
- DNS server addresses use one IP-literal grammar, decided by `inet_pton` rather than a regex.

### Logging

- The app's file log is on by default, appended rather than truncated, and rolled by size
  (5 MiB × 3) at `~/Library/Logs/Conduit/proxy.log`. A file that cannot be written is reported
  once in the in-app log, and writing resumes silently when it can.
- The helper logs to the unified log with level and pid, and the app mirrors its own lines
  there under the same subsystem. The old helper log file and its rotation entry are removed
  on install and uninstall.
- Unified-log levels follow os_log's own semantics in both processes: notices and warnings
  are `.default`, errors are `.error`, and `.fault` is reserved for invariant violations —
  routine connect failures no longer fill Console's Fault column.
- Each CONNECT tunnel is logged at info rather than notice, and a tunnel relay failure names
  the target and the errno. Relay-setup failures are logged, and a read is resumed only once
  the upstream is writable.
- SwiftNIO failures are described instead of bridged: "The operation couldn't be completed.
  (NIOCore.ChannelError error 0.)" — the same text for a connect timeout, a DNS failure and a
  write to a closed channel — becomes the timeout, the lookup that failed, or each address
  that refused. The auto-recovery health summary carries the same detail. Expected outcomes
  log at the level they deserve: an origin that no DoH route answered for during an outage
  is a warning, a client that went away while the upstream connected is informational.

### Helper and relays

- A helper refusal is an answer, not a dropped connection: "unauthorized" and "no console
  user" come back as typed frames the app shows as state. Nothing prompts for a password on a
  refusal and nothing sleeps on it; the reconcile paths (health tick, wake, VPN change) re-issue
  the work when the situation changes.
- Relay starts are idempotent, and re-pointing a relay keeps the `lo0` alias with the host it
  serves. Relay liveness is honest: the accept loop rides out descriptor and buffer exhaustion
  instead of exiting, and a relay that does die closes its listener so a connect probe cannot
  be fooled by a backlog that still completes handshakes.
- The orchestrator probes the transparent TCP relay every 30 s and re-issues it when it is
  gone — the case being a helper relaunched by launchd after a crash, which comes back with no
  relays and previously left transparent proxying dead until a manual restart.
- A connection that closes before the TLS handshake no longer logs a spurious "SNI
  extraction timed out" ten seconds later. The liveness probe connects and closes without a
  handshake, which made that warning fire like clockwork — 2,880 lines a day.

### Under an outage

Three days of one machine's proxy log, read against the code, found the places where a
network that went away turned into work done many times over.

- Fixed a crash in the Kerberos handshake: two connections that both lacked a service ticket
  ran Heimdal's KDC-locate path at the same time, and the platform SSO plugin on that path is
  not safe to run twice at once. GSS initiator calls are now serialised process-wide, so one
  handshake fetches the ticket and the rest find it in the credential cache. After a KDC or
  network failure the next attempts to that target fail at once for five seconds instead of
  each waiting on the same unreachable KDC; a missing ticket is still reported every time, so
  the NTLM fallback and a fresh `kinit` behave as before.
- Automatic recovery admits one ladder at a time and pauses for a minute after one exhausts.
  Previously every failed health check started a ladder, and a ladder that exhausted restarted
  the health loop with an immediate check — 47 ladders in six minutes, overlapping, with their
  "switch upstream" steps flipping the active upstream back and forth. A healthy check clears
  the pause. Both decisions are on the event stream (`recovery.suppressed`,
  `recovery.cooldown_started`).
- Connects no longer race AAAA answers on a host whose only IPv6 addresses are link-local.
  Happy-eyeballs picked the AAAA, the connect came back half-open, and the IPv4 fallback then
  did the real work — a wasted connect and a warning per upstream connection, thousands a
  day. The resolver attached to every direct connect returns no AAAA while the host has no
  routable IPv6; the half-open fallback stays as the safety net.
- One PAC evaluation serves a burst of requests for the same host; before, each queued its
  own run of the script and waited for all the ones ahead of it, which is how one stalled
  `dnsResolve()` became a page of timeouts.
- The PAC is never fetched through the proxy it configures. curl inherited the proxy
  variables Conduit publishes, and the system session honoured the proxy settings Conduit
  installs, so a refresh went through the local listener, was routed by the previous PAC,
  and failed exactly when the upstreams were what had changed. The PAC host is also an
  implicit bypass in the HTTP and SOCKS5 handlers.
- During a network outage the transparent proxy's origin lookup remembers a host that no
  DoH route answered for, for five seconds, instead of paying the full provider × route
  fan-out of timeouts on every intercepted connection.
- Bounds on the new caches and queues: a PAC evaluation holds at most 256 waiters and the
  evaluator queue at most 64 evaluations (past either, a request is answered without routes,
  as a timeout would, and a `pac.evaluation_refused` event says so), the origin negative
  cache holds 256 hosts, and the GSS cooldown table 32 targets.

## 0.1.1

Makes the DNS forwarder usable as a resolver on a split-DNS corporate network, where
internal DNS answers NXDOMAIN for public names and the DoH fallback meant to cover that
was itself unreachable.

- Addressed the default DoH providers by IP literal (`1.1.1.1`, `9.9.9.9`, `8.8.8.8`) instead
  of hostname, with a schema-2 migration for configs still carrying the untouched hostname
  list. A fallback resolver named by hostname needs working DNS to obtain working DNS, and on
  a split-DNS network those hostnames are exactly the names that will not resolve. IP literals
  also sidestep URL-category filtering: all three shipped providers were observed serving a
  proxy's 404 block page while their IPs answered DNS normally.
- Made the forwarder log a total DoH failure instead of swallowing it, once, with the distinct
  HTTP statuses observed. A uniform status across every provider is a filtering proxy
  answering on their behalf; no status at all means nothing was reachable.
- Extended the origin resolver behind the transparent proxy's direct relay path to try the
  proxied routes as well as a direct dial. It was direct-only, and a direct dial to a public
  resolver is dropped under a full-tunnel VPN, the one condition in which that path runs.
- Answered SERVFAIL on the four DNS failure paths that previously returned nothing at all
  (intercept synthesis failure, unresolvable name, question mismatch, query-limit rejection).
  A client that gets no datagram waits out its own timeout and reports a dead forwarder rather
  than a failed lookup.
- Served DNS over TCP alongside UDP on the same port, with RFC 1035 §4.2.2 length-prefix
  framing, a 4 KiB message cap and an idle timeout. Clients may open with TCP and must retry
  over it after a truncated answer; `dig +tcp` was previously met with `connection refused`.
  Accepted connections are bounded (64) and closed when the forwarder stops, since closing a
  listener socket does not close its children.
- Internally, resolution moved into a transport-independent `DNSResolutionCore` so UDP and TCP
  share one cache, one URLSession pool and one metrics counter, and `DoHSessionFactory` absorbs
  the session construction both DoH clients duplicated.

## Unreleased (pre-0.1)

### Architecture & modularization
- Split the monolithic core into focused SwiftPM targets: a portable, Apple-framework-free
  kernel (`ProxyKernel`) plus `ProxyAuth`, `ProxyPAC`, and a macOS-only `PlatformMac` glue
  layer. Cross-target calls go through protocols (`LogSink`, `CredentialProvider`,
  `PacEvaluator`, `PrivilegeClient`, `ProxyAuthenticator`, `VPNStatusObserving`,
  `TunnelResolverApplying`), and the build itself enforces the import fence - the headless
  `pm-proxy` links no macOS frameworks.
- Introduced a `LogSink` protocol with stock console/discarding/recording conformers, and a
  single config-snapshot provider on the orchestrator that removed duplicated config mirrors.
- Externalized vendor presets to bundled JSON under `Resources/Presets/` loaded by a single
  `PresetLoader`; persistence falls back to generic defaults, and tests use a vendor-neutral
  `ProxyConfig.testFixture()`. Runtime config now carries a schema version and auto-normalizes
  unversioned files on load.

### Security
- Added a documented threat model covering malicious PAC, upstream MITM, Keychain credential
  theft, in-memory token snooping, local port hijack, helper privilege escalation, IPv6 family
  confusion, and SNI/CONNECT host mismatch.
- Replaced the JavaScriptCore PAC engine with the OS-patched CFNetwork evaluator (Safari
  parity), and removed the JavaScriptCore dependency from the sources entirely.
- Added `SecretBytes`, an opaque credential container that redacts in `print`/`dump`/lldb,
  refuses JSON serialization, and zeroes on deinit; routed in-memory credential boundaries
  through it.
- Centralized log/event sanitization so `Authorization` / `Proxy-Authorization` / `Cookie` /
  `Set-Cookie` and bearer tokens are masked across every sink, with an assertion that no log
  line carries an unmasked long token.
- Hardened the privileged-helper trust boundary: versioned and validated IPC, rejection of
  legacy unversioned frames, console-user-restricted socket, and pre-IPC command validation.
- Closed a confirmed gateway-mode SSRF bypass by applying the metadata blocklist to all
  outbound paths and canonicalizing IPv6 metadata-address forms.
- Added a privileged-action audit trail (request/outcome events with no raw helper values),
  tunnel credential rotation on config reload, and device-bound Keychain accessibility.

### Reliability & networking
- Automatic upstream failover with health-probed reachability, an upstream circuit breaker
  (failure threshold, exponential backoff, half-open probing, EWMA latency), idempotent retry
  on connection reset, and connection prewarming.
- Replay-aware request-body handling for non-CONNECT HTTP: bodies stay in memory up to a cap
  and spill to bounded `0600` temp files, preserving direct/PAC/fallback routing and multi-leg
  upstream 407 auth replay without unbounded RAM or event-loop file I/O.
- WebSocket / HTTP-Upgrade relay over a dedicated direct origin connection, with
  upgrade-preserving header sanitization and raw splice on `101`.
- `Expect: 100-continue` answered by the proxy, response trailers forwarded on the pooled path,
  and debug-only event-loop confinement assertions at callback-driven mutation sites.
- DNS-cache-poisoning resistance: responses whose question doesn't match are neither forwarded
  nor cached.
- Sleep/wake recovery so the proxy no longer sticks in DIRECT mode after macOS sleep, plus
  VPN/network-change reconciliation and port-retry on restart.

### PAC-aware routing & DNS
- PAC routing engine that fetches/caches corporate PAC files, evaluates `FindProxyForURL()`
  per request via CFNetwork, and respects full fallback chains (`PROXY → PROXY → DIRECT`).
- Native PAC DNS resolution (`dnsResolve`, `myIpAddress`, `isResolvable`, `isInNet`) with a
  per-evaluation cache.
- Local PAC serving: hosts the active routing chain at `http://127.0.0.1:<port>/proxy.pac` and
  points macOS auto-proxy at it, so browsers keep a stable local PAC URL that survives
  corporate PAC outages.
- DoH forwarder with a smart connection cascade (direct → upstream proxy → local proxy),
  LRU+TTL response cache with NXDOMAIN negative caching, DNS intercept rules, and optional
  system-DNS management via a native UDP relay in the privileged helper with crash recovery.

### Authentication
- Kerberos/SPNEGO via the system GSS framework as the default mode, with a protocol-based
  authenticator strategy: NTLMv2, Kerberos, and Negotiate (Kerberos-first with NTLM fallback).
  Default mode requires no first-run password prompt.
- GSS contract hardening (correct empty-token / mutual-auth-final-leg handling, replay/sequence
  flags) and a fix to store the authenticator per-handshake so multi-leg SPNEGO works.

### Protocol tunnels
- A tunnels module with service presets and proxied-tunnel support over HTTP CONNECT through a
  corporate proxy (TLS-inside-CONNECT with Kerberos auth), validated end-to-end against a
  cloud database through a corporate proxy.
- Self-contained per-tunnel DNS override via a mini UDP DNS responder and `/etc/resolver/`
  files, with progressive capability tiers (helper installed → fully transparent; AppleScript
  fallback → one admin prompt; no privilege → guided SOCKS5/hosts setup).
- DNS-intercept + transparent TCP proxy for clients that bypass `HTTP_PROXY`, with TLS
  ClientHello SNI extraction and privileged port-443 binding in the helper.

### Efficiency
- Connection-pool hot-path hardening: dedicated CONNECT tunnels reserve capacity through the
  same active/idle/pending cap as pooled exchanges, with O(1) channel→connection cleanup.
- Snapshot fan-out coalescing, an O(1) active-connection store, and amortized log ring-buffer
  trimming cut menu-bar CPU spikes substantially.
- Repeatable perf gates in CI (cold-start budget, `multi-100` completion, wall time, max RSS)
  and a scheduled sanitizer (ASan/TSan) soak job for the C-boundary code.

### Observability
- A fully `Codable` orchestrator snapshot, NDJSON `ready`/`status` streaming from `pm-proxy`,
  and a documented, versioned (v1), additive-only event-stream contract so observer extensions
  are third-party-buildable.
- `pmctl diag` collects recent, sanitized crash reports (home-path/login-name/device-id
  redaction, symbols preserved) with a crash-triage runbook.

### Diagnostics & tooling
- `pm-tls-check` captures and classifies the presented TLS chain (publicly trusted vs
  locally-trusted inspection vs untrusted), names common inspection vendors, and exports the
  inspection CA as PEM.
- Headless `pm-proxy` and `pm-dns` CLIs, plus the `pm-sim` fault-injection harness used as the
  reliability test bed.

### UI
- Module-cards dashboard with independent start/stop and live metrics for the proxy and DNS
  forwarder, per-module inline errors, a setup wizard, and a filterable log view.
- Draggable upstream ordering persisted as failover priority, reachability probes that don't
  rewrite priority, auth-mode badges, and a settings layout aligned to the config sections.

### Documentation & project
- Engineering-discipline style guide (`docs/STYLE.md`), contributor/AI guardrails
  (`AGENTS.md`), and a vendor-neutral README with the product-pillars contract.
