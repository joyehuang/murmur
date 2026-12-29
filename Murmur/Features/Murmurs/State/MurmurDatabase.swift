import Foundation
import SQLite3

/// Every murmur on this Mac, in `murmurs.sqlite`. The page reads only from here, so it is complete offline.
///
/// `change` marks what the server has not heard about yet. Pulling from the server never overwrites or
/// removes such a row, and a murmur the server does not list is kept: only an explicit tombstone removes it.
final class MurmurDatabase: @unchecked Sendable {
    enum Change: String, Sendable {
        case none
        case create
        case update
        case delete
    }

    struct Row: Equatable, Sendable {
        var murmur: Murmur
        var change: Change
    }

    struct DatabaseError: Error, CustomStringConvertible, Sendable {
        let description: String
    }

    private var handle: OpaquePointer?
    private let queue = DispatchQueue(label: "app.murmur.murmurs.database", qos: .userInitiated)
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            let error = lastError("open")
            sqlite3_close_v2(handle)
            throw error
        }
        sqlite3_busy_timeout(handle, 3000)
        try run("PRAGMA journal_mode = WAL")
        try run(
            """
            CREATE TABLE IF NOT EXISTS murmurs (
                id TEXT PRIMARY KEY,
                client_id TEXT,
                ts REAL NOT NULL,
                change TEXT NOT NULL,
                json TEXT NOT NULL
            )
            """)
        try run("CREATE INDEX IF NOT EXISTS murmurs_client_id ON murmurs(client_id)")
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    /// Opens the database and runs any one-time journal import off the caller's actor.
    static func open(url: URL, importJournalURL: URL? = nil) async throws -> MurmurDatabase {
        try await Task.detached(priority: .userInitiated) {
            let database = try MurmurDatabase(url: url)
            if let importJournalURL, try database.needsJournalImport {
                try database.importJournal(at: importJournalURL)
                try database.markJournalImported()
            }
            return database
        }.value
    }

    /// Runs a SQLite operation on the database's serial background queue.
    func perform<T: Sendable>(_ work: @escaping @Sendable (MurmurDatabase) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work(self))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Reading

    /// Newest first, without rows waiting to be deleted.
    func visible() throws -> [Murmur] {
        try rows("WHERE change != 'delete' ORDER BY ts DESC").map(\.murmur)
    }

    /// Oldest first, the order in which the server should hear about them.
    func pending() throws -> [Row] {
        try rows("WHERE change != 'none' ORDER BY ts ASC")
    }

    func row(id: String) throws -> Row? {
        try rows("WHERE id = ?1 OR client_id = ?1 LIMIT 1", [id]).first
    }

    // MARK: - Changes made on this Mac

    func add(_ murmur: Murmur) throws {
        try save(murmur, change: .create)
    }

    /// Returns false if the murmur is gone.
    @discardableResult
    func edit(id: String, text: String) throws -> Bool {
        guard var row = try row(id: id), row.change != .delete else { return false }
        if row.murmur.raw == nil, row.murmur.text != text {
            row.murmur.raw = row.murmur.text
        }
        row.murmur.text = text
        row.murmur.kind = MurmurKind.guess(for: text)
        row.murmur.synced = false
        try save(row.murmur, change: row.change == .create ? .create : .update)
        return true
    }

    /// Removes unsynced local-only rows outright; synced rows stay hidden until the server confirms deletion.
    func markDeleted(id: String) throws {
        guard let row = try row(id: id) else { return }
        if row.change == .create {
            try remove(id: row.murmur.id)
            return
        }
        try save(row.murmur, change: .delete)
    }

    // MARK: - Answers from the server

    /// The server stored `local` as `remote`. Edits and deletes made while the upload ran stay pending.
    func confirmCreate(of local: Murmur, as remote: Murmur) throws {
        try transaction {
            var merged = Self.merge(remote, into: local)
            guard let current = try row(id: local.id) else {
                // Local `.create` row was deleted while upload was in flight; queue server deletion unless already reconciled.
                guard try row(id: remote.id) == nil else { return }
                merged.synced = false
                try save(merged, change: .delete)
                return
            }
            var change = Change.none
            if current.change == .delete {
                change = .delete
            } else if current.murmur.text != local.text {
                merged.raw = current.murmur.raw ?? merged.raw
                merged.text = current.murmur.text
                merged.kind = current.murmur.kind
                change = .update
            }
            merged.synced = change == .none
            try remove(id: local.id)
            try save(merged, change: change)
        }
    }

    func confirmUpdate(of sent: Murmur) throws {
        guard var current = try row(id: sent.id), current.change == .update, current.murmur.text == sent.text else {
            return
        }
        current.murmur.synced = true
        try save(current.murmur, change: .none)
    }

    func confirmDelete(id: String) throws {
        try run("DELETE FROM murmurs WHERE id = ? AND change = 'delete'", [id])
    }

    /// Applies one page of the server's list. Returns whether anything changed.
    @discardableResult
    func apply(_ items: [Murmur], tombstones: [String]) throws -> Bool {
        var didChange = false
        try transaction {
            for item in items {
                let existing = try row(id: item.id) ?? item.clientID.flatMap { try row(id: $0) }
                guard let existing else {
                    try save(item, change: .none)
                    didChange = true
                    continue
                }
                // A pending create that the server already has: the reply to its upload was lost.
                if existing.change == .create {
                    try confirmCreateInTransaction(existing.murmur, as: item)
                    didChange = true
                    continue
                }
                guard existing.change == .none else { continue }
                let merged = Self.merge(item, into: existing.murmur)
                guard merged != existing.murmur else { continue }
                if existing.murmur.id != merged.id { try remove(id: existing.murmur.id) }
                try save(merged, change: .none)
                didChange = true
            }
            for id in tombstones {
                try run("DELETE FROM murmurs WHERE id = ? AND change IN ('none', 'delete')", [id])
                if sqlite3_changes(handle) > 0 { didChange = true }
            }
        }
        return didChange
    }

    private func confirmCreateInTransaction(_ local: Murmur, as remote: Murmur) throws {
        var merged = Self.merge(remote, into: local)
        let change: Change = merged.text == local.text ? .none : .update
        if change == .update {
            merged.raw = local.raw ?? merged.raw
            merged.kind = local.kind
        }
        merged.text = local.text
        merged.synced = change == .none
        try remove(id: local.id)
        try save(merged, change: change)
    }

    /// The server's version, keeping what only this Mac knows.
    private static func merge(_ remote: Murmur, into local: Murmur) -> Murmur {
        var merged = remote
        merged.raw = remote.raw ?? local.raw
        merged.app = remote.app ?? local.app
        merged.durationMs = remote.durationMs ?? local.durationMs
        merged.clientID = remote.clientID ?? local.clientID
        merged.selection = remote.selection ?? local.selection
        merged.clipboard = remote.clipboard ?? local.clipboard
        merged.utteranceID = remote.utteranceID ?? local.utteranceID
        merged.synced = true
        return merged
    }

    // MARK: - Import

    /// Moves entries from the older `murmurs.jsonl` in once. The last line of an id wins; unreadable lines are skipped.
    func importJournal(at url: URL) throws {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        let journalDecoder = JSONDecoder()
        journalDecoder.dateDecodingStrategy = .iso8601
        var latest: [String: Murmur] = [:]
        for line in content.split(separator: "\n") {
            if let murmur = try? journalDecoder.decode(Murmur.self, from: Data(line.utf8)) {
                latest[murmur.id] = murmur
            }
        }
        try transaction {
            for murmur in latest.values where try row(id: murmur.id) == nil {
                try save(murmur, change: murmur.synced ? .none : .create)
            }
        }
    }

    var needsJournalImport: Bool {
        get throws { try scalar("PRAGMA user_version") < 1 }
    }

    func markJournalImported() throws {
        try run("PRAGMA user_version = 1")
    }

    // MARK: - SQLite

    private func save(_ murmur: Murmur, change: Change) throws {
        let json = String(decoding: try encoder.encode(murmur), as: UTF8.self)
        try run(
            "INSERT OR REPLACE INTO murmurs (id, client_id, ts, change, json) VALUES (?, ?, ?, ?, ?)",
            [murmur.id, murmur.clientID, murmur.ts.timeIntervalSince1970, change.rawValue, json])
    }

    private func remove(id: String) throws {
        try run("DELETE FROM murmurs WHERE id = ?", [id])
    }

    private func rows(_ clause: String, _ values: [Any?] = []) throws -> [Row] {
        let statement = try prepare("SELECT json, change FROM murmurs \(clause)", values)
        defer { sqlite3_finalize(statement) }
        var result: [Row] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let json = sqlite3_column_text(statement, 0), let change = sqlite3_column_text(statement, 1),
                    let murmur = try? decoder.decode(Murmur.self, from: Data(String(cString: json).utf8))
                else { continue }
                result.append(Row(murmur: murmur, change: Change(rawValue: String(cString: change)) ?? .none))
            case SQLITE_DONE:
                return result
            default:
                throw lastError("read")
            }
        }
    }

    private func scalar(_ sql: String) throws -> Int {
        let statement = try prepare(sql, [])
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int(statement, 0)) : 0
    }

    private func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func run(_ sql: String, _ values: [Any?] = []) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW { result = sqlite3_step(statement) }
        guard result == SQLITE_DONE else { throw lastError(sql) }
    }

    private func prepare(_ sql: String, _ values: [Any?]) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(sql) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case let text as String: sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case let number as Double: sqlite3_bind_double(statement, position, number)
            default: sqlite3_bind_null(statement, position)
            }
        }
        return statement
    }

    private func lastError(_ context: String) -> DatabaseError {
        DatabaseError(description: "\(context): \(handle.map { String(cString: sqlite3_errmsg($0)) } ?? "no database")")
    }
}
