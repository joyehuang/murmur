import AppKit
import SwiftUI

@MainActor
class MenuBarManager: NSObject, ObservableObject {
    @Published var isMenuBarOnly: Bool {
        didSet {
            UserDefaults.standard.set(isMenuBarOnly, forKey: "IsMenuBarOnly")
            applyActivationPolicy()
        }
    }

    private var engine: MurmurEngine?
    private weak var recorderUIManager: RecorderUIManager?
    private var statusItem: NSStatusItem?

    private var configuredActivationPolicy: NSApplication.ActivationPolicy {
        isMenuBarOnly ? .accessory : .regular
    }

    override init() {
        if UserDefaults.standard.object(forKey: "IsMenuBarOnly") == nil {
            UserDefaults.standard.set(true, forKey: "IsMenuBarOnly")
        }
        self.isMenuBarOnly = UserDefaults.standard.bool(forKey: "IsMenuBarOnly")
        super.init()
        applyActivationPolicy()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userFacingWindowWillClose),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func userFacingWindowWillClose(_ notification: Notification) {
        guard isMenuBarOnly,
            let window = notification.object as? NSWindow,
            window.level == .normal,
            window.styleMask.contains(.titled)
        else {
            return
        }

        AppPresentationPolicy.restoreAccessoryIfNeededAfterUserFacingWindowClosed()
    }

    func configure(engine: MurmurEngine, recorderUIManager: RecorderUIManager? = nil) {
        self.engine = engine
        self.recorderUIManager = recorderUIManager
    }

    func installStatusItem() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let sourceImage = NSImage(named: "menuBarIcon") {
                let image = sourceImage.copy() as? NSImage ?? sourceImage
                let ratio = image.size.height > 0 ? (image.size.height / image.size.width) : 1
                image.size = NSSize(width: 22 / max(ratio, 0.1), height: 22)
                image.isTemplate = true
                button.image = image
            } else {
                button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Murmur")
            }
            button.toolTip = "Murmur"
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    @objc private func handleStatusItemClick(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else {
            toggleLauncherPanel()
            return
        }

        let isContextClick =
            event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control))

        if isContextClick {
            presentContextMenu()
        } else {
            toggleLauncherPanel()
        }
    }

    private func presentContextMenu() {
        guard let statusItem, let button = statusItem.button else { return }
        let menu = NSMenu()
        let onboarded = UserDefaults.standard.bool(forKey: OnboardingSettings.completedV2Key)

        if !onboarded {
            menu.addItem(makeMenuItem(title: String(localized: "Complete Onboarding"), action: #selector(menuOpenFullWindow)))
            menu.addItem(.separator())
            menu.addItem(makeMenuItem(title: String(localized: "Quit Murmur"), action: #selector(menuQuit)))
        } else {
            let shortcutHint = ShortcutStore.shortcut(for: .openQuickHistory)?.displayString
            let openTitle = shortcutHint.map { String(localized: "Open Murmur (\($0))") } ?? String(localized: "Open Murmur")
            menu.addItem(makeMenuItem(title: openTitle, action: #selector(menuOpenLauncher)))
            menu.addItem(makeMenuItem(title: String(localized: "Start / Stop Recording"), action: #selector(menuToggleRecorder)))
            menu.addItem(makeMenuItem(title: String(localized: "New Murmur"), action: #selector(menuNewMurmur)))
            menu.addItem(makeMenuItem(title: String(localized: "Add to Dictionary"), action: #selector(menuQuickAddDictionary)))
            menu.addItem(.separator())
            menu.addItem(makeMenuItem(title: String(localized: "Settings…"), action: #selector(menuOpenSettings)))
            menu.addItem(makeMenuItem(title: String(localized: "Open Full Window"), action: #selector(menuOpenFullWindow)))
            menu.addItem(.separator())

            let loginItem = makeMenuItem(title: String(localized: "Launch at Login"), action: #selector(menuToggleLaunchAtLogin))
            loginItem.state = LaunchAtLoginManager.shared.isEnabled ? .on : .off
            menu.addItem(loginItem)

            menu.addItem(.separator())
            menu.addItem(makeMenuItem(title: String(localized: "Quit Murmur"), action: #selector(menuQuit)))
        }

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    private func makeMenuItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func menuOpenLauncher() {
        openLauncherPanel()
    }

    @objc private func menuToggleRecorder() {
        if let recorderUIManager {
            recorderUIManager.handleToggleRecorderPanelNotification()
        } else {
            NotificationCenter.default.post(name: .toggleRecorderPanel, object: nil)
        }
    }

    @objc private func menuNewMurmur() {
        DispatchQueue.main.async {
            QuickHistoryController.shared.showComposer()
        }
    }

    @objc private func menuQuickAddDictionary() {
        guard let engine else { return }
        DispatchQueue.main.async {
            DictionaryQuickAddManager.shared.show(modelContainer: engine.modelContext.container)
        }
    }

    @objc private func menuOpenSettings() {
        MainWindowNavigation.shared.navigate(to: .settings)
        WindowManager.shared.openMainWindow()
    }

    @objc private func menuOpenFullWindow() {
        WindowManager.shared.openMainWindow()
    }

    @objc private func menuToggleLaunchAtLogin() {
        let manager = LaunchAtLoginManager.shared
        guard !manager.isUpdating else { return }
        manager.setEnabled(!manager.isEnabled)
    }

    @objc private func menuQuit() {
        NSApplication.shared.terminate(nil)
    }

    func toggleMenuBarOnly() {
        isMenuBarOnly.toggle()
    }

    func applyActivationPolicy() {
        let applyPolicy = { [weak self] in
            guard let self else { return }

            NSApplication.shared.setActivationPolicy(self.configuredActivationPolicy)

            if self.isMenuBarOnly {
                WindowManager.shared.hideMainWindow()
            }
        }

        if Thread.isMainThread {
            applyPolicy()
        } else {
            DispatchQueue.main.async(execute: applyPolicy)
        }
    }

    func activateForPresentedWindow() {
        let activate = {
            AppPresentationPolicy.activateForUserFacingWindow()
        }

        if Thread.isMainThread {
            activate()
        } else {
            DispatchQueue.main.async(execute: activate)
        }
    }

    func toggleLauncherPanel() {
        guard UserDefaults.standard.bool(forKey: OnboardingSettings.completedV2Key) else {
            WindowManager.shared.openMainWindow()
            return
        }
        guard let engine else { return }

        DispatchQueue.main.async {
            QuickHistoryController.shared.toggle(modelContext: engine.modelContext, engine: engine)
        }
    }

    func openLauncherPanel() {
        guard UserDefaults.standard.bool(forKey: OnboardingSettings.completedV2Key) else {
            WindowManager.shared.openMainWindow()
            return
        }
        guard let engine else { return }

        DispatchQueue.main.async {
            QuickHistoryController.shared.show(modelContext: engine.modelContext, engine: engine)
        }
    }

    func openQuickHistory() {
        openLauncherPanel()
    }
}
