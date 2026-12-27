// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import PlatformMac
import ProxyAuth
import ProxyKernel
import Security

/// Issue #98. Kerberos cannot get a service ticket, so every handshake
/// falls back to NTLM, and a burst of them arrives while the saved password
/// is still being read (as it is behind a Keychain access prompt). The
/// store must be read once for the whole burst, and a store that fails must
/// be reported once, as `auth.credentials_unavailable`, without taking the
/// proxy down.
enum CredentialCacheScenarios {

    /// Answers every initial leg the way macOS does for a TGT with no service
    /// ticket: a failure that permits the NTLM fallback at once.
    private final class NoServiceTicket: GSSTokenProvider, @unchecked Sendable {
        func generateToken(host: String, inputToken: Data?) throws -> Data? {
            throw KerberosAuthError.serviceTicketUnavailable(host: host, major: 0, minor: 0)
        }

        func resetContext() {}
    }

    /// A minimal NTLM type-2 message: no target name, no target info.
    private static var type2Challenge: String {
        var message = Data("NTLMSSP\0".utf8)
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { message.append(contentsOf: $0) } }
        append(2)
        message.append(NTLMAuth.securityBuffer(length: 0, offset: 48))
        append(NTLMAuth.negotiateFlags)
        message.append(contentsOf: [0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef])
        message.append(Data(count: 8))
        message.append(NTLMAuth.securityBuffer(length: 0, offset: 48))
        return message.base64EncodedString()
    }

    /// How long a handshake may wait for the read. Far past anything the
    /// scenario needs, so the outcome does not depend on runner speed: the
    /// store answers only when the scenario releases it.
    private static let pendingReadWait: TimeInterval = 30

    @RuntimeActor
    static func burstReadsOnce(verbose: Bool) async throws -> ScenarioResult {
        let name = "ntlm-credential-cache"
        let start = Date()
        let burst = 16

        let configBox = NIOLockedValueBox(ProxyConfig())
        let store = InMemorySecretStore()
        let manager = CredentialManager(
            identityProvider: {
                let c = configBox.withLockedValue { $0 }
                return (domain: c.domain, username: c.username, profileName: c.profileName)
            },
            store: store,
            pendingReadWait: pendingReadWait
        )
        let events = RuntimeEventLog(capacity: 256)
        let factory = credentialBasedAuthenticatorProvider(
            configProvider: { configBox.withLockedValue { $0 } },
            credentialProvider: manager,
            eventSink: { events.append($0) },
            kerberosTokenProvider: { NoServiceTicket() }
        )

        let harness = SimHarness(verbose: verbose)
        ScenarioCleanup.register { await harness.stop() }
        // Never leave a handshake parked on the store past the scenario.
        ScenarioCleanup.register { store.releaseLoads() }
        try await harness.start(originBehavior: .echo, upstreamChallenge: "NTLM \(type2Challenge)", authenticatorProvider: factory)
        guard let upstreamPort = harness.upstream?.port else {
            throw ScenarioExecutionError(message: "upstream did not start")
        }
        var config = ProxyConfig()
        config.username = "synthetic"
        config.domain = "TEST"
        config.authMode = .systemNegotiated
        config.upstreams = [UpstreamProxy(name: "SimUpstream", host: "127.0.0.1", port: upstreamPort, priority: 0)]
        configBox.withLockedValue { $0 = config }
        try manager.saveHash(SecretBytes(Array(repeating: UInt8(7), count: 16)), for: config)

        /// Polls until `condition` holds or `seconds` pass; answers whether
        /// it held. The deadline is a hang guard, not a timing assumption.
        func eventually(within seconds: TimeInterval = 20, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition(), Date() < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return condition()
        }

        /// A burst of CONNECTs. With `held`, the store answers nothing until
        /// the read is out; then the scenario releases it, so every handshake
        /// of the burst arrives while that one read is pending or after it
        /// has landed, however fast the runner is. `whileHeld` runs while
        /// the read is out and unanswered. Returns how many tunnels opened,
        /// once every client has either opened or been closed.
        func runBurst(
            _ label: String, held: Bool, readsBefore: Int,
            whileHeld: () async -> Void = {}
        ) async throws -> (opened: Int, readStarted: Bool) {
            if held { store.holdLoads() }
            let clients = (0..<burst).map { i in
                FakeClient(
                    id: i, group: harness.group,
                    localProxyHost: harness.localProxyHost, localProxyPort: harness.localProxyPort,
                    target: "\(label)-\(i).example:443",
                    behavior: .sendOnceThenListen(requestBytes: 16)
                )
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for client in clients { group.addTask { try await client.run() } }
                try await group.waitForAll()
            }
            var readStarted = true
            if held {
                readStarted = await eventually { store.loads > readsBefore }
                await whileHeld()
                store.releaseLoads()
            }
            _ = await eventually {
                clients.allSatisfy { $0.metrics.connectEstablishedAt != nil || $0.metrics.closedAt != nil }
            }
            let opened = clients.filter { $0.metrics.connectEstablishedAt != nil }.count
            await withTaskGroup(of: Void.self) { group in
                for client in clients { group.addTask { await client.close() } }
            }
            return (opened, readStarted)
        }

        // A burst behind a read that has not answered, as behind a Keychain prompt.
        let healthy = try await runBurst("healthy", held: true, readsBefore: 0)
        let healthyReads = store.loads

        // The store starts failing; a save invalidates what was cached.
        store.loadFailure = KeychainStoreError.unexpectedStatus(errSecInteractionNotAllowed)
        try manager.saveHash(SecretBytes(Array(repeating: UInt8(7), count: 16)), for: config)
        let failing = try await runBurst("failing", held: true, readsBefore: healthyReads)
        let failingReads = store.loads - healthyReads
        let unavailable = events.events.filter { $0.event == "auth.credentials_unavailable" }

        // And recovers once the user acts.
        store.loadFailure = nil
        try manager.saveHash(SecretBytes(Array(repeating: UInt8(7), count: 16)), for: config)
        let recovered = try await runBurst("recovered", held: false, readsBefore: healthyReads + failingReads)
        let readsBeforeStart = store.loads

        // A proxy start whose handshakes reach the store before its start
        // read does, as on the first start after an update: the start read
        // waits for the answer to the prompt already up, not raise another.
        try manager.saveHash(SecretBytes(Array(repeating: UInt8(7), count: 16)), for: config)
        let warmup = NIOLockedValueBox<Task<Void, Never>?>(nil)
        let started = try await runBurst("start", held: true, readsBefore: readsBeforeStart) {
            let existsBefore = store.existsCalls
            warmup.withLockedValue { $0 = manager.warmCacheInBackground(eventSink: { events.append($0) }) }
            // `exists` comes after the start read's invalidation.
            _ = await eventually { store.existsCalls > existsBefore }
        }
        await warmup.withLockedValue { $0 }?.value
        let startReads = store.loads - readsBeforeStart

        // A refused replacement invalidates the cache. Read again through
        // the manager to make sure the previous item is still usable (#473).
        store.saveFailure = KeychainStoreError.unexpectedStatus(errSecAuthFailed)
        var refused = false
        do {
            try manager.saveHash(.repeating(8, count: 16), for: config)
        } catch KeychainStoreError.unexpectedStatus(errSecAuthFailed) {
            refused = true
        }
        let retained = try manager.loadCredentials(for: config).ntHash == .repeating(7, count: 16)
        store.existenceFailure = KeychainStoreError.unexpectedStatus(errSecInteractionNotAllowed)
        let unavailableItem = manager.savedCredentialStatus(for: config)
        store.existenceFailure = nil
        let savedItem = manager.savedCredentialStatus(for: config)
        try manager.clear(for: config)
        let absentItem = manager.savedCredentialStatus(for: config)

        return ScenarioResult(
            name: name, clientCount: burst * 4,
            clientsOpened: healthy.opened + failing.opened + recovered.opened + started.opened,
            clientsWithFirstByte: 0, clientsClosedEarly: 0, totalBytes: 0,
            durationSeconds: Date().timeIntervalSince(start),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("the burst's read reached the store", healthy.readStarted && failing.readStarted),
                .init("every handshake of the burst fell back to NTLM and opened", healthy.opened == burst),
                .init("the burst read the store once", healthyReads == 1),
                .init("a failing store is read once for the burst", failingReads == 1),
                .init("a failing store is reported once, with its reason",
                      unavailable.count == 1 && unavailable.first?.detail?.contains("reason=interaction_not_allowed") == true),
                .init("a failing store fails the handshakes, not the proxy", failing.opened == 0),
                .init("a save after the failure is read and used",
                      recovered.opened == burst && readsBeforeStart == healthyReads + failingReads + 1),
                .init("a proxy start's read waits for the prompt a handshake already raised",
                      started.readStarted && startReads == 1),
                .init("the burst at a proxy start falls back to NTLM and opens", started.opened == burst),
                .init("a refused replacement keeps the previous item usable", refused && retained),
                .init("an unavailable Keychain must not trigger missing-password setup",
                      unavailableItem == .unavailable(reason: "interaction_not_allowed") && savedItem == .saved && absentItem == .missing),
            ],
            notes: [
                "burst=\(burst)", "healthyReads=\(healthyReads)", "failingReads=\(failingReads)",
                "startReads=\(startReads)",
                "opened=\(healthy.opened)/\(failing.opened)/\(recovered.opened)/\(started.opened)",
                "unavailable=\(unavailable.compactMap(\.detail))",
            ]
        )
    }
}
