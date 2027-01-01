// SPDX-License-Identifier: Apache-2.0
#if canImport(Darwin)
import Darwin
#endif
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// `start(host:port:)` was asked for any port and could not find one that was
/// free on both UDP and TCP.
package enum DNSForwarderStartError: Error, LocalizedError, Equatable {
    case noEphemeralPortPair(host: String, attempts: Int)

    package var errorDescription: String? {
        switch self {
        case .noEphemeralPortPair(let host, let attempts):
            return "DNS forwarder could not find a port on \(host) that was free on both UDP and TCP in \(attempts) attempts."
        }
    }
}

/// The forwarder's timing and the internal resolver's port. Production uses
/// the defaults; tests shorten the waits so a slow-lookup or idle-connection
/// rule is checked in milliseconds, and point the internal resolver at a
/// local socket instead of port 53.
package struct DNSForwarderTuning: Sendable {
    /// The port internal (split-DNS) servers are asked on.
    package var internalServerPort = 53
    /// Where a configured internal server is reached instead of itself on
    /// `internalServerPort`. macOS has one loopback address, so a test that
    /// needs two distinct servers maps each configured address onto its own
    /// loopback port here. Production leaves it nil.
    package var internalServerEndpoint: (@Sendable (_ server: String) -> (host: String, port: Int))?
    /// How long an internal server may take for a name under a managed
    /// domain. Its reply is the answer; only its silence goes on to DoH.
    package var internalDomainTimeout: TimeAmount = Self.standardInternalDomainTimeout
    package static let standardInternalDomainTimeout: TimeAmount = .milliseconds(2000)
    /// How long the internal attempt for any other name may take before the
    /// DoH stage begins.
    package var internalAttemptTimeout: TimeAmount = .milliseconds(1500)
    /// The most one lookup spends on its internal servers in all, however
    /// many its entry names: half the helper relay's pending window
    /// (`DNSFailoverRelay.queryLifetimeSeconds`), so the DoH race that follows
    /// silence keeps the other half, more than its request timeout. A server
    /// is asked only while a whole attempt fits what is left, and one left
    /// unasked records no silence. Each attempt keeps its own timeout.
    package var internalStageBudget: TimeAmount = .milliseconds(Int64(DNSFailoverRelay.queryLifetimeSeconds * 1000) / 2)
    package var dohRequestTimeout: TimeInterval = DoHSessionFactory.requestTimeout
    package var networkResolverTimeout: TimeAmount = .milliseconds(1500)
    package var lookupWindow: TimeAmount = .milliseconds(Int64(DNSFailoverRelay.queryLifetimeSeconds * 1000))
    /// How long after a transports reset for a wake or a network change a public name is asked of a trusted network's
    /// DNS first, when `dns.trustedNetworkDNSFirstAfterWake` or the profile asks for it (decision 0058 item 12).
    package var recoveryWindow: TimeAmount = .seconds(30)
    /// How long a lookup waits for the network's fresh DNS reading before a withheld trusted match counts as untrusted
    /// (decision 0061).
    package var networkTrustHoldWait: TimeAmount = NetworkTrustHold.freshReadingWait
    /// The clock `recoveryWindow` is measured on, so a test can step past it.
    package var now: @Sendable () -> NIODeadline = { .now() }
    /// Waits out what is left of `lookupWindow` for a lookup re-run after a transports reset; throws when cancelled.
    package var sleep: @Sendable (TimeAmount) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0.nanoseconds))) }
    /// How long a DNS-over-TCP connection with nothing outstanding may stay
    /// silent (see `DNSTCPHandler`).
    package var tcpIdleTimeout: TimeAmount = .seconds(10)

    package init() {}
}

package final class LocalDNSForwarder: @unchecked Sendable {
    /// How many ephemeral ports `start` tries before giving up. A collision
    /// needs another process to hold, on TCP, the one number the kernel just
    /// picked for UDP, so a second in a row is already unlikely.
    package static let ephemeralPairAttempts = 8

    private let group: EventLoopGroup
    private let logger: any LogSink
    private let configProvider: () -> ProxyConfig
    private let splitDNSProvider: (@Sendable () -> SplitDNSTable)?
    private let networkResolverProvider: (@Sendable () -> NetworkTrustState)?
    private let networkTrustHold: NetworkTrustHold?
    private let trustSuggestion: TrustSuggestionHooks?
    private let proxyHostsProvider: (@Sendable () -> ProxyHostNames)?
    private let onResolutionRecovered: (@Sendable (DNSResolutionRecovery) -> Void)?
    private let doHRoute: @Sendable () -> DoHRoute
    private let localProxyPort: @Sendable () -> Int?
    private let withheldIntercept: @Sendable () -> String?
    private let onMetrics: (@Sendable () -> Void)?
    private let tuning: DNSForwarderTuning
    private let tcpMaximumConnections: Int
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let willBindTCP: @Sendable (Int) async -> Void
    private var channel: Channel? {
        didSet { boundPort.withLockedValue { $0 = channel?.localAddress?.port } }
    }
    private let boundPort = NIOLockedValueBox<Int?>(nil)
    private var tcpChannel: Channel?
    private var tcpConnections: DNSTCPConnectionRegistry?
    /// The running resolution core. `start` and `stop` swap it while other threads read it, so the reference is behind a lock.
    private let currentCore = NIOLockedValueBox<DNSResolutionCore?>(nil)
    /// Whether the network path is satisfied, as the orchestrator last reported it (`updateNetworkPath`). Held here, not in the
    /// core, so a forwarder started while the path is down starts refusing. Satisfied until told otherwise: a host without a
    /// path observer, `pm-proxy` for one, resolves as before.
    private let pathSatisfied = NIOLockedValueBox(true)
    /// When the recovery window of the last wake or network change ends (decision 0058 item 12); nil before the first.
    /// Held here, not in the core, so a DNS section edit that restarts the core keeps it.
    private let recoveryWindowEnd = NIOLockedValueBox<NIODeadline?>(nil)
    private var core: DNSResolutionCore? {
        get { currentCore.withLockedValue { $0 } }
        set {
            currentCore.withLockedValue { $0 = newValue }
            answersChanged()
        }
    }
    /// Advanced whenever earlier answers may be wrong now: a start, a stop, a transports reset and a cache clear.
    private let answerEpoch = NIOLockedValueBox<UInt64>(0)

    private func answersChanged() {
        answerEpoch.withLockedValue { $0 &+= 1 }
    }

    package var listeningHost: String? {
        channel?.localAddress?.ipAddress
    }

    package var listeningPort: Int? {
        channel?.localAddress?.port
    }

    /// The TCP listener's port, or nil when only UDP is bound. Always equal to
    /// `listeningPort` when present — see `start(host:port:)`.
    package var tcpListeningPort: Int? {
        tcpChannel?.localAddress?.port
    }

    package init(
        group: EventLoopGroup,
        logger: any LogSink,
        configProvider: @escaping () -> ProxyConfig,
        // The split-DNS table each query consults. Nil reads the manual entries from `configProvider`.
        splitDNSProvider: (@Sendable () -> SplitDNSTable)? = nil,
        networkResolverProvider: (@Sendable () -> NetworkTrustState)? = nil,
        // A trusted match is withheld while this waits or has expired (decision 0061).
        networkTrustHold: NetworkTrustHold? = nil,
        // The trust prompt's test query when decision 0050 item 8 refuses a credential host (decision 0058 item 11).
        trustSuggestion: TrustSuggestionHooks? = nil,
        proxyHostsProvider: (@Sendable () -> ProxyHostNames)? = nil,
        // Called at most once per path, from any thread.
        onResolutionRecovered: (@Sendable (DNSResolutionRecovery) -> Void)? = nil,
        doHRoute: @escaping @Sendable () -> DoHRoute = { .proxyAndDirect },
        localProxyPort: @escaping @Sendable () -> Int? = { nil },
        // An intercept address nothing accepts on: a name whose rule gives it resolves as if the rule were off (#451).
        withheldIntercept: @escaping @Sendable () -> String? = { nil },
        onMetrics: (@Sendable () -> Void)? = nil,
        // Exposed only so tests can drive the slow-lookup and idle rules
        // without waiting out the production timeouts.
        tuning: DNSForwarderTuning = DNSForwarderTuning(),
        // Exposed only so tests can reach the cap without opening 64 sockets.
        tcpMaximumConnections: Int = DNSTCPConnectionRegistry.defaultMaximumConnections,
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        // Runs between the UDP bind and the TCP bind with the port UDP got, so
        // a test can take that TCP port first and meet a real `EADDRINUSE`.
        willBindTCP: @escaping @Sendable (Int) async -> Void = { _ in }
    ) {
        self.group = group
        self.logger = logger
        self.configProvider = configProvider
        self.splitDNSProvider = splitDNSProvider
        self.networkResolverProvider = networkResolverProvider
        self.networkTrustHold = networkTrustHold
        self.trustSuggestion = trustSuggestion
        self.proxyHostsProvider = proxyHostsProvider
        self.onResolutionRecovered = onResolutionRecovered
        self.doHRoute = doHRoute
        self.localProxyPort = localProxyPort
        self.withheldIntercept = withheldIntercept
        self.onMetrics = onMetrics
        self.tuning = tuning
        self.tcpMaximumConnections = tcpMaximumConnections
        self.eventSink = eventSink
        self.willBindTCP = willBindTCP
    }

    /// A UDP handler wired to a fresh resolution core, plus readers for that
    /// core's admission counters.
    ///
    /// Exposed only so a test can pin the rule that a datagram too short to be
    /// a query costs no admission slot. That rule is about work *not* done, and
    /// is invisible from outside: the handler drops the runt silently either
    /// way, and the in-flight gauge cannot show it, because a resolution
    /// admitted for a runt does nothing and returns its slot before any
    /// assertion can run. `admissionDecisionCount` is monotonic and so records
    /// the admission that a correct implementation never attempts.
    package static func makeUDPHandlerForTesting(
        group: EventLoopGroup,
        logger: any LogSink,
        configProvider: @escaping () -> ProxyConfig
    ) -> (
        handler: any ChannelHandler & Sendable,
        inFlightQueryCount: @Sendable () -> Int,
        admissionDecisionCount: @Sendable () -> Int
    ) {
        let core = DNSResolutionCore(
            group: group,
            logger: logger,
            configProvider: configProvider,
            doHRoute: { .proxyAndDirect },
            localProxyPort: { nil },
            pathSatisfied: { true },
            withheldIntercept: { nil },
            onMetrics: nil,
            tuning: DNSForwarderTuning()
        )
        return (DNSUDPHandler(core: core), { core.inFlightQueryCount }, { core.admissionDecisionCount })
    }

    /// Binds UDP and TCP on the same port.
    ///
    /// Order matters: UDP binds first and TCP follows on whatever port UDP
    /// actually got. With `port: 0` — used by `pm-proxy --dns-port 0` and by
    /// the tests — binding both to 0 would land the two listeners on different
    /// ephemeral ports, and a resolver client that retried over TCP would find
    /// nothing there.
    ///
    /// An ephemeral UDP port does not reserve the TCP port of the same number,
    /// so with `port: 0` another process may already hold it. The pair is then
    /// bound again on a fresh port, up to `ephemeralPairAttempts` times, and
    /// `start` throws if none was free on both: a caller that asked for any
    /// port has no reason to settle for half a listener, and `tcpListeningPort`
    /// used to come back nil about once in a few hundred starts. A UDP port
    /// that cannot be released ends the start too, with the channel kept for
    /// `stop()`, rather than binding a second resolver beside it.
    ///
    /// On a configured port a TCP bind failure is not fatal. UDP-only is what
    /// this forwarder shipped as, and a resolver serving UDP is far more useful
    /// than one that refused to start; the failure is an event and a warning
    /// rather than thrown.
    package func start(host: String, port: Int) async throws {
        guard let host = ProxyConfig.loopbackBindHost(host) else {
            throw ConfigValidationError.conflict(description: "DNS requires a loopback bind address because it has no client allowlist.")
        }
        let core = DNSResolutionCore(
            group: group,
            logger: logger,
            configProvider: configProvider,
            splitDNSProvider: splitDNSProvider,
            networkResolverProvider: networkResolverProvider,
            networkTrustHold: networkTrustHold,
            trustSuggestion: trustSuggestion,
            proxyHostsProvider: proxyHostsProvider,
            onResolutionRecovered: onResolutionRecovered,
            doHRoute: doHRoute,
            localProxyPort: localProxyPort,
            pathSatisfied: { [pathSatisfied] in pathSatisfied.withLockedValue { $0 } },
            withheldIntercept: withheldIntercept,
            onMetrics: onMetrics,
            tuning: tuning,
            eventSink: eventSink,
            recoveryWindowEnd: recoveryWindowEnd
        )
        self.core = core

        let bootstrap = DatagramBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.pipeline.addHandler(DNSUDPHandler(core: core))
            }
        let log = logger
        let idleTimeout = tuning.tcpIdleTimeout
        let connections = DNSTCPConnectionRegistry(
            maximumConnections: tcpMaximumConnections,
            logger: logger
        )
        tcpConnections = connections
        let tcpBootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.tcpNoDelay, value: 1)
            .childChannelInitializer { channel in
                guard connections.admit(channel) else {
                    channel.close(promise: nil)
                    return channel.eventLoop.makeSucceededVoidFuture()
                }
                channel.closeFuture.whenComplete { _ in connections.release(channel) }
                return channel.pipeline.addHandler(
                    DNSTCPHandler(core: core, logger: log, idleTimeout: idleTimeout)
                )
            }
        let attempts = port == 0 ? Self.ephemeralPairAttempts : 1
        for attempt in 1...attempts {
            let udp: Channel
            do {
                udp = try await bootstrap.bindClosingOnFailure(host: host, port: port)
            } catch {
                abandonStart(of: core)
                throw error
            }
            let actualHost = udp.localAddress?.ipAddress ?? host
            let actualPort = udp.localAddress?.port ?? port
            await willBindTCP(actualPort)
            do {
                tcpChannel = try await tcpBootstrap.bind(host: host, port: actualPort).get()
                channel = udp
                logger.log(.notice, "DNS forwarder listening on \(actualHost):\(actualPort) (UDP and TCP).", category: .network)
                return
            } catch {
                let inUse = (error as? IOError)?.errnoCode == EADDRINUSE
                guard port == 0, inUse else {
                    // A configured port, or a failure another port would not
                    // cure: serve UDP.
                    eventSink?(RuntimeEvent(
                        kind: .health,
                        event: "dns.tcp_listener_unavailable",
                        detail: "port=\(actualPort) outcome=udp_only error=\(error.displayDescription)"
                    ))
                    logger.log(
                        .warning,
                        "DNS forwarder listening on \(actualHost):\(actualPort) (UDP only) — TCP bind failed: \(error.displayDescription). Clients that retry over TCP after a truncated answer will not reach it.",
                        category: .network
                    )
                    channel = udp
                    tcpConnections = nil
                    return
                }
                do {
                    try await udp.close().get()
                } catch ChannelError.alreadyClosed {
                    // Closed under us; the port is released either way.
                } catch let closeError {
                    // The port may still be bound and answering, and a second
                    // pair beside it would be two resolvers with two caches.
                    // `stop()` keeps the channel and closes it again.
                    channel = udp
                    eventSink?(RuntimeEvent(
                        kind: .health,
                        event: "dns.listener_port_release_failed",
                        detail: "port=\(actualPort) attempt=\(attempt) error=\(closeError.displayDescription)"
                    ))
                    logger.log(
                        .error,
                        "DNS forwarder could not release UDP port \(actualPort) after its TCP port turned out to be held: \(closeError.displayDescription). Not binding another pair beside it.",
                        category: .network
                    )
                    throw closeError
                }
                let last = attempt == attempts
                eventSink?(RuntimeEvent(
                    kind: .health,
                    event: last ? "dns.tcp_listener_unavailable" : "dns.listener_port_retry",
                    detail: last
                        ? "port=\(actualPort) outcome=start_failed attempts=\(attempts)"
                        : "port=\(actualPort) attempt=\(attempt) of=\(attempts) reason=tcp_port_in_use"
                ))
                logger.log(
                    last ? .error : .info,
                    "DNS forwarder got UDP port \(actualPort) but its TCP port is held by another socket (attempt \(attempt) of \(attempts)).",
                    category: .network
                )
            }
        }
        abandonStart(of: core)
        throw DNSForwarderStartError.noEphemeralPortPair(host: host, attempts: attempts)
    }

    /// Releases what a start that holds no channel built. A `URLSession` keeps its delegate until it is invalidated, so a core left
    /// behind keeps its sessions, and everything their delegate reaches, for the life of the process.
    private func abandonStart(of core: DNSResolutionCore) {
        tcpConnections = nil
        self.core = nil
        core.invalidateSessions()
    }

    package func stop() async {
        if let channel {
            _ = try? await channel.close().get()
        }
        if let tcpChannel {
            _ = try? await tcpChannel.close().get()
        }
        channel = nil
        tcpChannel = nil
        // Closing a `ServerBootstrap` channel only stops accepting; the child
        // channels it already accepted survive it, and each one holds the core
        // — so a stopped forwarder would keep answering those clients from the
        // cache, from internal DNS and from intercept rules until their idle
        // window elapsed, and a restart would briefly run two resolvers with
        // separate caches and metrics.
        if let tcpConnections {
            await tcpConnections.closeAll()
        }
        tcpConnections = nil
        core?.invalidateSessions()
        core = nil
        logger.log(.notice, "DNS forwarder stopped.", category: .network)
    }

    /// Discard the current DoH `URLSession`s, build fresh ones, and flush the
    /// per-domain response cache. Called from `ProxyOrchestrator.handleSystemWake()`
    /// and the VPN-recovery branches of `handleVPNStateChange()` because
    /// `URLSession`'s connection pool and per-host TCP keep-alive state survive
    /// system sleep — and in the VPN-while-asleep case those connections become
    /// pinned to a now-defunct utun route. Without this, the next DoH lookup
    /// reuses the dead socket, hits `timeoutIntervalForRequest`, returns nil
    /// for every internet hostname, and the user sees `ERR_NAME_NOT_RESOLVED`
    /// in the browser. See `docs/design-vpn-flap-resilience.md` for the
    /// broader recovery model — these `URLSession`s are NOT covered by the
    /// "Never close active upstream channels" rule (which protects user
    /// streams in `ConnectionPool`); they carry rapid-fire DNS-lookup HTTP
    /// requests where recycling is exactly what we want.
    ///
    /// No-op when the forwarder is stopped (handler is nil). Safe to call
    /// from any actor context.
    /// The port the DoH local-proxy route dials now, nil without a route or while stopped.
    var doHLocalProxyPort: Int? { core?.doHLocalProxyPort }

    /// Whether the running forwarder's DoH local-proxy route dials another endpoint than the config and the live listener name now;
    /// false while stopped, since a start builds the route from both.
    var doHLocalProxyRouteIsStale: Bool { core?.doHLocalProxyRouteIsStale ?? false }

    /// The route a DoH lookup starting now races.
    var doHRouteForNewLookups: DoHRoute { doHRoute() }

    /// Every DoH session the running forwarder holds; empty while stopped.
    /// Tests and pm-sim run `ProxyChallengeCanary` on these before they let a
    /// proxy answer 407.
    package var doHSessions: [URLSession] { core?.doHSessions ?? [] }

    /// The `dns.transports_reset` sources that open the recovery window of decision 0058 item 12: the Mac woke, or its
    /// network path moved. A VPN coming up or a moved proxy listener is not a new network whose DNS a lookup should try first.
    package static let recoveryWindowReasons: Set<String> = ["system_wake", "network_change"]

    /// A reset for one of `recoveryWindowReasons` starts, or extends, `tuning.recoveryWindow` from now, also while the
    /// forwarder is stopped, so a forwarder started inside the window still uses it.
    package func resetUpstreamTransports(reason: String) {
        if Self.recoveryWindowReasons.contains(reason) {
            let end = tuning.now() + tuning.recoveryWindow
            recoveryWindowEnd.withLockedValue { $0 = $0.map { max($0, end) } ?? end }
        }
        guard let core else {
            logger.log(.debug, "DNS forwarder transports reset skipped (forwarder not running). reason=\(reason)", category: .network)
            return
        }
        answersChanged()
        let cancelled = core.resetUpstreamTransports()
        logger.log(
            .notice,
            "DNS forwarder transports reset (reason=\(reason)); \(cancelled) lookup(s) in flight cancelled, internal-server circuits closed.",
            category: .network
        )
    }

    /// Records whether the network path is satisfied. While it is not, every lookup that neither an intercept rule nor the cache
    /// answers is dropped at once, with no reply a stub could cache, instead of an internal or DoH attempt that cannot succeed and
    /// would hold its slot for the whole attempt (#292). The orchestrator calls this for every material path change it sees, running or not; the lookups
    /// already in flight are cancelled by the transports reset that follows the same change.
    package func updateNetworkPath(satisfied: Bool) {
        pathSatisfied.withLockedValue { $0 = satisfied }
    }

    /// The last path report (`updateNetworkPath`), satisfied until one arrives.
    package var networkPathSatisfied: Bool {
        pathSatisfied.withLockedValue { $0 }
    }

    /// Admitted lookups that have not released their slot. Test-only accessor, like `cachedResponseCount`.
    package var inFlightQueryCount: Int {
        core?.inFlightQueryCount ?? 0
    }

    /// Clear again at settlement to retire answers and lookups started during the burst (#198, #200).
    /// Returns the entries dropped, or nil while stopped. The transports stay in service.
    package func clearResponseCache(reason: String) -> Int? {
        guard let core else { return nil }
        answersChanged()
        let dropped = core.clearResponseCache()
        logger.log(.info, "DNS forwarder response cache cleared (reason=\(reason), entries=\(dropped)).", category: .network)
        return dropped
    }

    // MARK: - The proxies' own names (decision 0085)

    /// What the forwarder's answers to `ProxyAddressLookup` depend on. Answers from one context are not used in another.
    struct ProxyLookupContext: Equatable, Sendable {
        let running: Bool
        let epoch: UInt64
        let table: SplitDNSTable
        let trust: NetworkTrustState
        let trustIsOpen: Bool
    }

    var proxyLookupContext: ProxyLookupContext {
        ProxyLookupContext(
            running: core != nil,
            epoch: answerEpoch.withLockedValue { $0 },
            table: splitDNSProvider?() ?? SplitDNSTable(manual: configProvider().dnsEntries, detected: []),
            trust: networkResolverProvider?() ?? .none,
            trustIsOpen: networkTrustHold.map { $0.current == .open } ?? true
        )
    }

    /// Answers `query` as if it came through the DNS entry, but uncached and with DNS over HTTPS going direct. Nil without an answer.
    func resolveForProxy(_ query: [UInt8]) async -> [UInt8]? {
        guard let core, let ticket = core.admitQuery() else { return nil }
        defer { core.releaseQuery(ticket) }
        return await core.resolve(query: query, ticket: ticket, purpose: .proxyAddress)
    }

    /// Asks the server of another tool's rule, through `interface` only when it names one.
    func askForProxy(_ query: [UInt8], server: String, port: Int, interface: String?, timeout: TimeAmount) async -> [UInt8]? {
        await core?.forwardUDP(query: query, server: server, timeout: timeout, rule: (port, interface))
    }

    func isOnTrustedNetwork() async -> Bool {
        if let networkTrustHold, await !networkTrustHold.trustInEffect() { return false }
        return networkResolverProvider?().match != nil
    }

    /// The domains a name without dots is looked up under: a tunnel's search domains (`tunnel`), which hold also while Conduit does not
    /// follow the VPN's servers, then the domains it claims while its servers are in use, else a trusted network's.
    func proxySearchDomains(tunnel: [String]) async -> [String] {
        let table = proxyLookupContext.table
        var others: [String] = []
        if table.usesPushedServers {
            others = table.rules.filter { $0.origins.contains { $0 != .manual } }.map(\.domain)
        } else if await isOnTrustedNetwork() {
            others = networkResolverProvider?().network.domains ?? []
        }
        return tunnel + others.filter { !tunnel.contains($0) }
    }

    /// Where the helper's relay listens for the DNS entry, on 127.0.0.1 (decision 0082).
    private static let relayPort = 53

    /// Whether a rule that names this server sends its names back to Conduit: to the forwarder, or to the helper's relay.
    func isOwnEndpoint(_ address: String, port: Int) -> Bool {
        // Another tool may listen on the same port of another loopback address.
        address == ProxyConfig.dnsForwarderHost && (port == boundPort.withLockedValue { $0 } || port == Self.relayPort)
    }

    /// Number of cached DNS response entries. Test-only accessor — production
    /// code must not depend on the absolute count (the cache is allowed to
    /// evict opportunistically). Used to verify `resetUpstreamTransports`
    /// flushes the cache.
    package var cachedResponseCount: Int {
        core?.cachedResponseCount ?? 0
    }

    /// The running core's counters, or nil while stopped. Each start builds a new core, so these are this run's.
    var metricCounts: DNSMetricCounts? {
        core?.metricCounts
    }
}

