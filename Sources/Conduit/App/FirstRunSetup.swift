// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import PlatformMac
import ProxyKernel

/// The first-run setup flow (decision 0060) as a value: the screen that is up, what the user entered and what the checks found. It has no
/// SwiftUI and runs no effect; `FirstRunSetupController` runs the checks, the save and the test, and hands their answers back here.
struct FirstRunSetup: Equatable {
    enum Step: Int, CaseIterable, Equatable {
        case welcome, upstream, authentication, localPort, test, options, summary
    }

    enum Origin: Equatable {
        case manual
        case imported(fileName: String)
    }

    enum Route: String, Equatable {
        case proxy
        case pac
    }

    enum Authentication: String, CaseIterable, Equatable {
        case kerberos
        case ntlm
        case none
    }

    enum PortCheck: Equatable {
        case notChecked
        case checking
        case free
        /// Conduit's own running proxy holds the port.
        case conduit
        case inUse(holder: String?, suggestion: Int?)
        case inconclusive

        var eventOutcome: String {
            switch self {
            case .notChecked, .checking: "not_checked"
            case .free: "free"
            case .conduit: "conduit"
            case .inUse: "in_use"
            case .inconclusive: "inconclusive"
            }
        }
    }

    enum TestStage: Equatable {
        case saving
        case starting
        case fetching
    }

    enum Test: Equatable {
        case notRun
        case running(TestStage)
        case passed(url: String, status: Int)
        case failed(SetupFailure)
    }

    static let defaultUpstreamPort = 8080
    static let defaultLocalPort = 3128

    private(set) var step: Step = .welcome
    private(set) var origin: Origin = .manual
    /// What the result is composed on: the configuration Conduit has, or an imported file's.
    private(set) var base: ProxyConfig
    /// The configuration Conduit had when the setup opened, restored when the user leaves an import for a manual run.
    private let original: ProxyConfig
    var route: Route
    var upstreamHost: String
    var upstreamPort: String
    var pacURL: String
    var authentication: Authentication
    /// Changing the user name or domain forgets the password entered for the previous one, and what the Keychain holds for it.
    var username: String { didSet { if username != oldValue { identityChanged() } } }
    var domain: String { didSet { if domain != oldValue { identityChanged() } } }
    /// A password was entered in this run. The hash stays with the controller, never in this value.
    private(set) var passwordEntered = false
    var savedPassword: SavedCredentialStatus = .missing
    private(set) var kerberosTicket: KerberosTicketStatus?
    var localPort: String {
        didSet { if localPort != oldValue { portCheck = .notChecked } }
    }
    private(set) var portCheck: PortCheck = .notChecked
    private(set) var test: Test = .notRun
    var startAtLogin: Bool
    var pointMacOSAtConduit: Bool
    var shellEnvironment: Bool
    /// Why the current screen cannot continue, in the user's words.
    private(set) var problems: [String] = []
    private(set) var importProblem: String?

