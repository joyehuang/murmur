import AVFoundation
import AppKit
import Foundation
import SwiftData
import SwiftUI
import os

private final class RealtimeAudioChunkGate: @unchecked Sendable {
    private struct State {
        var bufferedChunks: [Data] = []
        var callback: ((Data) -> Void)?
        var isActive = false
        var droppedChunks = 0
    }

    private let maxBufferedChunks = 2_048
    private let state = OSAllocatedUnfairLock(initialState: State())

    func receive(_ data: Data) {
        let callback = state.withLock { state -> ((Data) -> Void)? in
            guard state.isActive else {
                if state.bufferedChunks.count < maxBufferedChunks {
                    state.bufferedChunks.append(data)
                } else {
                    state.droppedChunks += 1
                }
                return nil
            }
            return state.callback
        }
        callback?(data)
    }

    func activate(_ callback: @escaping (Data) -> Void) -> Int {
        let initialState = state.withLock { state -> (chunks: [Data], droppedChunks: Int) in
            state.callback = callback
            state.isActive = false
            let chunks = state.bufferedChunks
            let droppedChunks = state.droppedChunks
            state.bufferedChunks.removeAll()
            state.droppedChunks = 0
            return (chunks, droppedChunks)
        }
        var chunksToSend = initialState.chunks
        var droppedChunks = initialState.droppedChunks

        while true {
            for chunk in chunksToSend {
                callback(chunk)
            }

            let nextState = state.withLock { state -> (chunks: [Data], droppedChunks: Int, finished: Bool) in
                let droppedChunks = state.droppedChunks
                state.droppedChunks = 0
                guard !state.bufferedChunks.isEmpty else {
                    state.isActive = true
                    return ([], droppedChunks, true)
                }
                let chunks = state.bufferedChunks
                state.bufferedChunks.removeAll()
                return (chunks, droppedChunks, false)
            }
            droppedChunks += nextState.droppedChunks

            if nextState.finished {
                return droppedChunks
            }
            chunksToSend = nextState.chunks
        }
    }

    func reset() -> Int {
        state.withLock { state -> Int in
            let droppedChunks = state.droppedChunks
            state.bufferedChunks.removeAll()
            state.callback = nil
            state.isActive = false
            state.droppedChunks = 0
            return droppedChunks
        }
    }
}

@MainActor
class MurmurEngine: NSObject, ObservableObject {
    private enum RecordingUseCase {
        case newSession
        case assistantFollowUp

        var isAssistantFollowUp: Bool {
            self == .assistantFollowUp
        }
    }

    @Published var recordingState: RecordingState = .idle {
        didSet {
            guard oldValue != recordingState else { return }
            recordingStartedAt = recordingState == .recording ? Date() : nil
            ShortcutDiagnostics.notice("recording-state old=\(oldValue) new=\(recordingState) visible=\(recorderUIManager?.isRecorderPanelVisible ?? false) startID=\(activeRecordingStartID?.uuidString ?? "none")")
        }
    }
    @Published var shouldCancelRecording = false
    @Published var partialTranscript: String = ""
    @Published private(set) var recordingStartedAt: Date?
    var currentSession: TranscriptionSession?
    private var currentSessionTranscriptionConfiguration: TranscriptionRuntimeConfiguration?
    private var liveStream: LiveDictationStream?
    private var activePipelineTask: Task<Void, Never>?
    private var activePipelineLiveStream: LiveDictationStream?
    private(set) var activeRecordingStartID: UUID?
    private var activePipelineTranscriptionID: UUID?
    private var canceledPipelineTranscriptionIDs = Set<UUID>()
    private var activeRecordingUseCase: RecordingUseCase = .newSession
    private var activePipelineUseCase: RecordingUseCase = .newSession
    private var activeRecordingContextStore: RecordingContextSnapshotStore?
    private var activeRecordingContextTasks: RecordingContextCaptureTasks?
    private var refinePreparationTask: Task<Void, Never>?

    let recorder = Recorder()
    var recordedFile: URL? = nil
    let recordingsDirectory: URL

    // Injected managers
    let whisperModelManager: WhisperModelManager
    let transcriptionModelManager: TranscriptionModelManager
    weak var recorderUIManager: RecorderPanelPresenting?

    let modelContext: ModelContext
    internal let serviceRegistry: TranscriptionServiceRegistry
    let enhancementService: AIEnhancementService?
    let assistantSession = AssistantSession()
    let assistantChat: AssistantChatService?
    private let pipeline: TranscriptionPipeline

    let logger = Logger(subsystem: "app.murmur", category: "MurmurEngine")