/// One reading of a resolution core's counters.
struct DNSMetricCounts: Equatable {
    var queries: Int
    var dohFallbacks: Int
    var cacheHits: Int
    var networkResolverFallbacks: Int = 0
}

package struct DNSResolutionRecovery: Equatable, Sendable {
    package let unansweredBefore: Int
    package let viaNetworkResolver: Bool
}

/// Container for the DoH-fetch `URLSession` pair. Held inside a lock so we
/// can atomically swap it on `resetUpstreamTransports()` without racing with
/// in-flight DoH requests reading the sessions in `resolveViaDoH`.
private struct DoHTransports: @unchecked Sendable {
    // NEVER call `invalidate()` while a DoH fetch may still be using these
    // sessions: `URLSession.data(for:)` on an invalidated session raises an
    // Objective-C `NSInvalidArgumentException` from CFNetwork
    // (`taskForClassInfo:`) that Swift cannot catch — the process aborts
    // (observed as the 2026-07-01 SIGABRT). All invalidation goes through
    // `DoHTransportsHandle`, which defers it until in-flight uses drain.
    let direct: URLSession
    let localProxy: URLSession?
    let localProxyPort: Int?
    /// `host:port` of the listener `localProxy` dials, for the warning when it refuses a tunnel.
    let localProxyEndpoint: String?

    init(config: ProxyConfig, boundPort: Int?, delegate: ProxyChallengeRefusingDelegate, timeout: TimeInterval) {
        self.direct = DoHSessionFactory.session(for: DoHSessionFactory.Route(proxy: nil), delegate: delegate, timeout: timeout)
        let localRoute = DoHSessionFactory.localProxyRoute(config: config, boundPort: boundPort)
        self.localProxyPort = localRoute?.proxy?.port
        self.localProxyEndpoint = localRoute?.endpoint
        self.localProxy = localRoute.map { DoHSessionFactory.session(for: $0, delegate: delegate, timeout: timeout) }
    }

    var all: [URLSession] { [direct] + (localProxy.map { [$0] } ?? []) }

    func invalidate() {
        direct.invalidateAndCancel()
        localProxy?.invalidateAndCancel()
    }

    /// Each session with the proxy it dials, nil for direct.
    func sessions(for route: DoHRoute) -> [(session: URLSession, proxy: String?)] {
        guard let localProxy, route == .proxyAndDirect else { return [(direct, nil)] }
        return [(direct, nil), (localProxy, localProxyEndpoint)]
    }
}

/// What the fetches of one lookup saw besides an answer.
private struct DoHFetchObservations: Sendable {
    var statuses: Set<Int> = []
    /// The proxies that refused a tunnel to a provider.
    var tunnelRefusedBy: Set<String> = []

    /// CFNetwork fails a request with error 310 when the proxy answers the CONNECT for an HTTPS provider with anything but
    /// success, and the error carries no status.
    mutating func record(_ error: Error, proxy: String?) {
        let error = error as NSError
        guard let proxy, error.domain == kCFErrorDomainCFNetwork as String,
              error.code == Int(CFNetworkErrors.cfErrorHTTPSProxyConnectionFailure.rawValue) else { return }
        tunnelRefusedBy.insert(proxy)
    }
}

/// Why every provider failed, as far as one lookup could see. The warning
/// repeats at once when this changes and at most every 5 s while it holds.
struct DoHFailureSignature: Equatable {
    let statuses: [Int]
    /// A proxy on one of the routes asked for authentication and the session
    /// cancelled the request (`auth.proxy_challenge_refused`).
    let proxyChallengeRefused: Bool
    /// The listeners that refused a tunnel to a provider (`DoHFetchObservations.record`), sorted.
    var tunnelRefusedBy: [String] = []

    var explanation: String {
        var proxyCauses: [String] = []
        if proxyChallengeRefused {
            proxyCauses.append("a proxy on the route asked for authentication and Conduit refused the challenge instead of asking macOS for a credential (auth.proxy_challenge_refused names the proxy)")
        }
        if !tunnelRefusedBy.isEmpty {
            proxyCauses.append("the CONNECT through Conduit's listener at \(tunnelRefusedBy.joined(separator: ", ")) failed for a provider (CFNetwork error 310, which does not carry the listener's status); one possible cause is the upstream behind it refusing, blocking or failing to reach the provider")
        }
        let advice = "Public names cannot be resolved until a reachable provider is configured (IP-literal endpoints avoid both failure modes)."
        let proxies = proxyCauses.joined(separator: "; also, ")
        switch (statuses.isEmpty, proxyCauses.isEmpty) {
        case (true, false):
            return "\(proxies), and no other route got an HTTP response. Public names cannot be resolved until a route to a provider works without that proxy."
        case (true, true):
            return "no HTTP response at all — the providers were unreachable, timed out, or their hostnames did not resolve. \(advice)"
        case (false, let noProxyCause):
            let answered = "every attempt that got a response answered HTTP \(statuses.map(String.init).joined(separator: "/")) instead of a DNS payload, which is what a DoH-blocking proxy looks like"
            return noProxyCause ? "\(answered). \(advice)" : "\(answered); also, \(proxies). \(advice)"
        }
    }
}

