// SPDX-License-Identifier: Apache-2.0
import AppKit
import Combine
import PlatformMac
import ProxyKernel
import SwiftUI
import UniformTypeIdentifiers

/// The first-run setup window's content (decision 0060). It shows `FirstRunSetupController.flow` and calls the controller; every
/// decision is the controller's.
struct FirstRunSetupView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var setup: FirstRunSetupController
    /// Hashed and dropped when the sign-in screen continues; never stored in the flow.
    @State private var password = ""

    static let size = CGSize(width: 600, height: 540)

    init(setup: FirstRunSetupController) {
        _setup = ObservedObject(wrappedValue: setup)
    }

    private var flow: FirstRunSetup { setup.flow }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }

    // MARK: - Frame

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let position = Self.position(of: flow.step) {
                Text("Step \(position) of \(Self.numberedSteps.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(Self.title(of: flow.step))
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private var content: some View {
        switch flow.step {
        case .welcome: welcome
        case .upstream: upstream
        case .authentication: authentication
        case .localPort: localPort
        case .test: test
        case .options: options
        case .summary: summary
        }
    }

    private var footer: some View {
        HStack {
            if flow.step != .summary {
                Button("Skip Setup") { setup.close() }
                    .help("Close setup and leave Conduit as it is. Choose Set Up Conduit… in the menu to come back.")
            }
            Spacer()
            if ![.welcome, .summary].contains(flow.step) {
                Button("Back") { setup.back() }
                    .disabled(flow.isTesting || setup.finishTask != nil)
            }
            primaryButton
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch flow.step {
        case .welcome:
            EmptyView()
        case .upstream:
            Button("Continue") { setup.continueFromUpstream() }
                .keyboardShortcut(.defaultAction)
        case .authentication:
            Button("Continue") {
                setup.continueFromAuthentication(password: password)
                if setup.flow.step != .authentication { password = "" }
            }
            .keyboardShortcut(.defaultAction)
        case .localPort:
            Button("Continue") { setup.continueFromLocalPort() }
                .keyboardShortcut(.defaultAction)
                .disabled(!flow.portIsUsable)
        case .test:
            Button(Self.testPassed(flow.test) ? "Continue" : "Continue Anyway") { setup.continueFromTest() }
                .keyboardShortcut(.defaultAction)
                .disabled(flow.isTesting || flow.test == .notRun)
        case .options:
            Button("Finish Setup") { setup.finish() }
                .keyboardShortcut(.defaultAction)
                .disabled(setup.finishTask != nil)
        case .summary:
            Button("Done") { setup.close() }
                .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - Welcome

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Conduit runs a proxy on this Mac that signs in to your organization's proxy for your apps. "
                + "Answer a few questions, and Conduit tests the result before you finish.")
                .fixedSize(horizontal: false, vertical: true)
            choice(
                "Import a Configuration File…",
                detail: "Use a file a colleague exported from Conduit (Settings > General > Export).",
                symbol: "square.and.arrow.down"
            ) { chooseImportFile() }
            choice(
                "Set Up Manually",
                detail: "Enter your organization's proxy server or PAC file address.",
                symbol: "slider.horizontal.3"
            ) { setup.setUpManually() }
            if let problem = flow.importProblem {
                problemLabel("The file was not imported: \(problem)")
            }
        }
    }

    private func choice(_ title: String, detail: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.title2)
                    .frame(width: 32)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityHint(detail)
    }

    private func chooseImportFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.message = "Choose a Conduit configuration file."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            setup.importConfiguration(from: url)
        }
    }

    // MARK: - Upstream

    private var upstream: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Where should Conduit send your traffic? Use the same proxy your current setup uses. A local proxy helper names it "
                + "in its configuration file as its parent or upstream proxy.")
                .fixedSize(horizontal: false, vertical: true)
            Picker("Route", selection: $setup.flow.route) {
                Text("Proxy server").tag(FirstRunSetup.Route.proxy)
                Text("PAC file").tag(FirstRunSetup.Route.pac)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Route traffic through")
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                switch flow.route {
                case .proxy:
                    field("Host") {
                        TextField("Host", text: $setup.flow.upstreamHost, prompt: Text("proxy.example.com"))
                            .accessibilityLabel("Proxy host")
                    }
                    field("Port") {
                        TextField("Port", text: $setup.flow.upstreamPort, prompt: Text(String(FirstRunSetup.defaultUpstreamPort)))
                            .frame(width: 100)
                            .accessibilityLabel("Proxy port")
                    }
                case .pac:
                    field("PAC URL") {
                        TextField("PAC URL", text: $setup.flow.pacURL, prompt: Text("http://pac.example.com/proxy.pac"))
                            .accessibilityLabel("PAC URL")
                    }
                }
            }
            .labelsHidden()
            .onSubmit { setup.continueFromUpstream() }
            problems
            Text("You can add more proxies later under Upstreams & Routing.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Authentication

    private var authentication: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("How does your organization's proxy check who you are?")
            Picker("Sign-in", selection: $setup.flow.authentication) {
                Text("Kerberos (recommended)").tag(FirstRunSetup.Authentication.kerberos)
                Text("NTLM with user name and password").tag(FirstRunSetup.Authentication.ntlm)
                Text("None").tag(FirstRunSetup.Authentication.none)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityLabel("Sign-in method")
            .onChange(of: flow.authentication) { _, _ in setup.authenticationChanged() }
            switch flow.authentication {
            case .kerberos: kerberos
            case .ntlm: ntlm
            case .none: note("Only if your proxy does not ask you to sign in.")
            }
            problems
        }
    }

    @ViewBuilder
    private var kerberos: some View {
        note("Conduit uses the Kerberos ticket you get when you sign in to your organization's network. No password is stored.")
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch flow.kerberosTicket {
            case nil:
                ProgressView().controlSize(.small)
                Text("Checking for a Kerberos ticket…")
            case .present?:
                statusIcon(.passed)
                Text("A Kerberos ticket is available.")
            case .absent?:
                statusIcon(.warning)
                VStack(alignment: .leading, spacing: 4) {
                    Text("This Mac has no Kerberos ticket right now.")
                    note(FirstRunSetup.kerberosTicketHint)
                }
            case .unknown?:
                statusIcon(.warning)
                Text("Conduit could not check for a Kerberos ticket.")
            }
            Spacer(minLength: 0)
            if flow.kerberosTicket != nil {
                Button("Check Again") { setup.checkKerberosTicket() }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var ntlm: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            field("User name") {
                TextField("User name", text: $setup.flow.username)
                    .textContentType(.username)
                    .accessibilityLabel("User name")
            }
            field("Domain") {
                TextField("Domain", text: $setup.flow.domain, prompt: Text("Optional, for example EXAMPLE"))
                    .accessibilityLabel("Domain")
            }
            field("Password") {
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .accessibilityLabel("Password")
            }
        }
        .labelsHidden()
        switch flow.savedPassword {
        case .saved:
            note("A password is already saved for this user. Leave the field empty to keep it.")
        case .missing:
            note("Conduit stores only the password's NTLM hash, in your login keychain.")
        case .unavailable:
            note("Conduit could not check for a saved password. Leave the field empty to retry, or enter a replacement.")
        }
    }

    // MARK: - Local port

    private var localPort: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Apps connect to Conduit at 127.0.0.1 on this port. Port 3128 is the usual one, so apps already set to "
                + "127.0.0.1:3128 need no change.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Port", text: $setup.flow.localPort, prompt: Text(String(FirstRunSetup.defaultLocalPort)))
                    .frame(width: 100)
                    .accessibilityLabel("Local port")
                    .onSubmit { setup.checkPort() }
                Button("Check Again") { setup.checkPort() }
                    .disabled(flow.portCheck == .checking)
            }
            portStatus
            problems
        }
    }

    @ViewBuilder
    private var portStatus: some View {
        switch flow.portCheck {
        case .notChecked:
            note("Click Check Again to see whether the port is free.")
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking port \(flow.localPort)…")
            }
        case .free:
            Label { Text("Port \(flow.localPort) is free.") } icon: { statusIcon(.passed) }
        case .conduit:
            Label { Text("Conduit already serves port \(flow.localPort).") } icon: { statusIcon(.passed) }
        case .inconclusive:
            Label {
                Text("Conduit could not tell whether port \(flow.localPort) is free. The test shows whether the proxy starts there.")
            } icon: { statusIcon(.warning) }
        case .inUse(let holder, let suggestion):
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    Text("Port \(flow.localPort) is in use by \(holder ?? "another program").")
                } icon: { statusIcon(.failed) }
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("If it is the local proxy you are replacing, stop it yourself: quit it, or stop its service. "
                            + "Then click Check Again. Conduit never stops another program.")
                            .fixedSize(horizontal: false, vertical: true)
                        if let suggestion {
                            Divider()
                            HStack {
                                Text("Or keep it running and use another port. Apps then need \(flow.clientHostLiteral):\(String(suggestion)).")
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 8)
                                Button("Use Port \(String(suggestion))") { setup.useSuggestedPort() }
                            }
                        }
                    }
                    .padding(4)
                }
            }
        }
    }

    // MARK: - Test

    private var test: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Conduit saves these settings, starts its proxy on \(flow.localAddress), and fetches "
                + "\(appState.setupTestURL.absoluteString) through it.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                stageRow("Save the settings", stage: .saving)
                stageRow("Start the proxy", stage: .starting)
                stageRow("Fetch a web page through it", stage: .fetching)
            }
            switch flow.test {
            case .passed(let url, let status):
                Label {
                    Text("Conduit works. \(url) answered through \(flow.localAddress) (HTTP \(String(status))).")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: { statusIcon(.passed) }
                .font(.headline)
            case .failed(let failure):
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label { Text(failure.summary).font(.headline) } icon: { statusIcon(.failed) }
                        Text(failure.remedy).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Test Again") { setup.runTest() }
                            Button("Open Events") { openEvents() }
                        }
                    }
                    .padding(4)
                }
            case .notRun, .running:
                EmptyView()
            }
        }
    }

    private func stageRow(_ title: String, stage: FirstRunSetup.TestStage) -> some View {
        HStack(spacing: 8) {
            switch Self.state(of: stage, in: flow.test) {
            case .waiting:
                Image(systemName: "circle").foregroundStyle(.tertiary).accessibilityHidden(true)
            case .running:
                ProgressView().controlSize(.small)
            case .passed:
                statusIcon(.passed)
            case .failed:
                statusIcon(.failed)
            }
            Text(title)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Self.state(of: stage, in: flow.test).label)
    }

    private func openEvents() {
        appState.selectedSection = .events
        AppWindowPresentation.prepareForAppWindow()
        _ = AppWindowPresentation.openAppWindowFromMenu()
        appState.selectedSection = .events
    }

    // MARK: - Options

    private var options: some View {
        VStack(alignment: .leading, spacing: 16) {
            Form {
                Section {
                    Toggle("Launch at login", isOn: $setup.flow.startAtLogin)
                }
                Section {
                    Toggle("Point macOS at Conduit", isOn: $setup.flow.pointMacOSAtConduit)
                    note("Sets the system proxy to \(flow.localAddress) for your network services, and restores your settings "
                        + "when Conduit stops. Apps already set to \(flow.localAddress) need nothing. This needs Conduit's "
                        + "privileged helper, which asks for an administrator password once.")
                    if flow.pointMacOSAtConduit {
                        LabeledContent("Privileged helper") {
                            HStack {
                                Text(HelperStatusPresentation.label(for: appState.helperStatus))
                                    .foregroundStyle(.secondary)
                                if let action = HelperStatusPresentation.primaryActionTitle(for: appState.helperStatus) {
                                    Button(action) { appState.installHelper() }
                                }
                            }
                        }
                    }
                }
                Section {
                    Toggle("Set proxy variables for Terminal", isOn: $setup.flow.shellEnvironment)
                    note("Sets HTTP_PROXY, HTTPS_PROXY and NO_PROXY for new Terminal sessions, for command-line tools that read them.")
                }
            }
            .formStyle(.grouped)
            if setup.finishTask != nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Saving…")
                }
            }
        }
    }

    // MARK: - Summary

    private var summary: some View {
        VStack(alignment: .leading, spacing: 16) {
            Form {
                LabeledContent("Proxy", value: flow.upstreamDescription)
                LabeledContent("Sign-in", value: Self.describe(flow.authentication, username: flow.username))
                LabeledContent("Local proxy", value: "\(flow.localAddress)")
                LabeledContent("Test", value: Self.testPassed(flow.test) ? "Passed" : "Not passed")
                LabeledContent("Launch at login", value: Self.describe(setup.finishReport?.startAtLogin))
                LabeledContent("macOS proxy settings", value: flow.pointMacOSAtConduit ? "Managed by Conduit" : "Unchanged")
                LabeledContent("Terminal variables", value: flow.shellEnvironment ? "Set by Conduit" : "Unchanged")
            }
            .formStyle(.grouped)
            if setup.finishReport?.settingsSaved == false {
                problemLabel("The options were not saved. Set them in Conduit's settings.")
            }
            Text("Conduit lives in the menu bar. Click its icon to turn the proxy on or off. To run this setup again, choose Set Up "
                + "Conduit… from that menu.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Shared pieces

    private func field<Field: View>(_ label: String, @ViewBuilder _ control: () -> Field) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
                .accessibilityHidden(true)
            control()
        }
    }

    @ViewBuilder
    private var problems: some View {
        ForEach(flow.problems, id: \.self) { problemLabel($0) }
    }

    private func problemLabel(_ text: String) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { statusIcon(.failed) }
            .foregroundStyle(.red)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private enum Mark { case passed, warning, failed }

    private func statusIcon(_ mark: Mark) -> some View {
        Group {
            switch mark {
            case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Presentation rules

    static let numberedSteps: [FirstRunSetup.Step] = [.upstream, .authentication, .localPort, .test, .options]

    static func position(of step: FirstRunSetup.Step) -> Int? {
        numberedSteps.firstIndex(of: step).map { $0 + 1 }
    }

    static func title(of step: FirstRunSetup.Step) -> String {
        switch step {
        case .welcome: "Set Up Conduit"
        case .upstream: "Your Organization's Proxy"
        case .authentication: "Sign-in"
        case .localPort: "Local Port"
        case .test: "Test"
        case .options: "Options"
        case .summary: "Conduit Is Set Up"
        }
    }

    static func testPassed(_ test: FirstRunSetup.Test) -> Bool {
        if case .passed = test { return true }
        return false
    }

    nonisolated enum StageState {
        case waiting, running, passed, failed

        var label: String {
            switch self {
            case .waiting: "Waiting"
            case .running: "In progress"
            case .passed: "Done"
            case .failed: "Failed"
            }
        }
    }

    /// The stages run in order, so a running or failed stage marks every stage before it done.
    nonisolated static func state(of stage: FirstRunSetup.TestStage, in test: FirstRunSetup.Test) -> StageState {
        let order: [FirstRunSetup.TestStage] = [.saving, .starting, .fetching]
        guard let index = order.firstIndex(of: stage) else { return .waiting }
        switch test {
        case .notRun:
            return .waiting
        case .passed:
            return .passed
        case .running(let current):
            let at = order.firstIndex(of: current) ?? 0
            return index < at ? .passed : index == at ? .running : .waiting
        case .failed(let failure):
            let at: Int = switch failure.stage {
            case .save: 0
            case .start: 1
            default: 2
            }
            return index < at ? .passed : index == at ? .failed : .waiting
        }
    }

    static func describe(_ authentication: FirstRunSetup.Authentication, username: String) -> String {
        switch authentication {
        case .kerberos: "Kerberos"
        case .ntlm: username.isEmpty ? "NTLM" : "NTLM as \(username)"
        case .none: "None"
        }
    }

    static func describe(_ startAtLogin: Bool?) -> String {
        switch startAtLogin {
        case true?: "On"
        case false?: "Off"
        case nil: "Not set up"
        }
    }
}

/// Shows the setup in its own window while the controller says it is up, and tells the controller when the user closes it. AppKit owns
/// the window for the reason `DevLaunch` gives: a SwiftUI `Window` scene presented at launch does not come up for every launch.
@MainActor
final class FirstRunSetupPresenter: NSObject, NSWindowDelegate {
    private weak var appState: AppState?
    private var window: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    init(appState: AppState) {
        self.appState = appState
        super.init()
        appState.setup.$presentationRequest
            .combineLatest(appState.setup.$isPresented)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, presented in presented ? self?.show() : self?.hide() }
            .store(in: &cancellables)
    }

    private func show() {
        guard let appState else { return }
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: FirstRunSetupView(setup: appState.setup).environmentObject(appState))
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable]
        window.title = "Set Up Conduit"
        window.isReleasedWhenClosed = false
        window.setContentSize(FirstRunSetupView.size)
        window.delegate = self
        window.center()
        self.window = window
        AppWindowPresentation.track(window)
        window.makeKeyAndOrderFront(nil)
        appState.logStore.log(.notice, "Setup: window shown.", category: .system)
    }

    private func hide() {
        guard let window else { return }
        self.window = nil
        window.delegate = nil
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        appState?.setup.close()
    }
}
