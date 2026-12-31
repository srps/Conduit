// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

package enum TunnelDNSOverrideStatus: Sendable, Equatable, Codable {
    case active(hostnames: [String])
    case partial(succeeded: [String], failed: [String])
    case unavailable(reason: String)
    case notNeeded

    private enum CodingKeys: String, CodingKey {
        case kind
        case hostnames
        case succeeded
        case failed
        case reason
    }

    private enum Kind: String, Codable {
        case active
        case partial
        case unavailable
        case notNeeded
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .active:
            self = .active(hostnames: try container.decode([String].self, forKey: .hostnames))
        case .partial:
            self = .partial(
                succeeded: try container.decode([String].self, forKey: .succeeded),
                failed: try container.decode([String].self, forKey: .failed)
            )
        case .unavailable:
            self = .unavailable(reason: try container.decode(String.self, forKey: .reason))
        case .notNeeded:
            self = .notNeeded
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .active(let hostnames):
            try container.encode(Kind.active, forKey: .kind)
            try container.encode(hostnames, forKey: .hostnames)
        case .partial(let succeeded, let failed):
            try container.encode(Kind.partial, forKey: .kind)
            try container.encode(succeeded, forKey: .succeeded)
            try container.encode(failed, forKey: .failed)
        case .unavailable(let reason):
            try container.encode(Kind.unavailable, forKey: .kind)
            try container.encode(reason, forKey: .reason)
        case .notNeeded:
            try container.encode(Kind.notNeeded, forKey: .kind)
        }
    }
}

package struct TunnelStartResult: Sendable {
    package var started: Int
    /// Tunnels whose listener failed to bind.
    package var failed: Int
    package var boundPorts: [Int]
    package var bindings: [TunnelBindingInfo] = []
    package var dnsOverrideStatus: TunnelDNSOverrideStatus = .notNeeded
    /// Proxied tunnels never bound because their remote host is not a host (`tunnel.start_refused`).
    package var refused: Int = 0
}

package struct TunnelBindingInfo: Sendable, Codable, Equatable {
    /// Stable identifier sourced from the originating `TunnelDefinition.id`. Used to correlate
    /// health-probe results back to bindings without relying on `label`, which can collide when
    /// two tunnels share an auto-generated or user-defined label. Decoded with a fallback so
    /// legacy status payloads (pre-id) still parse.
    package var id: UUID = UUID()
    package var label: String
    package var localHost: String
    package var localPort: Int
    package var remoteHost: String
    package var remotePort: Int
    package var proxied: Bool
    package var healthy: Bool = true

    package init(
        id: UUID = UUID(),
        label: String,
        localHost: String,
        localPort: Int,
        remoteHost: String,
        remotePort: Int,
        proxied: Bool,
        healthy: Bool = true
    ) {
        self.id = id
        self.label = label
        self.localHost = localHost
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.proxied = proxied
        self.healthy = healthy
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.label = try container.decode(String.self, forKey: .label)
        self.localHost = try container.decode(String.self, forKey: .localHost)
        self.localPort = try container.decode(Int.self, forKey: .localPort)
        self.remoteHost = try container.decode(String.self, forKey: .remoteHost)
        self.remotePort = try container.decode(Int.self, forKey: .remotePort)
        self.proxied = try container.decode(Bool.self, forKey: .proxied)
        self.healthy = try container.decodeIfPresent(Bool.self, forKey: .healthy) ?? true
    }
}