/// Reference-counted lifecycle guard around a `DoHTransports` value.
///
/// Invariant: `transports.invalidate()` runs exactly once, and only when the
/// handle is retired AND no `beginUse()`/`endUse()` window is open. This is
/// what makes `resetUpstreamTransports()` safe to call concurrently with
/// in-flight DoH queries — the old sessions stay valid until the last query
/// that snapshotted them finishes (bounded by the sessions' own 4 s request /
/// 8 s resource timeouts), then get invalidated by whichever side closes the
/// window last. Fresh queries never see a retired handle's sessions because
/// `beginUse()` refuses once retired.
private final class DoHTransportsHandle: @unchecked Sendable {
    let transports: DoHTransports
    private let lock = NSLock()
    private var activeUses = 0
    private var retired = false

    init(transports: DoHTransports) {
        self.transports = transports
    }

    /// Opens a use window. Returns false when the handle has been retired —
    /// the caller must re-read the current handle (or give up) instead of
    /// touching `transports`.
    func beginUse() -> Bool {
        lock.withLock {
            guard !retired else { return false }
            activeUses += 1
            return true
        }
    }

    /// Closes a use window. Runs the deferred invalidation if this was the
    /// last open window on a retired handle.
    func endUse() {
        let invalidateNow: Bool = lock.withLock {
            activeUses -= 1
            return retired && activeUses == 0
        }
        if invalidateNow {
            transports.invalidate()
        }
    }

    var isRetired: Bool { lock.withLock { retired } }

    /// Marks the handle retired. Invalidates immediately when idle; otherwise
    /// the last `endUse()` performs the invalidation. Idempotent.
    func retire() {
        let invalidateNow: Bool = lock.withLock {
            guard !retired else { return false }
            retired = true
            return activeUses == 0
        }
        if invalidateNow {
            transports.invalidate()
        }
    }
}

/// The query→response engine, independent of how the query arrived.
///
/// UDP and TCP are two framings of the same protocol, and everything that makes
/// an answer — intercept rules, the response cache, the internal-then-DoH
/// ladder, the DoH transports and their reset contract, the metrics counters —
/// must be *one* instance shared by both. Splitting that state per transport
/// would give a TCP retry a cold cache and its own `URLSession` pool, and would
/// make `resetUpstreamTransports` reset only half the forwarder.
///
/// `resolve(query:ticket:)` answers when it possibly can: it returns SERVFAIL
/// rather than nil for lookups that failed. It returns nil, no reply, only for
/// a query so malformed that no well-formed response can echo its question, and
/// for a lookup that this forwarder's own state left unanswered (a transports
/// reset, or no network path): a stub caches SERVFAIL, and retries silence.
final class DNSResolutionCore: @unchecked Sendable {
    private let group: EventLoopGroup
    private let logger: any LogSink
    private let configProvider: () -> ProxyConfig
    private let splitDNSProvider: (@Sendable () -> SplitDNSTable)?
    private let networkResolverProvider: (@Sendable () -> NetworkTrustState)?
    private let networkTrustHold: NetworkTrustHold?
    private let trustSuggestion: TrustSuggestionHooks?
    private let proxyHostsProvider: (@Sendable () -> ProxyHostNames)?
    private let onResolutionRecovered: (@Sendable (DNSResolutionRecovery) -> Void)?
    private let doHRoute: @Sendable () -> DoHRoute
    private let localProxyPort: @Sendable () -> Int?
    private let pathSatisfied: @Sendable () -> Bool
    private let withheldIntercept: @Sendable () -> String?
    private let onMetrics: (@Sendable () -> Void)?
    private let tuning: DNSForwarderTuning
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    /// Holds `dns.split_dns_doh_fallback` to one event per split-DNS domain
    /// and outcome per minute. Off the VPN every lookup under the domain
    /// falls back, and nothing caches the answer, so the event would
    /// otherwise fire on every query.
    private let splitDNSFallbackGate = RuntimeEventRepeatGate()
    /// Holds `dns.internal_server_circuit_opened` and `_closed` to one per
    /// server and direction per minute.
    private let circuitEventGate = RuntimeEventRepeatGate()
    /// Holds `dns.unsatisfied_path_dropped` to one per 5 s: a wake with no
    /// network brings a burst of lookups, and every one of them is dropped.
    private let unsatisfiedPathGate = RuntimeEventRepeatGate(repeatInterval: 5)
    /// One `dns.reset_lookup_rerun` per outcome and cause per minute: a reset cancels every lookup in flight at once.
    private let resetLookupGate = RuntimeEventRepeatGate()
    /// One `dns.network_resolver_fallback` per outcome per minute: with DoH blocked, every new name falls back.
    private let networkFallbackGate = RuntimeEventRepeatGate()
    /// One `dns.proxy_host_via_tunnel` per outcome per minute, as for the network fallback.
    private let proxyHostViaTunnelGate = RuntimeEventRepeatGate()
    /// One `dns.proxy_host_via_trusted_network` per outcome per minute, as for the tunnel.
    private let proxyHostViaTrustedNetworkGate = RuntimeEventRepeatGate()
    /// One `dns.network_first_after_wake` per outcome per minute: a wake brings a burst of new names.
    private let networkFirstGate = RuntimeEventRepeatGate()
    /// The forwarder's `recoveryWindowEnd`, read on each public lookup.
    private let recoveryWindowEnd: NIOLockedValueBox<NIODeadline?>
    /// What circuit events and logs call a network server, never its address.
    static let networkResolverLabel = "network-resolver"
    private let serverHealth = InternalServerHealth()
    private let resolutionWatch = NIOLockedValueBox(ResolutionWatch())

    private struct ResolutionWatch {
        var armed = true
        var unanswered = 0
    }
    /// A split-DNS name's DoH fallback answer is a public stand-in for an
    /// internal answer, so its TTL is cut to what the intercept path uses:
    /// once the VPN is up, the OS and browser caches let the internal answer
    /// through within seconds (decision 0043, #290).
    static let splitDNSFallbackTTL: UInt32 = 5
    /// A public "no such name" can be about an internal name asked just before a VPN's servers are in use. macOS keeps
    /// it for the zone's own time, often hours, and a VPN that connects does not clear it, so its TTLs are cut to this.
    /// macOS then uses its own minimum for a negative answer, about 77 s (0082's evidence), not this value.
    static let publicNXDOMAINTTL: UInt32 = 5
    private let lock = NSLock()
    private var queryCount = 0
    private var dohCount = 0
    private var cacheHitCount = 0
    private var networkFallbackCount = 0
    /// Caps concurrent in-flight resolutions.
    ///
    /// Sized for a reconnect burst while the 0049 override sends every lookup
    /// on the Mac here (#328). A slot holds at most one upstream request at a time.
    ///
    /// A plain counter behind a lock, not a `DispatchSemaphore`: acquisition is
    /// a non-blocking try (an over-limit query is answered SERVFAIL, never
    /// queued), so the semaphore bought nothing, and `DispatchSemaphore.wait`
    /// is unavailable from async contexts under Swift 6 — blocking a
    /// cooperative-pool thread is exactly what it would do.
    static let maximumInFlightQueries = 256
    private let admission = NIOLockedValueBox(AdmissionState())

    private struct AdmissionState {
        /// Admitted resolutions that have not yet released their slot, by
        /// ticket, with the task running each one's current attempt once
        /// `track` has it. Bounded by `maximumInFlightQueries`.
        var inFlight: [Int: Task<AttemptOutcome, Never>?] = [:]
        var nextTicket = 0
        /// Advanced by every `cancelInFlightQueries`. An attempt started under
        /// an older generation that is tracked afterwards is cancelled at
        /// once, so a reset between its start and `track` misses nothing.
        var generation = 0
        /// Every admission decision ever taken, granted or refused. Monotonic,
        /// and that is the point: `inFlight` is a gauge, so a resolution that
        /// finishes returns it to zero and nothing downstream can tell "never
        /// admitted" from "admitted and already done". This distinguishes them.
        var decisions = 0
    }

    /// One admitted lookup's slot, from `admitQuery()` to `releaseQuery(_:)`.
    struct QueryTicket: Sendable {
        fileprivate let id: Int
        fileprivate let generation: Int
    }

    /// Who a lookup is for.
    enum Purpose: Sendable {
        case client
        /// Conduit's own connection to a proxy or to the PAC file's host (decision 0085): the name is protected whatever the
        /// configuration says of it, DNS over HTTPS goes direct, and `ProxyAddressLookup` keeps the answer, not the cache here.
        case proxyAddress
    }

    /// How one attempt at a lookup ended: with what to send (nil sends nothing), or cancelled by a reset or its deadline.
    fileprivate enum AttemptOutcome: Sendable {
        case finished([UInt8]?)
        case cancelled
    }
    /// A DoH outage is not per-query, but the warning that reports it is: one
    /// browser page load asks for dozens of public names, and every one of them
    /// would emit its own near-identical "all providers failed" line for a
    /// single root cause. Report at most once per this interval, carrying the
    /// count suppressed since the last report — the same shape as
    /// `DNSTCPConnectionRegistry.refusalCountToReport()`.
    private static let dohFailureReportInterval: TimeInterval = 5
    private let dohFailureLock = NSLock()
    private var dohFailuresSinceLastReport = 0
    private var lastDoHFailureReport: Date?
    private var lastDoHFailureSignature: DoHFailureSignature?
    /// Swappable on `resetUpstreamTransports`. Reads via `currentHandle()`
    /// take the lock briefly, copy the reference out, release the lock —
    /// keeping the rest of the DoH path lock-free. Session invalidation is
    /// deferred through the handle's use-count (see `DoHTransportsHandle`).
    private let transportsBox: NIOLockedValueBox<DoHTransportsHandle>
    private let proxyChallengeDelegate: ProxyChallengeRefusingDelegate
    private let responseCache = DNSResponseCache()

    init(
        group: EventLoopGroup,
        logger: any LogSink,
        configProvider: @escaping () -> ProxyConfig,
        splitDNSProvider: (@Sendable () -> SplitDNSTable)? = nil,
        networkResolverProvider: (@Sendable () -> NetworkTrustState)? = nil,
        // A trusted match is withheld while this waits or has expired (decision 0061).
        networkTrustHold: NetworkTrustHold? = nil,
        // The trust prompt's test query when decision 0050 item 8 refuses a credential host (decision 0058 item 11).
        trustSuggestion: TrustSuggestionHooks? = nil,
        proxyHostsProvider: (@Sendable () -> ProxyHostNames)? = nil,
        onResolutionRecovered: (@Sendable (DNSResolutionRecovery) -> Void)? = nil,
        doHRoute: @escaping @Sendable () -> DoHRoute,
        localProxyPort: @escaping @Sendable () -> Int?,
        pathSatisfied: @escaping @Sendable () -> Bool,
        withheldIntercept: @escaping @Sendable () -> String?,
        onMetrics: (@Sendable () -> Void)? = nil,
        tuning: DNSForwarderTuning,
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        recoveryWindowEnd: NIOLockedValueBox<NIODeadline?> = NIOLockedValueBox(nil)
    ) {
        self.tuning = tuning
        self.eventSink = eventSink
        self.recoveryWindowEnd = recoveryWindowEnd
        self.group = group
        self.logger = logger
        self.configProvider = configProvider
        self.splitDNSProvider = splitDNSProvider
        self.networkResolverProvider = networkResolverProvider
        self.networkTrustHold = networkTrustHold
        self.trustSuggestion = trustSuggestion
        self.proxyHostsProvider = proxyHostsProvider
        self.onResolutionRecovered = onResolutionRecovered
        self.doHRoute = doHRoute
        self.localProxyPort = localProxyPort
        self.pathSatisfied = pathSatisfied
        self.withheldIntercept = withheldIntercept
        self.onMetrics = onMetrics
        let delegate = ProxyChallengeRefusingDelegate(client: .doh) { event in
            eventSink?(event)
            logger.log(
                .warning,
                "DNS: refused a proxy-authentication challenge on a DoH lookup (\(event.detail ?? "")). Conduit never asks macOS for proxy credentials.",
                category: .network
            )
        }
        self.proxyChallengeDelegate = delegate
        self.transportsBox = NIOLockedValueBox(
            DoHTransportsHandle(transports: DoHTransports(
                config: configProvider(), boundPort: localProxyPort(), delegate: delegate, timeout: tuning.dohRequestTimeout
            ))
        )
    }

    private func currentHandle() -> DoHTransportsHandle {
        transportsBox.withLockedValue { $0 }
    }

    var doHLocalProxyPort: Int? { currentHandle().transports.localProxyPort }

    var doHLocalProxyRouteIsStale: Bool {
        let wanted = DoHSessionFactory.localProxyRoute(config: configProvider(), boundPort: localProxyPort())?.endpoint
        return currentHandle().transports.localProxyEndpoint != wanted
    }

    /// Every DoH session of the current transports, so a test can check each
    /// one's challenge handling before it lets a proxy answer 407.
    var doHSessions: [URLSession] { currentHandle().transports.all }

    func invalidateSessions() {
        // Retire, don't invalidate directly: a `resolveViaDoH` call that
        // snapshotted this handle may still have fetches in flight, and
        // `data(for:)` on an invalidated session aborts the process (see
        // `DoHTransports`). The handle invalidates once those drain.
        // Under the box's lock, so a reset building fresh transports meanwhile sees the retirement and does not install them.
        transportsBox.withLockedValue { $0.retire() }
    }

    /// Tear down the in-flight DoH `URLSession`s, swap in fresh ones built
    /// against the latest config, and flush the response cache. The fresh
    /// sessions start with an empty TCP connection pool and an empty
    /// host-resolution cache, which is exactly what we need after a wake or
    /// VPN-route change has invalidated the old sockets. Cache flush is the
    /// belt: even though cached A records remain semantically valid across a
    /// network event, dropping them forces a fresh end-to-end probe of the
    /// DoH path on the very next query, so the user sees the recovery
    /// immediately instead of after the cached entry's TTL expires.
    ///
    /// The lookups in flight are cancelled too (#292): what they were waiting
    /// on belongs to the path that just went away, and each one held a slot
    /// for up to the internal timeout plus the DoH resource timeout. A
    /// cancelled lookup is re-run once on the fresh transports, or dropped
    /// (see `resolve`). The internal-server circuits close as well: silence
    /// on the old path says nothing about the new one. Returns the lookups
    /// cancelled.
    @discardableResult
    func resetUpstreamTransports() -> Int {
        let fresh = DoHTransportsHandle(transports: DoHTransports(
            config: configProvider(), boundPort: localProxyPort(), delegate: proxyChallengeDelegate,
            timeout: tuning.dohRequestTimeout
        ))
        let replaced = transportsBox.withLockedValue { current -> DoHTransportsHandle? in
            guard !current.isRetired else { return nil }
            let captured = current
            current = fresh
            return captured
        }
        // The core was retired while the fresh transports were built: nothing would invalidate them.
        guard let old = replaced else {
            fresh.retire()
            return 0
        }
        // Retire (deferred invalidate), never invalidate directly — in-flight
        // DoH fetches that snapshotted `old` finish against still-valid
        // sessions (bounded by their 4 s/8 s timeouts) and the last one out
        // invalidates. Direct invalidation here raced those fetches and
        // crashed the process with an uncatchable CFNetwork NSException.
        // Cancelling the lookups only makes those fetches finish sooner: the
        // use window closes when `resolveViaDoH` returns, as before.
        old.retire()
        responseCache.clear()
        serverHealth.reset()
        resolutionWatch.withLockedValue { $0 = ResolutionWatch() }
        return cancelInFlightQueries()
    }

