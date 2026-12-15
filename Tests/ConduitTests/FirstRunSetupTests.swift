// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import Conduit
@testable import PlatformMac
@testable import ProxyKernel

/// The first-run setup's flow value (decision 0060): when it is offered, what each screen accepts, what it composes and how a failed
/// test is read. No app, host or machine.
final class FirstRunSetupTests: XCTestCase {
    private func emptyConfig() -> ProxyConfig {
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        return config
    }

    private func manualSetup(_ configure: (inout ProxyConfig) -> Void = { _ in }) -> FirstRunSetup {
        var config = emptyConfig()
        configure(&config)
        var setup = FirstRunSetup(config: config, platform: PlatformIntegrationConfig())
        setup.setUpManually()
        return setup
    }

    // MARK: When it is offered

    func testItIsOfferedOnlyWhileNoUpstreamIsEnabledAndNoPACIsSet() {
        XCTAssertTrue(FirstRunSetup.isNeeded(by: emptyConfig()), "a new install has nowhere to send traffic")

        var disabledOnly = emptyConfig()
        disabledOnly.upstreams = [UpstreamProxy(name: "", host: "proxy.example.com", port: 8080, enabled: false, priority: 0)]
        XCTAssertTrue(FirstRunSetup.isNeeded(by: disabledOnly), "a disabled upstream carries no traffic")

        var blankPAC = emptyConfig()
        blankPAC.pacURL = "   "
        XCTAssertTrue(FirstRunSetup.isNeeded(by: blankPAC), "a blank PAC URL is no PAC")

        var upstream = emptyConfig()
        upstream.upstreams = [UpstreamProxy(name: "", host: "proxy.example.com", port: 8080, priority: 0)]
        XCTAssertFalse(FirstRunSetup.isNeeded(by: upstream))

        var pac = emptyConfig()
        pac.pacURL = "http://pac.example.com/proxy.pac"
        XCTAssertFalse(FirstRunSetup.isNeeded(by: pac))
    }

    func testANewInstallStartsOnTheDropInDefaults() {
        let setup = FirstRunSetup(config: emptyConfig(), platform: PlatformIntegrationConfig())
        XCTAssertEqual(setup.step, .welcome)
        XCTAssertEqual(setup.route, .proxy)
        XCTAssertEqual(setup.upstreamPort, "8080")
        XCTAssertEqual(setup.localPort, "3128", "an ephemeral port is not offered; 3128 is the port other local proxies use")
        XCTAssertEqual(setup.authentication, .kerberos)
        XCTAssertTrue(setup.startAtLogin, "start at login is on for a first run")
        XCTAssertFalse(setup.pointMacOSAtConduit)
        XCTAssertFalse(setup.shellEnvironment)
    }

    func testARerunStartsFromWhatIsSaved() {
        var config = emptyConfig()
        config.localPort = 3130
        config.authMode = .ntlmv2
        config.upstreams = [UpstreamProxy(name: "", host: "proxy.example.com", port: 8081, priority: 0)]
        let setup = FirstRunSetup(config: config, platform: PlatformIntegrationConfig(manageSystemProxy: true))
        XCTAssertEqual(setup.upstreamHost, "proxy.example.com")
        XCTAssertEqual(setup.upstreamPort, "8081")
        XCTAssertEqual(setup.localPort, "3130")
        XCTAssertEqual(setup.authentication, .ntlm)
        XCTAssertTrue(setup.pointMacOSAtConduit)
        XCTAssertFalse(setup.startAtLogin, "a re-run keeps the saved login item")
    }

    // MARK: Upstream

