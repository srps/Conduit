// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import ConduitShared

package enum ConfigValidationError: Error, LocalizedError, Sendable {
    case invalidPort(field: String, value: Int)
    case invalidLimit(field: String, value: Int, min: Int)
    case invalidDuration(field: String, value: TimeInterval)
    /// NaN, an infinity, or a finite value past the range the runtime holds for
    /// that field (the nanosecond range, or for the connect budget, its tighter
    /// budget range). Named by field only: the value is not echoed.
    case unrepresentableDuration(field: String)
    case invalidHost(field: String, value: String)
    /// A proxied port tunnel's remote host that is not a host name or an IP literal. The tunnel start refuses that one
    /// tunnel (`tunnel.start_refused`); the proxy and every other tunnel start.
    case invalidTunnelRemoteHost(field: String, value: String)
    /// An intercept pattern whose derived resolver domain is unusable. Carries
    /// the index so the Settings row can be pointed at, and the reason so it
    /// can say which character to change.
    case invalidInterceptPattern(index: Int, pattern: String, reason: DomainNameError)
    case invalidInterceptIP(index: Int, value: String)
    /// `dns.transparentProxyIP` is where every new intercept rule copies its
    /// target from, so a bad value here is reported once, at its own field,
    /// instead of once per row that inherited it.
    case invalidTransparentProxyIP(value: String)
    case invalidSystemProxyBypass(reason: String)
    /// A trusted network (decision 0058) the matcher cannot use. Only that entry is left out of matching.
    case invalidTrustedNetwork(index: Int, reason: String)
    case conflict(description: String)

    /// Whether this error must stop the proxy listener from coming up.
    ///
    /// Two categories, and every new case has to pick one deliberately rather
    /// than inherit "fatal" by being added to the enum:
    ///
    /// - **`true`** — the value is one the listener or the kernel behind it
    ///   actually consumes, so starting with it would bind the wrong thing,
    ///   trip a downstream `precondition`, or leave a subsystem in a state it
    ///   has no defined behaviour for. A bad port is the archetype.
    /// - **`false`** — the value belongs to a feature the listener does not
    ///   depend on, and the worst case of ignoring it is that the feature
    ///   withholds its side effects. The intercept cases are these: they
    ///   describe `/etc/resolver` files written by `DNSManager`, which the
    ///   proxy does not read, does not bind, and does not need in order to
    ///   serve a request.
    ///
    /// Refusing to start on an intercept rule would be strictly worse than
    /// #68, the defect the validation was added for. That validation covers
    /// **disabled** rules on purpose (the cleanup path derives its set from
    /// all of them), so one leftover unusable rule would take the listener
    /// down even with `dns.transparentProxyEnabled` false — a user upgrading
    /// would lose all proxying, not just their intercept files.
    ///
    /// This gates only the start path. `AppState.saveConfig` still surfaces
    /// every error in its banner, and the Settings row still flags the field,
    /// because showing the problem where the user typed it is what #68 asked
    /// for.
    /// Which check failed, for an event: the case and the config field,
    /// never the value, which can be a host or a path.
    package var check: String {
        switch self {
        case .invalidPort(let field, _): return "invalid_port field=\(Self.fieldPath(field))"
        case .invalidLimit(let field, _, _): return "invalid_limit field=\(Self.fieldPath(field))"
        case .invalidDuration(let field, _): return "invalid_duration field=\(Self.fieldPath(field))"
        case .unrepresentableDuration(let field): return "unrepresentable_duration field=\(Self.fieldPath(field))"
        case .invalidHost(let field, _): return "invalid_host field=\(Self.fieldPath(field))"
        case .invalidTunnelRemoteHost(let field, _): return "invalid_tunnel_remote_host field=\(Self.fieldPath(field))"
        case .invalidInterceptPattern(let index, _, _): return "invalid_intercept_pattern field=dns.interceptRules[\(index)]"
        case .invalidInterceptIP(let index, _): return "invalid_intercept_ip field=dns.interceptRules[\(index)]"
        case .invalidTransparentProxyIP: return "invalid_transparent_proxy_ip field=dns.transparentProxyIP"
        case .invalidSystemProxyBypass: return "invalid_system_proxy_bypass field=routing.noProxyHosts"
        case .invalidTrustedNetwork(let index, _): return "invalid_trusted_network field=dns.trustedNetworks[\(index)]"
        case .conflict: return "conflict"
        }
    }

    /// A field name without the label a tunnel's carries for the message
    /// (`tunnels.definitions[0](db.example:5432).localPort`), which names
    /// its remote when it has no label of its own.
    private static func reasonWithoutValue(_ error: DomainNameError) -> String {
        switch error {
        case .empty, .emptyLabel, .trailingDot:
            return "It has an empty label: a leading dot, '..', or more than one trailing dot."
        case .tooLong:
            return "It is longer than 253 characters."
        case .labelTooLong:
            return "A label is longer than 63 characters."
        case .labelStartsWithHyphen, .labelEndsWithHyphen:
            return "A label starts or ends with a hyphen."
        case .invalidCharacter:
            return "It holds a character other than letters, digits, '-', '_' and '.'."
        case .nonASCII:
            return "It is not ASCII. Supply the A-label form (the 'xn--' encoding, RFC 5890) instead of the Unicode spelling."
        }
    }

    package static func fieldPath(_ field: String) -> String {
        guard let open = field.firstIndex(of: "("), let close = field.lastIndex(of: ")"), open < close else {
            return field
        }
        return String(field[..<open]) + String(field[field.index(after: close)...])
    }

    package var blocksProxyStart: Bool {
        switch self {
        case .invalidInterceptPattern, .invalidInterceptIP, .invalidTransparentProxyIP, .invalidSystemProxyBypass:
            // The transparent-proxy IP is in the same category: the listener
            // bound to it is `startTransparentProxy`, whose failure is already
            // a logged warning rather than a start failure.
            return false
        case .invalidTunnelRemoteHost:
            // Only that tunnel sends it, and the tunnel start refuses it alone.
            return false
        case .invalidTrustedNetwork:
            // The matcher skips that entry, so the network is simply not trusted: decision 0050 item 8 holds.
            return false
        case .invalidPort, .invalidLimit, .invalidDuration, .unrepresentableDuration, .invalidHost, .conflict:
            return true
        }
    }

    package var errorDescription: String? {
        switch self {
        case .invalidPort(let field, let value):
            return "\(field): port \(value) is out of range (0-65535)"
        case .invalidLimit(let field, let value, let min):
            return "\(field): \(value) is below minimum (\(min))"
        case .invalidDuration(let field, let value):
            return "\(field): \(value)s is not a valid duration"
        case .unrepresentableDuration(let field):
            return "\(field) must be a finite duration that the runtime can hold"
        case .invalidHost(let field, let value):
            // A PAC URL with userinfo carries a credential, so its message names the field and the reason
            // and never the value. The save banner and the validation log both show this text; events carry
            // only the `check` code. The Settings field already shows what was typed.
            if field == "routing.pacURL" {
                return "routing.pacURL must not include a username or password."
            }
            return "\(field): '\(value)' is not a valid host"
        case .invalidTunnelRemoteHost(let field, let value):
            // This message reaches log lines, so it names the field path and a reason and never the host: a blank label
            // spells the host into `field`, and a domain-name error can quote a label.
            let message = "\(Self.fieldPath(field)): the remote host is not a host name or IP address, which a proxied tunnel needs for its CONNECT."
            do {
                try DomainNameSyntax.validate(TunnelDefinition.hostNameForValidation(value))
            } catch {
                return "\(message) \(Self.reasonWithoutValue(error))"
            }
            return message
        case .invalidInterceptPattern(let index, let pattern, let reason):
            return "dns.interceptRules[\(index)]: '\(pattern)' does not name a usable "
                 + "resolver domain. \(reason.localizedDescription)"
        case .invalidInterceptIP(let index, let value):
            // Not "is not an IP address": `::1` is one, and telling someone
            // who typed a well-formed address that it is malformed sends them
            // looking for a typo that is not there. The reason is the answer
            // synthesis, so the message says that.
            return "dns.interceptRules[\(index)]: '\(value)' is not a usable intercept target. "
                 + "It must be an IPv4 address — intercept answers are synthesized as A records, "
                 + "so any other value leaves the domain resolving nowhere."
        case .invalidTransparentProxyIP(let value):
            return "dns.transparentProxyIP: '\(value)' is not a usable intercept target. "
                 + "It must be an IPv4 address — it is the address intercept rules answer with, "
                 + "and intercept answers are synthesized as A records."
        case .conflict(let description):
            return description
        case .invalidSystemProxyBypass(let reason):
            return "routing.noProxyHosts: Manual system-proxy bypass settings: \(reason) Routing and PAC proxying remain available."
        case .invalidTrustedNetwork(let index, let reason):
            return "dns.trustedNetworks[\(index)]: this trusted network cannot be used: \(reason)."
        }
    }
}

