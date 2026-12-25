import AVFoundation
import Foundation
import SwiftData
import SwiftUI
import os

struct AudioRetranscriptionResult {
    let transcription: Transcription
    let enhancementFailure: String?
}

@MainActor
class AudioTranscriptionService: ObservableObject {
    @Published var isTranscribing = false
    @Published var currentError: TranscriptionError?

    private let modelContext: ModelContext
    private let enhancementService: AIEnhancementService?
    private let logger = Logger(subsystem: "app.murmur", category: "AudioTranscriptionService")
    private let serviceRegistry: TranscriptionServiceRegistry

    enum TranscriptionError: Error, LocalizedError {
        case noAudioFile
        case noSpeech
        case transcriptionFailed
        case modelNotLoaded
        case invalidAudioFormat

        var errorDescription: String? {
            switch self {
            case .noAudioFile: String(localized: "Audio file is unavailable")
            case .noSpeech: String(localized: "No speech was found in this recording.")
            case .transcriptionFailed, .modelNotLoaded, .invalidAudioFormat:
                String(localized: "Retranscription failed")
            }
        }
    }

    init(modelContext: ModelContext, engine: MurmurEngine) {
        self.modelContext = modelContext
        self.enhancementService = engine.enhancementService
        self.serviceRegistry = TranscriptionServiceRegistry(
            modelProvider: engine.whisperModelManager, modelsDirectory: engine.whisperModelManager.modelsDirectory,
            modelContext: modelContext)
    }

    init(
        modelContext: ModelContext, serviceRegistry: TranscriptionServiceRegistry,
        enhancementService: AIEnhancementService?
    ) {
        self.modelContext = modelContext
        self.enhancementService = enhancementService
        self.serviceRegistry = serviceRegistry
    }

    /// Transcribes `url` again. With `original`, the result is written back into that record
    /// (used to repair failed or canceled entries in place); otherwise a new history entry is created.
    func retranscribeAudio(
        from url: URL, using model: any TranscriptionModel, mode: ModeConfig? = nil,
        replacing original: Transcription? = nil
    ) async throws
        -> AudioRetranscriptionResult
    {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TranscriptionError.noAudioFile
        }

        await MainActor.run {
            isTranscribing = true
        }

