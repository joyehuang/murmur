import Foundation
import SwiftUI

/// One murmur: a short thought captured by voice or text.
/// `raw` keeps what was recognised when `text` is edited; the kind is derived and can be recomputed.
struct Murmur: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var clientID: String?
    var ts: Date
    var text: String
    var raw: String?
    var source: String
    var kind: MurmurKind
    var app: String?
    var durationMs: Int?
    var device: String?
    /// True once the backend has acknowledged it.
    var synced: Bool
    /// Backend `source_device` (`mac` / `iphone`); nil for older items, which fall back to `device`.
    var sourceDevice: String? = nil
    /// What was selected or copied when it was said.
    var selection: String? = nil
    var clipboard: String? = nil
    /// Backend `personal_utterances.id` when this murmur came from a speech capture.
    var utteranceID: String? = nil

    var origin: SourceDevice { SourceDevice(serverValue: sourceDevice ?? device) }

    var durationLabel: String? {
        guard let durationMs, durationMs > 0 else { return nil }
        let seconds = Int((Double(durationMs) / 1000).rounded())
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    var isVoice: Bool { source == "voice" }
}

extension Murmur {
    /// Whether every word of `query` occurs in the text, the original, the app or the tag. Ignores case,
    /// accents and full-width forms.
    func matches(_ query: String) -> Bool {
        let fields = [text, raw, app, selection, clipboard, kind.title, kind.handoffLabel].compactMap { $0 }
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            fields.contains {
                $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
            }
        }
    }
}

/// Light, recomputable classification shown as a dot + capsule.
enum MurmurKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case idea
    case todo
    case question
    case mood
    case note

    var id: String { rawValue }

    var title: String {
        switch self {
        case .idea: return String(localized: "Idea", comment: "Murmur tag")
        case .todo: return String(localized: "To-Do", comment: "Murmur tag")
        case .question: return String(localized: "Question", comment: "Murmur tag")
        case .mood: return String(localized: "Mood", comment: "Murmur tag")
        case .note: return String(localized: "Everyday", comment: "Murmur tag for everyday notes")
        }
    }

    /// Fixed Chinese label used in the handoff message to the agent, whatever the UI language.
    var handoffLabel: String {
        switch self {
        case .idea: return "想法"
        case .todo: return "待办"
        case .question: return "疑问"
        case .mood: return "情绪"
        case .note: return "日常"
        }
    }

    var color: Color {
        switch self {
        case .idea: return AppTheme.Data.purple
        case .todo: return AppTheme.Dashboard.amber
        case .question: return AppTheme.Dashboard.sky
        case .mood: return AppTheme.Dashboard.pink
        case .note: return AppTheme.Dashboard.mint
        }
    }

    /// Maps whatever label the backend returns (our kinds, Chinese titles, or PA gate names).
    init?(serverValue: String?) {
        guard let value = serverValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !value.isEmpty
        else { return nil }
        switch value {
        case "idea", "想法", "thought": self = .idea
        case "todo", "待办", "task", "act", "action": self = .todo
        case "question", "疑问", "ask": self = .question
        case "mood", "情绪", "signal", "emotion", "feeling": self = .mood
        case "note", "日常", "记录", "remember", "memo", "log", "daily", "ambient_note": self = .note
        default: return nil
        }
    }

    /// Cheap local heuristic used when the backend gives no label (or `ambient`).
    static func guess(for text: String) -> MurmurKind {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        func has(_ words: [String]) -> Bool { words.contains { lower.contains($0) } }

        if has(["提醒我", "记得", "别忘", "待办", "todo", "要去", "得去", "之前把", "前把", "明天要", "今晚要", "下周要", "回复", "预约", "买"]) {
            return .todo
        }
        if t.hasSuffix("?") || t.hasSuffix("？") || t.hasSuffix("吗") || t.hasSuffix("呢")
            || has(["为什么", "怎么", "是不是", "要不要", "能不能", "会不会", "到底", "why ", "how "])
        {
            return .question
        }
        if has(["累", "烦", "开心", "爽", "焦虑", "难受", "郁闷", "状态", "心情", "兴奋", "沮丧", "生气", "崩溃", "舒服", "困"]) {
            return .mood
        }
        if has(["想", "觉得", "可以", "应该", "也许", "或许", "如果", "不如", "idea", "灵感", "思路"]) {
            return .idea
        }
        return .note
    }
}

/// Aggregates for the header line, today card and heatmap.
struct MurmurStats: Equatable {
    var today: Int = 0
    var week: Int = 0
    var total: Int = 0
    var streakDays: Int = 0
    var todayVoiceSeconds: Int = 0
    /// Count per start-of-day.
    var byDay: [Date: Int] = [:]
    var byKind: [MurmurKind: Int] = [:]

    static func compute(from items: [Murmur], calendar: Calendar = .current, now: Date = Date()) -> MurmurStats {
        var stats = MurmurStats()
        stats.total = items.count
        let startOfToday = calendar.startOfDay(for: now)
        let weekStart = calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday
        for item in items {
            let day = calendar.startOfDay(for: item.ts)
            stats.byDay[day, default: 0] += 1
            stats.byKind[item.kind, default: 0] += 1
            if day == startOfToday {
                stats.today += 1
                stats.todayVoiceSeconds += (item.durationMs ?? 0) / 1000
            }
            if day >= weekStart { stats.week += 1 }
        }
        var cursor = startOfToday
        if stats.byDay[cursor] == nil, let yesterday = calendar.date(byAdding: .day, value: -1, to: cursor) {
            cursor = yesterday
        }
        while stats.byDay[cursor, default: 0] > 0 {
            stats.streakDays += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }
        return stats
    }
}