    /// Offered at launch only while Conduit has nowhere to send traffic: no enabled upstream and no PAC URL.
    static func isNeeded(by config: ProxyConfig) -> Bool {
        config.enabledUpstreams.isEmpty && config.pacURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(config: ProxyConfig, platform: PlatformIntegrationConfig) {
        self.init(config: config, platform: platform, original: config)
    }

    private init(config: ProxyConfig, platform: PlatformIntegrationConfig, original: ProxyConfig) {
        base = config
        self.original = original
        let first = config.enabledUpstreams.first
        let pac = config.pacURL.trimmingCharacters(in: .whitespacesAndNewlines)
        route = !pac.isEmpty && (first == nil || config.pacRoutingEnabled) ? .pac : .proxy
        upstreamHost = first?.host ?? ""
        upstreamPort = String(first?.port ?? Self.defaultUpstreamPort)
        pacURL = pac
        authentication = switch config.authMode {
        case .ntlmv2: .ntlm
        case .none: .none
        case .systemNegotiated: .kerberos
        }
        username = config.username
        domain = config.domain
        localPort = String(config.localPort == 0 ? Self.defaultLocalPort : config.localPort)
        startAtLogin = platform.launchAtLogin || Self.isNeeded(by: config)
        pointMacOSAtConduit = platform.manageSystemProxy
        shellEnvironment = platform.manageEnvironmentVariables
    }

    /// Where apps reach Conduit: the composed listener's client address and the chosen port, an IPv6 host in brackets.
    var localAddress: String { "\(clientHostLiteral):\(localPort)" }

    var clientHostLiteral: String {
        let host = composed().effectiveClientHost
        return host.contains(":") ? "[\(host)]" : host
    }

    var isTesting: Bool {
        if case .running = test { return true }
        return false
    }

    // MARK: - Welcome

    mutating func setUpManually() {
        if origin != .manual {
            let options = (startAtLogin, pointMacOSAtConduit, shellEnvironment)
            self = FirstRunSetup(config: original, platform: PlatformIntegrationConfig())
            (startAtLogin, pointMacOSAtConduit, shellEnvironment) = options
        }
        importProblem = nil
        go(.upstream)
    }

    /// An import that passed the configuration boundary. Its upstreams, PAC and port are kept; the remaining screens confirm the
    /// credentials and the port, then test.
    mutating func imported(_ config: ProxyConfig, fileName: String) {
        let options = (startAtLogin, pointMacOSAtConduit, shellEnvironment)
        let original = original
        self = FirstRunSetup(config: config, platform: PlatformIntegrationConfig(), original: original)
        (startAtLogin, pointMacOSAtConduit, shellEnvironment) = options
        origin = .imported(fileName: fileName)
        go(.authentication)
    }

    /// A manual run composes onto the configuration as it is when the test saves, so edits made in Settings meanwhile are kept.
    mutating func rebase(onto current: ProxyConfig) {
        if origin == .manual { base = current }
    }

    mutating func importRefused(_ reason: String) {
        importProblem = reason
    }

    // MARK: - Upstream

    mutating func continueFromUpstream() {
        problems = upstreamProblems
        if problems.isEmpty { go(.authentication) }
    }

    var upstreamProblems: [String] {
        var problems: [String] = []
        switch route {
        case .proxy:
            let host = upstreamHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if host.isEmpty {
                problems.append("Enter the proxy server's name, for example proxy.example.com.")
            } else if !(DomainNameSyntax.isValid(host) || IPAddressSyntax.isLiteral(host)) {
                problems.append("“\(host)” is not a host name or an IP address.")
            }
            if Self.port(upstreamPort) == nil {
                problems.append("The proxy port must be a number from 1 to 65535.")
            }
        case .pac:
            let url = pacURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if url.isEmpty {
                problems.append("Enter the PAC file's address, for example http://pac.example.com/proxy.pac.")
            } else {
                do {
                    _ = try PACPreviewTarget.parse(url)
                } catch {
                    problems.append("The PAC address must start with http:// or https:// and must not contain a user name or password.")
                }
            }
        }
        guard problems.isEmpty else { return problems }
        let composed = composed()
        let fields = route == .proxy ? composed.upstreams.indices.map { "upstreams[\($0)].port" } : ["routing.pacURL"]
        return Self.boundaryProblems(in: composed, fields: fields, conflictKeywords: [])
    }

    // MARK: - Authentication

    mutating func kerberosChecked(_ status: KerberosTicketStatus) {
        kerberosTicket = status
    }

    mutating func passwordWasEntered() {
        passwordEntered = true
    }

    mutating func passwordPreparationFailed() {
        passwordEntered = false
        problems = ["Could not prepare the password. Enter it again to retry."]
    }

    private mutating func identityChanged() {
        passwordEntered = false
        savedPassword = .missing
    }

    mutating func continueFromAuthentication() {
        problems = authenticationProblems
        if problems.isEmpty { go(.localPort) }
    }

    var authenticationProblems: [String] {
        guard authentication == .ntlm else { return [] }
        var problems: [String] = []
        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            problems.append("Enter your user name.")
        }
        if !passwordEntered {
            switch savedPassword {
            case .saved: break
            case .missing:
                problems.append("Enter your password. Conduit keeps only its NTLM hash, in your login keychain.")
            case .unavailable:
                problems.append("Check access to your login keychain, then try Continue again.")
            }
        }
        return problems
    }

    // MARK: - Local port

    mutating func portCheckStarted() {
        portCheck = .checking
        problems = []
    }

    mutating func portChecked(_ report: LocalPortReport, servedByConduit: Bool, suggestion: Int?) {
        if servedByConduit {
            portCheck = .conduit
            return
        }
        switch report {
        case .free: portCheck = .free
        case .inUse(let holder): portCheck = .inUse(holder: holder, suggestion: suggestion)
        case .inconclusive: portCheck = .inconclusive
        }
    }

    mutating func useSuggestedPort() {
        guard case .inUse(_, let suggestion?) = portCheck else { return }
        localPort = String(suggestion)
    }

    /// The port check ran and found nothing in the way, or could not tell; the test then shows whether the listener came up.
    var portIsUsable: Bool {
        switch portCheck {
        case .free, .conduit, .inconclusive: true
        case .notChecked, .checking, .inUse: false
        }
    }

    mutating func continueFromLocalPort() {
        problems = localPortProblems
        guard problems.isEmpty else { return }
        guard portIsUsable else {
            problems = ["Another program is using port \(localPort). Stop it, or use another port, then check again."]
            return
        }
        test = .notRun
        go(.test)
    }