/// Every duration the runtime converts to its integer units, by config path. This is
/// the one inventory. Validation, the save refusal and the direct consumers ask it,
/// so the set cannot drift between them. Declaration order is the order both
/// validation and the save refuse in. The unit conversions in `DurationUnits` are the
/// mechanism; this type decides which values are asked about.
package enum RuntimeDurationField: CaseIterable, Sendable {
    case stalledConnectionTimeout
    case checkInterval
    case connectionCheckTimeout
    case upstreamResponseTimeout
    case upstreamConnectTimeout
    case directConnectTTL
    case circuitBreakerWindow
    case circuitBaseOpenInterval
    case circuitMaxOpenInterval
    case vpnFlapGrace
    case vpnFlapMinVisible

    package var path: String {
        switch self {
        case .stalledConnectionTimeout: "proxy.stalledConnectionTimeout"
        case .checkInterval: "health.checkInterval"
        case .connectionCheckTimeout: "health.connectionCheckTimeout"
        case .upstreamResponseTimeout: "health.upstreamResponseTimeout"
        case .upstreamConnectTimeout: "health.upstreamConnectTimeout"
        case .directConnectTTL: "health.directConnectTTL"
        case .circuitBreakerWindow: "health.circuitBreakerWindowSeconds"
        case .circuitBaseOpenInterval: "health.circuitBaseOpenIntervalSeconds"
        case .circuitMaxOpenInterval: "health.circuitMaxOpenIntervalSeconds"
        case .vpnFlapGrace: "health.vpnFlapGraceSeconds"
        case .vpnFlapMinVisible: "health.vpnFlapMinVisibleSeconds"
        }
    }

    package func seconds(in config: ProxyConfig) -> TimeInterval {
        switch self {
        case .stalledConnectionTimeout: config.proxy.stalledConnectionTimeout
        case .checkInterval: config.health.checkInterval
        case .connectionCheckTimeout: config.health.connectionCheckTimeout
        case .upstreamResponseTimeout: config.health.upstreamResponseTimeout
        case .upstreamConnectTimeout: config.health.upstreamConnectTimeout
        case .directConnectTTL: config.health.directConnectTTL
        case .circuitBreakerWindow: config.health.circuitBreakerWindowSeconds
        case .circuitBaseOpenInterval: config.health.circuitBaseOpenIntervalSeconds
        case .circuitMaxOpenInterval: config.health.circuitMaxOpenIntervalSeconds
        case .vpnFlapGrace: config.health.vpnFlapGraceSeconds
        case .vpnFlapMinVisible: config.health.vpnFlapMinVisibleSeconds
        }
    }

    /// Whether the runtime holds `seconds` for this field. Every duration needs
    /// its nanosecond integer. `connectionCheckTimeout` is also the direct-connect
    /// budget, which the probe holds in whole milliseconds with an adaptive
    /// ceiling, so it must pass that narrower bound too. This is the one
    /// predicate: validation and the save refusal (through
    /// `firstUnrepresentableDuration`) both ask it.
    package func isRepresentable(_ seconds: TimeInterval) -> Bool {
        guard DurationUnits.nanoseconds(seconds) != nil else { return false }
        switch self {
        case .connectionCheckTimeout:
            // A negative value is a sign error that `validateNonNegative` reports, not a range error.
            return seconds < 0 || DurationUnits.checkedMilliseconds(seconds) != nil
        default:
            return true
        }
    }
}

