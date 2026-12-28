// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// Resolves an origin hostname for the transparent proxy's **direct** relay path.
///
/// This deliberately bypasses the system resolver. An intercepted hostname has
/// an `/etc/resolver/<domain>` file pointing it at the transparent proxy's own
/// loopback listener, and `LocalDNSForwarder` synthesizes the same answer for
/// anything that reaches it — so `getaddrinfo("api2.cursor.sh")` returns
/// `127.44.3.0`, the listener itself. A direct relay built on that answer would
/// connect to itself and spin. Implementations must resolve out-of-band and
/// reject loopback/link-local answers.
package protocol OriginResolving: Sendable {
    func resolveOrigin(host: String, port: Int, on eventLoop: EventLoop) -> EventLoopFuture<SocketAddress>
}

package enum OriginResolverError: Error, LocalizedError, Equatable {
    case unresolved(host: String)
    case selfReferential(host: String, ip: String)

    package var errorDescription: String? {
        switch self {
        case .unresolved(let host):
            // Not "NXDOMAIN": the lookup fans out over every DoH provider and
            // every route, and this is what all of them failing looks like —
            // which during a network outage is simply no path to any of them.
            return "no DoH route answered for \(host)"
        case .selfReferential(let host, let ip):
            return "\(host) resolved to \(ip) (loopback/link-local) — refusing to relay to ourselves"
        }
    }
}

