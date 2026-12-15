// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ConduitShared
@testable import ProxyControlBridge
@testable import ProxyKernel

/// Mapping tests for the private configuration bridge. They compare the real `ProxyConfig`
/// against the DTOs, through the real encoder, reader and decoder, so every field goes through
/// the same bytes a transfer would carry.
final class PrivateConfigBridgeTests: XCTestCase {
    private struct Failure: Error {
        let message: String
    }

    /// Every legacy flat key `ProxyConfig` encodes, mapped to the DTO field that carries it.
    /// The inventory test ties this table to the keys the real encoder writes.
    private static let legacyKeyPaths: [String: String] = [
        "profileName": "runtime.profileName",
        "localHost": "runtime.proxy.host", "localPort": "runtime.proxy.port",
        "socksEnabled": "runtime.proxy.socksEnabled", "socksPort": "runtime.proxy.socksPort",
        "gatewayMode": "runtime.proxy.gatewayMode", "allowedClients": "runtime.proxy.allowedClients",
        "maxConnections": "runtime.proxy.maxConnections",
        "stalledConnectionTimeoutSeconds": "runtime.proxy.stalledConnectionTimeoutSeconds",
        "maxBufferedBodyBytes": "runtime.proxy.maxBufferedBodyBytes",
        "maxSpooledBodyBytes": "runtime.proxy.maxSpooledBodyBytes",
        "inboundConnectionWarnThreshold": "runtime.proxy.inboundConnectionWarnThreshold",
        "inboundConnectionMaxLimit": "runtime.proxy.inboundConnectionMaxLimit",
        "strictMode": "runtime.proxy.strictMode",
        "authMode": "runtime.auth.mode", "username": "runtime.auth.username", "domain": "runtime.auth.domain",
        "workstation": "runtime.auth.workstation",
        "pendingAuthHandshakeGlobalLimit": "runtime.auth.pendingHandshakeGlobalLimit",
        "pendingAuthHandshakesPerSource": "runtime.auth.pendingHandshakesPerSource",
        "upstreams": "runtime.upstreams",
        "pacURL": "runtime.routing.pacURL", "localPACEnabled": "runtime.routing.localPACEnabled",
        "localPACPort": "runtime.routing.localPACPort", "pacRoutingEnabled": "runtime.routing.pacRoutingEnabled",
        "pacUsableRouteLimit": "runtime.routing.pacUsableRouteLimit",
        "noProxyHosts": "runtime.routing.noProxyHosts", "forceProxyHosts": "runtime.routing.forceProxyHosts",
        "dnsForwarderEnabled": "runtime.dns.forwarderEnabled", "dnsForwarderPort": "runtime.dns.forwarderPort",
        "dohProviders": "runtime.dns.dohProviders", "dnsEntries": "runtime.dns.entries",
        "dnsInterceptRules": "runtime.dns.interceptRules",
        "transparentProxyEnabled": "runtime.dns.transparentProxyEnabled",
        "transparentProxyIP": "runtime.dns.transparentProxyIP", "transparentProxyPort": "runtime.dns.transparentProxyPort",
        "dnsFollowVPNResolvers": "runtime.dns.followVPNResolvers", "dnsTrustedNetworks": "runtime.dns.trustedNetworks",
        "dnsImportCiscoTrustedNetworks": "runtime.dns.importCiscoTrustedNetworks",
        "dnsTrustedNetworkDNSFirstAfterWake": "runtime.dns.trustedNetworkDNSFirstAfterWake",
        "dnsDismissedNetworks": "runtime.dns.dismissedNetworks",
        "tunnelDefinitions": "runtime.tunnels.definitions", "maxTunnelSessions": "runtime.tunnels.maxSessions",
        "maxSessionsPerTunnel": "runtime.tunnels.maxSessionsPerTunnel",
        "healthCheckURL": "runtime.health.checkURL", "healthCheckIntervalSeconds": "runtime.health.checkIntervalSeconds",
        // Legacy millisecond and minute keys require whole units. The DTO carries canonical seconds.
        "connectionCheckTimeoutMS": "runtime.health.connectionCheckTimeoutSeconds",
        "upstreamResponseTimeoutSeconds": "runtime.health.upstreamResponseTimeoutSeconds",
        "upstreamConnectTimeoutSeconds": "runtime.health.upstreamConnectTimeoutSeconds",
        "directConnectTTLMinutes": "runtime.health.directConnectTTLSeconds",
        "circuitBreakerWindowSeconds": "runtime.health.circuitBreakerWindowSeconds",
        "circuitFailureThreshold": "runtime.health.circuitFailureThreshold",
        "circuitBaseOpenIntervalSeconds": "runtime.health.circuitBaseOpenIntervalSeconds",
        "circuitMaxOpenIntervalSeconds": "runtime.health.circuitMaxOpenIntervalSeconds",
        "vpnFlapGraceSeconds": "runtime.health.vpnFlapGraceSeconds",
        "vpnFlapMinVisibleSeconds": "runtime.health.vpnFlapMinVisibleSeconds",
        "verboseLogging": "runtime.logging.verbose", "auditLogEnabled": "runtime.logging.auditLogEnabled",
        "auditLogMaxBytes": "runtime.logging.auditLogMaxBytes", "auditLogPath": "runtime.logging.auditLogPath",
    ]