    func testTheUpstreamScreenRefusesWhatTheProxyCannotUse() {
        var setup = manualSetup()
        setup.continueFromUpstream()
        XCTAssertEqual(setup.step, .upstream)
        XCTAssertFalse(setup.problems.isEmpty, "an empty host is refused")

        setup.upstreamHost = "not a host"
        setup.continueFromUpstream()
        XCTAssertEqual(setup.step, .upstream)

        setup.upstreamHost = "proxy.example.com"
        setup.upstreamPort = "0"
        setup.continueFromUpstream()
        XCTAssertEqual(setup.step, .upstream, "port 0 is no proxy port")

        setup.upstreamPort = "8080"
        setup.continueFromUpstream()
        XCTAssertEqual(setup.step, .authentication)
        XCTAssertTrue(setup.problems.isEmpty)
    }

    func testAnIPLiteralUpstreamIsAccepted() {
        var setup = manualSetup()
        setup.upstreamHost = "192.0.2.10"
        setup.continueFromUpstream()
        XCTAssertEqual(setup.step, .authentication)
    }

    func testThePACAddressMustBeHTTPWithoutCredentials() {
        var setup = manualSetup()
        setup.route = .pac
        for refused in ["", "ftp://pac.example.com/proxy.pac", "http://user:secret@pac.example.com/proxy.pac", "pac.example.com"] {
            setup.pacURL = refused
            setup.continueFromUpstream()
            XCTAssertEqual(setup.step, .upstream, "\(refused) is refused")
            XCTAssertFalse(setup.problems.isEmpty)
            XCTAssertFalse(setup.problems.joined().contains("secret"), "a refused URL's password is never echoed")
        }
        setup.pacURL = "https://pac.example.com/proxy.pac"
        setup.continueFromUpstream()
        XCTAssertEqual(setup.step, .authentication)
    }

    // MARK: Composition

    func testAManualRunAddsTheUpstreamAndTheChosenPort() {
        var setup = manualSetup()
        setup.upstreamHost = " proxy.example.com "
        setup.upstreamPort = "8080"
        setup.localPort = "3129"
        let config = setup.composed()
        XCTAssertEqual(config.enabledUpstreams.map(\.endpoint), ["proxy.example.com:8080"])
        XCTAssertEqual(config.localPort, 3129)
        XCTAssertEqual(config.authMode, .systemNegotiated)
        XCTAssertFalse(FirstRunSetup.isNeeded(by: config), "the result is configured, so the setup is not offered at the next launch")
        XCTAssertTrue(config.validate().isEmpty, "the composed configuration passes the boundary: \(config.validate())")
    }

    func testARerunEditsTheFirstEnabledUpstreamAndKeepsTheOthers() {
        let backup = UpstreamProxy(name: "backup", host: "backup.example.com", port: 3128, priority: 1)
        var setup = manualSetup {
            $0.upstreams = [
                UpstreamProxy(name: "off", host: "old.example.com", port: 80, enabled: false, priority: 0),
                UpstreamProxy(name: "main", host: "main.example.com", port: 8080, priority: 0),
                backup,
            ]
        }
        XCTAssertEqual(setup.upstreamHost, "main.example.com")
        setup.upstreamHost = "proxy.example.com"
        let config = setup.composed()
        XCTAssertEqual(config.upstreams.count, 3)
        XCTAssertEqual(config.upstreams[1].host, "proxy.example.com")
        XCTAssertEqual(config.upstreams[1].name, "main")
        XCTAssertEqual(config.upstreams[2], backup)
        XCTAssertEqual(config.upstreams[0].host, "old.example.com")
    }

    func testAPACRunSetsTheURLAndTurnsPACRoutingOn() {
        var setup = manualSetup { $0.pacRoutingEnabled = false }
        setup.route = .pac
        setup.pacURL = "http://pac.example.com/proxy.pac"
        let config = setup.composed()
        XCTAssertEqual(config.pacURL, "http://pac.example.com/proxy.pac")
        XCTAssertTrue(config.pacRoutingEnabled)
        XCTAssertTrue(config.upstreams.isEmpty)
    }

