import AVFoundation
import AppKit

@MainActor
final class OnboardingPermissionController: ObservableObject {
    @Published private var statuses: [OnboardingPermissionKind: OnboardingPermissionStatus] = [:]
    private var pollTask: Task<Void, Never>?

    func status(for permission: OnboardingPermissionKind) -> OnboardingPermissionStatus {
        statuses[permission] ?? Self.diagnose(permission)
    }

    var areRequiredGranted: Bool {
        OnboardingPermissionKind.allCases.allSatisfy { !$0.isRequired || status(for: $0).isGranted }
    }

    func refresh() {
        statuses = Dictionary(
            uniqueKeysWithValues: OnboardingPermissionKind.allCases.map { ($0, Self.diagnose($0)) })
    }

    func request(_ permission: OnboardingPermissionKind) {
        switch permission {
        case .microphone:
            if status(for: .microphone).requiresSettings {
                Self.openSettings("Privacy_Microphone")
            } else {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    DispatchQueue.main.async { self?.refresh() }
                }
            }
        case .accessibility:
            ControlPermission.requestAccess()
        case .screenRecording:
            UserDefaults.standard.set(true, forKey: OnboardingStorageKeys.requestedScreenRecording)
            ScreenCaptureService.requestPermissionAgain()
        }
        poll()
    }

    func stopPolling() {
        pollTask?.cancel()
    }

    /// macOS does not announce permission changes.
    private func poll() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    private static func openSettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    private static let screenRecordingWasGrantedKey = "screenRecordingWasGranted"

    private static func diagnose(_ permission: OnboardingPermissionKind) -> OnboardingPermissionStatus {
        switch permission {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .notDetermined: return .needsAccess
            default: return .denied
            }
        case .accessibility:
            switch ControlPermission.status {
            case .granted: return .granted
            case .chosenAppsOnly: return .limited
            case .notGranted: return .needsAccess
            }
        case .screenRecording:
            if ScreenCaptureService.isPermissionGranted { return .granted }
            if UserDefaults.standard.bool(forKey: screenRecordingWasGrantedKey) { return .stale }
            if UserDefaults.standard.bool(forKey: OnboardingStorageKeys.requestedScreenRecording) {
                return .pendingRestart
            }
            return .needsAccess
        }
    }
}

enum AppRelauncher {
    /// Quits and opens the same app again. macOS applies some permissions only to a new process.
    static func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"", "sh",
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ]
        guard (try? process.run()) != nil else { return }
        NSApplication.shared.terminate(nil)
    }
}
