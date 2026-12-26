// SPDX-License-Identifier: Apache-2.0
import Foundation
import GSS
import NIOConcurrencyHelpers
import ProxyAuth
import ProxyKernel

/// Issue #73. An upstream challenges with `Negotiate` and GSS answers the way
/// macOS SPNEGO does for any Kerberos-mech failure: `GSS_S_BAD_MECH`, minor
/// 0. With a TGT in the cache that is a service ticket the KDC would not
/// issue, and the health check must call it unreachable so recovery runs;
/// without one it is a missing credential, which recovery cannot supply.
enum KerberosScenarios {

    /// Stands in for `gss_init_sec_context` only; the classification is the
    /// production `KerberosAuthError.initiatorFailure`.
    private final class HeimdalBadMechProvider: GSSTokenProvider, @unchecked Sendable {
        let hasTGT: Bool
        init(hasTGT: Bool) { self.hasTGT = hasTGT }

        func generateToken(host: String, inputToken: Data?) throws -> Data? {
            let hasTGT = self.hasTGT
            throw KerberosAuthError.initiatorFailure(
                major: OM_uint32(GSS_S_BAD_MECH), minor: 0, host: host,
                hasInitiatorCredential: { hasTGT }
            )
        }

        func resetContext() {}
    }

    @RuntimeActor
    static func serviceTicketUnavailable(verbose: Bool) async throws -> ScenarioResult {
        let name = "kerberos-service-ticket"
        let start = Date()
        var notes: [String] = []

        func healthFailure(hasTGT: Bool) async throws -> HealthCheckFailure? {
            let harness = SimHarness(verbose: verbose)
            ScenarioCleanup.register { await harness.stop() }
            try await harness.start(originBehavior: .silent, authenticatorProvider: { _ in
                NegotiateAuthenticator(kerberos: KerberosAuthenticator(tokenProvider: HeimdalBadMechProvider(hasTGT: hasTGT)))
            })
            guard let server = harness.server else {
                await harness.stop()
                return nil
            }
            let result = await server.performHealthCheck()
            await harness.stop()
            notes.append("hasTGT=\(hasTGT) healthy=\(result.healthy) failure=\(result.failure.map { "\($0)" } ?? "-")")
            return result.failure
        }

        let withTGT = try await healthFailure(hasTGT: true)
        let withoutTGT = try await healthFailure(hasTGT: false)

        var serviceTicketIsUnreachable = false
        if case .unreachable(let detail)? = withTGT {
            serviceTicketIsUnreachable = detail.contains("service ticket") && !detail.contains("kinit")
        }
        var missingTGTIsCredentialUnavailable = false
        if case .credentialUnavailable? = withoutTGT { missingTGTIsCredentialUnavailable = true }

        return ScenarioResult(
            name: name, clientCount: 2, clientsOpened: 2, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(start),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("TGT present, no service ticket: health check is unreachable, so recovery runs", serviceTicketIsUnreachable),
                .init("no TGT: health check is credential-unavailable, so recovery is skipped", missingTGTIsCredentialUnavailable),
            ],
            notes: notes
        )
    }

    private final class ProofCheckingProvider: GSSTokenProvider {
        func generateToken(host: String, inputToken: Data?) throws -> Data? { Data("client".utf8) }
        func verifyAcceptor(host: String, token: Data) throws {
            guard token == Data("genuine".utf8) else { throw ProxyIdentityRejected(detail: "simulated") }
        }
        func resetContext() {}
    }

    /// Decision 0065: one authenticator factory, as in a runtime, meets a genuine proxy, then the same proxy without its
    /// proof, then an impostor.
    @RuntimeActor
    static func proxyIdentity(verbose: Bool) async throws -> ScenarioResult {
        let start = Date()
        let events = RuntimeEventLog(capacity: 32)
        let config = NIOLockedValueBox(ProxyConfig())
        config.withLockedValue { $0.auth.mode = .systemNegotiated }
        let provider = credentialBasedAuthenticatorProvider(
            configProvider: { config.withLockedValue { $0 } }, credentialProvider: NoSavedPassword(),
            eventSink: { events.append($0) }, kerberosTokenProvider: { ProofCheckingProvider() })

        func healthy(proof: String?) async throws -> Bool {
            let header = proof.map { "Proxy-Authenticate: Negotiate \(Data($0.utf8).base64EncodedString())\r\n" } ?? ""
            let harness = SimHarness(verbose: verbose)
            ScenarioCleanup.register { await harness.stop() }
            try await harness.start(
                originBehavior: .silent,
                upstreamPlainHTTPResponse: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\(header)\r\n",
                authenticatorProvider: { upstream in
                    config.withLockedValue { $0.upstreams = [upstream] }
                    return try provider(upstream)
                })
            let result = await harness.server?.performHealthCheck()
            await harness.stop()
            return result?.healthy ?? false
        }

        let genuine = try await healthy(proof: "genuine")
        let silent = try await healthy(proof: nil)
        let impostor = try await healthy(proof: "forged")
        let expected: Set = ["auth.proxy_identity_verified", "auth.proxy_identity_missing", "auth.proxy_identity_rejected"]
        let names = events.events.map(\.event).filter(expected.contains)
        return ScenarioResult(
            name: "kerberos-proxy-identity", clientCount: 3, clientsOpened: 3, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(start),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("a proxy that proves its identity is used", genuine),
                .init("a proxy that sends no proof is used", silent),
                .init("a proxy with a wrong proof is refused", !impostor),
                .init("each is reported once", Set(names) == expected && names.count == 3),
            ],
            notes: names
        )
    }

    private struct NoSavedPassword: CredentialProvider {
        func credentials(for upstream: UpstreamProxy) throws -> ProxyCredentials? { nil }
        func setCredentials(_ credentials: ProxyCredentials, for upstream: UpstreamProxy) throws {}
    }

    private final class SimulatedClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_000)

        var now: Date { lock.withLock { current } }
        func advance(_ seconds: TimeInterval) { lock.withLock { current.addTimeInterval(seconds) } }
    }

    /// Fails the way macOS SPNEGO does, `BAD_MECH, minor 0` with a TGT
    /// present, until `ticketable` is set, and explains the failure through
    /// the production `KerberosMechDiagnoser`, whose probe stands in for the
    /// raw-mech `gss_init_sec_context` and counts its TGS requests.
    private final class ServiceTicketProvider: GSSTokenProvider, @unchecked Sendable {
        static let principalUnknown = OM_uint32(bitPattern: -1_765_328_377)
        private let lock = NSLock()
        private var ticketable = false
        private var probes = 0
        private(set) var diagnoser: KerberosMechDiagnoser!

        init(clock: SimulatedClock) {
            diagnoser = KerberosMechDiagnoser(interval: 60, now: { clock.now }, probe: { [unowned self] _ in
                self.lock.withLock { self.probes += 1 }
                return .status(major: OM_uint32(GSS_S_FAILURE), minor: Self.principalUnknown)
            })
        }

        var probeCount: Int { lock.withLock { probes } }
        func makeTicketable() { lock.withLock { ticketable = true } }

        func generateToken(host: String, inputToken: Data?) throws -> Data? {
            guard lock.withLock({ ticketable }) else {
                throw diagnoser.annotate(KerberosAuthError.initiatorFailure(
                    major: OM_uint32(GSS_S_BAD_MECH), minor: 0, host: host,
                    hasInitiatorCredential: { true }
                ))
            }
            return Data([0x60, 0x01, 0x00])
        }

        func resetContext() {}
    }

    /// Issue #99. A proxy Kerberos cannot ticket falls back to NTLM on every
    /// handshake. A burst of 100 fallbacks is one `auth.kerberos_fallback_ntlm`
    /// event and one NOTICE line carrying the GSS codes; the next one after
    /// the interval reports `suppressed=99`. Once the ticket can be had, the
    /// next handshake uses Kerberos.
    @RuntimeActor
    static func fallbackFlood() async throws -> ScenarioResult {
        let name = "kerberos-fallback-flood"
        let start = Date()
        let host = "proxy-a.sim.example"
        let clock = SimulatedClock()
        let logger = RecordingLogSink()
        let orchestrator = ProxyOrchestrator(
            config: ProxyConfig(),
            logger: logger,
            authFallbackEventGate: RuntimeEventRepeatGate(repeatInterval: 60, now: { clock.now })
        )
        let provider = ServiceTicketProvider(clock: clock)
        let ntlm = NTLMAuthenticator(credentials: ProxyCredentials(
            username: "sim", domain: "SIM", workstation: "WS", ntHash: SecretBytes.repeating(0xAA, count: 16)
        ))

        func handshake() throws -> String {
            let auth = NegotiateAuthenticator(
                kerberos: KerberosAuthenticator(tokenProvider: provider),
                ntlmFallback: ntlm,
                onKerberosFallback: { [weak orchestrator] fallbackHost, reason, diagnostics in
                    orchestrator?.reportAuthOutcome(.ntlmFallback, host: fallbackHost, reason: reason, diagnostics: diagnostics)
                }
            )
            return try auth.initialToken(for: host, allowFallback: true).token
        }

        var burstUsedNTLM = true
        for _ in 0..<100 {
            burstUsedNTLM = try handshake().hasPrefix("NTLM ") && burstUsedNTLM
            clock.advance(0.5)
        }
        await Task { @RuntimeActor in }.value
        func fallbackEvents() -> [RuntimeEvent] {
            orchestrator.eventLog.events.filter { $0.event == "auth.kerberos_fallback_ntlm" }
        }
        func fallbackLines() -> [String] {
            logger.entries().map(\.message).filter { $0.contains("falling back to NTLMv2") }
        }
        let burstEvents = fallbackEvents().count
        let burstLines = fallbackLines().count
        let codes = "major=\(GSS_S_BAD_MECH) minor=0 krb5_major=\(GSS_S_FAILURE) krb5_minor=-1765328377 krb5_error=KRB5KDC_ERR_S_PRINCIPAL_UNKNOWN"
        let burstProbes = provider.probeCount
        let firstCarriesCodes = fallbackEvents().first?.detail?.contains(codes) ?? false

        clock.advance(60)
        _ = try handshake()
        await Task { @RuntimeActor in }.value
        let repeatDetail = fallbackEvents().last?.detail ?? ""
        let repeatLine = fallbackLines().last ?? ""

        provider.makeTicketable()
        let afterTicket = try handshake()

        return ScenarioResult(
            name: name, clientCount: 102, clientsOpened: 102, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(start),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("every handshake in the burst fell back to NTLM", burstUsedNTLM),
                .init("100 fallbacks in a minute are one event", burstEvents == 1),
                .init("100 fallbacks in a minute are one log line", burstLines == 1),
                .init("the event carries SPNEGO's codes and the Kerberos mech's real error", firstCarriesCodes),
                .init("100 failing handshakes in a minute send one diagnostic TGS request", burstProbes == 1),
                .init("a failure that lasts past the interval is diagnosed again", provider.probeCount == 2),
                .init("the first fallback after the interval reports suppressed=99",
                      fallbackEvents().count == 2 && repeatDetail.hasSuffix("suppressed=99")),
                .init("its log line carries the codes and the count",
                      repeatLine.contains(codes) && repeatLine.contains("99 fallbacks")),
                .init("once the service ticket can be had, the next handshake uses Kerberos",
                      afterTicket.hasPrefix("Negotiate ")),
            ],
            notes: ["burstEvents=\(burstEvents) burstLines=\(burstLines)", "repeat: \(repeatDetail)"]
        )
    }
}