    func testEachSignInChoiceMapsToAnAuthMode() {
        var setup = manualSetup { $0.authMode = .ntlmv2 }
        setup.authentication = .ntlm
        setup.username = " alice "
        setup.domain = "EXAMPLE"
        var config = setup.composed()
        XCTAssertEqual(config.authMode, .ntlmv2)
        XCTAssertEqual(config.username, "alice")
        XCTAssertEqual(config.domain, "EXAMPLE")

        setup.authentication = .none
        config = setup.composed()
        XCTAssertEqual(config.authMode, .systemNegotiated, "Conduit answers only a proxy that asks, so none needs no mode of its own")

        setup.authentication = .kerberos
        XCTAssertEqual(setup.composed().authMode, .systemNegotiated)
    }

    func testTheOptionsComposeOnlyTheirOwnSwitches() {
        var setup = manualSetup()
        setup.pointMacOSAtConduit = true
        setup.shellEnvironment = true
        let platform = setup.composedPlatform(PlatformIntegrationConfig(manageSystemDNS: true, launchAtLogin: false))
        XCTAssertTrue(platform.manageSystemProxy)
        XCTAssertTrue(platform.manageEnvironmentVariables)
        XCTAssertTrue(platform.manageSystemDNS, "a switch the setup does not show is kept")
        XCTAssertFalse(platform.launchAtLogin, "the login item is administration and is written on its own")
    }

    // MARK: Import

    func testAnImportKeepsTheFilesUpstreamsAndGoesToSignIn() {
        var setup = FirstRunSetup(config: emptyConfig(), platform: PlatformIntegrationConfig())
        var imported = emptyConfig()
        imported.upstreams = [UpstreamProxy(name: "a", host: "a.example.com", port: 8080, priority: 0),
                              UpstreamProxy(name: "b", host: "b.example.com", port: 8080, priority: 1)]
        imported.localPort = 3128
        setup.imported(imported, fileName: "team.json")
        XCTAssertEqual(setup.step, .authentication)
        XCTAssertEqual(setup.origin, .imported(fileName: "team.json"))
        XCTAssertEqual(setup.composed().upstreams, imported.upstreams, "an imported file's upstreams stand")
        XCTAssertTrue(setup.startAtLogin, "the options chosen before the import are kept")
        setup.back()
        XCTAssertEqual(setup.step, .welcome, "an import has no upstream screen to go back to")
    }

    func testARefusedImportStaysOnWelcomeWithItsReason() {
        var setup = FirstRunSetup(config: emptyConfig(), platform: PlatformIntegrationConfig())
        setup.importRefused("The file is not JSON.")
        XCTAssertEqual(setup.step, .welcome)
        XCTAssertEqual(setup.importProblem, "The file is not JSON.")
        setup.setUpManually()
        XCTAssertNil(setup.importProblem)
    }

    // MARK: Sign-in

    func testNTLMNeedsAUserNameAndAPassword() {
        var setup = manualSetup()
        setup.upstreamHost = "proxy.example.com"
        setup.continueFromUpstream()
        setup.authentication = .ntlm
        setup.username = ""
        setup.continueFromAuthentication()
        XCTAssertEqual(setup.step, .authentication)
        XCTAssertEqual(setup.problems.count, 2)

        setup.username = "alice"
        setup.hasSavedPassword = true
        setup.continueFromAuthentication()
        XCTAssertEqual(setup.step, .localPort, "a saved password is kept")

        setup.back()
        setup.hasSavedPassword = false
        setup.passwordWasEntered()
        setup.continueFromAuthentication()
        XCTAssertEqual(setup.step, .localPort)
    }

    func testKerberosContinuesWithoutATicket() {
        var setup = manualSetup()
        setup.upstreamHost = "proxy.example.com"
        setup.continueFromUpstream()
        setup.kerberosChecked(.absent)
        setup.continueFromAuthentication()
        XCTAssertEqual(setup.step, .localPort, "the ticket may come with the VPN; the screen says how to get one")
    }

