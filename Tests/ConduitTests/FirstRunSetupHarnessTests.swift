// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import Conduit
@testable import PlatformMac
@testable import ProxyKernel

/// The first-run setup over the actual app composition (decision 0060): when it opens, what a skip leaves, and a whole run that saves
/// through the editor, starts the proxy with the saved Start and tests it through the fakes.
@MainActor
final class FirstRunSetupHarnessTests: XCTestCase {
    private var harness: AppStateHarness!

    override func tearDown() async throws {
        await harness?.tearDown()
        harness = nil
        try await super.tearDown()
    }

    private func makeHarness(configure: (inout ProxyConfig) -> Void = { _ in }) throws -> AppStateHarness {
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.dnsForwarderPort = 0
        configure(&config)
        harness = try AppStateHarness(config: config, platformConfig: PlatformIntegrationConfig())
        return harness
    }

    private func events(_ state: AppState, named name: String) -> [RuntimeEvent] {
        state.eventLog.events.filter { $0.event == name }
    }

    /// Walks a manual run to the test screen with a free local port, and waits for the test to end.
    private func runManualSetup(_ state: AppState, port: Int, password: String = "") async {
        let setup = state.setup
        setup.setUpManually()
        setup.flow.upstreamHost = "proxy.example.test"
        setup.flow.upstreamPort = "8080"
        setup.continueFromUpstream()
        XCTAssertEqual(setup.flow.step, .authentication)
        setup.continueFromAuthentication(password: password)
        XCTAssertEqual(setup.flow.step, .localPort)
        setup.flow.localPort = String(port)
        setup.checkPort()
        await harness.settle("the port check answered") { setup.flow.portCheck == .free }
        setup.continueFromLocalPort()
        XCTAssertEqual(setup.flow.step, .test)
        await harness.settle("the test ended", timeoutMilliseconds: 10_000) { !setup.flow.isTesting && setup.flow.test != .notRun }
    }

    // MARK: When it opens

    func testANewInstallOpensTheSetupAtLaunch() async throws {
        let harness = try makeHarness()
        let state = await harness.ready()
        XCTAssertTrue(state.setup.isPresented)
        XCTAssertEqual(events(state, named: "setup.offered").last?.detail, "trigger=launch")
        XCTAssertFalse(state.isShowingOnboarding, "the password sheet does not stack on the setup")
    }

    func testAConfiguredConduitOpensItOnlyFromTheMenu() async throws {
        let harness = try makeHarness {
            $0.upstreams = [UpstreamProxy(name: "", host: "proxy.example.test", port: 8080, priority: 0)]
        }
        let state = await harness.ready()
        XCTAssertFalse(state.setup.isPresented)
        XCTAssertTrue(events(state, named: "setup.offered").isEmpty)

        state.setup.open(.menu)
        XCTAssertTrue(state.setup.isPresented)
        XCTAssertEqual(state.setup.flow.upstreamHost, "proxy.example.test", "a re-run starts from what is saved")
        XCTAssertEqual(events(state, named: "setup.offered").last?.detail, "trigger=menu")
    }

    func testUnavailableStoreDoesNotReopenEnrollmentAndSetupCanRetry() async throws {
        let harness = try makeHarness {
            $0.upstreams = [UpstreamProxy(name: "", host: "proxy.example.test", port: 8080, priority: 0)]
            $0.authMode = .ntlmv2
            $0.username = "synthetic"
        }
        harness.secrets.existenceFailure = KeychainStoreError.invalidData
        let state = await harness.ready()
        XCTAssertFalse(state.isShowingOnboarding, "Only a confirmed missing item should invite replacement on launch (#473).")
        XCTAssertEqual(events(state, named: "auth.credentials_unavailable").last?.detail, "source=setup reason=invalid_payload")
        let setup = state.setup
        setup.open(.menu)
        setup.setUpManually()
        setup.continueFromUpstream()
        setup.continueFromAuthentication(password: "")
        XCTAssertEqual(setup.flow.step, .authentication)
        XCTAssertEqual(setup.flow.savedPassword, .unavailable(reason: "invalid_payload"))
        XCTAssertTrue(setup.flow.problems.contains { $0.contains("keychain") })
        harness.secrets.existenceFailure = nil
        try state.credentialManager.saveHash(.repeating(1, count: 16), for: setup.flow.composed())
        setup.continueFromAuthentication(password: "")
        XCTAssertEqual(setup.flow.step, .localPort, "Retry must check the same identity again without requiring a replacement (#473).")
    }