        do {
            let mode = mode ?? ModeManager.shared.currentEffectiveConfiguration
            let language = TranscriptionLanguageSupport.validLanguageOrFallback(
                mode?.selectedLanguage,
                for: model,
                realtimeEnabled: mode?.isRealtimeTranscriptionEnabled
            )
            let vocabulary = CustomVocabularyService.shared.loadSavedVocabulary(from: modelContext)
            let requestContext = TranscriptionRequestContext(
                language: language,
                prompt: model.provider == .whisper ? WhisperPrompt.resolvedPrompt(for: language) : nil,
                vocabulary: vocabulary,
                zoomTextPolishingEnabled: mode?.zoomTextPolishingEnabled ?? false
            )
            // The app it was dictated into isn't stored. Without a value the local server would file it as a note.
            .withFocusedApp(name: nil, bundleID: "unknown")
            let modeName = (mode?.isEnabled == true) ? mode?.name : nil
            let modeEmoji = (mode?.isEnabled == true) ? mode?.icon.value : nil

            let transcriptionStart = Date()
            var text = try await serviceRegistry.transcribe(audioURL: url, model: model, context: requestContext)
            let transcriptionDuration = Date().timeIntervalSince(transcriptionStart)
            let serverTiming = TranscriptionServerTimings.shared.take(for: url)
            let modelOutput = text
            text = TranscriptionOutputFilter.filter(text, language: language)
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = try await vocabulary.correctTranscription(text)
            let formattingConfiguration = ModeRuntimeResolver.transcriptionFormattingConfiguration(mode: mode)

            if formattingConfiguration.isTextFormattingEnabled {
                text = ParagraphFormatter.format(text)
            }

            text = WordReplacementService.shared.applyReplacements(to: text, using: modelContext)
            let cleanedText = text
            // An empty result would turn a failed entry into a blank transcript.
            if original != nil && cleanedText.isEmpty { throw TranscriptionError.noSpeech }

            let audioAsset = AVURLAsset(url: url)
            let duration = CMTimeGetSeconds(try await audioAsset.load(.duration))
            let recordingsDirectory = AppDirectories.recordings

            let permanentURLString: String
            if original != nil {
                // Repairing in place: keep the recording the entry already points to.
                permanentURLString = url.absoluteString
            } else {
                let fileName = "retranscribed_\(UUID().uuidString).wav"
                let permanentURL = recordingsDirectory.appendingPathComponent(fileName)

                do {
                    try FileManager.default.copyItem(at: url, to: permanentURL)
                } catch {
                    logger.error("❌ Failed to create permanent copy of audio: \(error, privacy: .public)")
                    isTranscribing = false
                    throw error
                }
                permanentURLString = permanentURL.absoluteString
            }

            let originalText = cleanedText
            let enhancementConfiguration =
                enhancementService
                .flatMap { service in
                    service.getAIService().map { aiService in
                        ModeRuntimeResolver.currentEnhancementConfiguration(
                            mode: mode,
                            enhancementService: service,
                            aiService: aiService
                        )
                    }
                }

            let newTranscription: Transcription
            var enhancementFailure: String?

            // Apply AI enhancement if enabled
            if let enhancementService = enhancementService,
                let enhancementConfiguration,
                enhancementConfiguration.isEnabled,
                enhancementService.isConfigured(for: enhancementConfiguration)
            {
                do {
                    let enhancementResult = try await enhancementService.enhance(
                        text,
                        configuration: enhancementConfiguration,
                        vocabulary: vocabulary
                    )
                    newTranscription = Transcription(
                        text: originalText,
                        rawText: modelOutput,
                        duration: duration,
                        enhancedText: enhancementResult.text,
                        audioFileURL: permanentURLString,
                        transcriptionModelName: model.displayName,
                        aiEnhancementModelName: enhancementConfiguration.modelName
                            ?? enhancementConfiguration.provider?.defaultModel,
                        promptName: enhancementResult.promptName
                            ?? enhancementConfiguration.prompt?.title,
                        transcriptionDuration: transcriptionDuration,
                        enhancementDuration: enhancementResult.duration,
                        aiRequestSystemMessage: enhancementResult.systemMessage,
                        aiRequestUserMessage: enhancementResult.userMessage,
                        modeName: modeName,
                        modeEmoji: modeEmoji,
                        transcriptionStatus: .completed
                    )
                } catch {
                    let failureDescription = EnhancementFailureFormatter.description(for: error)
                    let failureMessage = EnhancementFailureFormatter.message(description: failureDescription)
                    enhancementFailure = failureDescription
                    newTranscription = Transcription(
                        text: originalText,
                        rawText: modelOutput,
                        duration: duration,
                        enhancedText: failureMessage,
                        audioFileURL: permanentURLString,
                        transcriptionModelName: model.displayName,
                        aiEnhancementModelName: enhancementConfiguration.modelName
                            ?? enhancementConfiguration.provider?.defaultModel,
                        promptName: enhancementConfiguration.prompt?.title,
                        transcriptionDuration: transcriptionDuration,
                        modeName: modeName,
                        modeEmoji: modeEmoji,
                        transcriptionStatus: .completed
                    )
                }
            } else {
                newTranscription = Transcription(
                    text: originalText,
                    rawText: modelOutput,
                    duration: duration,
                    audioFileURL: permanentURLString,
                    transcriptionModelName: model.displayName,
                    promptName: nil,
                    transcriptionDuration: transcriptionDuration,
                    modeName: modeName,
                    modeEmoji: modeEmoji,
                    transcriptionStatus: .completed
                )
            }

            newTranscription.applyServerTiming(serverTiming)
            let savedTranscription = try commit(newTranscription, replacing: original)
            isTranscribing = false
            return AudioRetranscriptionResult(
                transcription: savedTranscription,
                enhancementFailure: enhancementFailure
            )
        } catch {
            logger.error("❌ Transcription failed: \(error, privacy: .public)")
            currentError = .transcriptionFailed
            isTranscribing = false
            throw error
        }
    }

    /// Inserts a fresh entry, or copies the new result into `original` so a failed entry becomes a real transcript.
    private func commit(_ fresh: Transcription, replacing original: Transcription?) throws -> Transcription {
        let target: Transcription
        if let original {
            // Deleted from History while it was being transcribed.
            guard original.modelContext != nil, !original.isDeleted else { throw CancellationError() }
            original.text = fresh.text
            original.rawText = fresh.rawText
            original.enhancedText = fresh.enhancedText
            original.duration = fresh.duration
            original.transcriptionModelName = fresh.transcriptionModelName
            original.aiEnhancementModelName = fresh.aiEnhancementModelName
            original.promptName = fresh.promptName
            original.transcriptionDuration = fresh.transcriptionDuration
            original.enhancementDuration = fresh.enhancementDuration
            original.aiRequestSystemMessage = fresh.aiRequestSystemMessage
            original.aiRequestUserMessage = fresh.aiRequestUserMessage
            original.modeName = fresh.modeName
            original.modeEmoji = fresh.modeEmoji
            original.serverASRMs = fresh.serverASRMs
            original.serverPolishMs = fresh.serverPolishMs
            original.serverPolishMode = fresh.serverPolishMode
            original.transcriptionStatus = TranscriptionStatus.completed.rawValue
            target = original
        } else {
            modelContext.insert(fresh)
            target = fresh
        }
        do {
            try modelContext.save()
            DashboardStatsCache.statsDidChange()
            if original == nil {
                NotificationCenter.default.post(name: .transcriptionCreated, object: target)
            }
            NotificationCenter.default.post(name: .transcriptionCompleted, object: target)
        } catch {
            logger.error("❌ Failed to save transcription: \(error, privacy: .public)")
            modelContext.rollback()
            throw error
        }
        return target
    }
}