/// A config duration refused at a runtime entry because the runtime cannot hold it. One
/// value serves every entry: the structured event is the record, and any log line is
/// derived from it. It names the scope and the field, never the value.
package struct RuntimeDurationRefusal: Error, LocalizedError, Sendable {
    package enum Scope: String, Sendable {
        case healthCheck = "health_check"
        case tunnels
        case pmTunnel = "pm_tunnel"
    }

    package let scope: Scope
    package let field: RuntimeDurationField

    package init(scope: Scope, field: RuntimeDurationField) {
        self.scope = scope
        self.field = field
    }

    package var errorDescription: String? {
        "\(field.path) is not a duration the runtime can hold. Correct it and retry; nothing was started on it."
    }

    /// `config.duration_refused`. Its detail names the scope and the field.
    package var event: RuntimeEvent {
        RuntimeEvent(kind: .config, event: "config.duration_refused", detail: "scope=\(scope.rawValue) field=\(field.path)")
    }

    /// For a headless entry with no event log: the event as one canonical NDJSON line on
    /// stderr, then its log line. The same shape as `ConfigurationLoadError.report`.
    package func report(to logger: any LogSink) {
        let event = self.event
        do {
            let data = try CanonicalJSON.encoder().encode(event)
            FileHandle.standardError.write(data + Data([0x0a]))
        } catch {
            logger.log(.error, "Could not encode duration refusal event: \(error.localizedDescription)", category: .general)
        }
        logger.log(.error, event.detail ?? event.event, category: .general)
    }
}

