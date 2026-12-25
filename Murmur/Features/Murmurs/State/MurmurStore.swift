import Combine
import Foundation
import os

/// The murmur stream. This Mac's database is the source for everything on screen; the local server is an
/// optional copy that also adds the murmurs it picked out of dictation or received from the iPhone.
@MainActor
final class MurmurStore: ObservableObject {
    static let shared = MurmurStore()

    @Published private(set) var items: [Murmur] = []
    @Published private(set) var stats = MurmurStats()
    @Published private(set) var isRefreshing = false
    /// Set when murmurs cannot be written on this Mac, the one failure that can lose them.
    @Published private(set) var storageError: String?

    private let logger = Logger(subsystem: "app.murmur", category: "Murmurs")
    private let client = MurmurAPIClient()
    private var database: MurmurDatabase?
    private var databaseTask: Task<MurmurDatabase?, Never>?
    private var lastMutationTask: Task<Void, Never>?
    private var isSyncing = false
    private var needsAnotherSync = false
    /// The server's row count and snapshot marker at the last complete pull.
    private var lastCompleteTotal: Int?
    private var lastCompleteSignature: String?
    private var lastCompletePullAt: Date?
    /// Rows rejected with a deterministic 4xx stay skipped until edited or a full refresh is forced.
    private var skippedPushIDs: Set<String> = []
    private var retryTask: Task<Void, Never>?
    private var retryBackoffStep = 0
    private var wasServerOnline = false
    private var cancellables = Set<AnyCancellable>()

