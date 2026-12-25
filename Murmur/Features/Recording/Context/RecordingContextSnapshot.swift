import AppKit
import Foundation
import os

struct RecordingContextSnapshot {
    var selectedText: String?
    var clipboardText: String?
    var screenText: String?
    var inlineEditContext: InlineEditContext?
    var focusedAppName: String?
    var focusedAppBundleID: String?
    /// Focused window title (AX, no screenshot) — a cheap per-utterance context hint for the local PA lexicon.
    var windowTitle: String?
    var attachment = SpeechAttachment()

    /// For a request. A murmur or an answer to an agent does not go into the focused field, so it edits nothing there.
    @MainActor
    var forRequest: RecordingContextSnapshot {
        guard MurmurCaptureState.shared.isArmed || AgentAskCenter.shared.isAnswering else { return self }
        var copy = self
        copy.inlineEditContext = nil
        return copy
    }
}

extension TranscriptionRequestContext {
    func withSnapshot(_ snapshot: RecordingContextSnapshot?) -> TranscriptionRequestContext {
        withInlineEdit(snapshot?.inlineEditContext)
            .withFocusedApp(name: snapshot?.focusedAppName, bundleID: snapshot?.focusedAppBundleID)
            .withScreenContext(windowTitle: snapshot?.windowTitle, screenText: snapshot?.screenText)
            .withAttachment(snapshot?.attachment ?? SpeechAttachment())
    }
}

@MainActor
final class RecordingContextSnapshotStore {
    private(set) var snapshot = RecordingContextSnapshot()
    private(set) var language: String?
    let vocabularyPreparation: RecordingVocabularyPreparation
    /// Called when something is copied during the recording.
    var onAttachmentChange: (() -> Void)?

    init(savedVocabulary: RecordingVocabulary) {
        vocabularyPreparation = RecordingVocabularyPreparation(savedVocabulary: savedVocabulary)
    }

    func updateLanguage(_ language: String?) {
        self.language = language
        if let text = snapshot.screenText, let language {
            vocabularyPreparation.prepareScreenNames(in: text, language: language)
        }
    }

    func updateClipboardText(_ text: String?) {
        snapshot.clipboardText = Self.normalized(text)
    }

    func updateAttachedSelection(_ text: String?) {
        snapshot.attachment = SpeechAttachment(selection: text, clipboard: snapshot.attachment.clipboard)
    }

    func updateAttachedClipboard(_ text: String?) {
        snapshot.attachment = SpeechAttachment(selection: snapshot.attachment.selection, clipboard: text)
        onAttachmentChange?()
    }

    func updateInlineEditContext(_ context: InlineEditContext?) {
        snapshot.inlineEditContext = context
    }

    func updateScreenText(_ text: String?) {
        snapshot.screenText = Self.normalized(text)
        if let text = snapshot.screenText, let language {
            vocabularyPreparation.prepareScreenNames(in: text, language: language)
        }
    }

    func updateWindowTitle(_ title: String?) {
        snapshot.windowTitle = Self.normalized(title)
    }

    func updateFocusedApp(name: String?, bundleID: String?) {
        snapshot.focusedAppName = Self.normalized(name)
        snapshot.focusedAppBundleID = Self.normalized(bundleID)
    }

    private static func normalized(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct RecordingContextCaptureTasks {
    let inlineEditCapture: Task<Void, Never>
    let windowTitleCapture: Task<Void, Never>
    let screenCapture: Task<Void, Never>
    let selectionCapture: Task<Void, Never>

    func cancelAll() {
        inlineEditCapture.cancel()
        windowTitleCapture.cancel()
        screenCapture.cancel()
        selectionCapture.cancel()
    }
}

@MainActor
enum RecordingContextCaptureService {
    private static let logger = Logger(subsystem: "app.murmur", category: "RecordingContext")

    static func startCapture(
        into store: RecordingContextSnapshotStore,
        language: String?
    ) -> RecordingContextCaptureTasks {
        if let language {
            store.updateLanguage(language)
        }
        // Capture focused foreground app synchronously (in-memory, zero permission, zero latency)
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontmostPID = frontApp?.processIdentifier
        let isTerminal = TerminalApps.contains(frontApp?.bundleIdentifier)
        if let frontApp {
            let bundleID = frontApp.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
            if bundleID != Bundle.main.bundleIdentifier {
                let appName = frontApp.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
                store.updateFocusedApp(
                    name: (appName?.isEmpty == false ? appName : bundleID),
                    bundleID: bundleID
                )
            }
        }
        ClipboardWatcher.shared.recordingDidStart(store)
        let selectionCapture = Task { @MainActor in
            guard SpeechAttachment.isEnabled, let processID = frontmostPID else { return }
            let text = await SelectedTextService.readSelection(processID: processID)
            guard !Task.isCancelled else { return }
            store.updateAttachedSelection(text)
        }
        let screenCapture = Task { @MainActor in
            guard CGPreflightScreenCaptureAccess() else {
                logger.notice("Screen text skipped: no Screen Recording permission")
                return
            }
            guard !Task.isCancelled else { return }
            let screenCaptureService = ScreenCaptureService()
            let screenText = await screenCaptureService.captureAndExtractText()
            guard !Task.isCancelled else { return }
            store.updateScreenText(screenText)
        }
        // Independent of AI Enhancement: read the focused field around the caret/selection
        // so the transcription backend can fix words in place. Runs off the main thread
        // under a short AX budget; a late or failed read just leaves the context empty.
        let inlineEditCapture = Task { @MainActor in
            guard let processID = frontmostPID,
                processID != ProcessInfo.processInfo.processIdentifier,
                !isTerminal,
                !Task.isCancelled
            else { return }
            let context = await InlineEditContextReader.read(processID: processID)
            guard !Task.isCancelled else { return }
            store.updateInlineEditContext(context)
        }
        // Lightweight context for the self-evolving lexicon: the focused window title via AX
        // (tens of microseconds, 50ms AX budget, never blocks recording, no screen permission).
        let windowTitleCapture = Task { @MainActor in
            guard let processID = frontmostPID,
                processID != ProcessInfo.processInfo.processIdentifier,
                !Task.isCancelled
            else { return }
            let title = await FocusedWindowTitleReader.read(processID: processID)
            guard !Task.isCancelled else { return }
            store.updateWindowTitle(title)
        }
        return RecordingContextCaptureTasks(
            inlineEditCapture: inlineEditCapture,
            windowTitleCapture: windowTitleCapture,
            screenCapture: screenCapture,
            selectionCapture: selectionCapture
        )
    }
}

enum FocusedWindowTitleReader {
    private static let queue = DispatchQueue(label: "app.murmur.window-title", qos: .userInitiated)

    static func read(processID: pid_t) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: readSync(processID: processID))
            }
        }
    }

    private static func readSync(processID: pid_t) -> String? {
        guard AXIsProcessTrusted(), processID > 0 else { return nil }
        let app = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
            let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID()
        else { return nil }
        let window = unsafeBitCast(windowRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(window, 0.05)
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success,
            let title = titleRef as? String
        else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(300))
    }
}
