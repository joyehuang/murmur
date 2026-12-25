import Foundation

/// A question from a coding agent, as `GET /v1/agent/ask` lists it.
struct AgentAsk: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String
    let agent: String
    let title: String?
    let message: String
    let expires_at: Double

    var isPermission: Bool { kind == "permission" }
    /// Nobody waits for the answer to a notification.
    var isAnswerable: Bool { kind != "notification" }

    /// What fits a small panel: the paragraph with the last question, otherwise the first one. Markdown marks are dropped.
    var summary: String {
        var isCode = false
        let prose = message.components(separatedBy: .newlines).filter { line in
            guard line.trimmingCharacters(in: .whitespaces).hasPrefix("```") else { return !isCode }
            isCode.toggle()
            return false
        }
        let paragraphs = prose.joined(separator: "\n").components(separatedBy: "\n\n").map(Self.plain).filter { !$0.isEmpty }
        let question = paragraphs.last { $0.contains("?") || $0.contains("？") }
        return question ?? paragraphs.first ?? message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func plain(_ paragraph: String) -> String {
        paragraph.components(separatedBy: "\n")
            .map {
                $0.replacingOccurrences(of: #"^\s*(#{1,6}|[-*+>])\s+"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
                    .replacingOccurrences(of: #"\*\*|`"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Decides which question is on screen and which one a recording answers. Times are Unix seconds.
struct AgentAskBoard {
    static let notificationSeconds: Double = 8
    /// Speech that begins before the user can have read the question was not meant for it.
    static let readingSeconds: Double = 0.7

    private(set) var current: AgentAsk?
    private(set) var answering: AgentAsk?
    private var shownAt: Double = 0
    private var open: [AgentAsk] = []
    private var closed: Set<String> = []

    /// Questions behind the one on screen.
    func waitingCount(now: Double) -> Int {
        candidates(now: now).count { $0.isAnswerable && $0.id != current?.id }
    }

    /// `asks` is the server's list, oldest first.
    mutating func update(_ asks: [AgentAsk], now: Double) {
        open = asks
        closed.formIntersection(asks.map(\.id))
        refresh(now: now)
    }

    /// Keeps what is on screen for as long as it is open, so that nothing changes under the user's finger.
    mutating func refresh(now: Double) {
        guard answering == nil else { return }
        if let current, !current.isAnswerable, now - shownAt >= Self.notificationSeconds { closed.insert(current.id) }
        let candidates = candidates(now: now)
        let answerable = candidates.first { $0.isAnswerable }
        if let current, candidates.contains(current), current.isAnswerable || answerable == nil { return }
        current = answerable ?? candidates.first
        shownAt = now
    }

    /// When `refresh` can next change something by itself.
    func nextChange() -> Double? {
        guard let current else { return nil }
        return current.isAnswerable ? current.expires_at : min(current.expires_at, shownAt + Self.notificationSeconds)
    }

    /// True if this recording answers the question on screen.
    mutating func beginAnswer(now: Double) -> Bool {
        refresh(now: now)
        guard let current, current.isAnswerable, now - shownAt >= Self.readingSeconds else { return false }
        answering = current
        return true
    }

    mutating func endAnswer(now: Double) {
        answering = nil
        refresh(now: now)
    }

    mutating func close(_ id: String, now: Double) {
        closed.insert(id)
        if answering?.id == id { answering = nil }
        refresh(now: now)
    }

    private func candidates(now: Double) -> [AgentAsk] {
        open.filter { !closed.contains($0.id) && $0.expires_at > now }
    }
}

struct AgentAskClient: Sendable {
    struct Page: Decodable, Sendable {
        let items: [AgentAsk]
        let revision: Int
    }

    struct Closed: Decodable, Sendable {
        let decision: String?
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    var baseURL = MurmurAPIClient().baseURL

    /// Open questions. With the last revision, waits up to 20 s for something new.
    func open(after revision: Int?) async throws -> Page {
        var components = URLComponents(url: url(), resolvingAgainstBaseURL: false)!
        if let revision {
            components.queryItems = [
                URLQueryItem(name: "after", value: String(revision)), URLQueryItem(name: "wait_sec", value: "20"),
            ]
        }
        return try await send(URLRequest(url: components.url!))
    }

    func reply(to id: String, text: String?, decision: String?) async throws -> Closed {
        var body: [String: String] = [:]
        body["text"] = text
        body["decision"] = decision
        return try await post("\(id)/reply", body: body)
    }

    func dismiss(_ id: String) async throws {
        let _: Closed = try await post("\(id)/dismiss", body: [:])
    }

    private func url(_ path: String = "") -> URL {
        let url = baseURL.appendingPathComponent("v1/agent/ask")
        return path.isEmpty ? url : url.appendingPathComponent(path)
    }

    private func post<T: Decodable>(_ path: String, body: [String: String]) async throws -> T {
        var request = URLRequest(url: url(path), timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request)
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw MurmurAPIClient.ClientError.badStatus(status) }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