    init(
        modelContext: ModelContext,
        whisperModelManager: WhisperModelManager,
        transcriptionModelManager: TranscriptionModelManager,
        enhancementService: AIEnhancementService? = nil
    ) {
        self.modelContext = modelContext
        self.whisperModelManager = whisperModelManager
        self.transcriptionModelManager = transcriptionModelManager
        self.enhancementService = enhancementService
        if let aiService = enhancementService?.getAIService() {
            self.assistantChat = AssistantChatService(
                modelContext: modelContext,
                aiService: aiService
            )
        } else {
            self.assistantChat = nil
        }

        self.recordingsDirectory = AppDirectories.recordings

        self.serviceRegistry = TranscriptionServiceRegistry(
            modelProvider: whisperModelManager,
            modelsDirectory: whisperModelManager.modelsDirectory,
            modelContext: modelContext
        )
        self.pipeline = TranscriptionPipeline(
            modelContext: modelContext,
            serviceRegistry: serviceRegistry,
            enhancementService: enhancementService
        )

        super.init()

        setupNotifications()
        createRecordingsDirectoryIfNeeded()
    }

    private func createRecordingsDirectoryIfNeeded() {
        do {
            try FileManager.default.createDirectory(
                at: recordingsDirectory, withIntermediateDirectories: true, attributes: nil)
        } catch {
            logger.error("❌ Error creating recordings directory: \(error, privacy: .public)")
        }
    }

    // MARK: - Toggle Record