    /// Cancels every admitted lookup's current attempt. Each one ends as soon
    /// as it notices, and its lookup re-runs or drops it (see `resolve`).
    private func cancelInFlightQueries() -> Int {
        let tasks = admission.withLockedValue { state -> [Task<AttemptOutcome, Never>] in
            state.generation += 1
            return state.inFlight.values.compactMap { $0 }
        }
        for task in tasks { task.cancel() }
        return tasks.count
    }

    var cachedResponseCount: Int {
        responseCache.entryCount
    }

    /// Drops every cached response; returns how many there were.
    func clearResponseCache() -> Int {
        responseCache.clear()
    }

    /// Non-blocking admission check. **Call this on the event loop, before
    /// spawning a resolution task**, and pair every `true` with exactly one
    /// `releaseQuery()`.
    ///
    /// The gate has to sit in front of task creation, not inside `resolve`.
    /// Under a flood, checking inside means every datagram still allocates a
    /// `Task` and captures its query buffer before being turned away, so the
    /// queue of pending rejections grows without any configured bound — the
    /// cap stops bounding the work and only bounds the concurrency of work
    /// already committed to. Gating first is what the `DispatchSemaphore` this
    /// replaced did from `channelRead`.
    func admitQuery() -> QueryTicket? {
        admission.withLockedValue { state in
            state.decisions += 1
            guard state.inFlight.count < Self.maximumInFlightQueries else { return nil }
            state.nextTicket &+= 1
            // The slot counts from here; `track` brings the attempt. A reset
            // in between has nothing to cancel yet, and `track` makes up for
            // it through the generation.
            state.inFlight.updateValue(nil, forKey: state.nextTicket)
            return QueryTicket(id: state.nextTicket, generation: state.generation)
        }
    }

    /// Registers `task` as `ticket`'s current attempt, so a transports reset
    /// can cancel it. An attempt started before a reset is cancelled now.
    private func track(_ task: Task<AttemptOutcome, Never>, for ticket: QueryTicket, startedIn generation: Int) {
        let cancelNow = admission.withLockedValue { state -> Bool in
            guard state.inFlight.index(forKey: ticket.id) != nil else { return false }
            state.inFlight[ticket.id] = task
            return state.generation != generation
        }
        if cancelNow { task.cancel() }
    }

    private var resetGeneration: Int {
        admission.withLockedValue { $0.generation }
    }

    func releaseQuery(_ ticket: QueryTicket) {
        admission.withLockedValue { _ = $0.inFlight.removeValue(forKey: ticket.id) }
    }

    /// Admitted resolutions that have not yet released their slot.
    var inFlightQueryCount: Int {
        admission.withLockedValue { $0.inFlight.count }
    }

    /// Admission decisions taken since this core was built — see
    /// `AdmissionState.decisions`.
    var admissionDecisionCount: Int {
        admission.withLockedValue { $0.decisions }
    }

    /// The answer for a query turned away by `admitQuery()`. Logs once and
    /// hands back SERVFAIL so an overloaded forwarder still answers rather
    /// than going silent — the failure mode this PR exists to remove.
    func overLimitResponse(for query: [UInt8]) -> [UInt8]? {
        let domain = DNSWireFormat.extractDomainName(from: query)
        logger.log(.warning, "DNS: query limit reached, replying SERVFAIL for \(domain).", category: .network)
        recordQuery(doh: false, cacheHit: false)
        return DNSWireFormat.emptyServerFailureResponse(originalQuery: query)
    }

    /// Total-DoH-failure count since the last report (including this one), or
    /// nil while the warning is still throttled.
    ///
    /// The observed-status set is part of the throttle key, not just the
    /// message: "nothing was reachable" and "everything answered HTTP 403" are
    /// different diagnoses, and a transition between them is exactly the moment
    /// the log has to speak. A changed signature reports immediately; an
    /// unchanged one waits out the interval.
    private func doHFailureCountToReport(signature: DoHFailureSignature) -> Int? {
        dohFailureLock.withLock {
            dohFailuresSinceLastReport += 1
            let now = Date.now
            if signature == lastDoHFailureSignature,
               let lastDoHFailureReport,
               now.timeIntervalSince(lastDoHFailureReport) < Self.dohFailureReportInterval {
                return nil
            }
            lastDoHFailureReport = now
            lastDoHFailureSignature = signature
            let failures = dohFailuresSinceLastReport
            dohFailuresSinceLastReport = 0
            return failures
        }
    }

    /// This core's counters, read together under their lock.
    var metricCounts: DNSMetricCounts {
        lock.withLock {
            DNSMetricCounts(
                queries: queryCount, dohFallbacks: dohCount, cacheHits: cacheHitCount,
                networkResolverFallbacks: networkFallbackCount
            )
        }
    }

    /// Counts the query, then signals that the counters moved. The signal carries no values: its reader takes the current counters
    /// when it runs, so a late signal cannot publish an older count.
    private func recordQuery(doh: Bool, cacheHit: Bool) {
        lock.withLock {
            queryCount += 1
            if doh { dohCount += 1 }
            if cacheHit { cacheHitCount += 1 }
        }
        onMetrics?()
    }

    /// Asked on the event loop once admitted, so a forwarder whose slots are all taken answers the probe as it answers
    /// every lookup, SERVFAIL, and the helper's relay sees the saturation. The probe never waits on the cache or DoH,
    /// holds its slot only while it is answered, and is not counted.
    func forwarderProbeResponse(for query: [UInt8]) -> [UInt8]? {
        guard DNSWireFormat.isForwarderProbe(query) else { return nil }
        return DNSWireFormat.emptyDNSResponse(originalQuery: query, rcode: 3)
    }

    /// Resolves one query. Never throws, and answers whenever a well-formed
    /// answer is possible — see the type doc for when it returns nil.
    ///
    /// A lookup cancelled by `resetUpstreamTransports` is re-run once on the
    /// fresh transports, within what is left of `tuning.lookupWindow` since
    /// it began. With nothing left, or when the re-run is cancelled too (a
    /// second reset, or the window runs out), the lookup gets no reply: the
    /// stub asks again, where SERVFAIL would be cached as a failure of the
    /// name. Each decision emits `dns.reset_lookup_rerun`.
    ///
    /// - Precondition: the caller holds `ticket` from `admitQuery()` and
    ///   releases it with `releaseQuery(_:)` once this returns.
    func resolve(query queryBytes: [UInt8], ticket: QueryTicket, purpose: Purpose = .client) async -> [UInt8]? {
        guard queryBytes.count >= 12 else { return nil }
        let began = NIODeadline.now()
        let first = await outcome(of: startAttempt(query: queryBytes, began: began, purpose: purpose, ticket: ticket, generation: ticket.generation))
        guard case .cancelled = first else {
            if case .finished(let reply) = first { return reply }
            return nil
        }

        guard !Task.isCancelled else { // The caller gave up, so there is nobody to ask again for.
            recordQuery(doh: false, cacheHit: false)
            return nil
        }

        let domain = DNSWireFormat.extractDomainName(from: queryBytes)
        let generation = resetGeneration
        let remaining = tuning.lookupWindow - (NIODeadline.now() - began)
        guard remaining > .zero else {
            recordQuery(doh: false, cacheHit: false)
            reportResetLookup(name: domain, outcome: "dropped", cause: "no_time_left", remaining: .zero)
            return nil
        }
        reportResetLookup(name: domain, outcome: "rerun", cause: nil, remaining: remaining)
        let rerun = startAttempt(query: queryBytes, began: began, purpose: purpose, ticket: ticket, generation: generation)
        let windowElapsed = NIOLockedValueBox(false)
        let deadline = Task { [sleep = tuning.sleep] in
            // Throws only when cancelled, which means the re-run ended first.
            do { try await sleep(remaining) } catch { return }
            windowElapsed.withLockedValue { $0 = true }
            rerun.cancel()
        }
        let outcome = await outcome(of: rerun)
        deadline.cancel()
        switch outcome {
        case .finished(let reply):
            if reply != nil { reportResetLookup(name: domain, outcome: "answered", cause: nil, remaining: nil) }
            return reply
        case .cancelled:
            recordQuery(doh: false, cacheHit: false)
            let cause = windowElapsed.withLockedValue { $0 } ? "window_elapsed" : "reset_again"
            reportResetLookup(name: domain, outcome: "dropped", cause: cause, remaining: nil)
            return nil
        }
    }

    /// Waits for an attempt, and ends it when the caller is cancelled.
    private func outcome(of attempt: Task<AttemptOutcome, Never>) async -> AttemptOutcome {
        await withTaskCancellationHandler { await attempt.value } onCancel: { attempt.cancel() }
    }

    /// Runs one attempt in its own task, so a reset cancels the attempt and not the lookup that may re-run it.
    private func startAttempt(
        query: [UInt8], began: NIODeadline, purpose: Purpose, ticket: QueryTicket, generation: Int
    ) -> Task<AttemptOutcome, Never> {
        let task = Task { [self] in await attempt(query: query, began: began, purpose: purpose) }
        track(task, for: ticket, startedIn: generation)
        return task
    }

