import Foundation

/// Talks to the local Murmur server (`127.0.0.1:8765`). Decoding is deliberately tolerant:
/// it accepts `{items: [...]}`, `{murmurs: [...]}`, `{data: [...]}` or a bare array, and
/// several field spellings, so small contract changes never break the page.
struct MurmurAPIClient: Sendable {
    static let baseURLKey = "MurmursBackendBaseURL"
    static let defaultBaseURL = "http://127.0.0.1:8765"

    var baseURL: URL {
        let raw = UserDefaults.standard.string(forKey: Self.baseURLKey) ?? Self.defaultBaseURL
        return URL(string: raw) ?? URL(string: Self.defaultBaseURL)!
    }

    enum ClientError: Error {
        case badStatus(Int)
        case badPayload
    }

    /// Shared by all requests, so connections are reused instead of piling up on the server.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    struct Page: Sendable {
        var items: [Murmur]
        var deletedIDs: [String]
        /// Rows on this page, readable or not, which is how far the next offset moves.
        var count: Int
        var total: Int
        var hasMore: Bool
        /// Optional server snapshot marker (`sync_signature` or derived counts + `max_updated_at`).
        var syncSignature: String?
    }

    // MARK: - Requests

    /// One page of `GET /v1/murmurs`, newest first, tombstones included (the server caps `limit` at 200).
    func page(offset: Int) async throws -> Page {
        var components = URLComponents(url: baseURL.appendingPathComponent("v1/murmurs"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "limit", value: "200"),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "include_deleted", value: "true"),
        ]
        let json = try await getJSON(components.url!)
        let rows = Self.items(in: json)
        let info = json as? [String: Any]
        return Page(
            items: rows.compactMap(Self.decode),
            deletedIDs: rows.filter { ($0["deleted"] as? Bool) == true }.compactMap { $0["id"] as? String },
            count: rows.count,
            total: (info?["total"] as? NSNumber)?.intValue ?? rows.count,
            hasMore: info?["has_more"] as? Bool ?? false,
            syncSignature: Self.syncSignature(from: info)
        )
    }

    /// Reads an explicit `sync_signature` or derives one from `(active_count, deleted_count, max_updated_at)`.
    static func syncSignature(from info: [String: Any]?) -> String? {
        guard let info else { return nil }
        if let signature = info["sync_signature"] as? String, !signature.isEmpty {
            return signature
        }
        let activeCount = (info["active_count"] as? NSNumber)?.intValue
        let deletedCount = (info["deleted_count"] as? NSNumber)?.intValue
        let maxUpdatedAt: String? = {
            if let value = info["max_updated_at"] as? String, !value.isEmpty { return value }
            if let value = info["max_updated_at"] as? NSNumber { return value.stringValue }
            return nil
        }()
        guard activeCount != nil || deletedCount != nil || maxUpdatedAt != nil else { return nil }
        return "\(activeCount.map(String.init) ?? "-")|\(deletedCount.map(String.init) ?? "-")|\(maxUpdatedAt ?? "-")"
    }

    func create(_ murmur: Murmur) async throws -> Murmur {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/murmurs"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Contract: no `tag`, so the server classifies; `polish=false` keeps writes instant.
        var meta: [String: Any] = [
            "client_id": murmur.clientID ?? murmur.id,
            "client_ts": Self.isoFormatter.string(from: murmur.ts),
            "client": "Murmur",
        ]
        if let durationMs = murmur.durationMs { meta["audio_ms"] = durationMs }
        var body: [String: Any] = [
            "text": murmur.text,
            "polished_text": murmur.text,
            "raw_verbatim": murmur.raw ?? murmur.text,
            "polish": false,
            // When it was said, not when it could be uploaded. The server also recognises a repeated upload by it.
            "ts": Self.isoFormatter.string(from: murmur.ts),
            "source": murmur.source,
            "device": murmur.device ?? "mac",
            "meta": meta,
        ]
        if let app = murmur.app { body["active_app"] = app }
        if let selection = murmur.selection { body["selection"] = selection }
        if let clipboard = murmur.clipboard { body["clipboard"] = clipboard }
        if let durationMs = murmur.durationMs { body["audio_ms"] = durationMs }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await Self.session.data(for: request)
        try Self.check(response)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let created = Self.decode((json["item"] ?? json["murmur"] ?? json["data"]) as? [String: Any] ?? json)
        else { throw ClientError.badPayload }
        return created
    }

    /// Rewrites the text. A murmur the server no longer has needs no update there.
    func update(id: String, text: String) async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/murmurs").appendingPathComponent(id))
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["text": text])
        let (_, response) = try await Self.session.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return }
        try Self.check(response)
    }

    func delete(id: String) async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/murmurs").appendingPathComponent(id))
        request.httpMethod = "DELETE"
        let (_, response) = try await Self.session.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return }
        try Self.check(response)
    }

    /// Asks the backend to forward one murmur to the personal agent.
    /// Contract (to be served by the backend): `POST /v1/murmurs/{id}/handoff` → 2xx.
    func handoff(_ murmur: Murmur, target: String) async throws {
        var request = URLRequest(
            url: baseURL.appendingPathComponent("v1/murmurs").appendingPathComponent(murmur.id).appendingPathComponent("handoff")
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "target": target,
            "client_id": murmur.clientID ?? murmur.id,
            "text": murmur.text,
            "tag": murmur.kind.rawValue,
            "client": "Murmur",
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await Self.session.data(for: request)
        try Self.check(response)
    }

    private func getJSON(_ url: URL) async throws -> Any {
        let (data, response) = try await Self.session.data(from: url)
        try Self.check(response)
        do {
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ClientError.badPayload
        }
    }

    private static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw ClientError.badPayload }
        guard (200..<300).contains(http.statusCode) else { throw ClientError.badStatus(http.statusCode) }
    }

    // MARK: - Decoding

    static func items(in json: Any) -> [[String: Any]] {
        if let array = json as? [[String: Any]] { return array }
        guard let dict = json as? [String: Any] else { return [] }
        for key in ["items", "murmurs", "data", "results"] {
            if let array = dict[key] as? [[String: Any]] { return array }
        }
        return []
    }

    static func decode(_ dict: [String: Any]) -> Murmur? {
        func string(_ keys: String...) -> String? {
            for key in keys {
                if let value = dict[key] as? String, !value.isEmpty { return value }
                if let value = dict[key] as? NSNumber { return value.stringValue }
            }
            return nil
        }
        func number(_ keys: String...) -> Double? {
            for key in keys {
                if let value = dict[key] as? NSNumber { return value.doubleValue }
                if let value = dict[key] as? String, let parsed = Double(value) { return parsed }
            }
            return nil
        }

        let ctx = dict["ctx"] as? [String: Any] ?? dict["context"] as? [String: Any]
        let meta = dict["meta"] as? [String: Any]
        if (dict["deleted"] as? Bool) == true { return nil }
        guard
            let text = string("polished_text", "text", "content", "raw_verbatim", "raw", "raw_text"),
            let id = string("id", "murmur_id", "uuid")
        else { return nil }

        let ts = string("ts", "created_at", "timestamp", "time").flatMap(parseDate) ?? Date()
        let raw = string("raw", "raw_text", "raw_verbatim")
        let kind = MurmurKind(serverValue: string("tag", "kind", "category", "type"))
            ?? MurmurKind(serverValue: string("gate"))
            ?? MurmurKind.guess(for: text)

        var durationMs: Int?
        if let ms = number("audio_ms", "duration_ms") ?? (meta?["audio_ms"] as? NSNumber)?.doubleValue {
            durationMs = Int(ms)
        } else if let seconds = number("duration", "duration_s", "audio_seconds") {
            durationMs = Int(seconds * 1000)
        }

        return Murmur(
            id: id,
            clientID: string("client_id") ?? (meta?["client_id"] as? String),
            ts: ts,
            text: text,
            raw: raw == text ? nil : raw,
            source: string("source", "capture_mode") ?? "voice",
            kind: kind,
            app: (string("active_app", "app") ?? (ctx?["app"] as? String)).flatMap { placeholderApps.contains($0) ? nil : $0 },
            durationMs: durationMs,
            device: string("device"),
            synced: true,
            sourceDevice: string("source_device"),
            selection: string("selection") ?? (meta?["selection"] as? String),
            clipboard: string("clipboard") ?? (meta?["clipboard"] as? String),
            utteranceID: string("utterance_id")
        )
    }

    /// Server defaults that say nothing about where the thought happened.
    private static let placeholderApps: Set<String> = ["api_client", "unknown", "Murmur", "VoiceInk"]

    static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func parseDate(_ value: String) -> Date? {
        if let date = isoFormatter.date(from: value) ?? fractionalFormatter.date(from: value) {
            return date
        }
        if let seconds = Double(value) {
            return Date(timeIntervalSince1970: seconds > 1e12 ? seconds / 1000 : seconds)
        }
        // Naive "YYYY-MM-DDTHH:MM:SS(.ffffff)" without offset: treat as local time.
        let naive = DateFormatter()
        naive.locale = Locale(identifier: "en_US_POSIX")
        naive.timeZone = .current
        for format in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
            naive.dateFormat = format
            if let date = naive.date(from: value) { return date }
        }
        return nil
    }
}