extension ProxyConfig {
    /// The first duration among `fields` the runtime cannot hold, or nil. It stops
    /// at the first hit and builds no failure list, so a consumer that tests one
    /// duration pays for one check.
    package func firstUnrepresentableDuration<Fields: Sequence>(among fields: Fields) -> RuntimeDurationField?
        where Fields.Element == RuntimeDurationField
    {
        fields.first(where: { !$0.isRepresentable($0.seconds(in: self)) })
    }

    /// The first duration in the whole inventory the runtime cannot hold, or nil.
    package func firstUnrepresentableDuration() -> RuntimeDurationField? {
        firstUnrepresentableDuration(among: RuntimeDurationField.allCases)
    }

    /// The validation errors that `ConfigValidationError.blocksProxyStart` classifies as
    /// stopping a proxy start, in validation order. The predicate is the authority; this
    /// property is a convenience over it. Some callers still filter `validate()` with the
    /// same predicate directly.
    package var startBlockingProblems: [ConfigValidationError] {
        validate().filter(\.blocksProxyStart)
    }
}

extension TunnelDefinition {
    /// Listener ownership and health both use the enabled row's ID. Keep the
    /// original positions so a disabled row cannot shift the repair message.
    package static func identityConflict(in definitions: [TunnelDefinition]) -> String? {
        guard definitions.count <= DomainResourceLimits.tunnelDefinitions else {
            return "Keep at most \(DomainResourceLimits.tunnelDefinitions) tunnel definitions."
        }
        var firstRow: [UUID: Int] = [:]
        for (index, row) in definitions.enumerated() where row.enabled {
            if let first = firstRow[row.id] {
                return "Enabled tunnel rows \(first + 1) and \(index + 1) share an ID. "
                    + "Disable one or recreate it with a new ID so each listener has its own health status."
            }
            firstRow[row.id] = index
        }
        return nil
    }
}

extension ProxyConfig {
    /// Where the DNS forwarder listens, whatever the proxy's listen host:
    /// the address the `/etc/resolver` files and the helper's port-53 relay
    /// name. Following the listen host bound it on `127.0.0.2` or `::1`
    /// while every client of it asked `127.0.0.1`.
    package static let dnsForwarderHost = "127.0.0.1"

    /// Resolve only IP literals here. Pin the compatibility name `localhost`
    /// instead of trusting ambient DNS or /etc/hosts for listener security.
    package static func loopbackBindHost(_ host: String) -> String? {
        if host.caseInsensitiveCompare("localhost") == .orderedSame { return "127.0.0.1" }
        let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard let address = try? SocketAddress(ipAddress: literal, port: 0), let ip = address.ipAddress else { return nil }
        if ip == "::1" || (IPAddressSyntax.isIPv4(ip) && ip.split(separator: ".").first == "127") {
            return ip
        }
        return nil
    }