    /// One pass down the ladder. After an intercept rule and the cache: an
    /// unsatisfied network path drops the lookup at once (#292); a split-DNS name asks its
    /// entry's servers in order, skipping open circuits and stopping when
    /// the next attempt would not fit `tuning.internalStageBudget`, and
    /// falls back to DoH on silence (decision 0043); any other name asks the
    /// first internal server whose circuit is closed, if there is one
    /// (#296), then DoH, except an upstream proxy's own name while pushed servers are in use, which asks every pushed
    /// server as an internal name does and never DoH (decision 0051), and an upstream proxy's or the PAC file's name on a
    /// trusted network with no pushed servers in use, which asks every server of that network first and never DoH
    /// (decision 0058); a name the table has no server for then gets one network-server attempt unless pushed servers are in use (decision 0050),
    /// or, with decision 0058 item 12's option and within its recovery window on a trusted network, that attempt first and DoH only on its silence. A
    /// cancelled attempt ends as soon as its current step returns, starts no
    /// further one and counts nothing.
    private func attempt(query queryBytes: [UInt8], began: NIODeadline, purpose: Purpose) async -> AttemptOutcome {
        let cacheGeneration = responseCache.generation
        let domain = DNSWireFormat.extractDomainName(from: queryBytes)
        let config = configProvider()
        var table = splitDNSProvider?() ?? SplitDNSTable(manual: config.dnsEntries, detected: [])
        // The reading that ends a hold can also bring pushed rules, so the lookup routes on the table read after it.
        let mayUseTrust = table.rule(matching: domain) == nil
            && (trustedNetworkRoute(for: domain, table: table, config: config, purpose: purpose) != nil
                || networkFirstAfterWake(for: domain, table: table, config: config, purpose: purpose) != nil)
        let trusted = mayUseTrust ? await trustInEffect() : false
        if mayUseTrust {
            table = splitDNSProvider?() ?? SplitDNSTable(manual: config.dnsEntries, detected: [])
        }
        let rule = table.rule(matching: domain)
        let isMulticast = DNSWireFormat.isMulticastDNSName(domain)
        let isProxyHostViaTunnel = rule == nil && table.usesPushedServers && asksOnlyTheTunnel(domain, config: config)
        let trustedNetwork = rule == nil && trusted
            ? trustedNetworkRoute(for: domain, table: table, config: config, purpose: purpose) : nil
        let isInternal = rule != nil || isMulticast || isProxyHostViaTunnel || trustedNetwork != nil
        let queryType = DNSWireFormat.extractQueryType(from: queryBytes)
        let cacheKey = DNSCacheKey(domain: domain.lowercased(), queryType: queryType)

        if let interceptIP = matchingInterceptIP(for: domain, config: config) {
            recordQuery(doh: false, cacheHit: false)
            if let synth = DNSWireFormat.synthesizeDirectResponse(originalQuery: queryBytes, ip: interceptIP) {
                logger.log(.debug, "DNS intercept: \(domain) → \(interceptIP)", category: .network)
                return .finished(synth)
            }
            // Synthesis rejects queries it cannot echo faithfully (multi-question
            // packets, malformed questions). Answering SERVFAIL beats the silent
            // drop this used to be: the client learns immediately instead of
            // waiting out its resolver timeout on a domain we deliberately own.
            logger.log(
                .warning,
                "DNS: could not synthesize an intercept answer for \(domain); replying SERVFAIL.",
                category: .network
            )
            return .finished(DNSWireFormat.emptyServerFailureResponse(originalQuery: queryBytes))
        }

        if !isInternal, purpose == .client, let cached = responseCache.lookup(for: cacheKey, query: queryBytes) {
            // A network-server answer cached before the name became a proxy host is not reused for it.
            if !cached.viaNetworkResolver || !isProtectedHost(domain, config: config) {
                recordQuery(doh: false, cacheHit: true)
                return .finished(cached.response)
            }
            logger.log(.debug, "DNS: cached network-server answer for \(domain) not reused; it is now a proxy host.", category: .network)
        }

        guard pathSatisfied() else {
            reportUnsatisfiedPath(name: domain)
            recordQuery(doh: false, cacheHit: false)
            return .finished(nil)
        }

        var response: [UInt8]?
        var usedDoH = false
        var cacheable = !isInternal && purpose == .client
        var answered = false
        var viaNetworkResolver = false

        if isInternal {
            // A `.local` name under no entry is asked of the first servers,
            // as it always was; it never falls back.
            let servers = trustedNetwork?.servers
                ?? (isProxyHostViaTunnel ? table.pushedServers : rule?.servers ?? table.firstServers)
            let attempt = await askInternalServers(
                servers, query: queryBytes, timeout: tuning.internalDomainTimeout,
                label: trustedNetwork == nil ? nil : Self.networkResolverLabel
            )
            response = attempt.response
            answered = response != nil
            if isProxyHostViaTunnel, !Task.isCancelled {
                reportProxyHostViaTunnel(name: domain, servers: servers.count, asked: attempt.asked.count, answered: answered)
            }
            if let trustedNetwork, !Task.isCancelled {
                reportProxyHostViaTrustedNetwork(
                    name: domain, network: trustedNetwork.name, servers: servers.count,
                    asked: attempt.asked.count, answered: answered
                )
            }
            // Off the VPN the internal server cannot be reached, and the VPN
            // gateway's own hostname is often under a split-DNS domain: asking
            // only that server would keep the VPN from ever coming up. So
            // silence, and only silence, falls through to public DNS. Any reply
            // from the internal server, NXDOMAIN included, stays its verdict.
            // The answer is not cached (internal names never are) and its TTL
            // is clamped, so the internal server's answer wins again soon
            // after it is reachable.
            if response == nil, !Task.isCancelled,
               let rule,
               !DNSWireFormat.isMulticastDNSName(domain) {
                let doh = await resolveViaDoH(query: queryBytes, config: config, purpose: purpose)
                response = doh.response.map { DNSWireFormat.responseByClampingTTL($0, to: Self.splitDNSFallbackTTL) }
                usedDoH = doh.isProviderAnswer
                answered = doh.isProviderAnswer
                reportSplitDNSFallback(entryDomain: rule.domain, name: domain, servers: attempt.asked, outcome: doh)
                if case .unanswered = doh, rule.servers.isEmpty,
                   let network = await askNetworkResolver(
                       query: queryBytes, name: domain, table: table, config: config, began: began, purpose: purpose
                   ) {
                    response = network
                    answered = true
                    viaNetworkResolver = true
                }
            }
        } else if table.firstServers.isEmpty, trusted,
                  let first = await askNetworkFirstAfterWake(
                      query: queryBytes, name: domain, table: table, config: config, began: began, purpose: purpose
                  ) {
            // Decision 0058 item 12: right after a wake or a network change, the trusted network's reply, NXDOMAIN
            // included, is the answer, and is cached as the decision 0050 fallback's is.
            response = first
            answered = true
            viaNetworkResolver = true
        } else {
            // One internal attempt for a public name, on the first server
            // whose circuit is closed. With no enabled entry there is no
            // server, and nothing to wait on (#296).
            let internalResponse = await askInternalServers(
                table.firstServers, query: queryBytes, timeout: tuning.internalAttemptTimeout, askingAtMost: 1
            ).response
            answered = internalResponse != nil
            if Task.isCancelled {
                response = nil
            } else if DNSWireFormat.shouldFallbackToPublicDoH(internalResponse: internalResponse) {
                logger.log(.debug, "DNS: \(domain) not resolved internally, trying DoH.", category: .network)
                switch await resolveViaDoH(query: queryBytes, config: config, purpose: purpose) {
                case .answered(let dohResponse):
                    // DoH found an answer. Prefer it: the corporate
                    // server's NXDOMAIN was just "I don't know about
                    // this name", not authoritative.
                    response = dohResponse
                    usedDoH = true
                    answered = true
                case .notAsked(let refusal):
                    response = refusal ?? internalResponse
                case .cancelled:
                    response = nil
                case .unanswered:
                    // DoH failed (no providers reachable, all timed
                    // out, blocked by a filtering proxy, or the upstream
                    // proxy is down). Fall back to whatever the corporate
                    // DNS gave us — even an NXDOMAIN is a definitive
                    // answer the client can act on. Without this, the
                    // client gets no reply at all and the browser
                    // surfaces a misleading ERR_NAME_NOT_RESOLVED /
                    // DNS-timeout. The wake/VPN-recovery
                    // `resetUpstreamTransports` path exists precisely so
                    // the *next* DoH lookup succeeds; this fallback keeps
                    // the current one useful in the meantime. It is not
                    // cached: a wider DoH route may answer the next lookup.
                    response = internalResponse
                    cacheable = false
                    if table.firstServers.isEmpty,
                       let network = await askNetworkResolver(
                       query: queryBytes, name: domain, table: table, config: config, began: began, purpose: purpose
                   ) {
                        response = network
                        answered = true
                        viaNetworkResolver = true
                        cacheable = purpose == .client
                    }
                }
            } else {
                response = internalResponse
            }
        }

        if !isInternal, let reply = response, DNSWireFormat.isNXDOMAIN(reply) {
            response = DNSWireFormat.responseByClampingTTL(reply, to: Self.publicNXDOMAINTTL)
        }

        if Task.isCancelled {
            logger.log(.debug, "DNS: lookup for \(domain) cancelled; no reply from this attempt.", category: .network)
            return .cancelled
        }

        recordQuery(doh: usedDoH, cacheHit: false)

        // A `.local` name under no entry says nothing about the path: it never leaves for public DNS.
        if rule != nil || !isMulticast {
            if answered {
                noteAnswered(viaNetworkResolver: viaNetworkResolver)
            } else if response?.isEmpty ?? true {
                resolutionWatch.withLockedValue { if $0.armed { $0.unanswered += 1 } }
            }
        }

        guard let responseBytes = response, !responseBytes.isEmpty else {
            logger.log(.warning, "DNS: failed to resolve \(domain); replying SERVFAIL.", category: .network)
            return .finished(DNSWireFormat.emptyServerFailureResponse(originalQuery: queryBytes))
        }

        guard DNSWireFormat.responseQuestionMatches(query: queryBytes, response: responseBytes) else {
            // Keep this visible: a response whose question does not match the
            // query is a possible spoof, not just a failure.
            logger.log(
                .warning,
                "DNS: discarded mismatched response for \(domain); replying SERVFAIL.",
                category: .network
            )
            return .finished(DNSWireFormat.emptyServerFailureResponse(originalQuery: queryBytes))
        }

        if cacheable {
            cacheResponse(responseBytes, for: cacheKey, generation: cacheGeneration, viaNetworkResolver: viaNetworkResolver)
        }

        return .finished(responseBytes)
    }

    /// What asking the internal servers produced: the first reply, and the
    /// servers actually asked (an open circuit is skipped, not asked).
    private struct InternalAttempt {
        var response: [UInt8]?
        var asked: [String] = []
    }

    /// Asks `servers` in order until one replies, or `askingAtMost` have
    /// been asked, or the next attempt would not fit what is left of
    /// `tuning.internalStageBudget`. A server whose circuit is open is
    /// skipped, and the first lookup to skip it sends the query as a
    /// detached probe; its reply closes the circuit. Each silence counts
    /// towards the server's circuit, each reply resets it; a server the
    /// budget left unasked records nothing. Stops at a cancellation.
    ///
    /// `label`, when given, stands in for every server's address in events and logs.
    private func askInternalServers(
        _ servers: [String], query: [UInt8], timeout: TimeAmount, askingAtMost: Int = .max,
        budget: TimeAmount? = nil, label: String? = nil
    ) async -> InternalAttempt {
        var attempt = InternalAttempt()
        var remaining = budget ?? tuning.internalStageBudget
        var unasked: [String] = []
        for server in servers where !Task.isCancelled && attempt.asked.count < askingAtMost {
            if serverHealth.isOpen(server) {
                if let generation = serverHealth.beginProbe(server) {
                    probe(server: server, query: query, timeout: timeout, startedIn: generation, label: label)
                }
                continue
            }
            guard timeout <= remaining else {
                unasked.append(label ?? server)
                continue
            }
            attempt.asked.append(server)
            let began = NIODeadline.now()
            let response = await forwardUDP(query: query, server: server, timeout: timeout)
            remaining = remaining - (NIODeadline.now() - began)
            guard !Task.isCancelled else { return attempt }
            report(serverHealth.record(replied: response != nil, from: server), server: label ?? server)
            if let response {
                attempt.response = response
                return attempt
            }
        }
        if !unasked.isEmpty {
            logger.log(
                .debug,
                "DNS: the \((budget ?? tuning.internalStageBudget).nanoseconds / 1_000_000) ms budget for " +
                    "\(DNSWireFormat.extractDomainName(from: query)) left no room for \(unasked.joined(separator: ",")); " +
                    "not asked, no silence counted.",
                category: .network
            )
        }
        return attempt
    }

    /// Sends `query` to a server whose circuit is open, outside the lookup
    /// that skipped it, so the lookup does not wait on it. At most one probe
    /// per server is in flight; the UDP timeout bounds it.
    private func probe(server: String, query: [UInt8], timeout: TimeAmount, startedIn generation: Int, label: String?) {
        Task.detached { [self] in
            let response = await forwardUDP(query: query, server: server, timeout: timeout)
            report(serverHealth.endProbe(server, startedIn: generation, replied: response != nil), server: label ?? server)
        }
    }

    /// Events carry how many servers the network names, never which.
    /// A configured upstream or a PAC-learned proxy host: the network server's
    /// answer is unauthenticated, and Conduit sends credentials to its
    /// upstreams and takes them from the PAC. A search-expanded form of one is
    /// what the system resolver asks for a relative upstream name.
    private func isProtectedHost(_ name: String, config: ProxyConfig) -> Bool {
        Self.credentialHosts(config).containsOrSearchExpands(name)
            || proxyHostsProvider?().containsOrSearchExpands(name) == true
    }

    private func askNetworkResolver(
        query: [UInt8], name: String, table: SplitDNSTable, config: ProxyConfig, began: NIODeadline, purpose: Purpose
    ) async -> [UInt8]? {
        guard !Task.isCancelled, !table.usesPushedServers, splitDNSProvider?().usesPushedServers != true,
              let servers = networkResolverProvider?().network.servers, !servers.isEmpty else { return nil }
        if purpose == .proxyAddress || isProtectedHost(name, config: config) {
            reportNetworkResolverFallback(name: name, servers: servers.count, outcome: "proxy_host")
            testWhetherTheNetworkKnows(name)
            return nil
        }
        let remaining = tuning.lookupWindow - (NIODeadline.now() - began)
        let attempt = await askInternalServers(
            servers, query: query, timeout: tuning.networkResolverTimeout, askingAtMost: 1,
            budget: remaining, label: Self.networkResolverLabel
        )
        guard !Task.isCancelled else { return nil }
        if !attempt.asked.isEmpty {
            lock.withLock { networkFallbackCount += 1 }
        }
        let outcome = attempt.response != nil ? "answered" : attempt.asked.isEmpty ? "not_asked" : "silent"
        reportNetworkResolverFallback(name: name, servers: servers.count, outcome: outcome)
        return attempt.response
    }

    /// Decision 0058 item 12: a public name asked within `tuning.recoveryWindow` of a wake or a network change, with the
    /// option on (the profile's word, else the setting), goes to the matched trusted network's DNS before DoH, while
    /// no pushed servers are in use. One attempt, under the network resolver's label and circuit, within what is left
    /// of the lookup window. Nil when the option does not apply or the network stayed silent: the lookup then goes
    /// down its usual path. A credential host never comes here; it takes `trustedNetworkRoute`. The caller asks only
    /// once `trustInEffect` allows the match.
    private func askNetworkFirstAfterWake(
        query: [UInt8], name: String, table: SplitDNSTable, config: ProxyConfig, began: NIODeadline, purpose: Purpose
    ) async -> [UInt8]? {
        guard let (match, servers) = networkFirstAfterWake(for: name, table: table, config: config, purpose: purpose) else { return nil }
        let remaining = tuning.lookupWindow - (NIODeadline.now() - began)
        let attempt = await askInternalServers(
            servers, query: query, timeout: tuning.networkResolverTimeout, askingAtMost: 1,
            budget: remaining, label: Self.networkResolverLabel
        )
        guard !Task.isCancelled else { return nil }
        let outcome = attempt.response != nil ? "answered" : attempt.asked.isEmpty ? "not_asked" : "silent"
        reportNetworkFirstAfterWake(name: name, network: match.network.eventName, servers: servers.count, outcome: outcome)
        return attempt.response
    }

    private func networkFirstAfterWake(
        for name: String, table: SplitDNSTable, config: ProxyConfig, purpose: Purpose
    ) -> (match: SourcedTrustedNetwork, servers: [String])? {
        guard purpose == .client, !Task.isCancelled, isInRecoveryWindow, !table.usesPushedServers,
              splitDNSProvider?().usesPushedServers != true,
              let state = networkResolverProvider?(), let match = state.match,
              state.asksNetworkFirstAfterWake(setting: config.dns.trustedNetworkDNSFirstAfterWake),
              !state.network.servers.isEmpty, !DNSWireFormat.isMulticastDNSName(name),
              !isProtectedHost(name, config: config) else { return nil }
        return (match, state.network.servers)
    }

    private var isInRecoveryWindow: Bool {
        guard let end = recoveryWindowEnd.withLockedValue({ $0 }) else { return false }
        return tuning.now() < end
    }

    /// The trust prompt's test query (decision 0058 item 11): when this network change's one claim is free and one of
    /// the network's DNS domains is in `name`'s organization, asks the network's first server once whether it knows `name`, off the refused lookup, and reports only whether the answer
    /// was NOERROR with an address. The answer is discarded: it is never cached and never reaches a client, which has
    /// already been refused.
    private func testWhetherTheNetworkKnows(_ name: String) {
        guard let hooks = trustSuggestion else { return }
        switch hooks.claim(name) {
        case .none:
            return
        case .suppressed(let generation):
            hooks.report(generation, .suppressed)
        case .unrelated(let generation):
            hooks.report(generation, .unrelated)
        case .test(let generation, let servers):
            let query = DNSWireFormat.buildQuery(domain: name, txID: UInt16.random(in: 1 ... .max))
            Task.detached { [self] in
                let attempt = await askInternalServers(
                    servers, query: query, timeout: tuning.networkResolverTimeout, askingAtMost: 1,
                    label: Self.networkResolverLabel
                )
                let knows = attempt.response.map {
                    DNSWireFormat.extractRCode(from: $0) == 0 && DNSWireFormat.firstIPv4Answer(in: $0) != nil
                } ?? false
                hooks.report(generation, knows ? .knows : .noAnswer)
            }
        }
    }

    /// The matched trusted network's name and servers, when `name` is a credential host to ask them for (decision 0058):
    /// a trusted network matches, no pushed servers are in use, and the name is one `isProtectedHost` keeps from an
    /// untrusted network's server. The caller asks only for a name under no split-DNS rule, and only once
    /// `trustInEffect` allows the match.
    private func trustedNetworkRoute(
        for name: String, table: SplitDNSTable, config: ProxyConfig, purpose: Purpose
    ) -> (name: String, servers: [String])? {
        guard !table.usesPushedServers, let state = networkResolverProvider?(), let match = state.match,
              !state.network.servers.isEmpty,
              purpose == .proxyAddress || isProtectedHost(name, config: config) else { return nil }
        return (match.network.eventName, state.network.servers)
    }

    /// Whether a trusted match may be used, after waiting out a hold (decision 0061). The match is read again after it.
    private func trustInEffect() async -> Bool {
        guard let networkTrustHold else { return true }
        return await networkTrustHold.trustInEffect()
    }

