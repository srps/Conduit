// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import PlatformMac
import ProxyAuth
import ProxyKernel

/// Runs the first-run setup (decision 0060): it owns the flow value, runs its read-only checks off the main actor, and saves, starts and
/// tests through `AppState`'s own editor and command paths. Every decision is a `setup.*` event, recorded before its log line.
@MainActor
final class FirstRunSetupController: ObservableObject {
    enum Trigger: String {
        case launch
        case menu
    }

    /// Runtime event names kept from one test for its diagnosis; the oldest are dropped first.
    static let maximumTestEvents = 64

    @Published var flow: FirstRunSetup
    @Published private(set) var isPresented = false
    /// Moves on each request to show the setup, so a presenter brings an open window forward.
    @Published private(set) var presentationRequest = 0
    /// What the options screen saved, for the summary. Nil until it ran.
    @Published private(set) var finishReport: FinishReport?

    struct FinishReport: Equatable {
        var settingsSaved: Bool
        var startAtLogin: Bool?
    }

    private let probes: SetupProbes
    private weak var app: AppState?
    /// The NTLM hash of a password entered in this run, until the test saves it to the Keychain.
    private var ntHash: SecretBytes?
    private var testEvents: [String] = []
    private var collectingTestEvents = false
    private var failedFetch: ProxiedFetchOutcome?
    private(set) var testTask: Task<Void, Never>?
    private(set) var finishTask: Task<Void, Never>?
    private let work = PlatformWork(label: "io.github.srps.Conduit.app.setup")

    init(probes: SetupProbes) {
        self.probes = probes
        flow = FirstRunSetup(config: GenericDefaults.shared.makeConfig(), platform: PlatformIntegrationConfig())
    }

    func attach(_ app: AppState) {
        self.app = app
    }

    // MARK: - Presentation

    /// Shows the setup over the saved drafts. A second request while it is up only brings it forward.
    func open(_ trigger: Trigger) {
        guard let app, app.phase == .ready else { return }
        presentationRequest += 1
        guard !isPresented else { return }
        flow = FirstRunSetup(config: app.config, platform: app.platformConfig)
        ntHash = nil
        finishReport = nil
        stopCollectingTestEvents()
        isPresented = true
        record("setup.offered", "trigger=\(trigger.rawValue)")
    }

    /// Skip, the window's close button, or Done on the summary. Nothing the user did not save is changed.
    func close() {
        guard isPresented else { return }
        if flow.step != .summary {
            record("setup.skipped", "step=\(Self.name(flow.step))")
        }
        isPresented = false
        testTask?.cancel()
        ntHash = nil
        stopCollectingTestEvents()
    }

    // MARK: - Steps

    func setUpManually() {
        flow.setUpManually()
    }

    /// The import passes the same configuration boundary as a startup load (`AppState.loadImport`). Nothing is saved until the test.
    func importConfiguration(from url: URL) {
        guard let app else { return }
        do {
            let config = try app.loadImport(from: url)
            flow.imported(config, fileName: url.lastPathComponent)
            record("setup.imported", "outcome=accepted upstreams=\(config.enabledUpstreams.count) pac=\(!config.pacURL.isEmpty)")
            enteredAuthentication()
        } catch {
            flow.importRefused(error.localizedDescription)
            record("setup.imported", "outcome=refused", level: .warning)
        }
    }

    func continueFromUpstream() {
        flow.continueFromUpstream()
        if flow.step == .authentication { enteredAuthentication() }
    }

    /// A non-empty password is hashed here and the plaintext is not kept; the hash reaches the Keychain only when the test saves.
    func continueFromAuthentication(password: String) {
        if flow.authentication == .ntlm, !password.isEmpty {
            do {
                ntHash = try NTLMAuth.ntHash(for: password)
                flow.passwordWasEntered()
            } catch {
                record("setup.credential_refused", "reason=hash_failed", level: .warning)
            }
        }
        flow.continueFromAuthentication()
        if flow.step == .localPort { checkPort() }
    }