    package func validate() -> [ConfigValidationError] {
        var errors: [ConfigValidationError] = []

        validatePort("proxy.port", proxy.port, into: &errors)
        validatePort("proxy.socksPort", proxy.socksPort, into: &errors)
        validatePort("dns.forwarderPort", dns.forwarderPort, into: &errors)
        validatePort("dns.transparentProxyPort", dns.transparentProxyPort, into: &errors)
        validatePort("routing.localPACPort", routing.localPACPort, into: &errors)
        validateMinimum("routing.pacUsableRouteLimit", routing.pacUsableRouteLimit, min: 1, into: &errors)
        if routing.pacUsableRouteLimit > Self.maximumPACUsableRouteLimit {
            errors.append(.conflict(description: "routing.pacUsableRouteLimit must be at most \(Self.maximumPACUsableRouteLimit)"))
        }

        validateMinimum("proxy.maxConnections", proxy.maxConnections, min: 1, into: &errors)
        validateMinimum("proxy.inboundConnectionMaxLimit", proxy.inboundConnectionMaxLimit, min: 1, into: &errors)
        validateMinimum("proxy.inboundConnectionWarnThreshold", proxy.inboundConnectionWarnThreshold, min: 1, into: &errors)
        // `LocalProxyServer` rejects a connection past the max limit before
        // it compares the count against the warn threshold, so a threshold
        // at or above the limit is a warning that can never fire.
        if proxy.inboundConnectionWarnThreshold >= proxy.inboundConnectionMaxLimit {
            errors.append(.conflict(description: "proxy.inboundConnectionWarnThreshold (\(proxy.inboundConnectionWarnThreshold)) must be below proxy.inboundConnectionMaxLimit (\(proxy.inboundConnectionMaxLimit)); connections past the limit are rejected before the threshold is checked, so the warning would never fire"))
        }
        validateMinimum("proxy.maxBufferedBodyBytes", proxy.maxBufferedBodyBytes, min: 1, into: &errors)
        validateMinimum("proxy.maxSpooledBodyBytes", proxy.maxSpooledBodyBytes, min: proxy.maxBufferedBodyBytes, into: &errors)
        validateMinimum("auth.pendingHandshakeGlobalLimit", auth.pendingHandshakeGlobalLimit, min: 1, into: &errors)
        validateMinimum("auth.pendingHandshakesPerSource", auth.pendingHandshakesPerSource, min: 1, into: &errors)
        validateMinimum("tunnels.maxSessions", tunnels.maxSessions, min: 1, into: &errors)
        validateMinimum("tunnels.maxSessionsPerTunnel", tunnels.maxSessionsPerTunnel, min: 1, into: &errors)

        // Validate fields that the kernel turns into
        // `precondition` checks downstream (`UpstreamCircuitBreaker`,
        // `FileConnectionAuditSink`). Per AGENTS.md "validate at the
        // boundary, trust inside" — daemon must not crash on bad config.
        validateMinimum("health.circuitFailureThreshold", health.circuitFailureThreshold, min: 1, into: &errors)
        validateMinimum("logging.auditLogMaxBytes", logging.auditLogMaxBytes, min: 1, into: &errors)

        validateNonNegative(.stalledConnectionTimeout, into: &errors)
        validateNonNegative(.checkInterval, into: &errors)
        validateNonNegative(.connectionCheckTimeout, into: &errors)
        validateNonNegative(.upstreamResponseTimeout, into: &errors)
        validateBounded(.upstreamConnectTimeout, max: HealthSection.maximumUpstreamConnectTimeout, into: &errors)
        validateNonNegative(.directConnectTTL, into: &errors)
        // Non-negative, not positive: 0 is the documented "no window" value
        // (`UpstreamCircuitBreaker` treats `windowSeconds <= 0` as the guard
        // being off), and the tests that pin the legacy burst-trip behaviour
        // rely on it.
        validateNonNegative(.circuitBreakerWindow, into: &errors)
        validatePositive(.circuitBaseOpenInterval, into: &errors)
        validatePositive(.circuitMaxOpenInterval, into: &errors)
        if health.circuitMaxOpenIntervalSeconds < health.circuitBaseOpenIntervalSeconds {
            errors.append(.conflict(description: "health.circuitMaxOpenIntervalSeconds (\(health.circuitMaxOpenIntervalSeconds)s) must be ≥ health.circuitBaseOpenIntervalSeconds (\(health.circuitBaseOpenIntervalSeconds)s)"))
        }
        validateNonNegative(.vpnFlapGrace, into: &errors)
        // `vpnFlapMinVisibleSeconds` documents its range as 0...30 (0 disables the debounce).
        validateBounded(.vpnFlapMinVisible, max: 30, into: &errors)

        if !Self.isSafeHostToken(proxy.host, allowWildcard: false) {
            errors.append(.invalidHost(field: "proxy.host", value: proxy.host))
        }
        if !proxy.gatewayMode && Self.loopbackBindHost(proxy.host) == nil {
            errors.append(.conflict(description: "proxy.host \(proxy.host) requires gatewayMode so ClientIPFilter/allowedClients are active"))
        }
        if dns.forwarderEnabled && Self.loopbackBindHost(proxy.host) == nil {
            errors.append(.conflict(description: "dns.forwarderEnabled requires a loopback proxy.host because DNS has no client allowlist"))
        }
        for (i, host) in routing.noProxyHosts.enumerated() where !Self.isSafeHostToken(host, allowWildcard: true) {
            errors.append(.invalidHost(field: "routing.noProxyHosts[\(i)]", value: host))
        }
        if let problem = ProxyBypassSyntax.validationProblem(routing.noProxyHosts) {
            errors.append(.invalidSystemProxyBypass(reason: problem))
        }
        for (i, host) in routing.forceProxyHosts.enumerated() where !Self.isSafeHostToken(host, allowWildcard: true) {
            errors.append(.invalidHost(field: "routing.forceProxyHosts[\(i)]", value: host))
        }
        if !routing.pacURL.isEmpty, Self.urlContainsUserInfo(routing.pacURL) {
            errors.append(.invalidHost(field: "routing.pacURL", value: routing.pacURL))
        }

        validateInterceptRules(into: &errors)
        for (i, network) in dns.trustedNetworks.enumerated() {
            if let problem = network.problem {
                errors.append(.invalidTrustedNetwork(index: i, reason: problem))
            }
        }

        for (i, upstream) in upstreams.enumerated() {
            validatePort("upstreams[\(i)].port", upstream.port, into: &errors)
        }

        if let conflict = TunnelDefinition.identityConflict(in: tunnels.definitions) {
            errors.append(.conflict(description: conflict))
        }
        for (i, tunnel) in tunnels.definitions.enumerated() {
            let label = tunnel.effectiveLabel
            validatePort("tunnels.definitions[\(i)](\(label)).localPort", tunnel.localPort, into: &errors)
            validatePort("tunnels.definitions[\(i)](\(label)).remotePort", tunnel.remotePort, into: &errors)
            if tunnel.proxiedRemoteHostIsNotAHost {
                errors.append(.invalidTunnelRemoteHost(field: "tunnels.definitions[\(i)](\(label)).remoteHost", value: tunnel.remoteHost))
            }
        }

        if proxy.socksEnabled && proxy.socksPort == proxy.port && proxy.port != 0 {
            errors.append(.conflict(description: "SOCKS port (\(proxy.socksPort)) conflicts with proxy port (\(proxy.port))"))
        }

        // Local PAC port must not collide with any other bound port when the
        // local PAC server is enabled. An idle port is harmless (nothing binds
        // it), so we only enforce uniqueness under `localPACEnabled = true` —
        // users with the feature off don't get spurious errors for their
        // default `63145` sitting next to a third-party service.
        if routing.localPACEnabled {
            let pacPort = routing.localPACPort
            if pacPort != 0 && pacPort == proxy.port {
                errors.append(.conflict(description: "Local PAC port (\(pacPort)) conflicts with proxy port (\(proxy.port))"))
            }
            if proxy.socksEnabled && pacPort != 0 && pacPort == proxy.socksPort {
                errors.append(.conflict(description: "Local PAC port (\(pacPort)) conflicts with SOCKS port (\(proxy.socksPort))"))
            }
            if dns.forwarderEnabled && pacPort != 0 && pacPort == dns.forwarderPort {
                errors.append(.conflict(description: "Local PAC port (\(pacPort)) conflicts with DNS forwarder port (\(dns.forwarderPort))"))
            }
            if dns.transparentProxyEnabled && pacPort != 0 && pacPort == dns.transparentProxyPort {
                errors.append(.conflict(description: "Local PAC port (\(pacPort)) conflicts with transparent proxy port (\(dns.transparentProxyPort))"))
            }
            for tunnel in tunnels.definitions where tunnel.enabled {
                if pacPort != 0 && pacPort == tunnel.localPort {
                    errors.append(.conflict(description: "Local PAC port (\(pacPort)) conflicts with tunnel \(tunnel.effectiveLabel) localPort (\(tunnel.localPort))"))
                }
            }
        }

        return errors
    }