    /// A proxy host, or a search-expanded form of a proxy, PAC or upstream host. A name configured exactly keeps its
    /// own path, as an expansion of a shorter configured name can be that same name.
    private func asksOnlyTheTunnel(_ name: String, config: ProxyConfig) -> Bool {
        let proxyHosts = proxyHostsProvider?() ?? .empty
        if proxyHosts.contains(name) { return true }
        let credentialHosts = Self.credentialHosts(config)
        return !credentialHosts.contains(name) && (proxyHosts.searchExpands(name) || credentialHosts.searchExpands(name))
    }

    /// The upstream proxies' hosts and the PAC file's host, whichever are configured.
    static func credentialHosts(_ config: ProxyConfig) -> ProxyHostNames {
        ProxyHostNames(names: config.upstreams.map(\.host) + [URL(string: config.routing.pacURL)?.host].compactMap { $0 })
    }

    private func reportNetworkResolverFallback(name: String, servers: Int, outcome: String) {
        let what = switch outcome {
        case "answered": "the network's DNS server answered"
        case "silent": "the network's DNS server did not answer either"
        case "proxy_host": "the network's DNS server was not asked: the name is an upstream proxy's or the PAC file's host. "
            + "If this is your organization's own network, trust it under Settings > DNS > Trusted networks (Trust current network)"
        default: "the network's DNS server was not asked (its circuit is open, or no attempt fits the relay window)"
        }
        guard let suppressed = networkFallbackGate.admit(host: Self.networkResolverLabel, reason: outcome) else {
            logger.log(.debug, "DNS: DoH gave no answer for \(name); \(what).", category: .network)
            return
        }
        eventSink?(RuntimeEvent(
            kind: .routing,
            event: "dns.network_resolver_fallback",
            detail: "name=\(name) servers=\(servers) outcome=\(outcome) suppressed=\(suppressed)"
        ))
        let held = suppressed > 0 ? " \(suppressed) more with this outcome were not logged since the last line." : ""
        logger.log(
            outcome == "answered" ? .info : .warning,
            "DNS: DoH gave no answer for \(name) and no split-DNS server could be asked; \(what).\(held)",
            category: .network
        )
    }

    private func reportNetworkFirstAfterWake(name: String, network: String, servers: Int, outcome: String) {
        guard let suppressed = networkFirstGate.admit(host: Self.networkResolverLabel, reason: outcome) else {
            logger.log(.debug, "DNS: \(name) asked of trusted network '\(network)' first after a wake or network change; \(outcome).", category: .network)
            return
        }
        eventSink?(RuntimeEvent(
            kind: .routing,
            event: "dns.network_first_after_wake",
            detail: "name=\(name) network=\(network) servers=\(servers) outcome=\(outcome) suppressed=\(suppressed)"
        ))
        let what = switch outcome {
        case "answered": "its DNS server answered"
        case "silent": "its DNS server did not answer, so the lookup goes on to DoH"
        default: "its DNS server was not asked (its circuit is open, or no attempt fits the relay window), so the lookup goes on to DoH"
        }
        let held = suppressed > 0 ? " \(suppressed) more with this outcome were not logged since the last line." : ""
        logger.log(
            outcome == "answered" ? .info : .warning,
            "DNS: \(name) asked of trusted network '\(network)' first, unencrypted, after a wake or network change; \(what).\(held)",
            category: .network
        )
    }

    private func reportProxyHostViaTunnel(name: String, servers: Int, asked: Int, answered: Bool) {
        let outcome = answered ? "answered" : asked == 0 ? "not_asked" : "silent"
        guard let suppressed = proxyHostViaTunnelGate.admit(host: "proxy-host", reason: outcome) else {
            logger.log(.debug, "DNS: proxy host \(name) asked of the tunnel's servers only; \(outcome).", category: .network)
            return
        }
        eventSink?(RuntimeEvent(
            kind: .routing,
            event: "dns.proxy_host_via_tunnel",
            detail: "name=\(name) servers=\(servers) outcome=\(outcome) suppressed=\(suppressed)"
        ))
        let what = switch outcome {
        case "answered": "a tunnel server answered"
        case "silent": "no tunnel server answered, and DoH is not asked for a proxy's own name"
        default: "no tunnel server could be asked (every circuit is open or the budget is spent)"
        }
        let held = suppressed > 0 ? " \(suppressed) more with this outcome were not logged since the last line." : ""
        logger.log(
            answered ? .info : .warning,
            "DNS: upstream proxy host \(name) resolved through the tunnel's servers only; \(what).\(held)",
            category: .network
        )
    }

    private func reportProxyHostViaTrustedNetwork(name: String, network: String, servers: Int, asked: Int, answered: Bool) {
        let outcome = answered ? "answered" : asked == 0 ? "not_asked" : "silent"
        guard let suppressed = proxyHostViaTrustedNetworkGate.admit(host: "trusted-network", reason: outcome) else {
            logger.log(.debug, "DNS: proxy host \(name) asked of trusted network '\(network)' only; \(outcome).", category: .network)
            return
        }
        eventSink?(RuntimeEvent(
            kind: .routing,
            event: "dns.proxy_host_via_trusted_network",
            detail: "name=\(name) network=\(network) servers=\(servers) outcome=\(outcome) suppressed=\(suppressed)"
        ))
        let what = switch outcome {
        case "answered": "its DNS server answered"
        case "silent": "none of its DNS servers answered, and DoH is not asked for a proxy's own name here"
        default: "none of its DNS servers could be asked (every circuit is open or the budget is spent)"
        }
        let held = suppressed > 0 ? " \(suppressed) more with this outcome were not logged since the last line." : ""
        logger.log(
            answered ? .info : .warning,
            "DNS: upstream proxy or PAC host \(name) resolved through trusted network '\(network)' only; \(what).\(held)",
            category: .network
        )
    }

    private func noteAnswered(viaNetworkResolver: Bool) {
        let recovery = resolutionWatch.withLockedValue { watch -> DNSResolutionRecovery? in
            guard watch.armed, watch.unanswered > 0 || viaNetworkResolver else { return nil }
            watch.armed = false
            return DNSResolutionRecovery(unansweredBefore: watch.unanswered, viaNetworkResolver: viaNetworkResolver)
        }
        if let recovery { onResolutionRecovered?(recovery) }
    }

    private func report(_ transition: InternalServerHealth.Transition?, server: String) {
        switch transition {
        case .opened(let silences):
            reportCircuit(server: server, event: "dns.internal_server_circuit_opened", extra: " silences=\(silences)")
        case .closed:
            reportCircuit(server: server, event: "dns.internal_server_circuit_closed", extra: "")
        case nil:
            break
        }
    }

    private func reportCircuit(server: String, event: String, extra: String) {
        let opened = event.hasSuffix("opened")
        let what = opened
            ? "DNS: internal server \(server) gave no reply \(InternalServerHealth.openAfterConsecutiveSilences) times in a row; lookups skip it until a probe is answered."
            : "DNS: internal server \(server) answered a probe; lookups ask it again."
        guard let suppressed = circuitEventGate.admit(host: server, reason: opened ? "opened" : "closed") else {
            logger.log(.debug, what, category: .network)
            return
        }
        eventSink?(RuntimeEvent(kind: .health, event: event, detail: "server=\(server)\(extra) suppressed=\(suppressed)"))
        logger.log(opened ? .warning : .notice, what, category: .network)
    }

    /// Emits `dns.unsatisfied_path_dropped` unless `unsatisfiedPathGate`
    /// holds it back, then logs the line derived from it.
    private func reportUnsatisfiedPath(name: String) {
        guard let suppressed = unsatisfiedPathGate.admit(host: "path", reason: "unsatisfied") else {
            logger.log(.debug, "DNS: no network path; dropped \(name) without an attempt or a reply.", category: .network)
            return
        }
        eventSink?(RuntimeEvent(kind: .routing, event: "dns.unsatisfied_path_dropped", detail: "name=\(name) suppressed=\(suppressed)"))
        let held = suppressed > 0 ? " \(suppressed) more were dropped since the last line." : ""
        logger.log(
            .info,
            "DNS: no network path; dropped \(name) without an internal or DoH attempt or a reply.\(held)",
            category: .network
        )
    }

    /// Emits `dns.reset_lookup_rerun` unless `resetLookupGate` holds it back, then logs the line derived from it.
    private func reportResetLookup(name: String, outcome: String, cause: String?, remaining: TimeAmount?) {
        let what = switch cause {
        case "no_time_left": "nothing was left of its lookup window, so it gets no reply"
        case "reset_again": "its re-run was cancelled by another transports reset, so it gets no reply"
        case "window_elapsed": "its re-run did not finish inside its lookup window, so it gets no reply"
        default: outcome == "rerun" ? "re-running it once on the fresh transports" : "its re-run on the fresh transports answered"
        }
        guard let suppressed = resetLookupGate.admit(host: "reset", reason: "\(outcome)/\(cause ?? "")") else {
            logger.log(.debug, "DNS: a transports reset cancelled the lookup for \(name); \(what).", category: .network)
            return
        }
        var detail = "name=\(name) outcome=\(outcome)"
        if let cause { detail += " cause=\(cause)" }
        if let remaining { detail += " remaining_ms=\(remaining.nanoseconds / 1_000_000)" }
        eventSink?(RuntimeEvent(kind: .routing, event: "dns.reset_lookup_rerun", detail: detail + " suppressed=\(suppressed)"))
        let held = suppressed > 0 ? " \(suppressed) more with this outcome were not logged since the last line." : ""
        logger.log(
            outcome == "dropped" ? .notice : .info,
            "DNS: a transports reset cancelled the lookup for \(name); \(what).\(held)",
            category: .network
        )
    }

