import Combine
import Foundation
import os

/// Streams a recording to the local Murmur server, which recognises it at every pause and sends the text so far.
///
/// The finished recording is still uploaded as a file. Naming `sessionID` in that request lets the server reuse
/// what it already recognised; if this stream fails, the server just transcribes the whole file.
final class LiveDictationStream: @unchecked Sendable {
    static let enabledKey = "IsLiveServerTranscriptionEnabled"
    private static let chunkBytes = 3_200  // 100 ms

    let sessionID: String

    private struct State: @unchecked Sendable {
        var pending = Data()
        var context: [String: String]?
        var isMurmur = false
        var isOpen = true
        var murmurChoice: AnyCancellable?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let urlSession: URLSession
    private let task: URLSessionWebSocketTask
    private let logger = Logger(subsystem: "app.murmur", category: "LiveDictationStream")

    /// Nil unless `endpoint` is the local Murmur server.
    @MainActor
    init?(
        endpoint: URL,
        language: String?,
        sessionID: String = UUID().uuidString,
        onText: @escaping @MainActor (String) -> Void,
        onStage: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        guard OpenAICompatibleTranscriptionService.isLocalMurmurServer(endpoint),
            var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        else { return nil }
        components.scheme = "ws"
        components.path = "/v1/live"
        components.query = nil
        guard let url = components.url else { return nil }

        self.sessionID = sessionID
        urlSession = URLSession(configuration: .ephemeral)
        task = urlSession.webSocketTask(with: url)
        task.resume()
        send(["type": "start", "session": sessionID, "language": language ?? "auto"])
        let subscription = MurmurCaptureState.shared.$isArmed.sink { [weak self] isArmed in
            self?.updateContext { $0.isMurmur = isArmed }
        }
        state.withLock { $0.murmurChoice = subscription }
        Task { [weak self, task] in
            while let message = try? await task.receive() {
                guard case .string(let json) = message,
                    let reply = try? JSONDecoder().decode(Reply.self, from: Data(json.utf8))
                else { continue }
                if reply.type == "stage", let stage = reply.stage {
                    onStage(stage)
                } else if let text = reply.text {
                    onText(text)
                }
            }
            self?.stop(reason: "connection ended")
        }
    }

    deinit {
        stop(reason: nil)
        urlSession.invalidateAndCancel()
    }

    /// Called on the recorder's processing queue with 16 kHz mono PCM.
    func sendAudio(_ data: Data) {
        let chunk = state.withLock { state -> Data? in
            guard state.isOpen else { return nil }
            state.pending.append(data)
            guard state.pending.count >= Self.chunkBytes else { return nil }
            defer { state.pending = Data() }
            return state.pending
        }
        if let chunk { send(.data(chunk)) }
    }

    /// Sends any buffered trailing PCM smaller than a full chunk immediately.
    func flush() {
        let chunk = state.withLock { state -> Data? in
            guard state.isOpen, !state.pending.isEmpty else { return nil }
            defer { state.pending = Data() }
            return state.pending
        }
        if let chunk { send(.data(chunk)) }
    }

    /// The same fields as the final request. The server prepares no early clean-up before it has them.
    func setContext(_ fields: [(name: String, value: String)]) {
        updateContext { $0.context = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { $1 }) }
    }

    /// Closing before the final request tells the server that the recording was cancelled.
    func close() {
        stop(reason: nil)
        task.cancel(with: .goingAway, reason: nil)
        urlSession.finishTasksAndInvalidate()
    }

    private struct Reply: Decodable {
        let type: String?
        let text: String?
        let stage: String?
    }

    private func updateContext(_ change: (inout State) -> Void) {
        let message = state.withLock { state -> [String: Any]? in
            change(&state)
            guard state.isOpen, let context = state.context else { return nil }
            var message: [String: Any] = context
            message["type"] = "context"
            message["murmur"] = state.isMurmur
            return message
        }
        if let message { send(message) }
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func send(_ message: URLSessionWebSocketTask.Message) {
        task.send(message) { [weak self] error in
            if let error { self?.stop(reason: error.localizedDescription) }
        }
    }

    private func stop(reason: String?) {
        let (wasOpen, subscription) = state.withLock { state -> (Bool, AnyCancellable?) in
            let wasOpen = state.isOpen
            let subscription = state.murmurChoice
            state.isOpen = false
            state.pending = Data()
            state.murmurChoice = nil
            return (wasOpen, subscription)
        }
        subscription?.cancel()
        if wasOpen, let reason {
            logger.notice("Live transcription stopped: \(reason, privacy: .public)")
        }
    }
}