    /// Intercept rules, checked here so a bad one never reaches the privileged
    /// path.
    ///
    /// `DNSManager.applyInterceptFiles` validates the whole derived set before
    /// writing any of it, and that fail-fast is right — a half-applied intercept
    /// set is worse than none, since the files it did write outlive the process
    /// and blackhole their domains. The defect (#68) was that a bad pattern got
    /// that far at all: nothing upstream looked at it, so ONE unusable rule
    /// silently disabled intercept files for **every** rule.
    ///
    /// Two things this deliberately does:
    ///
    /// - It validates the **derived** domain (`resolverDomain`), not the
    ///   pattern. `/etc/resolver/<derived>` is the string that reaches the
    ///   filesystem and `networksetup`; the pattern's leading `*` is notation
    ///   that never gets there.
    /// - It validates **every** rule, enabled or not. The cleanup path derives
    ///   its set from all of them (`forCleanup: true`) — by teardown time the
    ///   enable flags have typically already flipped false — so a disabled rule
    ///   with an unusable pattern can still break a teardown.
    ///
    /// An **empty pattern** is not yet configured, and is skipped. It is the
    /// state of a row the user has just added and not yet typed into, which the
    /// Settings field already declines to flag and which the runtime already
    /// treats as inert (`DNSManager.getInterceptDomains` filters empty derived
    /// domains). Calling it an error made all three disagree, and left the user
    /// clearing a field, seeing a clean row, and being told on save that the
    /// config was broken.
    ///
    /// A **non-empty** pattern that derives to an empty domain — a bare `*`, or
    /// `*.` — stays an error, and the distinction is the whole point. That is
    /// someone who meant something by what they typed and got a rule naming the
    /// `/etc/resolver` directory itself; there is no half-finished row to be
    /// generous about.
    private func validateInterceptRules(into errors: inout [ConfigValidationError]) {
        // Only while the feature is on. Unlike the rules below, this value has
        // no teardown role — nothing derives a file name from it — so when the
        // feature is off it is unused, and its field is hidden. An error about
        // a hidden field is the shape #72's review flagged for the rules.
        if dns.transparentProxyEnabled, !IPAddressSyntax.isIPv4(dns.transparentProxyIP) {
            errors.append(.invalidTransparentProxyIP(value: dns.transparentProxyIP))
        }
        for (i, rule) in dnsInterceptRules.enumerated() {
            if !rule.pattern.isEmpty {
                do {
                    try DomainNameSyntax.validate(rule.resolverDomain)
                } catch {
                    errors.append(
                        .invalidInterceptPattern(index: i, pattern: rule.pattern, reason: error)
                    )
                }
            }
            // IPv4 only, and not as a simplification. `DNSWireFormat`
            // `.synthesizeDirectResponse` is the code that turns this value
            // into an answer: it replies NODATA to AAAA and builds an A record
            // from four dot-separated octets for everything else, so an IPv6
            // target makes it return nil and `LocalDNSForwarder` answer
            // SERVFAIL. The domain then resolves in neither family — the exact
            // blackhole an intercept rule is supposed to prevent.
            if !IPAddressSyntax.isIPv4(rule.interceptIP) {
                errors.append(.invalidInterceptIP(index: i, value: rule.interceptIP))
            }
        }
    }

