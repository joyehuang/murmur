import Carbon.HIToolbox
import Foundation
import SwiftData
import XCTest
@testable import MurmurMac

final class QuickHistoryTests: XCTestCase {
    private func makeMurmur(
        id: String,
        ts: Date,
        text: String,
        raw: String? = nil,
        kind: MurmurKind = .idea,
        utteranceID: String? = nil,
        app: String? = nil
    ) -> Murmur {
        Murmur(
            id: id,
            clientID: id,
            ts: ts,
            text: text,
            raw: raw,
            source: "voice",
            kind: kind,
            app: app,
            durationMs: 3000,
            device: "mac",
            synced: true,
            utteranceID: utteranceID
        )
    }

    func testMergeDeduplicatesByUtteranceIDAndSortsNewestFirst() {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let t1 = QuickHistoryTranscriptionRecord(
            index: 0,
            id: UUID(),
            timestamp: base.addingTimeInterval(300),
            utteranceID: "utt-shared-1",
            text: "Deploy the polish timeout fix",
            enhancedText: nil,
            rawText: nil
        )
        let t2 = QuickHistoryTranscriptionRecord(
            index: 1,
            id: UUID(),
            timestamp: base.addingTimeInterval(100),
            utteranceID: "utt-dictation-only",
            text: "Dictation only entry",
            enhancedText: nil,
            rawText: nil
        )

        let mShared = makeMurmur(
            id: "m-1",
            ts: base.addingTimeInterval(301),
            text: "Deploy the polish timeout fix",
            kind: .todo,
            utteranceID: "utt-shared-1"
        )
        let mStandalone = makeMurmur(
            id: "m-2",
            ts: base.addingTimeInterval(200),
            text: "Standalone murmur idea about quick search",
            kind: .idea,
            utteranceID: "utt-murmur-only"
        )
        let mDupOfShared = makeMurmur(
            id: "m-dup",
            ts: base.addingTimeInterval(299),
            text: "Duplicate murmur with same utterance id",
            kind: .note,
            utteranceID: "utt-shared-1"
        )

        let entries = QuickHistoryMerger.mergeIndices(
            transcriptions: [t1, t2],
            murmurs: [mShared, mStandalone, mDupOfShared]
        )

        XCTAssertEqual(
            entries,
            [
                .transcription(index: 0, murmurIndex: 0),
                .murmur(index: 1),
                .transcription(index: 1, murmurIndex: nil),
            ]
        )
    }

    func testMergeDeduplicatesLegacyLocalTranscriptionWithoutRemoteID() {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let legacyTranscription = QuickHistoryTranscriptionRecord(
            index: 0,
            id: UUID(),
            timestamp: base,
            utteranceID: nil,
            text: "Remember to check the launch agent",
            enhancedText: nil,
            rawText: nil
        )
        let nearbyMurmur = makeMurmur(
            id: "m-near",
            ts: base.addingTimeInterval(4),
            text: "Remember to check the launch agent",
            utteranceID: "utt-legacy-1"
        )
        let distantSameTextMurmur = makeMurmur(
            id: "m-far",
            ts: base.addingTimeInterval(600),
            text: "Remember to check the launch agent",
            utteranceID: "utt-legacy-2"
        )

        let entries = QuickHistoryMerger.mergeIndices(
            transcriptions: [legacyTranscription],
            murmurs: [nearbyMurmur, distantSameTextMurmur]
        )

        XCTAssertEqual(
            entries,
            [
                .murmur(index: 1),
                .transcription(index: 0, murmurIndex: 0),
            ]
        )
    }

    func testMergeSearchesBothDictationsAndMurmursWithMultiWordQuery() {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let t1 = QuickHistoryTranscriptionRecord(
            index: 0,
            id: UUID(),
            timestamp: base.addingTimeInterval(200),
            utteranceID: "u-1",
            text: "DeepSeek timeout fallback to raw transcript",
            enhancedText: nil,
            rawText: nil
        )
        let m1 = makeMurmur(
            id: "m-1",
            ts: base.addingTimeInterval(150),
            text: "Switch Murmur into menu bar only mode",
            kind: .todo,
            utteranceID: "u-2",
            app: "Ghostty"
        )

        let dictationHit = QuickHistoryMerger.mergeIndices(
            transcriptions: [t1],
            murmurs: [m1],
            query: "timeout raw"
        )
        XCTAssertEqual(dictationHit, [.transcription(index: 0, murmurIndex: nil)])

        let murmurHit = QuickHistoryMerger.mergeIndices(
            transcriptions: [t1],
            murmurs: [m1],
            query: "menu bar"
        )
        XCTAssertEqual(murmurHit, [.murmur(index: 0)])

        let murmurTagHit = QuickHistoryMerger.mergeIndices(
            transcriptions: [t1],
            murmurs: [m1],
            query: "待办 Ghostty"
        )
        XCTAssertEqual(murmurTagHit, [.murmur(index: 0)])
    }

