// SPDX-License-Identifier: Apache-2.0
import XCTest
import ConduitShared
@testable import Conduit
@testable import PlatformMac
@testable import ProxyKernel

/// The trust prompt's app side (decision 0058 item 11): one offer per network change, notification responses and review.
final class TrustPromptTests: XCTestCase {
    private let office = ControlNetworkTrust(
        servers: ["192.0.2.53"], domains: ["corp.example"], matchedID: nil, matchedSource: nil, suggested: true
    )
    private let cafe = ControlNetworkTrust(
        servers: ["198.51.100.53"], domains: [], matchedID: nil, matchedSource: nil, suggested: true
    )
    private var officeNetwork: NetworkFingerprint { NetworkFingerprint(servers: office.servers, domains: office.domains) }

    private func ids() -> () -> String {
        var next = 0
        return { next += 1; return "s\(next)" }
    }

    func testOneOfferPerNetworkChange() {
        var prompt = TrustPrompt()
        let makeID = ids()
        XCTAssertEqual(prompt.observe(office, makeID: makeID)?.id, "s1")
        XCTAssertNil(prompt.observe(office, makeID: makeID), "the same network is not offered twice")
        XCTAssertEqual(prompt.observe(cafe, makeID: makeID)?.id, "s2", "another network is a new offer")
        XCTAssertNil(prompt.observe(.none, makeID: makeID))
        XCTAssertNil(prompt.live)
        XCTAssertEqual(prompt.observe(office, makeID: makeID)?.id, "s3", "back on the first network is a new offer")
    }

    func testNotNowHidesTheBannerUntilTheNetworkChanges() {
        var prompt = TrustPrompt()
        let makeID = ids()
        _ = prompt.observe(office, makeID: makeID)
        prompt.deferNetwork(officeNetwork)
        XCTAssertNil(prompt.banner)
        _ = prompt.observe(office, makeID: makeID)
        XCTAssertNil(prompt.banner, "still the same network")
        _ = prompt.observe(cafe, makeID: makeID)
        _ = prompt.observe(office, makeID: makeID)
        XCTAssertEqual(prompt.banner?.network, officeNetwork)
    }

    func testRoutesTheNotificationsResponses() {
        var prompt = TrustPrompt()
        let id = prompt.observe(office, makeID: ids())!.id
        XCTAssertEqual(prompt.route(.init(action: .never, suggestionID: id)), .never(officeNetwork))
        XCTAssertNil(prompt.review, "Never opens nothing")
        XCTAssertEqual(prompt.route(.init(action: .default, suggestionID: id)), .review)
        XCTAssertEqual(prompt.review?.suggestion.id, id, "a body click opens the review")
        prompt.closeReview()
        XCTAssertEqual(prompt.route(.init(action: .review, suggestionID: id)), .review)
        XCTAssertEqual(prompt.review?.canTrust, true)
    }

    func testAResponseForAGoneOfferIsStale() {
        var prompt = TrustPrompt()
        let makeID = ids()
        let old = prompt.observe(office, makeID: makeID)!.id
        _ = prompt.observe(cafe, makeID: makeID)
        for action in [TrustNotificationAction.review, .never, .default] {
            XCTAssertEqual(prompt.route(.init(action: action, suggestionID: old)), .stale, "\(action)")
            XCTAssertEqual(prompt.route(.init(action: action, suggestionID: nil)), .stale, "\(action) without an id")
        }
        XCTAssertNil(prompt.review)
        var relaunched = TrustPrompt()
        XCTAssertEqual(relaunched.route(.init(action: .review, suggestionID: old)), .stale, "nothing offered after a relaunch")
    }