    func toggleRecord(modeId: UUID? = nil, isAssistantFollowUp: Bool = false, sendAfterPaste: Bool = false) async {
        if recordingState == .starting {
            await cancelRecording()
            return
        }

        if recordingState == .recording {
            // Stopping the hardware suspends. Keep all inputs tied to this recording
            // before cancellation or a new recording can replace the shared state.
            let audioURL = recordedFile
            ClipboardWatcher.shared.recordingDidStop()
            let contextStore = activeRecordingContextStore
            let contextCaptureTasks = activeRecordingContextTasks
            let session = currentSession
            let liveStream = self.liveStream
            self.liveStream = nil
            activePipelineLiveStream = liveStream
            defer {
                liveStream?.close()
                if activePipelineLiveStream === liveStream {
                    activePipelineLiveStream = nil
                }
            }
            let transcriptionConfiguration = currentSessionTranscriptionConfiguration
                ?? ModeRuntimeResolver.transcriptionConfiguration(transcriptionModelManager: transcriptionModelManager)
            if let language = transcriptionConfiguration?.language, contextStore?.language == nil {
                contextStore?.updateLanguage(language)
            }
            let transcription = audioURL.map {
                makeRecordingTranscription(for: $0, text: "", duration: 0, transcriptionStatus: .pending)
            }
            activePipelineUseCase = activeRecordingUseCase
            activeRecordingUseCase = .newSession
            activeRecordingStartID = nil
            partialTranscript = ""
            recordingState = .transcribing
            // 150 ms tail: the last syllable is often still being spoken as the hotkey is released.
            await recorder.stopRecording(trailingCapture: 0.15)
            liveStream?.flush()

            guard recordedFile == audioURL else {
                contextStore?.vocabularyPreparation.finish()
                contextCaptureTasks?.cancelAll()
                session?.cancel()
                if let transcription {
                    await saveCanceledRecording(transcription)
                }
                return
            }

            if let audioURL, let transcription {
                if !shouldCancelRecording {
                    modelContext.insert(transcription)
                    try? modelContext.save()
                    NotificationCenter.default.post(name: .transcriptionCreated, object: transcription)

                    let pipelineTask = Task { @MainActor [self] in
                        await self.runPipeline(
                            on: transcription,
                            audioURL: audioURL,
                            transcriptionConfiguration: transcriptionConfiguration,
                            session: session,
                            liveSessionID: liveStream?.sessionID,
                            contextStore: contextStore,
                            contextCaptureTasks: contextCaptureTasks,
                            sendAfterPaste: sendAfterPaste
                        )
                    }
                    activePipelineTask = pipelineTask
                    await pipelineTask.value
                    if activePipelineTask == pipelineTask {
                        activePipelineTask = nil
                    }
                } else {
                    await finishActiveRecorderCancellation()
                }
            } else {
                cancelCurrentSession()
                if !shouldCancelRecording {
                    logger.error("❌ No recorded file found after stopping recording")
                }
                recordingState = .idle
                await cleanupResources()
            }
        } else {
            let canContinueAssistantSession = isAssistantFollowUp && assistantSession.canSendFollowUp
            let recordingUseCase: RecordingUseCase = canContinueAssistantSession ? .assistantFollowUp : .newSession

            activePipelineTranscriptionID = nil
            shouldCancelRecording = false
            partialTranscript = ""
            activeRecordingUseCase = recordingUseCase
            clearActiveRecordingContext()

            if !recordingUseCase.isAssistantFollowUp {
                assistantSession.reset()
            }
            MurmurCaptureState.shared.recordingWillStart()
            AgentAskCenter.shared.recordingWillStart(
                canAnswer: !recordingUseCase.isAssistantFollowUp && !MurmurCaptureState.shared.isArmed)

            let startID = UUID()
            let permanentURL = recordingsDirectory.appendingPathComponent("\(UUID().uuidString).wav")
            recordedFile = permanentURL
            activeRecordingStartID = startID
            recordingState = .starting

            requestRecordPermission { [self] granted in
                if granted {
                    Task { @MainActor [self] in
                        guard self.activeRecordingStartID == startID, !self.shouldCancelRecording else { return }
                        guard await self.passesRecordingPreflight(),
                            self.activeRecordingStartID == startID,
                            !self.shouldCancelRecording
                        else {
                            return
                        }
                        guard self.recorderUIManager?.isRecorderPanelVisible ?? false else {
                            await self.cancelRecording()
                            return
                        }
                        let activeModeTask = ActiveWindowService.shared.beginApplyingConfiguration(modeId: modeId) {
                            [weak self] in
                            guard let self else { return false }
                            return self.activeRecordingStartID == startID && !self.shouldCancelRecording
                        }

                        var didEnterRecording = false
                        do {
                            let realtimeAudioGate = RealtimeAudioChunkGate()
                            self.recorder.onAudioChunk = realtimeAudioGate.receive

                            try await self.recorder.startRecording(toOutputFile: permanentURL)

                            guard self.activeRecordingStartID == startID,
                                self.recorderUIManager?.isRecorderPanelVisible ?? false,
                                !self.shouldCancelRecording
                            else {
                                ShortcutDiagnostics.notice("recording-start result=aborted startID=\(startID) currentStart=\(self.activeRecordingStartID == startID) visible=\(self.recorderUIManager?.isRecorderPanelVisible ?? false) cancelled=\(self.shouldCancelRecording)")
                                activeModeTask.cancel()
                                let shouldKeepRecordingFile = self.shouldCancelRecording
                                if self.activeRecordingStartID == startID {
                                    await self.recorder.stopRecording()
                                    guard self.activeRecordingStartID == startID else { return }
                                    if !shouldKeepRecordingFile {
                                        self.recordedFile = nil
                                    }
                                    self.recordingState = .idle
                                    self.activeRecordingStartID = nil
                                }
                                return
                            }

                            didEnterRecording = true
                            self.recordingState = .recording
                            // Preserve clipboard and frontmost app context before awaiting mode resolution
                            // or any later selected-text Copy operation.
                            let clipboardText = SelectedTextService.captureClipboardText()
                            self.startRecordingContextCapture(language: nil, clipboardText: clipboardText)

                            // Only retire the previous paste session once recording
                            // has actually started. Preflight/permission failures
                            // must leave it available for Auto Learn capture.
                            if AutoLearnSettings.isEnabled {
                                await AutoLearnService.shared.recordingDidStart()
                            }

                            guard self.recordingState == .recording,
                                self.activeRecordingStartID == startID,
                                !self.shouldCancelRecording
                            else {
                                return
                            }

                            await activeModeTask.value

                            guard self.recordingState == .recording,
                                self.activeRecordingStartID == startID,
                                !self.shouldCancelRecording
                            else {
                                return
                            }

                            let modelResolution = ModeRuntimeResolver.transcriptionModelResolution(
                                transcriptionModelManager: self.transcriptionModelManager
                            )
                            guard
                                let transcriptionConfiguration = ModeRuntimeResolver.transcriptionConfiguration(
                                    from: modelResolution
                                )
                            else {
                                let failure = self.recordingModelFailure(for: modelResolution)
                                NotificationManager.shared.showNotification(
                                    title: failure.title,
                                    type: .error,
                                    duration: 7.0,
                                    actionButton: (failure.actionLabel, failure.action)
                                )
                                await self.recorder.stopRecording()
                                try? FileManager.default.removeItem(at: permanentURL)
                                guard self.activeRecordingStartID == startID else { return }
                                self.recordedFile = nil
                                self.recordingState = .idle
                                self.activeRecordingStartID = nil
                                self.clearActiveRecordingContext()
                                await self.cleanupResources()
                                guard self.activeRecordingStartID == nil, self.recordingState == .idle else { return }
                                await self.recorderUIManager?.dismissRecorderPanel()
                                return
                            }

                            self.activeRecordingContextStore?.updateLanguage(transcriptionConfiguration.language)

                            if self.serviceRegistry.shouldUseRealtimeTranscription(for: transcriptionConfiguration),
                                let contextStore = self.activeRecordingContextStore
                            {
                                let session = self.serviceRegistry.createSession(
                                    for: transcriptionConfiguration,
                                    onPartialTranscript: { [weak self] partial in
                                        Task { @MainActor in
                                            guard let self,
                                                self.activeRecordingStartID == startID,
                                                self.recordingState == .recording
                                            else {
                                                return
                                            }
                                            self.partialTranscript = partial
                                        }
                                    }
                                )
                                self.currentSession = session
                                self.currentSessionTranscriptionConfiguration = transcriptionConfiguration
                                let realCallback = try await session.prepare(
                                    configuration: transcriptionConfiguration,
                                    vocabulary: contextStore.vocabularyPreparation.current
                                )

                                guard self.recordingState == .recording,
                                    self.activeRecordingStartID == startID,
                                    !self.shouldCancelRecording
                                else {
                                    session.cancel()
                                    _ = realtimeAudioGate.reset()
                                    return
                                }

                                if let realCallback {
                                    let droppedStartupChunks = realtimeAudioGate.activate(realCallback)
                                    if droppedStartupChunks > 0 {
                                        self.logger.warning(
                                            "Realtime startup audio gate dropped \(droppedStartupChunks, privacy: .public) chunks before streaming became active"
                                        )
                                    }
                                } else {
                                    _ = realtimeAudioGate.reset()
                                    self.recorder.onAudioChunk = nil
                                }
                            } else {
                                self.currentSession = nil
                                self.currentSessionTranscriptionConfiguration = nil
                                if let stream = self.startLiveStream(for: transcriptionConfiguration, startID: startID) {
                                    _ = realtimeAudioGate.activate(stream.sendAudio)
                                } else {
                                    self.recorder.onAudioChunk = nil
                                    _ = realtimeAudioGate.reset()
                                }
                            }

                            self.scheduleRefinePreparation(for: startID)

                            Task { @MainActor [weak self] in
                                guard let self, self.activeRecordingStartID == startID else { return }

                                let currentModel = ModeRuntimeResolver.transcriptionConfiguration(
                                    transcriptionModelManager: self.transcriptionModelManager
                                )?.model

                                if let model = currentModel,
                                    model.provider == .whisper
                                {
                                    if let localWhisperModel = self.whisperModelManager.availableModels.first(where: {
                                        $0.name == model.name
                                    }),
                                        self.whisperModelManager.whisperContext == nil
                                    {
                                        do {
                                            try await self.whisperModelManager.loadModel(localWhisperModel)
                                        } catch {
                                            self.logger.error("❌ Model loading failed: \(error, privacy: .public)")
                                        }
                                    }
                                } else if let fluidAudioModel = currentModel as? FluidAudioModel {
                                    // Unified streaming does not need the offline encoder.
                                    if transcriptionConfiguration.isRealtimeEnabled,
                                        FluidAudioModelManager.isParakeetUnifiedModel(named: fluidAudioModel.name)
                                    {
                                        return
                                    }
                                    try? await self.serviceRegistry.fluidAudioTranscriptionService.loadModel(
                                        for: fluidAudioModel)
                                } else if let transcribeCppModel = currentModel as? TranscribeCppModel {
                                    try? await self.serviceRegistry.transcribeCppTranscriptionService.loadModel(
                                        for: transcribeCppModel)
                                }

                            }

                        } catch {
                            activeModeTask.cancel()
                            if !didEnterRecording || self.activeRecordingStartID == startID {
                                try? FileManager.default.removeItem(at: permanentURL)
                            }
                            guard self.activeRecordingStartID == startID else {
                                self.logger.notice("Ignoring stale recording start failure for startID=\(startID, privacy: .public): \(error, privacy: .public)")
                                return
                            }
                            self.logger.error("Recording failed to start: \(error, privacy: .public)")
                            let audioFailure = self.recordingAudioFailure(for: error)
                            if audioFailure == nil {
                                await self.recorder.stopRecording()
                            }
                            guard self.activeRecordingStartID == startID else { return }
                            self.cancelCurrentSession()
                            self.recordingState = .idle
                            self.recordedFile = nil
                            self.activeRecordingStartID = nil
                            self.clearActiveRecordingContext()
                            await self.cleanupResources()
                            guard self.activeRecordingStartID == nil, self.recordingState == .idle else { return }
                            if let failure = audioFailure {
                                NotificationManager.shared.showNotification(
                                    title: failure.title,
                                    type: .error,
                                    duration: 7.0,
                                    actionButton: (failure.actionLabel, failure.action)
                                )
                            } else {
                                NotificationManager.shared.showNotification(
                                    title: String(localized: "Recording failed to start"), type: .error)
                            }
                            await self.recorderUIManager?.dismissRecorderPanel()
                        }
                    }
                } else {
                    if activeRecordingStartID == startID {
                        activeRecordingStartID = nil
                        recordedFile = nil
                        recordingState = .idle
                    }
                    logger.error("Recording permission denied")
                }
            }
        }
    }

