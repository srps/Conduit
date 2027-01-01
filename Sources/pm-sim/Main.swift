// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation
import ProxyKernel

@main
enum PMSim {
    static func main() async {
        if let status = KerberosWorkerScenarios.worker(arguments: Array(CommandLine.arguments.dropFirst())) {
            exit(status)
        }
        EventLoopBudget.apply()
        defer { ConsoleLogSink().flush() }
        let args = CommandLine.arguments
        let verbose = args.contains("--verbose")
        let perfBaseline = args.contains("--perf-baseline")

        if args.contains("--help") || args.contains("-h") {
            print("""
            pm-sim - end-to-end simulator for Conduit CONNECT tunnel behavior

            USAGE: pm-sim [SCENARIO] [OPTIONS]

            SCENARIOS:
              all                     Run every scenario (default)
              baseline                Single bursty stream, sanity check
              silent-then-burst       Server silent for 8s then 128KB burst
              multi                   30 concurrent bursty streams for 10s
              multi-small             10 concurrent bursty streams for 10s
              high-throughput         Single stream, 1ms / 64KB chunks for 5s
              multi-100               100 concurrent bursty streams for 10s
              bounded-writers         Slow storage, bounded queues and append amplification
              protected-snapshot-artifacts
                                      Config aliases of snapshot.json keep their bytes; refusal latches once
              protected-app-log       Config aliases of the app log keep their bytes; directories and archives are kept
              diagnostic-destination-guard
                                      Audit and events aliases of the config are refused, bytes kept
              pac-fetch-bounds        Bounded PAC downloads and last-good retention
              pac-preview             Validate preview targets and evaluate a proxy chain
              shared-inbound-budget   Mixed HTTP/SOCKS admission and handshake deadlines
              connection-flood        Saturate inbound connection cap, then verify recovery
              auth-storm              Saturate pending auth handshakes, verify bounded rejection
              long-silent             Single stream, 30s of silence then 256KB burst
              keepalive               Verify OS accepts TCP keepalive socket options
              health-check            5 health checks through the pool (orchestrator behavior)
              failover                Stop upstream1, verify switchToNextUpstream recovers via upstream2
              failover-connect        A used upstream dies; the next CONNECTs reach a live one, none asked twice (#310)
              blocked-site            A site one upstream refuses leaves that upstream in use for the others (0075)
              prewarm-selection       Startup prewarm of every upstream leaves the first one active
              flood-slow-drain        AE5F6815 repro: fast origin flood + slow client, verify no truncation
              forced-proxy-precedence Routing: force rules override PAC DIRECT across proxy protocols
              pac-http-retry          PAC proxy failover before sending a POST and after a lost reply (#430)
              pac-unsupported-only    Routing: a PAC with no usable answer goes via the upstream, never direct
              strict-direct-reachable Routing: strict mode never goes direct to a reachable origin; hint on 502
              strict-hint-vpn-settle  Routing: no strict-mode hint during a VPN transition or flap; hint after the settle window
              strict-hint-upstream-refusal Routing: no strict-mode hint when the upstream refuses by policy (403); hint on 502
              client-hangup-after-response Routing: a client hang-up after the upstream answered is no upstream failure, hint or DIRECT retry
              connect-abandoned-before-tunnel Tunnels: a client that leaves before its CONNECT tunnel is attached leaves no upstream connection open
              connect-abandoned-no-retry  Tunnels: a client that leaves during its CONNECT is not retried on another upstream (#310)
              memory-growth           Memory: repeated tunnels, requests and DNS lookups leave no live heap blocks behind; not in all, needs its own process
              http-response-interruption   Distinguish a clean EOF from a response cut by a VPN change, restart or stop (#432)
              upstream-exchange-failure    Routing: a failed upstream exchange is one line naming its target and the upstream it dialed
              gateway-probe-blocklist Routing: gateway mode never probes or connects to a blocked target
              request-body-spool      Bodies: spooled bodies arrive whole; an unavailable spool closes the client with a structured cause (#81)
              direct-mode-silence     Phase 2: prove expected-direct causes log .info, not .error
              direct-failure-storm    Direct NXDOMAIN storm: no error_rate.alarm or re-probe, one log line; upstream failures still alarm
              expected-failure-levels Refused loopback connect and metadata-probe timeout are one WARNING with their event; a bridge-peer timeout stays ERROR; a client tunnel reset logs INFO with its event
              vpn-flap-idle           idle CONNECT tunnel survives a brief VPN flap; the recovery closes the tunnel pool's breakers
              vpn-flap-stream         streaming HTTP response survives a brief VPN flap
              vpn-flap-long-outage    long outage transitions to .vpnDisconnected, recovers on reconnect
              vpn-user-disconnect     user-initiated disconnect is fast-path (no probe cycle)
              vpn-rapid-flap-burst    six losses under the debounce, each recovered before its deadline, report nothing
              vpn-blind-gap-disconnect an unreadable store withholds the entry files; the recovery past both windows is a disconnect at once (0047, 0048)
              vpn-audit-corrects-dropped-notification  a dropped store notification is corrected by the 60 s audit (0048)
              vpn-blind-flap-recovery a failed read mid-flap withholds the entry files; the recovery after it is a flap recovery, not a connect
              vpn-tunnel-removed-while-stopped  a tunnel removed while stopped gets no entry file from the stop's verdict on the next Start
              vpn-wake-reads-store    with the listener stopped, a wake reads the store: an unnotified recovery ends the flap, an unnotified removal disconnects
              vpn-path-change-reads-store  a settled path change reads the store: an unnotified removal disconnects before the audit
              transparent-direct      intercepted SNI client relays direct on VPN-down, upstream otherwise
              transparent-handoff     split a ClientHello and send more data during a held origin lookup
              relay-reassert-after-stop  a stop while the relay reassert probe is out is not followed by a fresh relay start (#199)
              vpn-reconnect-routing   intercepted client uses upstream while reconnect probe is held
              vpn-reconnect-reprobe   disconnect migrates the upstream tunnel; failed first reconnect probe retries and keeps new tunnels
              vpn-probe-superseded    a disconnect probe still pending at reconnect never turns routing DIRECT or sweeps
              vpn-startup-rederive    a reconnect while the listener binds is decided again before startup reports running
              vpn-transition-migration  confirmed disconnect/reconnect closes tunnels whose path is gone at once; a flap keeps them
              vpn-transition-setup-race a CONNECT mid-handshake at a DIRECT-routing disconnect fails at once, locally, without fallback
              vpn-transition-direct-http  a plain HTTP request DIRECT in an outage gets a 502 when the reconnect sweep closes its origin
              vpn-transition-late-dial  a dial connecting over a path a VPN transition removed is closed on arrival with a local 502
              vpn-existing-stream-failure  retired-address write and read errors close broken tunnels promptly
              browser-retained-pac    browser keeps one PAC across VPN cycle; fresh requests recover
              network-transition      Wi-Fi → VPN → captive portal → resume; recovery <5s, DoH recycled
              network-path-churn      20 identical path updates reset nothing; a gateway roam resets once
              vpn-pac-refresh         VPN connect/disconnect drops cached PAC answers; first request uses the new PAC
              pac-slow-host           slow PAC host: answered from cache, re-evaluated in the background, warning rate-limited
              pac-expired-queue       timed-out PAC jobs drain without delaying a fresh script
              pac-late-answers        PAC work that ends after a URL edit, an expiry or another request (#452)
              pac-route-bounds        configurable PAC cap bounds real fallback attempts without promoting DIRECT
              upstream-flap           upstream up/down/up; assert breaker opens, half-opens, closes
              upstream-slow-origin    one slow origin behind a healthy upstream: 502s, no breaker, no failover (#197)
              upstream-silent         upstream silent across two origins: silences count, breaker opens, secondary serves (#197)
              half-open-probe-lease   a probe that fails locally hands its slot back; a refused CONNECT dial is the probe's failure; a streamed probe ends at its head; a failure from before a flap reset is dropped (#279)
              recovery-unreachable-ladder  unreachable upstream: ladder skips re-auth, exhaustion does not blame the password
              recovery-ephemeral-rebind  port 0: the ladder's recycle lands on a fresh port; snapshot and DoH route follow it
              recovery-superseded-by-disconnect  a disconnect that routes DIRECT owns the status a superseded ladder left
              health-restart-superseded  a check from a health loop restarted for new settings is dropped, not applied
              websocket-upgrade       101 upgrade relayed, frames flow both ways
              connect-early-direct    CONNECT with early bytes through a direct tunnel
              connect-early-upstream  CONNECT with early bytes through an authenticated upstream
              server-first-connect    CONNECT: upstream greeting coalesced with the 200 reaches the client
              server-first-socks5     SOCKS5: upstream greeting coalesced with the 200 reaches the client
              audit-hop-response      Audit: proxied HTTP response hop-by-hop header leak
              audit-socks5-rsv        Audit: SOCKS5 CONNECT non-zero RSV handling
              tunnel-target-crlf      Security: a SOCKS5 name that is not a host is refused before any log line or upstream
              tunnel-duplicate-id     Reject duplicate enabled tunnel IDs before start or reconcile (#435)
              tunnel-remote-host-refused  Tunnels: a proxied tunnel whose remote host is not a host is refused alone, blocking nothing else
              audit-expect-trailers   Audit: Expect: 100-continue answered, trailers passed through
              dns-doh-blocked         DNS: internal server dead + DoH answering 404 still answers the client
              dns-doh-slow-peer       DNS: a stalled DoH provider cannot hold a valid answer until its own timeout
              dns-doh-upstream-407    DNS: DoH never reaches a 407-answering upstream directly; a proxy challenge is refused, never handed to macOS (0045)
              dns-upstream-spoof      DNS: wrong-ID and QR-clear replies are dropped, never answered or cached
              dns-internal-unreachable-falls-back  DNS: a split-DNS name whose server is silent resolves through DoH
              dns-ephemeral-pair-rebind  DNS: a taken TCP twin moves the port-0 UDP+TCP pair to a fresh port
              dns-unsatisfied-path    DNS: no network path drops a lookup at once, a reset re-runs lookups in flight once, the returned path answers (#292)
              dns-reset-no-negative-answer  DNS: a reset during a lookup re-runs it on the fresh transports and never answers SERVFAIL (0049)
              dns-no-split-entries    DNS: with no enabled split-DNS entry a public name makes no internal attempt (#296)
              dns-internal-server-circuit  DNS: a silent internal server's circuit opens, is skipped, probed closed and reset; servers in order; longest suffix (#290)
              dns-internal-stage-budget  DNS: six silent servers under one entry still answer inside the relay window; unasked servers see nothing (#290)
              dns-internal-connect-fails  DNS: an internal server whose connect fails falls back at once and counts toward its circuit (#376)
              dns-split-follows-vpn   DNS: the actual host asks the server a connected VPN pushed, and stops on disconnect, with no forwarder restart (0044)
              dns-name-missed-before-vpn-servers DNS: a proxy's name asked just before a connecting VPN's servers are in use resolves within seconds
              dns-proxy-address-hostile-network DNS: a false address for the proxy from an untrusted network, or from a rule left behind, receives nothing (0085)
              dns-proxy-address-office DNS: in an office without the VPN, the trusted network's server gives the proxy's address, also after a wake (0085)
              dns-proxy-address-at-start DNS: a start finds its proxy through Conduit's DNS from the first check, and leaves the name to macOS if DNS cannot start (0086)
              dns-proxy-address-over-doh DNS: a proxy's own name is looked up over DoH without going through that proxy (0085)
              dns-split-flap-holds    DNS: a VPN flap with the DNS key withdrawn keeps the pushed server answering; a disconnect stops it (0044)
              dns-split-detection-failed DNS: a pushed-resolver store that cannot be read drops the detected set; the next reading restores it (0044)
              dns-split-detection-retries DNS: a pushed-resolver store that cannot be created or subscribed to is retried on the read schedule until it reads (0048, #304)
              dns-port-follows-forwarder DNS: the relay, its health restart and the intercept files follow the forwarder to the port it bound (#451)
              dns-port-taken          DNS: a port edit onto a port in use keeps DNS on the port it had, and says so (#451)
              dns-intercept-withdrawn DNS: with nothing at the intercept address, the resolver file stays, so strict mode still refuses the name (#451)
              intercept-relay-refused DNS: with nothing on the intercept address's port 443, intercepted names resolve normally (#451)
              dns-resolver-owners     DNS: each resolver file has one owner through a reload, a VPN change and a Stop of one module (#450)
              dns-offvpn-network-resolver DNS: off the VPN with DoH blocked, the network's own DNS server answers; routing and the PAC recover (0050)
              dns-offvpn-network-resolver-not-following DNS: the same with dnsFollowVPNResolvers off (0059)
              dns-proxy-names-via-tunnel DNS: on a full tunnel an upstream proxy's own name asks every pushed server and never DoH (0051)
              dns-proxy-names-via-trusted-network DNS: off the VPN on a trusted network, the proxy's name asks the network's server; untrusted it is refused, tested once and offered; a pinned probe gates trust (0058)
              dns-proxy-names-via-trusted-network-not-following DNS: the same with dnsFollowVPNResolvers off (0059)
              dns-trusted-network-refresh-on-wake DNS: a wake and a settled path change read the network's DNS, so a trusted match a lost notification left stale is dropped (#387)
              dns-trusted-network-withheld-after-wake DNS: after a wake the trusted match waits for the wake's own reading, so no lookup reaches the previous network's server; past the bound it fails closed (0061)
              dns-entry-without-vpn   DNS: with no VPN Conduit is the Mac's DNS through the helper's entry; a Stop removes it (0082)
              dns-entry-conduit-gone  DNS: after a crash the entry goes and the network's own server answers within a second (0082)
              dns-entry-conduit-hung  DNS: a slow Conduit keeps the entry; one that answers nothing loses it in three ticks (0082)
              dns-entry-removal-refused DNS: an entry the store will not remove after a crash is served by the network's own servers (0082)
              dns-entry-older-helper  DNS: a helper from before 0082 gets no entry, and the status says to reinstall it (0082)
              dns-entry-not-possible  DNS: no helper, or another program's key: nothing is taken over and the status says why (0082)
              dns-entry-puts-servers-back DNS: servers an older version replaced go back in every location, also after a crash on the way (0082)
              dns-vpn-override-publishes DNS: a full tunnel gets the helper's own key once the set is live; the VPN's key is never written (0049)
              dns-vpn-override-disconnect DNS: the entry stays when the VPN goes and the relay forgets its servers; the gate turning off gives the VPN its place back (0082)
              dns-vpn-override-stop DNS: Manage system DNS off and a Stop each remove the key before the relay stops (0049)
              dns-entry-vpn-without-usable-server DNS: a full tunnel that lists no server Conduit can ask keeps its own DNS until it lists one (0082)
              dns-vpn-override-split-tunnel DNS: a split tunnel leaves the entry as it is without a VPN (0082)
              dns-vpn-override-flap DNS: through five flaps the entry comes back as soon as the VPN republishes, and internal names resolve (0082)
              dns-vpn-override-tcp-bind-fails DNS: a relay without its TCP half keeps the own key unpublished (0049)
              dns-own-key-conduit-gone DNS: with Conduit gone the relay fails each lookup over to the VPN at once; the owner's exit withdraws the key (0049)
              dns-own-key-conduit-hung DNS: a hung Conduit's lookup is answered by the VPN within the probe budget; three silent ticks withdraw the key (0049)
              dns-own-key-conduit-probe-only DNS: a forwarder that answers only the probe name loses the key, its first lost lookup is answered by the VPN, and it gets the lookups back only once it answers a real query (0049)
              dns-legacy-record-awaits-recovery DNS: an older helper's record is reported at start with the reconnect, and nothing writes the VPN's key (0049)
              dns-own-key-helper-dies DNS: configd removes a dead helper's key; the app re-arms the fresh helper and the key returns (0049)
              dns-own-key-configd-restart DNS: a configd restart that drops the key is answered by one republish, with no new arm (0049)
              dns-own-key-cleanup-pending DNS: a Stop whose removal the store refuses keeps the relay on the VPN's servers until a tick removes the key (0049)
              dns-failover-server-socket-recovers DNS: a VPN server with no socket is skipped, its socket made again with backoff, and asked once back (0049)
              observable-target-redaction  Query/fragment privacy across observations
              private-config-boundary  Private configuration frame: cap, read schedules, redaction and refusals
              private-editor-codec  Private editor read and reply: correlation, admission, observation, reply cap and kinds
              config-resource-bounds  Approved configuration ceilings: exact and one-over, scanner order, encoder refusal
              config-file-boundary  Runtime configuration file: cap, first-key, strict filter, legacy fallback, import and writer gates
              config-sidecar-boundary  Platform and preferences files: 128 KiB cap, raw URL limit, strict grammar, wrong-kind refusal, staged migration (0026)
              config-exact-persistence  Schema-two saves: whole-unit round trips; inexact durations refused before any write
              auth-identity-length    NTLM identity fields: 16-bit boundary accepted; uppercase expansion and oversized fields refused, not credential-unavailable
              security-boundaries     Auth destinations, config rejection, and loopback listeners
              kerberos-service-ticket A TGT without a service ticket is unreachable, not a missing credential
              kerberos-fallback-flood A fallback on every handshake is one event a minute, with the GSS codes
              kerberos-proxy-identity A proxy with a wrong Kerberos proof is refused; one that stops sending it is reported
              kerberos-kdc-recovery   A process-pinned KDC failure recovers after independent ticket acquisition
              kerberos-worker-rotation A fresh worker takes new handshakes while the old one checks its last proof
              ntlm-credential-cache   A burst of NTLM fallbacks reads the saved password once, also across a proxy start; a failing store is reported once
              pool-auth-reset-during-exchange  A reauthentication while an exchange is in flight makes the same pooled connection authenticate again, once
              pool-client-loop-pairing  An upstream connection is dialed on its client's event loop; an idle one on that loop is taken first, and one on another loop is reused rather than dialing
              tunnel-direct-loop-pairing  A direct port tunnel returns every client's bytes, with its remote dialed on the client's event loop (a debug build traps otherwise)
              tunnel-session-restart  Keep two ephemeral listeners independent when an old client drains after restart (#437)
              direct-response-loop-confinement  A direct response whose client is on another event loop finishes on the origin channel's loop (a finish from the client's loop traps)
              network-location-recovery  inactive-location recovery, external edits, and write races
              launch-recovery-ownership  Launch recovery restores DNS on the helper's relay witness, declines a live session, and falls back to the probe and its notice (#201)
              environment-drift       A silently wiped shell environment is repaired with its events; repeats are withheld past the budget; an unsafe profile is left alone (#175)
              journal-integrity       A journal from a newer Conduit fails closed, is kept and reported; a failing disk is one event per episode; version 1 reads in every shape (#182, #191)
              state-writer-lease      Real OS writer lease and root layout in a scratch directory: busy while held, atomic replacement keeps the lock, outside config refused for writing (0017, 0020)
              runtime-file-replacement  Verified runtime config replacement: refusals before I/O, read-back classification over the OS adapter and a fake (0015, 0021)
              framed-runtime-client   Framed client over a simulated host: a lost reply is one send with no replay, a lookup recovers it, an oversize request never reaches the host, a stream ends typed (0014)
              config-file-conditional-replacement  Conditional config replacement: conflict before write on every observed change, pre-read failure, exact sidecar budget, after-check race not excluded (0021, 0026, 0027)
              config-session-replacement  Session-held config replacement: component map, stale baseline kept, each file persists alone, journal untouched, root busy while held (0015, 0021, 0027, 0031)
              runtime-service-wire    v2 representations of the service's answers: changed-incarnation and conflict rejections, subscriber limit, observation loss, revision-free unavailable page (0014)
              tunnel-resolver-cleanup Retry only a failed tunnel resolver removal through a scratch directory (#444)
              split-dns-helper-retry  A refused split-DNS entry-file removal is retried once the helper is available, against the VPN state then (#165)
              lifecycle-stop-overtakes-start  A stop issued during a start's platform work lands last; repeats join it
              settings-retry-request  A refused settings action is retried from its own save, not a later edit (#176)
              reapply-retry           A failed or partial environment re-apply is reported and retried by its drift pass; repeats are abandoned (#194)
              settings-listener-commit  Listener edits are held for a commit; DNS stays on 127.0.0.1 across a listen-host commit
              update-coordinator      Daily update checks, version-change event, and updater report validation (#111)
              update-preflight        Helper rejection blocks install; a compatible retry recovers (#111)
              helper-busy-status      A helper that takes the ping and never answers is busy, not broken; the update refuses as helper_busy (#197)
              helper-caller-refused   A helper pinned to a different build is shown, asked once per burst, and never reads as applied (#282)
              dns-relay-witness       The DNS relay reports its target refused, silent, answered or not running, on the real OS (#201)
              runtime-host-effects    The actual shared RuntimeHost over explicit fakes and a scratch root: failed start on a held port, restart, stop, bounded shutdown (0033)
              control-socket          The control service over real Unix sockets: a killed server's socket is replaced and no other file is, a Stop passes open subscriptions, unreadable requests get their code (0078)
              headless-control        What pmctl asks of pm-proxy, over its socket: status, a refused and an applied reload, an upstream test, and a Stop that ends the process (0078)
              daemon-control          What pmctl asks of the daemon, over its socket, on a fake Mac with managed DNS: a Stop of everything saves nothing and the next Start brings it all back (0080)
              daemon-keeps-running    A daemon launch met at each of its commands to the Mac by a Stop, a Start, a reload or a changed setting: exactly what should run runs, also after the next launch; plus a record that cannot be read or written, and a taken port

            OPTIONS:
              --verbose               Stream per-handler debug logs to stderr
              --perf-baseline         Default to multi-100 and emit process CPU/RSS baseline NDJSON
              --self-test-outcomes     Test-only fixtures: pass, fail, throw, missing, empty, mixed, timeout, cleanup
              --inject-failed-assertion  Test-only: fail the first real scenario assertion
              --help, -h              Show this help

            Pipeline under test:
              FakeClient → LocalProxyServer → FakeUpstreamProxy → FakeOrigin
            """)
            return
        }

        let scenario = args.dropFirst().first(where: { !$0.hasPrefix("--") }) ?? (perfBaseline ? "multi-100" : "all")
        let usageStart = ProcessResourceUsage.capture()
        let wallStart = Date()

        let names: [String]
        if args.contains("--self-test-outcomes") {
            // Deliberate isolated reporting fixtures, never selected by "all".
            switch scenario {
            case "mixed": names = ["fixture-pass", "fixture-fail", "fixture-throw", "fixture-pass"]
            case "cleanup": names = ["fixture-setup-throw", "fixture-cleanup-witness"]
            default: names = ["fixture-" + scenario]
            }
        } else {
            guard scenario == "all" || scenarioNames.contains(scenario) || ownProcessScenarioNames.contains(scenario) else {
                printResults([.failure(name: scenario, error: ScenarioExecutionError(message: "unknown scenario"))])
                exit(2)
            }
            names = scenario == "all" ? scenarioNames : [scenario]
        }
        let failed = await execute(names, args: args, verbose: verbose)
        if perfBaseline {
            let usage = ProcessResourceUsage.capture().delta(from: usageStart, wallSeconds: Date().timeIntervalSince(wallStart))
            printResults([], processUsage: usage)
        }
        ConsoleLogSink().flush()
        if failed { exit(1) }
    }