/// `OriginResolving` over DNS-over-HTTPS.
///
/// Answers are cached by hostname for the record's TTL (clamped) so the common
/// path costs nothing. A cache miss pays one TLS handshake against a DoH
/// provider.
///
/// Each lookup builds its own ephemeral `URLSession`s, one for each route, and
/// tears them down when it ends. That is deliberate, and is the cheap version
/// of the machinery `LocalDNSForwarder` needs: a long-lived session pins TCP
/// keep-alive sockets to whatever route existed when they were opened, and
/// this resolver runs *precisely* when the route just changed (VPN down). A
/// lookup's fresh sessions cannot reuse a socket pinned to a dead utun.
/// A wake or path change still invalidates both cached answers and failures.
///
/// Within one lookup a route's session carries every provider and both
/// encodings, over one connection to a host. Through the local listener each
/// connection is a CONNECT that Conduit authenticates upstream, so a lookup
/// opens one per provider, where a session per request opened two.
package final class DoHOriginResolver: OriginResolving {
    private struct CacheEntry {
        let ip: String
        let expiresAt: Date
    }

    /// A failure says nothing about a route the lookup did not ask, so a direct-only failure must not hold back a lookup
    /// that can ask the proxy.
    private struct FailedLookup: Hashable {
        let host: String
        let route: DoHRoute
    }

    /// Bounds the cache. Intercept rules cover a handful of domains, so this is
    /// generous; the cap only exists so a pathological rule set can't grow it
    /// without limit.
    private static let maximumEntries = 256
    private static let maximumTTL: TimeInterval = 300
    private static let fallbackTTL: TimeInterval = 60

    private let logger: any LogSink
    private let configProvider: @Sendable () -> ProxyConfig
    private let localProxyPort: @Sendable () -> Int?
    private let doHRoute: @Sendable () -> DoHRoute
    private struct Cache: Sendable {
        var generation: UInt64 = 0
        var entries: [String: CacheEntry] = [:]
        var failures = NegativeAnswerCache<FailedLookup>(ttl: 5)
    }

    private let cache = NIOLockedValueBox(Cache())
    private let proxyChallengeDelegate: ProxyChallengeRefusingDelegate

    /// Takes the whole config, not just the provider list: reaching a DoH
    /// provider needs the proxy routes too (see `DoHSessionFactory.routes`).
    package init(logger: any LogSink, configProvider: @escaping @Sendable () -> ProxyConfig,
                 localProxyPort: @escaping @Sendable () -> Int? = { nil },
                 doHRoute: @escaping @Sendable () -> DoHRoute = { .proxyAndDirect },
                 eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil) {
        self.logger = logger
        self.configProvider = configProvider
        self.localProxyPort = localProxyPort
        self.doHRoute = doHRoute
        self.proxyChallengeDelegate = ProxyChallengeRefusingDelegate(client: .originResolver) { event in
            eventSink?(event)
            logger.log(
                .warning,
                "Origin resolver: refused a proxy-authentication challenge on a DoH lookup (\(event.detail ?? "")). Conduit never asks macOS for proxy credentials.",
                category: .network
            )
        }
    }

    func clearCache() {
        cache.withLockedValue { $0 = Cache(generation: $0.generation &+ 1) }
    }

    package func resolveOrigin(host: String, port: Int, on eventLoop: EventLoop) -> EventLoopFuture<SocketAddress> {
        let key = host.lowercased()
        let (generation, ip) = cachedIP(for: key)
        if let ip {
            return eventLoop.makeCompletedFuture { try Self.address(ip: ip, port: port, host: host) }
        }
        let failed = FailedLookup(host: key, route: doHRoute())
        if cache.withLockedValue({ $0.failures.isNegative(failed) }) {
            return eventLoop.makeFailedFuture(OriginResolverError.unresolved(host: host))
        }

        let config = configProvider()
        let promise = eventLoop.makePromise(of: SocketAddress.self)
        Task { [self] in
            guard let answer = await lookupA(host: key, config: config, route: failed.route) else {
                cache.withLockedValue {
                    if $0.generation == generation { $0.failures.recordFailure(failed) }
                }
                promise.fail(OriginResolverError.unresolved(host: host))
                return
            }
            do {
                let address = try Self.address(ip: answer.ip, port: port, host: host)
                store(ip: answer.ip, ttl: answer.ttl, for: key, generation: generation)
                logger.log(.debug, "Origin resolver: \(host) → \(answer.ip) via DoH.", category: .network)
                promise.succeed(address)
            } catch {
                // A blocked answer is never cached: it is either a rebinding
                // attempt or our own intercept leaking back in, and both should
                // be re-evaluated on the next attempt.
                promise.fail(error)
            }
        }
        return promise.futureResult
    }

    /// Rejects answers that point back at this machine before they can become a
    /// relay loop.
    ///
    /// `gatewayMode: true` is passed unconditionally — it is what enables the
    /// IP-literal rules in `MetadataBlocklist`, and those rules are what we
    /// want here regardless of the user's gateway setting. This is a
    /// loop-prevention guard on our own direct path, not the SSRF policy that
    /// `gatewayMode` governs for relayed clients. RFC-1918 stays allowed, so a
    /// split-horizon origin on a corporate subnet still works.
    package static func address(ip: String, port: Int, host: String) throws -> SocketAddress {
        guard !MetadataBlocklist.isBlockedResolvedAddress(ip, gatewayMode: true) else {
            throw OriginResolverError.selfReferential(host: host, ip: ip)
        }
        return try SocketAddress(ipAddress: ip, port: port)
    }

    private func cachedIP(for key: String) -> (UInt64, String?) {
        cache.withLockedValue { state in
            guard let entry = state.entries[key] else { return (state.generation, nil) }
            guard entry.expiresAt > Date() else {
                state.entries.removeValue(forKey: key)
                return (state.generation, nil)
            }
            return (state.generation, entry.ip)
        }
    }

    private func store(ip: String, ttl: TimeInterval, for key: String, generation: UInt64) {
        let expiresAt = Date().addingTimeInterval(min(max(ttl, 1), Self.maximumTTL))
        cache.withLockedValue { state in
            guard state.generation == generation else { return }
            state.entries[key] = CacheEntry(ip: ip, expiresAt: expiresAt)
            guard state.entries.count > Self.maximumEntries else { return }
            let now = Date()
            state.entries = state.entries.filter { $0.value.expiresAt > now }
            while state.entries.count > Self.maximumEntries,
                  let soonest = state.entries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                state.entries.removeValue(forKey: soonest)
            }
        }
    }

    /// A records only. The transparent proxy binds an IPv4 loopback listener and
    /// its clients reached it over IPv4, so an IPv6 origin buys nothing here.
    ///
    /// Every provider is tried in both encodings over every route `route`
    /// allows, first usable answer wins.
    ///
    /// Neither encoding is universal: Quad9 and dns.google reply `400` to
    /// `dns-json` GETs while accepting RFC 8484 wire format. A JSON-only
    /// resolver would work purely because Cloudflare happens to be listed
    /// first, and would fail closed — black-holing the intercepted connection —
    /// the moment someone reordered the list.
    ///
    /// Neither is the *route* universal, which is why this fans out over
    /// `DoHSessionFactory.routes` rather than dialling directly. This resolver
    /// runs on exactly the networks where a direct dial to a public resolver is
    /// dropped: under a full-tunnel VPN, direct 443 to a DoH endpoint times out
    /// while the same request through Conduit's listener, and from there the
    /// corporate proxy, succeeds. Direct-only meant the transparent proxy's
    /// direct path silently black-holed there.
    /// Same reasoning as `DNSResolutionCore.resolveViaDoH`.
    private func lookupA(host: String, config: ProxyConfig, route: DoHRoute) async -> (ip: String, ttl: TimeInterval)? {
        let providers = config.dohProviders.isEmpty
            ? DNSSection.defaultDoHProviders
            : config.dohProviders
        let routes = DoHSessionFactory.routes(for: config, localProxyPort: localProxyPort(), route: route)
        let encoded = host.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? host
        let query = DNSWireFormat.buildQuery(domain: host, qtype: 1)
        let sessions = routes.map {
            DoHSessionFactory.session(for: $0, delegate: proxyChallengeDelegate, maximumConnectionsPerHost: 1)
        }
        // `withTaskGroup` awaits every fetch, the cancelled ones included, before this runs: `data(for:)` on an
        // invalidated session aborts the process (see `DoHTransports`).
        defer { for session in sessions { session.finishTasksAndInvalidate() } }

        return await withTaskGroup(of: (ip: String, ttl: TimeInterval)?.self) { group in
            for provider in providers {
                for session in sessions {
                    group.addTask { await Self.fetchJSON(url: "\(provider)?name=\(encoded)&type=A", session: session) }
                    group.addTask { await Self.fetchWire(provider: provider, query: query, session: session) }
                }
            }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
    }

    private static func fetchJSON(url: String, session: URLSession) async -> (ip: String, ttl: TimeInterval)? {
        guard let url = URL(string: url) else { return nil }

        var request = URLRequest(url: url)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = payload["Answer"] as? [[String: Any]] else {
            return nil
        }

        for answer in answers {
            // type 1 == A. CNAMEs (type 5) share this array and lead it — their
            // `data` is a hostname. Filtering on type, not position, is what
            // keeps `api2geo.cursor.sh.` from being handed to the connect path.
            guard let type = answer["type"] as? Int, type == 1,
                  let ip = answer["data"] as? String else { continue }
            let ttl = (answer["TTL"] as? Int).map(TimeInterval.init) ?? fallbackTTL
            return (ip, ttl)
        }
        return nil
    }

    /// RFC 8484 wire format (`POST application/dns-message`).
    private static func fetchWire(provider: String, query: [UInt8], session: URLSession) async -> (ip: String, ttl: TimeInterval)? {
        guard let url = URL(string: provider) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        request.httpBody = Data(query)

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              data.count >= 12 else {
            return nil
        }

        let bytes = [UInt8](data)
        guard DNSWireFormat.responseQuestionMatches(query: query, response: bytes),
              let answer = DNSWireFormat.firstIPv4Answer(in: bytes) else {
            return nil
        }
        return (answer.ip, TimeInterval(answer.ttl))
    }
}

