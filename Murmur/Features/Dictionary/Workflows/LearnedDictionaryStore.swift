import Foundation
import OSLog

/// One word or fix in the local server's adaptive lexicon (`adaptive_lexicon.sqlite`).
struct LearnedEntry: Decodable, Identifiable, Equatable {
    enum Kind: String, Decodable {
        /// `wrong` is heard, `right` is meant.
        case fix
        /// A spelling to recognize; `wrong` is empty.
        case term
    }

    enum Status: String, Decodable {
        case active
        /// Seen, but without enough evidence to be used.
        case candidate
        case disabled
    }

    let id: Int
    let kind: Kind
    let wrong: String
    let right: String
    let confidence: Double
    let status: Status
    /// The server replaces the word every time. Otherwise the polish model decides from the context.
    let autoApply: Bool

    private enum CodingKeys: String, CodingKey {
        case id, kind, wrong, right, confidence, status
        case autoApply = "auto_apply"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        kind = try values.decode(Kind.self, forKey: .kind)
        wrong = try values.decode(String.self, forKey: .wrong)
        right = try values.decode(String.self, forKey: .right)
        confidence = try values.decode(Double.self, forKey: .confidence)
        status = try values.decode(Status.self, forKey: .status)
        autoApply = try values.decode(Int.self, forKey: .autoApply) != 0
    }

    /// Always-replaced fixes first, then what is in use, then what is switched off, then candidates.
    static func displayOrder(_ lhs: LearnedEntry, _ rhs: LearnedEntry) -> Bool {
        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
        if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
        return lhs.id > rhs.id
    }

    private var rank: Int {
        switch status {
        case .active: return autoApply ? 0 : 1
        case .disabled: return 2
        case .candidate: return 3
        }
    }
}

/// Reads and changes the learned dictionary. The server owns it; nothing is stored in the app.
@MainActor
final class LearnedDictionaryStore: ObservableObject {
    static let shared = LearnedDictionaryStore()

    @Published private(set) var entries: [LearnedEntry] = []
    @Published private(set) var hasLoaded = false
    /// Why the last load failed. `entries` then still holds the previous state.
    @Published private(set) var loadError: String?
    @Published private(set) var busyIDs: Set<Int> = []

    private let logger = Logger(subsystem: "app.murmur", category: "LearnedDictionary")

    private struct ListResponse: Decodable { let entries: [LearnedEntry] }
    private struct ChangeResponse: Decodable { let entry: LearnedEntry }
    private struct ErrorResponse: Decodable { let detail: String }

    private struct ServerError: LocalizedError {
        let status: Int
        let detail: String?
        var errorDescription: String? {
            detail ?? String(localized: "The server answered with an error (HTTP \(status)).")
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private init() {}

    func entries(of kind: LearnedEntry.Kind) -> [LearnedEntry] {
        entries.filter { $0.kind == kind }
    }

    func load() async {
        guard busyIDs.isEmpty else { return }
        var components = URLComponents(url: Self.baseURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "limit", value: "2000"), URLQueryItem(name: "events", value: "0")]
        do {
            let response: ListResponse = try await send(URLRequest(url: components.url!))
            // A change made meanwhile is newer than this answer.
            guard busyIDs.isEmpty else { return }
            let sorted = response.entries.sorted(by: LearnedEntry.displayOrder)
            if sorted != entries { entries = sorted }
            hasLoaded = true
            loadError = nil
            LocalServerMonitor.shared.reportSuccess()
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            logger.error("Loading failed: \(String(describing: error), privacy: .public)")
            loadError = error.localizedDescription
            LocalServerMonitor.shared.reportFailure(error)
        }
    }

    /// Returns a message if the server refused or could not be reached.
    func setEnabled(_ isEnabled: Bool, for entry: LearnedEntry) async -> String? {
        await change(entry, body: ["status": isEnabled ? "active" : "disabled"])
    }

    func setAutoApply(_ autoApply: Bool, for entry: LearnedEntry) async -> String? {
        await change(entry, body: ["auto_apply": autoApply])
    }

    func delete(_ entry: LearnedEntry) async -> String? {
        await perform(entry) {
            var request = URLRequest(url: Self.baseURL.appendingPathComponent(String(entry.id)))
            request.httpMethod = "DELETE"
            try await self.data(for: request)
            self.entries.removeAll { $0.id == entry.id }
        }
    }

    private func change(_ entry: LearnedEntry, body: [String: Any]) async -> String? {
        await perform(entry) {
            var request = URLRequest(url: Self.baseURL.appendingPathComponent("\(entry.id)/status"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let response: ChangeResponse = try await self.send(request)
            // Keeps its place until the next load, so the row does not jump away under the pointer.
            if let index = self.entries.firstIndex(where: { $0.id == entry.id }) {
                self.entries[index] = response.entry
            }
        }
    }

    private func perform(_ entry: LearnedEntry, _ action: () async throws -> Void) async -> String? {
        guard busyIDs.insert(entry.id).inserted else { return nil }
        defer { busyIDs.remove(entry.id) }
        do {
            try await action()
            return nil
        } catch {
            logger.error("Changing entry \(entry.id, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            if error is URLError { LocalServerMonitor.shared.reportFailure(error) }
            return error.localizedDescription
        }
    }

    private static var baseURL: URL { MurmurAPIClient().baseURL.appendingPathComponent("v1/lexicon/adaptive") }

    private func send<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        try JSONDecoder().decode(Response.self, from: try await data(for: request))
    }

    @discardableResult
    private func data(for request: URLRequest) async throws -> Data {
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ServerError(status: status, detail: try? JSONDecoder().decode(ErrorResponse.self, from: data).detail)
        }
        return data
    }
}
