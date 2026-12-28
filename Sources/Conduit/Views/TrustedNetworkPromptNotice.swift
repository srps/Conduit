// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// The one-click trust prompt (decision 0058 item 11): this network's DNS server answered for a proxy's name, and no
/// entry trusts it. Conduit never trusts it on its own; the user answers here.
struct TrustedNetworkPromptNotice: View {
    @EnvironmentObject private var appState: AppState
    let offer: TrustPrompt.Suggestion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "network.badge.shield.half.filled")
                    .foregroundStyle(.blue)
                    .font(.callout)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppState.trustPromptTitle)
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if offer.ciscoMatched {
                        Text(AppState.trustPromptCiscoNote)
                            .font(.callout)
                    }
                    Text(AppState.trustPromptBody)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // The popover is too narrow for four buttons in one row, so Never takes a second row there.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    answers
                    never
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) { answers }
                    never
                }
            }
            .controlSize(.small)
            .disabled(!appState.controlsEnabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var answers: some View {
        Button("Review…") { appState.openTrustReview(offer) }
            .help("See this network's DNS servers and domains, and the risk, before you trust it.")
        Button("Trust") { appState.trustPromptedNetwork(offer) }
            .disabled(!appState.canTrustCurrentNetwork)
            .help("Add this network's DNS servers and domains as a trusted network.")
        Button("Not Now") { appState.deferTrustPrompt(offer) }
            .help("Ask again after the network changes.")
    }

    private var never: some View {
        Button("Never for This Network") { appState.neverPromptForNetwork(offer) }
            .help("Do not ask about this network again. Settings > DNS can forget it.")
    }
}