    private func requestRecordPermission(response: @escaping (Bool) -> Void) {
        response(true)
    }

    @MainActor
    private func recordingModelFailure(
        for resolution: ModeTranscriptionModelResolution
    ) -> (title: String, actionLabel: String, action: () -> Void) {
        switch resolution {
        case .noMode:
            return (
                String(localized: "No mode configured"),
                String(localized: "Manage Modes"),
                ModeSetupNavigator.openModesSettings
            )
        case .noSelection(let mode):
            return (
                String(
                    format: String(localized: "No transcription model is selected for the '%@' mode"),
                    mode.name
                ),
                String(localized: "Manage Modes"),
                ModeSetupNavigator.openModesSettings
            )
        case .modelNotFound(let mode):
            return (
                String(
                    format: String(localized: "The transcription model selected for the '%@' mode is unavailable"),
                    mode.name
                ),
                String(localized: "Manage Modes"),
                ModeSetupNavigator.openModesSettings
            )
        case .unavailable(let mode, let model), .available(let mode, let model):
            return (
                String(
                    format: String(localized: "'%@' is not available for the %@ mode"),
                    model.displayName,
                    mode.name
                ),
                String(localized: "Manage AI Models"),
                ModeSetupNavigator.openModelsSettings
            )
        }
    }