    private func validatePort(_ field: String, _ value: Int, into errors: inout [ConfigValidationError]) {
        if !(0...65535).contains(value) {
            errors.append(.invalidPort(field: field, value: value))
        }
    }

    private func validateMinimum(_ field: String, _ value: Int, min: Int, into errors: inout [ConfigValidationError]) {
        if value < min {
            errors.append(.invalidLimit(field: field, value: value, min: min))
        }
    }

    /// Records `unrepresentableDuration` and returns false for NaN, an infinity,
    /// or a finite value the field's runtime range cannot hold. Every duration
    /// check below runs this first, so no comparison sees a NaN (which is false
    /// against every bound) and no consumer converts an out-of-range value.
    private func isRepresentableDuration(_ field: RuntimeDurationField, into errors: inout [ConfigValidationError]) -> Bool {
        guard field.isRepresentable(field.seconds(in: self)) else {
            errors.append(.unrepresentableDuration(field: field.path))
            return false
        }
        return true
    }

    private func validateNonNegative(_ field: RuntimeDurationField, into errors: inout [ConfigValidationError]) {
        guard isRepresentableDuration(field, into: &errors) else { return }
        let value = field.seconds(in: self)
        if value < 0 {
            errors.append(.invalidDuration(field: field.path, value: value))
        }
    }

