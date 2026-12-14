// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import PlatformMac
import ProxyKernel

/// The trust prompt's app side (decision 0058 item 11). Trusting is a security decision, so only the review window takes it: the
/// notification and the banner open the review, and no notification response trusts (`Route` has no case for it).
struct TrustPrompt: Equatable {
    /// One offer of one network. The notification carries `id`, never an address.
    struct Suggestion: Equatable {
        let id: String
        let network: NetworkFingerprint
        let ciscoMatched: Bool
    }

    /// The review window's content.
    struct Review: Equatable {
        let suggestion: Suggestion
        /// The offer it showed is gone: the network changed, or was trusted or dismissed elsewhere. Trust is off from then on.
        private(set) var changed = false

        var canTrust: Bool { !changed }

        fileprivate mutating func markChanged() { changed = true }
    }

    /// What a notification response does.
    enum Route: Equatable {
        case review
        case never(NetworkFingerprint)
        /// The response names an offer that is gone. Only Overview opens.
        case stale
    }

    /// What the runtime offers now.
    private(set) var live: Suggestion?
    /// The network answered Not now. It stays off the banner until the network changes.
    private(set) var deferred: NetworkFingerprint?
    private(set) var review: Review?

    /// The banner's offer: the live one, unless it was answered Not now.
    var banner: Suggestion? {
        guard let live, live.network != deferred else { return nil }
        return live
    }

    /// Folds in one snapshot's trust state, and returns the offer to notify about when a network is newly offered: once per change.
    mutating func observe(_ trust: ControlNetworkTrust, makeID: () -> String) -> Suggestion? {
        let network = NetworkFingerprint(servers: trust.servers, domains: trust.domains)
        if let deferred, deferred != network { self.deferred = nil }
        var raised: Suggestion?
        if trust.suggested, trust.matchedID == nil, !network.servers.isEmpty {
            if let live, live.network == network {
                self.live = Suggestion(id: live.id, network: network, ciscoMatched: trust.ciscoMatched)
            } else {
                raised = Suggestion(id: makeID(), network: network, ciscoMatched: trust.ciscoMatched)
                live = raised
            }
        } else {
            live = nil
        }
        if let review, review.suggestion.id != live?.id { self.review?.markChanged() }
        return raised
    }

    /// Opens the review on the live offer. False when there is none.
    mutating func openReview() -> Bool {
        guard let live else { return false }
        if review?.suggestion != live { review = Review(suggestion: live) }
        return true
    }

    mutating func route(_ response: TrustNotificationResponse) -> Route {
        guard let live, response.suggestionID == live.id else { return .stale }
        switch response.action {
        case .review, .default:
            _ = openReview()
            return .review
        case .never:
            review = nil
            return .never(live.network)
        }
    }

    /// The network Trust may add now: the review's, while it is still the live offer.
    var trustable: NetworkFingerprint? {
        guard let review, review.canTrust, review.suggestion.id == live?.id else { return nil }
        return review.suggestion.network
    }

    mutating func deferNetwork(_ network: NetworkFingerprint) {
        deferred = network
    }

    mutating func closeReview() {
        review = nil
    }
}
