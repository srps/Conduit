// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel
import ConduitShared

// Maps the kernel's configuration to the private request values and back (decisions 0018
// and 0019). The mapping is explicit and field by field, from the real stored sections. It
// does not round-trip the legacy flat JSON, because that JSON truncates fractional seconds
// (`connectionCheckTimeoutMS`, `directConnectTTLMinutes`). Every duration here is the
// canonical seconds stored in `health`.
//
// This boundary checks format, not eligibility. It refuses only what the wire cannot carry or an
// approved ceiling forbids: a resource ceiling, a frame past the cap, and the codec's own checks
// (a non-finite number, a value that is not its wire type). It does not run `ProxyConfig.validate()`, so a
// semantically invalid draft maps and round-trips. Schema-two staging decides what may be stored
// (`ProxyConfigPersistence.stagedFileData`), and `startBlockingProblems` decides what may run
// (`docs/design-runtime-store-workflow.md`). A mapped value is a draft, not authority to run.

/// Failures of the mapping. Each case is fixed text or a bounded summary. None carries a value,
/// a URL or a token.
package enum PrivateConfigurationBridgeError: Error, Sendable, Equatable {
    /// The encoded frame is larger than the cap. Escapes can make approved values exceed it.
    case tooLarge
    /// A value crosses an approved resource ceiling (decision 0021). It names the field and the ceiling,
    /// never the value. This is refused before any value is mapped.
    case resourceLimit(DomainResourceViolation)
}