    func testRefusedPasswordKeepsSheetAndDNSDraftOpenForRetry() async throws {
        let harness = try makeHarness {
            $0.upstreams = [UpstreamProxy(name: "", host: "proxy.example.test", port: 8080, priority: 0)]
            $0.authMode = .ntlmv2
            $0.username = "synthetic"
        }
        let state = await harness.ready()
        XCTAssertTrue(state.isShowingOnboarding, "A confirmed missing password still offers enrollment (#473).")
        let before = try Data(contentsOf: harness.environment.configFile)
        var applied = 0
        harness.secrets.saveFailure = KeychainStoreError.invalidData
        XCTAssertFalse(state.finishPasswordSetup(password: "synthetic") { applied += 1 })
        await state.awaitPendingSave()
        XCTAssertEqual(applied, 0)
        XCTAssertTrue(state.isShowingOnboarding)
        XCTAssertEqual(try Data(contentsOf: harness.environment.configFile), before)
        XCTAssertTrue(harness.secrets.accounts.isEmpty)
        XCTAssertTrue(events(state, named: "auth.credential_notice").isEmpty)
        XCTAssertEqual(events(state, named: "auth.credential_store").last?.detail, "operation=save outcome=refused reason=invalid_payload")
        harness.secrets.saveFailure = nil
        XCTAssertTrue(state.finishPasswordSetup(password: "synthetic") { applied += 1 })
        await state.awaitPendingSave()
        XCTAssertEqual(applied, 1)
        XCTAssertFalse(state.isShowingOnboarding)
        XCTAssertEqual(state.credentialManager.savedCredentialStatus(for: state.config), .saved)
        XCTAssertEqual(events(state, named: "auth.credential_store").last?.detail, "operation=save outcome=saved")
        await harness.settle("the host admitted the credential change") {
            self.events(state, named: "auth.credential_notice").last?.detail == "attempt=1 outcome=admitted exhausted=false"
        }
    }

    func testKerberosSetupDoesNotRequireASavedPassword() async throws {
        let harness = try makeHarness { $0.pacURL = "http://pac.example.test/proxy.pac" }
        let state = await harness.ready()
        state.isShowingOnboarding = true
        state.config.authMode = .systemNegotiated
        harness.secrets.saveFailure = KeychainStoreError.invalidData
        var applied = false
        XCTAssertTrue(state.finishPasswordSetup(password: "") { applied = true })
        XCTAssertTrue(applied)
        XCTAssertFalse(state.isShowingOnboarding)
        XCTAssertTrue(events(state, named: "auth.credential_store").isEmpty)
    }

    func testAPACURLAloneCountsAsConfigured() async throws {
        let harness = try makeHarness { $0.pacURL = "http://pac.example.test/proxy.pac" }
        let state = await harness.ready()
        XCTAssertFalse(state.setup.isPresented)
    }

    // MARK: Skip

    func testSkippingWritesNothing() async throws {
        let harness = try makeHarness()
        let bytes = try Data(contentsOf: harness.environment.configFile)
        let state = await harness.ready()
        state.setup.setUpManually()
        state.setup.flow.upstreamHost = "proxy.example.test"
        state.setup.continueFromUpstream()
        state.setup.close()
        await state.awaitPendingSave()
        XCTAssertFalse(state.setup.isPresented)
        XCTAssertEqual(events(state, named: "setup.skipped").last?.detail, "step=authentication")
        XCTAssertEqual(try Data(contentsOf: harness.environment.configFile), bytes, "nothing the setup had not saved was written")
        XCTAssertTrue(state.config.upstreams.isEmpty, "the drafts are as they were")
    }