    /// Checks requirements that do not depend on asynchronous app and URL mode resolution.
    @MainActor
    private func passesRecordingPreflight() async -> Bool {
        if !ModeManager.shared.hasEnabledConfiguration {
            await failRecordingPreflight(
                title: String(localized: "No mode configured"),
                actionLabel: String(localized: "Manage Modes"),
                action: ModeSetupNavigator.openModesSettings
            )
            return false
        }

        return true
    }

    @MainActor
    private func failRecordingPreflight(
        title: String,
        actionLabel: String,
        action: @escaping () -> Void
    ) async {
        logger.error("❌ Recording preflight failed: \(title, privacy: .public)")
        activeRecordingStartID = nil
        recordedFile = nil
        recordingState = .idle
        NotificationManager.shared.showNotification(
            title: title,
            type: .error,
            duration: 7.0,
            actionButton: (actionLabel, action)
        )
        await recorderUIManager?.dismissRecorderPanel()
    }

    // MARK: - Recording Context

    private func startRecordingContextCapture(language: String?, clipboardText: String?) {
        clearActiveRecordingContext()

        let store = RecordingContextSnapshotStore(
            savedVocabulary: CustomVocabularyService.shared.loadSavedVocabulary(from: modelContext)
        )
        store.updateClipboardText(clipboardText)
        activeRecordingContextStore = store
        activeRecordingContextTasks = RecordingContextCaptureService.startCapture(
            into: store,
            language: language
        )
    }

    /// Text while recording from the local server. The finished recording is still sent as a file.
    private func startLiveStream(
        for configuration: TranscriptionRuntimeConfiguration, startID: UUID
    ) -> LiveDictationStream? {
        let streamSessionID = UUID().uuidString
        guard UserDefaults.standard.bool(forKey: LiveDictationStream.enabledKey),
            let model = configuration.model as? CustomCloudModel,
            let endpoint = URL(string: model.apiEndpoint),
            let stream = LiveDictationStream(
                endpoint: endpoint,
                language: configuration.language,
                sessionID: streamSessionID,
                onText: { [weak self] text in
                    guard let self, self.activeRecordingStartID == startID, self.recordingState == .recording
                    else { return }
                    self.partialTranscript = text
                },
                onStage: { [weak self] stage in
                    guard let self,
                        stage == "polishing",
                        self.recordingState == .transcribing,
                        !self.shouldCancelRecording,
                        self.activePipelineLiveStream?.sessionID == streamSessionID
                    else { return }
                    self.recordingState = .enhancing
                })
        else { return nil }
        liveStream = stream

        let store = activeRecordingContextStore
        let captures = activeRecordingContextTasks
        let requestContext = configuration.requestContext
        let sendContext = { @MainActor [weak stream, weak store] in
            guard let stream else { return }
            stream.setContext(
                OpenAICompatibleTranscriptionService.localServerFields(
                    for: requestContext.withSnapshot(store?.snapshot.forRequest)))
        }
        Task { @MainActor in
            if let captures {
                await captures.inlineEditCapture.value
                await captures.windowTitleCapture.value
                await captures.selectionCapture.value
            }
            sendContext()
            store?.onAttachmentChange = sendContext

            if let captures {
                await captures.screenCapture.value
                guard store?.snapshot.screenText != nil else { return }
                sendContext()
            }
        }
        return stream
    }