    var localPortProblems: [String] {
        guard Self.port(localPort) != nil else { return ["The local port must be a number from 1 to 65535."] }
        return Self.boundaryProblems(in: composed(), fields: ["proxy.port"], conflictKeywords: ["proxy port"])
    }

    // MARK: - Test

    mutating func testProgressed(_ stage: TestStage) {
        test = .running(stage)
    }

    mutating func testPassed(url: String, status: Int) {
        test = .passed(url: url, status: status)
    }

    mutating func testFailed(_ failure: SetupFailure) {
        test = .failed(failure)
    }

    /// A failed test may be passed over: the network the user is on now may not reach the proxy at all.
    mutating func continueFromTest() {
        guard !isTesting, test != .notRun else { return }
        go(.options)
    }

    // MARK: - Options and summary

    mutating func finished() {
        go(.summary)
    }

    mutating func back() {
        switch step {
        case .welcome, .summary: return
        case .upstream: go(.welcome)
        case .authentication: go(origin == .manual ? .upstream : .welcome)
        case .localPort: go(.authentication)
        case .test:
            guard !isTesting else { return }
            go(.localPort)
        case .options: go(.test)
        }
    }

    private mutating func go(_ next: Step) {
        step = next
        problems = []
    }

    // MARK: - Composition

    /// The configuration this run saves: the base with the chosen upstream or PAC URL, authentication and local port. A manual run edits
    /// the first enabled upstream in place, or adds one, so a re-run keeps every other upstream; an imported file's upstreams stand.
    func composed() -> ProxyConfig {
        var config = base
        if origin == .manual {
            switch route {
            case .proxy:
                let host = upstreamHost.trimmingCharacters(in: .whitespacesAndNewlines)
                let port = Self.port(upstreamPort) ?? Self.defaultUpstreamPort
                if let first = config.enabledUpstreams.first, let index = config.upstreams.firstIndex(where: { $0.id == first.id }) {
                    config.upstreams[index].host = host
                    config.upstreams[index].port = port
                } else {
                    config.upstreams.append(UpstreamProxy(name: "", host: host, port: port, priority: config.upstreams.count))
                }
                config.pacRoutingEnabled = false
            case .pac:
                config.pacURL = pacURL.trimmingCharacters(in: .whitespacesAndNewlines)
                config.pacRoutingEnabled = true
            }
        }
        switch authentication {
        case .kerberos:
            config.authMode = .systemNegotiated
        case .ntlm:
            config.authMode = .ntlmv2
            config.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
            config.domain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        case .none:
            config.authMode = .none
        }
        if let port = Self.port(localPort) { config.localPort = port }
        return config
    }

    /// The platform switches the options screen sets. The login item is administration and goes on its own.
    func composedPlatform(_ platform: PlatformIntegrationConfig) -> PlatformIntegrationConfig {
        var platform = platform
        platform.manageSystemProxy = pointMacOSAtConduit
        platform.manageEnvironmentVariables = shellEnvironment
        return platform
    }

    static func port(_ text: String) -> Int? {
        guard let port = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(port) else { return nil }
        return port
    }

    /// The configuration boundary's own verdict on `fields`, and the conflicts that name one of `conflictKeywords`.
    private static func boundaryProblems(in config: ProxyConfig, fields: [String], conflictKeywords: [String]) -> [String] {
        let problems = ConfigFieldProblems(config: config)
        return fields.compactMap { problems.message(for: $0) } + problems.conflicts(mentioning: conflictKeywords)
    }
}

// MARK: - Diagnosis

/// Which part of the path a failed test points at, what the user sees, and what to do about it.
struct SetupFailure: Equatable {
    enum Stage: String, Equatable {
        case save
        case start
        case localProxy = "local_proxy"
        case authentication
        case pac
        case upstream
        case tls
        case timeout
        case network
    }

    let stage: Stage
    let summary: String
    let remedy: String
}

extension FirstRunSetup {
    /// The runtime's events that name the step a failed fetch broke on. They outrank the fetch's own error, which sees only the client's
    /// side of the tunnel.
    static let authenticationFailureEvents: Set<String> = [
        "auth.kerberos_failed", "auth.credentials_unavailable", "auth.credential_outage", "auth.upstream_not_trusted",
        "auth.sign_in_required",
    ]
    static let pacFailureEvents: Set<String> = ["pac.refresh_failed"]
    static let upstreamFailureEvents: Set<String> = [
        "upstream.tunnel_failed", "upstream.exchange_failed", "upstream.circuit_opened", "upstream.response_timeout",
    ]