    /// Skips the setup in a first launch and returns the record it left; the first app is released before its harness is torn down.
    private func skipInAFirstLaunch() async throws -> SetupState {
        let first = try makeHarness()
        let state = await first.ready()
        XCTAssertTrue(state.setup.isPresented)
        state.setup.close()
        XCTAssertNotNil(first.setupState.state.closedAt)
        XCTAssertFalse(try String(contentsOf: first.environment.configFile, encoding: .utf8).contains("closedAt"),
                       "the skip is app state, never part of an exportable configuration")
        return first.setupState.state
    }

    func testASkipIsRememberedAcrossLaunches() async throws {
        let record = try await skipInAFirstLaunch()
        await harness.tearDown()

        let relaunched = try makeHarness()
        relaunched.setupState.state = record
        let again = await relaunched.ready()
        XCTAssertFalse(again.setup.isPresented, "a skipped setup does not open at launch")
        XCTAssertTrue(events(again, named: "setup.offered").isEmpty)
        again.setup.open(.menu)
        XCTAssertTrue(again.setup.isPresented, "the menu still opens it")
    }

    func testAnUnreadableRecordOffersTheSetupAndSaysWhy() async throws {
        let harness = try makeHarness()
        harness.setupState.loadProblem = "cannot decode setup-state.json"
        let state = await harness.ready()
        XCTAssertTrue(state.setup.isPresented)
        XCTAssertEqual(events(state, named: "setup.state_unreadable").last?.detail, "reason=cannot decode setup-state.json")
    }

    func testARecordThatCannotBeSavedSaysWhy() async throws {
        struct DiskFull: Error, LocalizedError { var errorDescription: String? { "disk full" } }
        let harness = try makeHarness()
        harness.setupState.saveError = DiskFull()
        let state = await harness.ready()
        state.setup.close()
        XCTAssertFalse(state.setup.isPresented)
        XCTAssertEqual(events(state, named: "setup.state_not_saved").last?.detail, "reason=disk full")
        XCTAssertNil(harness.setupState.state.closedAt)
    }

    // MARK: A whole run

    func testAManualRunSavesStartsTestsAndFinishes() async throws {
        let harness = try makeHarness()
        let port = try reserveLoopbackPort()
        let state = await harness.ready()
        await harness.settle("the ticket was read") { state.setup.flow.kerberosTicket != nil || state.setup.flow.step == .welcome }

        await runManualSetup(state, port: port)
        XCTAssertEqual(state.setup.flow.test, .passed(url: AppPreferences.defaultBrowserTestURL, status: 200))
        XCTAssertEqual(harness.fetch.requests, [FakeProxiedFetchProbe.Request(
            url: AppState.defaultSetupTestURL, proxyHost: "127.0.0.1", proxyPort: port
        )], "the fetch went through the local proxy on the chosen port")
        // The fake upstream answers no health check, so recovery may already have begun on the started listener.
        XCTAssertTrue([.running, .degraded, .recovering].contains(state.runtime.runtimeStatus.state),
                      "the test started the proxy with the saved Start; state=\(state.runtime.runtimeStatus.state)")
        let saved = try harness.savedConfig
        XCTAssertEqual(saved.enabledUpstreams.map(\.endpoint), ["proxy.example.test:8080"])
        XCTAssertEqual(saved.localPort, port)
        XCTAssertEqual(saved.authMode, .systemNegotiated)
        XCTAssertEqual(events(state, named: "setup.test_completed").last?.detail, "outcome=passed status=200")

        state.setup.continueFromTest()
        XCTAssertEqual(state.setup.flow.step, .options)
        state.setup.flow.shellEnvironment = true
        state.setup.finish()
        await harness.settle("the summary is up") { state.setup.flow.step == .summary }
        XCTAssertEqual(state.setup.finishReport, FirstRunSetupController.FinishReport(settingsSaved: true, startAtLogin: true))
        XCTAssertTrue(try harness.savedPlatform.manageEnvironmentVariables)
        XCTAssertTrue(try harness.savedPlatform.launchAtLogin)
        XCTAssertTrue(harness.loginItems.isRegistered, "the login item follows the verified write")
        XCTAssertFalse(try harness.savedPlatform.manageSystemProxy, "Point macOS at Conduit stays off unless chosen")

        state.setup.close()
        XCTAssertTrue(events(state, named: "setup.skipped").isEmpty, "Done after the summary is not a skip")
    }