    // MARK: Local port

    private func atLocalPort() -> FirstRunSetup {
        var setup = manualSetup()
        setup.upstreamHost = "proxy.example.com"
        setup.continueFromUpstream()
        setup.continueFromAuthentication()
        XCTAssertEqual(setup.step, .localPort)
        return setup
    }

    func testAHeldPortBlocksTheTestAndOffersTheSuggestion() {
        var setup = atLocalPort()
        setup.portCheckStarted()
        setup.portChecked(.inUse(holder: "cntlm (pid 42)"), servedByConduit: false, suggestion: 3129)
        XCTAssertEqual(setup.portCheck, .inUse(holder: "cntlm (pid 42)", suggestion: 3129))
        XCTAssertFalse(setup.portIsUsable)
        setup.continueFromLocalPort()
        XCTAssertEqual(setup.step, .localPort)
        XCTAssertFalse(setup.problems.isEmpty)

        setup.useSuggestedPort()
        XCTAssertEqual(setup.localPort, "3129")
        XCTAssertEqual(setup.portCheck, .notChecked, "the new port has not been checked yet")
        setup.portChecked(.free, servedByConduit: false, suggestion: nil)
        setup.continueFromLocalPort()
        XCTAssertEqual(setup.step, .test)
    }

    func testConduitsOwnListenerAndAnInconclusiveCheckLetTheTestDecide() {
        var setup = atLocalPort()
        setup.portChecked(.inUse(holder: "Conduit"), servedByConduit: true, suggestion: nil)
        XCTAssertEqual(setup.portCheck, .conduit)
        XCTAssertTrue(setup.portIsUsable)
        setup.portChecked(.inconclusive, servedByConduit: false, suggestion: nil)
        XCTAssertTrue(setup.portIsUsable)
    }

    func testEditingThePortDropsTheCheck() {
        var setup = atLocalPort()
        setup.portChecked(.free, servedByConduit: false, suggestion: nil)
        setup.localPort = "3140"
        XCTAssertEqual(setup.portCheck, .notChecked)
        setup.localPort = "70000"
        setup.portChecked(.free, servedByConduit: false, suggestion: nil)
        setup.continueFromLocalPort()
        XCTAssertEqual(setup.step, .localPort, "a port past 65535 is refused")
    }

    // MARK: Test

    func testTheTestScreenWaitsForAResultThenAllowsContinuingPastAFailure() {
        var setup = atLocalPort()
        setup.portChecked(.free, servedByConduit: false, suggestion: nil)
        setup.continueFromLocalPort()
        setup.continueFromTest()
        XCTAssertEqual(setup.step, .test, "no test has run")
        setup.testProgressed(.fetching)
        setup.continueFromTest()
        setup.back()
        XCTAssertEqual(setup.step, .test, "nothing moves while the test runs")
        setup.testFailed(SetupFailure(stage: .upstream, summary: "s", remedy: "r"))
        setup.continueFromTest()
        XCTAssertEqual(setup.step, .options, "the network the user is on may not reach the proxy yet")
        setup.finished()
        XCTAssertEqual(setup.step, .summary)
        setup.back()
        XCTAssertEqual(setup.step, .summary, "the summary has no way back")
    }

    // MARK: Diagnosis

    func testAnAuthenticationEventOutranksTheFetchsOwnError() {
        var setup = manualSetup()
        setup.upstreamHost = "proxy.example.com"
        let failure = setup.diagnose(.tunnelFailed, events: ["upstream.tunnel_failed", "auth.kerberos_failed"])
        XCTAssertEqual(failure.stage, .authentication)
    }

    func testAKerberosFailureWithoutATicketSaysHowToGetOne() {
        var setup = manualSetup()
        setup.kerberosChecked(.absent)
        let failure = setup.diagnose(.proxyAuthenticationRequired, events: [])
        XCTAssertEqual(failure.stage, .authentication)
        XCTAssertTrue(failure.remedy.contains("kinit"))
    }

