import Foundation
import os

enum FullBackupTargetType: String, Codable, CaseIterable, Identifiable, Sendable {
    case ssh
    case local

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ssh:
            return String(localized: "SSH Server")
        case .local:
            return String(localized: "Local Folder")
        }
    }
}

struct FullBackupConfig: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var targetType: FullBackupTargetType = .ssh
    var sshHost: String = ""
    var sshKey: String = ""
    var sshPort: String = ""
    var remoteDir: String = "~/murmur-backups"
    var localDir: String = ""
    var deviceID: String = ""
    var intervalMinutes: Int = 15
    var includeAudio: Bool = true
    var includeHistory: Bool = true
    var includeLexiconAndSettings: Bool = true

    static let userDefaultsKey = "fullBackupConfigV1"

    func serverPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "enabled": enabled,
            "target_type": targetType.rawValue,
            "ssh_host": sshHost.trimmingCharacters(in: .whitespacesAndNewlines),
            "ssh_key": sshKey.trimmingCharacters(in: .whitespacesAndNewlines),
            "remote_dir": remoteDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "~/murmur-backups"
                : remoteDir.trimmingCharacters(in: .whitespacesAndNewlines),
            "local_dir": localDir.trimmingCharacters(in: .whitespacesAndNewlines),
            "interval_minutes": intervalMinutes,
            "include_audio": includeAudio,
            "include_history": includeHistory,
            "include_lexicon_and_settings": includeLexiconAndSettings,
            "app_data_dir": AppDirectories.data.path,
        ]
        let cleanDevice = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDevice.isEmpty {
            payload["device_id"] = cleanDevice
        }
        let cleanPort = sshPort.trimmingCharacters(in: .whitespacesAndNewlines)
        if let portInt = Int(cleanPort), (1...65535).contains(portInt) {
            payload["ssh_port"] = portInt
        } else {
            payload["ssh_port"] = NSNull()
        }
        return payload
    }
}

struct FullBackupStatusSnapshot: Equatable, Sendable {
    var enabled: Bool = false
    var running: Bool = false
    var initialBackfillCompleted: Bool = false
    var backedUpAudioCount: Int = 0
    var backedUpAudioBytes: Int64 = 0
    var lastSnapshotID: String?
    var lastVerifiedAt: String?
    var lastFinishedAt: String?
    var lastError: String?
    var diskFreeBytes: Int64?
}

struct FullBackupActionResult: Equatable, Sendable {
    let ok: Bool
    let message: String
}

@MainActor
final class FullBackupService: ObservableObject {
    static let shared = FullBackupService()

    @Published var config: FullBackupConfig
    @Published private(set) var status = FullBackupStatusSnapshot()
    @Published private(set) var serverSupportsBackupAPI = false
    @Published private(set) var isSaving = false
    @Published private(set) var isTesting = false
    @Published private(set) var isRunningNow = false
    @Published private(set) var isVerifying = false
    @Published private(set) var testResult: FullBackupActionResult?
    @Published private(set) var runResult: FullBackupActionResult?
    @Published private(set) var verifyResult: FullBackupActionResult?
    @Published private(set) var saveError: String?

    private let logger = Logger(subsystem: "app.murmur", category: "FullBackup")
    private let apiClient = MurmurAPIClient()

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 300
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private init() {
        let loaded: FullBackupConfig = {
            guard let data = UserDefaults.standard.data(forKey: FullBackupConfig.userDefaultsKey),
                let decoded = try? JSONDecoder().decode(FullBackupConfig.self, from: data)
            else { return FullBackupConfig() }
            return decoded
        }()
        self.config = loaded
    }

    func refreshFromServer() async {
        let configURL = apiClient.baseURL.appendingPathComponent("v1/backup/config")
        do {
            let (data, response) = try await Self.session.data(from: configURL)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 404 {
                serverSupportsBackupAPI = false
                return
            }
            guard (200..<300).contains(http.statusCode),
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            serverSupportsBackupAPI = true
            applyServerConfig(json)
        } catch {
            serverSupportsBackupAPI = false
            return
        }

        await refreshStatus()
    }

