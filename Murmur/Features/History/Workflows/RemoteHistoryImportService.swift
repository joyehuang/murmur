import Foundation
import OSLog
import SwiftData

/// Brings recordings made on the iPhone into History.
///
/// The iPhone Shortcut posts to the always-on server; this Mac's local backend (`127.0.0.1:8765`) mirrors
/// those captures under their original ids and serves them at `GET /v1/sync/utterances`. Each one
/// becomes a `Transcription` with `sourceDevice = "iphone"` and `remoteID` = the backend id.
/// Ids already imported are remembered, so a re-import never duplicates and deleting an imported
/// row in History keeps it deleted. Local Mac recordings are never touched.
@MainActor
final class RemoteHistoryImportService {
    static let shared = RemoteHistoryImportService()

    private let logger = Logger(subsystem: "app.murmur", category: "RemoteHistoryImport")
    private static let seenIDsKey = "RemoteHistoryImportSeenIDs"
    private static let maxSeenIDs = 5000
    private static let interval: TimeInterval = 60

    private var modelContext: ModelContext?
    private var timer: Timer?
    private var isImporting = false

    private init() {}

    func start(modelContext: ModelContext) {
        guard self.modelContext == nil else { return }
        self.modelContext = modelContext
        Task { await importNow() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { _ in
            Task { @MainActor in
                await RemoteHistoryImportService.shared.importNow()
            }
        }
    }

    /// Fetches and inserts new iPhone recordings; returns how many were added.
    @discardableResult
    func importNow() async -> Int {
        guard let modelContext, !isImporting else { return 0 }
        isImporting = true
        defer { isImporting = false }

        let items: [[String: Any]]
        do {
            items = try await fetchPhoneUtterances()
        } catch {
            // The backend may simply not be running; try again on the next tick.
            logger.debug("iPhone history fetch skipped: \(error.localizedDescription, privacy: .public)")
            return 0
        }
        guard !items.isEmpty else { return 0 }

        var seen = Set(UserDefaults.standard.stringArray(forKey: Self.seenIDsKey) ?? [])
        // Rows imported before the seen-list existed (or by another path) also count as seen.
        if let existing = try? modelContext.fetch(
            FetchDescriptor<Transcription>(predicate: #Predicate { $0.remoteID != nil })
        ) {
            seen.formUnion(existing.compactMap(\.remoteID))
        }

        var inserted = 0
        var newlySeen: [String] = []
        for item in items {
            guard let id = item["id"] as? String, !id.isEmpty, !seen.contains(id) else { continue }
            seen.insert(id)
            newlySeen.append(id)
            guard let transcription = Self.makeTranscription(from: item, id: id) else { continue }
            modelContext.insert(transcription)
            inserted += 1
        }

        if inserted > 0 {
            do {
                try modelContext.save()
            } catch {
                logger.error("Saving imported iPhone recordings failed: \(error.localizedDescription, privacy: .public)")
                modelContext.rollback()
                return 0
            }
        }
        if !newlySeen.isEmpty {
            var stored = UserDefaults.standard.stringArray(forKey: Self.seenIDsKey) ?? []
            stored.append(contentsOf: newlySeen)
            if stored.count > Self.maxSeenIDs { stored.removeFirst(stored.count - Self.maxSeenIDs) }
            UserDefaults.standard.set(stored, forKey: Self.seenIDsKey)
        }
        if inserted > 0 {
            logger.info("Imported \(inserted) iPhone recording(s) into History")
            NotificationCenter.default.post(name: .remoteTranscriptionsImported, object: nil)
        }
        return inserted
    }

    private func fetchPhoneUtterances() async throws -> [[String: Any]] {
        let base = MurmurAPIClient().baseURL
        var components = URLComponents(
            url: base.appendingPathComponent("v1/sync/utterances"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "source_device", value: SourceDevice.iphone.rawValue),
            URLQueryItem(name: "limit", value: "300"),
        ]
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 10
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: components.url!)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let json = try JSONSerialization.jsonObject(with: data)
        return MurmurAPIClient.items(in: json)
    }

    private static func makeTranscription(from item: [String: Any], id: String) -> Transcription? {
        func string(_ key: String) -> String? {
            guard let value = item[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func number(_ key: String) -> Double? {
            (item[key] as? NSNumber)?.doubleValue ?? (item[key] as? String).flatMap(Double.init)
        }

        guard let text = string("user_edited_text") ?? string("polished_text") ?? string("raw_verbatim") else {
            return nil
        }
        let transcription = Transcription(
            text: text,
            rawText: string("raw_verbatim"),
            duration: (number("audio_ms") ?? 0) / 1000,
            transcriptionModelName: "Cohere Transcribe 2.0",
            transcriptionDuration: number("asr_ms").map { $0 / 1000 },
            transcriptionStatus: .completed
        )
        transcription.timestamp = string("ts").flatMap(MurmurAPIClient.parseDate) ?? Date()
        transcription.sourceDevice = SourceDevice(serverValue: string("source_device") ?? "iphone").rawValue
        transcription.remoteID = id
        transcription.serverASRMs = number("asr_ms")
        transcription.serverPolishMs = number("polish_ms")
        transcription.serverPolishMode = string("polish_error") != nil ? ServerPolish.failed : string("polish_mode")
        return transcription
    }
}