    private static func execute(_ names: [String], args: [String], verbose: Bool) async -> Bool {
        var failed = false
        for name in names {
            // A hung scenario or cleanup must fail CI, not wait forever. The
            // longest intentional silence is 30 s; allow 120 s for the entire
            // scenario including teardown, independently of the runtime actor.
            let watchdog = DispatchSource.makeTimerSource(queue: .global())
            let deadlineSeconds = args.contains("--self-test-outcomes") && name == "fixture-timeout" ? 0.05 : 120.0
            watchdog.schedule(deadline: .now() + deadlineSeconds)
            watchdog.setEventHandler { @Sendable in
                printResults([.failure(name: name, error: ScenarioExecutionError(message: "scenario/cleanup deadline exceeded"))])
                ConsoleLogSink().flush()
                exit(1)
            }
            watchdog.resume()
            var results = await Task { @RuntimeActor in
                let cleanup = ScenarioCleanup()
                let results: [ScenarioResult]
                do {
                    results = try await ScenarioCleanup.$current.withValue(cleanup) {
                        try await runScenario(name, verbose: verbose)
                    }
                } catch {
                    results = [.failure(name: name, error: error)]
                }
                await cleanup.drain()
                return results
            }.value
            watchdog.cancel()
            if results.isEmpty {
                results = [.failure(name: name, error: ScenarioExecutionError(message: "scenario produced no results"))]
            }
            if args.contains("--inject-failed-assertion") {
                results = results.map { $0.injectingFailedAssertion() }
            }
            // Emit immediately: a later throw must not erase earlier diagnostics.
            printResults(results)
            fflush(nil)
            failed = failed || results.contains { !$0.passed }
        }
        return failed
    }