    private func clearActiveRecordingContext() {
        activeRecordingContextStore?.vocabularyPreparation.finish()
        activeRecordingContextTasks?.cancelAll()
        activeRecordingContextTasks = nil
        activeRecordingContextStore = nil
    }

    // MARK: - Pipeline Dispatch

    private func runPipeline(
        on transcription: Transcription,
        audioURL: URL,
        transcriptionConfiguration: TranscriptionRuntimeConfiguration?,
        session: TranscriptionSession?,
        liveSessionID: String?,
        contextStore: RecordingContextSnapshotStore?,
        contextCaptureTasks: RecordingContextCaptureTasks?,
        sendAfterPaste: Bool
    ) async {
        defer { contextCaptureTasks?.cancelAll() }
        guard let transcriptionConfiguration else {
            contextStore?.vocabularyPreparation.finish()
            transcription.text = String(localized: "Transcription Failed: No model selected")
            transcription.transcriptionStatus = TranscriptionStatus.failed.rawValue
            SessionMetricRecorder.recordOutcome(of: transcription, in: modelContext)
            try? modelContext.save()
            DashboardStatsCache.statsDidChange()
            recordingState = .idle
            activePipelineUseCase = .newSession
            return
        }

        let transcriptionID = transcription.id
        activePipelineTranscriptionID = transcriptionID
        let shouldCancel = { [weak self] in
            guard let self else { return false }
            return self.canceledPipelineTranscriptionIDs.contains(transcriptionID)
                || (self.activePipelineTranscriptionID == transcriptionID && self.shouldCancelRecording)
        }

        let vocabularyPreparation = contextStore?.vocabularyPreparation ?? RecordingVocabularyPreparation(
            savedVocabulary: CustomVocabularyService.shared.loadSavedVocabulary(from: modelContext)
        )

        await pipeline.run(
            transcription: transcription,
            audioURL: audioURL,
            transcriptionConfiguration: transcriptionConfiguration,
            formattingConfiguration: {
                ModeRuntimeResolver.transcriptionFormattingConfiguration()
            },
            session: session,
            triggerWordModeSelection: { [weak self] text in
                self?.selectTriggerWordModeIfNeeded(for: text)
            },
            enhancementConfiguration: { [weak self] in
                guard let self,
                    let enhancementService = self.enhancementService,
                    let aiService = enhancementService.getAIService()
                else {
                    return nil
                }
                return ModeRuntimeResolver.currentEnhancementConfiguration(
                    enhancementService: enhancementService,
                    aiService: aiService
                )
            },
            vocabularyPreparation: vocabularyPreparation,
            recordingContextSnapshot: {
                contextStore?.snapshot
            },
            liveSessionID: liveSessionID,
            cancelContextCapture: {
                contextCaptureTasks?.cancelAll()
            },
            outputConfiguration: {
                ModeRuntimeResolver.outputConfiguration()
            },
            sendAfterPaste: sendAfterPaste,
            onStateChange: { [weak self] state in
                guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                self.recordingState = state
            },
            shouldCancel: shouldCancel,
            onCancel: { [weak self, session] in
                guard let self else { return }
                self.cancelPipelineSession(transcriptionID: transcriptionID, session: session)
            },
            onDismiss: { [weak self] in
                guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                await self.recorderUIManager?.dismissRecorderPanel()
            },
            assistant: TranscriptionPipeline.AssistantHooks(
                isFollowUp: activePipelineUseCase.isAssistantFollowUp,
                sendFollowUp: { [weak self] text, transcription in
                    guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                    await self.sendAssistantFollowUp(text, transcription: transcription)
                },
                startResponse: { [weak self] transcript, configuration in
                    guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                    self.assistantSession.beginInitialResponse(
                        transcript: transcript,
                        provider: configuration.provider,
                        modelName: configuration.modelName ?? configuration.provider?.defaultModel,
                        modeName: configuration.mode?.name,
                        modeEmoji: configuration.mode?.icon.value,
                        promptName: configuration.prompt?.title
                    )
                },
                showResponse: { [weak self] response, systemPrompt in
                    guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                    await self.completeAssistantResponse(response, systemPrompt: systemPrompt)
                },
                failResponse: { [weak self] message in
                    guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                    self.assistantSession.fail(message)
                }
            )
        )

        defer {
            canceledPipelineTranscriptionIDs.remove(transcriptionID)
        }

        guard activePipelineTranscriptionID == transcriptionID else { return }
        await cleanupResources()
        guard activePipelineTranscriptionID == transcriptionID else { return }

        activePipelineTranscriptionID = nil
        currentSession = nil
        currentSessionTranscriptionConfiguration = nil
        recordedFile = nil
        shouldCancelRecording = false
        activePipelineUseCase = .newSession
        clearActiveRecordingContext()

        if recordingState == .transcribing || recordingState == .enhancing || recordingState == .busy {
            recordingState = .idle
        }
    }

