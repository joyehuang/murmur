import AppKit
import SwiftData
import SwiftUI

@MainActor
final class QuickHistoryController: NSObject {
    static let shared = QuickHistoryController()

    private var panel: PersistentQuickPanel?
    private var viewModel: QuickHistoryViewModel?
    private var targetApplication: NSRunningApplication?
    private var lastExternalApplication: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?

    private weak var configuredEngine: MurmurEngine?
    private weak var configuredRecorderUIManager: RecorderUIManager?
    private var configuredModelContext: ModelContext?

    private override init() {
        super.init()

        rememberExternalApplication(NSWorkspace.shared.frontmostApplication)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication
            else {
                return
            }

            Task { @MainActor in
                self?.rememberExternalApplication(application)
            }
        }
    }

    deinit {
        MainActor.assumeIsolated {
            if let activationObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            }
        }
    }

    func configure(
        modelContext: ModelContext,
        engine: MurmurEngine,
        recorderUIManager: RecorderUIManager
    ) {
        configuredModelContext = modelContext
        configuredEngine = engine
        configuredRecorderUIManager = recorderUIManager
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func toggle() {
        guard let modelContext = configuredModelContext, let engine = configuredEngine else { return }
        toggle(modelContext: modelContext, engine: engine)
    }

    func show() {
        guard let modelContext = configuredModelContext, let engine = configuredEngine else { return }
        show(modelContext: modelContext, engine: engine)
    }

    func toggle(modelContext: ModelContext, engine: MurmurEngine) {
        if let panel, panel.isVisible {
            dismiss()
            return
        }
        show(modelContext: modelContext, engine: engine)
    }

    func show(modelContext: ModelContext, engine: MurmurEngine) {
        configuredModelContext = modelContext
        configuredEngine = engine
        targetApplication = resolvedTargetApplication()

        if let panel {
            panel.orderFrontRegardless()
            panel.makeKeyAndOrderFront(nil)
            viewModel?.reload()
            return
        }

        guard let enhancementService = engine.enhancementService else {
            return
        }

        let viewModel = QuickHistoryViewModel(modelContext: modelContext)
        let rootView = QuickHistoryView(
                viewModel: viewModel,
                onPaste: { [weak self] item in
                    self?.paste(item)
                },
                onRunCommand: { [weak self] command in
                    self?.execute(command)
                },
                onSaveMurmur: { text in
                    _ = MurmurStore.shared.add(text: text, source: "text")
                },
                onRecordVoiceMurmur: { [weak self] in
                    self?.startVoiceMurmur()
                },
                onDismiss: { [weak self] in
                    self?.dismiss()
                }
            )
            .modelContainer(modelContext.container)
            .environmentObject(engine)
            .environmentObject(enhancementService)

        let hostingController = NSHostingController(rootView: rootView)
        let panel = PersistentQuickPanel(
            size: NSSize(width: 680, height: 500),
            positionDefaultsKey: "MurmurHistoryQuickAccessOrigin"
        )
        panel.onEscape = { [weak self] in
            self?.handleEscape()
        }
        panel.onKeyDown = { [weak self] event in
            self?.handlePanelKeyDown(event) ?? false
        }
        panel.onDismissRequest = { [weak self] in
            self?.dismiss()
        }

        panel.setHostedContent(controller: hostingController, asContentViewController: true)

        self.panel = panel
        self.viewModel = viewModel
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
    }

    func showComposer() {
        show()
        viewModel?.isShowingDetail = false
        viewModel?.isComposingMurmur = true
    }

    func dismiss() {
        guard let panel else { return }

        panel.persistPosition()
        panel.onEscape = nil
        panel.onKeyDown = nil
        panel.onDismissRequest = nil
        self.panel = nil
        viewModel = nil
        panel.orderOut(nil)
        panel.close()
    }

    private func handlePanelKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

        // ⌘, opens Settings directly from anywhere in the launcher panel.
        if event.keyCode == 43, modifiers == [.command] {
            if let settings = MurmurLauncherCommand.all.first(where: { $0.id == .openSettings }) {
                execute(settings)
                return true
            }
        }

        // Let the inline Murmur composer handle Return and arrow keys natively.
        if viewModel?.isComposingMurmur == true {
            return false
        }

        switch event.keyCode {
        case 125 where viewModel?.isShowingDetail == false:
            viewModel?.moveSelection(by: 1)
            return true
        case 126 where viewModel?.isShowingDetail == false:
            viewModel?.moveSelection(by: -1)
            return true
        case 36, 76:
            if modifiers.contains(.command) {
                if let command = viewModel?.selectedCommand {
                    execute(command)
                } else if viewModel?.selectedItem != nil {
                    viewModel?.isShowingInfo = false
                    viewModel?.isShowingDetail = true
                }
            } else {
                handleReturnAction()
            }
            return true
        default:
            return false
        }
    }

    private func handleReturnAction() {
        guard let action = viewModel?.actionForReturn() else { return }
        switch action {
        case .command(let command):
            execute(command)
        case .paste(let item):
            performPaste(item)
        }
    }

    func execute(_ command: MurmurLauncherCommand) {
        switch command.id {
        case .addMurmur:
            viewModel?.isShowingDetail = false
            viewModel?.isShowingInfo = false
            viewModel?.isComposingMurmur = true

        case .recordMurmur:
            startVoiceMurmur()

        case .toggleRecorder:
            dismiss()
            if let recorderUIManager = configuredRecorderUIManager {
                recorderUIManager.handleToggleRecorderPanelNotification()
            } else {
                NotificationCenter.default.post(name: .toggleRecorderPanel, object: nil)
            }

        case .quickAddDictionary:
            guard let modelContext = configuredModelContext else { return }
            dismiss()
            DispatchQueue.main.async {
                DictionaryQuickAddManager.shared.show(modelContainer: modelContext.container)
            }

        case .retryLastTranscription:
            guard let modelContext = configuredModelContext, let engine = configuredEngine else { return }
            dismiss()
            LastTranscriptionService.retryLastTranscription(
                from: modelContext,
                transcriptionModelManager: engine.transcriptionModelManager,
                serviceRegistry: engine.serviceRegistry,
                enhancementService: engine.enhancementService
            )

        case .copyLastTranscription:
            guard let modelContext = configuredModelContext else { return }
            dismiss()
            LastTranscriptionService.copyLastTranscription(from: modelContext)

        case .openSettings:
            openMainWindow(destination: .settings)

        case .openDictionary:
            openMainWindow(destination: .dictionary)

        case .openModes:
            openMainWindow(destination: .modes)

        case .openModels:
            openMainWindow(destination: .models)

        case .openAudio:
            openMainWindow(destination: .audio)

        case .openFullWindow:
            openMainWindow(destination: .history)

        case .quitMurmur:
            dismiss()
            NSApplication.shared.terminate(nil)
        }
    }

    private func startVoiceMurmur() {
        dismiss()
        MurmurCaptureState.shared.armNext()
        if let recorderUIManager = configuredRecorderUIManager {
            recorderUIManager.handleToggleRecorderPanelNotification()
        } else {
            NotificationCenter.default.post(name: .toggleRecorderPanel, object: nil)
        }
    }

    private func openMainWindow(destination: ViewType) {
        dismiss()
        MainWindowNavigation.shared.navigate(to: destination)
        WindowManager.shared.openMainWindow()
    }

    private func paste(_ requestedItem: QuickHistoryItem) {
        guard let item = viewModel?.itemForPaste(preferredID: requestedItem.id) else {
            return
        }

        performPaste(item)
    }

    private func performPaste(_ item: QuickHistoryItem) {
        if case .transcription(let transcription, _) = item,
            transcription.historyEntryState.isUntranscribed
        {
            if transcription.availableHistoryAudioURL != nil {
                viewModel?.selectedID = item.id
                viewModel?.isShowingInfo = false
                viewModel?.isShowingDetail = true
                NotificationManager.shared.showNotification(
                    title: String(localized: "Nothing to paste yet. Use Retry to transcribe this recording."),
                    type: .warning
                )
            } else {
                NotificationManager.shared.showNotification(
                    title: String(localized: "Nothing to paste — transcription failed and audio is unavailable."),
                    type: .error
                )
            }
            return
        }

        let text = item.pasteText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let target: NSRunningApplication? = {
            if let captured = self.targetApplication, !captured.isTerminated {
                return captured
            }
            return resolvedTargetApplication()
        }()
        self.targetApplication = nil
        dismiss()

        let alreadyFrontmost =
            target != nil
            && NSWorkspace.shared.frontmostApplication?.processIdentifier == target?.processIdentifier
        if !alreadyFrontmost {
            target?.activate(options: [.activateIgnoringOtherApps])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (alreadyFrontmost ? 0.05 : 0.14)) {
            CursorPaster.pasteAtCursor(text)
        }
    }

    private func resolvedTargetApplication() -> NSRunningApplication? {
        if let frontmostApplication = NSWorkspace.shared.frontmostApplication,
            isExternalApplication(frontmostApplication)
        {
            rememberExternalApplication(frontmostApplication)
            return frontmostApplication
        }

        if let lastExternalApplication, !lastExternalApplication.isTerminated {
            return lastExternalApplication
        }

        return nil
    }

    private func rememberExternalApplication(_ application: NSRunningApplication?) {
        guard let application, isExternalApplication(application), !application.isTerminated else { return }
        lastExternalApplication = application
    }

    private func isExternalApplication(_ application: NSRunningApplication) -> Bool {
        application.processIdentifier != ProcessInfo.processInfo.processIdentifier
    }

    private func handleEscape() {
        if viewModel?.isShowingInfo == true {
            viewModel?.isShowingInfo = false
        } else if viewModel?.isComposingMurmur == true {
            viewModel?.isComposingMurmur = false
        } else if viewModel?.isShowingDetail == true {
            viewModel?.isShowingDetail = false
        } else if viewModel?.searchText.isEmpty == false {
            viewModel?.clearSearch()
        } else {
            dismiss()
        }
    }
}