    /// They measure the whole process, so `all` leaves them out.
    private static let ownProcessScenarioNames = ["memory-growth"]

    // Single list drives the complete suite; each entry is dispatched below.
    static let scenarioNames = [
        "baseline",
        "silent-then-burst",
        "multi",
        "multi-small",
        "high-throughput",
        "multi-100",
        "bounded-writers",
        "protected-snapshot-artifacts",
        "protected-app-log",
        "diagnostic-destination-guard",
        "pac-fetch-bounds",
        "pac-preview",
        "shared-inbound-budget",
        "connection-flood",
        "auth-storm",
        "long-silent",
        "keepalive",
        "health-check",
        "failover",
        "failover-connect",
        "blocked-site",
        "prewarm-selection",
        "flood-slow-drain",
        "forced-proxy-precedence",
        "pac-http-retry",
        "pac-unsupported-only",
        "strict-direct-reachable",
        "strict-hint-vpn-settle",
        "strict-hint-upstream-refusal",
        "client-hangup-after-response",
        "connect-abandoned-before-tunnel",
        "connect-abandoned-no-retry",
        "http-response-interruption",
        "upstream-exchange-failure",
        "gateway-probe-blocklist",
        "request-body-spool",
        "direct-mode-silence",
        "direct-failure-storm",
        "expected-failure-levels",
        "vpn-flap-idle",
        "vpn-flap-stream",
        "vpn-flap-long-outage",
        "vpn-user-disconnect",
        "vpn-rapid-flap-burst",
        "vpn-blind-gap-disconnect",
        "vpn-audit-corrects-dropped-notification",
        "vpn-blind-flap-recovery",
        "vpn-tunnel-removed-while-stopped",
        "vpn-wake-reads-store",
        "vpn-path-change-reads-store",
        "transparent-direct",
        "transparent-handoff",
        "relay-reassert-after-stop",
        "vpn-reconnect-routing",
        "vpn-reconnect-reprobe",
        "vpn-probe-superseded",
        "vpn-startup-rederive",
        "vpn-transition-migration",
        "vpn-transition-setup-race",
        "vpn-transition-direct-http",
        "vpn-transition-late-dial",
        "vpn-existing-stream-failure",
        "browser-retained-pac",
        "network-transition",
        "network-path-churn",
        "vpn-pac-refresh",
        "pac-slow-host",
        "pac-expired-queue",
        "pac-late-answers",
        "pac-route-bounds",
        "upstream-flap",
        "upstream-slow-origin",
        "upstream-silent",
        "half-open-probe-lease",
        "recovery-unreachable-ladder",
        "recovery-ephemeral-rebind",
        "recovery-superseded-by-disconnect",
        "health-restart-superseded",
        "websocket-upgrade",
        "connect-early-direct",
        "connect-early-upstream",
        "server-first-connect",
        "server-first-socks5",
        "audit-hop-response",
        "audit-socks5-rsv",
        "tunnel-target-crlf",
        "tunnel-duplicate-id",
        "tunnel-remote-host-refused",
        "audit-expect-trailers",
        "dns-doh-blocked",
        "dns-doh-slow-peer",
        "dns-doh-upstream-407",
        "dns-upstream-spoof",
        "dns-internal-unreachable-falls-back",
        "dns-ephemeral-pair-rebind",
        "dns-unsatisfied-path",
        "dns-reset-no-negative-answer",
        "dns-no-split-entries",
        "dns-internal-server-circuit",
        "dns-internal-stage-budget",
        "dns-internal-connect-fails",
        "dns-split-follows-vpn",
        "dns-name-missed-before-vpn-servers",
        "dns-proxy-address-hostile-network",
        "dns-proxy-address-office",
        "dns-proxy-address-at-start",
        "dns-proxy-address-over-doh",
        "dns-split-flap-holds",
        "dns-split-detection-failed",
        "dns-split-detection-retries",
        "dns-port-follows-forwarder",
        "dns-port-taken",
        "dns-intercept-withdrawn",
        "intercept-relay-refused",
        "dns-resolver-owners",
        "dns-offvpn-network-resolver",
        "dns-offvpn-network-resolver-not-following",
        "dns-proxy-names-via-tunnel",
        "dns-proxy-names-via-trusted-network",
        "dns-proxy-names-via-trusted-network-not-following",
        "dns-trusted-network-refresh-on-wake",
        "dns-trusted-network-withheld-after-wake",
        "dns-entry-without-vpn",
        "dns-entry-conduit-gone",
        "dns-entry-conduit-hung",
        "dns-entry-removal-refused",
        "dns-entry-older-helper",
        "dns-entry-not-possible",
        "dns-entry-puts-servers-back",
        "dns-vpn-override-publishes",
        "dns-vpn-override-disconnect",
        "dns-vpn-override-stop",
        "dns-entry-vpn-without-usable-server",
        "dns-vpn-override-split-tunnel",
        "dns-vpn-override-flap",
        "dns-vpn-override-tcp-bind-fails",
        "dns-vpn-override-dns-edit",
        "dns-own-key-conduit-gone",
        "dns-own-key-conduit-hung",
        "dns-own-key-conduit-probe-only",
        "dns-legacy-record-awaits-recovery",
        "dns-own-key-helper-dies",
        "dns-own-key-configd-restart",
        "dns-own-key-cleanup-pending",
        "dns-failover-server-socket-recovers",
        "observable-target-redaction",
        "private-config-boundary",
        "private-editor-codec",
        "config-resource-bounds",
        "config-file-boundary",
        "config-sidecar-boundary",
        "config-exact-persistence",
        "auth-identity-length",
        "security-boundaries",
        "auth-none-no-sign-in",
        "auth-none-407",
        "kerberos-service-ticket",
        "kerberos-fallback-flood",
        "kerberos-kdc-recovery",
        "kerberos-worker-rotation",
        "kerberos-proxy-identity",
        "ntlm-credential-cache",
        "pool-auth-reset-during-exchange",
        "pool-client-loop-pairing",
        "tunnel-direct-loop-pairing",
        "tunnel-session-restart",
        "direct-response-loop-confinement",
        "helper-caller-identity",
        "network-location-recovery",
        "launch-recovery-ownership",
        "environment-drift",
        "journal-integrity",
        "state-writer-lease",
        "runtime-file-replacement",
        "framed-runtime-client",
        "runtime-display-bounds",
        "config-file-conditional-replacement",
        "config-session-replacement",
        "runtime-service-wire",
        "tunnel-resolver-cleanup",
        "split-dns-helper-retry",
        "lifecycle-stop-overtakes-start",
        "settings-retry-request",
        "reapply-retry",
        "settings-listener-commit",
        "update-coordinator",
        "update-preflight",
        "helper-busy-status",
        "helper-caller-refused",
        "dns-relay-witness",
        "runtime-host-effects",
        "control-socket",
        "headless-control",
        "daemon-control",
        "daemon-keeps-running",
    ]