    // MARK: - Inventory

    func testInventoryMatchesTheKeysTheKernelEncodes() throws {
        // The file holds whole minutes, so this encodes a whole-minute TTL. `richConfig`
        // keeps 90.5 seconds, a valid runtime value that the private frame must carry;
        // the schema-two file refuses it (decision 0023), so it is not encoded here.
        var config = richConfig()
        config.health.directConnectTTL = 600
        let encoded = try JSONEncoder().encode(config)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        // `schemaVersion` is a file-format marker, so it is the one stored key the DTO omits.
        let expected = Set(Self.legacyKeyPaths.keys).union(["schemaVersion"])
        XCTAssertEqual(Set(object.keys), expected)
        // `Codable` omits a nil optional. `richConfig` sets `auditLogPath`, so the key is present here.
        // A config with no audit path would encode without the key, and the inventory would not see it.
        XCTAssertNotNil(object["auditLogPath"])
        // 60 stored keys, plus `schemaVersion`, which the encoder also writes and the DTO omits.
        XCTAssertEqual(Self.legacyKeyPaths.count, 60)
    }

    func testEnumMirrorsMatchTheKernelRawValues() {
        XCTAssertEqual(
            PrivateAuthenticationMode.allCases.map(\.rawValue),
            AuthenticationMode.allCases.map(\.rawValue)
        )
        XCTAssertEqual(
            PrivateSystemProxyMode.allCases.map(\.rawValue),
            SystemProxyMode.allCases.map(\.rawValue)
        )
        XCTAssertEqual(
            PrivateTunnelPreset.allCases.map(\.rawValue),
            TunnelPreset.allCases.map(\.rawValue)
        )
    }

    /// The private preferences object names exactly the keys the stored preferences encode, so a new preference cannot
    /// be dropped from, or defaulted by, the private observation without this test failing.
    func testPrivatePreferencesNameEveryStoredPreference() {
        XCTAssertEqual(
            Set(PrivateConfigurationSchema.preferences.members.map { String(decoding: $0.name, as: UTF8.self) }),
            Set(AppPreferences.CodingKeys.allCases.map(\.stringValue))
        )
    }

    // MARK: - Mapping and round trip

    func testFullMappingRoundTripPreservesEveryValueThroughTheFrame() throws {
        let config = richConfig()
        XCTAssertEqual(config.validate().map(\.check), [], "the rich fixture must be a valid config")
        let platform = richPlatform(launchAtLogin: true)
        let request = try makeRequest(config: config, platform: platform)

        let frame = try PrivateConfigurationEncoder.encode(request)
        let body = try readOneByteAtATime(frame.bytes())
        let decoded = try PrivateConfigurationDecoder.decode(body)
        XCTAssertEqual(decoded, request)

        let restored = try PrivateConfigurationBridge.makeValues(from: decoded, localLaunchAtLogin: true)
        XCTAssertEqual(restored.config, config)
        XCTAssertEqual(restored.platform, platform)
    }