    func testAnNTLMRunSavesThePasswordHashOnlyWhenTheTestSaves() async throws {
        let harness = try makeHarness()
        let port = try reserveLoopbackPort()
        let state = await harness.ready()
        let setup = state.setup
        setup.setUpManually()
        setup.flow.upstreamHost = "proxy.example.test"
        setup.continueFromUpstream()
        setup.flow.authentication = .ntlm
        setup.flow.username = "alice"
        setup.flow.domain = "EXAMPLE"
        setup.continueFromAuthentication(password: "correct horse")
        XCTAssertEqual(setup.flow.step, .localPort)
        XCTAssertTrue(harness.secrets.accounts.isEmpty, "nothing reaches the Keychain before the test")

        setup.flow.localPort = String(port)
        setup.checkPort()
        await harness.settle("the port check answered") { setup.flow.portCheck == .free }
        setup.continueFromLocalPort()
        await harness.settle("the test ended", timeoutMilliseconds: 10_000) { !setup.flow.isTesting && setup.flow.test != .notRun }
        XCTAssertEqual(harness.secrets.accounts, ["EXAMPLE|alice|\(state.config.profileName)"])
        XCTAssertEqual(try harness.savedConfig.authMode, .ntlmv2)
        XCTAssertEqual(setup.flow.savedPassword, .saved, "a second test keeps the saved password")
    }

    // MARK: Port conflict

    func testAHeldPortIsNamedAndAFreeOneIsSuggested() async throws {
        let harness = try makeHarness()
        harness.localPorts.held = [3128: "proxyd (pid 42, /usr/local/bin/proxyd)", 3129: nil]
        let state = await harness.ready()
        let setup = state.setup
        setup.setUpManually()
        setup.flow.upstreamHost = "proxy.example.test"
        setup.continueFromUpstream()
        setup.continueFromAuthentication(password: "")
        XCTAssertEqual(setup.flow.localPort, "3128")
        await harness.settle("the port check answered") { setup.flow.portCheck != .checking && setup.flow.portCheck != .notChecked }
        XCTAssertEqual(setup.flow.portCheck, .inUse(holder: "proxyd (pid 42, /usr/local/bin/proxyd)", suggestion: 3130))
        XCTAssertEqual(events(state, named: "setup.port_checked").last?.detail,
                       "port=3128 outcome=in_use holder_named=true suggestion=3130")
        setup.continueFromLocalPort()
        XCTAssertEqual(setup.flow.step, .localPort, "the test waits until the port is free")

        setup.useSuggestedPort()
        await harness.settle("the suggested port was checked") { setup.flow.portCheck == .free }
        XCTAssertEqual(setup.flow.localPort, "3130")
        XCTAssertTrue(harness.localPorts.inspected.contains(3130))
    }

    // MARK: Test failure

    func testAFailedFetchNamesTheStepAndAllowsContinuing() async throws {
        let harness = try makeHarness()
        harness.fetch.outcome = .tunnelFailed
        let port = try reserveLoopbackPort()
        let state = await harness.ready()

        await runManualSetup(state, port: port)
        guard case .failed(let failure) = state.setup.flow.test else { return XCTFail("the test failed: \(state.setup.flow.test)") }
        XCTAssertEqual(failure.stage, .upstream)
        XCTAssertTrue(failure.summary.contains("proxy.example.test:8080"))
        XCTAssertTrue(events(state, named: "setup.test_completed").contains { ($0.detail ?? "").hasPrefix("outcome=failed stage=upstream") })

        harness.fetch.outcome = .response(status: 200)
        state.setup.runTest()
        await harness.settle("the second test passed") { state.setup.flow.test == .passed(url: AppPreferences.defaultBrowserTestURL, status: 200) }
        XCTAssertEqual(harness.fetch.requests.count, 2)

        state.setup.continueFromTest()
        XCTAssertEqual(state.setup.flow.step, .options)
    }