    func checkKerberosTicket() {
        let check = probes.kerberosTickets
        Task { @MainActor [weak self, work] in
            let status = await work.run { check.ticketStatus() }
            guard let self else { return }
            self.flow.kerberosChecked(status)
            self.record("setup.kerberos_checked", "ticket=\(status.rawValue)")
        }
    }

    /// Asks whether anything already serves the port. Conduit's own running proxy on it counts as free. The answer is dropped if the
    /// port was edited while the check ran.
    func checkPort() {
        guard let app else { return }
        guard let port = FirstRunSetup.port(flow.localPort) else {
            flow.continueFromLocalPort()
            return
        }
        flow.portCheckStarted()
        let servedByConduit = app.servesProxy(onPort: port)
        let inspector = probes.localPorts
        Task { @MainActor [weak self, work] in
            var report = LocalPortReport.free
            var suggestion: Int?
            if !servedByConduit {
                (report, suggestion) = await work.run { () -> (LocalPortReport, Int?) in
                    let report = inspector.inspect(port: port)
                    guard case .inUse = report else { return (report, nil) }
                    return (report, inspector.firstFreePort(after: port))
                }
            }
            guard let self, self.isPresented, FirstRunSetup.port(self.flow.localPort) == port else { return }
            self.flow.portChecked(report, servedByConduit: servedByConduit, suggestion: suggestion)
            var detail = "port=\(port) outcome=\(self.flow.portCheck.eventOutcome)"
            if case .inUse(let holder, let suggestion) = self.flow.portCheck {
                detail += " holder_named=\(holder != nil) suggestion=\(suggestion.map(String.init) ?? "none")"
            }
            self.record("setup.port_checked", detail, level: self.flow.portIsUsable ? .info : .notice)
        }
    }

    func useSuggestedPort() {
        flow.useSuggestedPort()
        checkPort()
    }

    func continueFromLocalPort() {
        flow.continueFromLocalPort()
        if flow.step == .test { runTest() }
    }

    func continueFromTest() {
        stopCollectingTestEvents()
        flow.continueFromTest()
    }

    func back() {
        if flow.step == .test { stopCollectingTestEvents() }
        flow.back()
    }

    // MARK: - Test

    /// Saves the composed configuration and any new password, starts the proxy unless it already runs (the save applied the values to a
    /// running one), then fetches the test URL through it. One test at a time.
    func runTest() {
        guard let app, !flow.isTesting, testTask == nil else { return }
        testTask = Task { @MainActor [weak self] in
            await self?.test(app)
            self?.testTask = nil
        }
    }

    private func test(_ app: AppState) async {
        testEvents = []
        failedFetch = nil
        collectingTestEvents = true
        flow.testProgressed(.saving)
        let config = flow.composed()
        guard await app.saveSetupDrafts(config: config, platform: app.platformConfig) else {
            return fail(.save, app.lastErrorMessage ?? "the configuration was not saved.")
        }
        if flow.authentication == .ntlm, let hash = ntHash {
            guard app.saveCredentialHash(hash) else {
                return fail(.save, app.lastErrorMessage ?? "the password was not saved to the Keychain.")
            }
            ntHash = nil
            flow.hasSavedPassword = true
        }
        record("setup.applied", "origin=\(Self.name(flow.origin)) route=\(flow.route.rawValue) auth=\(flow.authentication.rawValue) "
            + "port=\(config.localPort)")
        guard !Task.isCancelled else { return }
        flow.testProgressed(.starting)
        switch await app.startProxyForSetup() {
        case .running:
            break
        case .failed(let reason):
            return fail(.start, reason)
        }
        guard !Task.isCancelled else { return }
        flow.testProgressed(.fetching)
        let url = app.setupTestURL
        let outcome = await probes.fetch.fetch(url, proxyHost: config.effectiveClientHost, proxyPort: config.localPort) { event in
            Task { @MainActor [weak app] in app?.recordSetupEvent(event, level: .warning) }
        }
        guard !Task.isCancelled, isPresented else { return }
        if case .response(let status) = outcome, status != 407 {
            flow.testPassed(url: url.absoluteString, status: status)
            stopCollectingTestEvents()
            record("setup.test_completed", "outcome=passed status=\(status)")
        } else {
            failedFetch = outcome
            let failure = flow.diagnose(outcome, events: testEvents)
            flow.testFailed(failure)
            record("setup.test_completed", "outcome=failed stage=\(failure.stage.rawValue)", level: .warning)
        }
    }

