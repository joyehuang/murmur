import Foundation

class OpenAICompatibleTranscriptionService {
    func transcribe(
        audioURL: URL, model: CustomCloudModel, context: TranscriptionRequestContext, timeout: TimeInterval
    ) async throws -> String {
        guard let url = URL(string: model.apiEndpoint) else {
            throw NSError(
                domain: "CustomWhisperTranscriptionService", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint URL"])
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(model.apiKey)", forHTTPHeaderField: "Authorization")

        let body = try buildRequestBody(
            audioURL: audioURL, modelName: model.modelName, boundary: boundary, context: context,
            includeInlineEdit: Self.isLocalMurmurServer(url))
        // Ephemeral session per request: the shared session persists Alt-Svc and upgrades
        // new connections to HTTP/3, but QUIC bulk uploads blackhole behind VPNs that drop
        // full-size UDP datagrams (e.g. GlobalProtect), timing out large audio uploads.
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.upload(for: request, from: body)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CloudTranscriptionError.networkError(URLError(.badServerResponse))
        }

        if !(200...299).contains(httpResponse.statusCode) {
            let errorMessage = String(data: data, encoding: .utf8) ?? "No error message"
            throw CloudTranscriptionError.apiRequestFailed(statusCode: httpResponse.statusCode, message: errorMessage)
        }

        do {
            let decoded = try JSONDecoder().decode(TranscriptionResponse.self, from: data)
            TranscriptionServerTimings.shared.record(
                TranscriptionServerTiming(
                    asrMs: decoded.asr_ms,
                    polishMs: decoded.polish_ms,
                    polishMode: decoded.polish_mode,
                    polishError: decoded.polish_error,
                    hookRoute: decoded.hook?.route,
                    utteranceID: decoded.id
                ),
                for: audioURL)
            return decoded.text
        } catch {
            throw CloudTranscriptionError.noTranscriptionReturned
        }
    }

    private func buildRequestBody(
        audioURL: URL, modelName: String, boundary: String, context: TranscriptionRequestContext,
        includeInlineEdit: Bool
    ) throws -> Data {
        guard let audioData = try? Data(contentsOf: audioURL) else {
            throw CloudTranscriptionError.audioFileNotFound
        }

        let selectedLanguage = context.language ?? "auto"
        let crlf = "\r\n"
        var body = Data()

        func append(_ string: String) { body.append(string.data(using: .utf8)!) }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\(crlf)")
            append("Content-Disposition: form-data; name=\"\(name)\"\(crlf)\(crlf)")
            body.append(value.data(using: .utf8)!)
            append(crlf)
        }

        append("--\(boundary)\(crlf)")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(audioURL.lastPathComponent)\"\(crlf)")
        append("Content-Type: audio/wav\(crlf)\(crlf)")
        body.append(audioData)
        append(crlf)

        field("model", modelName)
        field("response_format", "json")
        field("temperature", "0")

        if selectedLanguage != "auto" && !selectedLanguage.isEmpty {
            field("language", selectedLanguage)
        }

        // Local-server-only context fields (inline edit + focused app metadata);
        // third-party OpenAI-compatible APIs never receive these fields.
        if includeInlineEdit {
            for (name, value) in Self.localServerFields(for: context) { field(name, value) }
            if let liveSessionID = context.liveSessionID { field("live_session", liveSessionID) }
        }

        append("--\(boundary)--\(crlf)")
        return body
    }

    /// What the local server gets to know about where the text goes. `LiveDictationStream` sends the same values.
    static func localServerFields(for context: TranscriptionRequestContext) -> [(name: String, value: String)] {
        var fields: [(name: String, value: String)] = []
        func add(_ name: String, _ value: String?) {
            if let value, !value.isEmpty { fields.append((name, value)) }
        }
        add("context_before", context.inlineEdit?.before)
        add("selected_text", context.inlineEdit?.selected)
        add("context_after", context.inlineEdit?.after)
        add("focused_app_name", context.focusedAppName)
        // Without a focused app the thought was spoken into Murmur itself, which the server files as a note.
        add(
            "focused_app_bundle_id",
            context.focusedAppBundleID.flatMap { $0.isEmpty ? nil : $0 } ?? Bundle.main.bundleIdentifier)
        // Self-evolving lexicon context (window title + visible text) for per-utterance Top-K hints.
        add("window_title", context.windowTitle.map { String($0.prefix(300)) })
        add("screen_context", context.screenContext.map { String($0.prefix(4000)) })
        add("selection", context.attachment.selection)
        add("clipboard", context.attachment.clipboard)
        return fields
    }

    /// The local Murmur server at 127.0.0.1:8765 (also accepts localhost / ::1).
    static func isLocalMurmurServer(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), url.port == 8765 else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private struct TranscriptionResponse: Decodable {
        let id: String?
        let text: String
        let language: String?
        let duration: Double?
        /// Optional stage timings from the local Murmur server (milliseconds).
        let asr_ms: Double?
        let polish_ms: Double?
        let polish_mode: String?
        let polish_error: String?
        /// Present when the user's post-transcribe script ran on the server. It must not run again here.
        let hook: Hook?

        struct Hook: Decodable {
            let route: String?
        }
    }
}
