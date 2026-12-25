import Foundation

enum MurmurMarkdownFileMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case daily
    case single

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .daily:
            return String(localized: "Daily file (YYYY-MM-DD.md)")
        case .single:
            return String(localized: "Single file (murmurs.md)")
        }
    }
}

enum MurmurHandoffTransport: String, Codable, CaseIterable, Identifiable, Sendable {
    case ssh
    case localCLI = "local_cli"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ssh:
            return String(localized: "Passwordless SSH")
        case .localCLI:
            return String(localized: "Local CLI Command")
        }
    }
}

struct MurmurExportTestResult: Equatable, Sendable {
    let ok: Bool
    let message: String
    let statusCode: Int?
    let latencyMs: Double?
}

/// Configuration for the 3-tier Murmur export pipeline:
/// 1. Local SQLite (always on) + optional local Markdown directory export
/// 2. Generic Webhook (HTTP POST JSON + optional Bearer token / custom headers)
/// 3. Advanced handoff (passwordless SSH or local CLI command)
struct MurmurExportConfig: Codable, Equatable, Sendable {
    var markdownEnabled: Bool = false
    var markdownDirectory: String = ""
    var markdownFileMode: MurmurMarkdownFileMode = .daily

    var webhookEnabled: Bool = false
    var webhookURL: String = ""
    var webhookHeaders: [String: String] = [:]
    var webhookAutoSend: Bool = true

    var handoffTransport: MurmurHandoffTransport = .ssh
    var handoffSSHHost: String = ""
    var handoffSSHKey: String = ""
    var handoffSSHCommand: String = ""
    var handoffLocalCommand: String = ""

    static let userDefaultsKey = "murmursExportConfigV1"

    // MARK: - Validation & Formatting Helpers

