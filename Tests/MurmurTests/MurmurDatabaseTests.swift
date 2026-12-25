import Foundation
import Testing
@testable import MurmurMac

/// Runs against real SQLite files in a temporary folder.
struct MurmurDatabaseTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var url: URL { folder.appendingPathComponent("murmurs.sqlite") }

    private func murmur(
        _ id: String, _ text: String, clientID: String? = nil, minutes: Double = 0, synced: Bool = true
    ) -> Murmur {
        Murmur(
            id: id, clientID: clientID, ts: Date(timeIntervalSince1970: 1_700_000_000 + minutes * 60), text: text,
            raw: nil, source: "voice", kind: .guess(for: text), app: nil, durationMs: nil, device: "mac",
            synced: synced)
    }

    private func local(_ text: String) -> Murmur {
        murmur("m_local_1", text, clientID: "m_local_1", synced: false)
    }

    @Test func everythingIsStillThereAfterReopeningWithoutAServer() throws {
        try MurmurDatabase(url: url).apply(
            (0..<450).map { murmur("m_\($0)", "thought \($0)", minutes: Double($0)) }, tombstones: [])

        let items = try MurmurDatabase(url: url).visible()
        #expect(items.count == 450)
        #expect(items.first?.id == "m_449")
    }

    @Test func attachedTextSurvivesAnAnswerFromAServerThatDoesNotKnowIt() throws {
        let database = try MurmurDatabase(url: url)
        var spoken = local("look into this error")
        spoken.selection = "TypeError: x is undefined"
        spoken.clipboard = "log.txt"
        try database.apply([spoken], tombstones: [])
        try database.apply([murmur("m_9", "look into this error", clientID: "m_local_1")], tombstones: [])

        let saved = try #require(try database.visible().first)
        #expect(saved.selection == "TypeError: x is undefined")
        #expect(saved.clipboard == "log.txt")
        #expect(MurmurExportConfig.webhookPayload(for: saved)["selection"] as? String == saved.selection)
        #expect(MurmurExportConfig.quotedContext(of: saved)
            == "\n\n> **选中**\n> TypeError: x is undefined\n\n> **剪贴板**\n> log.txt")
    }

    @Test func murmursTheServerNoLongerListsAreKept() throws {
        let database = try MurmurDatabase(url: url)
        try database.apply([murmur("m_1", "one"), murmur("m_2", "two")], tombstones: [])
        try database.apply([], tombstones: [])
        try database.apply([], tombstones: ["m_1"])
        #expect(try database.visible().map(\.id) == ["m_2"])
    }

    @Test func pullKeepsAnEditTheServerHasNotReceived() throws {
        let database = try MurmurDatabase(url: url)
        try database.apply([murmur("m_1", "old")], tombstones: [])
        try database.edit(id: "m_1", text: "edited offline")
        try database.apply([murmur("m_1", "old")], tombstones: [])

        #expect(try database.visible().map(\.text) == ["edited offline"])
        #expect(try database.pending().map(\.change) == [.update])
    }

    @Test func offlineDeleteDoesNotComeBackWithTheNextPull() throws {
        let database = try MurmurDatabase(url: url)
        try database.apply([murmur("m_1", "one")], tombstones: [])
        try database.markDeleted(id: "m_1")
        try database.apply([murmur("m_1", "one")], tombstones: [])
        #expect(try database.visible().isEmpty)

        try database.confirmDelete(id: "m_1")
        #expect(try database.pending().isEmpty)
    }

    @Test func changesMadeDuringAnUploadAreNotLost() throws {
        let database = try MurmurDatabase(url: url)
        let sent = local("first version")
        try database.add(sent)
        try database.edit(id: sent.id, text: "second version")
        try database.confirmCreate(of: sent, as: murmur("m_server", "first version", clientID: sent.id))

        #expect(try database.visible().map(\.text) == ["second version"])
        #expect(try database.pending().map(\.murmur.id) == ["m_server"])

        try database.markDeleted(id: "m_server")
        #expect(try database.pending().map(\.change) == [.delete])
    }

    @Test func deletingDuringAnUploadDeletesTheServerCopy() throws {
        let database = try MurmurDatabase(url: url)
        let sent = local("never mind")
        try database.add(sent)
        try database.markDeleted(id: sent.id)
        try database.confirmCreate(of: sent, as: murmur("m_server", "never mind", clientID: sent.id))

        #expect(try database.visible().isEmpty)
        let pending = try database.pending()
        #expect(pending.map(\.murmur.id) == ["m_server"])
        #expect(pending.map(\.change) == [.delete])
    }

    @Test func lostUploadReplyDoesNotDuplicateTheMurmur() throws {
        let database = try MurmurDatabase(url: url)
        try database.add(local("once"))
        try database.apply([murmur("m_server", "once", clientID: "m_local_1")], tombstones: [])

        #expect(try database.visible().map(\.id) == ["m_server"])
        #expect(try database.pending().isEmpty)
    }

    @Test func journalImportKeepsTheLatestLineAndSkipsBrokenOnes() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var lines = try [local("typed offline"), murmur("m_2", "before"), murmur("m_2", "after")]
            .map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        lines.insert("{broken", at: 1)
        let database = try MurmurDatabase(url: url)
        let journal = folder.appendingPathComponent("murmurs.jsonl")
        try lines.joined(separator: "\n").write(to: journal, atomically: true, encoding: .utf8)

        try database.importJournal(at: journal)
        #expect(Set(try database.visible().map(\.text)) == ["typed offline", "after"])
        #expect(try database.pending().map(\.murmur.text) == ["typed offline"])
    }

    @Test func editPreservesOriginalRawAndRecomputesKind() throws {
        let database = try MurmurDatabase(url: url)
        try database.apply([murmur("m_1", "今天天气不错")], tombstones: [])
        #expect(try database.visible().first?.kind == .note)
        #expect(try database.visible().first?.raw == nil)

        try database.edit(id: "m_1", text: "提醒我明天买牛奶")
        let afterFirstEdit = try #require(try database.visible().first)
        #expect(afterFirstEdit.text == "提醒我明天买牛奶")
        #expect(afterFirstEdit.raw == "今天天气不错")
        #expect(afterFirstEdit.kind == .todo)

        try database.edit(id: "m_1", text: "为什么会这样？")
        let afterSecondEdit = try #require(try database.visible().first)
        #expect(afterSecondEdit.text == "为什么会这样？")
        #expect(afterSecondEdit.raw == "今天天气不错")
        #expect(afterSecondEdit.kind == .question)
    }

    @Test func offlineCreateThenDeletePhysicallyRemovesTheRow() throws {
        let database = try MurmurDatabase(url: url)
        let draft = local("never uploaded")
        try database.add(draft)
        #expect(try database.visible().map(\.id) == [draft.id])

        try database.markDeleted(id: draft.id)
        #expect(try database.visible().isEmpty)
        #expect(try database.pending().isEmpty)
        #expect(try database.row(id: draft.id) == nil)
    }

    @Test func syncSignatureUsesExplicitFieldOrCountsFallback() {
        #expect(MurmurAPIClient.syncSignature(from: ["sync_signature": "sig_123"]) == "sig_123")
        #expect(
            MurmurAPIClient.syncSignature(from: [
                "active_count": 210,
                "deleted_count": 4,
                "max_updated_at": "2026-12-24T12:00:00Z",
            ]) == "210|4|2026-12-24T12:00:00Z"
        )
        #expect(MurmurAPIClient.syncSignature(from: ["total": 210]) == nil)
        #expect(MurmurAPIClient.syncSignature(from: nil) == nil)
    }

    @Test func searchNeedsEveryWordAndIgnoresCaseAndWidth() {
        let item = murmur("m_1", "明天把 Murmur 的引导做完")
        #expect(item.matches("murmur 引导"))
        #expect(item.matches("ＭＵＲＭＵＲ"))
        #expect(!item.matches("murmur 周报"))
    }
}

