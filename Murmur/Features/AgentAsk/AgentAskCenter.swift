import Combine
import Foundation
import os

/// Shows questions from coding agents and sends the user's spoken answer back. Never speaks or takes the focus.
@MainActor
final class AgentAskCenter: ObservableObject {
    static let shared = AgentAskCenter()
    static let enabledKey = "IsAgentAskEnabled"

    enum Phase: Equatable {
        case waiting
        case listening
        case transcribing
        case sending
        case done(String)
    }

    /// The question on screen. Stays for a moment after the answer, together with `.done`.
    @Published private(set) var shown: AgentAsk?
    @Published private(set) var waitingCount = 0
    @Published private(set) var phase: Phase = .waiting

    private var board = AgentAskBoard()
    private let client = AgentAskClient()
    private let panel = AgentAskPanelController()
    private var pollTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var recordingState: AnyCancellable?
    private let logger = Logger(subsystem: "app.murmur", category: "AgentAsk")

    private init() {}

    private static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    private var now: Double { Date().timeIntervalSince1970 }

    func start(recordingState publisher: AnyPublisher<RecordingState, Never>) {
        recordingState = publisher.removeDuplicates().dropFirst().sink { [weak self] in self?.recordingChanged(to: $0) }
        refresh()
    }

    /// Call when the setting changes.
    func refresh() {
        pollTask?.cancel()
        pollTask = nil
        if Self.isEnabled {
            pollTask = Task { [weak self] in await self?.poll() }
        } else {
            board = AgentAskBoard()
            phase = .waiting
            present()
        }
    }

    // MARK: - Recording

    /// Whether the recording in progress goes to an agent.
    var isAnswering: Bool { phase == .listening || phase == .transcribing }

    func recordingWillStart(canAnswer: Bool) {
        // While the last answer is on its way, a new recording is an ordinary dictation.
        guard phase == .waiting || isAnswering else { return }
        board.endAnswer(now: now)
        phase = canAnswer && board.beginAnswer(now: now) ? .listening : .waiting
        present()
    }

    /// The recording in progress is pasted as usual instead.
    func stopAnswering() {
        board.endAnswer(now: now)
        phase = .waiting
        present()
    }

    /// The question this finished recording answers, once.
    func takeAnswering() -> AgentAsk? {
        guard isAnswering, let ask = board.answering else { return nil }
        phase = .sending
        return ask
    }

    private func recordingChanged(to state: RecordingState) {
        guard isAnswering else { return }
        switch state {
        case .idle: stopAnswering()
        case .transcribing, .enhancing: phase = .transcribing
        default: break
        }
    }

    // MARK: - Answers

    func answer(_ ask: AgentAsk, with text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            stopAnswering()
            NotificationManager.shared.showNotification(title: String(localized: "No speech was found"), type: .warning)
            return
        }
        send(ask, text: text)
    }

    func decide(_ ask: AgentAsk, allow: Bool) {
        send(ask, decision: allow ? "allow" : "deny")
    }

    func dismiss(_ ask: AgentAsk) {
        board.close(ask.id, now: now)
        phase = .waiting
        present()
        Task { try? await client.dismiss(ask.id) }
    }

    private func send(_ ask: AgentAsk, text: String? = nil, decision: String? = nil) {
        phase = .sending
        Task {
            do {
                let closed = try await client.reply(to: ask.id, text: text, decision: decision)
                logger.notice("Answered kind=\(ask.kind, privacy: .public) decision=\(closed.decision ?? "-", privacy: .public)")
                phase = .done(Self.confirmation(for: ask, decision: closed.decision, spoken: text != nil))
                try? await Task.sleep(for: .seconds(ask.isPermission ? 1.6 : 0.9))
                board.close(ask.id, now: now)
            } catch {
                logger.error("Answer not delivered: \(String(describing: error), privacy: .public)")
                if case MurmurAPIClient.ClientError.badStatus(let status) = error, status == 404 || status == 409 {
                    board.close(ask.id, now: now)
                    reportFailure(String(localized: "\(ask.agent) is no longer waiting. Your answer was not sent."), text: text)
                } else {
                    board.endAnswer(now: now)
                    reportFailure(String(localized: "Your answer did not reach \(ask.agent)."), text: text)
                }
            }
            phase = .waiting
            present()
        }
    }

    private func reportFailure(_ title: String, text: String?) {
        NotificationManager.shared.showNotification(
            title: title, type: .error, duration: 8,
            actionButton: text.map { text in
                (String(localized: "Copy"), { _ = ClipboardManager.copyToClipboard(text) })
            })
    }

    private static func confirmation(for ask: AgentAsk, decision: String?, spoken: Bool) -> String {
        switch decision {
        case "allow": return String(localized: "Allowed")
        case "deny":
            return spoken
                ? String(localized: "Denied. \(ask.agent) gets what you said.") : String(localized: "Denied")
        default: return String(localized: "Sent to \(ask.agent)")
        }
    }

    // MARK: - Questions

    private func poll() async {
        var revision: Int?
        while !Task.isCancelled {
            guard case .online = LocalServerMonitor.shared.state else {
                revision = nil
                receive([])
                try? await Task.sleep(for: .seconds(5))
                continue
            }
            do {
                let page = try await client.open(after: revision)
                guard !Task.isCancelled else { return }
                revision = page.revision
                receive(page.items)
            } catch {
                guard !Task.isCancelled else { return }
                revision = nil
                // An older server has no questions; anything else is usually a restart.
                if case MurmurAPIClient.ClientError.badStatus(404) = error {
                    try? await Task.sleep(for: .seconds(60))
                } else {
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    private func receive(_ asks: [AgentAsk]) {
        board.update(asks, now: now)
        present()
    }

    private func present() {
        // An answer being sent or confirmed keeps its question on screen.
        if phase == .waiting || phase == .listening {
            let next = board.current
            if next != shown { shown = next }
        }
        waitingCount = board.waitingCount(now: now)
        if shown == nil { panel.hide() } else { panel.show(center: self) }
        scheduleTick()
    }

    private func scheduleTick() {
        tickTask?.cancel()
        guard let next = board.nextChange(), !isAnswering else { return }
        tickTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, next - Date().timeIntervalSince1970 + 0.05)))
            guard !Task.isCancelled, let self else { return }
            let before = self.board.current
            self.board.refresh(now: self.now)
            if let before, !before.isAnswerable, self.board.current != before {
                Task { try? await self.client.dismiss(before.id) }
            }
            self.present()
        }
    }
}