    static func validateWebhookURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            let components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host,
            !host.isEmpty,
            let url = components.url
        else { return nil }
        return url
    }

    static func parseCustomHeaders(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let colonIndex = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = trimmed[trimmed.index(after: colonIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            result[key] = value
        }
        return result
    }

    static func formatCustomHeaders(_ headers: [String: String]) -> String {
        headers.keys.sorted().map { "\($0): \(headers[$0] ?? "")" }.joined(separator: "\n")
    }

    static func webhookHeaders(bearerToken: String, customHeaders: [String: String]) -> [String: String] {
        var merged: [String: String] = [
            "Content-Type": "application/json; charset=utf-8",
            "User-Agent": "Murmur-App/1.0",
        ]
        for (key, value) in customHeaders {
            let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanVal = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanKey.isEmpty else { continue }
            merged[cleanKey] = cleanVal
        }
        let hasAuth = merged.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
        let token = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty, !hasAuth {
            merged["Authorization"] = "Bearer \(token)"
        }
        return merged
    }

    static func webhookPayload(
        for murmur: Murmur,
        event: String = "murmur.created",
        test: Bool = false
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "id": murmur.id,
            "text": murmur.text,
            "created_at": MurmurAPIClient.isoFormatter.string(from: murmur.ts),
            "device": murmur.device ?? "mac",
            "tag": murmur.kind.handoffLabel,
            "tags": [murmur.kind.handoffLabel],
            "source": murmur.source,
            "active_app": murmur.app ?? "",
            "event": event,
        ]
        if let selection = murmur.selection { payload["selection"] = selection }
        if let clipboard = murmur.clipboard { payload["clipboard"] = clipboard }
        if test {
            payload["test"] = true
        }
        return payload
    }

    static func formatMarkdownEntry(
        for murmur: Murmur,
        fileMode: MurmurMarkdownFileMode,
        timeZone: TimeZone = .current
    ) -> (filename: String, header: String, entry: String) {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = timeZone
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let dateString = dateFormatter.string(from: murmur.ts)

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.timeZone = timeZone
        timeFormatter.dateFormat = "HH:mm"
        let timeString = timeFormatter.string(from: murmur.ts)

        let tag = murmur.kind.handoffLabel
        let filename: String
        let header: String
        let heading: String
        switch fileMode {
        case .daily:
            filename = "\(dateString).md"
            header = "# \(dateString)\n\n"
            heading = "## \(timeString) · #\(tag)"
        case .single:
            filename = "murmurs.md"
            header = "# Murmurs\n\n"
            heading = "## \(dateString) \(timeString) · #\(tag)"
        }

        let device = murmur.device ?? "mac"
        let metaComment = "<!-- murmur_id: \(murmur.id) | device: \(device) -->"
        let entry = "\(heading)\n\n\(murmur.text)\(quotedContext(of: murmur))\n\n\(metaComment)\n\n"
        return (filename, header, entry)
    }

    /// Selected and copied text as Markdown quotes, in the same form as the server writes them.
    static func quotedContext(of murmur: Murmur) -> String {
        [("选中", murmur.selection), ("剪贴板", murmur.clipboard)].reduce(into: "") { result, part in
            guard let text = part.1, !text.isEmpty else { return }
            let lines = text.components(separatedBy: .newlines).map { $0.isEmpty ? ">" : "> \($0)" }
            result += "\n\n> **\(part.0)**\n" + lines.joined(separator: "\n")
        }
    }

    /// Writes or appends a murmur into `directory` idempotently (skipping if `murmur_id` already exists).
    @discardableResult
    static func appendMarkdown(
        murmur: Murmur,
        to directoryPath: String,
        fileMode: MurmurMarkdownFileMode,
        timeZone: TimeZone = .current
    ) throws -> URL {
        let expanded = (directoryPath as NSString).expandingTildeInPath
        let dirURL = URL(fileURLWithPath: expanded, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let formatted = formatMarkdownEntry(for: murmur, fileMode: fileMode, timeZone: timeZone)
        let targetURL = dirURL.appendingPathComponent(formatted.filename)
        let marker = "murmur_id: \(murmur.id)"

        if FileManager.default.fileExists(atPath: targetURL.path) {
            let existing = (try? String(contentsOf: targetURL, encoding: .utf8)) ?? ""
            if existing.contains(marker) {
                return targetURL
            }
            var updated = existing
            if !updated.isEmpty && !updated.hasSuffix("\n") {
                updated.append("\n")
            }
            if updated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.append(formatted.header)
            }
            updated.append(formatted.entry)
            try updated.write(to: targetURL, atomically: true, encoding: .utf8)
        } else {
            try (formatted.header + formatted.entry).write(to: targetURL, atomically: true, encoding: .utf8)
        }
        return targetURL
    }

    /// Payload sent to `PUT /v1/murmurs/export/config`.
    func serverPayload(bearerToken: String?) -> [String: Any] {
        var webhook: [String: Any] = [
            "enabled": webhookEnabled,
            "url": webhookURL.trimmingCharacters(in: .whitespacesAndNewlines),
            "headers": webhookHeaders,
            "auto_send": webhookAutoSend,
        ]
        if let bearerToken {
            webhook["bearer_token"] = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return [
            "markdown": [
                "enabled": markdownEnabled,
                "directory": markdownDirectory.trimmingCharacters(in: .whitespacesAndNewlines),
                "file_mode": markdownFileMode.rawValue,
            ],
            "webhook": webhook,
            "handoff": [
                "transport": handoffTransport.rawValue,
                "ssh_host": handoffSSHHost.trimmingCharacters(in: .whitespacesAndNewlines),
                "ssh_key": handoffSSHKey.trimmingCharacters(in: .whitespacesAndNewlines),
                "ssh_command": handoffSSHCommand.trimmingCharacters(in: .whitespacesAndNewlines),
                "local_command": handoffLocalCommand.trimmingCharacters(in: .whitespacesAndNewlines),
            ],
        ]
    }
}