    @RuntimeActor private static var setupCleanupCompleted = false

    @RuntimeActor
    static func runScenario(_ name: String, verbose: Bool) async throws -> [ScenarioResult] {
        switch name {
        case "baseline":
            return [try await Scenarios.baselineBurst(verbose: verbose)]
        case "silent-then-burst":
            return [try await Scenarios.silentThenBurst(silentForMs: 8_000, burstBytes: 131_072, verbose: verbose)]
        case "multi":
            return [try await Scenarios.multiConcurrent(clientCount: 30, durationSeconds: 10, verbose: verbose)]
        case "multi-small":
            return [try await Scenarios.multiConcurrent(clientCount: 10, durationSeconds: 10, verbose: verbose)]
        case "high-throughput":
            return [try await Scenarios.highThroughput(durationSeconds: 5, verbose: verbose)]
        case "multi-100":
            return [try await Scenarios.multiConcurrent(clientCount: 100, durationSeconds: 10, verbose: verbose)]
        case "bounded-writers":
            return [try await BoundedWriterScenarios.slowStorage()]
        case "protected-snapshot-artifacts":
            return [try await ProtectedSnapshotScenarios.run()]
        case "protected-app-log":
            return [try await ProtectedLogScenarios.run()]
        case "diagnostic-destination-guard":
            return [try await DiagnosticDestinationGuardScenarios.run()]
        case "pac-fetch-bounds":
            return [try await PACFetchScenarios.bounds()]
        case "pac-preview":
            return [try PACFetchScenarios.preview()]
        case "helper-caller-identity":
            return [try HelperCallerIdentityScenarios.run()]
        case "shared-inbound-budget":
            return [try await AdmissionScenarios.sharedBudget(verbose: verbose)]
        case "connection-flood":
            return [try await Scenarios.connectionFlood(verbose: verbose)]
        case "auth-storm":
            return [try await Scenarios.authStorm(verbose: verbose)]
        case "long-silent":
            return [try await Scenarios.silentThenBurst(silentForMs: 30_000, burstBytes: 262_144, verbose: verbose)]
        case "keepalive":
            return [try await OrchestratorScenarios.keepaliveReadback(verbose: verbose)]
        case "health-check":
            return [try await OrchestratorScenarios.healthCheck(verbose: verbose)]
        case "failover-connect":
            return [try await ConnectFailoverScenarios.run(verbose: verbose)]
        case "blocked-site":
            return [try await ConnectFailoverScenarios.blockedSite(verbose: verbose)]
        case "failover":
            return [try await OrchestratorScenarios.upstreamFailover(verbose: verbose)]
        case "prewarm-selection":
            return [try await OrchestratorScenarios.prewarmKeepsSelection(verbose: verbose)]
        case "flood-slow-drain":
            return [try await Scenarios.floodSlowDrain(verbose: verbose)]
        case "forced-proxy-precedence":
            return [try await ForcedRoutingScenarios.forcedProxyPrecedence(verbose: verbose)]
        case "pac-http-retry":
            return [try await PACHTTPRetryScenarios.run(verbose: verbose)]
        case "pac-unsupported-only":
            return [try await PACRoutingScenarios.unsupportedOnly(verbose: verbose)]
        case "strict-direct-reachable":
            return [try await PACRoutingScenarios.strictDirectReachable(verbose: verbose)]
        case "strict-hint-upstream-refusal":
            return [try await PACRoutingScenarios.strictHintUpstreamRefusal(verbose: verbose)]
        case "strict-hint-vpn-settle":
            return [try await StrictHintSettleScenarios.run(verbose: verbose)]
        case "client-hangup-after-response":
            return [try await ClientHangUpScenarios.run(verbose: verbose)]
        case "memory-growth":
            return [try await MemoryGrowthScenarios.run(verbose: verbose)]
        case "connect-abandoned-before-tunnel":
            return [try await AbandonedConnectScenarios.run(verbose: verbose)]
        case "connect-abandoned-no-retry":
            return [try await AbandonedConnectScenarios.noRetry(verbose: verbose)]
        case "http-response-interruption":
            return [try await ExchangeFailureScenarios.interruptedHTTP()]
        case "upstream-exchange-failure":
            return [try await ExchangeFailureScenarios.run(verbose: verbose)]
        case "request-body-spool":
            return [try await RequestBodySpoolScenarios.run(verbose: verbose)]
        case "gateway-probe-blocklist":
            return [try await PACRoutingScenarios.gatewayProbeBlocklist(verbose: verbose)]
        case "direct-mode-silence":
            return [try await OrchestratorScenarios.directModeSilence(verbose: verbose)]
        case "direct-failure-storm":
            return [try await DirectFailureStormScenarios.run(verbose: verbose)]
        case "expected-failure-levels":
            return [try await ExpectedFailureLevelScenarios.run(verbose: verbose)]
        case "vpn-flap-idle":
            return [try await VPNFlapScenarios.vpnFlapShortIdleTunnel(verbose: verbose)]
        case "vpn-flap-stream":
            return [try await VPNFlapScenarios.vpnFlapShortActiveStream(verbose: verbose)]
        case "vpn-flap-long-outage":
            return [try await VPNFlapScenarios.vpnFlapLongOutage(verbose: verbose)]
        case "vpn-user-disconnect":
            return [try await VPNFlapScenarios.vpnUserDisconnectFastPath(verbose: verbose)]
        case "vpn-rapid-flap-burst":
            return [try await VPNDetectionScenarios.rapidFlapBurst()]
        case "vpn-blind-gap-disconnect":
            return [try await VPNDetectionScenarios.blindGapDisconnect()]
        case "vpn-audit-corrects-dropped-notification":
            return [try await VPNDetectionScenarios.auditCorrectsDroppedNotification()]
        case "vpn-blind-flap-recovery":
            return [try await VPNDetectionScenarios.blindFlapRecovery()]
        case "vpn-tunnel-removed-while-stopped":
            return [try await VPNDetectionScenarios.tunnelRemovedWhileStopped()]
        case "vpn-wake-reads-store":
            return [try await VPNDetectionScenarios.wakeReadsStore()]
        case "vpn-path-change-reads-store":
            return [try await VPNDetectionScenarios.pathChangeReadsStore()]
        case "vpn-reconnect-routing":
            return [try await TransparentProxyScenarios.vpnReconnectRouting(verbose: verbose)]
        case "vpn-reconnect-reprobe":
            return [try await ReconnectReprobeScenarios.failedFirstProbe(verbose: verbose)]
        case "vpn-probe-superseded":
            return [try await ProbeSupersessionScenarios.staleDisconnectProbe(verbose: verbose)]
        case "vpn-startup-rederive":
            return [try await ProbeSupersessionScenarios.startupRederive(verbose: verbose)]
        case "recovery-superseded-by-disconnect":
            return [try await RecoveryLadderScenarios.ladderSupersededByDisconnect(verbose: verbose)]
        case "recovery-unreachable-ladder":
            return [try await RecoveryLadderScenarios.unreachableLadder(verbose: verbose)]
        case "recovery-ephemeral-rebind":
            return [try await RecoveryLadderScenarios.ephemeralRebind(verbose: verbose)]
        case "health-restart-superseded":
            return [try await HealthRestartScenarios.staleCheckAfterRestart(verbose: verbose)]
        case "vpn-transition-migration":
            return [try await VPNTransitionMigrationScenarios.run(verbose: verbose)]
        case "vpn-transition-direct-http":
            return [try await VPNTransitionMigrationScenarios.directHTTPSwept(verbose: verbose)]
        case "vpn-transition-setup-race":
            return [try await VPNTransitionMigrationScenarios.setupRace(verbose: verbose)]
        case "vpn-transition-late-dial":
            return [try await VPNTransitionMigrationScenarios.lateDial(verbose: verbose)]
        case "vpn-existing-stream-failure":
            return [try await TunnelFailureScenarios.vpnExistingStreamFailure(verbose: verbose)]
        case "browser-retained-pac":
            return [try await BrowserPACScenarios.retainedPAC(verbose: verbose)]
        case "relay-reassert-after-stop":
            return [try await RelayReassertScenarios.stopDuringProbe()]
        case "transparent-direct":
            return [try await TransparentProxyScenarios.transparentDirectRouting(verbose: verbose)]
        case "transparent-handoff":
            return [try await TransparentProxyScenarios.transparentHandoff(verbose: verbose)]
        case "network-transition":
            return [try await NetworkTransitionScenarios.networkTransition(verbose: verbose)]
        case "network-path-churn":
            return [try await NetworkTransitionScenarios.networkPathChurn(verbose: verbose)]
        case "vpn-pac-refresh":
            return [try await VPNPACScenarios.refreshOnTransition(verbose: verbose)]
        case "pac-slow-host":
            return [try await PACRevalidationScenarios.slowHost(verbose: verbose)]
        case "pac-late-answers":
            return [try await PACEditScenarios.lateAnswers(verbose: verbose)]
        case "pac-expired-queue":
            return [try await PACRevalidationScenarios.expiredQueue()]
        case "pac-route-bounds":
            return [try await PACRoutingScenarios.routeBounds(verbose: verbose)]
        case "upstream-flap":
            return [try await UpstreamFlapScenarios.upstreamFlap(verbose: verbose)]
        case "upstream-slow-origin":
            return [try await SilentUpstreamScenarios.slowOrigin(verbose: verbose)]
        case "upstream-silent":
            return [try await SilentUpstreamScenarios.silentUpstream(verbose: verbose)]
        case "half-open-probe-lease":
            return [try await ProbeLeaseScenarios.probeLease(verbose: verbose)]
        case "websocket-upgrade":
            return [try await UpgradeScenarios.websocketUpgrade(verbose: verbose)]
        case "connect-early-direct":
            return [try await UpgradeScenarios.connectEarlyData(direct: true, verbose: verbose)]
        case "connect-early-upstream":
            return [try await UpgradeScenarios.connectEarlyData(direct: false, verbose: verbose)]
        case "server-first-connect":
            return [try await ServerFirstScenarios.run(.httpConnect, verbose: verbose)]
        case "server-first-socks5":
            return [try await ServerFirstScenarios.run(.socks5, verbose: verbose)]
        case "audit-hop-response":
            return [try await AuditScenarios.proxiedResponseHopByHop(verbose: verbose)]
        case "audit-socks5-rsv":
            return [try await AuditScenarios.socks5NonZeroRSV(verbose: verbose)]
        case "tunnel-target-crlf":
            return [try await TunnelTargetScenarios.crlfTargetRefused(verbose: verbose)]
        case "tunnel-duplicate-id":
            return [try await TunnelTargetScenarios.duplicateTunnelIDs()]
        case "tunnel-remote-host-refused":
            return [try await TunnelTargetScenarios.proxiedRemoteHostRefused(verbose: verbose)]
        case "audit-expect-trailers":
            return [try await AuditScenarios.expectContinueAndTrailers(verbose: verbose)]
        case "dns-doh-blocked":
            return [try await DNSResolverScenarios.dohBlockedStillAnswers(verbose: verbose)]
        case "dns-doh-slow-peer":
            return [try await DNSHealthScenarios.dohSlowPeer(verbose: verbose)]
        case "dns-doh-upstream-407":
            return [try await DoHProxyAuthScenarios.upstreamChallengeNeverReached(verbose: verbose)]
        case "dns-upstream-spoof":
            return [try await DNSResolverScenarios.upstreamSpoofRejected(verbose: verbose)]
        case "dns-internal-unreachable-falls-back":
            return [try await DNSResolverScenarios.internalUnreachableFallsBack(verbose: verbose)]
        case "dns-ephemeral-pair-rebind":
            return [try await DNSResolverScenarios.ephemeralPairRebind(verbose: verbose)]
        case "dns-unsatisfied-path":
            return [try await DNSHealthScenarios.unsatisfiedPath(verbose: verbose)]
        case "dns-reset-no-negative-answer":
            return [try await DNSHealthScenarios.resetNoNegativeAnswer(verbose: verbose)]
        case "dns-no-split-entries":
            return [try await DNSHealthScenarios.noSplitEntries(verbose: verbose)]
        case "dns-internal-server-circuit":
            return [try await DNSHealthScenarios.internalServerCircuit(verbose: verbose)]
        case "dns-internal-stage-budget":
            return [try await DNSHealthScenarios.internalStageBudget(verbose: verbose)]
        case "dns-internal-connect-fails":
            return [try await DNSHealthScenarios.internalConnectFails(verbose: verbose)]
        case "dns-split-follows-vpn":
            return [try await SplitDNSFollowsVPNScenarios.followsVPN()]
        case "dns-name-missed-before-vpn-servers":
            return [try await SplitDNSFollowsVPNScenarios.nameMissedBeforeServers()]
        case "dns-proxy-address-hostile-network":
            return [try await ProxyAddressScenarios.hostileNetwork()]
        case "dns-proxy-address-office":
            return [try await ProxyAddressScenarios.office()]
        case "dns-proxy-address-at-start":
            return [try await ProxyAddressScenarios.atStart()]
        case "dns-proxy-address-over-doh":
            return [try await ProxyAddressScenarios.overDoH()]
        case "dns-split-flap-holds":
            return [try await SplitDNSFollowsVPNScenarios.flapHolds()]
        case "dns-split-detection-failed":
            return [try await SplitDNSFollowsVPNScenarios.detectionFailed()]
        case "dns-split-detection-retries":
            return [try await SplitDNSFollowsVPNScenarios.detectionRetries()]
        case "dns-port-follows-forwarder":
            return [try await DNSPublicationScenarios.portFollowsForwarder()]
        case "dns-intercept-withdrawn":
            return [try await DNSPublicationScenarios.withdrawnInterceptFile()]
        case "dns-port-taken":
            return [try await DNSPublicationScenarios.portTaken()]
        case "intercept-relay-refused":
            return [try await RelayReassertScenarios.relayRefused()]
        case "dns-resolver-owners":
            return [try await DNSPublicationScenarios.resolverOwners()]
        case "dns-offvpn-network-resolver":
            return [try await NetworkResolverScenarios.offVPNNetworkResolver()]
        case "dns-offvpn-network-resolver-not-following":
            return [try await NetworkResolverScenarios.offVPNNetworkResolver(following: false)]
        case "dns-proxy-names-via-tunnel":
            return [try await ProxyNamesViaTunnelScenarios.proxyNamesViaTunnel()]
        case "dns-proxy-names-via-trusted-network":
            return [try await TrustedNetworkScenarios.proxyNamesViaTrustedNetwork()]
        case "dns-proxy-names-via-trusted-network-not-following":
            return [try await TrustedNetworkScenarios.proxyNamesViaTrustedNetwork(following: false)]
        case "dns-trusted-network-refresh-on-wake":
            return [try await TrustedNetworkScenarios.trustRefreshedOnWakeAndPath()]
        case "dns-trusted-network-withheld-after-wake":
            return [try await TrustedNetworkScenarios.trustWithheldAfterWake()]
        case "dns-entry-without-vpn":
            return [try await DNSEntryScenarios.withoutVPN()]
        case "dns-entry-older-helper":
            return [try await DNSEntryScenarios.olderHelper()]
        case "dns-entry-not-possible":
            return [try await DNSEntryScenarios.noEntryPossible()]
        case "dns-entry-conduit-gone":
            return [try await DNSEntryWithoutVPNScenarios.conduitGone()]
        case "dns-entry-conduit-hung":
            return [try await DNSEntryWithoutVPNScenarios.conduitHung()]
        case "dns-entry-removal-refused":
            return [try await DNSEntryWithoutVPNScenarios.removalRefused()]
        case "dns-entry-puts-servers-back":
            return [try await DNSEntryWithoutVPNScenarios.putsReplacedServersBack()]
        case "dns-vpn-override-publishes":
            return [try await DNSEntryScenarios.publishes()]
        case "dns-vpn-override-disconnect":
            return [try await DNSEntryScenarios.disconnect()]
        case "dns-vpn-override-stop":
            return [try await DNSEntryScenarios.stop()]
        case "dns-entry-vpn-without-usable-server":
            return [try await DNSEntryScenarios.noUsableServer()]
        case "dns-vpn-override-split-tunnel":
            return [try await DNSEntryScenarios.splitTunnel()]
        case "dns-vpn-override-flap":
            return [try await DNSEntryScenarios.flap()]
        case "dns-vpn-override-tcp-bind-fails":
            return [try await DNSEntryScenarios.tcpBindFails()]
        case "dns-vpn-override-dns-edit":
            return [try await DNSEntryScenarios.dnsEdit()]
        case "dns-own-key-conduit-gone":
            return [try await DNSEntryScenarios.ownKeyConduitGone()]
        case "dns-own-key-conduit-hung":
            return [try await DNSEntryScenarios.ownKeyConduitHung()]
        case "dns-own-key-conduit-probe-only":
            return [try await DNSEntryScenarios.ownKeyConduitProbeOnly()]
        case "dns-legacy-record-awaits-recovery":
            return [try await DNSEntryScenarios.legacyRecordAwaitsRecovery()]
        case "dns-own-key-cleanup-pending":
            return [try await DNSEntryScenarios.ownKeyCleanupPending()]
        case "dns-failover-server-socket-recovers":
            return [try await DNSEntryScenarios.failoverServerSocketRecovers()]
        case "dns-own-key-helper-dies":
            return [try await DNSEntryScenarios.ownKeyHelperDies()]
        case "dns-own-key-configd-restart":
            return [try await DNSEntryScenarios.ownKeyConfigdRestart()]
        case "observable-target-redaction":
            return [try await ObservableTargetScenarios.redaction()]
        case "private-config-boundary":
            return [try PrivateConfigBoundaryScenario.run()]
        case "private-editor-codec":
            return [try PrivateEditorCodecScenario.run()]
        case "config-resource-bounds":
            return [try ConfigResourceBoundsScenario.run()]
        case "config-file-boundary":
            return [try ConfigFileBoundaryScenario.run()]
        case "config-sidecar-boundary":
            return [try ConfigSidecarBoundaryScenario.run()]
        case "config-exact-persistence":
            return [try ConfigExactPersistenceScenario.run()]
        case "auth-identity-length":
            return [try AuthIdentityLengthScenario.run()]
        case "security-boundaries":
            return [try await SecurityScenarios.boundaries(verbose: verbose)]
        case "auth-none-no-sign-in":
            return [try await NoSignInScenarios.passes(verbose: verbose)]
        case "auth-none-407":
            return [try await NoSignInScenarios.signInRequired(verbose: verbose)]
        case "kerberos-service-ticket":
            return [try await KerberosScenarios.serviceTicketUnavailable(verbose: verbose)]
        case "kerberos-fallback-flood":
            return [try await KerberosScenarios.fallbackFlood()]
        case "kerberos-proxy-identity":
            return [try await KerberosScenarios.proxyIdentity(verbose: verbose)]
        case "kerberos-kdc-recovery":
            return [try KerberosRecoveryScenarios.negativeCache()]
        case "kerberos-worker-rotation":
            return [try await KerberosWorkerScenarios.rotation()]
        case "ntlm-credential-cache":
            return [try await CredentialCacheScenarios.burstReadsOnce(verbose: verbose)]
        case "pool-auth-reset-during-exchange":
            return [try await PoolConcurrencyScenarios.authResetDuringExchange(verbose: verbose)]
        case "pool-client-loop-pairing":
            return [try await PoolLoopPairingScenarios.clientLoopPairing(verbose: verbose)]
        case "tunnel-direct-loop-pairing":
            return [try await TunnelLoopPairingScenarios.directTunnel(verbose: verbose)]
        case "tunnel-session-restart":
            return [try await TunnelLoopPairingScenarios.restart()]
        case "direct-response-loop-confinement":
            return [try await DirectResponseLoopConfinementScenarios.finishOnOriginLoop()]
        case "network-location-recovery":
            return [try await NetworkLocationScenarios.recovery()]
        case "launch-recovery-ownership":
            return [try LaunchRecoveryScenarios.ownership()]
        case "environment-drift":
            return [try EnvironmentDriftScenarios.run()]
        case "journal-integrity":
            return [try JournalIntegrityScenarios.run()]
        case "state-writer-lease":
            return [try StateWriterLeaseScenario.run()]
        case "runtime-file-replacement":
            return [try RuntimeFileReplacementScenario.run()]
        case "framed-runtime-client":
            return [try await FramedRuntimeClientScenario.run()]
        case "runtime-display-bounds":
            return [try await RuntimeDisplayBoundsScenario.run()]
        case "config-file-conditional-replacement":
            return [try ConfigFileConditionalReplacementScenario.run()]
        case "config-session-replacement":
            return [try ConfigSessionReplacementScenario.run()]
        case "runtime-service-wire":
            return [try await RuntimeServiceWireScenario.run()]
        case "tunnel-resolver-cleanup":
            return [try await TunnelResolverCleanupScenario.run()]
        case "split-dns-helper-retry":
            return [try SplitDNSRepairScenarios.run()]
        case "lifecycle-stop-overtakes-start":
            return [try await LifecycleScenarios.stopOvertakesStart()]
        case "settings-retry-request":
            return [try await SettingsRetryScenarios.retryRequest()]
        case "reapply-retry":
            return [try await ReapplyRetryScenarios.run()]
        case "settings-listener-commit":
            return [try await ListenerCommitScenarios.settingsListenerCommit()]
        case "update-coordinator":
            return [try await UpdateScenarios.coordinator()]
        case "update-preflight":
            return [try await UpdateScenarios.preflight()]
        case "helper-busy-status":
            return [try await HelperBusyScenarios.run()]
        case "helper-caller-refused":
            return [try await HelperCallerRefusedScenarios.run()]
        case "dns-relay-witness":
            return [try DNSRelayWitnessScenarios.run()]
        case "runtime-host-effects":
            return [try await RuntimeHostEffectsScenario.run()]
        case "control-socket":
            return [try await ControlSocketScenario.run()]
        case "headless-control":
            return [try await HeadlessControlScenario.run()]
        case "daemon-control":
            return [try await DaemonControlScenario.run()]
        case "daemon-keeps-running":
            return [try await DaemonKeepsRunningScenario.run()]
        case "fixture-pass", "fixture-fail", "fixture-missing":
            return [.reportingFixture(name: name)]
        case "fixture-throw":
            throw ScenarioExecutionError(message: "intentional fixture error")
        case "fixture-empty":
            return []
        case "fixture-control-socket-holder":
            try await ControlSocketScenario.hold()
            return []
        case "fixture-setup-throw":
            setupCleanupCompleted = false
            ScenarioCleanup.register { setupCleanupCompleted = true }
            throw ScenarioExecutionError(message: "intentional partial setup failure")
        case "fixture-cleanup-witness":
            var result = ScenarioResult.reportingFixture(name: name)
            result.assertions = [.init("partial setup cleaned before next scenario", setupCleanupCompleted)]
            return [result]
        case "fixture-timeout":
            ScenarioCleanup.register { try? await Task.sleep(for: .seconds(10)) }
            return [.reportingFixture(name: "fixture-pass")]
        default:
            throw ScenarioExecutionError(message: "unknown scenario: \(name)")
        }
    }

