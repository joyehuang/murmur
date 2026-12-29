import AppIntents
import AppKit
import FluidAudio
import OSLog
import SwiftData
import SwiftUI

@main
struct MurmurApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    let container: ModelContainer

    // Retain the engine without re-evaluating every scene on each recording state and live
    // transcript update. Views that display engine state observe it via environmentObject.
    @State private var engine: MurmurEngine
    // Retain managers without subscribing the entire scene to download progress.
    @State private var whisperModelManager: WhisperModelManager
    @State private var fluidAudioModelManager: FluidAudioModelManager
    @StateObject private var transcriptionModelManager: TranscriptionModelManager
    @StateObject private var recorderUIManager: RecorderUIManager
    @StateObject private var recordingShortcutManager: RecordingShortcutManager
    @StateObject private var menuBarManager: MenuBarManager
    @StateObject private var mainWindowNavigation = MainWindowNavigation.shared
    @StateObject private var aiService = AIService()
    @StateObject private var enhancementService: AIEnhancementService
    @StateObject private var activeWindowService = ActiveWindowService.shared
    @AppStorage(OnboardingSettings.completedV2Key) private var hasCompletedOnboardingV2 = false
    @State private var showMenuBarIcon = true
    @State private var didShowLaunchReminders = false

    // Audio cleanup manager for automatic deletion of old audio files
    private let audioCleanupManager = AudioCleanupManager.shared

    // Transcription auto-cleanup service for zero data retention
    private let transcriptionAutoCleanupService = TranscriptionAutoCleanupService.shared

    // Model prewarm service for optimizing model on wake from sleep
    @StateObject private var prewarmService: ModelPrewarmService

    init() {
        _ = LogExporter.shared

        // Disable HTTP response caching — prevents API responses from being stored in Cache.db
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)

        AppDefaults.registerDefaults()
        StreamingKeysMigration.migrateSonioxV6()
        AppLanguagePreference.applyStored()
        AppAppearancePreference.applyStored()
        OnboardingV2Migration.prepareIfNeeded()

        let logger = Logger(subsystem: "app.murmur", category: "Initialization")
        // Keep existing model order stable; append new models after synced entities.
        let schema = Schema([
            Transcription.self,
            VocabularyWord.self,
            WordReplacement.self,
            SessionMetric.self,
            RecordingOutcome.self,
        ])
        let resolvedContainer: ModelContainer

        // Attempt 1: Try persistent storage
        do {
            resolvedContainer = try Self.createPersistentContainer(schema: schema, logger: logger)
        } catch let persistentError {
            // Attempt 2: Try in-memory storage
            do {
                resolvedContainer = try Self.createInMemoryContainer(schema: schema, logger: logger)
                logger.warning("Using in-memory storage as fallback. Data will not persist between sessions.")

                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = String(localized: "Storage Warning")
                    alert.informativeText = String(
                        localized:
                            "Murmur couldn't access its storage location. Your transcriptions will not be saved between sessions."
                    )
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: String(localized: "OK"))
                    alert.runModal()
                }
            } catch let memoryError {
                let persistentDetail = Self.fullErrorDescription(persistentError)
                let memoryDetail = Self.fullErrorDescription(memoryError)
                logger.critical(
                    "❌ All ModelContainer init attempts failed.\nPersistent:\n\(persistentDetail, privacy: .public)\nIn-memory:\n\(memoryDetail, privacy: .public)"
                )
                fatalError(
                    "Murmur failed to initialize storage.\nPersistent:\n\(persistentDetail)\nIn-memory:\n\(memoryDetail)"
                )
            }
        }

        container = resolvedContainer
        DictionaryService.cleanUpDictionaryContent(context: resolvedContainer.mainContext, source: "launch")

        // Initialize services with proper sharing of instances
        let aiService = AIService()
        _aiService = StateObject(wrappedValue: aiService)
        // Ollama can still be starting at login, so retry a failed check 3 times.
        aiService.refreshOllamaAvailabilityInBackground(retries: 3)
        Task { @MainActor in
            await aiService.fetchOpenRouterModelsIfNeededForMigration()
        }

        let enhancementService = AIEnhancementService(aiService: aiService, modelContext: resolvedContainer.mainContext)
        _enhancementService = StateObject(wrappedValue: enhancementService)
        Task {
            await AutoLearnService.shared.configure(modelContainer: resolvedContainer) { suggestions in
                AutoLearnSuggestionController.shared.update(suggestions)
            }
        }

        // 1. Create modelsDirectory URL
        let modelsDirectory = AppDirectories.downloads.appendingPathComponent("WhisperModels")

        // 2. Create model managers
        let whisperModelManager = WhisperModelManager(modelsDirectory: modelsDirectory)
        let fluidAudioModelManager = FluidAudioModelManager()
        let transcriptionModelManager = TranscriptionModelManager(
            whisperModelManager: whisperModelManager,
            fluidAudioModelManager: fluidAudioModelManager
        )

        // 3. Create UI manager
        let recorderUIManager = RecorderUIManager()

        // 4. Create engine
        let engine = MurmurEngine(
            modelContext: resolvedContainer.mainContext,
            whisperModelManager: whisperModelManager,
            transcriptionModelManager: transcriptionModelManager,
            enhancementService: enhancementService
        )

        // 5. Configure circular deps
        recorderUIManager.configure(engine: engine, recorder: engine.recorder)
        engine.recorderUIManager = recorderUIManager

        // 6. Initialize model state
        // Migration and refreshAllAvailableModels must run before loadCurrentTranscriptionModel so renamed keys are remapped and imported models are present when restoring the saved selection.
        StreamingKeysMigration.run()
        whisperModelManager.createModelsDirectoryIfNeeded()
        whisperModelManager.loadAvailableModels()
        transcriptionModelManager.refreshAllAvailableModels()
        transcriptionModelManager.loadCurrentTranscriptionModel()

        _whisperModelManager = State(initialValue: whisperModelManager)
        _fluidAudioModelManager = State(initialValue: fluidAudioModelManager)
        _transcriptionModelManager = StateObject(wrappedValue: transcriptionModelManager)
        _recorderUIManager = StateObject(wrappedValue: recorderUIManager)
        _engine = State(initialValue: engine)

        // 7. Create other services that depend on engine
        let recordingShortcutManager = RecordingShortcutManager(engine: engine, recorderUIManager: recorderUIManager)
        _recordingShortcutManager = StateObject(wrappedValue: recordingShortcutManager)

        let menuBarManager = MenuBarManager()
        _menuBarManager = StateObject(wrappedValue: menuBarManager)
        menuBarManager.configure(engine: engine, recorderUIManager: recorderUIManager)
        QuickHistoryController.shared.configure(
            modelContext: resolvedContainer.mainContext,
            engine: engine,
            recorderUIManager: recorderUIManager
        )

        let activeWindowService = ActiveWindowService.shared
        _activeWindowService = StateObject(wrappedValue: activeWindowService)

        let prewarmService = ModelPrewarmService(
            transcriptionModelManager: transcriptionModelManager,
            serviceRegistry: engine.serviceRegistry
        )
        _prewarmService = StateObject(wrappedValue: prewarmService)

        appDelegate.menuBarManager = menuBarManager
        appDelegate.engine = engine

        let capturedDelegate = appDelegate
        WindowManager.shared.registerMainWindowFactory { [weak capturedDelegate] in
            let rootView = MurmurMainWindowRootView(
                engine: engine,
                whisperModelManager: whisperModelManager,
                fluidAudioModelManager: fluidAudioModelManager,
                transcriptionModelManager: transcriptionModelManager,
                recorderUIManager: recorderUIManager,
                recordingShortcutManager: recordingShortcutManager,
                menuBarManager: menuBarManager,
                mainWindowNavigation: MainWindowNavigation.shared,
                aiService: aiService,
                enhancementService: enhancementService,
                container: resolvedContainer,
                appDelegate: capturedDelegate
            )
            return NSHostingController(rootView: rootView)
        }

        ClipboardWatcher.shared.refresh()
        AgentAskCenter.shared.start(recordingState: engine.$recordingState.eraseToAnyPublisher())

        // Ensure no lingering recording state from previous runs
        Task {
            await recorderUIManager.resetOnLaunch()
        }

        AppShortcuts.updateAppShortcutParameters()

        let statsMigrationTask = SessionMetricMigrationService.shared.runStatsMigrationIfNeeded(
            modelContainer: resolvedContainer)
        let mainContext = resolvedContainer.mainContext
        Task { @MainActor in
            await statsMigrationTask?.value
            // Before cleanup, so old failures are copied before their history can be deleted.
            await SessionMetricMigrationService.shared.runOutcomeBackfillIfNeeded(
                modelContainer: resolvedContainer)?.value
            TranscriptionAutoCleanupService.shared.startMonitoring(modelContext: mainContext)
            if UserDefaults.standard.bool(forKey: OnboardingSettings.completedV2Key),
                !UserDefaults.standard.bool(forKey: CleanupSettingsKeys.isTranscriptionCleanupEnabled),
                UserDefaults.standard.bool(forKey: CleanupSettingsKeys.isAudioCleanupEnabled)
            {
                await AudioCleanupManager.shared.runAutomaticCleanupIfNeeded(modelContext: mainContext)
                AudioCleanupManager.shared.startAutomaticCleanup(modelContext: mainContext)
            }

            let tokenBackfillTask = SessionMetricMigrationService.shared.runEnhancementTokenBackfillIfNeeded(
                modelContainer: resolvedContainer)
            await tokenBackfillTask?.value
            await SessionMetricMigrationService.shared.runServerPolishBackfillIfNeeded(
                modelContainer: resolvedContainer)?.value
            // After the one-time backfills, so they never see imported rows: iPhone recordings
            // (Shortcuts -> server -> this Mac's backend) appear in History.
            RemoteHistoryImportService.shared.start(modelContext: mainContext)
            LocalServerMonitor.shared.start()
            await MurmurStore.shared.refresh()
        }
    }

    // MARK: - Container Creation Helpers

    private static func fullErrorDescription(_ error: Error, depth: Int = 0) -> String {
        let ns = error as NSError
        let indent = String(repeating: "  ", count: depth)
        var lines: [String] = []
        lines.append("\(indent)[\(ns.domain) \(ns.code)] \(ns.localizedDescription)")
        for (key, value) in ns.userInfo {
            let keyStr = "\(key)"
            if keyStr == NSUnderlyingErrorKey || keyStr == "NSDetailedErrors" { continue }
            lines.append("\(indent)  \(keyStr): \(value)")
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            lines.append("\(indent)  Underlying:")
            lines.append(fullErrorDescription(underlying, depth: depth + 2))
        }
        if let details = ns.userInfo["NSDetailedErrors"] as? [Error] {
            lines.append("\(indent)  DetailedErrors (\(details.count)):")
            for (i, detail) in details.enumerated() {
                lines.append("\(indent)    [\(i)]:")
                lines.append(fullErrorDescription(detail, depth: depth + 3))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func createPersistentContainer(schema: Schema, logger: Logger) throws -> ModelContainer {
        let appSupportURL = AppDirectories.data

        try? FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)

        let defaultStoreURL = appSupportURL.appendingPathComponent("default.store")
        let dictionaryStoreURL = appSupportURL.appendingPathComponent("dictionary.store")
        let statsStoreURL = appSupportURL.appendingPathComponent("stats.store")

        let transcriptSchema = Schema([Transcription.self])
        let transcriptConfig = ModelConfiguration(
            "default",
            schema: transcriptSchema,
            url: defaultStoreURL,
            cloudKitDatabase: .none
        )

        let dictionarySchema = Schema([VocabularyWord.self, WordReplacement.self])
        let dictionaryConfig = ModelConfiguration(
            "dictionary",
            schema: dictionarySchema,
            url: dictionaryStoreURL,
            cloudKitDatabase: .none
        )

        let statsSchema = Schema([SessionMetric.self, RecordingOutcome.self])
        let statsConfig = ModelConfiguration(
            "stats",
            schema: statsSchema,
            url: statsStoreURL,
            cloudKitDatabase: .none
        )

        do {
            return try ModelContainer(for: schema, configurations: transcriptConfig, dictionaryConfig, statsConfig)
        } catch {
            logger.error(
                "❌ Failed to create persistent ModelContainer:\n\(Self.fullErrorDescription(error), privacy: .public)")
            throw error
        }
    }

    private static func createInMemoryContainer(schema: Schema, logger: Logger) throws -> ModelContainer {
        let transcriptSchema = Schema([Transcription.self])
        let transcriptConfig = ModelConfiguration("default", schema: transcriptSchema, isStoredInMemoryOnly: true)

        let dictionarySchema = Schema([VocabularyWord.self, WordReplacement.self])
        let dictionaryConfig = ModelConfiguration("dictionary", schema: dictionarySchema, isStoredInMemoryOnly: true)

        let statsSchema = Schema([SessionMetric.self, RecordingOutcome.self])
        let statsConfig = ModelConfiguration("stats", schema: statsSchema, isStoredInMemoryOnly: true)

        do {
            return try ModelContainer(for: schema, configurations: transcriptConfig, dictionaryConfig, statsConfig)
        } catch {
            logger.error(
                "❌ Failed to create in-memory ModelContainer:\n\(Self.fullErrorDescription(error), privacy: .public)")
            throw error
        }
    }

    var body: some Scene {
        Window("Murmur", id: AppWindowID.main) {
            Group {
                if hasCompletedOnboardingV2 {
                    ContentView()
                        .environmentObject(engine)
                        .environmentObject(whisperModelManager)
                        .environmentObject(fluidAudioModelManager)
                        .environmentObject(transcriptionModelManager)
                        .environmentObject(recorderUIManager)
                        .environmentObject(recordingShortcutManager)
                        .environmentObject(menuBarManager)
                        .environmentObject(mainWindowNavigation)
                        .environmentObject(aiService)
                        .environmentObject(enhancementService)
                        .modelContainer(container)
                        .onAppear {
                            showLaunchRemindersIfNeeded()

                            // Run due audio-only cleanup and schedule future checks when transcript cleanup is not managing retention.
                            if !UserDefaults.standard.bool(forKey: CleanupSettingsKeys.isTranscriptionCleanupEnabled)
                                && UserDefaults.standard.bool(forKey: CleanupSettingsKeys.isAudioCleanupEnabled)
                            {
                                Task {
                                    await audioCleanupManager.runAutomaticCleanupIfNeeded(
                                        modelContext: container.mainContext)
                                }
                                audioCleanupManager.startAutomaticCleanup(modelContext: container.mainContext)
                            }

                            // Process any pending open-file request now that the main ContentView is ready.
                            if let pendingURL = appDelegate.pendingOpenFileURL {
                                NotificationCenter.default.post(
                                    name: .navigateToDestination, object: nil,
                                    userInfo: ["destination": "Transcribe Audio"])
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                    NotificationCenter.default.post(
                                        name: .openFileForTranscription, object: nil, userInfo: ["url": pendingURL])
                                }
                                appDelegate.pendingOpenFileURL = nil
                            }
                        }
                } else {
                    OnboardingView(hasCompletedOnboardingV2: $hasCompletedOnboardingV2)
                        .environmentObject(engine)
                        .environmentObject(whisperModelManager)
                        .environmentObject(fluidAudioModelManager)
                        .environmentObject(transcriptionModelManager)
                        .environmentObject(recorderUIManager)
                        .environmentObject(aiService)
                        .environmentObject(enhancementService)
                        .frame(
                            minWidth: AppWindowLayout.minimumWidth,
                            maxWidth: .infinity,
                            minHeight: AppWindowLayout.minimumHeight,
                            maxHeight: .infinity
                        )
                }
            }
            .background(
                WindowAccessor { window in
                    WindowManager.shared.configureWindow(window)
                }
            )
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: AppWindowLayout.defaultWidth, height: AppWindowLayout.defaultHeight)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        #if DEBUG
            WindowGroup("Debug") {
                Button("Toggle Menu Bar Only") {
                    menuBarManager.isMenuBarOnly.toggle()
                }
            }
        #endif
    }

    /// Only one notification fits on screen, so show at most one launch reminder.
    private func showLaunchRemindersIfNeeded() {
        guard !didShowLaunchReminders else { return }
        didShowLaunchReminders = true

        switch ControlPermission.status {
        case .granted:
            break
        case .chosenAppsOnly:
            NotificationManager.shared.showNotification(
                title: String(localized: "Murmur needs full access to work properly."),
                type: .warning,
                duration: 7.0,
                actionButton: (String(localized: "Open Settings"), ControlPermission.openSettings)
            )
            return
        case .notGranted:
            NotificationManager.shared.showNotification(
                title: String(localized: "Allow Murmur in \(ControlPermission.settingsName)"),
                type: .warning,
                duration: 7.0,
                actionButton: (String(localized: "Open Settings"), ControlPermission.openSettings)
            )
            return
        }

        if !ModeManager.shared.hasEnabledConfiguration {
            NotificationManager.shared.showNotification(
                title: String(localized: "No mode configured"),
                type: .warning,
                duration: 7.0,
                actionButton: (String(localized: "Manage Modes"), ModeSetupNavigator.openModesSettings)
            )
            return
        }

        // The user allowed it once, but macOS stopped honouring it, for example after a change of signature.
        if ScreenCaptureService.isPermissionLost {
            NotificationManager.shared.showNotification(
                title: String(localized: "Screen Recording looks on, but macOS refuses it since Murmur was updated. Turn it off and on again, or remove Murmur with − and add it back, then restart Murmur."),
                type: .warning,
                duration: 12.0,
                actionButton: (String(localized: "Open Settings"), ScreenCaptureService.requestPermissionAgain)
            )
        }
    }
}