    private static let retryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(60)]
    private static let fullPullFallbackInterval: TimeInterval = 300

    private init() {
        let dbURL = Self.directory.appendingPathComponent("murmurs.sqlite")
        let journalURL = Self.directory.appendingPathComponent("murmurs.jsonl")
        let openTask = Task<MurmurDatabase?, Never> { [weak self] in
            do {
                let db = try await MurmurDatabase.open(url: dbURL, importJournalURL: journalURL)
                guard let self else { return db }
                self.database = db
                self.storageError = nil
                if self.items.isEmpty {
                    await self.publish(from: db)
                }
                return db
            } catch {
                self?.report(error)
                return nil
            }
        }
        databaseTask = openTask
        lastMutationTask = Task { _ = await openTask.value }

        LocalServerMonitor.shared.$state
            .removeDuplicates()
            .sink { [weak self] newState in
                guard let self else { return }
                let isOnline: Bool
                if case .online = newState { isOnline = true } else { isOnline = false }
                let wasOnline = self.wasServerOnline
                self.wasServerOnline = isOnline
                if isOnline, !wasOnline {
                    self.resetBackoff()
                    Task { await self.sync() }
                }
            }
            .store(in: &cancellables)
    }

    static var directory: URL {
        AppDirectories.data.appendingPathComponent("Murmurs", isDirectory: true)
    }

    private func readyDatabase() async -> MurmurDatabase? {
        if let database { return database }
        return await databaseTask?.value
    }

    // MARK: - Changes

    /// Records a murmur immediately in memory and persists it off the main thread; the server syncs afterwards.
    @discardableResult
    func add(
        text: String, raw: String? = nil, source: String, app: String? = nil, durationMs: Int? = nil,
        attachment: SpeechAttachment = SpeechAttachment(), at date: Date = Date()
    ) -> Murmur? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard database != nil || databaseTask != nil else { return nil }

        let id = "m_local_" + UUID().uuidString.lowercased()
        let murmur = Murmur(
            id: id,
            clientID: id,
            ts: date,
            text: trimmed,
            raw: raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            source: source,
            kind: MurmurKind.guess(for: trimmed),
            app: app,
            durationMs: durationMs,
            device: "mac",
            synced: false,
            selection: attachment.selection,
            clipboard: attachment.clipboard
        )
        applyOptimistic { current in
            current.append(murmur)
            current.sort { $0.ts > $1.ts }
        }
        resetBackoff()
        enqueueMutation { try $0.add(murmur) }
        Task { await MurmurExportService.shared.exportNewMurmurLocallyIfNeeded(murmur) }
        return murmur
    }

    func edit(_ murmur: Murmur, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != murmur.text else { return }
        skippedPushIDs.remove(murmur.id)
        if let clientID = murmur.clientID { skippedPushIDs.remove(clientID) }
        resetBackoff()
        applyOptimistic { current in
            guard let index = current.firstIndex(where: { $0.id == murmur.id }) else { return }
            if current[index].raw == nil {
                current[index].raw = current[index].text
            }
            current[index].text = trimmed
            current[index].kind = MurmurKind.guess(for: trimmed)
            current[index].synced = false
        }
        let id = murmur.id
        enqueueMutation { _ = try $0.edit(id: id, text: trimmed) }
    }

    func delete(_ murmur: Murmur) {
        skippedPushIDs.remove(murmur.id)
        if let clientID = murmur.clientID { skippedPushIDs.remove(clientID) }
        resetBackoff()
        applyOptimistic { current in
            current.removeAll { $0.id == murmur.id }
        }
        let id = murmur.id
        enqueueMutation { try $0.markDeleted(id: id) }
    }

    private func applyOptimistic(_ transform: (inout [Murmur]) -> Void) {
        var updated = items
        transform(&updated)
        if updated != items { items = updated }
        let computed = MurmurStats.compute(from: updated)
        if computed != stats { stats = computed }
    }

    private func enqueueMutation(_ work: @escaping @Sendable (MurmurDatabase) throws -> Void) {
        let previous = lastMutationTask
        lastMutationTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            guard let database = await self.readyDatabase() else { return }
            do {
                try await database.perform(work)
                self.storageError = nil
            } catch {
                self.report(error)
                await self.publish(from: database)
                return
            }
            await self.publish(from: database)
            await self.sync()
        }
    }

    // MARK: - Sync

    /// `complete` reads every page again and retries previously refused rows.
    func refresh(complete: Bool = false) async {
        if complete {
            lastCompleteTotal = nil
            lastCompleteSignature = nil
            lastCompletePullAt = nil
            skippedPushIDs.removeAll()
        }
        resetBackoff()
        isRefreshing = true
        await sync()
        isRefreshing = false
    }

    private func sync() async {
        guard let database = await readyDatabase() else { return }
        guard !isSyncing else {
            needsAnotherSync = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        repeat {
            needsAnotherSync = false
            var syncFailed = false
            do {
                try await push(database)
                try await pull(database)
                LocalServerMonitor.shared.reportSuccess()
            } catch let error as MurmurDatabase.DatabaseError {
                report(error)
                syncFailed = true
            } catch {
                logger.notice("Murmur sync deferred: \(String(describing: error), privacy: .public)")
                LocalServerMonitor.shared.reportFailure(error)
                syncFailed = true
            }
            await publish(from: database)
            await updateBackoff(for: database, failed: syncFailed)
        } while needsAnotherSync
    }

    private func push(_ database: MurmurDatabase) async throws {
        let pendingRows = try await database.perform { try $0.pending() }
        for row in pendingRows {
            let id = row.murmur.id
            if skippedPushIDs.contains(id) { continue }
            do {
                try await push(row, to: database)
                skippedPushIDs.remove(id)
            } catch MurmurAPIClient.ClientError.badStatus(let status)
                where (400..<500).contains(status) && status != 408 && status != 429
            {
                // Deterministic 4xx: skip until edited or a full refresh is forced so polling does not spam errors.
                skippedPushIDs.insert(id)
                logger.error("Server refused murmur \(id, privacy: .public): HTTP \(status, privacy: .public)")
            }
        }
    }

    private func push(_ row: MurmurDatabase.Row, to database: MurmurDatabase) async throws {
        let murmur = row.murmur
        switch row.change {
        case .create:
            let created = try await client.create(murmur)
            try await database.perform { try $0.confirmCreate(of: murmur, as: created) }
        case .update:
            try await client.update(id: murmur.id, text: murmur.text)
            try await database.perform { try $0.confirmUpdate(of: murmur) }
        case .delete:
            try await client.delete(id: murmur.id)
            try await database.perform { try $0.confirmDelete(id: murmur.id) }
        case .none:
            break
        }
    }

    private func pull(_ database: MurmurDatabase) async throws {
        var offset = 0
        var firstPageSignature: String?
        while true {
            let page = try await client.page(offset: offset)
            try await database.perform { _ = try $0.apply(page.items, tombstones: page.deletedIDs) }
            if offset == 0 {
                firstPageSignature = page.syncSignature
                if let signature = page.syncSignature {
                    if signature == lastCompleteSignature { return }
                } else if page.total == lastCompleteTotal,
                    let lastFull = lastCompletePullAt,
                    Date().timeIntervalSince(lastFull) < Self.fullPullFallbackInterval
                {
                    return
                }
            }
            offset += page.count
            guard page.hasMore, page.count > 0 else {
                lastCompleteTotal = page.total
                lastCompleteSignature = firstPageSignature
                lastCompletePullAt = Date()
                return
            }
        }
    }

    private func resetBackoff() {
        retryTask?.cancel()
        retryTask = nil
        retryBackoffStep = 0
    }

    private func updateBackoff(for database: MurmurDatabase, failed: Bool) async {
        let retryablePendingCount: Int
        do {
            let skipped = skippedPushIDs
            retryablePendingCount = try await database.perform { db in
                try db.pending().count { !skipped.contains($0.murmur.id) }
            }
        } catch {
            return
        }

        guard retryablePendingCount > 0 else {
            resetBackoff()
            return
        }
        guard failed else {
            retryBackoffStep = 0
            return
        }
        guard retryBackoffStep < Self.retryDelays.count else {
            retryTask?.cancel()
            retryTask = nil
            return
        }

        let delay = Self.retryDelays[retryBackoffStep]
        retryBackoffStep += 1
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    private func publish(from database: MurmurDatabase) async {
        do {
            let current = try await database.perform { try $0.visible() }
            if current != items { items = current }
            let computed = MurmurStats.compute(from: current)
            if computed != stats { stats = computed }
        } catch {
            report(error)
        }
    }

    private func report(_ error: Error) {
        logger.error("Murmur storage failed: \(String(describing: error), privacy: .public)")
        storageError = String(describing: error)
    }
}
