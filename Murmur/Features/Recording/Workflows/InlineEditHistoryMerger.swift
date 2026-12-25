import Foundation
import SwiftData
import os

/// Re-dictating a selected span (e.g. selecting "deep sick" and saying "DeepSeek") replaces text inside
/// the previous dictation. Instead of keeping a one-word History card, the previous Transcription is
/// rewritten in place to `before + replacement + after` and the fragment record is dropped.
enum InlineEditHistoryMerger {
    /// A previous dictation finished this recently is merged on the selection alone.
    static let recentWindow: TimeInterval = 5 * 60
    private static let anchorLimit = 60
    private static let candidateLimit = 20
    private static let logger = Logger(subsystem: "app.murmur", category: "InlineEditHistoryMerger")

    struct Match: Equatable {
        let range: Range<String.Index>
        let anchorCharacters: Int
    }

    /// Finds `selected` in `text`, preferring the occurrence whose surrounding characters match the field context.
    static func locate(_ selected: String, in text: String, before: String, after: String) -> Match? {
        guard !selected.isEmpty, text.contains(selected) else { return nil }
        let beforeChars = Array(before)
        for k in stride(from: min(beforeChars.count, anchorLimit), to: 0, by: -1) {
            let anchor = String(beforeChars.suffix(k)) + selected
            if let hit = text.range(of: anchor, options: .backwards) {
                let start = text.index(hit.lowerBound, offsetBy: k)
                return Match(range: start..<hit.upperBound, anchorCharacters: k)
            }
        }
        let afterChars = Array(after)
        for k in stride(from: min(afterChars.count, anchorLimit), to: 0, by: -1) {
            let anchor = selected + String(afterChars.prefix(k))
            if let hit = text.range(of: anchor, options: .backwards) {
                let end = text.index(hit.lowerBound, offsetBy: selected.count)
                return Match(range: hit.lowerBound..<end, anchorCharacters: k)
            }
        }
        guard let hit = text.range(of: selected, options: .backwards) else { return nil }
        return Match(range: hit, anchorCharacters: 0)
    }

    /// Returns `text` with the matched selection replaced, or nil when the selection isn't there.
    static func merged(_ text: String, context: InlineEditContext, replacement: String) -> (text: String, match: Match)? {
        guard let match = locate(context.selected, in: text, before: context.before, after: context.after) else {
            return nil
        }
        let normalizedReplacement = InlineEditContext.normalizeBoundarySpaces(
            replacement,
            before: String(text[..<match.range.lowerBound]),
            after: String(text[match.range.upperBound...])
        )
        var result = text
        result.replaceSubrange(match.range, with: normalizedReplacement)
        return (result, match)
    }

    /// Merges `current` into the previous completed Transcription when it was an inline re-dictation.
    /// Returns the updated previous Transcription; the caller deletes `current`.
    @MainActor
    static func mergeIntoPrevious(
        _ current: Transcription,
        context: InlineEditContext?,
        replacement: String?,
        in modelContext: ModelContext,
        now: Date = Date()
    ) -> Transcription? {
        guard let context,
            !context.selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let replacement = replacement?.trimmingCharacters(in: .whitespacesAndNewlines),
            !replacement.isEmpty,
            current.transcriptionStatus == TranscriptionStatus.completed.rawValue
        else { return nil }

        let currentID = current.id
        let completed = TranscriptionStatus.completed.rawValue
        var descriptor = FetchDescriptor<Transcription>(
            predicate: #Predicate { $0.id != currentID && $0.transcriptionStatus == completed },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = candidateLimit

        guard let candidates = try? modelContext.fetch(descriptor) else { return nil }
        let contextLength = context.before.trimmingCharacters(in: .whitespacesAndNewlines).count
            + context.after.trimmingCharacters(in: .whitespacesAndNewlines).count
        let strongAnchor = min(8, contextLength)

        for previous in candidates {
            let mergedText = merged(previous.text, context: context, replacement: replacement)
            let mergedEnhanced = previous.enhancedText.flatMap {
                merged($0, context: context, replacement: replacement)
            }
            guard mergedText != nil || mergedEnhanced != nil else { continue }
            let anchor = max(mergedText?.match.anchorCharacters ?? 0, mergedEnhanced?.match.anchorCharacters ?? 0)
            let age = now.timeIntervalSince(previous.timestamp)
            let isRecent = age >= 0 && age <= recentWindow
            let isAnchored = anchor > 0 && anchor >= strongAnchor
            guard isRecent || isAnchored else { continue }

            if let mergedText { previous.text = mergedText.text }
            if let mergedEnhanced { previous.enhancedText = mergedEnhanced.text }
            logger.info(
                "Merged inline re-dictation into previous transcription (anchor \(anchor, privacy: .public), age \(Int(age), privacy: .public)s)"
            )
            return previous
        }
        return nil
    }
}
