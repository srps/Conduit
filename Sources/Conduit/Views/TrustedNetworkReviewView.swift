// SPDX-License-Identifier: Apache-2.0
import AppKit
import Combine
import SwiftUI

/// The review window (decision 0058 item 11): the one place the trust prompt trusts. It shows what Trust would add and its risk.
/// Trust is not the default button; Not Now is the cancel action.
struct TrustedNetworkReviewView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        if let review = appState.trustPromptState.review {
            content(review)
        }
    }

    private func content(_ review: TrustPrompt.Review) -> some View {
        let network = review.suggestion.network
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.title2)
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)
                Text(AppState.trustPromptTitle)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("DNS servers").foregroundStyle(.secondary)
                    Text(network.servers.joined(separator: "\n")).textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
                GridRow {
                    Text("Domains").foregroundStyle(.secondary)
                    Text(network.domains.isEmpty ? "None reported" : network.domains.joined(separator: "\n")).textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
            .font(.callout)
            if review.suggestion.ciscoMatched {
                Label(AppState.trustPromptCiscoNote, systemImage: "checkmark.shield")
                    .font(.callout)
            }
            Text(AppState.trustReviewRisk)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button("Add certificate pin…") { appState.showTrustedNetworkSettings() }
                .buttonStyle(.link)
                .accessibilityHint("Opens Settings, DNS, Trusted Networks, where an entry can require a pinned HTTPS server.")
            if review.changed {
                Label(AppState.trustReviewChanged, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Never for This Network") { appState.neverForReviewedNetwork() }
                    .disabled(!review.canTrust || !appState.controlsEnabled)
                    .accessibilityHint("Conduit stops asking about this network. Settings, DNS can forget it.")
                Spacer()
                Button("Not Now") { appState.dismissTrustReview() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Closes this window. Conduit asks again after the network changes.")
                Button("Trust") { appState.trustReviewedNetwork() }
                    .disabled(!review.canTrust || !appState.controlsEnabled)
                    .accessibilityHint("Adds this network's DNS servers and domains as a trusted network.")
            }
        }
        .padding(20)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Shows the review window while the app state holds a review and closes it when the review ends, one window at a time. It also
/// brings the app window forward on the section the app state asks for. AppKit presents both: Conduit is a menu-bar app, and the
/// window must come in front of other apps' windows.
@MainActor
final class TrustReviewPresenter: NSObject, NSWindowDelegate {
    private weak var appState: AppState?
    private var window: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    init(appState: AppState) {
        self.appState = appState
        super.init()
        appState.$trustPromptState
            .map { $0.review != nil }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] open in open ? self?.show() : self?.close() }
            .store(in: &cancellables)
        appState.$appWindowRequest
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] request in self?.openAppWindow(request) }
            .store(in: &cancellables)
    }

    private func show() {
        guard let appState else { return }
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: TrustedNetworkReviewView().environmentObject(appState))
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable]
        window.title = "Review Network"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        AppWindowPresentation.track(window)
        window.makeKeyAndOrderFront(nil)
        appState.logStore.log(.notice, "Trust prompt: review window shown.", category: .system)
    }

    private func close() {
        guard let window else { return }
        self.window = nil
        window.delegate = nil
        window.close()
    }

    /// The close button answers as Not Now does.
    func windowWillClose(_ notification: Notification) {
        window?.delegate = nil
        window = nil
        appState?.dismissTrustReview()
    }

    private func openAppWindow(_ request: AppWindowRequest) {
        guard let appState else { return }
        guard AppWindowPresentation.openAppWindowFromMenu() else {
            appState.logStore.log(
                .warning, "The Open Conduit command is not in the main menu, so the app window was not opened.", category: .system
            )
            return
        }
        appState.selectedSection = request.section
    }
}