    /// A failed fetch, read with the runtime events seen since the test began.
    func diagnose(_ outcome: ProxiedFetchOutcome, events: [String]) -> SetupFailure {
        let seen = Set(events)
        if outcome == .proxyAuthenticationRequired || !seen.isDisjoint(with: Self.authenticationFailureEvents) {
            return authenticationFailure
        }
        if composed().pacRoutingEnabled, !composed().pacURL.isEmpty, !seen.isDisjoint(with: Self.pacFailureEvents) {
            return SetupFailure(
                stage: .pac,
                summary: "Conduit could not load the PAC file.",
                remedy: "Check the PAC address, and that this Mac is on the corporate network or VPN. Then test again."
            )
        }
        if outcome == .tunnelFailed || !seen.isDisjoint(with: Self.upstreamFailureEvents) {
            return upstreamFailure
        }
        switch outcome {
        case .tunnelFailed:
            return upstreamFailure
        case .proxyAuthenticationRequired:
            return authenticationFailure
        case .response(let status) where status >= 500:
            return upstreamFailure
        case .response(let status):
            return SetupFailure(
                stage: .network,
                summary: "The website answered with status \(status), which Conduit did not expect.",
                remedy: "Open Events in the Conduit window for details, then test again."
            )
        case .proxyUnreachable:
            return SetupFailure(
                stage: .localProxy,
                summary: "Nothing answered on \(localAddress).",
                remedy: "Conduit's proxy is not listening there. Open Events in the Conduit window to see why, then test again."
            )
        case .tlsFailed:
            return SetupFailure(
                stage: .tls,
                summary: "The request reached the website, but the secure connection failed.",
                remedy: "If your organization inspects HTTPS traffic, its root certificate must be trusted in Keychain Access. Ask your IT "
                    + "department for it, then test again."
            )
        case .timedOut:
            return SetupFailure(
                stage: .timeout,
                summary: "The request took longer than \(Int(SystemProxiedFetchProbe.timeout)) seconds.",
                remedy: "Check this Mac's network connection and the proxy's name and port. Then test again."
            )
        case .failed(let code):
            return SetupFailure(
                stage: .network,
                summary: "The request failed (error \(code)).",
                remedy: "Open Events in the Conduit window for details, then test again."
            )
        }
    }

    private var upstreamFailure: SetupFailure {
        SetupFailure(
            stage: .upstream,
            summary: "Conduit is running, but the request did not get through \(upstreamDescription).",
            remedy: "Check the proxy's name and port, and that this Mac is on the corporate network or VPN. Then test again."
        )
    }

    private var authenticationFailure: SetupFailure {
        switch authentication {
        case .ntlm:
            return SetupFailure(
                stage: .authentication,
                summary: "The proxy did not accept your user name and password.",
                remedy: "Go back to Sign-in, check the user name, domain and password, then test again."
            )
        case .kerberos where kerberosTicket == .absent:
            return SetupFailure(
                stage: .authentication,
                summary: "The proxy asked for Kerberos, and this Mac has no Kerberos ticket.",
                remedy: Self.kerberosTicketHint
            )
        case .none:
            return SetupFailure(
                stage: .authentication,
                summary: "The proxy asked you to sign in, and Conduit is set to send no credentials.",
                remedy: "Go back to Sign-in and choose Kerberos, or NTLM with your user name and password. Then test again."
            )
        case .kerberos:
            return SetupFailure(
                stage: .authentication,
                summary: "The proxy asked for credentials and did not accept what Conduit sent.",
                remedy: "Check that you are signed in to your organization's network, or choose NTLM under Sign-in. Then test again."
            )
        }
    }

    static let kerberosTicketHint = "Sign in to your organization's network or VPN, or run kinit in Terminal (for example kinit "
        + "you@EXAMPLE.COM). Then test again."

    var upstreamDescription: String {
        switch route {
        case .proxy where origin == .manual:
            return "\(upstreamHost.trimmingCharacters(in: .whitespacesAndNewlines)):\(upstreamPort)"
        case .pac where origin == .manual:
            return "the proxies the PAC file names"
        default:
            return base.enabledUpstreams.first.map(\.displayName) ?? "the configured proxies"
        }
    }

    /// One step failed before any request was sent.
    static func notApplied(_ reason: String) -> SetupFailure {
        SetupFailure(
            stage: .start,
            summary: "The settings were saved, but the proxy is not running on them: \(reason)",
            remedy: "Correct it in Settings, or go back and change it. Then test again."
        )
    }

    static func failure(_ stage: SetupFailure.Stage, _ reason: String) -> SetupFailure {
        switch stage {
        case .save:
            SetupFailure(stage: .save, summary: "Conduit could not save the settings: \(reason)", remedy: "Fix the problem, then test again.")
        default:
            SetupFailure(
                stage: stage,
                summary: "The proxy did not start: \(reason)",
                remedy: "If another program holds the port, go back and choose another port. Then test again."
            )
        }
    }
}