    func testAProxyThatCannotBindFailsAtTheStart() async throws {
        let harness = try makeHarness()
        let held = try reserveLoopbackPort()
        let listener = try LoopbackListener(port: held)
        defer { listener.close() }
        // The setup's check is a fake that sees the port free, so the Start's own bind failure is what the test reports.
        let state = await harness.ready()
        await runManualSetup(state, port: held)
        guard case .failed(let failure) = state.setup.flow.test else { return XCTFail("the test failed: \(state.setup.flow.test)") }
        XCTAssertEqual(failure.stage, .start)
        XCTAssertTrue(harness.fetch.requests.isEmpty, "nothing was fetched through a proxy that did not start")
    }

    func testARerunThatSavesWithoutApplyingFailsAndNamesTheBlocker() async throws {
        let harness = try makeHarness()
        let port = try reserveLoopbackPort()
        let state = await harness.ready()
        await runManualSetup(state, port: port)
        XCTAssertEqual(state.setup.flow.test, .passed(url: AppPreferences.defaultBrowserTestURL, status: 200))
        state.setup.close()

        var blocked = try harness.savedConfig
        blocked.maxConnections = 0
        XCTAssertFalse(blocked.startBlockingProblems.isEmpty, "the fixture must block a start")
        let file = harness.homeDirectory.appendingPathComponent("blocked.json")
        try CanonicalJSON.encoder(prettyPrinted: true).encode(blocked).write(to: file)

        state.setup.open(.menu)
        state.setup.importConfiguration(from: file)
        XCTAssertEqual(state.setup.flow.step, .authentication)
        state.setup.continueFromAuthentication(password: "")
        await harness.settle("the port check answered") { ![.notChecked, .checking].contains(state.setup.flow.portCheck) }
        state.setup.continueFromLocalPort()
        XCTAssertEqual(state.setup.flow.step, .test)
        await harness.settle("the test ended", timeoutMilliseconds: 10_000) { !state.setup.flow.isTesting && state.setup.flow.test != .notRun }

        guard case .failed(let failure) = state.setup.flow.test else { return XCTFail("the test must fail: \(state.setup.flow.test)") }
        XCTAssertEqual(failure.stage, .start)
        XCTAssertTrue(failure.summary.contains("saved") && failure.summary.contains("maxConnections"), failure.summary)
        XCTAssertEqual(try harness.savedConfig.maxConnections, 0, "the import was saved")
        XCTAssertEqual(harness.fetch.requests.count, 1, "nothing was fetched through the proxy still running the old settings")
    }

    // MARK: Import

    func testAnImportIsCheckedButNotSavedUntilTheTest() async throws {
        let harness = try makeHarness()
        var shared = GenericDefaults.shared.makeConfig()
        shared.upstreams = [UpstreamProxy(name: "team", host: "proxy.example.test", port: 8080, priority: 0)]
        let file = harness.homeDirectory.appendingPathComponent("team.json")
        try CanonicalJSON.encoder(prettyPrinted: true).encode(shared).write(to: file)
        let bytes = try Data(contentsOf: harness.environment.configFile)
        let state = await harness.ready()

        state.setup.importConfiguration(from: file)
        XCTAssertEqual(state.setup.flow.step, .authentication)
        XCTAssertEqual(state.setup.flow.origin, .imported(fileName: "team.json"))
        XCTAssertEqual(events(state, named: "setup.imported").last?.detail, "outcome=accepted upstreams=1 pac=false")
        await state.awaitPendingSave()
        XCTAssertEqual(try Data(contentsOf: harness.environment.configFile), bytes, "an import is saved by the test, not before")

        let broken = harness.homeDirectory.appendingPathComponent("broken.json")
        try Data("not json".utf8).write(to: broken)
        state.setup.back()
        state.setup.importConfiguration(from: broken)
        XCTAssertEqual(state.setup.flow.step, .welcome)
        XCTAssertNotNil(state.setup.flow.importProblem)
        XCTAssertEqual(events(state, named: "setup.imported").last?.detail, "outcome=refused")
    }
}

/// A listening loopback socket that holds a port for a test, closed by `close()`.
private final class LoopbackListener {
    private var fd: Int32

    init(port: Int) throws {
        fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = UInt16(port).bigEndian
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }
}