/// Remembers lookups that just failed on every route they asked, for a few seconds.
///
/// The resolver runs when the network just changed; when the path is gone
/// every intercepted connection to a host would otherwise pay the full fan-out
/// (providers × routes × encodings) of request timeouts before failing the
/// same way. proxy.log showed bursts of a dozen such failures per second.
package struct NegativeAnswerCache<Key: Hashable & Sendable>: Sendable {
    package let ttl: TimeInterval
    /// Same bound as the positive cache. Expired entries go first; when
    /// live entries alone fill it, the soonest to expire is evicted.
    package let capacity: Int
    private var failedUntil: [Key: Date] = [:]
    private let now: @Sendable () -> Date

    package init(ttl: TimeInterval, capacity: Int = 256, now: @escaping @Sendable () -> Date = { Date() }) {
        self.ttl = ttl
        self.capacity = capacity
        self.now = now
    }

    package var count: Int { failedUntil.count }

    package mutating func recordFailure(_ key: Key) {
        let current = now()
        failedUntil = failedUntil.filter { $0.value > current }
        failedUntil[key] = current.addingTimeInterval(ttl)
        while failedUntil.count > capacity,
              let soonest = failedUntil.min(by: { $0.value < $1.value })?.key {
            failedUntil.removeValue(forKey: soonest)
        }
    }

    package mutating func isNegative(_ key: Key) -> Bool {
        guard let until = failedUntil[key] else { return false }
        guard until > now() else {
            failedUntil.removeValue(forKey: key)
            return false
        }
        return true
    }
}