    func refreshStatus() async {
        let statusURL = apiClient.baseURL.appendingPathComponent("v1/backup/status")
        do {
            let (data, response) = try await Self.session.data(from: statusURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            applyServerStatus(json)
        } catch {
            logger.debug("Backup status refresh skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    func save() async {
        saveError = nil
        if config.enabled {
            if config.targetType == .ssh && config.sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveError = String(localized: "Enter an SSH host before enabling backup.")
                return
            }
            if config.targetType == .local && config.localDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveError = String(localized: "Choose a local backup folder before enabling backup.")
                return
            }
        }

        isSaving = true
        defer { isSaving = false }
        persistLocally()

        let url = apiClient.baseURL.appendingPathComponent("v1/backup/config")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: config.serverPayload())
            let (data, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                saveError = String(localized: "Invalid response from local server.")
                return
            }
            if (200..<300).contains(http.statusCode),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            {
                serverSupportsBackupAPI = true
                applyServerConfig(json)
                await refreshStatus()
            } else {
                let detail = Self.extractErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
                saveError = detail
            }
        } catch {
            saveError = String(localized: "Could not reach local Murmur server.")
        }
    }

    func testConnection() async {
        isTesting = true
        testResult = nil
        defer { isTesting = false }

        let url = apiClient.baseURL.appendingPathComponent("v1/backup/test")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: config.serverPayload())
            let (data, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                testResult = FullBackupActionResult(ok: false, message: String(localized: "Invalid server response."))
                return
            }
            let ok = (200..<300).contains(http.statusCode) && (json["ok"] as? Bool ?? false)
            if ok {
                let freeBytes = (json["disk_free_bytes"] as? NSNumber)?.int64Value
                let freeText = freeBytes.map { Self.formatBytes($0) } ?? ""
                let msg = freeText.isEmpty
                    ? String(localized: "Connected & writable (0700)")
                    : String(localized: "Connected · \(freeText) free")
                testResult = FullBackupActionResult(ok: true, message: msg)
            } else {
                let err = (json["error"] as? String) ?? Self.extractErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
                testResult = FullBackupActionResult(ok: false, message: err)
            }
        } catch {
            testResult = FullBackupActionResult(ok: false, message: error.localizedDescription)
        }
    }

    func runBackupNow() async {
        isRunningNow = true
        runResult = nil
        defer { isRunningNow = false }

        let url = apiClient.baseURL.appendingPathComponent("v1/backup/run")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "wait": true,
                "allow_when_disabled": true,
            ])
            let (data, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                runResult = FullBackupActionResult(ok: false, message: String(localized: "Invalid server response."))
                return
            }
            let ok = (200..<300).contains(http.statusCode) && (json["ok"] as? Bool ?? false)
            if ok {
                let audio = json["audio"] as? [String: Any]
                let uploaded = (audio?["uploaded"] as? NSNumber)?.intValue ?? 0
                let total = (audio?["total_tracked"] as? NSNumber)?.intValue ?? 0
                let snap = json["snapshot"] as? [String: Any]
                let snapID = (snap?["snapshot_id"] as? String) ?? ""
                let msg = String(localized: "Verified · \(uploaded) new audio (\(total) total) · \(snapID)")
                runResult = FullBackupActionResult(ok: true, message: msg)
            } else {
                let err = (json["error"] as? String) ?? Self.extractErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
                runResult = FullBackupActionResult(ok: false, message: err)
            }
            await refreshStatus()
        } catch {
            runResult = FullBackupActionResult(ok: false, message: error.localizedDescription)
        }
    }

    func verifyBackup() async {
        isVerifying = true
        verifyResult = nil
        defer { isVerifying = false }

        let url = apiClient.baseURL.appendingPathComponent("v1/backup/verify")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        do {
            let (data, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                verifyResult = FullBackupActionResult(ok: false, message: String(localized: "Invalid server response."))
                return
            }
            let ok = (200..<300).contains(http.statusCode) && (json["ok"] as? Bool ?? false)
            if ok {
                let audio = json["audio"] as? [String: Any]
                let snap = json["snapshot"] as? [String: Any]
                let aCnt = (audio?["verified_count"] as? NSNumber)?.intValue ?? 0
                let sCnt = (snap?["verified_count"] as? NSNumber)?.intValue ?? 0
                verifyResult = FullBackupActionResult(
                    ok: true,
                    message: String(localized: "SHA-256 & SQLite verified (\(aCnt) audio, \(sCnt) snapshot files)")
                )
            } else {
                let err = (json["error"] as? String) ?? Self.extractErrorMessage(from: data) ?? String(localized: "Verification failed")
                verifyResult = FullBackupActionResult(ok: false, message: err)
            }
            await refreshStatus()
        } catch {
            verifyResult = FullBackupActionResult(ok: false, message: error.localizedDescription)
        }
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func applyServerConfig(_ json: [String: Any]) {
        if let enabled = json["enabled"] as? Bool { config.enabled = enabled }
        if let rawType = json["target_type"] as? String, let tt = FullBackupTargetType(rawValue: rawType) {
            config.targetType = tt
        }
        if let host = json["ssh_host"] as? String { config.sshHost = host }
        if let key = json["ssh_key"] as? String { config.sshKey = key }
        if let port = json["ssh_port"] as? NSNumber {
            config.sshPort = port.stringValue
        } else {
            config.sshPort = ""
        }
        if let rdir = json["remote_dir"] as? String, !rdir.isEmpty { config.remoteDir = rdir }
        if let ldir = json["local_dir"] as? String { config.localDir = ldir }
        if let dev = json["device_id"] as? String { config.deviceID = dev }
        if let mins = (json["interval_minutes"] as? NSNumber)?.intValue { config.intervalMinutes = mins }
        if let incA = json["include_audio"] as? Bool { config.includeAudio = incA }
        if let incH = json["include_history"] as? Bool { config.includeHistory = incH }
        if let incL = json["include_lexicon_and_settings"] as? Bool { config.includeLexiconAndSettings = incL }
        persistLocally()
    }

    private func applyServerStatus(_ json: [String: Any]) {
        var next = FullBackupStatusSnapshot()
        next.enabled = json["enabled"] as? Bool ?? config.enabled
        next.running = json["running"] as? Bool ?? false
        next.initialBackfillCompleted = json["initial_backfill_completed"] as? Bool ?? false
        next.backedUpAudioCount = (json["backed_up_audio_count"] as? NSNumber)?.intValue ?? 0
        next.backedUpAudioBytes = (json["backed_up_audio_bytes"] as? NSNumber)?.int64Value ?? 0
        next.lastSnapshotID = json["last_snapshot_id"] as? String
        next.lastVerifiedAt = json["last_verified_at"] as? String
        next.lastError = json["last_error"] as? String
        if let lastRun = json["last_run"] as? [String: Any] {
            next.lastFinishedAt = lastRun["finished_at"] as? String
            next.diskFreeBytes = (lastRun["disk_free_bytes"] as? NSNumber)?.int64Value
        }
        status = next
    }

    private func persistLocally() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: FullBackupConfig.userDefaultsKey)
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let detail = json["detail"] as? String, !detail.isEmpty { return detail }
        if let error = json["error"] as? String, !error.isEmpty { return error }
        return nil
    }
}
