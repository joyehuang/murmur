import Foundation
import SwiftData

enum TranscriptionStatus: String, Codable {
    case pending
    case completed
    case failed
    case canceled
}

@Model
final class Transcription {
    static let canceledTranscriptionText = "The transcription was canceled."

    var id: UUID = UUID()
    /// The transcript after filtering, vocabulary, formatting and word replacements.
    var text: String = ""
    /// The model's raw output; nil when processing changed nothing or for older transcriptions.
    var rawText: String?
    var enhancedText: String?
    var timestamp: Date = Date()
    var duration: TimeInterval = 0
    var audioFileURL: String?
    var transcriptionModelName: String?
    var aiEnhancementModelName: String?
    var promptName: String?
    var transcriptionDuration: TimeInterval?
    var enhancementDuration: TimeInterval?
    var aiRequestSystemMessage: String?
    var aiRequestUserMessage: String?
    @Attribute(originalName: "powerModeName")
    var modeName: String?
    @Attribute(originalName: "powerModeEmoji")
    var modeEmoji: String?
    var transcriptionStatus: String?
    /// Server-reported ASR time in milliseconds (`asr_ms`); nil for services that do not report it.
    var serverASRMs: Double?
    /// Server-reported polish time in milliseconds (`polish_ms`); nil when not reported.
    var serverPolishMs: Double?
    /// Server-side polish outcome: `light`, `medium`, `restructure`, `off`, or `failed`; nil when not reported.
    var serverPolishMode: String?
    /// Where it was recorded: nil or `mac` for this Mac, `iphone` for a phone capture
    /// imported from the backend (see `RemoteHistoryImportService`).
    var sourceDevice: String?
    /// The backend utterance id of an imported capture; nil for local recordings.
    var remoteID: String?

    init(
        text: String,
        rawText: String? = nil,
        duration: TimeInterval,
        enhancedText: String? = nil,
        audioFileURL: String? = nil,
        transcriptionModelName: String? = nil,
        aiEnhancementModelName: String? = nil,
        promptName: String? = nil,
        transcriptionDuration: TimeInterval? = nil,
        enhancementDuration: TimeInterval? = nil,
        aiRequestSystemMessage: String? = nil,
        aiRequestUserMessage: String? = nil,
        modeName: String? = nil,
        modeEmoji: String? = nil,
        transcriptionStatus: TranscriptionStatus = .pending
    ) {
        self.id = UUID()
        self.text = text
        self.rawText = Self.storedRawText(rawText, processedText: text)
        self.enhancedText = enhancedText
        self.timestamp = Date()
        self.duration = duration
        self.audioFileURL = audioFileURL
        self.transcriptionModelName = transcriptionModelName
        self.aiEnhancementModelName = aiEnhancementModelName
        self.promptName = promptName
        self.transcriptionDuration = transcriptionDuration
        self.enhancementDuration = enhancementDuration
        self.aiRequestSystemMessage = aiRequestSystemMessage
        self.aiRequestUserMessage = aiRequestUserMessage
        self.modeName = modeName
        self.modeEmoji = modeEmoji
        self.transcriptionStatus = transcriptionStatus.rawValue
    }

    func applyServerTiming(_ timing: TranscriptionServerTiming?) {
        guard let timing else { return }
        serverASRMs = timing.asrMs
        serverPolishMs = timing.polishMs
        if let error = timing.polishError, !error.isEmpty {
            serverPolishMode = ServerPolish.failed
        } else {
            serverPolishMode = timing.polishMode
        }
        if remoteID == nil, let utteranceID = timing.utteranceID, !utteranceID.isEmpty {
            remoteID = utteranceID
        }
    }

    /// Compact timing line, e.g. `71.1s · ASR 1.33s · Polish 1.18s`; nil when the server reported nothing.
    var serverTimingSummary: String? {
        guard serverASRMs != nil || serverPolishMs != nil else { return nil }
        var parts: [String] = []
        if duration > 0 { parts.append(String(format: "%.1fs", duration)) }
        if let serverASRMs { parts.append("ASR " + Self.formatServerMs(serverASRMs)) }
        if let serverPolishMs { parts.append("Polish " + Self.formatServerMs(serverPolishMs)) }
        return parts.joined(separator: " · ")
    }

    static func formatServerMs(_ ms: Double) -> String {
        ms < 1000 ? String(format: "%.0fms", ms) : String(format: "%.2fs", ms / 1000)
    }

    /// The model output worth keeping beside `processedText`: nil when processing left it as is.
    static func storedRawText(_ rawText: String?, processedText: String) -> String? {
        guard let rawText, rawText != processedText else { return nil }
        return rawText
    }

    func markAsCanceledTranscription(
        duration: TimeInterval? = nil,
        modelName: String? = nil
    ) {
        text = Self.canceledTranscriptionText
        rawText = nil
        enhancedText = nil
        transcriptionStatus = TranscriptionStatus.canceled.rawValue
        if let duration {
            self.duration = duration
        }
        if let modelName {
            transcriptionModelName = modelName
        }
        // Keep enhancement metadata when cancellation happens after an AI attempt.
        transcriptionDuration = nil
        aiRequestSystemMessage = nil
        aiRequestUserMessage = nil
    }
}