struct LocalServerAgentTests {
    private func plist(_ content: [String: Any]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).plist")
        try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0).write(to: url)
        return url
    }

    @Test func findsTheServerUnderAnyLabel() throws {
        let direct = try plist([
            "Label": "com.example.asr", "ProgramArguments": ["/x/uvicorn", "server:app", "--port", "8765"],
        ])
        let script = try plist([
            "Label": "app.murmur.server", "ProgramArguments": ["/x/run.sh"],
            "EnvironmentVariables": ["MURMUR_SERVER": "1", "PORT": "8765"],
        ])
        let other = try plist(["Label": "com.example.other", "ProgramArguments": ["/x/tool", "8765"]])

        #expect(LocalServerAgent.agent(at: direct, port: 8765)?.label == "com.example.asr")
        #expect(LocalServerAgent.agent(at: script, port: 8765)?.label == "app.murmur.server")
        #expect(LocalServerAgent.agent(at: direct, port: 9000) == nil)
        #expect(LocalServerAgent.agent(at: other, port: 8765) == nil)
    }

    @Test func readsTheStateLaunchdReports() {
        guard case .running = LocalServerAgent.status(fromPrint: "\tstate = running\n\tlast exit code = 1") else {
            Issue.record("expected running")
            return
        }
        guard case .stopped(78) = LocalServerAgent.status(
            fromPrint: "\tstate = spawn scheduled\n\tlast exit code = 78: EX_CONFIG")
        else {
            Issue.record("expected exit code 78")
            return
        }
    }
}