    func testNTLMAuthenticationFailurePointsAtTheCredentials() {
        var setup = manualSetup()
        setup.authentication = .ntlm
        let failure = setup.diagnose(.failed(code: -1), events: ["auth.credentials_unavailable"])
        XCTAssertEqual(failure.stage, .authentication)
        XCTAssertTrue(failure.remedy.contains("password"))
    }

    func testAnUpstreamFailureNamesTheProxy() {
        var setup = manualSetup()
        setup.upstreamHost = "proxy.example.com"
        setup.upstreamPort = "8080"
        let failure = setup.diagnose(.failed(code: -1005), events: ["upstream.exchange_failed"])
        XCTAssertEqual(failure.stage, .upstream)
        XCTAssertTrue(failure.summary.contains("proxy.example.com:8080"))
    }

    func testAPACFailureIsNamedOnlyForAPACRoute() {
        var setup = manualSetup()
        setup.route = .pac
        setup.pacURL = "http://pac.example.com/proxy.pac"
        XCTAssertEqual(setup.diagnose(.tunnelFailed, events: ["pac.refresh_failed"]).stage, .pac)
        setup.route = .proxy
        XCTAssertEqual(setup.diagnose(.tunnelFailed, events: ["pac.refresh_failed"]).stage, .upstream)
    }

    func testTheFetchsOwnErrorNamesTheStageWhenNoEventDoes() {
        let setup = manualSetup()
        XCTAssertEqual(setup.diagnose(.proxyUnreachable, events: []).stage, .localProxy)
        XCTAssertEqual(setup.diagnose(.tlsFailed, events: []).stage, .tls)
        XCTAssertEqual(setup.diagnose(.timedOut, events: []).stage, .timeout)
        XCTAssertEqual(setup.diagnose(.tunnelFailed, events: []).stage, .upstream)
        XCTAssertEqual(setup.diagnose(.failed(code: -1), events: ["proxy.starting"]).stage, .network)
    }

    func testAFailedFetchIsClassifiedFromCFNetworksErrors() {
        let tunnel = NSError(domain: kCFErrorDomainCFNetwork as String, code: Int(CFNetworkErrors.cfErrorHTTPSProxyConnectionFailure.rawValue))
        XCTAssertEqual(SystemProxiedFetchProbe.classify(tunnel), .tunnelFailed)
        let streamTunnel = NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown, userInfo: ["_kCFStreamErrorCodeKey": 310])
        XCTAssertEqual(SystemProxiedFetchProbe.classify(streamTunnel), .tunnelFailed)
        XCTAssertEqual(SystemProxiedFetchProbe.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)), .proxyUnreachable)
        XCTAssertEqual(SystemProxiedFetchProbe.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)), .tlsFailed)
        XCTAssertEqual(SystemProxiedFetchProbe.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)), .timedOut)
    }

    // MARK: Presentation rules

    func testTheTestStagesReadInOrder() {
        XCTAssertEqual(FirstRunSetupView.state(of: .saving, in: .running(.starting)), .passed)
        XCTAssertEqual(FirstRunSetupView.state(of: .starting, in: .running(.starting)), .running)
        XCTAssertEqual(FirstRunSetupView.state(of: .fetching, in: .running(.starting)), .waiting)
        let start = FirstRunSetup.Test.failed(SetupFailure(stage: .start, summary: "", remedy: ""))
        XCTAssertEqual(FirstRunSetupView.state(of: .saving, in: start), .passed)
        XCTAssertEqual(FirstRunSetupView.state(of: .starting, in: start), .failed)
        XCTAssertEqual(FirstRunSetupView.state(of: .fetching, in: start), .waiting)
        XCTAssertEqual(FirstRunSetupView.state(of: .fetching, in: .passed(url: "https://example.com/", status: 200)), .passed)
    }
}
