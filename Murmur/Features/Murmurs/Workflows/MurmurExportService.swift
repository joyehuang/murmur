import Foundation
import os

@MainActor
final class MurmurExportService: ObservableObject {
    static let shared = MurmurExportService()

    @Published var config: MurmurExportConfig
    @Published var webhookToken: String = ""
    @Published var customHeadersText: String = ""
    @Published var agentName: String = ""

    @Published private(set) var serverSupportsExportAPI: Bool = false
    @Published private(set) var serverHasWebhookToken: Bool = false
    @Published private(set) var serverWebhookTokenPreview: String = ""
    @Published private(set) var serverEnvSSHActive: Bool = false
    @Published private(set) var serverHandoffConfigured: Bool = false
    @Published private(set) var serverHandoffTransport: String = "none"
    @Published private(set) var serverEffectiveSSHHost: String = ""
    @Published private(set) var isSaving: Bool = false
    @Published private(set) var isTestingWebhook: Bool = false
    @Published private(set) var isTestingMarkdown: Bool = false
    @Published private(set) var isTestingHandoff: Bool = false
    @Published private(set) var webhookTestResult: MurmurExportTestResult?
    @Published private(set) var markdownTestResult: MurmurExportTestResult?
    @Published private(set) var handoffTestResult: MurmurExportTestResult?
    @Published private(set) var saveError: String?
    @Published private(set) var lastSavedAt: Date?

    private let logger = Logger(subsystem: "app.murmur", category: "MurmursExport")
    private let keychain = KeychainService.shared
    private let apiClient = MurmurAPIClient()
    private var tokenExplicitlyCleared = false

    private static let tokenKeychainKey = "murmurWebhookBearerToken"
    private static let handoffAgentNameKey = "handoffAgentName"

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private init() {
        let loaded: MurmurExportConfig = {
            guard let data = UserDefaults.standard.data(forKey: MurmurExportConfig.userDefaultsKey),
                let decoded = try? JSONDecoder().decode(MurmurExportConfig.self, from: data)
            else { return MurmurExportConfig() }
            return decoded
        }()
        self.config = loaded
        self.customHeadersText = MurmurExportConfig.formatCustomHeaders(loaded.webhookHeaders)
        self.webhookToken = keychain.getString(forKey: Self.tokenKeychainKey) ?? ""
        self.agentName = UserDefaults.standard.string(forKey: Self.handoffAgentNameKey) ?? ""
    }

    var activeDestinationSummary: [String] {
        var badges = [String(localized: "Local Notebook")]
        if config.markdownEnabled, !config.markdownDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            badges.append(String(localized: "Markdown"))
        }
        if config.webhookEnabled, MurmurExportConfig.validateWebhookURL(config.webhookURL) != nil {
            badges.append("Webhook")
        }
        if serverHandoffConfigured || !config.handoffLocalCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (!config.handoffSSHHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !config.handoffSSHCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        {
            if serverHandoffTransport == "local_cli" || config.handoffTransport == .localCLI {
                badges.append(String(localized: "Local CLI"))
            } else {
                badges.append("SSH · \(HandoffAgent.name)")
            }
        }
        return badges
    }

    // MARK: - Persistence & Server Sync

