import SwiftUI

enum MurmurLauncherCommandID: String, CaseIterable, Hashable, Sendable {
    case addMurmur
    case recordMurmur
    case toggleRecorder
    case quickAddDictionary
    case retryLastTranscription
    case copyLastTranscription
    case openSettings
    case openDictionary
    case openModes
    case openModels
    case openAudio
    case openFullWindow
    case quitMurmur
}

struct MurmurLauncherCommand: Identifiable, Equatable, Sendable {
    let id: MurmurLauncherCommandID
    let title: String
    let subtitle: String
    let systemImage: String
    let keywords: [String]
    let shortcutHint: String?

    var selectionID: String { "cmd:\(id.rawValue)" }

    var tint: Color {
        switch id {
        case .addMurmur, .recordMurmur:
            return AppTheme.Data.purple
        case .toggleRecorder:
            return AppTheme.Accent.primary
        case .quickAddDictionary, .openDictionary:
            return AppIconTint.slate
        case .retryLastTranscription, .copyLastTranscription:
            return AppIconTint.amber
        case .openSettings, .openModes, .openModels, .openAudio, .openFullWindow:
            return AppIconTint.neutral
        case .quitMurmur:
            return AppIconTint.danger
        }
    }

    static let all: [MurmurLauncherCommand] = [
        MurmurLauncherCommand(
            id: .addMurmur,
            title: String(localized: "New Murmur"),
            subtitle: String(localized: "Write and save a quick thought"),
            systemImage: "square.and.pencil",
            keywords: ["murmur", "note", "write", "add", "thought", "碎碎念", "记碎碎念", "记一条", "随手记", "笔记", "想法"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .recordMurmur,
            title: String(localized: "Record Voice Murmur"),
            subtitle: String(localized: "Speak a note saved to Murmurs, never pasted"),
            systemImage: "waveform.badge.plus",
            keywords: ["voice", "murmur", "record", "speak", "mic", "语音", "碎碎念", "记碎碎念", "说碎碎念", "录音"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .toggleRecorder,
            title: String(localized: "Start Dictation"),
            subtitle: String(localized: "Toggle voice dictation recorder"),
            systemImage: "mic.fill",
            keywords: ["record", "dictate", "transcribe", "mic", "start", "听写", "录音", "开始听写", "语音输入"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .quickAddDictionary,
            title: String(localized: "Add to Dictionary"),
            subtitle: String(localized: "Add vocabulary or word replacement"),
            systemImage: "character.book.closed.fill",
            keywords: ["dictionary", "vocab", "word", "replace", "add", "词典", "加词典", "加词", "词库", "替换", "热词"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .retryLastTranscription,
            title: String(localized: "Retry Last Transcription"),
            subtitle: String(localized: "Transcribe the last recording again"),
            systemImage: "arrow.clockwise",
            keywords: ["retry", "retranscribe", "last", "重试", "重新识别", "上次"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .copyLastTranscription,
            title: String(localized: "Copy Last Transcription"),
            subtitle: String(localized: "Copy the latest transcript to clipboard"),
            systemImage: "doc.on.doc",
            keywords: ["copy", "last", "clipboard", "复制", "上次听写"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .openSettings,
            title: String(localized: "Open Settings"),
            subtitle: String(localized: "Shortcuts, pasting, local server and preferences"),
            systemImage: "gearshape.fill",
            keywords: ["settings", "preferences", "config", "shortcut", "设置", "打开设置", "偏好", "快捷键", "配置"],
            shortcutHint: "⌘,"
        ),
        MurmurLauncherCommand(
            id: .openDictionary,
            title: String(localized: "Open Dictionary"),
            subtitle: String(localized: "Manage vocabulary and word replacements"),
            systemImage: "books.vertical.fill",
            keywords: ["dictionary", "manage", "vocab", "词典", "打开词典", "词典管理", "词库"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .openModes,
            title: String(localized: "Open Modes"),
            subtitle: String(localized: "Configure dictation modes and prompts"),
            systemImage: "sparkles.square.fill.on.square",
            keywords: ["modes", "prompt", "style", "模式", "打开模式", "提示词"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .openModels,
            title: String(localized: "Open AI Models"),
            subtitle: String(localized: "Manage speech and enhancement models"),
            systemImage: "cpu.fill",
            keywords: ["models", "ai", "asr", "whisper", "cohere", "模型", "打开模型"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .openAudio,
            title: String(localized: "Open Audio Input"),
            subtitle: String(localized: "Choose microphone and audio settings"),
            systemImage: "waveform",
            keywords: ["audio", "microphone", "mic", "input", "音频", "麦克风"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .openFullWindow,
            title: String(localized: "Open Full Window"),
            subtitle: String(localized: "Open Dashboard, History and Murmurs window"),
            systemImage: "macwindow",
            keywords: ["window", "dashboard", "history", "murmurs", "main", "主窗口", "完整窗口", "历史", "统计"],
            shortcutHint: nil
        ),
        MurmurLauncherCommand(
            id: .quitMurmur,
            title: String(localized: "Quit Murmur"),
            subtitle: String(localized: "Close Murmur completely"),
            systemImage: "power",
            keywords: ["quit", "exit", "close", "退出", "关闭"],
            shortcutHint: nil
        ),
    ]

    /// True when the query explicitly browses commands via a leading `>` or `/`.
    static func isExplicitCommandQuery(_ rawQuery: String) -> Bool {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(">") || trimmed.hasPrefix("/")
    }

    static func matching(_ rawQuery: String) -> [MurmurLauncherCommand] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let explicit = isExplicitCommandQuery(trimmed)
        let effectiveQuery: String
        if explicit {
            effectiveQuery = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            if effectiveQuery.isEmpty {
                return all
            }
        } else {
            effectiveQuery = trimmed
        }

        let tokens = effectiveQuery.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return explicit ? all : [] }

        var scored: [(score: Int, order: Int, command: MurmurLauncherCommand)] = []
        for (idx, command) in all.enumerated() {
            let fields = [command.title, command.subtitle] + command.keywords
            let allMatch = tokens.allSatisfy { token in
                fields.contains {
                    $0.range(of: token, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
                }
            }
            guard allMatch else { continue }

            // Rank direct prefix matches on title or keywords higher than substring matches in subtitles.
            let titlePrefix = command.title.range(
                of: effectiveQuery, options: [.anchored, .caseInsensitive, .diacriticInsensitive, .widthInsensitive]
            ) != nil
            let keywordExact = command.keywords.contains {
                $0.compare(effectiveQuery, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
            }
            let keywordPrefix = command.keywords.contains {
                $0.range(of: effectiveQuery, options: [.anchored, .caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
            }
            let score = keywordExact ? 0 : (titlePrefix ? 1 : (keywordPrefix ? 2 : 3))
            scored.append((score, idx, command))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score < rhs.score }
                return lhs.order < rhs.order
            }
            .map(\.command)
    }
}