    @MainActor
    func testQuickHistoryViewModelPaginatesBeyond30AndSearchesAllHistory() throws {
        let schema = Schema([Transcription.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        let context = container.mainContext

        let base = Date(timeIntervalSince1970: 1_750_000_000)
        for i in 0..<85 {
            let t = Transcription(
                text: i == 80 ? "needle-deep-in-history-row-80" : "dictation entry number \(i)",
                duration: 2.0,
                transcriptionStatus: .completed
            )
            t.timestamp = base.addingTimeInterval(TimeInterval(1000 - i * 10))
            t.remoteID = "utt-\(i)"
            context.insert(t)
        }
        try context.save()

        let murmurs: [Murmur] = [
            // Shares utterance_id with dictation #2 -> must deduplicate.
            makeMurmur(
                id: "m-dup-2",
                ts: base.addingTimeInterval(1000 - 20),
                text: "dictation entry number 2",
                utteranceID: "utt-2"
            ),
            // Standalone murmur older than item 30.
            makeMurmur(
                id: "m-old",
                ts: base.addingTimeInterval(1000 - 655),
                text: "needle-murmur-deep-note",
                utteranceID: "utt-standalone-old"
            ),
        ]

        let vm = QuickHistoryViewModel(modelContext: context, murmurProvider: { murmurs })

        // First page shows 50 items (already past the old 30-item cap) and signals more remain.
        XCTAssertEqual(vm.items.count, 50)
        XCTAssertTrue(vm.hasMore)

        // Loading the next page reaches all 86 unique items (85 dictations + 1 standalone murmur).
        vm.loadMore()
        XCTAssertEqual(vm.items.count, 86)
        XCTAssertFalse(vm.hasMore)

        // Searching finds row #80 (well past old 30 limit) and standalone murmur immediately on paste flush.
        vm.searchText = "needle-deep-in-history-row-80"
        let pastedDictation = vm.itemForPaste()
        XCTAssertEqual(pastedDictation?.pasteText, "needle-deep-in-history-row-80")

        vm.searchText = "needle-murmur-deep-note"
        let pastedMurmur = vm.itemForPaste()
        XCTAssertEqual(pastedMurmur?.pasteText, "needle-murmur-deep-note")
    }

    func testOpenQuickHistoryDefaultShortcutAndValidation() {
        let savedData = UserDefaults.standard.data(forKey: ShortcutAction.openQuickHistory.userDefaultsKey)
        let savedCleared = UserDefaults.standard.object(forKey: "\(ShortcutAction.openQuickHistory.userDefaultsKey)_cleared")
        defer {
            if let savedData {
                UserDefaults.standard.set(savedData, forKey: ShortcutAction.openQuickHistory.userDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ShortcutAction.openQuickHistory.userDefaultsKey)
            }
            if let savedCleared {
                UserDefaults.standard.set(savedCleared, forKey: "\(ShortcutAction.openQuickHistory.userDefaultsKey)_cleared")
            } else {
                UserDefaults.standard.removeObject(forKey: "\(ShortcutAction.openQuickHistory.userDefaultsKey)_cleared")
            }
        }

        ShortcutStore.removeShortcutStorage(for: .openQuickHistory)

        let expected = Shortcut.key(keyCode: UInt16(kVK_ANSI_H), modifierFlags: [.control, .option])
        XCTAssertEqual(ShortcutStore.shortcut(for: .openQuickHistory), expected)
        XCTAssertNil(ShortcutValidator.validationError(for: expected, action: .openQuickHistory))

        // Explicitly clearing suppresses the default.
        ShortcutStore.setShortcut(nil, for: .openQuickHistory)
        XCTAssertNil(ShortcutStore.shortcut(for: .openQuickHistory))

        // Removing storage restores the default.
        ShortcutStore.removeShortcutStorage(for: .openQuickHistory)
        XCTAssertEqual(ShortcutStore.shortcut(for: .openQuickHistory), expected)
    }

    func testMurmurAPIClientDecodesUtteranceID() {
        let payload: [String: Any] = [
            "id": "m_123",
            "ts": "2026-12-29T10:00:00+11:00",
            "polished_text": "hello world",
            "source": "voice",
            "utterance_id": "u_20261229_abc",
        ]
        let decoded = MurmurAPIClient.decode(payload)
        XCTAssertEqual(decoded?.utteranceID, "u_20261229_abc")
    }

    func testLauncherCommandSearchMatchesChineseAndEnglishAndHidesWhenEmpty() {
        XCTAssertTrue(MurmurLauncherCommand.matching("").isEmpty)
        XCTAssertTrue(MurmurLauncherCommand.matching("   ").isEmpty)
        XCTAssertTrue(MurmurLauncherCommand.matching("无关的历史关键词xyz").isEmpty)

        // Explicit command browser via '>' or '/' lists all commands.
        XCTAssertEqual(MurmurLauncherCommand.matching(">").count, MurmurLauncherCommand.all.count)
        XCTAssertEqual(MurmurLauncherCommand.matching("/").count, MurmurLauncherCommand.all.count)

        let murmurCmds = MurmurLauncherCommand.matching("记碎碎念").map(\.id)
        XCTAssertTrue(murmurCmds.contains(.addMurmur))
        XCTAssertTrue(murmurCmds.contains(.recordMurmur))

        let dictCmds = MurmurLauncherCommand.matching("加词典").map(\.id)
        XCTAssertTrue(dictCmds.contains(.quickAddDictionary))

        let settingsCmds = MurmurLauncherCommand.matching("设置").map(\.id)
        XCTAssertTrue(settingsCmds.contains(.openSettings))

        let englishSettings = MurmurLauncherCommand.matching(">settings").map(\.id)
        XCTAssertEqual(englishSettings.first, .openSettings)
    }
}