    private static func printResults(_ results: [ScenarioResult], processUsage: ProcessResourceUsage.Delta? = nil) {
        print("")
        print("═══════════════ pm-sim results ═══════════════")
        for r in results {
            print("")
            print("▌ \(r.name)")
            print("  clients         : opened=\(r.clientsOpened)/\(r.clientCount) firstByte=\(r.clientsWithFirstByte) earlyClose=\(r.clientsClosedEarly)")
            print("  outcome         : \(r.passed ? "PASS" : "FAIL")")
            for assertion in r.assertions {
                print("  [\(assertion.passed ? "pass" : "FAIL")] \(assertion.name)")
            }
            let totalKB = Double(r.totalBytes) / 1024
            print("  bytes (total)   : \(String(format: "%.1f", totalKB)) KB")
            print("  bytes/stream    : min=\(r.minBytes) median=\(r.medianBytes) max=\(r.maxBytes)")
            print("  wall time       : \(String(format: "%.2f", r.durationSeconds)) s")
            print("  aggregate MB/s  : \(String(format: "%.2f", r.aggregateMBps))")
            if let e = r.earliestClose, let l = r.latestClose {
                print("  close span      : earliest=\(String(format: "%.2f", e))s latest=\(String(format: "%.2f", l))s")
            }
            if !r.notes.isEmpty {
                print("  notes           : \(r.notes.joined(separator: ", "))")
            }
        }
        if let processUsage {
            print("")
            print("▌ process resource baseline")
            print("  cpu time        : user=\(String(format: "%.3f", processUsage.userCPUSeconds))s system=\(String(format: "%.3f", processUsage.systemCPUSeconds))s")
            print("  cpu percent     : \(String(format: "%.1f", processUsage.cpuPercent))%")
            print("  max RSS         : \(String(format: "%.1f", Double(processUsage.maxResidentSetSizeBytes) / 1_048_576.0)) MB")
        }
        print("")
        print("══════════════════════════════════════════════")

        // NDJSON line per scenario for later aggregation/analysis.
        for r in results {
            let dict: [String: Any] = [
                "scenario": r.name,
                "passed": r.passed,
                "status": r.passed ? "passed" : "failed",
                "assertions": r.assertions.map { ["name": $0.name, "passed": $0.passed] as [String: Any] },
                "clients": r.clientCount,
                "opened": r.clientsOpened,
                "firstByte": r.clientsWithFirstByte,
                "earlyClose": r.clientsClosedEarly,
                "totalBytes": r.totalBytes,
                "durationSeconds": r.durationSeconds,
                "aggregateMBps": r.aggregateMBps,
                "minBytes": r.minBytes,
                "medianBytes": r.medianBytes,
                "maxBytes": r.maxBytes,
                "earliestCloseSeconds": r.earliestClose ?? NSNull(),
                "latestCloseSeconds": r.latestClose ?? NSNull(),
                "notes": r.notes
            ]
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                print("SIM_NDJSON \(json)")
            }
        }
        if let processUsage {
            let dict: [String: Any] = [
                "kind": "process-resource-baseline",
                "wallSeconds": processUsage.wallSeconds,
                "userCPUSeconds": processUsage.userCPUSeconds,
                "systemCPUSeconds": processUsage.systemCPUSeconds,
                "cpuPercent": processUsage.cpuPercent,
                "maxResidentSetSizeBytes": processUsage.maxResidentSetSizeBytes
            ]
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                print("PERF_NDJSON \(json)")
            }
        }
    }
}

