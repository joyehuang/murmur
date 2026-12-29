import Foundation
import SwiftUI

/// One entry in Quick History: either a dictation (optionally linked to a synced murmur of the same utterance)
/// or a standalone murmur.
enum QuickHistoryItem: Identifiable {
    case transcription(Transcription, murmur: Murmur?)
    case murmur(Murmur)

    var id: String {
        switch self {
        case .transcription(let transcription, _):
            return "t:\(transcription.id.uuidString)"
        case .murmur(let murmur):
            return "m:\(murmur.id)"
        }
    }

    var timestamp: Date {
        switch self {
        case .transcription(let transcription, _):
            return transcription.timestamp
        case .murmur(let murmur):
            return murmur.ts
        }
    }

    var duration: TimeInterval {
        switch self {
        case .transcription(let transcription, _):
            return max(transcription.duration, 0)
        case .murmur(let murmur):
            return max(Double(murmur.durationMs ?? 0) / 1000.0, 0)
        }
    }

    var utteranceID: String? {
        switch self {
        case .transcription(let transcription, let murmur):
            return QuickHistoryMerger.normalizedID(transcription.remoteID)
                ?? QuickHistoryMerger.normalizedID(murmur?.utteranceID)
        case .murmur(let murmur):
            return QuickHistoryMerger.normalizedID(murmur.utteranceID)
        }
    }

    var canPaste: Bool {
        switch self {
        case .transcription(let transcription, _):
            return !transcription.historyEntryState.isUntranscribed
        case .murmur(let murmur):
            return !murmur.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var pasteText: String {
        switch self {
        case .transcription(let transcription, let murmur):
            if let murmur,
                let raw = murmur.raw,
                raw != murmur.text,
                !murmur.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return murmur.text
            }
            return transcription.preferredHistoryText
        case .murmur(let murmur):
            return murmur.text
        }
    }

    var transcriptionValue: Transcription? {
        if case .transcription(let transcription, _) = self {
            return transcription
        }
        return nil
    }

    var murmurValue: Murmur? {
        switch self {
        case .transcription(_, let murmur):
            return murmur
        case .murmur(let murmur):
            return murmur
        }
    }
}

/// Pure, testable metadata representation used by `QuickHistoryMerger` for `utterance_id` deduplication.
struct QuickHistoryTranscriptionRecord: Sendable {
    let index: Int
    let id: UUID
    let timestamp: Date
    let utteranceID: String?
    let text: String
    let enhancedText: String?
    let rawText: String?

    var preferredText: String {
        if let enhancedText, !enhancedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return enhancedText
        }
        return text
    }

    func matches(_ query: String) -> Bool {
        let fields = [text, enhancedText, rawText].compactMap { $0 }
        return QuickHistoryMerger.matchesAllTokens(query: query, fields: fields)
    }
}

enum QuickHistoryMergedEntry: Equatable, Sendable {
    case transcription(index: Int, murmurIndex: Int?)
    case murmur(index: Int)
}

enum QuickHistoryMerger {
    /// Timestamp window used only as a fallback for older local Mac dictations saved before `remoteID`
    /// recorded the backend `utterance_id`.
    static let legacyMatchWindowSeconds: TimeInterval = 15.0