    func testEveryAuthenticationModeSurvivesTheFrame() throws {
        for mode in AuthenticationMode.allCases {
            var config = richConfig()
            config.authMode = mode
            let frame = try PrivateConfigurationEncoder.encode(try makeRequest(config: config, platform: richPlatform(launchAtLogin: false)))
            let decoded = try PrivateConfigurationDecoder.decode(try readOneByteAtATime(frame.bytes()))
            let restored = try PrivateConfigurationBridge.makeValues(from: decoded, localLaunchAtLogin: false)
            XCTAssertEqual(restored.config.authMode, mode)
        }
    }

    func testFractionalDurationsSurviveWithoutLegacyTruncation() throws {
        let config = richConfig()
        let restored = try PrivateConfigurationBridge.makeValues(
            from: try makeRequest(config: config, platform: richPlatform(launchAtLogin: false)),
            localLaunchAtLogin: false
        )
        XCTAssertEqual(restored.config.health.connectionCheckTimeout, 0.25)
        XCTAssertEqual(restored.config.health.directConnectTTL, 90.5)
        XCTAssertEqual(restored.config.connectionCheckTimeoutMS, 250)
    }

    func testCollectionIdentifiersAndTunnelPresetsArePreserved() throws {
        let config = richConfig()
        let restored = try PrivateConfigurationBridge.makeValues(
            from: try makeRequest(config: config, platform: richPlatform(launchAtLogin: false)),
            localLaunchAtLogin: false
        )
        XCTAssertEqual(restored.config.upstreams.map(\.id), config.upstreams.map(\.id))
        XCTAssertEqual(restored.config.dnsEntries.map(\.id), config.dnsEntries.map(\.id))
        XCTAssertEqual(restored.config.dnsInterceptRules.map(\.id), config.dnsInterceptRules.map(\.id))
        XCTAssertEqual(restored.config.tunnelDefinitions.map(\.id), config.tunnelDefinitions.map(\.id))
        XCTAssertEqual(restored.config.tunnelDefinitions.map(\.preset), config.tunnelDefinitions.map(\.preset))
        XCTAssertEqual(restored.config.auditLogPath, "/tmp/conduit-audit-test.ndjson")
    }

    func testPortZeroIsAcceptedByTheBridge() throws {
        let config = richConfig()
        XCTAssertEqual(config.proxy.port, 0)
        let restored = try PrivateConfigurationBridge.makeValues(
            from: try makeRequest(config: config, platform: richPlatform(launchAtLogin: false)),
            localLaunchAtLogin: false
        )
        XCTAssertEqual(restored.config.proxy.port, 0)
    }

    // MARK: - Local launch-at-login

    func testLaunchAtLoginIsTakenFromTheLocalInputNeverDefaulted() throws {
        let request = try makeRequest(config: richConfig(), platform: richPlatform(launchAtLogin: true))
        XCTAssertEqual(
            try PrivateConfigurationBridge.makeValues(from: request, localLaunchAtLogin: true).platform.launchAtLogin,
            true
        )
        XCTAssertEqual(
            try PrivateConfigurationBridge.makeValues(from: request, localLaunchAtLogin: false).platform.launchAtLogin,
            false
        )
    }

    // MARK: - Resource ceilings

