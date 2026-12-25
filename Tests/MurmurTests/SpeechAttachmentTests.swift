import AppKit
import Testing
@testable import MurmurMac

@MainActor
struct SpeechAttachmentTests {
    @Test func onlyACopyWithinThreeSecondsCounts() {
        var clock = CopyClock(changeCount: 7)
        #expect(!clock.hasRecentCopy(now: 100)) // age unknown at launch
        let looks = [clock.look(at: 8, now: 100), clock.look(at: 8, now: 101)]
        #expect(looks == [true, false])
        #expect(clock.hasRecentCopy(now: 103))
        #expect(!clock.hasRecentCopy(now: 103.1))
        _ = clock.look(at: 9, now: 110)
        clock.ignoreChange(to: 10) // the earlier contents put back after a paste
        let isNew = clock.look(at: 10, now: 111)
        #expect(!isNew)
        #expect(!clock.hasRecentCopy(now: 111))
    }

    @Test func passwordsAndMurmursOwnTextAreNotRead() {
        let board = NSPasteboard(name: NSPasteboard.Name("murmur-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        func copy(_ marks: [NSPasteboard.PasteboardType: String]) -> String? {
            board.clearContents()
            board.setString("secret", forType: .string)
            for (type, value) in marks { board.setString(value, forType: type) }
            return SpeechAttachment.copiedText(on: board, ownBundleID: "me")
        }
        #expect(copy([:]) == "secret")
        #expect(copy([ClipboardManager.sourceType: "com.apple.Safari"]) == "secret")
        #expect(copy([ClipboardManager.concealedType: ""]) == nil)
        #expect(copy([ClipboardManager.transientType: ""]) == nil)
        #expect(copy([ClipboardManager.sourceType: "me"]) == nil)
    }

    @Test func attachmentIsBoundedAndNotRepeated() {
        let long = String(repeating: "字", count: 9_000)
        #expect(SpeechAttachment(selection: long).selection?.count == SpeechAttachment.characterLimit)
        #expect(SpeechAttachment(selection: " ERR_42\n", clipboard: "ERR_42") == SpeechAttachment(selection: "ERR_42"))
        #expect(SpeechAttachment(selection: "  ", clipboard: "\n") == SpeechAttachment())
    }

    @Test func onlyTheLocalServerFieldsCarryIt() {
        var snapshot = RecordingContextSnapshot()
        snapshot.attachment = SpeechAttachment(selection: "ERR_42", clipboard: "log.txt")
        let context = TranscriptionRequestContext(language: "zh", prompt: nil).withSnapshot(snapshot)
        let fields = Dictionary(
            uniqueKeysWithValues: OpenAICompatibleTranscriptionService.localServerFields(for: context).map { ($0.name, $0.value) })
        #expect(fields["selection"] == "ERR_42")
        #expect(fields["clipboard"] == "log.txt")
    }

    @Test func returnIsPressedOnlyInAppsSwitchedOn() {
        func key(_ id: String?, chosen: FinishAndSendKey = .none, edit: Bool = false, _ apps: [String: Bool]) -> FinishAndSendKey {
            ReturnToSendSettings.sendKey(chosen: chosen, bundleID: id, isInlineEdit: edit, apps: apps)
        }
        let ghostty = "com.mitchellh.ghostty"
        #expect(key(ghostty, [:]) == .none)
        #expect(key(ghostty, [ghostty: false]) == .none)
        #expect(key(ghostty, [ghostty: true]) == .enter)
        #expect(key("com.apple.Notes", [ghostty: true]) == .none)
        #expect(key(nil, [ghostty: true]) == .none)
        #expect(key(ghostty, edit: true, [ghostty: true]) == .none)
        #expect(key(ghostty, chosen: .commandEnter, [ghostty: true]) == .commandEnter)
    }
}