    func testAReviewWhoseNetworkChangedCannotTrust() {
        var prompt = TrustPrompt()
        let makeID = ids()
        _ = prompt.observe(office, makeID: makeID)
        XCTAssertTrue(prompt.openReview())
        XCTAssertEqual(prompt.trustable, officeNetwork)
        _ = prompt.observe(cafe, makeID: makeID)
        XCTAssertEqual(prompt.review?.changed, true)
        XCTAssertNil(prompt.trustable)
        _ = prompt.observe(office, makeID: makeID)
        XCTAssertEqual(prompt.review?.changed, true, "the same servers again are a new offer, not the reviewed one")
        XCTAssertNil(prompt.trustable)
    }

    func testAReviewEndsWhenTheNetworkIsTrustedElsewhere() {
        var prompt = TrustPrompt()
        _ = prompt.observe(office, makeID: ids())
        _ = prompt.openReview()
        var trusted = office
        trusted.matchedID = UUID()
        trusted.matchedSource = .user
        _ = prompt.observe(trusted, makeID: ids())
        XCTAssertEqual(prompt.review?.changed, true)
        XCTAssertNil(prompt.trustable)
    }

    func testNoReviewWithoutAnOffer() {
        var prompt = TrustPrompt()
        XCTAssertFalse(prompt.openReview())
        XCTAssertNil(prompt.review)
    }
}

/// The same flow through `AppState` and the fake notification center.
@MainActor
final class AppStateTrustPromptTests: XCTestCase {
    private var harness: AppStateHarness!
    private let office = ControlNetworkTrust(
        servers: ["192.0.2.53"], domains: ["corp.example"], matchedID: nil, matchedSource: nil, suggested: true
    )

    override func tearDown() async throws {
        await harness?.tearDown()
        harness = nil
        try await super.tearDown()
    }

    private func ready() async throws -> AppState {
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.dnsForwarderPort = 0
        harness = try AppStateHarness(config: config, platformConfig: PlatformIntegrationConfig())
        return await harness.ready()
    }

    private func present(_ trust: ControlNetworkTrust, on state: AppState) throws {
        var snapshot = try WireSnapshotFixture.snapshot(ProxyOrchestratorSnapshot(),
                                                        incarnation: state.runtime.stamp?.incarnation ?? WireSnapshotFixture.incarnation)
        snapshot.networkTrust = trust
        state.runtime.apply(snapshot: snapshot)
    }

    private func actions(_ state: AppState) -> [String] {
        state.eventLog.events.filter { $0.event == "notification.trust_action" }.compactMap(\.detail)
    }