/// A replacement can keep a tunnel's definition ID. Each tick and its runtime delivery belong to
/// the timer that captured the targets, even when cancellation races an in-flight connect (#437).
package final class TunnelHealthProber: @unchecked Sendable {
    private struct Run {
        let id: UUID
        let timer: DispatchSourceTimer
        var deliveryPending = false
    }

    private let queue = DispatchQueue(label: "tunnel-health-prober")
    private let run = NIOLockedValueBox<Run?>(nil)

    package init() {}

    package func start(
        interval: TimeInterval,
        tunnels: @escaping @Sendable () -> [(id: UUID, host: String, port: Int)],
        onResult: @escaping @RuntimeActor @Sendable ([UUID: Bool]) -> Void
    ) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let id = UUID()
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, self.run.withLockedValue({ $0?.id == id && $0?.deliveryPending == false }) else { return }
            var results: [UUID: Bool] = [:]
            for target in tunnels() {
                guard self.run.withLockedValue({ $0?.id == id }) else { return }
                results[target.id] = Self.probeTCPConnect(host: target.host, port: target.port)
            }
            guard !results.isEmpty, self.setDeliveryPending(true, for: id) else { return }
            Task { @RuntimeActor [weak self, results] in
                guard let self, self.setDeliveryPending(false, for: id) else { return }
                onResult(results)
            }
        }
        replace(with: Run(id: id, timer: timer))
        timer.resume()
    }

    package func stop() {
        replace(with: nil)
    }

    // At most one outstanding hop. A cancelled tick cannot clear the new timer's pending delivery.
    private func setDeliveryPending(_ pending: Bool, for id: UUID) -> Bool {
        run.withLockedValue { current in
            guard current?.id == id else { return false }
            current?.deliveryPending = pending
            return true
        }
    }

    private func replace(with next: Run?) {
        let previous = run.withLockedValue { current in
            defer { current = next }
            return current?.timer
        }
        previous?.cancel()
    }

    private static let connectTimeoutMilliseconds: Int32 = 2000

    /// Nonblocking, because `SO_SNDTIMEO` does not bound a `connect` on macOS: a listener with a full backlog held the queue, and so every
    /// other tunnel's probe, for more than 7 s.
    private static func probeTCPConnect(host: String, port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        guard let port = UInt16(exactly: port), port > 0 else { return false }
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, connectTimeoutMilliseconds) == 1 else { return false }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 && failure == 0
    }
}

/// A child can outlive its listener. It keeps its global slot until it closes, but can never release
/// a replacement listener's slot or change the session count reported for a later run (#437).
package final class TunnelSessionTracker: Sendable {
    struct Listener: Hashable, Sendable {
        fileprivate let run: UUID
        private let instance = UUID()
    }

    package struct Limits: Sendable {
        package var maxGlobal: Int
        package var maxPerTunnel: Int
    }

    private struct State {
        var limits: Limits
        var run = UUID()
        var active = 0
        var occupied = 0
        // At most maxGlobal entries, one per listener with live children, including those draining.
        var counts: [Listener: Int] = [:]
        var onChange: (@Sendable (Int) -> Void)?
    }

    private let state: NIOLockedValueBox<State>

    package init(limits: Limits) { state = NIOLockedValueBox(State(limits: limits)) }

    package var limits: Limits {
        get { state.withLockedValue { $0.limits } }
        set { state.withLockedValue { $0.limits = newValue } }
    }

    package var onChange: (@Sendable (Int) -> Void)? {
        get { state.withLockedValue { $0.onChange } }
        set { state.withLockedValue { $0.onChange = newValue } }
    }

    func makeListener() -> Listener {
        state.withLockedValue { Listener(run: $0.run) }
    }

    func tryAcquire(_ listener: Listener) -> Bool {
        let acquired = state.withLockedValue { state in
            guard listener.run == state.run, state.occupied < state.limits.maxGlobal,
                  state.counts[listener, default: 0] < state.limits.maxPerTunnel else { return false }
            state.counts[listener, default: 0] += 1
            state.occupied += 1
            state.active += 1
            return true
        }
        if acquired { onChange?(totalActiveSessions) }
        return acquired
    }

    func release(_ listener: Listener) {
        let changed = state.withLockedValue { state in
            guard let count = state.counts[listener] else { return false }
            state.counts[listener] = count == 1 ? nil : count - 1
            state.occupied -= 1
            guard listener.run == state.run else { return false }
            state.active -= 1
            return true
        }
        if changed { onChange?(totalActiveSessions) }
    }

    func reset() {
        state.withLockedValue { state in
            state.run = UUID()
            state.active = 0
        }
        onChange?(0)
    }

    package var totalActiveSessions: Int {
        state.withLockedValue { $0.active }
    }
}

