import Foundation

/// Server-reported stage timings (`asr_ms`, `polish_ms`) and polish outcome from a transcription response.
struct TranscriptionServerTiming: Equatable, Sendable {
    var asrMs: Double?
    var polishMs: Double?
    /// `light`, `medium`, `restructure` or `off`, as the local Murmur server reports it.
    var polishMode: String? = nil
    /// Set when the server tried to polish and fell back to the raw transcript.
    var polishError: String? = nil
    /// Where the user's post-transcribe script sent the text: `paste`, `murmur` or `none`.
    var hookRoute: String? = nil
    /// Backend `personal_utterances.id` for correlating dictations with synced murmurs.
    var utteranceID: String? = nil

    var isEmpty: Bool { asrMs == nil && polishMs == nil && polishMode == nil && hookRoute == nil && utteranceID == nil }
}

/// Hands server timings from the transcription service back to whoever saves the `Transcription`,
/// keyed by audio file, without widening the `transcribe(...) -> String` service API.
final class TranscriptionServerTimings: @unchecked Sendable {
    static let shared = TranscriptionServerTimings()

    private let lock = NSLock()
    private var timings: [String: TranscriptionServerTiming] = [:]

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    func record(_ timing: TranscriptionServerTiming, for audioURL: URL) {
        guard !timing.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        timings[Self.key(audioURL)] = timing
        if timings.count > 32 { timings.removeAll() }
    }

    /// Returns and forgets the timings for this audio file.
    func take(for audioURL: URL) -> TranscriptionServerTiming? {
        lock.lock()
        defer { lock.unlock() }
        return timings.removeValue(forKey: Self.key(audioURL))
    }

    func discard(for audioURL: URL) {
        _ = take(for: audioURL)
    }
}
