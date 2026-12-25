import ApplicationServices
import Foundation

/// Text around the caret / selection of the focused field when recording starts.
/// Sent to the local Murmur server so it can resolve words against the surrounding sentence.
struct InlineEditContext: Equatable, Sendable {
    static let windowCharacterLimit = 300

    let before: String
    let selected: String
    let after: String

    var isEmpty: Bool {
        before.isEmpty && selected.isEmpty && after.isEmpty
    }

    /// True when the user is replacing selected text or inserting inside existing text
    /// (i.e. selected text is non-empty, or there is trailing text after the caret).
    var isInlineEdit: Bool {
        !selected.isEmpty || !after.isEmpty
    }

    /// Keeps inline replacements flush with Chinese, punctuation, or existing spaces.
    /// Only adds a single leading/trailing space when a pure ASCII English word/token
    /// directly touches an adjacent ASCII letter in `before`/`after` with no space.
    static func normalizeBoundarySpaces(_ text: String, before: String, after: String) -> String {
        let core = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard !core.isEmpty else { return "" }

        let pureEnglish = isPureASCIIEnglishToken(core)
        let needsLeadingSpace =
            pureEnglish
            && isASCIIAlphaNum(core.first)
            && isASCIILetter(before.last)
        let needsTrailingSpace =
            pureEnglish
            && isASCIIAlphaNum(core.last)
            && isASCIILetter(after.first)

        return (needsLeadingSpace ? " " : "") + core + (needsTrailingSpace ? " " : "")
    }

    private static func isPureASCIIEnglishToken(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var hasASCIILetter = false
        for scalar in text.unicodeScalars {
            if !scalar.isASCII {
                return false
            }
            if (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122) {
                hasASCIILetter = true
            }
        }
        return hasASCIILetter
    }

    private static func isASCIILetter(_ ch: Character?) -> Bool {
        guard let ch, ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else {
            return false
        }
        return (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
    }

    private static func isASCIIAlphaNum(_ ch: Character?) -> Bool {
        guard let ch, ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else {
            return false
        }
        let v = scalar.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
    }

    /// Builds a windowed context from a full field text and UTF-16 selection.
    /// Returns nil when the field holds no meaningful text.
    init?(fieldText: String, selection: NSRange, limit: Int = InlineEditContext.windowCharacterLimit) {
        let ns = fieldText as NSString
        guard selection.location >= 0, selection.length >= 0,
            selection.location + selection.length <= ns.length
        else { return nil }
        let beforeFull = ns.substring(to: selection.location)
        let selectedText = ns.substring(with: selection)
        let afterFull = ns.substring(from: selection.location + selection.length)

        self.before = String(beforeFull.suffix(limit))
        self.selected = selectedText
        self.after = String(afterFull.prefix(limit))

        let hasContent = !(before + selected + after)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasContent else { return nil }
    }
}

/// Reads the focused field's text and selection through Accessibility, off the main thread
/// and under a short time budget so recording start is never delayed.
enum InlineEditContextReader {
    private static let queue = DispatchQueue(
        label: "app.murmur.inline-edit-context", qos: .userInitiated)

    static func read(processID: pid_t) async -> InlineEditContext? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard AXIsProcessTrusted(), processID > 0,
                    processID != ProcessInfo.processInfo.processIdentifier
                else {
                    continuation.resume(returning: nil)
                    return
                }
                let reader = AccessibilityTextReader(
                    messagingTimeout: 0.05, fieldMessagingTimeout: 0.05, readBudget: 0.3)
                let app = AXUIElementCreateApplication(processID)
                defer { reader.restoreWebAccessibility(processID: processID, appElement: app) }
                let readings = reader.focusedReadings(processID: processID, includeSystemFocus: false)
                let context = readings.lazy.compactMap { reading -> InlineEditContext? in
                    guard let selection = reading.selection else { return nil }
                    return InlineEditContext(fieldText: reading.fieldText, selection: selection)
                }.first
                continuation.resume(returning: context)
            }
        }
    }
}
