import Foundation

/// The personal agent murmurs are handed to. Set its name with
/// `defaults write <bundle id> handoffAgentName "<name>"`.
enum HandoffAgent {
    static var name: String {
        let stored = UserDefaults.standard.string(forKey: "handoffAgentName")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? "Agent" : stored
    }

    /// The `target` sent to the server.
    static var target: String { name.lowercased() }
}
