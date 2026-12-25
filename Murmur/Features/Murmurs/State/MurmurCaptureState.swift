import AppKit
import Foundation

/// Decides whether the recording in flight is a murmur (saved, not pasted) or normal dictation.
///
/// The choice is per recording and always resets when the next recording starts, so normal
/// dictation can never get stuck in "don't paste" mode. It does not touch shortcuts, the
/// recording engine's audio path, or the mute setting.
@MainActor
final class MurmurCaptureState: ObservableObject {
    static let shared = MurmurCaptureState()

    /// The current recording will be saved as a murmur instead of pasted.
    @Published private(set) var isArmed = false
    /// Set by the Murmurs page so the next recording it starts is a murmur from the start.
    /// Expires quickly, so a click that stops (rather than starts) a recording can't leak into later dictation.
    private var armNextRecordingAt: Date?

    private init() {}

    func toggle() {
        isArmed.toggle()
    }

    func armNext() {
        armNextRecordingAt = Date()
    }

    /// Called by the engine when a new (non-follow-up) recording starts.
    func recordingWillStart() {
        if let armedAt = armNextRecordingAt, Date().timeIntervalSince(armedAt) < 3 {
            isArmed = true
        } else {
            isArmed = false
        }
        armNextRecordingAt = nil
    }

    /// Returns true once if this recording was marked as a murmur.
    func consume() -> Bool {
        let wasArmed = isArmed
        isArmed = false
        return wasArmed
    }

    // MARK: - Failed recordings

    private static let retryKey = "MurmursAwaitingRetranscription"

    /// Remembers that a recording that could not be transcribed was meant as a murmur.
    func keepForRetry(_ transcriptionID: UUID) {
        guard consume() else { return }
        let waiting = UserDefaults.standard.stringArray(forKey: Self.retryKey) ?? []
        UserDefaults.standard.set(waiting + [transcriptionID.uuidString], forKey: Self.retryKey)
    }

    /// Returns true once if this recording was meant as a murmur.
    func takeRetry(_ transcriptionID: UUID) -> Bool {
        var waiting = UserDefaults.standard.stringArray(forKey: Self.retryKey) ?? []
        guard let index = waiting.firstIndex(of: transcriptionID.uuidString) else { return false }
        waiting.remove(at: index)
        UserDefaults.standard.set(waiting, forKey: Self.retryKey)
        return true
    }
}
