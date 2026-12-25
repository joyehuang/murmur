import Foundation

struct TranscriptionRequestContext {
    let language: String?
    let prompt: String?
    var vocabulary: RecordingVocabulary? = nil
    /// The mode's Zoom Polishing choice. Read by the Zoom Scribe batch and streaming paths only.
    var zoomTextPolishingEnabled: Bool = false
    /// Focused-field text around the caret/selection at recording start (local Murmur server only).
    var inlineEdit: InlineEditContext? = nil
    /// Foreground app metadata captured at recording start (local Murmur server only).
    var focusedAppName: String? = nil
    var focusedAppBundleID: String? = nil
    /// Window title + OCR'd visible text captured during recording (local Murmur server only; never persisted
    /// server-side — used to pick per-utterance lexicon hints).
    var windowTitle: String? = nil
    var screenContext: String? = nil
    /// Selected and copied text, if the user allows it (local Murmur server only).
    var attachment = SpeechAttachment()
    /// The `LiveDictationStream` of this recording (local Murmur server only).
    var liveSessionID: String? = nil

    static var currentDefaults: TranscriptionRequestContext {
        let language = UserDefaults.standard.string(forKey: "SelectedLanguage") ?? "auto"
        return TranscriptionRequestContext(
            language: language,
            prompt: WhisperPrompt.resolvedPrompt(for: language)
        )
    }

    func withVocabulary(_ vocabulary: RecordingVocabulary) -> TranscriptionRequestContext {
        var context = self
        context.vocabulary = vocabulary
        return context
    }

    func withInlineEdit(_ inlineEdit: InlineEditContext?) -> TranscriptionRequestContext {
        var context = self
        context.inlineEdit = inlineEdit
        return context
    }

    func withFocusedApp(name: String?, bundleID: String?) -> TranscriptionRequestContext {
        var context = self
        context.focusedAppName = name
        context.focusedAppBundleID = bundleID
        return context
    }

    func withScreenContext(windowTitle: String?, screenText: String?) -> TranscriptionRequestContext {
        var context = self
        context.windowTitle = windowTitle
        context.screenContext = screenText
        return context
    }

    func withAttachment(_ attachment: SpeechAttachment) -> TranscriptionRequestContext {
        var context = self
        context.attachment = attachment
        return context
    }

    func withLiveSession(_ id: String?) -> TranscriptionRequestContext {
        var context = self
        context.liveSessionID = id
        return context
    }

    func scoped(to model: any TranscriptionModel) -> TranscriptionRequestContext {
        guard model.provider == .whisper else {
            return TranscriptionRequestContext(
                language: language, prompt: nil, vocabulary: vocabulary,
                zoomTextPolishingEnabled: zoomTextPolishingEnabled,
                inlineEdit: inlineEdit,
                focusedAppName: focusedAppName,
                focusedAppBundleID: focusedAppBundleID,
                windowTitle: windowTitle,
                screenContext: screenContext,
                attachment: attachment,
                liveSessionID: liveSessionID)
        }

        return self
    }
}

/// A protocol defining the interface for a transcription service.
/// This allows for a unified way to handle both local and cloud-based transcription models.
protocol TranscriptionService {
    /// Transcribes the audio from a given file URL.
    ///
    /// - Parameters:
    ///   - audioURL: The URL of the audio file to transcribe.
    ///   - model: The `TranscriptionModel` to use for transcription. This provides context about the provider (local, OpenAI, etc.).
    /// - Returns: The transcribed text as a `String`.
    /// - Throws: An error if the transcription fails.
    func transcribe(audioURL: URL, model: any TranscriptionModel, context: TranscriptionRequestContext) async throws
        -> String
}

extension TranscriptionService {
    func transcribe(audioURL: URL, model: any TranscriptionModel) async throws -> String {
        let context = TranscriptionRequestContext.currentDefaults.scoped(to: model)
        return try await transcribe(audioURL: audioURL, model: model, context: context)
    }
}