package final class TunnelForwarder: @unchecked Sendable {
    private let group: EventLoopGroup
    private let connectCoordinator: CONNECTCoordinator
    private let connectionPool: ConnectionPool
    private let logger: any LogSink
    private var listeners: [Channel] = []
    package private(set) var listenersByID: [UUID: Channel] = [:]
    package private(set) var activeDefinitions: [UUID: TunnelDefinition] = [:]
    package let sessionTracker: TunnelSessionTracker
    private let dnsResponder: TunnelDNSResponder
    private let dnsResponderPort: Int
    private let resolverManager: (any TunnelResolverApplying)?
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    /// Includes failed removals across stops. All writes reserve space for
    /// their cleanup within the tunnel-definition limit (#444).
    private var managedHostnames: Set<String> = []
    /// Last computed DNS override status. Cached so reconcile() can return an accurate value when
    /// the active proxied hostname set hasn't changed (and we skipped the DNS refresh) — without
    /// this, the early-return path would report `.notNeeded` even with live overrides in place.
    private var dnsOverrideStatus: TunnelDNSOverrideStatus = .notNeeded

    private struct BindingBatch {
        var started: Int = 0
        var failed: Int = 0
        var refused: Int = 0
        var bindings: [TunnelBindingInfo] = []
    }

    package init(
        group: EventLoopGroup,
        connectCoordinator: CONNECTCoordinator,
        connectionPool: ConnectionPool,
        logger: any LogSink,
        resolverManager: (any TunnelResolverApplying)? = nil,
        // A simulated resolver directory needs no system port. Tests bind
        // ephemeral UDP sockets so they cannot take the live app's traffic.
        dnsResponderPort: Int = TunnelResolverPort.port,
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil
    ) {
        self.eventSink = eventSink
        self.group = group
        self.connectCoordinator = connectCoordinator
        self.connectionPool = connectionPool
        self.logger = logger
        self.resolverManager = resolverManager
        self.dnsResponderPort = dnsResponderPort
        self.dnsResponder = TunnelDNSResponder(group: group, logger: logger)
        self.sessionTracker = TunnelSessionTracker(
            limits: .init(maxGlobal: 128, maxPerTunnel: 32)
        )
    }

    package func updateLimits(maxGlobal: Int, maxPerTunnel: Int) {
        sessionTracker.limits = .init(maxGlobal: maxGlobal, maxPerTunnel: maxPerTunnel)
    }

    @discardableResult
    package func start(tunnels: [TunnelDefinition], listenHost: String) async -> TunnelStartResult {
        let batch = await bindTunnels(tunnels, listenHost: listenHost)
        var result = TunnelStartResult(
            started: batch.started,
            failed: batch.failed,
            boundPorts: batch.bindings.map(\.localPort),
            bindings: batch.bindings,
            refused: batch.refused
        )
        await reconcileDNSOverride()
        result.dnsOverrideStatus = dnsOverrideStatus
        return result
    }

    /// Bind tunnel listeners without touching DNS override state. DNS is reconciled separately via
    /// `reconcileDNSOverride()` so both `start()` and `reconcile()` can apply the override against
    /// the full set of currently-active proxied tunnels rather than just the delta being bound.
    private func bindTunnels(_ tunnels: [TunnelDefinition], listenHost: String) async -> BindingBatch {
        var batch = BindingBatch()
        for tunnel in tunnels where tunnel.enabled {
            // Validation flags the row without blocking the proxy, so the one tunnel is refused here. The host stays out of
            // the event and the log line: it is the text that is not a host.
            guard !tunnel.proxiedRemoteHostIsNotAHost else {
                batch.refused += 1
                let event = RuntimeEvent(
                    kind: .config, event: "tunnel.start_refused",
                    detail: "localPort=\(tunnel.localPort) remotePort=\(tunnel.remotePort) reason=remote_host_not_a_host"
                )
                eventSink?(event)
                logger.log(
                    .error,
                    "\(event.event) \(event.detail ?? ""): a proxied tunnel's remote host must be a host name or IP address; this tunnel was not started.",
                    category: .tunnel
                )
                continue
            }
            do {
                let def = tunnel
                let tracker = self.sessionTracker
                let listener = tracker.makeListener()
                // The initializer already holds `self` for the listener's life.
                let pool = self.connectionPool
                let bootstrap = ServerBootstrap(group: group)
                    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .childChannelOption(ChannelOptions.tcpNoDelay, value: 1)
                    .childChannelInitializer { channel in
                        guard tracker.tryAcquire(listener) else {
                            self.logger.log(.warning, "Tunnel \(def.effectiveLabel): session limit reached, rejecting connection.", category: .tunnel)
                            return channel.close().flatMap { channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
                        }
                        channel.closeFuture.whenComplete { _ in
                            tracker.release(listener)
                        }
                        if def.proxied {
                            return channel.pipeline.addHandler(
                                ProxiedTunnelClientHandler(
                                    remoteHost: def.remoteHost,
                                    remotePort: def.remotePort,
                                    label: def.effectiveLabel,
                                    connectCoordinator: self.connectCoordinator,
                                    logger: self.logger,
                                    onTunnelClosed: { upstreamChannel in
                                        pool.removeDedicatedTunnelByChannel(upstreamChannel)
                                    }
                                )
                            )
                        } else {
                            return channel.pipeline.addHandler(
                                DirectTunnelClientHandler(
                                    remoteHost: def.remoteHost,
                                    remotePort: def.remotePort,
                                    logger: self.logger
                                )
                            )
                        }
                    }
                let ch = try await bootstrap.bind(host: listenHost, port: tunnel.localPort).get()
                listeners.append(ch)
                listenersByID[tunnel.id] = ch
                activeDefinitions[tunnel.id] = tunnel
                batch.started += 1
                let actualHost = ch.localAddress?.ipAddress ?? listenHost
                let actualPort = ch.localAddress?.port ?? tunnel.localPort
                batch.bindings.append(
                    TunnelBindingInfo(
                        id: tunnel.id,
                        label: tunnel.effectiveLabel,
                        localHost: actualHost,
                        localPort: actualPort,
                        remoteHost: tunnel.remoteHost,
                        remotePort: tunnel.remotePort,
                        proxied: tunnel.proxied
                    )
                )
                let mode = tunnel.proxied ? "proxied" : "direct"
                logger.log(
                    .notice,
                    "Tunnel \(tunnel.effectiveLabel) (\(mode)) listening on \(listenHost):\(actualPort) → \(tunnel.remoteHost):\(tunnel.remotePort).",
                    category: .tunnel
                )
            } catch {
                batch.failed += 1
                logger.log(.error, "Tunnel \(tunnel.effectiveLabel) failed to start: \(error.displayDescription)", category: .tunnel)
            }
        }
        return batch
    }

    /// The set of hostnames that should currently have DNS overrides, derived from the proxied
    /// tunnels that are actually bound (i.e., present in `activeDefinitions`). Lower-cased and
    /// deduplicated to match the DNS responder's lookup contract.
    /// The names the override answers for. An IP literal is never looked up, and a resolver file is named without the
    /// trailing dot of a fully qualified name; the CONNECT keeps the row's spelling.
    private func desiredProxiedHostnames() -> Set<String> {
        Set(activeDefinitions.values
            .filter { $0.proxied && !IPAddressSyntax.isLiteral($0.remoteHost) }
            .map { TunnelDefinition.hostNameForValidation($0.remoteHost).lowercased() })
    }

    private func reconcileDNSOverride() async {
        let desired = desiredProxiedHostnames()
        guard !desired.isEmpty else {
            if !managedHostnames.isEmpty || dnsOverrideStatus != .notNeeded { await teardownDNSOverride() }
            return
        }

        await removeResolvers(except: desired)
        // Retaining a file after a failed removal does not mean the DNS
        // responder is running. Only a fully applied set can skip the bind.
        if case .active(let names) = dnsOverrideStatus, Set(names) == desired { return }
        dnsOverrideStatus = await setupDNSOverride(hostnames: desired.sorted())
    }

    /// Keep a slot for every unresolved removal. An existing name can be
    /// rewritten at capacity. Excess new names wait for the next reconcile.
    static func resolverWrites(_ desired: [String], holding managed: Set<String>) -> (write: [String], deferred: [String]) {
        var free = DomainResourceLimits.tunnelDefinitions - managed.count
        var write: [String] = [], deferred: [String] = []
        for name in desired {
            if managed.contains(name) {
                write.append(name)
            } else if free > 0 {
                free -= 1
                write.append(name)
            } else {
                deferred.append(name)
            }
        }
        return (write, deferred)
    }

    private func setupDNSOverride(hostnames: [String]) async -> TunnelDNSOverrideStatus {
        do {
            try await dnsResponder.start(host: "127.0.0.1", port: dnsResponderPort)
        } catch {
            logger.log(.warning, "Tunnel DNS responder failed to start: \(error.displayDescription)", category: .tunnel)
            return .unavailable(reason: "DNS responder bind failed: \(error.displayDescription)")
        }

        let loopback = "127.0.0.1"
        let mapping = Dictionary(uniqueKeysWithValues: hostnames.map { ($0, loopback) })
        dnsResponder.updateHostnames(mapping)

        guard let resolver = resolverManager else {
            logger.log(.info, "Tunnel DNS: no resolver manager available, DNS override requires manual setup.", category: .tunnel)
            return .unavailable(reason: "Privileged helper not available")
        }

        // A failed removal has already been attempted in this pass.
        await resolver.cleanupStale(activeHostnames: managedHostnames.union(hostnames))
        let plan = Self.resolverWrites(hostnames, holding: managedHostnames)
        let (succeeded, writeFailures) = await resolver.applyAll(hostnames: plan.write, listenIP: loopback)
        managedHostnames.formUnion(succeeded)
        if !plan.deferred.isEmpty {
            let event = RuntimeEvent(kind: .config, event: "tunnel.resolver_capacity",
                                     detail: "held=\(managedHostnames.count) deferred=\(plan.deferred.count)")
            eventSink?(event)
            logger.log(.warning, "Tunnel DNS: resolver writes deferred until cleanup succeeds. \(event.detail ?? "")", category: .tunnel)
        }
        let failed = writeFailures + plan.deferred
        if failed.isEmpty {
            return .active(hostnames: succeeded)
        } else if !succeeded.isEmpty {
            return .partial(succeeded: succeeded, failed: failed)
        } else {
            return .unavailable(reason: plan.write.isEmpty ? "Waiting for resolver cleanup" : "All resolver file writes failed")
        }
    }

    private func removeResolvers(except desired: Set<String>) async {
        let retired = managedHostnames.subtracting(desired)
        guard let resolver = resolverManager, !retired.isEmpty else { return }
        let failed = await resolver.removeAll(hostnames: retired.sorted())
        managedHostnames.subtract(retired)
        managedHostnames.formUnion(failed)
        let event = RuntimeEvent(kind: .config, event: "tunnel.resolver_cleanup",
                                 detail: "removed=\(retired.count - failed.count) failed=\(failed.count)")
        eventSink?(event)
        logger.log(failed.isEmpty ? .info : .warning, "Tunnel DNS cleanup: \(event.detail ?? "")", category: .tunnel)
    }

    private func teardownDNSOverride() async {
        await removeResolvers(except: [])
        await dnsResponder.stop()
        dnsOverrideStatus = managedHostnames.isEmpty ? .notNeeded : .unavailable(reason: "Resolver removal pending")
    }

    /// Reconcile running tunnels with a new set of definitions.
    /// Stops removed/changed tunnels, starts new/changed tunnels, leaves unchanged tunnels running.
    /// DNS overrides are then reconciled against the full active proxied set — this is what stops
    /// a removal-only reconcile from leaving stale responder mappings or `/etc/resolver/` files
    /// behind, and also stops a partial add from clobbering unchanged proxied tunnels' overrides.
    package func reconcile(newDefinitions: [TunnelDefinition], listenHost: String) async -> TunnelStartResult {
        let newEnabled = newDefinitions.filter(\.enabled)
        let newIDs = Set(newEnabled.map(\.id))
        let oldIDs = Set(activeDefinitions.keys)

        let toRemove = oldIDs.subtracting(newIDs)
        var toAdd: [TunnelDefinition] = []
        for def in newEnabled {
            if let existing = activeDefinitions[def.id] {
                // Only listener-relevant fields force a rebind. `label` is metadata and can be
                // propagated in place (see below) without tearing down the socket.
                if def.requiresRebind(from: existing) {
                    toAdd.append(def)
                    if let ch = listenersByID[def.id] {
                        _ = try? await ch.close().get()
                        listeners.removeAll { $0 === ch }
                        listenersByID.removeValue(forKey: def.id)
                        activeDefinitions.removeValue(forKey: def.id)
                        logger.log(.notice, "Tunnel \(existing.effectiveLabel) stopped for reconfiguration.", category: .tunnel)
                    }
                } else if existing != def {
                    // Non-rebind fields changed (label, preset). Update the stored definition so
                    // the binding rebuilt below carries the new metadata; without this a label-
                    // only rename would never propagate to `TunnelBindingInfo.label`.
                    activeDefinitions[def.id] = def
                    if existing.effectiveLabel != def.effectiveLabel {
                        logger.log(
                            .notice,
                            "Tunnel \(existing.effectiveLabel) relabeled to \(def.effectiveLabel).",
                            category: .tunnel
                        )
                    }
                }
            } else {
                toAdd.append(def)
            }
        }

        for id in toRemove {
            if let ch = listenersByID[id] {
                let label = activeDefinitions[id]?.effectiveLabel ?? id.uuidString
                _ = try? await ch.close().get()
                listeners.removeAll { $0 === ch }
                listenersByID.removeValue(forKey: id)
                activeDefinitions.removeValue(forKey: id)
                logger.log(.notice, "Tunnel \(label) removed.", category: .tunnel)
            }
        }

        var addFailed = 0
        var addRefused = 0
        if !toAdd.isEmpty {
            let batch = await bindTunnels(toAdd, listenHost: listenHost)
            addFailed = batch.failed
            addRefused = batch.refused
        }

        await reconcileDNSOverride()

        // Build bindings in `newEnabled` (definition-list) order. Iterating
        // `activeDefinitions.values` directly produces non-deterministic ordering across
        // reconciles, which shuffled snapshot diffs and flapped observers on every reload.
        let orderedBindings: [TunnelBindingInfo] = newEnabled.compactMap { def in
            guard let activeDef = activeDefinitions[def.id],
                  let ch = listenersByID[def.id] else { return nil }
            return TunnelBindingInfo(
                id: activeDef.id,
                label: activeDef.effectiveLabel,
                localHost: ch.localAddress?.ipAddress ?? listenHost,
                localPort: ch.localAddress?.port ?? activeDef.localPort,
                remoteHost: activeDef.remoteHost,
                remotePort: activeDef.remotePort,
                proxied: activeDef.proxied
            )
        }

        return TunnelStartResult(
            started: activeDefinitions.count,
            failed: addFailed,
            boundPorts: orderedBindings.map(\.localPort),
            bindings: orderedBindings,
            dnsOverrideStatus: dnsOverrideStatus,
            refused: addRefused
        )
    }

    package func stop() async {
        await teardownDNSOverride()

        for ch in listeners {
            _ = try? await ch.close().get()
        }
        listeners.removeAll()
        listenersByID.removeAll()
        activeDefinitions.removeAll()
        sessionTracker.reset()
    }
}

// MARK: - Proxied tunnel: routes through corporate proxy via HTTP CONNECT

private final class ProxiedTunnelClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private static let maxPendingBufferBytes = 65_536

    private let remoteHost: String
    private let remotePort: Int
    private let label: String
    private let connectCoordinator: CONNECTCoordinator
    private let logger: any LogSink
    private let onTunnelClosed: @Sendable (Channel) -> Void

    private var upstream: Channel?
    private var buffered: [ByteBuffer] = []
    private var bufferedBytes = 0
    private var tunnelReady = false
    private var protocolDetected = false
    private var clientGone = false

    init(
        remoteHost: String,
        remotePort: Int,
        label: String,
        connectCoordinator: CONNECTCoordinator,
        logger: any LogSink,
        onTunnelClosed: @Sendable @escaping (Channel) -> Void
    ) {
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.label = label
        self.connectCoordinator = connectCoordinator
        self.logger = logger
        self.onTunnelClosed = onTunnelClosed
    }

    func channelActive(context: ChannelHandlerContext) {
        let clientChannel = context.channel
        let target = remoteHost.contains(":") ? "[\(remoteHost)]:\(remotePort)" : "\(remoteHost):\(remotePort)"

        logger.log(.info, "Proxied tunnel \(label): establishing CONNECT to \(target).", category: .tunnel)

        // Hop the CONNECT result to the client channel's event loop — every
        // piece of handler state is owned by it. Same shape as
        // DirectTunnelClientHandler so the two flows read identically.
        connectCoordinator.connectUpstreamTunnel(target: target, for: clientChannel)
            .hop(to: context.eventLoop)
            .whenComplete { [self] result in
                handleConnectResult(result, clientChannel: clientChannel)
            }
    }

    /// Runs on the client event loop (the caller hops the future there).
    private func handleConnectResult(
        _ result: Result<(channel: Channel, endpoint: String, authMethod: String?), Error>,
        clientChannel: Channel
    ) {
        switch result {
        case .success(let (upstreamChannel, endpoint, _)):
            upstreamChannel.assertDialed(on: clientChannel.eventLoop)
            if clientGone {
                // Client dropped while CONNECT was in flight. `upstream` was
                // never assigned, so channelInactive could not close it —
                // do both halves of the upstream teardown here.
                onTunnelClosed(upstreamChannel)
                upstreamChannel.close(mode: .all, promise: nil)
                return
            }
            upstream = upstreamChannel
            logger.log(.notice, "Proxied tunnel \(label): established via \(endpoint).", category: .tunnel)

            let relay = TunnelPeerRelay(peer: clientChannel)
            // The addHandler future completes on the UPSTREAM channel's
            // event loop; hop back before touching handler state (the same
            // race the TSan soak flagged on the direct path).
            CONNECTCoordinator.attachRelay(relay, toUpstreamTunnel: upstreamChannel)
                .hop(to: clientChannel.eventLoop)
                .whenComplete { [self] relayResult in
                    finishTunnelSetup(relayResult, upstreamChannel: upstreamChannel, clientChannel: clientChannel)
                }

        case .failure(let error):
            if clientGone {
                return logger.log(.info, "Proxied tunnel \(label): abandoned by the client before setup completed: \(error.displayDescription)", category: .tunnel)
            }
            logger.log(
                .error,
                "Proxied tunnel \(label): CONNECT failed — \(error.displayDescription)",
                category: .tunnel
            )
            // channelInactive clears the backlog when this close lands.
            clientChannel.close(promise: nil)
        }
    }

    /// Runs on the client event loop (the caller hops the future there).
    private func finishTunnelSetup(_ relayResult: Result<Void, Error>, upstreamChannel: Channel, clientChannel: Channel) {
        if clientGone {
            // Client dropped between CONNECT and relay setup; channelInactive
            // already closed the upstream and cleared the backlog.
            return
        }
        if case .failure(let error) = relayResult {
            // Without the relay, upstream-to-client data can never flow —
            // close the client and let channelInactive run the one canonical
            // teardown (upstream close + onTunnelClosed + backlog clear).
            logger.log(
                .error,
                "Proxied tunnel \(label): relay setup failed — \(error.displayDescription)",
                category: .tunnel
            )
            clientChannel.close(promise: nil)
            return
        }
        // Drain the pre-CONNECT backlog BEFORE flipping tunnelReady:
        // channelRead writes directly to the upstream once the flag is set,
        // so setting it first lets fresh reads overtake the buffered bytes
        // and corrupt the stream.
        for buf in buffered {
            upstreamChannel.write(buf, promise: nil)
        }
        if !buffered.isEmpty {
            upstreamChannel.flush()
        }
        buffered.removeAll()
        bufferedBytes = 0
        tunnelReady = true
        // Resume client reads only if the drain left the upstream writable.
        // If the backlog pushed it past the high-water mark, holding reads
        // paused keeps the pending-buffer cap honored; the relay's
        // channelWritabilityChanged resumes the client once the upstream drains.
        if upstreamChannel.isWritable {
            clientChannel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)

        if !protocolDetected {
            protocolDetected = true
            let detected = ProtocolDetector.detect(buf)
            if detected != .unknown {
                logger.log(.info, "Proxied tunnel \(label): detected \(detected.displayName) wire protocol.", category: .tunnel)
            }
        }

        if tunnelReady, let upstream {
            upstream.writeAndFlush(buf, promise: nil)
            if !upstream.isWritable {
                context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            }
        } else {
            bufferedBytes += buf.readableBytes
            buffered.append(buf)
            if bufferedBytes >= Self.maxPendingBufferBytes {
                context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        // Only manage upstream reads once the relay is installed: `upstream`
        // is assigned before the relay (so channelInactive can close it if
        // the client drops mid-setup), and the relay is the only thing that
        // pauses upstream reads — resuming them earlier would enable reads
        // into a pipeline with no handler to forward the data.
        if context.channel.isWritable, tunnelReady, let upstream {
            upstream.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        clientGone = true
        if let upstream {
            onTunnelClosed(upstream)
            upstream.close(mode: .all, promise: nil)
        }
        buffered.removeAll()
        bufferedBytes = 0
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.log(.warning, "Proxied tunnel \(label) error: \(error.displayDescription)", category: .tunnel)
        clientGone = true
        if let upstream {
            onTunnelClosed(upstream)
            upstream.close(mode: .all, promise: nil)
        }
        buffered.removeAll()
        bufferedBytes = 0
        context.close(promise: nil)
    }
}

// MARK: - Direct tunnel: plain TCP forwarding (unchanged behavior)

private final class DirectTunnelClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private static let maxPendingBufferBytes = 65_536

    private let remoteHost: String
    private let remotePort: Int
    private let logger: any LogSink
    private var upstream: Channel?
    private var buffered: [ByteBuffer] = []
    private var bufferedBytes = 0
    private var connectComplete = false
    private var clientGone = false

    init(remoteHost: String, remotePort: Int, logger: any LogSink) {
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.logger = logger
    }

    func channelActive(context: ChannelHandlerContext) {
        let clientChannel = context.channel
        // Dialed on the client channel's loop, which owns all handler state:
        // the TSan soak flagged clientGone/upstream/buffered accesses in this
        // callback racing channelRead/channelInactive when it ran elsewhere.
        ClientBootstrap(group: context.eventLoop)
            .resolver(AddressFamilyAwareResolver(group: context.eventLoop))
            .connectTimeout(.seconds(10))
            .channelOption(ChannelOptions.tcpNoDelay, value: 1)
            .connect(host: remoteHost, port: remotePort)
            .whenComplete { [self] result in
                handleConnectResult(result, clientChannel: clientChannel)
            }
    }

    /// Runs on the client event loop, where the caller dials.
    private func handleConnectResult(_ result: Result<Channel, Error>, clientChannel: Channel) {
        switch result {
        case .success(let ch):
            ch.assertDialed(on: clientChannel.eventLoop)
            if clientGone {
                // Client dropped while the connect was in flight. `upstream`
                // was never assigned, so channelInactive could not close it.
                ch.close(mode: .all, promise: nil)
                return
            }
            upstream = ch
            let relay = TunnelPeerRelay(peer: clientChannel)
            // The addHandler future completes on the UPSTREAM channel's
            // event loop; hop back before touching handler state.
            ch.pipeline.addHandler(relay)
                .hop(to: clientChannel.eventLoop)
                .whenComplete { [self] relayResult in
                    finishTunnelSetup(relayResult, upstreamChannel: ch, clientChannel: clientChannel)
                }
        case .failure(let error):
            logger.log(.error, "Tunnel to \(remoteHost):\(remotePort) failed: \(error.displayDescription)", category: .tunnel)
            clientChannel.close(promise: nil)
        }
    }

    /// Runs on the client event loop (the caller hops the future there).
    private func finishTunnelSetup(_ relayResult: Result<Void, Error>, upstreamChannel: Channel, clientChannel: Channel) {
        if clientGone {
            // Client dropped between connect and relay setup; channelInactive
            // already closed the upstream and cleared the backlog.
            return
        }
        if case .failure(let error) = relayResult {
            // Without the relay, upstream-to-client data can never flow —
            // close the client and let channelInactive run the one canonical
            // teardown (upstream close + backlog clear).
            logger.log(
                .error,
                "Tunnel to \(remoteHost):\(remotePort) relay setup failed: \(error.displayDescription)",
                category: .tunnel
            )
            clientChannel.close(promise: nil)
            return
        }
        // Drain the pre-connect backlog BEFORE flipping connectComplete:
        // channelRead writes directly to the upstream once the flag is set,
        // so setting it first (as the old code did) let fresh reads overtake
        // the buffered bytes and corrupt the stream.
        for buf in buffered {
            upstreamChannel.write(buf, promise: nil)
        }
        if !buffered.isEmpty {
            upstreamChannel.flush()
        }
        buffered.removeAll()
        bufferedBytes = 0
        connectComplete = true
        // Resume client reads only if the drain left the upstream writable.
        // If the backlog pushed it past the high-water mark, holding reads
        // paused keeps the pending-buffer cap honored; the relay's
        // channelWritabilityChanged resumes the client once the upstream drains.
        if upstreamChannel.isWritable {
            clientChannel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)
        if connectComplete, let upstream {
            upstream.writeAndFlush(buf, promise: nil)
            if !upstream.isWritable {
                context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            }
        } else {
            bufferedBytes += buf.readableBytes
            buffered.append(buf)
            if bufferedBytes >= Self.maxPendingBufferBytes {
                context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        // Only manage upstream reads once the relay is installed — see the
        // twin comment in `ProxiedTunnelClientHandler`.
        if context.channel.isWritable, connectComplete, let upstream {
            upstream.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        clientGone = true
        upstream?.close(mode: .all, promise: nil)
        buffered.removeAll()
        bufferedBytes = 0
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        clientGone = true
        upstream?.close(mode: .all, promise: nil)
        buffered.removeAll()
        bufferedBytes = 0
        context.close(promise: nil)
    }
}

// MARK: - Shared bidirectional relay

private final class TunnelPeerRelay: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let peer: Channel

    init(peer: Channel) { self.peer = peer }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        peer.writeAndFlush(unwrapInboundIn(data), promise: nil)
        if !peer.isWritable {
            context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            peer.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        // Drain peer's outbound queue before closing. `close(mode: .all)` fails all
        // buffered writes, which truncates streamed responses when this side FINs
        // while the peer still has queued bytes under backpressure — same class of
        // bug fixed in `TunnelRelayHandler` / `DirectTunnelRelay`.
        gracefulClosePeer()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        gracefulClosePeer()
        context.close(promise: nil)
    }

    private func gracefulClosePeer() {
        let peer = self.peer
        guard peer.isActive else {
            peer.close(mode: .all, promise: nil)
            return
        }
        // Write 0 bytes then flush; the future fires when all previously-queued writes
        // have been dispatched to the kernel send buffer. Then close cleanly.
        peer.writeAndFlush(peer.allocator.buffer(capacity: 0)).whenComplete { _ in
            peer.close(mode: .all, promise: nil)
        }
    }
}
