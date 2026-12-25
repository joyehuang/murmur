import AppKit

/// Apps in which Murmur presses Return after pasting. None until the user switches one on.
enum ReturnToSendSettings {
    static let key = "returnToSendApps"

    /// Listed when installed, so the usual ones need no searching.
    static let suggestedBundleIDs = TerminalApps.bundleIDs + ["com.anthropic.claudefordesktop", "com.openai.codex"]

    /// Bundle ID to on or off. Switched-off apps stay listed.
    static var apps: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// `chosen` is what the user picked for this recording or mode and always wins.
    /// Correcting part of a draft never sends the draft.
    static func sendKey(
        chosen: FinishAndSendKey, bundleID: String?, isInlineEdit: Bool, apps: [String: Bool]
    ) -> FinishAndSendKey {
        guard !chosen.isEnabled, !isInlineEdit, let bundleID, apps[bundleID] == true else { return chosen }
        return .enter
    }
}
