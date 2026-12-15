// SPDX-License-Identifier: Apache-2.0
import AppKit
import PlatformMac

@MainActor
final class ConduitAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var windowCloseObserver: NSObjectProtocol?
    private var hasFinishedLaunching = false
    private var devWindowsPresented = false
    private var trustReviewPresenter: TrustReviewPresenter?
    private var setupPresenter: FirstRunSetupPresenter?

    func configure(with appState: AppState) {
        self.appState = appState
        if trustReviewPresenter == nil { trustReviewPresenter = TrustReviewPresenter(appState: appState) }
        if setupPresenter == nil { setupPresenter = FirstRunSetupPresenter(appState: appState) }
        installShortcutMonitors()
        presentDevWindowsIfReady()
    }

    /// Dev mode presents its windows itself. `Window` scenes with
    /// `defaultLaunchBehavior(.presented)` never came up for an instance
    /// launched from a terminal or through `open -n`, and the log is the only
    /// eyes a script has, so the presentation is explicit and logged. Called
    /// from both sides because `configure` and `didFinishLaunching` arrive in
    /// no fixed order.
    private func presentDevWindowsIfReady() {
        guard DevLaunch.isActive, hasFinishedLaunching, !devWindowsPresented, let appState else { return }
        devWindowsPresented = true
        DevLaunch.presentWindows(appState: appState)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before launch finishes, so the click on a notification that launched the app reaches it.
        NotificationManager.installResponseDelegate()
        // Menu-bar-first mode: keep the app resident without a Dock icon.
        // The app window flips the policy to regular when it appears (see
        // `AppWindowPresentation.track`) and back when it closes. Set this
        // before SwiftUI creates the menu-bar extra's focus chain.
        //
        // A dev instance stays a regular app: the Dock icon is one more
        // thing telling it apart from the installed one, and it is what
        // lets the popover preview and the app window present at launch.
        // Read from the arguments and the bundle because the app state, which
        // owns the parsed flags, may not exist yet.
        if !DevLaunchOptions.requested() {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("Conduit must keep the local proxy and menu bar controller resident.")
        hasFinishedLaunching = true
        presentDevWindowsIfReady()
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { _ in
            // `willClose` fires while the window is still visible; hop once
            // so the visibility check sees the post-close state.
            Task { @MainActor in
                AppWindowPresentation.returnToMenuBarModeIfNoAppWindowRemains()
            }
        }
    }

    /// Quit is asynchronous (decision 0039): AppKit waits while the client Quit fences the runtime, flushes the final frozen saves and
    /// confirms cleanup within its one total budget, and is answered when that returns. The main actor is never blocked; nothing
    /// app-owned starts after the answer.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let appState else { return .terminateNow }
        // A repeated request joins the quit already running: it starts no second quit and no new budget, and the one reply below
        // answers AppKit once.
        guard appState.beginQuit() else { return .terminateLater }
        Task { @MainActor in
            _ = await appState.finishQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeShortcutMonitors()
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
    }

    func installShortcutMonitors() {
        removeShortcutMonitors()
        guard appState?.appPreferences.globalShortcutEnabled == true else { return }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard self?.matchesToggleShortcut(event) == true else { return event }
            Task { @MainActor in
                self?.appState?.toggleProxy()
            }
            return nil
        }

        // A dev instance keeps the shortcut while it is frontmost and never
        // registers it system-wide: the installed app may hold the same
        // chord, and one keypress toggling both is the proxy going down on
        // the machine during an isolated test.
        guard !DevLaunch.isActive else {
            appState?.logStore.log(
                .notice,
                "Dev mode: the global shortcut works while this instance is frontmost and is not registered system-wide.",
                category: .system
            )
            return
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard self?.matchesToggleShortcut(event) == true else { return }
            Task { @MainActor in
                self?.appState?.toggleProxy()
            }
        }
    }

    private func removeShortcutMonitors() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }

    /// ⌃⌥⌘P. The previous chord, ⌘⇧P, is the command palette in VS Code,
    /// Cursor, and Zed; the global monitor swallowed it in every application.
    /// `GeneralSettingsView` shows the binding next to the toggle.
    static let toggleShortcutDescription = "⌃⌥⌘P"

    private func matchesToggleShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.control, .option, .command]
            && event.charactersIgnoringModifiers?.lowercased() == "p"
    }
}