    /// Sends `query` under a fresh random transaction ID and accepts only a
    /// datagram that answers it (`DNSWireFormat.isResponse`); the reply goes
    /// back under the client's own ID. The client's ID is not ours to rely
    /// on: a predictable one would shrink what a spoofer has to guess to the
    /// ephemeral port. Datagrams that do not answer are dropped and the wait
    /// goes on, so a forgery arriving first cannot crowd out the real reply.
    ///
    /// A cancelled task gets nil at once: the socket is closed and the wait
    /// ends, so a lookup cancelled by a transports reset frees its slot
    /// without waiting out `timeout`.
    ///
    /// `rule` is for a server of another tool's rule: the port it names, and the interface the query must leave through.
    fileprivate func forwardUDP(
        query clientQuery: [UInt8], server: String, timeout: TimeAmount, rule: (port: Int, interface: String?)? = nil
    ) async -> [UInt8]? {
        guard clientQuery.count >= 12, !Task.isCancelled else { return nil }
        let bound = rule?.interface
        let interfaceIndex = bound.map { CInt(if_nametoindex($0)) }
        if interfaceIndex == 0 { return nil } // The interface is gone, and the query must leave through no other.
        let (host, port) = rule.map { (server, $0.port) } ?? tuning.internalServerEndpoint?(server) ?? (server, tuning.internalServerPort)
        var query = clientQuery
        let wireID = UInt16.random(in: .min ... .max)
        query[0] = UInt8(wireID >> 8)
        query[1] = UInt8(wireID & 0xFF)
        let wireQuery = query
        let collector = NIOLockedValueBox<UDPResponseCollector?>(nil)
        defer {
            let discarded = collector.withLockedValue { $0?.discardedCount } ?? 0
            if discarded > 0 {
                logger.log(
                    .warning,
                    "DNS: discarded \(discarded) datagram(s) from \(server):\(port) that did not answer the query for " +
                        "\(DNSWireFormat.extractDomainName(from: clientQuery)) (possible spoof).",
                    category: .network
                )
            }
        }
        do {
            let response = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8], Error>) in
                    let handler = UDPResponseCollector(continuation: continuation) { DNSWireFormat.isResponse($0, to: wireQuery) }
                    collector.withLockedValue { $0 = handler }
                    // A cancellation that landed before the collector existed
                    // found nothing to cancel; it ends here instead.
                    if Task.isCancelled {
                        handler.cancel()
                        return
                    }
                    var bootstrap = DatagramBootstrap(group: group)
                    if let interfaceIndex {
                        bootstrap = bootstrap.channelOption(Self.boundInterface(for: server), value: interfaceIndex)
                    }
                    bootstrap
                        .channelInitializer { channel in
                            channel.pipeline.addHandler(handler)
                        }
                        .connect(host: host, port: port)
                        .whenComplete { result in
                            switch result {
                            case .success(let channel):
                                var buf = channel.allocator.buffer(capacity: wireQuery.count)
                                buf.writeBytes(wireQuery)
                                if let addr = try? SocketAddress(ipAddress: host, port: port) {
                                    let envelope = AddressedEnvelope(remoteAddress: addr, data: buf)
                                    channel.writeAndFlush(envelope, promise: nil)
                                }

                                channel.eventLoop.scheduleTask(in: timeout) {
                                    handler.timeout()
                                    channel.close(promise: nil)
                                }
                            case .failure(let error):
                                // Through the collector, never the continuation
                                // itself: a cancel that landed while the connect
                                // was pending has already resumed it.
                                handler.fail(with: error)
                            }
                        }
                }
            } onCancel: {
                collector.withLockedValue { $0 }?.cancel()
            }
            return DNSWireFormat.responseByUpdatingTransactionID(response, from: clientQuery)
        } catch {
            return nil
        }
    }

    private static func boundInterface(for server: String) -> ChannelOptions.Types.SocketOption {
        server.contains(":")
            ? ChannelOptions.Types.SocketOption(level: CInt(IPPROTO_IPV6), name: IPV6_BOUND_IF)
            : ChannelOptions.Types.SocketOption(level: CInt(IPPROTO_IP), name: IP_BOUND_IF)
    }

    /// What the DoH stage produced for one query.
    private enum DoHOutcome {
        /// A provider answered.
        case answered([UInt8])
        /// The query type has no DoH lookup here (only A and AAAA do), so no
        /// provider was asked; `refusal` is the REFUSED reply, nil when the
        /// query cannot be echoed.
        case notAsked(refusal: [UInt8]?)
        /// Providers were asked and none answered.
        case unanswered
        /// The lookup was cancelled (a transports reset) while the providers
        /// were being asked. Not a provider failure: nothing is reported.
        case cancelled

        var response: [UInt8]? {
            switch self {
            case .answered(let response): response
            case .notAsked(let refusal): refusal
            case .unanswered, .cancelled: nil
            }
        }

        var isProviderAnswer: Bool {
            if case .answered = self { return true }
            return false
        }

        /// The `outcome=` value of `dns.split_dns_doh_fallback`; nil for a
        /// cancelled lookup, which is no fallback outcome.
        var eventOutcome: String? {
            switch self {
            case .answered: "answered"
            case .notAsked: "refused_qtype"
            case .unanswered: "unanswered"
            case .cancelled: nil
            }
        }
    }

    /// Emits `dns.split_dns_doh_fallback` unless `splitDNSFallbackGate` holds
    /// it back, then logs the line derived from it. A held-back fallback logs
    /// at debug only.
    private func reportSplitDNSFallback(entryDomain: String, name: String, servers: [String], outcome: DoHOutcome) {
        guard let outcome = outcome.eventOutcome else { return }
        let server = servers.isEmpty ? "none" : servers.joined(separator: ",")
        let silence = servers.isEmpty
            ? "no internal server was asked (every circuit open, or the entry names none)"
            : "internal server \(server) did not answer"
        guard let suppressed = splitDNSFallbackGate.admit(host: entryDomain, reason: outcome) else {
            logger.log(
                .debug,
                "DNS: \(silence) for \(name); DoH fallback outcome=\(outcome).",
                category: .network
            )
            return
        }
        eventSink?(RuntimeEvent(
            kind: .routing,
            event: "dns.split_dns_doh_fallback",
            detail: "domain=\(entryDomain) name=\(name) server=\(server) outcome=\(outcome) suppressed=\(suppressed)"
        ))
        let held = suppressed > 0 ? " \(suppressed) more for this domain and outcome were not logged since the last line." : ""
        logger.log(
            .info,
            "DNS: \(silence) for \(name) (split-DNS domain \(entryDomain)); DoH fallback outcome=\(outcome).\(held)",
            category: .network
        )
    }

    private func resolveViaDoH(query: [UInt8], config: ProxyConfig, purpose: Purpose) async -> DoHOutcome {
        let qtype = DNSWireFormat.extractQueryType(from: query)
        let typeName: String
        switch qtype {
        case 1: typeName = "A"
        case 28: typeName = "AAAA"
        default:
            return .notAsked(refusal: DNSWireFormat.emptyRefusedResponse(originalQuery: query))
        }

        // The empty-list fallback must be the shipped default, not a literal:
        // a hardcoded hostname here is unreachable on exactly the networks
        // this fallback exists for. See `DNSSection.defaultDoHProviders`.
        let providers = config.dohProviders.isEmpty
            ? DNSSection.defaultDoHProviders
            : config.dohProviders

        let domain = DNSWireFormat.extractDomainName(from: query)
        let encodedDomain = domain.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? domain

        // Every DoH attempt that reaches a server records its HTTP status here.
        // When they all fail this is the only evidence of *why* — and the
        // distinction matters enormously: an empty set means nothing was
        // reachable, while a uniform 404/403/200-not-a-DNS-answer across every
        // provider means something answered on their behalf, i.e. a filtering
        // proxy is intercepting DoH. Without this the failure is 18 silent nils
        // and an NXDOMAIN the user cannot account for.
        let observed = NIOLockedValueBox(DoHFetchObservations())

        // Snapshot the current transport handle and hold a use window open for
        // the duration of this query. A concurrent `resetUpstreamTransports`/
        // `invalidateSessions` retires the handle but must not invalidate the
        // sessions while our fetches are in flight — `data(for:)` on an
        // invalidated session aborts the process (uncatchable CFNetwork
        // NSException). The use window guarantees invalidation is deferred
        // until the task group below has fully drained. If the handle was
        // retired before we could open the window, re-read once (a reset just
        // swapped in a fresh handle); if that one is retired too, the
        // forwarder is stopping — answer nil.
        var handle = currentHandle()
        if !handle.beginUse() {
            handle = currentHandle()
            guard handle.beginUse() else { return .unanswered }
        }
        defer { handle.endUse() }
        let sessions = handle.transports.sessions(for: purpose == .proxyAddress ? .directOnly : doHRoute())

        let refusalsBefore = proxyChallengeDelegate.refusalCount

        // The group joins even cancelled fetches before this lookup releases its sessions.
        let answer: [UInt8]? = await withTaskGroup(of: DoHFetch.self) { group -> [UInt8]? in
            for provider in providers {
                let dohURL = "\(provider)?name=\(encodedDomain)&type=\(typeName)"
                for (session, proxy) in sessions {
                    group.addTask {
                        .completed(await Self.tryDoHJSONFetch(
                            dohURL: dohURL, session: session, proxy: proxy, query: query,
                            queryType: qtype, observed: observed
                        ))
                    }
                    group.addTask {
                        .completed(await Self.tryDoHWireFetch(
                            provider: provider, session: session, proxy: proxy, query: query,
                            observed: observed
                        ))
                    }
                }
            }
            return await Self.firstAnswer(in: &group, attempts: providers.count * sessions.count * 2)
        }

        if let answer { return .answered(answer) }

        // A cancelled fetch throws too and answers nil: not a provider
        // failure, so neither the warning nor its counter.
        if Task.isCancelled {
            logger.log(.debug, "DNS: DoH lookup for \(domain) cancelled by a transports reset.", category: .network)
            return .cancelled
        }

        let seen = observed.withLockedValue { $0 }
        // Refusals are counted across lookups, so a concurrent lookup's
        // refusal can be named here too. The warning is shared between
        // lookups already, and its cause is the same proxy either way.
        let refused = proxyChallengeDelegate.refusalCount > refusalsBefore
        let signature = DoHFailureSignature(
            statuses: seen.statuses.sorted(), proxyChallengeRefused: refused, tunnelRefusedBy: seen.tunnelRefusedBy.sorted()
        )
        if let failures = doHFailureCountToReport(signature: signature) {
            let alsoFailed = failures > 1
                ? " (and \(failures - 1) other name(s) since the last such warning)"
                : ""
            logger.log(
                .warning,
                "DNS: all \(providers.count) DoH provider(s) failed for \(domain)\(alsoFailed) — \(signature.explanation)",
                category: .network
            )
        }

        return .unanswered
    }

    enum DoHFetch: Sendable {
        case completed([UInt8]?)
        case drainEnded
    }

    /// Keep the first answer. On macOS 27, cancelling peers as CFNetwork finishes them can leave tasks and their
    /// sessions alive (#543). Join peers that are finishing now. A stalled route gets at most one millisecond,
    /// shared by all peers, before cancellation. A reset still cancels the entire group at once.
    static func firstAnswer(in group: inout TaskGroup<DoHFetch>, attempts: Int) async -> [UInt8]? {
        var outstanding = attempts
        var first: [UInt8]?
        defer { group.cancelAll() }
        for await event in group {
            guard case .completed(let reply) = event else { break }
            outstanding -= 1
            if outstanding == 0 { return first ?? reply }
            guard first == nil, let reply else { continue }
            first = reply
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(1))
            group.addTask {
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { /* Cancellation also ends the drain. */ }
                return .drainEnded
            }
        }
        return first
    }

    /// One request. A thrown error is a route that did not answer, a cancelled fetch included; `observed` keeps what it says
    /// about the proxy on the route, and the status of any response.
    private static func fetch(
        _ request: URLRequest, session: URLSession, proxy: String?, observed: NIOLockedValueBox<DoHFetchObservations>
    ) async -> (Data, HTTPURLResponse)? {
        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { return nil }
            observed.withLockedValue { _ = $0.statuses.insert(httpResponse.statusCode) }
            return (data, httpResponse)
        } catch {
            observed.withLockedValue { $0.record(error, proxy: proxy) }
            return nil
        }
    }

    private static func tryDoHJSONFetch(
        dohURL: String,
        session: URLSession,
        proxy: String?,
        query: [UInt8],
        queryType: UInt16,
        observed: NIOLockedValueBox<DoHFetchObservations>
    ) async -> [UInt8]? {
        guard let url = URL(string: dohURL) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")

        guard let (data, httpResponse) = await fetch(request, session: session, proxy: proxy, observed: observed) else { return nil }

        guard httpResponse.statusCode == 200, !data.isEmpty else {
            return nil
        }

        let json = String(decoding: data, as: UTF8.self)
        return DNSWireFormat.synthesizeDNSResponse(originalQuery: query, jsonResponse: json, queryType: queryType)
    }

    /// RFC 8484 wire-format DoH (POST `application/dns-message`). Some VPN /
    /// proxy paths block dns-json GET but still tunnel binary DoH through the
    /// corporate HTTP proxy.
    private static func tryDoHWireFetch(
        provider: String,
        session: URLSession,
        proxy: String?,
        query: [UInt8],
        observed: NIOLockedValueBox<DoHFetchObservations>
    ) async -> [UInt8]? {
        guard let url = URL(string: provider) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        request.httpBody = Data(query)

        guard let (data, httpResponse) = await fetch(request, session: session, proxy: proxy, observed: observed) else { return nil }

        guard httpResponse.statusCode == 200, data.count >= 12 else {
            return nil
        }

        let bytes = [UInt8](data)
        guard DNSWireFormat.responseQuestionMatches(query: query, response: bytes) else {
            return nil
        }
        return bytes
    }

    private func matchingInterceptIP(for domain: String, config: ProxyConfig) -> String? {
        let rules = config.enabledInterceptRules
        guard !rules.isEmpty else { return nil }
        for rule in rules where rule.matches(domain) {
            return rule.interceptIP == withheldIntercept() ? nil : rule.interceptIP
        }
        return nil
    }

    private func cacheResponse(_ response: [UInt8], for key: DNSCacheKey, generation: UInt64, viaNetworkResolver: Bool) {
        let ttl: TimeInterval?
        if DNSWireFormat.isNXDOMAIN(response) {
            ttl = DNSResponseCache.negativeCacheTTL
        } else if let parsedTTL = DNSWireFormat.minimumTTL(in: response), parsedTTL > 0 {
            ttl = min(TimeInterval(parsedTTL), DNSResponseCache.maximumCacheTTL)
        } else {
            ttl = nil
        }

        guard let ttl else { return }
        if !responseCache.store(response, for: key, ttl: ttl, viaNetworkResolver: viaNetworkResolver, generation: generation),
           let suppressed = resetLookupGate.admit(host: "reset", reason: "stale_store") {
            eventSink?(RuntimeEvent(kind: .health, event: "dns.response_cache_stale", detail: "suppressed=\(suppressed)"))
            logger.log(.debug, "DNS: a reply arrived across a cache clear and was left uncached.", category: .network)
        }
    }
}

/// UDP framing: one datagram in, one datagram out.
private final class DNSUDPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let core: DNSResolutionCore

    init(core: DNSResolutionCore) {
        self.core = core
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let envelope = unwrapInboundIn(data)
        let clientAddress = envelope.remoteAddress
        var queryBuffer = envelope.data
        let queryBytes = queryBuffer.readBytes(length: queryBuffer.readableBytes) ?? []
        let eventLoop = context.eventLoop
        let channel = context.channel
        let core = self.core

        // Too short to carry a DNS header, so there is nothing to answer and no
        // ID to answer it with. Reject before admission, not inside `resolve`:
        // a garbage datagram must not cost an admission slot and a task spawn,
        // or a flood of them fills all 64 slots with no-op tasks and real
        // queries start getting SERVFAIL'd. TCP needs no equivalent — its
        // length-prefix framing rejects malformed input earlier still.
        guard queryBytes.count >= 12 else { return }

        // Admission first, on the event loop: a flood must be turned away
        // before it can allocate a task each. See `admitQuery()`.
        guard let ticket = core.admitQuery() else {
            if let servfail = core.overLimitResponse(for: queryBytes) {
                write(servfail, to: clientAddress, on: channel)
            }
            return
        }
        if let probeReply = core.forwarderProbeResponse(for: queryBytes) {
            core.releaseQuery(ticket)
            write(probeReply, to: clientAddress, on: channel)
            return
        }

        Task { @Sendable in
            let response = await core.resolve(query: queryBytes, ticket: ticket)
            core.releaseQuery(ticket)
            guard let response else { return }
            eventLoop.execute {
                Self.write(response, to: clientAddress, on: channel)
            }
        }
    }

    private func write(_ response: [UInt8], to address: SocketAddress, on channel: Channel) {
        Self.write(response, to: address, on: channel)
    }

    private static func write(_ response: [UInt8], to address: SocketAddress, on channel: Channel) {
        var buf = channel.allocator.buffer(capacity: response.count)
        buf.writeBytes(response)
        channel.writeAndFlush(AddressedEnvelope(remoteAddress: address, data: buf), promise: nil)
    }
}

/// The set of accepted DNS-over-TCP connections, bounded and closable.
///
/// It exists for two reasons a `ServerBootstrap` channel alone cannot cover:
///
/// - **A cap.** Every accepted connection costs an accumulation buffer (up to
///   `DNSTCPHandler.maximumMessageBytes`), a scheduled timer and a descriptor,
///   held for the whole idle window even if the client never sends a byte. UDP
///   has no equivalent exposure because a datagram leaves no per-peer state.
///   The in-flight resolution cap bounds concurrent *lookups*, not sockets.
/// - **Shutdown reach.** Closing the listener stops accepts; it does not close
///   the children, and each child keeps the resolution core alive.
private final class DNSTCPConnectionRegistry: @unchecked Sendable {
    /// A resolver client opens a connection, asks, and goes away, so the steady
    /// state is a handful. This is generous for legitimate use and still bounds
    /// what an abusive local client can pin.
    static let defaultMaximumConnections = 64

    /// A connection flood must not become a log flood: refusals are reported at
    /// most this often, and the message carries the count since the last one.
    private static let rejectionReportInterval: TimeInterval = 5

    private let maximumConnections: Int
    private let logger: any LogSink
    private let lock = NSLock()
    private var openChannels: [ObjectIdentifier: Channel] = [:]
    private var shuttingDown = false
    private var refusedSinceLastReport = 0
    private var lastRejectionReport: Date?

    init(maximumConnections: Int, logger: any LogSink) {
        self.maximumConnections = maximumConnections
        self.logger = logger
    }

    /// Records an accepted connection. Returns false when the cap is reached or
    /// the forwarder is shutting down — the caller must close the channel.
    func admit(_ channel: Channel) -> Bool {
        let decision: (admitted: Bool, refused: Int?, shuttingDown: Bool) = lock.withLock {
            guard !shuttingDown, openChannels.count < maximumConnections else {
                refusedSinceLastReport += 1
                return (false, refusalCountToReport(), shuttingDown)
            }
            openChannels[ObjectIdentifier(channel)] = channel
            return (true, nil, false)
        }

        if decision.admitted { return true }
        if let refused = decision.refused {
            if decision.shuttingDown {
                logger.log(
                    .debug,
                    "DNS TCP: refused \(refused) connection(s) — the forwarder is shutting down.",
                    category: .network
                )
            } else {
                logger.log(
                    .warning,
                    "DNS TCP: refused \(refused) connection(s); the \(maximumConnections)-connection cap is already reached. A client holding sockets open without querying can cause this.",
                    category: .network
                )
            }
        }
        return false
    }

    /// Refusals accumulated since the last report, or nil while still inside the
    /// reporting interval. Caller holds the lock.
    private func refusalCountToReport() -> Int? {
        let now = Date.now
        if let lastRejectionReport, now.timeIntervalSince(lastRejectionReport) < Self.rejectionReportInterval {
            return nil
        }
        lastRejectionReport = now
        let refused = refusedSinceLastReport
        refusedSinceLastReport = 0
        return refused
    }

