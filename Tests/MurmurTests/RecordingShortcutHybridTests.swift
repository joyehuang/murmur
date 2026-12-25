import Foundation
import Testing
@testable import MurmurMac

@MainActor
struct RecordingShortcutHybridTests {
    @MainActor
    private final class Harness {
        var isVisible = false
        var state: RecordingState = .idle
        var toggleCount = 0
        var cancelCount = 0
        var onToggle: (() -> Void)?

        lazy var handler = RecordingShortcutModeHandler(
            canHandleShortcutAction: { [unowned self] in
                self.state != .transcribing && self.state != .enhancing && self.state != .busy
            },
            isRecorderVisible: { [unowned self] in self.isVisible },
            recordingState: { [unowned self] in self.state },
            isShortcutHeld: { _ in false },
            finishHeldRecording: {},
            toggleRecorderPanel: { [unowned self] _ in
                self.toggleCount += 1
                if let onToggle = self.onToggle {
                    onToggle()
                } else if !self.isVisible {
                    self.isVisible = true
                    self.state = .recording
                } else if self.state == .recording {
                    self.state = .transcribing
                } else {
                    self.isVisible = false
                    self.state = .idle
                }
            },
            cancelRecording: { [unowned self] in
                self.cancelCount += 1
                self.isVisible = false
                self.state = .idle
            }
        )
    }

    @Test func holdToTalkStartsOnDownAndStopsOnLongRelease() async {
        let h = Harness()

        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 10.0, mode: .hybrid)
        #expect(h.toggleCount == 1)
        #expect(h.state == .recording)
        #expect(!h.handler.isHandsFreeRecording)

        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 10.8, mode: .hybrid)
        #expect(h.toggleCount == 2)
        #expect(h.state == .transcribing)
        #expect(!h.handler.isHandsFreeRecording)
    }

    @Test func handsFreeStopReleaseDoesNotReenableHandsFree() async {
        let h = Harness()

        // Tap 1: start and enter hands-free
        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 1.0, mode: .hybrid)
        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 1.15, mode: .hybrid)
        #expect(h.toggleCount == 1)
        #expect(h.handler.isHandsFreeRecording)

        // Tap 2: stop hands-free on down; short release shortly after must not re-enable hands-free
        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 5.0, mode: .hybrid)
        #expect(h.toggleCount == 2)
        #expect(h.state == .transcribing)
        #expect(!h.handler.isHandsFreeRecording)

        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 5.08, mode: .hybrid)
        #expect(h.toggleCount == 2)
        #expect(!h.handler.isHandsFreeRecording)

        // Panel finishes and closes; Tap 3 starts a fresh recording cleanly
        h.isVisible = false
        h.state = .idle
        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 9.0, mode: .hybrid)
        #expect(h.toggleCount == 3)
        #expect(h.state == .recording)
        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 9.7, mode: .hybrid)
        #expect(h.toggleCount == 4)
        #expect(h.state == .transcribing)
        #expect(!h.handler.isHandsFreeRecording)
    }

    @Test func externallyStartedRecordingStopsOnSingleShortTap() async {
        let h = Harness()
        // Started from menu bar or capsule button without shortcut hands-free state
        h.isVisible = true
        h.state = .recording
        #expect(!h.handler.isHandsFreeRecording)

        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 2.0, mode: .hybrid)
        #expect(h.toggleCount == 1)
        #expect(h.state == .transcribing)
        #expect(!h.handler.isHandsFreeRecording)

        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 2.1, mode: .hybrid)
        #expect(h.toggleCount == 1)
        #expect(!h.handler.isHandsFreeRecording)
    }

    @Test func longReleaseWhileStillStartingCancelsInsteadOfEnteringHandsFree() async {
        let h = Harness()
        h.onToggle = {
            h.isVisible = true
            h.state = .starting
        }

        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 3.0, mode: .hybrid)
        #expect(h.state == .starting)

        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 3.7, mode: .hybrid)
        #expect(h.cancelCount == 1)
        #expect(h.state == .idle)
        #expect(!h.handler.isHandsFreeRecording)
    }

    @Test func shortReleaseAfterPreflightFailureDoesNotSetHandsFree() async {
        let h = Harness()
        h.onToggle = {
            h.isVisible = false
            h.state = .idle
        }

        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 4.0, mode: .hybrid)
        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 4.1, mode: .hybrid)
        #expect(!h.handler.isHandsFreeRecording)
        #expect(h.cancelCount == 0)
    }

    @Test func staleHandsFreeFlagAfterUICancelAllowsFreshHoldToTalk() async {
        let h = Harness()

        // Enter hands-free
        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 1.0, mode: .hybrid)
        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 1.1, mode: .hybrid)
        #expect(h.handler.isHandsFreeRecording)

        // User stopped recording via UI button; shortcut handler still holds stale hands-free flag
        h.isVisible = false
        h.state = .idle

        // Next press should start a fresh recording and stop on long release
        await h.handler.handleShortcutDown(action: .primaryRecording, eventTime: 6.0, mode: .hybrid)
        #expect(h.toggleCount == 2)
        #expect(h.state == .recording)
        await h.handler.handleShortcutUp(action: .primaryRecording, eventTime: 6.8, mode: .hybrid)
        #expect(h.toggleCount == 3)
        #expect(h.state == .transcribing)
        #expect(!h.handler.isHandsFreeRecording)
    }
}
