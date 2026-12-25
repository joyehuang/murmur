import AppKit
import SwiftData
import SwiftUI

@MainActor
final class HistoryDetailActions: ObservableObject {
    @Published private(set) var isEnhancing = false

    static var selectedMode: ModeConfig? {
        ModeManager.shared.currentEffectiveConfiguration
    }

    static func enhancementConfiguration(
        enhancementService: AIEnhancementService
    ) -> EnhancementRuntimeConfiguration? {
        guard let aiService = enhancementService.getAIService() else { return nil }
        return ModeRuntimeResolver.currentEnhancementConfiguration(
            mode: selectedMode,
            enhancementService: enhancementService,
            aiService: aiService
        )
    }

    static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
    }

    // MARK: - Enhance

    func enhance(
        _ transcription: Transcription,
        using prompt: CustomPrompt,
        enhancementService: AIEnhancementService,
        modelContext: ModelContext
    ) {
        guard let baseConfiguration = Self.enhancementConfiguration(enhancementService: enhancementService) else {
            showError(String(localized: "AI Enhancement is not enabled or configured"))
            return
        }

        isEnhancing = true
        let configuration = baseConfiguration.replacingPrompt(prompt)

        Task {
            do {
                transcription.aiEnhancementModelName =
                    configuration.modelName ?? configuration.provider?.defaultModel
                transcription.promptName = configuration.prompt?.title
                let result = try await enhancementService.enhance(
                    transcription.text,
                    configuration: configuration
                )
                transcription.enhancedText = result.text
                transcription.aiEnhancementModelName =
                    configuration.modelName ?? configuration.provider?.defaultModel
                transcription.promptName = result.promptName ?? configuration.prompt?.title
                transcription.enhancementDuration = result.duration
                transcription.aiRequestSystemMessage = result.systemMessage
                transcription.aiRequestUserMessage = result.userMessage
                let didUpdateStats =
                    (try? SessionMetricRecorder.updateAfterReEnhancement(of: transcription, in: modelContext)) ?? false
                do {
                    try modelContext.save()
                    if didUpdateStats {
                        DashboardStatsCache.statsDidChange(discardingTotals: true)
                    }
                } catch {
                    modelContext.rollback()
                    isEnhancing = false
                    showError(
                        error.localizedDescription.isEmpty
                            ? String(localized: "Could not save re-enhancement")
                            : error.localizedDescription
                    )
                    return
                }
                isEnhancing = false
                NotificationManager.shared.showNotification(
                    title: String(localized: "Re-enhancement successful"),
                    type: .success,
                    duration: 1.0
                )
            } catch {
                isEnhancing = false
                let description = EnhancementFailureFormatter.description(for: error)
                showError(EnhancementFailureFormatter.reEnhancementMessage(description: description))
            }
        }
    }

    private func showError(_ title: String) {
        NotificationManager.shared.showNotification(title: title, type: .error, duration: 3.0)
    }
}

/// Runs retries from the list and the detail view. Shared, so both show the same progress and a
/// recording is never sent twice at once, even if the view that started it goes away.
@MainActor
final class HistoryRetranscriber: ObservableObject {
    static let shared = HistoryRetranscriber()

    @Published private var runningIDs: Set<UUID> = []

    private init() {}

    func isRunning(_ transcription: Transcription) -> Bool {
        runningIDs.contains(transcription.id)
    }

    /// Transcribes the kept audio again, with the current mode unless `mode` is given.
    func start(
        _ transcription: Transcription,
        using mode: ModeConfig? = nil,
        engine: MurmurEngine,
        modelContext: ModelContext,
        onUpdated: @escaping (Transcription) -> Void = { _ in }
    ) {
        start(
            transcription,
            using: mode,
            transcriptionModelManager: engine.transcriptionModelManager,
            service: AudioTranscriptionService(modelContext: modelContext, engine: engine),
            onUpdated: onUpdated
        )
    }

    func start(
        _ transcription: Transcription,
        using mode: ModeConfig? = nil,
        transcriptionModelManager: TranscriptionModelManager,
        serviceRegistry: TranscriptionServiceRegistry,
        enhancementService: AIEnhancementService?,
        modelContext: ModelContext,
        onUpdated: @escaping (Transcription) -> Void = { _ in }
    ) {
        start(
            transcription,
            using: mode,
            transcriptionModelManager: transcriptionModelManager,
            service: AudioTranscriptionService(
                modelContext: modelContext,
                serviceRegistry: serviceRegistry,
                enhancementService: enhancementService
            ),
            onUpdated: onUpdated
        )
    }

    private func start(
        _ transcription: Transcription,
        using mode: ModeConfig?,
        transcriptionModelManager: TranscriptionModelManager,
        service: AudioTranscriptionService,
        onUpdated: @escaping (Transcription) -> Void
    ) {
        let id = transcription.id
        guard !runningIDs.contains(id) else { return }
        guard let audioURL = transcription.availableHistoryAudioURL else {
            showError(String(localized: "Audio file is unavailable"))
            return
        }
        let resolvedMode = mode ?? HistoryDetailActions.selectedMode
        guard let configuration = ModeRuntimeResolver.transcriptionConfiguration(
            mode: resolvedMode,
            transcriptionModelManager: transcriptionModelManager
        ) else {
            showError(String(localized: "No transcription model selected"))
            return
        }

        runningIDs.insert(id)

        Task {
            defer { runningIDs.remove(id) }
            do {
                let result = try await service.retranscribeAudio(
                    from: audioURL,
                    using: configuration.model,
                    mode: resolvedMode,
                    // A failed or canceled entry is repaired in place instead of leaving it behind.
                    replacing: transcription.historyEntryState.isUntranscribed ? transcription : nil
                )
                if MurmurCaptureState.shared.takeRetry(id) {
                    let repaired = result.transcription
                    MurmurStore.shared.add(
                        text: result.enhancementFailure == nil ? repaired.enhancedText ?? repaired.text : repaired.text,
                        raw: repaired.rawText,
                        source: "voice",
                        durationMs: repaired.duration > 0 ? Int(repaired.duration * 1000) : nil,
                        at: repaired.timestamp
                    )
                }
                if let failure = result.enhancementFailure {
                    NotificationManager.shared.showNotification(
                        title: EnhancementFailureFormatter.transcriptionSavedMessage(description: failure),
                        type: .warning
                    )
                } else {
                    NotificationManager.shared.showNotification(
                        title: String(localized: "Retranscription successful"),
                        type: .success,
                        duration: 1.0
                    )
                }
                onUpdated(result.transcription)
            } catch is CancellationError {
                // The entry was deleted while it was being transcribed.
            } catch {
                showError(
                    error.localizedDescription.isEmpty
                        ? String(localized: "Retranscription failed")
                        : error.localizedDescription
                )
            }
        }
    }

    private func showError(_ title: String) {
        NotificationManager.shared.showNotification(title: title, type: .error, duration: 3.0)
    }
}