    /// Non-negative and at most `max`. Use for durations with a documented
    /// upper bound, and for durations the kernel converts to integer
    /// milliseconds, which must stay inside the range of the conversion. A finite
    /// value past `max` is the bound's refusal (`invalidDuration`), not an
    /// unrepresentable one; only a NaN or an infinity is unrepresentable here.
    private func validateBounded(_ field: RuntimeDurationField, max: TimeInterval, into errors: inout [ConfigValidationError]) {
        let value = field.seconds(in: self)
        guard value.isFinite else {
            errors.append(.unrepresentableDuration(field: field.path))
            return
        }
        if !(value >= 0 && value <= max) {
            errors.append(.invalidDuration(field: field.path, value: value))
        }
    }

    /// Strictly positive (`> 0`). Use for durations the kernel hard-asserts
    /// must be positive (e.g. circuit-breaker open intervals — a zero
    /// interval would let a tripped breaker re-probe immediately, defeating
    /// the backoff).
    private func validatePositive(_ field: RuntimeDurationField, into errors: inout [ConfigValidationError]) {
        guard isRepresentableDuration(field, into: &errors) else { return }
        let value = field.seconds(in: self)
        if value <= 0 {
            errors.append(.invalidDuration(field: field.path, value: value))
        }
    }

    /// Deliberately *not* `DomainNameSyntax`, and not a domain grammar at all.
    ///
    /// The values this guards — `proxy.host`, `routing.noProxyHosts`,
    /// `routing.forceProxyHosts` — are host *tokens*, and the shipped defaults
    /// alone include `[::1]`, `169.254/16`, `.example.com` and `*.local`. None
    /// of those is a domain name; a bracketed IPv6 literal, a CIDR prefix, a
    /// leading-dot suffix and a wildcard pattern are four different notations
    /// that happen to share a field. Forcing them onto the domain grammar would
    /// reject this product's own out-of-the-box config.
    ///
    /// So this stays a character-class check whose job is narrower: keep shell
    /// metacharacters, whitespace and control bytes out of values that reach
    /// `networksetup` as argv. `_` is in the set here for the same reason
    /// `DomainNameSyntax` allows it.
    private static func isSafeHostToken(_ value: String, allowWildcard: Bool) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 253 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_[]:")
            .union(allowWildcard ? CharacterSet(charactersIn: "*") : CharacterSet())
        return trimmed.unicodeScalars.allSatisfy { scalar in
            allowed.contains(scalar)
        }
    }

    private static func urlContainsUserInfo(_ value: String) -> Bool {
        guard let components = URLComponents(string: value) else { return false }
        return components.user != nil || components.password != nil
    }
}
