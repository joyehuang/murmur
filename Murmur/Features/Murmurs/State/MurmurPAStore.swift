import AppKit
import Foundation
import os

/// What happened to a murmur after it was captured: the "next step" beyond its tag.
enum MurmurPAStatus: String, Codable, CaseIterable, Identifiable {
    /// Captured, nobody has acted on it yet.
    case pending
    /// Handed to the agent (the personal agent). `channel` says how.
    case sent
    /// Dealt with, kept out of the way.
    case archived

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pending: return String(localized: "Pending", comment: "Murmur status")
        case .sent: return String(localized: "Synced to PA", comment: "Murmur status")
        case .archived: return String(localized: "Archived", comment: "Murmur status")
        }
    }

    var systemImage: String {
        switch self {
        case .pending: return "circle.dashed"
        case .sent: return "checkmark.circle.fill"
        case .archived: return "archivebox"
        }
    }
}

/// How a handoff reached the agent.
enum MurmurHandoffChannel: String, Codable {
    /// The backend acknowledged `POST /v1/murmurs/{id}/handoff`.
    case server
    /// Backend channel not available yet: the formatted message was put on the clipboard.
    case clipboard
}

struct MurmurPAState: Codable, Equatable {
    var status: MurmurPAStatus
    var channel: MurmurHandoffChannel?
    var updatedAt: Date
}

/// Local, per-murmur PA workflow state (`murmur-pa.json`, next to the journal).
///
/// The raw murmur stays append-only; this file only records what the user did with it. When the
/// backend handoff channel goes live the same calls start returning `.server` without UI changes.
@MainActor
final class MurmurPAStore: ObservableObject {
    static let shared = MurmurPAStore()

    @Published private(set) var states: [String: MurmurPAState] = [:]
    /// Murmur keys with a handoff request in flight.
    @Published private(set) var inFlight: Set<String> = []

    private let logger = Logger(subsystem: "app.murmur", category: "MurmursPA")
    private let client = MurmurAPIClient()

    private static var fileURL: URL {
        MurmurStore.directory.appendingPathComponent("murmur-pa.json")
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
            let decoded = try? Self.decoder.decode([String: MurmurPAState].self, from: data)
        {
            states = decoded
        }
    }

    // MARK: - Lookup

    private func keys(for murmur: Murmur) -> [String] {
        [murmur.clientID, murmur.id].compactMap { $0 }
    }

    func state(for murmur: Murmur) -> MurmurPAState? {
        // Prefer the most recent entry across server id and client id.
        keys(for: murmur).compactMap { states[$0] }.max { $0.updatedAt < $1.updatedAt }
    }

    func status(for murmur: Murmur) -> MurmurPAStatus {
        state(for: murmur)?.status ?? .pending
    }

    func isSending(_ murmur: Murmur) -> Bool {
        keys(for: murmur).contains { inFlight.contains($0) }
    }

    // MARK: - Actions

    /// Hands the murmur to the agent: backend first, clipboard as the fallback until the channel is wired.
    func sendToAgent(_ murmur: Murmur) async {
        guard !isSending(murmur) else { return }
        let murmurKeys = keys(for: murmur)
        inFlight.formUnion(murmurKeys)
        defer { inFlight.subtract(murmurKeys) }

        var channel: MurmurHandoffChannel = .clipboard
        if murmur.synced, !murmur.id.hasPrefix("m_local_") {
            do {
                try await client.handoff(murmur, target: HandoffAgent.target)
                channel = .server
            } catch {
                logger.notice("Murmur handoff fell back to clipboard: \(String(describing: error), privacy: .public)")
            }
        }
        if channel == .clipboard {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.handoffMessage(for: murmur), forType: .string)
        }
        set(.sent, channel: channel, for: murmur)
    }

    private func set(_ status: MurmurPAStatus, channel: MurmurHandoffChannel?, for murmur: Murmur) {
        let state = MurmurPAState(status: status, channel: channel, updatedAt: Date())
        for key in keys(for: murmur) { states[key] = state }
        save()
    }

    private func save() {
        do {
            let url = Self.fileURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(states).write(to: url, options: .atomic)
        } catch {
            logger.error("Murmur PA state write failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The text the agent receives when the clipboard is the channel.
    static func handoffMessage(for murmur: Murmur) -> String {
        let stamp = MurmurAPIClient.isoFormatter.string(from: murmur.ts)
        let ask: String = {
            switch murmur.kind {
            case .todo: return "帮我跟进这件事"
            case .question: return "帮我想想这个问题"
            case .idea: return "帮我把这个想法记进来，有空展开"
            case .mood: return "记一下我当时的状态"
            case .note: return "帮我记下这条"
            }
        }()
        return "\(HandoffAgent.name)，\(ask)（碎碎念 · \(murmur.kind.handoffLabel) · \(stamp)）：\n\(murmur.text)"
            + MurmurExportConfig.quotedContext(of: murmur)
    }
}