    static func normalizedID(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func normalizedText(_ value: String?) -> String? {
        guard let value else { return nil }
        let collapsed = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return collapsed.isEmpty ? nil : collapsed
    }

    static func matchesAllTokens(query: String, fields: [String]) -> Bool {
        let tokens = query.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { token in
            fields.contains {
                $0.range(of: token, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
            }
        }
    }

    /// Merges dictations and murmurs into one newest-first timeline, deduplicating shared utterances by
    /// `utterance_id` (and falling back to exact text + close timestamp for legacy local dictations without
    /// a stored `remoteID`).
    static func mergeIndices(
        transcriptions: [QuickHistoryTranscriptionRecord],
        murmurs: [Murmur],
        query: String = ""
    ) -> [QuickHistoryMergedEntry] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        // Deduplicate murmurs that share the same utterance_id (keep newest first).
        let sortedMurmurPairs = murmurs.enumerated().sorted { lhs, rhs in
            if lhs.element.ts != rhs.element.ts { return lhs.element.ts > rhs.element.ts }
            return lhs.element.id > rhs.element.id
        }
        var murmurIndexByUtteranceID: [String: Int] = [:]
        var uniqueMurmurIndices: [Int] = []
        for (originalIndex, murmur) in sortedMurmurPairs {
            if let uttID = normalizedID(murmur.utteranceID) {
                if murmurIndexByUtteranceID[uttID] != nil {
                    continue
                }
                murmurIndexByUtteranceID[uttID] = originalIndex
            }
            uniqueMurmurIndices.append(originalIndex)
        }

        // Deduplicate transcriptions that share the same utterance_id (keep newest first).
        let sortedTranscriptions = transcriptions.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.id.uuidString > rhs.id.uuidString
        }

        var consumedMurmurIndices = Set<Int>()
        var seenTranscriptionUtteranceIDs = Set<String>()
        var merged: [(timestamp: Date, tieBreaker: String, entry: QuickHistoryMergedEntry)] = []

        // Index voice murmurs that have an utterance_id for O(1) exact-text legacy matching.
        var legacyMurmurIndicesByText: [String: [Int]] = [:]
        for mIdx in uniqueMurmurIndices {
            let murmur = murmurs[mIdx]
            guard normalizedID(murmur.utteranceID) != nil else { continue }
            for candidate in Set([normalizedText(murmur.text), normalizedText(murmur.raw)].compactMap { $0 }) {
                legacyMurmurIndicesByText[candidate, default: []].append(mIdx)
            }
        }

        for record in sortedTranscriptions {
            let uttID = normalizedID(record.utteranceID)
            if let uttID {
                if !seenTranscriptionUtteranceIDs.insert(uttID).inserted {
                    continue
                }
            }

            var matchedMurmurIdx: Int?
            if let uttID, let mIdx = murmurIndexByUtteranceID[uttID], !consumedMurmurIndices.contains(mIdx) {
                matchedMurmurIdx = mIdx
                consumedMurmurIndices.insert(mIdx)
            } else if uttID == nil {
                // Legacy local Mac dictation without stored remoteID: match voice murmur by exact text + timestamp.
                let candidates = Set(
                    [normalizedText(record.preferredText), normalizedText(record.text), normalizedText(record.rawText)]
                        .compactMap { $0 }
                )
                outer: for textKey in candidates {
                    guard let mIndices = legacyMurmurIndicesByText[textKey] else { continue }
                    for mIdx in mIndices where !consumedMurmurIndices.contains(mIdx) {
                        if abs(murmurs[mIdx].ts.timeIntervalSince(record.timestamp)) <= legacyMatchWindowSeconds {
                            matchedMurmurIdx = mIdx
                            consumedMurmurIndices.insert(mIdx)
                            break outer
                        }
                    }
                }
            }

            if !trimmedQuery.isEmpty {
                let transcriptionMatches = record.matches(trimmedQuery)
                let murmurMatches = matchedMurmurIdx.map { murmurs[$0].matches(trimmedQuery) } ?? false
                guard transcriptionMatches || murmurMatches else { continue }
            }

            merged.append((
                timestamp: record.timestamp,
                tieBreaker: "t:\(record.id.uuidString)",
                entry: .transcription(index: record.index, murmurIndex: matchedMurmurIdx)
            ))
        }

        for mIdx in uniqueMurmurIndices where !consumedMurmurIndices.contains(mIdx) {
            let murmur = murmurs[mIdx]
            if !trimmedQuery.isEmpty, !murmur.matches(trimmedQuery) {
                continue
            }
            merged.append((
                timestamp: murmur.ts,
                tieBreaker: "m:\(murmur.id)",
                entry: .murmur(index: mIdx)
            ))
        }

        merged.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.tieBreaker > rhs.tieBreaker
        }

        return merged.map(\.entry)
    }

    static func merge(
        transcriptions: [Transcription],
        murmurs: [Murmur],
        query: String = ""
    ) -> [QuickHistoryItem] {
        let records = transcriptions.enumerated().map { index, transcription in
            QuickHistoryTranscriptionRecord(
                index: index,
                id: transcription.id,
                timestamp: transcription.timestamp,
                utteranceID: transcription.remoteID,
                text: transcription.text,
                enhancedText: transcription.enhancedHistoryText,
                rawText: transcription.rawText
            )
        }
        return mergeIndices(transcriptions: records, murmurs: murmurs, query: query).map { entry in
            switch entry {
            case .transcription(let tIdx, let mIdx):
                return .transcription(transcriptions[tIdx], murmur: mIdx.map { murmurs[$0] })
            case .murmur(let mIdx):
                return .murmur(murmurs[mIdx])
            }
        }
    }
}

// MARK: - Day Grouping

struct QuickHistoryDaySection: Identifiable {
    let day: Date
    let items: [QuickHistoryItem]

    var id: Date { day }

    var totalDuration: TimeInterval {
        items.reduce(0) { $0 + $1.duration }
    }

    var title: String { HistoryFormat.dayTitle(for: day) }

    static func sections(for items: [QuickHistoryItem], calendar: Calendar = .current) -> [QuickHistoryDaySection] {
        var sections: [QuickHistoryDaySection] = []
        var currentDay: Date?
        var currentItems: [QuickHistoryItem] = []

        for item in items {
            let day = calendar.startOfDay(for: item.timestamp)
            if day != currentDay {
                if let currentDay, !currentItems.isEmpty {
                    sections.append(QuickHistoryDaySection(day: currentDay, items: currentItems))
                }
                currentDay = day
                currentItems = []
            }
            currentItems.append(item)
        }

        if let currentDay, !currentItems.isEmpty {
            sections.append(QuickHistoryDaySection(day: currentDay, items: currentItems))
        }
        return sections
    }
}

enum QuickHistoryListEntry: Identifiable {
    case heading(QuickHistoryDaySection)
    case row(QuickHistoryItem, isFirst: Bool, isLast: Bool)

    var id: AnyHashable {
        switch self {
        case .heading(let section): AnyHashable(section.id)
        case .row(let item, _, _): AnyHashable(item.id)
        }
    }

    static func entries(for items: [QuickHistoryItem]) -> [QuickHistoryListEntry] {
        var entries: [QuickHistoryListEntry] = []
        for section in QuickHistoryDaySection.sections(for: items) {
            entries.append(.heading(section))
            for (index, item) in section.items.enumerated() {
                entries.append(.row(item, isFirst: index == 0, isLast: index == section.items.count - 1))
            }
        }
        return entries
    }
}