    func refreshFromServer() async {
        // Reflect /health immediately so older servers (e.g. Jojo SSH env) still show live status.
        if case .online(let health) = LocalServerMonitor.shared.state {
            if health.isHandoffConfigured {
                serverHandoffConfigured = true
                if serverHandoffTransport == "none" {
                    serverHandoffTransport = "ssh"
                }
            }
        }

        let url = apiClient.baseURL.appendingPathComponent("v1/murmurs/export/config")
        do {
            let (data, response) = try await Self.session.data(from: url)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 404 {
                serverSupportsExportAPI = false
                return
            }
            guard (200..<300).contains(http.statusCode),
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }

            serverSupportsExportAPI = true
            applyServerConfig(json)
        } catch {
            serverSupportsExportAPI = false
        }
    }

    private func applyServerConfig(_ json: [String: Any]) {
        if let md = json["markdown"] as? [String: Any] {
            let enabled = md["enabled"] as? Bool ?? false
            let dir = md["directory"] as? String ?? ""
            let mode = MurmurMarkdownFileMode(rawValue: md["file_mode"] as? String ?? "") ?? .daily
            if enabled || !dir.isEmpty {
                config.markdownEnabled = enabled
                config.markdownDirectory = dir
                config.markdownFileMode = mode
            }
        }
        if let wh = json["webhook"] as? [String: Any] {
            let enabled = wh["enabled"] as? Bool ?? false
            let url = wh["url"] as? String ?? ""
            serverHasWebhookToken = wh["has_bearer_token"] as? Bool ?? false
            serverWebhookTokenPreview = wh["bearer_token_preview"] as? String ?? ""
            if enabled || !url.isEmpty {
                config.webhookEnabled = enabled
                config.webhookURL = url
                config.webhookAutoSend = wh["auto_send"] as? Bool ?? true
                if let headers = wh["headers"] as? [String: String] {
                    config.webhookHeaders = headers
                    customHeadersText = MurmurExportConfig.formatCustomHeaders(headers)
                }
            }
        }
        if let ho = json["handoff"] as? [String: Any] {
            if let transport = MurmurHandoffTransport(rawValue: ho["transport"] as? String ?? "") {
                config.handoffTransport = transport
            }
            if let host = ho["ssh_host"] as? String, !host.isEmpty { config.handoffSSHHost = host }
            if let key = ho["ssh_key"] as? String, !key.isEmpty { config.handoffSSHKey = key }
            if let cmd = ho["ssh_command"] as? String, !cmd.isEmpty { config.handoffSSHCommand = cmd }
            if let localCmd = ho["local_command"] as? String, !localCmd.isEmpty { config.handoffLocalCommand = localCmd }

            if let eff = ho["effective"] as? [String: Any] {
                serverHandoffConfigured = eff["configured"] as? Bool ?? false
                serverHandoffTransport = eff["transport"] as? String ?? "none"
                serverEnvSSHActive = eff["env_ssh_active"] as? Bool ?? false
                serverEffectiveSSHHost = eff["ssh_host"] as? String ?? ""
            }
        }
        persistLocally()
    }

    func clearWebhookToken() {
        webhookToken = ""
        tokenExplicitlyCleared = true
        _ = keychain.delete(forKey: Self.tokenKeychainKey)
        serverHasWebhookToken = false
        serverWebhookTokenPreview = ""
    }

    func save() async {
        saveError = nil
        config.webhookHeaders = MurmurExportConfig.parseCustomHeaders(customHeadersText)

        if config.markdownEnabled && config.markdownDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            saveError = String(localized: "Choose a local folder before enabling Markdown export.")
            return
        }
        if config.webhookEnabled && MurmurExportConfig.validateWebhookURL(config.webhookURL) == nil {
            saveError = String(localized: "Enter a valid http:// or https:// Webhook URL.")
            return
        }

        isSaving = true
        defer { isSaving = false }

        persistLocally()

        let tokenToSync: String? = {
            let trimmed = webhookToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            if tokenExplicitlyCleared { return "" }
            return serverHasWebhookToken ? nil : ""
        }()

        let url = apiClient.baseURL.appendingPathComponent("v1/murmurs/export/config")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: config.serverPayload(bearerToken: tokenToSync))
            let (data, response) = try await Self.session.data(for: request)
            if let http = response as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode),
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    serverSupportsExportAPI = true
                    tokenExplicitlyCleared = false
                    applyServerConfig(json)
                } else if http.statusCode == 400,
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let detail = json["detail"] as? String
                {
                    saveError = detail
                    return
                }
            }
        } catch {
            logger.notice("Saved export config locally; server sync skipped: \(error.localizedDescription, privacy: .public)")
        }

        lastSavedAt = Date()
    }

    private func persistLocally() {
        if let encoded = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(encoded, forKey: MurmurExportConfig.userDefaultsKey)
        }
        let trimmedToken = webhookToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            _ = keychain.save(trimmedToken, forKey: Self.tokenKeychainKey)
        } else if tokenExplicitlyCleared {
            _ = keychain.delete(forKey: Self.tokenKeychainKey)
        }
        let trimmedAgent = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAgent.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.handoffAgentNameKey)
        } else {
            UserDefaults.standard.set(trimmedAgent, forKey: Self.handoffAgentNameKey)
        }
    }

    // MARK: - Connectivity Tests

    func testMarkdownDirectory() async {
        isTestingMarkdown = true
        markdownTestResult = nil
        defer { isTestingMarkdown = false }

        let dir = config.markdownDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty else {
            markdownTestResult = MurmurExportTestResult(
                ok: false,
                message: String(localized: "Choose a folder first."),
                statusCode: nil,
                latencyMs: nil
            )
            return
        }

        let expanded = (dir as NSString).expandingTildeInPath
        let dirURL = URL(fileURLWithPath: expanded, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            let probe = dirURL.appendingPathComponent(".murmur-write-test-\(UUID().uuidString.prefix(6))")
            try Data("ok".utf8).write(to: probe)
            try? FileManager.default.removeItem(at: probe)
            markdownTestResult = MurmurExportTestResult(
                ok: true,
                message: String(localized: "Folder is writable."),
                statusCode: nil,
                latencyMs: nil
            )
        } catch {
            markdownTestResult = MurmurExportTestResult(
                ok: false,
                message: error.localizedDescription,
                statusCode: nil,
                latencyMs: nil
            )
        }
    }

    func testWebhook() async {
        isTestingWebhook = true
        webhookTestResult = nil
        defer { isTestingWebhook = false }

        let parsedHeaders = MurmurExportConfig.parseCustomHeaders(customHeadersText)
        guard let targetURL = MurmurExportConfig.validateWebhookURL(config.webhookURL) else {
            webhookTestResult = MurmurExportTestResult(
                ok: false,
                message: String(localized: "Enter a valid http:// or https:// Webhook URL."),
                statusCode: nil,
                latencyMs: nil
            )
            return
        }

        let token = webhookToken.trimmingCharacters(in: .whitespacesAndNewlines)

        // Prefer server test endpoint when available so server-side tokens/network are verified end-to-end.
        if serverSupportsExportAPI {
            let endpoint = apiClient.baseURL.appendingPathComponent("v1/murmurs/export/webhook/test")
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body: [String: Any] = [
                "url": targetURL.absoluteString,
                "headers": parsedHeaders,
            ]
            if !token.isEmpty {
                body["bearer_token"] = token
            }
            if let dataBody = try? JSONSerialization.data(withJSONObject: body) {
                req.httpBody = dataBody
                if let (data, response) = try? await Self.session.data(for: req),
                    let http = response as? HTTPURLResponse,
                    (200..<300).contains(http.statusCode),
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    let ok = json["ok"] as? Bool ?? false
                    let code = (json["status_code"] as? NSNumber)?.intValue
                    let latency = (json["latency_ms"] as? NSNumber)?.doubleValue
                    let err = json["error"] as? String
                    let msg: String = ok
                        ? Self.successMessage(statusCode: code, latencyMs: latency)
                        : (err ?? String(localized: "Webhook test failed."))
                    webhookTestResult = MurmurExportTestResult(ok: ok, message: msg, statusCode: code, latencyMs: latency)
                    return
                }
            }
        }

        // Direct client-side HTTP POST fallback (works standalone without local Python server).
        let sample = Murmur(
            id: "m_test_\(UUID().uuidString.prefix(8).lowercased())",
            ts: Date(),
            text: "Murmur webhook connectivity test",
            source: "test",
            kind: .note,
            app: "Murmur",
            device: "mac",
            synced: false
        )
        let res = await postWebhookDirectly(
            murmur: sample,
            url: targetURL,
            bearerToken: token,
            customHeaders: parsedHeaders,
            event: "murmur.test",
            test: true
        )
        webhookTestResult = res
    }

    func testHandoff() async {
        isTestingHandoff = true
        handoffTestResult = nil
        defer { isTestingHandoff = false }

        if serverSupportsExportAPI {
            let endpoint = apiClient.baseURL.appendingPathComponent("v1/murmurs/export/test")
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = [
                "channel": "handoff",
                "transport": config.handoffTransport.rawValue,
                "ssh_host": config.handoffSSHHost.trimmingCharacters(in: .whitespacesAndNewlines),
                "ssh_key": config.handoffSSHKey.trimmingCharacters(in: .whitespacesAndNewlines),
                "ssh_command": config.handoffSSHCommand.trimmingCharacters(in: .whitespacesAndNewlines),
                "local_command": config.handoffLocalCommand.trimmingCharacters(in: .whitespacesAndNewlines),
            ]
            if let dataBody = try? JSONSerialization.data(withJSONObject: body) {
                req.httpBody = dataBody
                if let (data, response) = try? await Self.session.data(for: req),
                    let http = response as? HTTPURLResponse,
                    (200..<300).contains(http.statusCode),
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    let ok = json["ok"] as? Bool ?? false
                    let latency = (json["latency_ms"] as? NSNumber)?.doubleValue
                    let err = json["error"] as? String
                    let msg = ok
                        ? (latency.map { String(localized: "Connected (\(Int($0)) ms)") } ?? String(localized: "Connected"))
                        : (err ?? String(localized: "Handoff test failed."))
                    handoffTestResult = MurmurExportTestResult(ok: ok, message: msg, statusCode: nil, latencyMs: latency)
                    return
                }
            }
        }

        if config.handoffTransport == .localCLI {
            let cmd = config.handoffLocalCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else {
                handoffTestResult = MurmurExportTestResult(
                    ok: false,
                    message: String(localized: "Enter a local command first."),
                    statusCode: nil,
                    latencyMs: nil
                )
                return
            }
            handoffTestResult = await runLocalCLITest(command: cmd)
            return
        }

        handoffTestResult = MurmurExportTestResult(
            ok: serverHandoffConfigured,
            message: serverHandoffConfigured
                ? String(localized: "Active via local server SSH channel.")
                : String(localized: "Local server is required for SSH handoff."),
            statusCode: nil,
            latencyMs: nil
        )
    }

    // MARK: - Standalone Local Export (when local Python server is absent or doesn't handle export)

    func exportNewMurmurLocallyIfNeeded(_ murmur: Murmur) async {
        // When the local server supports export config, it handles auto-export on create to prevent duplicates.
        guard !serverSupportsExportAPI else { return }

        if config.markdownEnabled {
            let dir = config.markdownDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            let mode = config.markdownFileMode
            if !dir.isEmpty {
                await Task.detached(priority: .utility) {
                    _ = try? MurmurExportConfig.appendMarkdown(murmur: murmur, to: dir, fileMode: mode)
                }.value
            }
        }

        if config.webhookEnabled, config.webhookAutoSend,
            let url = MurmurExportConfig.validateWebhookURL(config.webhookURL)
        {
            let token = webhookToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let headers = config.webhookHeaders
            _ = await postWebhookDirectly(
                murmur: murmur,
                url: url,
                bearerToken: token,
                customHeaders: headers,
                event: "murmur.created",
                test: false
            )
        }
    }

    private func postWebhookDirectly(
        murmur: Murmur,
        url: URL,
        bearerToken: String,
        customHeaders: [String: String],
        event: String,
        test: Bool
    ) async -> MurmurExportTestResult {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in MurmurExportConfig.webhookHeaders(bearerToken: bearerToken, customHeaders: customHeaders) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let payload = MurmurExportConfig.webhookPayload(for: murmur, event: event, test: test)
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return MurmurExportTestResult(ok: false, message: "Invalid JSON payload", statusCode: nil, latencyMs: nil)
        }
        req.httpBody = body

        let started = CFAbsoluteTimeGetCurrent()
        do {
            let (_, response) = try await Self.session.data(for: req)
            let latencyMs = ((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded()
            guard let http = response as? HTTPURLResponse else {
                return MurmurExportTestResult(ok: false, message: String(localized: "Invalid HTTP response"), statusCode: nil, latencyMs: latencyMs)
            }
            let ok = (200..<300).contains(http.statusCode)
            let msg = ok
                ? Self.successMessage(statusCode: http.statusCode, latencyMs: latencyMs)
                : "HTTP \(http.statusCode)"
            return MurmurExportTestResult(ok: ok, message: msg, statusCode: http.statusCode, latencyMs: latencyMs)
        } catch {
            let latencyMs = ((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded()
            return MurmurExportTestResult(ok: false, message: error.localizedDescription, statusCode: nil, latencyMs: latencyMs)
        }
    }

    private func runLocalCLITest(command: String) async -> MurmurExportTestResult {
        await Task.detached {
            let started = CFAbsoluteTimeGetCurrent()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardInput = inPipe
            process.standardOutput = outPipe
            process.standardError = errPipe

            let payload: [String: Any] = [
                "schema": "murmur_handoff_v1",
                "id": "m_test_cli",
                "text": "Murmur local CLI test",
                "dry_run": true,
            ]
            do {
                try process.run()
                if let data = try? JSONSerialization.data(withJSONObject: payload) {
                    inPipe.fileHandleForWriting.write(data)
                }
                try? inPipe.fileHandleForWriting.close()
                process.waitUntilExit()
                let latencyMs = ((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if process.terminationStatus == 0 {
                    return MurmurExportTestResult(
                        ok: true,
                        message: "OK (\(Int(latencyMs)) ms)",
                        statusCode: nil,
                        latencyMs: latencyMs
                    )
                }
                return MurmurExportTestResult(
                    ok: false,
                    message: "exit \(process.terminationStatus): \(errText.prefix(120))",
                    statusCode: nil,
                    latencyMs: latencyMs
                )
            } catch {
                return MurmurExportTestResult(ok: false, message: error.localizedDescription, statusCode: nil, latencyMs: nil)
            }
        }.value
    }

    private static func successMessage(statusCode: Int?, latencyMs: Double?) -> String {
        switch (statusCode, latencyMs) {
        case let (code?, ms?):
            return String(localized: "Connected (HTTP \(code) · \(Int(ms)) ms)")
        case let (code?, nil):
            return String(localized: "Connected (HTTP \(code))")
        default:
            return String(localized: "Connected")
        }
    }
}