    /// The offer's notification carries an opaque id, never an address, and is posted once per network change.
    func testTheOfferPostsOneActionableNotification() async throws {
        let state = try await ready()
        try present(office, on: state)
        try present(office, on: state)
        let posted = harness.notifications.trustSuggestions
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted.first?.suggestionID, state.trustPromptState.live?.id)
        XCTAssertFalse(posted.first.map { "\($0.title) \($0.body) \($0.suggestionID ?? "")" }?.contains("192.0.2.53") ?? true)
    }

    func testNoResponseTrusts() async throws {
        let state = try await ready()
        try present(office, on: state)
        let id = try XCTUnwrap(harness.notifications.trustSuggestions.first?.suggestionID)
        harness.notifications.respond(.review, to: id)
        harness.notifications.respond(.default, to: id)
        harness.notifications.respond(.review, to: "gone")
        XCTAssertTrue(state.config.dnsTrustedNetworks.isEmpty)
        XCTAssertEqual(state.trustPromptState.review?.suggestion.id, id, "the review is open and waits for the user")
        harness.notifications.respond(.never, to: id)
        XCTAssertTrue(state.config.dnsTrustedNetworks.isEmpty)
        XCTAssertEqual(state.config.dnsDismissedNetworks, [NetworkFingerprint(servers: office.servers, domains: office.domains)])
        XCTAssertEqual(actions(state), ["action=review", "action=default", "action=stale", "action=never"])
    }

    func testAStaleResponseOnlyOpensOverview() async throws {
        let state = try await ready()
        state.selectedSection = .dns
        harness.notifications.respond(.never, to: "from-a-previous-launch")
        XCTAssertEqual(state.appWindowRequest?.section, .overview)
        XCTAssertEqual(state.selectedSection, .overview)
        XCTAssertTrue(state.config.dnsDismissedNetworks.isEmpty, "a stale Never dismisses nothing")
        XCTAssertNil(state.trustPromptState.review)
        XCTAssertEqual(actions(state), ["action=stale"])
    }

    func testTheReviewTrustsOnlyWhileItsNetworkIsOffered() async throws {
        let state = try await ready()
        try present(office, on: state)
        let offer = try XCTUnwrap(state.trustPromptState.banner)
        state.openTrustReview(offer)
        XCTAssertNotNil(state.trustPromptState.review)
        try present(.none, on: state)
        XCTAssertEqual(state.trustPromptState.review?.canTrust, false, "the network changed while the window was open")
        state.trustReviewedNetwork(offer)
        XCTAssertTrue(state.config.dnsTrustedNetworks.isEmpty)
        state.neverForReviewedNetwork(offer)
        XCTAssertTrue(state.config.dnsDismissedNetworks.isEmpty)
        state.dismissTrustReview()
        XCTAssertNil(state.trustPromptState.review)
    }

    func testTrustFromTheReview() async throws {
        let state = try await ready()
        try present(office, on: state)
        let offer = try XCTUnwrap(state.trustPromptState.banner)
        state.openTrustReview(offer)
        state.trustReviewedNetwork(offer)
        XCTAssertNil(state.trustPromptState.review)
        XCTAssertEqual(state.config.dnsTrustedNetworks.map(\.dnsServers), [office.servers])
        await harness.settle("the explicit Trust save settles (#474)") { !state.hasUnsavedEdit }
        XCTAssertEqual(try harness.savedConfig.dnsTrustedNetworks.map(\.dnsServers), [office.servers],
                       "An explicit Trust in the review saves the reviewed fingerprint (decision 0058, #474)")
    }

    func testTrustFromTheBannerSavesOnlyTheLiveOffer() async throws {
        let state = try await ready()
        try present(office, on: state)
        let offer = try XCTUnwrap(state.trustPromptState.banner)
        state.trustPromptedNetwork(offer)
        await harness.settle("the explicit Trust save settles (#474)") { !state.hasUnsavedEdit }
        XCTAssertEqual(try harness.savedConfig.dnsTrustedNetworks.map(\.dnsServers), [office.servers],
                       "A live banner saves the network it showed (decision 0058, #474)")
    }

    func testNotNowFromTheReviewHidesTheBanner() async throws {
        let state = try await ready()
        try present(office, on: state)
        let offer = try XCTUnwrap(state.trustPromptState.banner)
        state.openTrustReview(offer)
        state.dismissTrustReview()
        XCTAssertNil(state.trustPromptState.review)
        XCTAssertNil(state.trustPromptState.banner)
        XCTAssertTrue(state.config.dnsTrustedNetworks.isEmpty)
    }

    func testObservationLossWithdrawsTheFingerprintAndRetiresTheReviewedOffer() async throws {
        let state = try await ready()
        try present(office, on: state)
        let offer = try XCTUnwrap(state.trustPromptState.banner)
        state.openTrustReview(offer)
        XCTAssertTrue(state.canTrustCurrentNetwork)

        state.runtime.observationLost()
        XCTAssertEqual(state.runtime.networkTrust, .none, "Clear the former DNS fingerprint with the lost stream (#474)")
        XCTAssertFalse(state.canTrustCurrentNetwork)
        XCTAssertNil(state.trustPromptState.live)
        XCTAssertEqual(state.trustPromptState.review?.changed, true)
        XCTAssertFalse(state.draftCurrentNetwork(offer.network))
        state.trustPromptedNetwork(offer)
        state.trustReviewedNetwork(offer)
        harness.notifications.respond(.never, to: offer.id)
        XCTAssertEqual(actions(state), ["action=stale"], "An old notification must not dismiss a disconnected network (#474)")
        XCTAssertTrue(state.config.dnsDismissedNetworks.isEmpty)
        XCTAssertTrue(state.config.dnsTrustedNetworks.isEmpty)

        try present(office, on: state)
        let fresh = try XCTUnwrap(state.trustPromptState.banner)
        XCTAssertNotEqual(fresh.id, offer.id)
        state.openTrustReview(fresh)
        state.trustReviewedNetwork(offer)
        state.neverForReviewedNetwork(offer)
        XCTAssertEqual(state.trustPromptState.review?.suggestion.id, fresh.id, "An old button cannot answer a later review (#474)")
        XCTAssertTrue(state.config.dnsTrustedNetworks.isEmpty)
        XCTAssertTrue(state.config.dnsDismissedNetworks.isEmpty)
        state.runtime.observationEnded()
        XCTAssertEqual(state.runtime.networkTrust, .none)
        XCTAssertNil(state.trustPromptState.live)
    }

    func testTrustActionsRejectAnOlderNetworkAndDraftOnlyTheDisplayedOne() async throws {
        let state = try await ready()
        try present(office, on: state)
        let old = try XCTUnwrap(state.trustPromptState.banner)
        state.openTrustReview(old)

        var changed = office
        changed.domains = ["other.example"]
        try present(changed, on: state)
        XCTAssertFalse(state.draftCurrentNetwork(old.network), "The displayed DNS domains changed before the click (#474)")
        state.trustPromptedNetwork(old)
        state.trustReviewedNetwork(old)
        XCTAssertTrue(state.config.dnsTrustedNetworks.isEmpty)

        let current = try XCTUnwrap(state.trustPromptState.banner)
        changed.ciscoMatched = true
        try present(changed, on: state)
        XCTAssertEqual(state.trustPromptState.banner?.id, current.id, "Refreshing the same fingerprint keeps its offer (#474)")
        XCTAssertTrue(state.draftCurrentNetwork(current.network))
        XCTAssertEqual(state.config.dnsTrustedNetworks.map(\.domains), [changed.domains])
        XCTAssertTrue(try harness.savedConfig.dnsTrustedNetworks.isEmpty, "Settings only edits the draft until its usual save (#474)")
    }

    func testTrustRechecksCapacityAndTheProfileWhenTheClickArrives() async throws {
        let state = try await ready()
        try present(office, on: state)
        let offer = try XCTUnwrap(state.trustPromptState.banner)
        state.openTrustReview(offer)
        state.config.dnsTrustedNetworks = (0..<TrustedNetwork.maximumEntries).map {
            TrustedNetwork(name: "Network \($0)", dnsServers: ["198.51.100.53"])
        }
        XCTAssertFalse(state.canTrustCurrentNetwork)
        XCTAssertFalse(state.draftCurrentNetwork(offer.network))
        state.trustReviewedNetwork(offer)
        XCTAssertEqual(state.config.dnsTrustedNetworks.count, TrustedNetwork.maximumEntries)
        XCTAssertNotNil(state.trustPromptState.review, "Keep the review when no entry could be added (#474)")

        state.config.dnsTrustedNetworks = []
        harness.managedPreferences.set([ManagedTrustedNetworksReader.allowUserTrustedNetworksKey: false])
        state.trustReviewedNetwork(offer)
        state.trustPromptedNetwork(offer)
        XCTAssertFalse(state.draftCurrentNetwork(offer.network))
        XCTAssertFalse(state.canTrustCurrentNetwork)
        XCTAssertTrue(state.config.dnsTrustedNetworks.isEmpty, "A new managed restriction must apply at the click (#474, decision 0058)")
    }

    func testTheCertificatePinLinkOpensDNSSettings() async throws {
        let state = try await ready()
        state.showTrustedNetworkSettings()
        XCTAssertEqual(state.appWindowRequest?.section, .dns)
    }
}
