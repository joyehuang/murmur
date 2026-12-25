import Foundation

/// Polish done by the local Murmur server (DeepSeek) instead of Murmur's own AI Enhancement.
/// Stored on `SessionMetric.serverPolishMode` so the dashboard can count it as polished.
enum ServerPolish {
    static let light = "light"
    static let medium = "medium"
    static let restructure = "restructure"
    /// Polished, but the level wasn't reported (dictations from before levels were recorded).
    static let polished = "polished"
    static let failed = "failed"
    static let off = "off"

    static let levels = [light, medium, restructure, polished]

    /// The label a session's stats keep, or nil when the server didn't polish it.
    static func label(
        serverPolishMode: String?,
        serverPolishMs: Double?,
        serverASRMs: Double?,
        transcriptionModelName: String?,
        loopbackModelNames: Set<String>
    ) -> String? {
        if let mode = serverPolishMode?.trimmingCharacters(in: .whitespaces).lowercased(), !mode.isEmpty {
            switch mode {
            case light, medium, restructure, failed: return mode
            case off: return nil
            default: return polished
            }
        }
        if let serverPolishMs {
            return serverPolishMs > 0 ? polished : nil
        }
        // Older dictations through a polishing server on this Mac reported nothing, but were polished.
        if serverASRMs == nil, let name = transcriptionModelName, loopbackModelNames.contains(name) {
            return polished
        }
        return nil
    }

    static func label(for transcription: Transcription, loopbackModelNames: Set<String> = []) -> String? {
        label(
            serverPolishMode: transcription.serverPolishMode,
            serverPolishMs: transcription.serverPolishMs,
            serverASRMs: transcription.serverASRMs,
            transcriptionModelName: transcription.transcriptionModelName,
            loopbackModelNames: loopbackModelNames
        )
    }

    static func isPolished(_ label: String?) -> Bool {
        guard let label else { return false }
        return label != failed && label != off
    }

    /// Names of custom transcription models served from this Mac; the local server polishes by default.
    static func loopbackModelNames(defaults: UserDefaults = .standard) -> Set<String> {
        guard let data = defaults.data(forKey: "customCloudModels"),
            let models = try? JSONDecoder().decode([CustomCloudModel].self, from: data)
        else { return [] }
        return Set(models.filter { isLoopback($0.apiEndpoint) }.flatMap { [$0.displayName, $0.name] })
    }

    static func isLoopback(_ endpoint: String) -> Bool {
        guard let host = URL(string: endpoint)?.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }
}
