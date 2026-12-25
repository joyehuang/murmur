import SwiftUI

enum OnboardingStage: String, CaseIterable {
    case permissions
    case engine
    case cleanup
    case tryOut

    var stepNumber: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    var systemImage: String {
        switch self {
        case .permissions: return "lock.shield"
        case .engine: return "waveform"
        case .cleanup: return "sparkles"
        case .tryOut: return "mic"
        }
    }

    var title: String {
        switch self {
        case .permissions: return String(localized: "Welcome to Murmur")
        case .engine: return String(localized: "Choose a Speech Model")
        case .cleanup: return String(localized: "Clean Up Your Text")
        case .tryOut: return String(localized: "Try It")
        }
    }

    var subtitle: String {
        switch self {
        case .permissions:
            return String(localized: "Press a key, speak, and the text appears at your cursor. Recordings, history and murmurs stay on this Mac. First, two permissions.")
        case .engine: return String(localized: "This turns your voice into text. You can change it later in AI Models.")
        case .cleanup: return String(localized: "A language model can remove filler words and fix mistakes. This is optional.")
        case .tryOut: return String(localized: "Two things to know, and you are done.")
        }
    }
}

enum OnboardingPermissionKind: String, CaseIterable, Identifiable {
    case microphone
    case accessibility
    case screenRecording

    var id: String { rawValue }

    /// Murmur works without screen recording, only with less context.
    var isRequired: Bool { self != .screenRecording }

    var systemImage: String {
        switch self {
        case .microphone: return "mic"
        case .accessibility: return "keyboard"
        case .screenRecording: return "macbook"
        }
    }

    var title: String {
        switch self {
        case .microphone: return String(localized: "Microphone")
        case .accessibility: return ControlPermission.settingsName
        case .screenRecording: return String(localized: "Screen Recording")
        }
    }

    var subtitle: String {
        switch self {
        case .microphone: return String(localized: "Murmur uses your microphone to capture your voice.")
        case .accessibility: return String(localized: "Lets Murmur type into other apps and use its shortcut everywhere.")
        case .screenRecording:
            return String(localized: "Murmur reads visible screen content to improve the accuracy of transcripts.")
        }
    }
}

enum OnboardingPermissionStatus: Equatable {
    case granted
    case needsAccess
    /// Requested during setup; macOS only applies Screen Recording after Murmur restarts.
    case pendingRestart
    /// Granted for chosen apps only, which isn't enough (macOS 27.3 and later).
    case limited
    /// Allowed once, but macOS no longer honours it although System Settings still shows it as on.
    case stale
    case denied

    var isGranted: Bool { self == .granted }

    var requiresSettings: Bool { self == .denied || self == .limited || self == .stale || self == .pendingRestart }

    var label: String {
        switch self {
        case .granted: return String(localized: "Granted")
        case .needsAccess: return String(localized: "Needs access")
        case .pendingRestart: return String(localized: "Restart required")
        case .limited: return String(localized: "Limited")
        case .stale: return String(localized: "Turn off and on again")
        case .denied: return String(localized: "Denied")
        }
    }
}
