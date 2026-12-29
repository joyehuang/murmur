import Cocoa
import SwiftUI
import UniformTypeIdentifiers

class AppDelegate: NSObject, NSApplicationDelegate {
    weak var menuBarManager: MenuBarManager?
    weak var engine: MurmurEngine?

    private static let terminationCleanupTimeout: Duration = .seconds(3)
    private var hasRepliedToTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBarManager?.installStatusItem()
        menuBarManager?.applyActivationPolicy()

        let hasCompletedOnboarding = UserDefaults.standard.bool(forKey: OnboardingSettings.completedV2Key)
        if !hasCompletedOnboarding {
            DispatchQueue.main.async {
                WindowManager.shared.openMainWindow()
            }
            return
        }

        // Open the launcher panel on manual app launches; stay quiet on automatic login-item start.
        if !Self.wasLaunchedAsLoginItem() {
            DispatchQueue.main.async { [weak self] in
                self?.menuBarManager?.openLauncherPanel()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let hasCompletedOnboarding = UserDefaults.standard.bool(forKey: OnboardingSettings.completedV2Key)
        if !hasCompletedOnboarding {
            WindowManager.shared.openMainWindow()
            return false
        }

        menuBarManager?.openLauncherPanel()
        return false
    }

    private static func wasLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
            event.eventID == kAEOpenApplication,
            let propData = event.paramDescriptor(forKeyword: keyAEPropData)
        else {
            return false
        }
        return propData.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine else { return .terminateNow }

        // GGML aborts at exit if a local model still holds GPU memory, so free models first.
        Task { @MainActor in
            await engine.resetRecordingSession()
            self.replyToTermination()
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.terminationCleanupTimeout)
            self.replyToTermination()
        }
        return .terminateLater
    }

    private func replyToTermination() {
        guard !hasRepliedToTermination else { return }
        hasRepliedToTermination = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    // Stash URL when app cold-starts to avoid spawning a new window/tab
    var pendingOpenFileURL: URL?

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { SupportedMedia.isSupported(url: $0) }) else {
            return
        }

        if let menuBarManager {
            menuBarManager.activateForPresentedWindow()
        } else {
            AppPresentationPolicy.activateForUserFacingWindow()
        }

        if WindowManager.shared.currentMainWindow() == nil {
            // Cold start: do NOT create a window here to avoid extra window/tab.
            // Defer to SwiftUI's main window scene and let ContentView process this later.
            pendingOpenFileURL = url
            WindowManager.shared.prepareForUserRequestedMainWindow()
            NotificationCenter.default.post(name: .showMainWindowRequested, object: nil)
        } else {
            // Running: focus current window and route in-place to Transcribe Audio
            WindowManager.shared.showMainWindow()
            NotificationCenter.default.post(
                name: .navigateToDestination, object: nil, userInfo: ["destination": "Transcribe Audio"])
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .openFileForTranscription, object: nil, userInfo: ["url": url])
            }
        }
    }
}