private struct MurmurMainWindowRootView: View {
    let engine: MurmurEngine
    let whisperModelManager: WhisperModelManager
    let fluidAudioModelManager: FluidAudioModelManager
    let transcriptionModelManager: TranscriptionModelManager
    let recorderUIManager: RecorderUIManager
    let recordingShortcutManager: RecordingShortcutManager
    let menuBarManager: MenuBarManager
    let mainWindowNavigation: MainWindowNavigation
    let aiService: AIService
    let enhancementService: AIEnhancementService
    let container: ModelContainer
    weak var appDelegate: AppDelegate?

    @AppStorage(OnboardingSettings.completedV2Key) private var hasCompletedOnboardingV2 = false

    var body: some View {
        Group {
            if hasCompletedOnboardingV2 {
                ContentView()
                    .environmentObject(engine)
                    .environmentObject(whisperModelManager)
                    .environmentObject(fluidAudioModelManager)
                    .environmentObject(transcriptionModelManager)
                    .environmentObject(recorderUIManager)
                    .environmentObject(recordingShortcutManager)
                    .environmentObject(menuBarManager)
                    .environmentObject(mainWindowNavigation)
                    .environmentObject(aiService)
                    .environmentObject(enhancementService)
                    .modelContainer(container)
                    .onAppear {
                        if let pendingURL = appDelegate?.pendingOpenFileURL {
                            NotificationCenter.default.post(
                                name: .navigateToDestination, object: nil,
                                userInfo: ["destination": "Transcribe Audio"])
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                NotificationCenter.default.post(
                                    name: .openFileForTranscription, object: nil, userInfo: ["url": pendingURL])
                            }
                            appDelegate?.pendingOpenFileURL = nil
                        }
                    }
            } else {
                OnboardingView(hasCompletedOnboardingV2: $hasCompletedOnboardingV2)
                    .environmentObject(engine)
                    .environmentObject(whisperModelManager)
                    .environmentObject(fluidAudioModelManager)
                    .environmentObject(transcriptionModelManager)
                    .environmentObject(recorderUIManager)
                    .environmentObject(aiService)
                    .environmentObject(enhancementService)
                    .frame(
                        minWidth: AppWindowLayout.minimumWidth,
                        maxWidth: .infinity,
                        minHeight: AppWindowLayout.minimumHeight,
                        maxHeight: .infinity
                    )
            }
        }
    }
}

struct WindowAccessor: NSViewRepresentable {
    let callback: (NSWindow) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        notifyWindowIfNeeded(for: view, context: context)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        notifyWindowIfNeeded(for: nsView, context: context)
    }

    private func notifyWindowIfNeeded(for view: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = view.window,
                context.coordinator.window !== window
            {
                context.coordinator.window = window
                callback(window)
            }
        }
    }

    final class Coordinator {
        weak var window: NSWindow?
    }
}