    private func selectTriggerWordModeIfNeeded(for text: String) -> String? {
        guard let (triggeredMode, processedText) = ModeManager.shared.getConfigurationForTriggerWord(text) else {
            return nil
        }

        ModeManager.shared.setActiveConfiguration(triggeredMode)
        return processedText
    }

    // MARK: - Cancellation

    func cancelRecording() async {
        let shouldFinishSessionImmediately: Bool
        switch recordingState {
        case .starting, .recording:
            requestRecordingCancellation()
            await finishActiveRecorderCancellation()
            shouldFinishSessionImmediately = false
        case .transcribing, .enhancing:
            requestRecordingCancellation()
            partialTranscript = ""
            recordingState = .idle
            shouldFinishSessionImmediately = false
        case .idle, .busy:
            partialTranscript = ""
            shouldCancelRecording = false
            recordingState = .idle
            shouldFinishSessionImmediately = true
        }

        if shouldFinishSessionImmediately {
            await finishRecorderSession()
        }
    }

    func resetRecordingSession() async {
        cancelActivePipeline()
        cancelCurrentSession()
        activeRecordingStartID = nil
        activePipelineTranscriptionID = nil
        canceledPipelineTranscriptionIDs.removeAll()
        shouldCancelRecording = false
        partialTranscript = ""
        assistantSession.reset()
        activeRecordingUseCase = .newSession
        activePipelineUseCase = .newSession
        clearActiveRecordingContext()
        await recorder.stopRecording()
        recordedFile = nil
        recordingState = .idle
        await cleanupResources()
    }

    private func requestRecordingCancellation() {
        shouldCancelRecording = true

        if (recordingState == .transcribing || recordingState == .enhancing),
            let activePipelineTranscriptionID
        {
            canceledPipelineTranscriptionIDs.insert(activePipelineTranscriptionID)
        }

        cancelActivePipeline()
        cancelCurrentSession()
    }

    private func cancelActivePipeline() {
        activePipelineTask?.cancel()
        activePipelineTask = nil
        activePipelineLiveStream?.close()
        activePipelineLiveStream = nil
    }

    private func finishActiveRecorderCancellation() async {
        activeRecordingStartID = nil
        clearActiveRecordingContext()
        await recorder.stopRecording()
        await saveCanceledRecording()
        recordedFile = nil
        partialTranscript = ""
        recordingState = .idle
        await cleanupResources()
    }

    private func saveCanceledRecording() async {
        guard let recordedFile else { return }

        let transcription = makeRecordingTranscription(
            for: recordedFile,
            text: Transcription.canceledTranscriptionText,
            duration: 0,
            transcriptionStatus: .canceled
        )
        await saveCanceledRecording(transcription)
    }

    private func saveCanceledRecording(_ transcription: Transcription) async {
        guard let audioFileURL = transcription.audioFileURL,
            let audioURL = URL(string: audioFileURL),
            FileManager.default.fileExists(atPath: audioURL.path)
        else { return }

        let duration = await AudioFileMetadata.duration(for: audioURL)
        transcription.markAsCanceledTranscription(duration: duration)

        modelContext.insert(transcription)
        SessionMetricRecorder.recordOutcome(of: transcription, in: modelContext)

        do {
            try modelContext.save()
            NotificationCenter.default.post(name: .transcriptionCreated, object: transcription)
            DashboardStatsCache.statsDidChange()
        } catch {
            logger.error("Failed to save canceled recording: \(error, privacy: .public)")
        }
    }