    private func fail(_ stage: SetupFailure.Stage, _ reason: String) {
        let failure = FirstRunSetup.failure(stage, reason)
        flow.testFailed(failure)
        stopCollectingTestEvents()
        record("setup.test_completed", "outcome=failed stage=\(stage.rawValue)", level: .warning)
    }

    /// The runtime's events while a test runs, and after a failed fetch until the user moves on: an event that arrives after the fetch
    /// ended can still name the step that failed, and then the shown failure follows it.
    func observe(_ events: [ControlRuntimeEvent]) {
        guard collectingTestEvents, !events.isEmpty else { return }
        testEvents.append(contentsOf: events.map(\.event))
        if testEvents.count > Self.maximumTestEvents { testEvents.removeFirst(testEvents.count - Self.maximumTestEvents) }
        guard let failedFetch, case .failed(let shown) = flow.test else { return }
        let refined = flow.diagnose(failedFetch, events: testEvents)
        guard refined != shown else { return }
        flow.testFailed(refined)
        record("setup.test_completed", "outcome=failed stage=\(refined.stage.rawValue) refined=true", level: .warning)
    }

    private func stopCollectingTestEvents() {
        collectingTestEvents = false
        testEvents = []
        failedFetch = nil
    }

    // MARK: - Finish

    /// Saves the options screen's switches, then the login item on its own (decision 0015), and shows the summary.
    func finish() {
        guard let app, finishTask == nil, flow.step == .options else { return }
        finishTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let platform = self.flow.composedPlatform(app.platformConfig)
            let saved = await app.saveSetupDrafts(config: app.config, platform: platform)
            let login = await app.setLaunchAtLoginForSetup(self.flow.startAtLogin)
            self.finishReport = FinishReport(settingsSaved: saved, startAtLogin: login)
            self.record("setup.finished", "settings_saved=\(saved) login_item=\(login.map { $0 ? "on" : "off" } ?? "not_saved") "
                + "system_proxy=\(platform.manageSystemProxy) shell_environment=\(platform.manageEnvironmentVariables)",
                level: saved && login != nil ? .notice : .warning)
            self.flow.finished()
            self.finishTask = nil
        }
    }

    // MARK: - Helpers

    private func enteredAuthentication() {
        guard let app else { return }
        flow.hasSavedPassword = app.credentialManager.hasSavedCredentials(for: flow.composed())
        if flow.authentication == .kerberos { checkKerberosTicket() }
    }

    /// Kerberos is the default choice, so its ticket is read as soon as the screen shows it.
    func authenticationChanged() {
        if flow.authentication == .ntlm, let app {
            flow.hasSavedPassword = app.credentialManager.hasSavedCredentials(for: flow.composed())
        } else if flow.authentication == .kerberos, flow.kerberosTicket == nil {
            checkKerberosTicket()
        }
    }

    private func record(_ name: String, _ detail: String, level: LogLevel = .notice) {
        app?.recordSetupEvent(RuntimeEvent(kind: .config, event: name, detail: detail), level: level)
    }

    private static func name(_ step: FirstRunSetup.Step) -> String {
        switch step {
        case .welcome: "welcome"
        case .upstream: "upstream"
        case .authentication: "authentication"
        case .localPort: "local_port"
        case .test: "test"
        case .options: "options"
        case .summary: "summary"
        }
    }

    private static func name(_ origin: FirstRunSetup.Origin) -> String {
        switch origin {
        case .manual: "manual"
        case .imported: "import"
        }
    }
}
