import Foundation
import SwiftData

class LastTranscriptionService: ObservableObject {

    static func getLastTranscription(from modelContext: ModelContext) -> Transcription? {
        var descriptor = FetchDescriptor<Transcription>(
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = 1

        do {
            let transcriptions = try modelContext.fetch(descriptor)
            return transcriptions.first
        } catch {
            let failure = error as NSError
            ShortcutDiagnostics.error("history result=fetch-failed domain=\(failure.domain) code=\(failure.code)")
            print("Error fetching last transcription: \(error)")
            return nil
        }
    }

    static func copyLastTranscription(from modelContext: ModelContext) {
        guard let lastTranscription = getLastTranscription(from: modelContext) else {
            Task { @MainActor in
                NotificationManager.shared.showNotification(
                    title: String(localized: "No transcription available"),
                    type: .error
                )
            }
            return
        }

        let textToCopy = lastTranscription.preferredHistoryText

        let success = ClipboardManager.copyToClipboard(textToCopy)

        Task { @MainActor in
            if success {
                NotificationManager.shared.showNotification(
                    title: String(localized: "Last transcription copied"),
                    type: .success
                )
            } else {
                NotificationManager.shared.showNotification(
                    title: String(localized: "Failed to copy transcription"),
                    type: .error
                )
            }
        }
    }

    static func pasteLastTranscription(from modelContext: ModelContext) {
        guard let lastTranscription = getLastTranscription(from: modelContext) else {
            ShortcutDiagnostics.notice("utility action=pasteLastTranscription result=ignored reason=no-history")
            Task { @MainActor in
                NotificationManager.shared.showNotification(
                    title: String(localized: "No transcription available"),
                    type: .error
                )
            }
            return
        }

        let textToPaste = lastTranscription.text

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            CursorPaster.pasteAtCursor(textToPaste)
        }
    }

    static func pasteLastEnhancement(from modelContext: ModelContext) {
        guard let lastTranscription = getLastTranscription(from: modelContext) else {
            ShortcutDiagnostics.notice("utility action=pasteLastEnhancement result=ignored reason=no-history")
            Task { @MainActor in
                NotificationManager.shared.showNotification(
                    title: String(localized: "No transcription available"),
                    type: .error
                )
            }
            return
        }

        let textToPaste = lastTranscription.preferredHistoryText

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            CursorPaster.pasteAtCursor(textToPaste)
        }
    }

    static func retryLastTranscription(
        from modelContext: ModelContext, transcriptionModelManager: TranscriptionModelManager,
        serviceRegistry: TranscriptionServiceRegistry, enhancementService: AIEnhancementService?
    ) {
        Task { @MainActor in
            guard let lastTranscription = getLastTranscription(from: modelContext),
                lastTranscription.availableHistoryAudioURL != nil
            else {
                ShortcutDiagnostics.notice("utility action=retryLastTranscription result=ignored reason=history-or-audio-unavailable")
                NotificationManager.shared.showNotification(
                    title: String(localized: "Cannot retry: Audio file not found"),
                    type: .error
                )
                return
            }

            HistoryRetranscriber.shared.start(
                lastTranscription,
                transcriptionModelManager: transcriptionModelManager,
                serviceRegistry: serviceRegistry,
                enhancementService: enhancementService,
                modelContext: modelContext
            ) { updated in
                _ = ClipboardManager.copyToClipboard(updated.preferredHistoryText)
            }
        }
    }
}