    private func makeRecordingTranscription(
        for audioURL: URL,
        text: String,
        duration: TimeInterval,
        transcriptionStatus: TranscriptionStatus
    ) -> Transcription {
        let modeMetadata = currentModeMetadata()

        return Transcription(
            text: text,
            duration: duration,
            audioFileURL: audioURL.absoluteString,
            transcriptionModelName: ModeRuntimeResolver.transcriptionConfiguration(
                transcriptionModelManager: transcriptionModelManager
            )?.model.displayName,
            modeName: modeMetadata.name,
            modeEmoji: modeMetadata.emoji,
            transcriptionStatus: transcriptionStatus
        )
    }

    private func currentModeMetadata() -> (name: String?, emoji: String?) {
        guard let mode = ModeManager.shared.currentEffectiveConfiguration,
            mode.isEnabled
        else {
            return (nil, nil)
        }

        return (mode.name, mode.icon.value)
    }

    private func scheduleRefinePreparation(for recordingStartID: UUID) {
        refinePreparationTask?.cancel()

        refinePreparationTask = Task { @MainActor [weak self] in
            guard let self,
                self.recordingState == .recording,
                self.activeRecordingStartID == recordingStartID,
                !self.shouldCancelRecording,
                let enhancementService = self.enhancementService,
                let aiService = enhancementService.getAIService()
            else {
                return
            }

            let initialConfiguration = ModeRuntimeResolver.currentEnhancementConfiguration(
                enhancementService: enhancementService,
                aiService: aiService
            )
            guard initialConfiguration.isEnabled,
                initialConfiguration.provider == .refine
            else {
                return
            }

            // Preserve an already-warm XPC model immediately, while retaining the
            // debounce below before any new model preparation begins.
            await RefineService.keepPreparedModelWarmForRecording()

            do {
                try await Task.sleep(for: .milliseconds(450))
            } catch {
                return
            }

            guard self.recordingState == .recording,
                self.activeRecordingStartID == recordingStartID,
                !self.shouldCancelRecording
            else {
                return
            }

            let configuration = ModeRuntimeResolver.currentEnhancementConfiguration(
                enhancementService: enhancementService,
                aiService: aiService
            )
            guard configuration.isEnabled, configuration.provider == .refine else {
                return
            }

            await RefineService.service(named: configuration.modelName)?.prepareForRecording()
        }
    }

    // MARK: - Resource Cleanup

    private func cancelPipelineSession(transcriptionID: UUID, session: TranscriptionSession?) {
        session?.cancel()

        guard activePipelineTranscriptionID == transcriptionID else {
            logger.notice("Skipping stale pipeline cleanup")
            return
        }

        currentSession = nil
        currentSessionTranscriptionConfiguration = nil
    }

    private func cancelCurrentSession() {
        liveStream?.close()
        liveStream = nil
        currentSession?.cancel()
        currentSession = nil
        currentSessionTranscriptionConfiguration = nil
    }

    private func finishRecorderSession() async {
        let preparationTask = refinePreparationTask
        refinePreparationTask = nil
        preparationTask?.cancel()

        await preparationTask?.value
        await RefineService.unloadPreparedModelIfNeeded()
    }

    func cleanupResources() async {
        guard activeRecordingStartID == nil,
            recordingState != .starting,
            recordingState != .recording
        else {
            logger.notice("cleanupResources: skipped because a recording is active")
            return
        }
        logger.notice("cleanupResources: releasing model resources")
        activeRecordingUseCase = .newSession
        await finishRecorderSession()
        guard activeRecordingStartID == nil,
            recordingState != .starting,
            recordingState != .recording
        else {
            logger.notice("cleanupResources: aborted after finishRecorderSession because a new recording started")
            return
        }
        await whisperModelManager.cleanupResources()
        guard activeRecordingStartID == nil,
            recordingState != .starting,
            recordingState != .recording
        else {
            logger.notice("cleanupResources: aborted after whisper cleanup because a new recording started")
            return
        }
        await serviceRegistry.cleanup()
        logger.notice("cleanupResources: completed")
    }

    // MARK: - Notification Handling

    func setupNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePromptChange),
            name: .promptDidChange,
            object: nil
        )
    }

    @objc func handlePromptChange() {
        Task {
            let currentPrompt =
                UserDefaults.standard.string(forKey: "TranscriptionPrompt")
                ?? whisperModelManager.whisperPrompt.transcriptionPrompt
            if let context = whisperModelManager.whisperContext {
                await context.setPrompt(currentPrompt)
            }
        }
    }
}

enum AudioFileMetadata {
    static func duration(for url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return 0 }
        let seconds = CMTimeGetSeconds(duration)
        return seconds.isFinite ? seconds : 0
    }
}