private struct ProcessResourceUsage {
    struct Delta {
        let wallSeconds: Double
        let userCPUSeconds: Double
        let systemCPUSeconds: Double
        let cpuPercent: Double
        let maxResidentSetSizeBytes: Int64
    }

    let userCPUSeconds: Double
    let systemCPUSeconds: Double
    let maxResidentSetSizeBytes: Int64

    static func capture() -> ProcessResourceUsage {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return ProcessResourceUsage(
            userCPUSeconds: seconds(from: usage.ru_utime),
            systemCPUSeconds: seconds(from: usage.ru_stime),
            maxResidentSetSizeBytes: Int64(usage.ru_maxrss)
        )
    }

    func delta(from start: ProcessResourceUsage, wallSeconds: Double) -> Delta {
        let user = max(0, userCPUSeconds - start.userCPUSeconds)
        let system = max(0, systemCPUSeconds - start.systemCPUSeconds)
        let wall = max(wallSeconds, 0.001)
        return Delta(
            wallSeconds: wallSeconds,
            userCPUSeconds: user,
            systemCPUSeconds: system,
            cpuPercent: ((user + system) / wall) * 100,
            maxResidentSetSizeBytes: maxResidentSetSizeBytes
        )
    }

    private static func seconds(from value: timeval) -> Double {
        Double(value.tv_sec) + (Double(value.tv_usec) / 1_000_000.0)
    }
}
