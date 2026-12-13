// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel
import UserNotifications

/// What the user did with a trust suggestion's notification (decision 0058 item 11). None of them trusts: trusting is a security
/// decision, taken only in the review window these open.
package enum TrustNotificationAction: String, Sendable, Equatable {
    /// The Review… button.
    case review
    /// The Never for This Network button. It only lowers trust.
    case never
    /// A click on the notification's body.
    case `default`
}

package struct TrustNotificationResponse: Sendable, Equatable {
    package var action: TrustNotificationAction
    /// The opaque id the notification was posted with, nil when it carried none. Never an address.
    package var suggestionID: String?

    package init(action: TrustNotificationAction, suggestionID: String?) {
        self.action = action
        self.suggestionID = suggestionID
    }
}

/// The app's user notifications: plain ones, and the trust suggestion with its actions and responses.
@MainActor
package protocol UserNotifying: AnyObject {
    func requestAuthorization()
    func post(title: String, body: String)
    /// Posts the trust suggestion with Review… and Never for This Network. `suggestionID` comes back in the response.
    func postTrustSuggestion(title: String, body: String, suggestionID: String)
    /// Where responses to trust suggestions go. One that arrived before a handler was set is handed to it when it is set.
    func onTrustResponse(_ handler: @escaping @MainActor (TrustNotificationResponse) -> Void)
}

@MainActor
package final class NotificationManager: UserNotifying {
    package init() {
        Self.installResponseDelegate()
    }

    private static var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    /// Sets the notification center's delegate and the trust category. Call it before launch finishes, so a click that launched the
    /// app is delivered; later calls do nothing.
    package static func installResponseDelegate() {
        guard canUseUserNotifications, !TrustResponseInbox.shared.delegateInstalled else { return }
        TrustResponseInbox.shared.delegateInstalled = true
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationCenterDelegate.shared
        center.setNotificationCategories([NotificationCenterDelegate.trustCategory])
    }

    package func requestAuthorization() {
        guard Self.canUseUserNotifications else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.badge, .sound, .alert]) { _, _ in }
    }

    package func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        add(content)
    }

    package func postTrustSuggestion(title: String, body: String, suggestionID: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = NotificationCenterDelegate.trustCategoryID
        content.userInfo = [NotificationCenterDelegate.suggestionKey: suggestionID]
        add(content)
    }

    package func onTrustResponse(_ handler: @escaping @MainActor (TrustNotificationResponse) -> Void) {
        TrustResponseInbox.shared.setHandler(handler)
    }

    private func add(_ content: UNMutableNotificationContent) {
        guard Self.canUseUserNotifications else { return }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// Holds the one handler, and the latest response that arrived before it was set.
@MainActor
private final class TrustResponseInbox {
    static let shared = TrustResponseInbox()
    var delegateInstalled = false
    private var handler: (@MainActor (TrustNotificationResponse) -> Void)?
    private var pending: TrustNotificationResponse?

    func setHandler(_ handler: @escaping @MainActor (TrustNotificationResponse) -> Void) {
        self.handler = handler
        if let pending {
            self.pending = nil
            handler(pending)
        }
    }

    func deliver(_ response: TrustNotificationResponse) {
        guard let handler else {
            pending = response
            return
        }
        handler(response)
    }
}

/// The process's one notification-center delegate.
private final class NotificationCenterDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationCenterDelegate()
    static let trustCategoryID = "TRUST_NETWORK"
    static let reviewActionID = "TRUST_NETWORK_REVIEW"
    static let neverActionID = "TRUST_NETWORK_NEVER"
    static let suggestionKey = "suggestion"

    static var trustCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: trustCategoryID,
            actions: [
                UNNotificationAction(identifier: reviewActionID, title: "Review…", options: [.foreground]),
                UNNotificationAction(identifier: neverActionID, title: "Never for This Network", options: [.destructive]),
            ],
            intentIdentifiers: []
        )
    }

    /// While Conduit is frontmost the banner shows as it does otherwise.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let action: TrustNotificationAction?
        switch response.actionIdentifier {
        case Self.reviewActionID: action = .review
        case Self.neverActionID: action = .never
        case UNNotificationDefaultActionIdentifier: action = .default
        default: action = nil
        }
        completionHandler()
        guard content.categoryIdentifier == Self.trustCategoryID, let action else { return }
        let parsed = TrustNotificationResponse(action: action, suggestionID: content.userInfo[Self.suggestionKey] as? String)
        Task { @MainActor in TrustResponseInbox.shared.deliver(parsed) }
    }
}