    func release(_ channel: Channel) {
        lock.withLock { _ = openChannels.removeValue(forKey: ObjectIdentifier(channel)) }
    }

    /// Closes every accepted connection and refuses later ones. Called from
    /// `LocalDNSForwarder.stop()` after the listener is down.
    func closeAll() async {
        let open: [Channel] = lock.withLock {
            shuttingDown = true
            let values = Array(openChannels.values)
            openChannels.removeAll()
            return values
        }
        for channel in open {
            _ = try? await channel.close().get()
        }
    }
}

/// TCP framing per RFC 1035 §4.2.2: every message, in both directions, is
/// preceded by its length as a 2-byte big-endian integer. One connection may
/// carry several queries back to back, so reads are accumulated and drained
/// message by message rather than assumed to arrive one per `channelRead`.
private final class DNSTCPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    /// The length prefix permits 64 KiB, but a query is one question plus a few
    /// EDNS options and never approaches that. The cap is what stops a client
    /// from making us buffer 64 KiB per connection by announcing a length it
    /// then dribbles out or never sends.
    static let maximumMessageBytes = 4096

    /// A resolver client sends its query immediately on connect. A connection
    /// still silent after this — with nothing outstanding — has gone away or is
    /// holding a socket for no reason.
    ///
    /// Enforced by our own timer rather than `IdleStateHandler` for two
    /// reasons: that type's `Sendable` conformance is unavailable, so adding it
    /// to a pipeline from a `@Sendable` initializer warns; and it measures only
    /// inbound silence, which for DNS-over-TCP is indistinguishable between "the
    /// client is gone" and "the client asked a question and is waiting". Only
    /// the handler knows which, so the handler owns the timer. The window is
    /// `DNSForwarderTuning.tcpIdleTimeout`, 10 s in production.
    private let core: DNSResolutionCore
    private let logger: any LogSink
    private let idleTimeout: TimeAmount
    private var pending: ByteBuffer?

    /// Lookups spawned from this connection that have not written yet.
    /// Event-loop confined: incremented in `respond` (reached from
    /// `channelRead`) and decremented in the write hop, both on the loop.
    private var outstandingQueries = 0
    /// Set when a query got no reply: the connection closes once nothing else is outstanding, so the client asks again.
    private var closeWhenIdle = false
    private var idleTask: Scheduled<Void>?

    init(core: DNSResolutionCore, logger: any LogSink, idleTimeout: TimeAmount) {
        self.core = core
        self.logger = logger
        self.idleTimeout = idleTimeout
    }

    func handlerAdded(context: ChannelHandlerContext) {
        armIdleTimer(on: context.eventLoop, channel: context.channel)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        idleTask?.cancel()
        idleTask = nil
    }

    /// (Re)starts the silence countdown. Rearmed on every read and every
    /// answer written, so the window measures time since the last thing that
    /// happened on this connection.
    private func armIdleTimer(on loop: EventLoop, channel: Channel) {
        idleTask?.cancel()
        idleTask = loop.scheduleTask(in: idleTimeout) { [weak self] in
            guard let self else { return }
            // A client waiting on an answer is legitimately silent. A worst-case
            // resolution (1.5 s internal attempt, then a DoH race bounded by the
            // 4 s / 8 s session timeouts) runs right up against this window, so
            // closing here would discard the answer mid-flight and hand the
            // client the exact silence this forwarder exists to avoid.
            guard self.outstandingQueries == 0 else {
                self.armIdleTimer(on: loop, channel: channel)
                return
            }
            channel.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        armIdleTimer(on: context.eventLoop, channel: context.channel)
        var incoming = unwrapInboundIn(data)
        if pending == nil {
            pending = incoming
        } else {
            pending?.writeBuffer(&incoming)
        }
        drain(context: context)
    }

    /// Peels off every complete message currently buffered. Returns as soon as
    /// the buffer holds only a partial one — the next read resumes here.
    private func drain(context: ChannelHandlerContext) {
        while var buffer = pending {
            guard let length = buffer.getInteger(at: buffer.readerIndex, as: UInt16.self) else { return }

            guard Int(length) <= Self.maximumMessageBytes else {
                logger.log(
                    .warning,
                    "DNS TCP: announced message length \(length) exceeds the \(Self.maximumMessageBytes)-byte cap; closing the connection.",
                    category: .network
                )
                pending = nil
                context.close(promise: nil)
                return
            }

            guard buffer.readableBytes >= 2 + Int(length) else { return }
            buffer.moveReaderIndex(forwardBy: 2)
            let queryBytes = buffer.readBytes(length: Int(length)) ?? []
            pending = buffer.readableBytes > 0 ? buffer : nil
            respond(to: queryBytes, context: context)
        }
    }

    private func respond(to queryBytes: [UInt8], context: ChannelHandlerContext) {
        let eventLoop = context.eventLoop
        let channel = context.channel
        let core = self.core
        let logger = self.logger

        // Admission first, on the event loop. See `DNSResolutionCore.admitQuery()`.
        guard let ticket = core.admitQuery() else {
            if let servfail = core.overLimitResponse(for: queryBytes) {
                Self.write(servfail, on: channel, logger: logger)
            }
            return
        }
        if let probeReply = core.forwarderProbeResponse(for: queryBytes) {
            core.releaseQuery(ticket)
            Self.write(probeReply, on: channel, logger: logger)
            return
        }

        outstandingQueries += 1
        Task { @Sendable [weak self] in
            let response = await core.resolve(query: queryBytes, ticket: ticket)
            core.releaseQuery(ticket)
            eventLoop.execute { [weak self] in
                guard let self else { return }
                outstandingQueries -= 1
                if let response {
                    Self.write(response, on: channel, logger: logger)
                } else {
                    closeWhenIdle = true
                }
                if closeWhenIdle, outstandingQueries == 0 {
                    channel.close(promise: nil)
                } else {
                    armIdleTimer(on: eventLoop, channel: channel)
                }
            }
        }
    }

    private static func write(_ response: [UInt8], on channel: Channel, logger: any LogSink) {
        guard response.count <= Int(UInt16.max) else {
            logger.log(
                .warning,
                "DNS TCP: response of \(response.count) bytes exceeds the wire framing limit; dropping it.",
                category: .network
            )
            return
        }
        var out = channel.allocator.buffer(capacity: response.count + 2)
        out.writeInteger(UInt16(response.count))
        out.writeBytes(response)
        channel.writeAndFlush(out, promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // Never close silently: this is the only trace an operator gets when a
        // DNS-over-TCP connection fails (AGENTS.md, "never swallow an error").
        logger.log(
            .warning,
            "DNS TCP: connection error, closing: \(error.displayDescription)",
            category: .network
        )
        context.close(promise: nil)
    }
}

private struct DNSCacheKey: Hashable {
    let domain: String
    let queryType: UInt16
}

private struct DNSCacheEntry {
    let response: [UInt8]
    let expiresAt: Date
    var lastAccess: Date
    let viaNetworkResolver: Bool
}

private final class DNSResponseCache: @unchecked Sendable {
    static let maximumEntries = 2_048
    static let maximumCacheTTL: TimeInterval = 300
    static let negativeCacheTTL: TimeInterval = 30

    private let lock = NSLock()
    private var entries: [DNSCacheKey: DNSCacheEntry] = [:]
    private var currentGeneration: UInt64 = 0

    var generation: UInt64 { lock.withLock { currentGeneration } }

    func lookup(for key: DNSCacheKey, query: [UInt8]) -> (response: [UInt8], viaNetworkResolver: Bool)? {
        lock.withLock {
            let now = Date.now
            purgeExpiredEntries(now: now)
            guard var entry = entries[key], entry.expiresAt > now else {
                entries.removeValue(forKey: key)
                return nil
            }
            entry.lastAccess = now
            entries[key] = entry
            return (DNSWireFormat.responseByUpdatingTransactionID(entry.response, from: query), entry.viaNetworkResolver)
        }
    }

    /// Cancellation can arrive after the attempt's final check. Commit only to the generation that started it (#200).
    func store(_ response: [UInt8], for key: DNSCacheKey, ttl: TimeInterval, viaNetworkResolver: Bool, generation: UInt64) -> Bool {
        let now = Date()
        let expiresAt = now.addingTimeInterval(ttl)
        return lock.withLock {
            guard generation == currentGeneration else { return false }
            entries[key] = DNSCacheEntry(response: response, expiresAt: expiresAt, lastAccess: now, viaNetworkResolver: viaNetworkResolver)
            evictIfNeeded(now: now)
            return true
        }
    }

    @discardableResult
    func clear() -> Int {
        lock.withLock {
            currentGeneration &+= 1
            let count = entries.count
            entries.removeAll()
            return count
        }
    }

    var entryCount: Int {
        lock.withLock { entries.count }
    }

    private func purgeExpiredEntries(now: Date) {
        entries = entries.filter { $0.value.expiresAt > now }
    }

    private func evictIfNeeded(now: Date) {
        purgeExpiredEntries(now: now)
        while entries.count > Self.maximumEntries {
            guard let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key else { break }
            entries.removeValue(forKey: oldest)
        }
    }
}

private final class UDPResponseCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>

    private var continuation: CheckedContinuation<[UInt8], Error>?
    private let lock = NSLock()
    private let accepts: @Sendable ([UInt8]) -> Bool
    private var discarded = 0
    private var channel: Channel?
    private var cancelled = false

    init(continuation: CheckedContinuation<[UInt8], Error>, accepts: @escaping @Sendable ([UInt8]) -> Bool) {
        self.continuation = continuation
        self.accepts = accepts
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let closeNow: Bool = lock.withLock {
            channel = context.channel
            return cancelled
        }
        if closeNow { context.close(promise: nil) }
    }

    /// Ends the wait with `DNSForwarderError.cancelled` and closes the socket,
    /// now or as soon as it exists. Callable from any thread.
    func cancel() {
        let channel: Channel? = lock.withLock {
            cancelled = true
            return self.channel
        }
        fail(with: DNSForwarderError.cancelled)
        channel?.close(promise: nil)
    }

    /// Datagrams dropped for not answering the query. Bounded by what
    /// arrives before the timeout closes the channel.
    var discardedCount: Int {
        lock.withLock { discarded }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let envelope = unwrapInboundIn(data)
        var buf = envelope.data
        let bytes = buf.readBytes(length: buf.readableBytes) ?? []
        guard accepts(bytes) else {
            lock.withLock { discarded += 1 }
            return
        }
        complete(with: bytes)
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(with: error)
        context.close(promise: nil)
    }

    func timeout() {
        fail(with: DNSForwarderError.timeout)
    }

    private func complete(with bytes: [UInt8]) {
        takeContinuation()?.resume(returning: bytes)
    }

    /// Ends the wait with `error`, unless something already ended it. The
    /// one path to the continuation's failure, from any thread.
    func fail(with error: Error) {
        takeContinuation()?.resume(throwing: error)
    }

    /// Resumed outside the lock: a task cancel runs `cancel()` under the task's status lock, which a resume also takes.
    private func takeContinuation() -> CheckedContinuation<[UInt8], Error>? {
        lock.withLock {
            defer { continuation = nil }
            return continuation
        }
    }
}

private enum DNSForwarderError: Error {
    case timeout
    case cancelled
}

/// One circuit per internal (split-DNS) server (#290). A server that gave no
/// reply `openAfterConsecutiveSilences` times in a row is open: lookups skip
/// it and go to their fallback at once instead of waiting out its timeout,
/// and the first lookup to skip it sends its query as a probe; a reply to the
/// probe, or to a lookup that was already waiting, closes the circuit. Every
/// transports reset closes every circuit: silence on the old path says
/// nothing about the new one.
///
/// Bounded: at most `maximumTrackedServers` servers are tracked, the least
/// recently touched making room. The configuration allows more (256 entries
/// of 8 servers), but only servers a lookup has reached are tracked, and a
/// server dropped from the table is merely closed again.
private final class InternalServerHealth: @unchecked Sendable {
    static let openAfterConsecutiveSilences = 3
    static let maximumTrackedServers = 64

    enum Circuit: Equatable {
        case closed(silences: Int)
        case open(probing: Bool)
    }

    enum Transition: Equatable {
        case opened(silences: Int)
        case closed
    }

    private struct Entry {
        var circuit: Circuit
        var touched: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var touches = 0
    /// Advanced by every `reset()`; a probe records its result only in the
    /// generation it began in.
    private var resets = 0

    func isOpen(_ server: String) -> Bool {
        lock.withLock {
            if case .open = entries[server]?.circuit { return true }
            return false
        }
    }

    /// Claims the one probe slot of an open circuit and returns the reset
    /// generation the probe starts in. Nil when the circuit is closed or a
    /// probe is already in flight.
    func beginProbe(_ server: String) -> Int? {
        lock.withLock {
            guard case .open(probing: false) = entries[server]?.circuit else { return nil }
            update(server) { $0 = .open(probing: true) }
            return resets
        }
    }

    /// Frees the probe slot and records the probe's result in one step. A
    /// reset since `generation` closed every circuit and dropped the slot
    /// already, and the probe says nothing about the new path: nothing is
    /// recorded.
    func endProbe(_ server: String, startedIn generation: Int, replied: Bool) -> Transition? {
        lock.withLock {
            guard resets == generation else { return nil }
            if case .open = entries[server]?.circuit {
                update(server) { $0 = .open(probing: false) }
            }
            return recordLocked(replied: replied, from: server)
        }
    }

    /// Counts a lookup's reply or silence from `server`.
    func record(replied: Bool, from server: String) -> Transition? {
        lock.withLock { recordLocked(replied: replied, from: server) }
    }

    /// Caller holds the lock.
    private func recordLocked(replied: Bool, from server: String) -> Transition? {
        let circuit = entries[server]?.circuit ?? .closed(silences: 0)
        if replied {
            update(server) { $0 = .closed(silences: 0) }
            if case .open = circuit { return .closed }
            return nil
        }
        switch circuit {
        case .open:
            return nil
        case .closed(let silences):
            let now = silences + 1
            if now >= Self.openAfterConsecutiveSilences {
                update(server) { $0 = .open(probing: false) }
                return .opened(silences: now)
            }
            update(server) { $0 = .closed(silences: now) }
            return nil
        }
    }

    /// Closes every circuit and forgets every probe.
    func reset() {
        lock.withLock {
            entries.removeAll()
            resets += 1
        }
    }

    /// Caller holds the lock. Touches `server` for the eviction order and
    /// evicts the least recently touched entry when a new one would exceed
    /// the bound.
    private func update(_ server: String, _ change: (inout Circuit) -> Void) {
        touches += 1
        var circuit = entries[server]?.circuit ?? .closed(silences: 0)
        change(&circuit)
        if entries[server] == nil, entries.count >= Self.maximumTrackedServers,
           let oldest = entries.min(by: { $0.value.touched < $1.value.touched })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[server] = Entry(circuit: circuit, touched: touches)
    }
}