package enum PrivateConfigurationBridge {
    /// Builds the request for one update. Its `launchAtLogin` is not carried; the host keeps the
    /// stored value. The baselines and intents are the caller's observed preconditions, carried as
    /// they are: a baseline in the wrong slot is the request's own `invalidValue`.
    package static func makeRequest(
        config: ProxyConfig,
        platform: PlatformIntegrationConfig,
        requestID: ControlRequestID,
        incarnation: ControlHostIncarnation,
        budget: ControlWireBudget,
        runtimeBaseline: PrivateBaseline,
        platformBaseline: PrivateBaseline,
        modules: PrivateModuleSlots<PrivateModuleIntent>
    ) throws -> PrivateConfigurationRequest {
        // The approved ceilings run before any value is mapped.
        if let violation = config.resourceViolation() {
            throw PrivateConfigurationBridgeError.resourceLimit(violation)
        }
        let request = try PrivateConfigurationRequest(
            requestID: requestID,
            incarnation: incarnation,
            budget: budget,
            runtimeBaseline: runtimeBaseline,
            platformBaseline: platformBaseline,
            modules: modules,
            runtime: runtimeValues(config),
            platform: platformValues(platform)
        )
        // Escapes can make an approved value larger in the frame than its decoded size, so the exact count
        // runs on the mapped request before anything is encoded.
        try requireFrame(request)
        return request
    }

    /// Rebuilds the config and platform values from a decoded request. `localLaunchAtLogin` is this
    /// machine's own login-item state. It is an explicit input, so applying a transfer never resets it
    /// to a default. The result is a draft: it is not validated here, so a semantically invalid value
    /// comes back as it was sent. Whether it may be stored or run is decided downstream (see the header).
    package static func makeValues(
        from request: PrivateConfigurationRequest,
        localLaunchAtLogin: Bool
    ) throws -> (config: ProxyConfig, platform: PlatformIntegrationConfig) {
        // A decoded request was framed, so it is within the cap already. A request built in memory
        // was not, so its resource ceilings and exact body count are taken first. The count writes nothing
        // and copies nothing, and it refuses an unrepresentable value the same way the encoder does.
        try requireFrame(request)
        return (proxyConfig(request.runtime), platformConfig(request.platform, launchAtLogin: localLaunchAtLogin))
    }

    /// Builds one preferences update under the exact preferences baseline the caller observed. The approved ceiling runs before
    /// the value is mapped, and the mapped request then takes the codec's exact count, as `makeRequest` does.
    package static func makePreferencesRequest(
        preferences: AppPreferences,
        requestID: ControlRequestID,
        incarnation: ControlHostIncarnation,
        budget: ControlWireBudget,
        preferencesBaseline: PrivateBaseline
    ) throws -> PrivatePreferencesRequest {
        if let violation = DomainResourceCheck.text(preferences.preferredBrowserTestURL, .browserTestURL) {
            throw PrivateConfigurationBridgeError.resourceLimit(violation)
        }
        let request = try PrivatePreferencesRequest(
            requestID: requestID, incarnation: incarnation, budget: budget,
            preferencesBaseline: preferencesBaseline, preferences: preferencesValues(preferences)
        )
        try requireFrame { try PrivateConfigurationEncoder.measureBody(request) }
        return request
    }

    /// Rebuilds the preferences of a decoded request. Like `makeValues(from:)`, a request built in memory takes the format check
    /// first, and nothing is validated beyond what the wire carries.
    package static func makePreferences(from request: PrivatePreferencesRequest) throws -> AppPreferences {
        try requireFrame { try PrivateConfigurationEncoder.measureBody(request) }
        return appPreferences(request.preferences)
    }

    /// Builds the observation the host answers a read with, from the values, baselines and lifecycle state it captured in
    /// one owner turn. `launchAtLogin` comes from the stored platform value. The approved ceilings run before any value is
    /// mapped, and the mapped observation then passes the codec's format preflight (`requireObservation`). There is no
    /// frame here: the caller puts the observation in a reply with the real request ID and host incarnation, and the reply
    /// encoder owns the complete frame's exact count and the reply cap.
    package static func makeObservation(
        config: ProxyConfig,
        platform: PlatformIntegrationConfig,
        preferences: AppPreferences,
        terminal: Bool,
        components: PrivateComponentSlots<PrivateComponentState>,
        modules: PrivateModuleSlots<PrivateModuleState>
    ) throws -> PrivateEditorObservation {
        if let violation = config.resourceViolation()
            ?? DomainResourceCheck.text(preferences.preferredBrowserTestURL, .browserTestURL)
        {
            throw PrivateConfigurationBridgeError.resourceLimit(violation)
        }
        let observation = try PrivateEditorObservation(
            terminal: terminal,
            runtime: runtimeValues(config),
            platform: platformValues(platform),
            preferences: preferencesValues(preferences),
            launchAtLogin: platform.launchAtLogin,
            components: components,
            modules: modules
        )
        try requireObservation(observation)
        return observation
    }

    /// Rebuilds the values an observation carries, with the stored `launchAtLogin`. A decoded observation was framed and
    /// scanned; one built in memory was not, so the format preflight runs first, as `makeValues(from:)` does for a
    /// request. Like that path, this checks format, not eligibility: a start-blocking repair draft maps unchanged.
    package static func makeValues(
        from observation: PrivateEditorObservation
    ) throws -> (config: ProxyConfig, platform: PlatformIntegrationConfig, preferences: AppPreferences) {
        try requireObservation(observation)
        return (
            proxyConfig(observation.runtime),
            platformConfig(observation.platform, launchAtLogin: observation.launchAtLogin),
            appPreferences(observation.preferences)
        )
    }

    /// The codec's format preflight of an observation, with errors mapped as `requireFrame` maps them: a ceiling is
    /// `resourceLimit`, an observation past the reply body limit is `tooLarge`, and an unrepresentable value stays the
    /// codec's `invalidValue`. It counts the observation alone, with no envelope; the complete reply's cap is the reply
    /// encoder's check.
    private static func requireObservation(_ observation: PrivateEditorObservation) throws {
        do {
            _ = try PrivateConfigurationEncoder.measureObservation(observation)
        } catch PrivateConfigurationWireError.frameTooLarge {
            throw PrivateConfigurationBridgeError.tooLarge
        } catch PrivateConfigurationWireError.resourceLimitExceeded(let violation) {
            throw PrivateConfigurationBridgeError.resourceLimit(violation)
        }
    }

    /// The codec's exact count of a mapped request. It also runs the approved ceilings on the request, so a
    /// request that bypassed the kernel check is refused here too. A frame past the cap is `tooLarge`.
    private static func requireFrame(_ request: PrivateConfigurationRequest) throws {
        try requireFrame { try PrivateConfigurationEncoder.measureBody(request) }
    }

    /// One exact count, with the codec's refusals mapped to the bridge's.
    private static func requireFrame(_ measure: () throws -> Int) throws {
        do {
            _ = try measure()
        } catch PrivateConfigurationWireError.frameTooLarge {
            throw PrivateConfigurationBridgeError.tooLarge
        } catch PrivateConfigurationWireError.resourceLimitExceeded(let violation) {
            throw PrivateConfigurationBridgeError.resourceLimit(violation)
        }
    }

    // MARK: - Kernel to values

    private static func runtimeValues(_ config: ProxyConfig) -> PrivateRuntimeConfiguration {
        let proxy = config.proxy
        let auth = config.auth
        let routing = config.routing
        let dns = config.dns
        let tunnels = config.tunnels
        let health = config.health
        let logging = config.logging
        return PrivateRuntimeConfiguration(
            profileName: config.profileName,
            proxy: PrivateProxySettings(
                host: proxy.host, port: proxy.port, socksEnabled: proxy.socksEnabled,
                socksPort: proxy.socksPort, gatewayMode: proxy.gatewayMode,
                allowedClients: proxy.allowedClients, maxConnections: proxy.maxConnections,
                stalledConnectionTimeoutSeconds: proxy.stalledConnectionTimeout,
                maxBufferedBodyBytes: proxy.maxBufferedBodyBytes,
                maxSpooledBodyBytes: proxy.maxSpooledBodyBytes,
                inboundConnectionWarnThreshold: proxy.inboundConnectionWarnThreshold,
                inboundConnectionMaxLimit: proxy.inboundConnectionMaxLimit,
                strictMode: proxy.strictMode
            ),
            auth: PrivateAuthSettings(
                mode: authenticationMode(auth.mode), username: auth.username, domain: auth.domain,
                workstation: auth.workstation, pendingHandshakeGlobalLimit: auth.pendingHandshakeGlobalLimit,
                pendingHandshakesPerSource: auth.pendingHandshakesPerSource
            ),
            upstreams: config.upstreams.map { upstream in
                PrivateUpstreamSettings(
                    id: ControlUpstreamID(rawValue: upstream.id), name: upstream.name, host: upstream.host,
                    port: upstream.port, enabled: upstream.enabled, priority: upstream.priority
                )
            },
            routing: PrivateRoutingSettings(
                pacURL: PrivateURLValue(routing.pacURL), localPACEnabled: routing.localPACEnabled,
                localPACPort: routing.localPACPort, pacRoutingEnabled: routing.pacRoutingEnabled,
                pacUsableRouteLimit: routing.pacUsableRouteLimit, noProxyHosts: routing.noProxyHosts,
                forceProxyHosts: routing.forceProxyHosts
            ),
            dns: PrivateDNSSettings(
                forwarderEnabled: dns.forwarderEnabled, forwarderPort: dns.forwarderPort,
                dohProviders: dns.dohProviders.map { PrivateURLValue($0) },
                entries: dns.entries.map { entry in
                    PrivateDNSEntrySettings(
                        id: PrivateDNSEntryID(rawValue: entry.id), domain: entry.domain,
                        servers: entry.servers, enabled: entry.enabled
                    )
                },
                interceptRules: dns.interceptRules.map { rule in
                    PrivateInterceptRuleSettings(
                        id: PrivateInterceptRuleID(rawValue: rule.id), pattern: rule.pattern,
                        interceptIP: rule.interceptIP, enabled: rule.enabled
                    )
                },
                transparentProxyEnabled: dns.transparentProxyEnabled,
                transparentProxyIP: dns.transparentProxyIP,
                transparentProxyPort: dns.transparentProxyPort,
                followVPNResolvers: dns.followVPNResolvers,
                trustedNetworks: dns.trustedNetworks.map { network in
                    PrivateTrustedNetworkSettings(
                        id: PrivateTrustedNetworkID(rawValue: network.id), name: network.name, enabled: network.enabled,
                        dnsServers: network.dnsServers, domains: network.domains,
                        httpsProbe: network.httpsProbe.map {
                            PrivateTrustedNetworkProbeSettings(host: $0.host, port: $0.port, certificateSHA256: $0.certificateSHA256)
                        }
                    )
                },
                importCiscoTrustedNetworks: dns.importCiscoTrustedNetworks,
                trustedNetworkDNSFirstAfterWake: dns.trustedNetworkDNSFirstAfterWake,
                dismissedNetworks: dns.dismissedNetworks.map {
                    PrivateDismissedNetworkSettings(servers: $0.servers, domains: $0.domains)
                }
            ),
            tunnels: PrivateTunnelSettings(
                definitions: tunnels.definitions.map { definition in
                    PrivateTunnelDefinitionSettings(
                        id: ControlTunnelID(rawValue: definition.id), localPort: definition.localPort,
                        remoteHost: definition.remoteHost, remotePort: definition.remotePort,
                        enabled: definition.enabled, proxied: definition.proxied, label: definition.label,
                        preset: definition.preset.map(tunnelPreset)
                    )
                },
                maxSessions: tunnels.maxSessions,
                maxSessionsPerTunnel: tunnels.maxSessionsPerTunnel
            ),
            health: PrivateHealthSettings(
                checkURL: PrivateURLValue(health.checkURL),
                checkIntervalSeconds: health.checkInterval,
                connectionCheckTimeoutSeconds: health.connectionCheckTimeout,
                upstreamResponseTimeoutSeconds: health.upstreamResponseTimeout,
                upstreamConnectTimeoutSeconds: health.upstreamConnectTimeout,
                directConnectTTLSeconds: health.directConnectTTL,
                circuitBreakerWindowSeconds: health.circuitBreakerWindowSeconds,
                circuitFailureThreshold: health.circuitFailureThreshold,
                circuitBaseOpenIntervalSeconds: health.circuitBaseOpenIntervalSeconds,
                circuitMaxOpenIntervalSeconds: health.circuitMaxOpenIntervalSeconds,
                vpnFlapGraceSeconds: health.vpnFlapGraceSeconds,
                vpnFlapMinVisibleSeconds: health.vpnFlapMinVisibleSeconds
            ),
            logging: PrivateLoggingSettings(
                verbose: logging.verbose, auditLogEnabled: logging.auditLogEnabled,
                auditLogMaxBytes: logging.auditLogMaxBytes, auditLogPath: logging.auditLogPath
            )
        )
    }

    private static func platformValues(_ platform: PlatformIntegrationConfig) -> PrivatePlatformConfiguration {
        PrivatePlatformConfiguration(
            manageSystemProxy: platform.manageSystemProxy,
            manageEnvironmentVariables: platform.manageEnvironmentVariables,
            manageDNSResolvers: platform.manageDNSResolvers,
            manageSystemDNS: platform.manageSystemDNS,
            systemProxyMode: systemProxyMode(platform.systemProxyMode)
        )
    }

    private static func preferencesValues(_ preferences: AppPreferences) -> PrivatePreferences {
        PrivatePreferences(
            showMenuBarIcon: preferences.showMenuBarIcon,
            floatingWindowEnabled: preferences.floatingWindowEnabled,
            globalShortcutEnabled: preferences.globalShortcutEnabled,
            preferredBrowserTestURL: PrivateURLValue(preferences.preferredBrowserTestURL),
            fileLoggingEnabled: preferences.fileLoggingEnabled,
            automaticUpdateChecks: preferences.automaticUpdateChecks
        )
    }

    // MARK: - Values to kernel

    private static func proxyConfig(_ runtime: PrivateRuntimeConfiguration) -> ProxyConfig {
        let proxy = runtime.proxy
        let auth = runtime.auth
        let routing = runtime.routing
        let dns = runtime.dns
        let tunnels = runtime.tunnels
        let health = runtime.health
        let logging = runtime.logging
        return ProxyConfig(
            schemaVersion: ProxyConfig.currentSchemaVersion,
            profileName: runtime.profileName,
            proxy: ProxySection(
                host: proxy.host, port: proxy.port, socksEnabled: proxy.socksEnabled,
                socksPort: proxy.socksPort, gatewayMode: proxy.gatewayMode,
                allowedClients: proxy.allowedClients, maxConnections: proxy.maxConnections,
                stalledConnectionTimeout: proxy.stalledConnectionTimeoutSeconds,
                maxBufferedBodyBytes: proxy.maxBufferedBodyBytes,
                maxSpooledBodyBytes: proxy.maxSpooledBodyBytes,
                inboundConnectionWarnThreshold: proxy.inboundConnectionWarnThreshold,
                inboundConnectionMaxLimit: proxy.inboundConnectionMaxLimit,
                strictMode: proxy.strictMode
            ),
            auth: AuthSection(
                mode: kernelAuthenticationMode(auth.mode), username: auth.username, domain: auth.domain,
                workstation: auth.workstation, pendingHandshakeGlobalLimit: auth.pendingHandshakeGlobalLimit,
                pendingHandshakesPerSource: auth.pendingHandshakesPerSource
            ),
            upstreams: runtime.upstreams.map { upstream in
                UpstreamProxy(
                    id: upstream.id.rawValue, name: upstream.name, host: upstream.host,
                    port: upstream.port, enabled: upstream.enabled, priority: upstream.priority
                )
            },
            routing: RoutingSection(
                pacURL: routing.pacURL.text, localPACEnabled: routing.localPACEnabled,
                localPACPort: routing.localPACPort, pacRoutingEnabled: routing.pacRoutingEnabled,
                pacUsableRouteLimit: routing.pacUsableRouteLimit, noProxyHosts: routing.noProxyHosts,
                forceProxyHosts: routing.forceProxyHosts
            ),
            dns: DNSSection(
                forwarderEnabled: dns.forwarderEnabled, forwarderPort: dns.forwarderPort,
                dohProviders: dns.dohProviders.map(\.text),
                entries: dns.entries.map { entry in
                    DomainDNSEntry(id: entry.id.rawValue, domain: entry.domain, servers: entry.servers, enabled: entry.enabled)
                },
                interceptRules: dns.interceptRules.map { rule in
                    DNSInterceptRule(
                        id: rule.id.rawValue, pattern: rule.pattern, interceptIP: rule.interceptIP,
                        enabled: rule.enabled
                    )
                },
                transparentProxyEnabled: dns.transparentProxyEnabled,
                transparentProxyIP: dns.transparentProxyIP,
                transparentProxyPort: dns.transparentProxyPort,
                followVPNResolvers: dns.followVPNResolvers,
                trustedNetworks: dns.trustedNetworks.map { network in
                    TrustedNetwork(
                        id: network.id.rawValue, name: network.name, enabled: network.enabled,
                        dnsServers: network.dnsServers, domains: network.domains,
                        httpsProbe: network.httpsProbe.map {
                            TrustedNetworkProbe(host: $0.host, port: $0.port, certificateSHA256: $0.certificateSHA256)
                        }
                    )
                },
                importCiscoTrustedNetworks: dns.importCiscoTrustedNetworks,
                trustedNetworkDNSFirstAfterWake: dns.trustedNetworkDNSFirstAfterWake,
                dismissedNetworks: dns.dismissedNetworks.map { NetworkFingerprint(servers: $0.servers, domains: $0.domains) }
            ),
            tunnels: TunnelSection(
                definitions: tunnels.definitions.map { definition in
                    TunnelDefinition(
                        id: definition.id.rawValue, localPort: definition.localPort,
                        remoteHost: definition.remoteHost, remotePort: definition.remotePort,
                        enabled: definition.enabled, proxied: definition.proxied, label: definition.label,
                        preset: definition.preset.map(kernelTunnelPreset)
                    )
                },
                maxSessions: tunnels.maxSessions,
                maxSessionsPerTunnel: tunnels.maxSessionsPerTunnel
            ),
            health: HealthSection(
                checkURL: health.checkURL.text,
                checkInterval: health.checkIntervalSeconds,
                connectionCheckTimeout: health.connectionCheckTimeoutSeconds,
                upstreamResponseTimeout: health.upstreamResponseTimeoutSeconds,
                upstreamConnectTimeout: health.upstreamConnectTimeoutSeconds,
                directConnectTTL: health.directConnectTTLSeconds,
                circuitBreakerWindowSeconds: health.circuitBreakerWindowSeconds,
                circuitFailureThreshold: health.circuitFailureThreshold,
                circuitBaseOpenIntervalSeconds: health.circuitBaseOpenIntervalSeconds,
                circuitMaxOpenIntervalSeconds: health.circuitMaxOpenIntervalSeconds,
                vpnFlapGraceSeconds: health.vpnFlapGraceSeconds,
                vpnFlapMinVisibleSeconds: health.vpnFlapMinVisibleSeconds
            ),
            logging: LoggingSection(
                verbose: logging.verbose, auditLogEnabled: logging.auditLogEnabled,
                auditLogMaxBytes: logging.auditLogMaxBytes, auditLogPath: logging.auditLogPath
            )
        )
    }

    private static func platformConfig(
        _ platform: PrivatePlatformConfiguration,
        launchAtLogin: Bool
    ) -> PlatformIntegrationConfig {
        PlatformIntegrationConfig(
            manageSystemProxy: platform.manageSystemProxy,
            manageEnvironmentVariables: platform.manageEnvironmentVariables,
            manageDNSResolvers: platform.manageDNSResolvers,
            manageSystemDNS: platform.manageSystemDNS,
            systemProxyMode: kernelSystemProxyMode(platform.systemProxyMode),
            launchAtLogin: launchAtLogin
        )
    }

    private static func appPreferences(_ preferences: PrivatePreferences) -> AppPreferences {
        AppPreferences(
            showMenuBarIcon: preferences.showMenuBarIcon,
            floatingWindowEnabled: preferences.floatingWindowEnabled,
            globalShortcutEnabled: preferences.globalShortcutEnabled,
            preferredBrowserTestURL: preferences.preferredBrowserTestURL.text,
            fileLoggingEnabled: preferences.fileLoggingEnabled,
            automaticUpdateChecks: preferences.automaticUpdateChecks
        )
    }

    // MARK: - Enum mirrors
    // Each switch is exhaustive, with no `default`, so a new case on either side fails the build here.

    private static func authenticationMode(_ mode: AuthenticationMode) -> PrivateAuthenticationMode {
        switch mode {
        case .ntlmv2: .ntlmv2
        case .systemNegotiated: .systemNegotiated
        case .none: .none
        }
    }

    private static func kernelAuthenticationMode(_ mode: PrivateAuthenticationMode) -> AuthenticationMode {
        switch mode {
        case .ntlmv2: .ntlmv2
        case .systemNegotiated: .systemNegotiated
        case .none: .none
        }
    }

    private static func systemProxyMode(_ mode: SystemProxyMode) -> PrivateSystemProxyMode {
        switch mode {
        case .manual: .manual
        case .pac: .pac
        }
    }

    private static func kernelSystemProxyMode(_ mode: PrivateSystemProxyMode) -> SystemProxyMode {
        switch mode {
        case .manual: .manual
        case .pac: .pac
        }
    }

    private static func tunnelPreset(_ preset: TunnelPreset) -> PrivateTunnelPreset {
        switch preset {
        case .cosmosDBMongo: .cosmosDBMongo
        case .mongoDBAtlas: .mongoDBAtlas
        case .postgresql: .postgresql
        case .mysql: .mysql
        case .redis: .redis
        case .amqp: .amqp
        case .custom: .custom
        }
    }

    private static func kernelTunnelPreset(_ preset: PrivateTunnelPreset) -> TunnelPreset {
        switch preset {
        case .cosmosDBMongo: .cosmosDBMongo
        case .mongoDBAtlas: .mongoDBAtlas
        case .postgresql: .postgresql
        case .mysql: .mysql
        case .redis: .redis
        case .amqp: .amqp
        case .custom: .custom
        }
    }
}