    /// The display ceiling refuses a 9 MB name by its length, before validation or mapping.
    func testOversizeProfileNameIsRefusedByItsCeilingBeforeMapping() throws {
        var config = richConfig()
        config.profileName = String(repeating: "a", count: 9_000_000)
        XCTAssertThrowsError(try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))) {
            XCTAssertEqual($0 as? PrivateConfigurationBridgeError, .resourceLimit(DomainResourceViolation(.profileName, 1_024)))
        }
    }

    /// A list is refused by its count, so 4,194,305 empty strings never reach a `PrivateURLValue` or `SecretBytes`.
    func testDenseEmptyStringsAreRefusedByCountBeforeMapping() throws {
        var config = richConfig()
        config.routing.noProxyHosts = Array(repeating: "", count: 4_194_305)
        XCTAssertThrowsError(try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))) {
            XCTAssertEqual($0 as? PrivateConfigurationBridgeError, .resourceLimit(DomainResourceViolation(.noProxyHosts, 256)))
        }
    }

    /// The rule count is refused at 257 rules whatever they hold. The typed check alone accepts exactly 256.
    func testInterceptRuleCountIsCeilingNotCost() throws {
        var config = richConfig()
        let rule = DNSInterceptRule(id: uuid(900), pattern: "", interceptIP: "", enabled: false)
        config.dns.interceptRules = Array(repeating: rule, count: 257)
        XCTAssertEqual(
            config.resourceViolation(),
            DomainResourceViolation(.interceptRules, 256)
        )
        config.dns.interceptRules = Array(repeating: rule, count: 256)
        XCTAssertNil(config.resourceViolation())
    }

    /// Every item is checked, not only the first: a 254-byte bypass entry after 255 short ones is refused.
    func testOverlongLastBypassEntryIsRefusedNotOnlyTheFirst() throws {
        var config = richConfig()
        config.routing.noProxyHosts = Array(repeating: "a", count: 255) + [String(repeating: "b", count: 254)]
        XCTAssertEqual(config.resourceViolation(), DomainResourceViolation(.noProxyPattern, 253))
    }

    /// An approved value whose escapes make its frame several times its decoded size is accepted and reads back
    /// unchanged. The 1,024-byte ceiling holds for the decoded bytes, and the frame is counted exactly.
    func testEscapedApprovedValueIsAcceptedAndReadsBackUnchanged() throws {
        var config = richConfig()
        config.profileName = String(repeating: "\"\\\u{01}", count: 256) + "🙂é"
        XCTAssertLessThanOrEqual(config.profileName.utf8.count, 1_024)
        let request = try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))
        let frame = try PrivateConfigurationEncoder.encode(request).bytes()
        XCTAssertGreaterThan(try bodyCount(of: frame), config.profileName.utf8.count)
        let restored = try PrivateConfigurationBridge.makeValues(
            from: try PrivateConfigurationDecoder.decode(readFrameBody(frame)),
            localLaunchAtLogin: false
        )
        XCTAssertEqual(restored.config.profileName, config.profileName)
    }

    /// The in-memory entry point takes a request that was never framed, so it counts the request exactly.
    func testMakeValuesRefusesAnOversizeInMemoryRequestBeforeMapping() throws {
        var request = try PrivateConfigSamples.request()
        request.runtime.profileName = String(repeating: "a", count: PrivateConfigurationFrame.maxRequestFrameBytes)
        XCTAssertThrowsError(try PrivateConfigurationBridge.makeValues(from: request, localLaunchAtLogin: false)) {
            XCTAssertEqual(
                $0 as? PrivateConfigurationBridgeError,
                .resourceLimit(DomainResourceViolation(.profileName, 1_024))
            )
        }
    }

    /// The in-memory entry point refuses an unrepresentable value with the codec's fixed error.
    func testMakeValuesRefusesAnUnrepresentableInMemoryValue() throws {
        var request = try PrivateConfigSamples.request()
        request.runtime.health.checkIntervalSeconds = .infinity
        XCTAssertThrowsError(try PrivateConfigurationBridge.makeValues(from: request, localLaunchAtLogin: false)) {
            XCTAssertEqual($0 as? PrivateConfigurationWireError, .invalidValue)
        }
    }

    // MARK: - Boundary errors

    /// The bridge does not run semantic validation, so a draft with a URL token maps and round-trips
    /// without an error. Its classification names the field, never the value, and the token stays out of
    /// the request's reflection.
    func testSemanticDraftWithAURLTokenMapsAndIsClassifiedByFieldOnly() throws {
        var config = richConfig()
        config.routing.pacURL = "https://user:TOKEN-XYZ-9@pac.example.test/p.pac"
        let request = try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))
        let restored = try PrivateConfigurationBridge.makeValues(from: throughFrame(request), localLaunchAtLogin: false)
        XCTAssertEqual(restored.config, config)

        let checks = config.startBlockingProblems.map(\.check)
        XCTAssertEqual(checks, ["invalid_host field=routing.pacURL"])
        XCTAssertFalse(String(describing: checks).contains("TOKEN-XYZ-9"))
        XCTAssertFalse(String(describing: request).contains("TOKEN-XYZ-9"))
        XCTAssertFalse(String(reflecting: request.runtime.routing).contains("TOKEN-XYZ-9"))

        // The validation message names the field and the reason, never the URL.
        XCTAssertFalse(config.validate().compactMap(\.errorDescription).contains { $0.contains("TOKEN-XYZ-9") })
    }

    /// Start-blocking drafts map both ways and are held downstream by the eligibility classification,
    /// not refused by the bridge.
    func testBlockingDraftsMapBothWaysAndAreClassifiedNotRefused() throws {
        var config = richConfig()
        config.proxy.maxConnections = 0
        config.routing.pacUsableRouteLimit = 0
        let request = try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))
        let restored = try PrivateConfigurationBridge.makeValues(from: throughFrame(request), localLaunchAtLogin: false)
        XCTAssertEqual(restored.config, config)
        XCTAssertEqual(Set(config.startBlockingProblems.map(\.check)), [
            "invalid_limit field=proxy.maxConnections",
            "invalid_limit field=routing.pacUsableRouteLimit",
        ])
    }

    /// An out-of-range port is an `Int`, so it crosses the frame both ways. Stored and held: the schema-two
    /// file stages it, and the blocking classification holds the runtime. The bridge does not refuse it.
    func testOutOfRangePortMapsBothWaysAndIsHeldNotRefused() throws {
        var config = richConfig()
        // richConfig keeps a 90.5-second TTL on purpose, which the schema-two file refuses. This test
        // stages the draft, so it uses a whole-minute TTL. The staging refusal itself is not weakened.
        config.health.directConnectTTL = 120
        config.proxy.port = 70_000
        let request = try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))
        let restored = try PrivateConfigurationBridge.makeValues(from: throughFrame(request), localLaunchAtLogin: false)
        XCTAssertEqual(restored.config, config)
        XCTAssertEqual(restored.config.startBlockingProblems.map(\.check), ["invalid_port field=proxy.port"])
        XCTAssertNoThrow(try ProxyConfigPersistence.stagedFileData(for: restored.config))
    }

    /// A non-finite number is the codec's own refusal, and the bridge keeps it as a format check.
    func testNonFiniteDurationStaysACodecRefusalAtTheBridge() throws {
        var config = richConfig()
        config.health.checkInterval = .infinity
        XCTAssertThrowsError(try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))) {
            XCTAssertEqual($0 as? PrivateConfigurationWireError, .invalidValue)
        }
    }

    /// Intercept-pattern, intercept-IP and transparent-proxy-IP problems are non-blocking, and this fixture stays
    /// inside every resource cap. They map and round-trip, and they never hold a proxy start.
    func testNonBlockingInterceptProblemsMapAndDoNotBlockApply() throws {
        var config = richConfig()
        config.dns.interceptRules = [
            DNSInterceptRule(id: uuid(52), pattern: "not a domain!!", interceptIP: "not-an-ip", enabled: true),
        ]
        config.dns.transparentProxyEnabled = true
        config.dns.transparentProxyIP = "not-an-ip"
        let request = try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))
        let restored = try PrivateConfigurationBridge.makeValues(from: throughFrame(request), localLaunchAtLogin: false)
        XCTAssertEqual(restored.config, config)

        let problems = config.validate()
        XCTAssertFalse(problems.isEmpty)
        XCTAssertTrue(problems.map(\.check).contains { $0.hasPrefix("invalid_intercept") })
        XCTAssertTrue(problems.allSatisfy { !$0.blocksProxyStart })
        XCTAssertTrue(config.startBlockingProblems.isEmpty)
    }

    /// A bypass list past its ceiling is refused by resource before mapping. Every bypass problem the validation
    /// reports is a resource violation in this policy (count, entry bytes, or encoded bytes), so there is no
    /// bypass-only non-blocking draft that passes the caps. This keeps that refusal covered.
    func testBypassListBeyondItsCountCeilingIsRefusedByResourceBeforeMapping() throws {
        var config = richConfig()
        config.routing.noProxyHosts = Array(repeating: "short.example", count: 256) + ["another.example"]
        XCTAssertThrowsError(try makeRequest(config: config, platform: richPlatform(launchAtLogin: false))) {
            XCTAssertEqual($0 as? PrivateConfigurationBridgeError, .resourceLimit(DomainResourceViolation(.noProxyHosts, 256)))
        }
    }

    // MARK: - Observation

    /// The kernel values map into an observation, cross the real reply frame inside a correlated envelope, and map back
    /// unchanged. `launchAtLogin` is the stored platform value in both directions; it is never defaulted.
    func testObservationMapsBothWaysThroughTheReplyWithTheStoredLaunchAtLogin() throws {
        let config = richConfig()
        let preferences = richPreferences()
        for launchAtLogin in [true, false] {
            let platform = richPlatform(launchAtLogin: launchAtLogin)
            let observation = try makeObservation(config: config, platform: platform, preferences: preferences)
            XCTAssertEqual(observation.launchAtLogin, launchAtLogin)
            let reply = PrivateEditorReply(
                requestID: ControlRequestID(rawValue: uuid(103)),
                hostIncarnation: ControlHostIncarnation(rawValue: uuid(102)),
                answer: .observation(observation)
            )
            let frame = try PrivateConfigurationEncoder.encode(reply).bytes()
            let decoded = try PrivateConfigurationDecoder.decodeReply(readFrameBody(frame, kind: .editorReply))
            guard case .observation(let received) = decoded.answer else {
                throw Failure(message: "the reply did not carry the observation")
            }
            let restored = try PrivateConfigurationBridge.makeValues(from: received)
            XCTAssertEqual(restored.config, config)
            XCTAssertEqual(restored.platform, platform)
            XCTAssertEqual(restored.preferences, preferences)
        }
    }

    /// The approved ceilings run before any value is mapped, in both directions, and a refusal names no value.
    func testObservationRefusesAnOverlimitValueBeforeMapping() throws {
        var preferences = richPreferences()
        preferences.preferredBrowserTestURL = "https://" + String(repeating: "a", count: 16_377)
        XCTAssertThrowsError(try makeObservation(config: richConfig(), platform: richPlatform(launchAtLogin: false), preferences: preferences)) {
            XCTAssertEqual($0 as? PrivateConfigurationBridgeError, .resourceLimit(DomainResourceViolation(.browserTestURL, 16_384)))
        }
        var config = richConfig()
        config.profileName = String(repeating: "a", count: 9_000_000)
        XCTAssertThrowsError(try makeObservation(config: config, platform: richPlatform(launchAtLogin: false), preferences: richPreferences())) {
            XCTAssertEqual($0 as? PrivateConfigurationBridgeError, .resourceLimit(DomainResourceViolation(.profileName, 1_024)))
        }

        var observation = try makeObservation(config: richConfig(), platform: richPlatform(launchAtLogin: false), preferences: richPreferences())
        observation.preferences.preferredBrowserTestURL = PrivateURLValue(preferences.preferredBrowserTestURL)
        XCTAssertThrowsError(try PrivateConfigurationBridge.makeValues(from: observation)) {
            XCTAssertEqual($0 as? PrivateConfigurationBridgeError, .resourceLimit(DomainResourceViolation(.browserTestURL, 16_384)))
        }
    }

    /// An in-memory observation runs the same format preflight as a request: a non-finite number is the codec's
    /// `invalidValue` in both directions, never mapped. A start-blocking repair draft is format-valid, so it maps both
    /// ways and keeps its classification.
    func testObservationFormatPreflightRefusesNonFiniteAndKeepsRepairDrafts() throws {
        var nonFinite = richConfig()
        nonFinite.health.checkInterval = .infinity
        XCTAssertThrowsError(try makeObservation(config: nonFinite, platform: richPlatform(launchAtLogin: false), preferences: richPreferences())) {
            XCTAssertEqual($0 as? PrivateConfigurationWireError, .invalidValue)
        }
        var observation = try makeObservation(config: richConfig(), platform: richPlatform(launchAtLogin: false), preferences: richPreferences())
        observation.runtime.health.connectionCheckTimeoutSeconds = .nan
        XCTAssertThrowsError(try PrivateConfigurationBridge.makeValues(from: observation)) {
            XCTAssertEqual($0 as? PrivateConfigurationWireError, .invalidValue)
        }

        var repair = richConfig()
        repair.proxy.maxConnections = 0
        let restored = try PrivateConfigurationBridge.makeValues(
            from: makeObservation(config: repair, platform: richPlatform(launchAtLogin: false), preferences: richPreferences())
        )
        XCTAssertEqual(restored.config, repair)
        XCTAssertEqual(restored.config.startBlockingProblems.map(\.check), ["invalid_limit field=proxy.maxConnections"])
    }

    private func makeObservation(
        config: ProxyConfig,
        platform: PlatformIntegrationConfig,
        preferences: AppPreferences
    ) throws -> PrivateEditorObservation {
        let module = PrivateModuleState(lifecycleRevision: try PrivateConfigSamples.lifecycleRevision(3), enabled: true, fenced: false)
        return try PrivateConfigurationBridge.makeObservation(
            config: config,
            platform: platform,
            preferences: preferences,
            terminal: false,
            components: PrivateComponentSlots(
                runtime: .verified(PrivateConfigSamples.baseline(.runtime, version: 7)),
                platform: .verified(PrivateConfigSamples.baseline(.platform, version: 6)),
                preferences: .retained(.writeUnknown)
            ),
            modules: PrivateModuleSlots(proxy: module, dns: module, tunnels: module)
        )
    }

    /// Every preference differs from its default.
    private func richPreferences() -> AppPreferences {
        AppPreferences(
            showMenuBarIcon: false, floatingWindowEnabled: true, globalShortcutEnabled: true,
            preferredBrowserTestURL: "https://browser.example.test/?token=PREF-SECRET-1",
            fileLoggingEnabled: false, automaticUpdateChecks: true
        )
    }

    // MARK: - Helpers

    private func makeRequest(
        config: ProxyConfig,
        platform: PlatformIntegrationConfig
    ) throws -> PrivateConfigurationRequest {
        try PrivateConfigurationBridge.makeRequest(
            config: config,
            platform: platform,
            requestID: ControlRequestID(rawValue: PrivateConfigSamples.uuid(101)),
            incarnation: ControlHostIncarnation(rawValue: PrivateConfigSamples.uuid(102)),
            budget: try ControlWireBudget(5_000),
            runtimeBaseline: PrivateConfigSamples.baseline(.runtime, version: 7),
            platformBaseline: PrivateConfigSamples.baseline(.platform, version: 6),
            modules: try PrivateConfigSamples.modules()
        )
    }

    /// The request as a transfer carries it: framed, read back through the real reader, and decoded.
    private func throughFrame(_ request: PrivateConfigurationRequest) throws -> PrivateConfigurationRequest {
        try PrivateConfigurationDecoder.decode(readFrameBody(PrivateConfigurationEncoder.encode(request).bytes()))
    }

    /// The body of one complete frame, read through the real reader.
    private func readFrameBody(
        _ frame: [UInt8],
        kind: PrivateConfigurationFrame.Kind = .update
    ) throws -> PrivateConfigurationFrameBody {
        let reader = PrivateConfigurationFrameReader(expecting: kind)
        guard case .frame(let body) = try reader.consume(frame).step else {
            throw Failure(message: "the frame did not complete")
        }
        return body
    }

    /// The body length a frame's header declares.
    private func bodyCount(of frame: [UInt8]) throws -> Int {
        let lineFeed = try XCTUnwrap(frame.firstIndex(of: 0x0A))
        let header = String(decoding: frame[..<lineFeed], as: UTF8.self)
        return try XCTUnwrap(Int(header.dropFirst("PCV1 Q ".count)))
    }

    /// Feeds one frame to the reader one byte at a time and returns its body.
    private func readOneByteAtATime(_ bytes: [UInt8]) throws -> PrivateConfigurationFrameBody {
        let reader = PrivateConfigurationFrameReader(expecting: .update)
        for (offset, byte) in bytes.enumerated() {
            let (step, consumed) = try reader.consume([byte])
            XCTAssertEqual(consumed, 1)
            if case .frame(let body) = step {
                XCTAssertEqual(offset, bytes.count - 1, "the frame ended before its last byte")
                return body
            }
        }
        throw Failure(message: "the frame never completed")
    }

    private func uuid(_ number: Int) -> UUID {
        PrivateConfigSamples.uuid(number)
    }

    private func richPlatform(launchAtLogin: Bool) -> PlatformIntegrationConfig {
        PlatformIntegrationConfig(
            manageSystemProxy: true,
            manageEnvironmentVariables: true,
            manageDNSResolvers: true,
            manageSystemDNS: false,
            systemProxyMode: .pac,
            launchAtLogin: launchAtLogin
        )
    }

    /// A valid config in which every stored field differs from its default.
    private func richConfig() -> ProxyConfig {
        var config = ProxyConfig.testFixture()
        config.profileName = "Café 🙂 \"quoted\" \\ tab\t"
        config.proxy = ProxySection(
            host: "127.0.0.1", port: 0, socksEnabled: true, socksPort: 1081, gatewayMode: true,
            allowedClients: ["127.0.0.1", "::1", "10.0.0.5"], maxConnections: 321,
            stalledConnectionTimeout: 47.5, maxBufferedBodyBytes: 1_000_000, maxSpooledBodyBytes: 2_000_000,
            inboundConnectionWarnThreshold: 900, inboundConnectionMaxLimit: 9_000, strictMode: false
        )
        config.auth = AuthSection(
            mode: .ntlmv2, username: "alice", domain: "CORP", workstation: "WS-1",
            pendingHandshakeGlobalLimit: 400, pendingHandshakesPerSource: 100
        )
        config.upstreams = [
            UpstreamProxy(id: uuid(31), name: "primary", host: "proxy-a.example.test", port: 8080, enabled: false, priority: 2),
            UpstreamProxy(id: uuid(32), name: "secondary", host: "proxy-b.example.test", port: 8443, enabled: true, priority: 1),
        ]
        config.routing = RoutingSection(
            pacURL: "https://pac.example.test/proxy.pac?token=PAC-SECRET-1", localPACEnabled: false,
            localPACPort: 63_146, pacRoutingEnabled: false, pacUsableRouteLimit: 17,
            noProxyHosts: ["localhost", "*.corp.example.test"], forceProxyHosts: ["force.example.test"]
        )
        config.dns = DNSSection(
            forwarderEnabled: true, forwarderPort: 5_054,
            dohProviders: ["https://1.1.1.1/dns-query?key=DOH-SECRET-1", "https://9.9.9.9/dns-query"],
            entries: [DomainDNSEntry(id: uuid(41), domain: "corp.example.test", servers: ["10.1.2.3", "10.1.2.4"], enabled: true)],
            interceptRules: [DNSInterceptRule(id: uuid(51), pattern: "*.intercept.example.test", interceptIP: "127.44.3.9", enabled: false)],
            transparentProxyEnabled: true, transparentProxyIP: "127.44.3.1", transparentProxyPort: 10_444,
            followVPNResolvers: false,
            trustedNetworks: [TrustedNetwork(
                id: uuid(55), name: "Office", enabled: false, dnsServers: ["10.0.0.53"], domains: ["*.corp.example"],
                httpsProbe: TrustedNetworkProbe(host: "tnd.corp.example", port: 8443, certificateSHA256: [String(repeating: "a1", count: 32)])
            )],
            importCiscoTrustedNetworks: false,
            trustedNetworkDNSFirstAfterWake: true,
            dismissedNetworks: [NetworkFingerprint(servers: ["198.51.100.53"], domains: ["cafe.example"])]
        )
        config.tunnels = TunnelSection(
            definitions: [
                TunnelDefinition(id: uuid(61), localPort: 15_432, remoteHost: "db.example.test", remotePort: 5_432,
                                 enabled: true, proxied: true, label: "Orders DB", preset: .postgresql),
                TunnelDefinition(id: uuid(62), localPort: 16_379, remoteHost: "cache.example.test", remotePort: 6_379,
                                 enabled: false, proxied: false, label: "", preset: nil),
            ],
            maxSessions: 64, maxSessionsPerTunnel: 8
        )
        config.health = HealthSection(
            checkURL: "https://health.example.test/ok?token=HEALTH-SECRET-1",
            checkInterval: 31.5, connectionCheckTimeout: 0.25, upstreamResponseTimeout: 44.5,
            upstreamConnectTimeout: 5.5, directConnectTTL: 90.5, circuitBreakerWindowSeconds: 11.5,
            circuitFailureThreshold: 6, circuitBaseOpenIntervalSeconds: 31.5,
            circuitMaxOpenIntervalSeconds: 301.5, vpnFlapGraceSeconds: 5.5, vpnFlapMinVisibleSeconds: 1.5
        )
        config.logging = LoggingSection(
            verbose: true, auditLogEnabled: true, auditLogMaxBytes: 5_242_880,
            auditLogPath: "/tmp/conduit-audit-test.ndjson"
        )
        return config
    }
}
