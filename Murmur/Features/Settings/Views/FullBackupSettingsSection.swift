import AppKit
import SwiftData
import SwiftUI

@MainActor
struct FullBackupSettingsSection: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var enhancementService: AIEnhancementService
    @EnvironmentObject private var recordingShortcutManager: RecordingShortcutManager
    @EnvironmentObject private var menuBarManager: MenuBarManager
    @EnvironmentObject private var mediaController: MediaController
    @EnvironmentObject private var playbackController: PlaybackController
    @EnvironmentObject private var recorderUIManager: RecorderUIManager
    @ObservedObject private var backupService = FullBackupService.shared

    @State private var isExpanded = false

    private static let intervalOptions = [5, 15, 30, 60, 360, 1440]

    var body: some View {
        ExpandableSettingsRow(
            isExpanded: $isExpanded,
            isEnabled: $backupService.config.enabled,
            label: "Automatic Full Backup",
            infoMessage:
                "Back up raw audio recordings, consistent history database snapshots, personal dictionary, and settings (excluding API keys and tokens) to an SSH server or local folder. One-way and append-only: deleting items locally never removes backups."
        ) {
            VStack(alignment: .leading, spacing: 10) {
                statusBanner

                SettingsPicker(
                    "Target",
                    selection: $backupService.config.targetType,
                    options: FullBackupTargetType.allCases,
                    title: { $0.displayName }
                )

                if backupService.config.targetType == .ssh {
                    LabeledContent("SSH Host") {
                        TextField("e.g. user@your-vps or ssh-alias", text: $backupService.config.sshHost)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 360)
                    }

                    LabeledContent("Remote Directory") {
                        TextField("~/murmur-backups", text: $backupService.config.remoteDir)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 360)
                    }

                    LabeledContent("SSH Key (Optional)") {
                        TextField("~/.ssh/id_ed25519", text: $backupService.config.sshKey)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 360)
                    }

                    LabeledContent("SSH Port (Optional)") {
                        TextField("22", text: $backupService.config.sshPort)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 120)
                    }
                } else {
                    LabeledContent("Local Folder") {
                        HStack(spacing: 8) {
                            TextField("e.g. /Volumes/Backup/murmur-backups", text: $backupService.config.localDir)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 300)

                            Button("Choose Folder…") {
                                chooseLocalFolder()
                            }
                        }
                    }
                }

                LabeledContent("Device Name") {
                    TextField("e.g. mbp", text: $backupService.config.deviceID)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                }

                SettingsPicker(
                    "Sync Interval",
                    selection: $backupService.config.intervalMinutes,
                    options: Self.intervalOptions,
                    title: { Self.intervalLabel($0) }
                )

                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Raw Audio Recordings", isOn: $backupService.config.includeAudio)
                    Toggle("History & Metadata (Consistent SQLite Snapshot)", isOn: $backupService.config.includeHistory)
                    Toggle("Dictionary & Settings (No API Keys / Tokens)", isOn: $backupService.config.includeLexiconAndSettings)
                }
                .padding(.top, 2)

                if let err = backupService.saveError, !err.isEmpty {
                    Text(verbatim: err)
                        .font(.caption)
                        .foregroundStyle(AppTheme.Status.error)
                }

                HStack(spacing: 8) {
                    Button {
                        Task {
                            await syncAppSettingsSnapshot()
                            await backupService.save()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if backupService.isSaving {
                                ProgressView().controlSize(.mini)
                            }
                            Text("Save")
                        }
                    }
                    .disabled(backupService.isSaving)

                    Button {
                        Task { await backupService.testConnection() }
                    } label: {
                        HStack(spacing: 4) {
                            if backupService.isTesting {
                                ProgressView().controlSize(.mini)
                            }
                            Text("Test Target")
                        }
                    }
                    .disabled(backupService.isTesting)

                    Button {
                        Task {
                            await syncAppSettingsSnapshot()
                            await backupService.runBackupNow()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if backupService.isRunningNow || backupService.status.running {
                                ProgressView().controlSize(.mini)
                            }
                            Text("Back Up Now")
                        }
                    }
                    .disabled(backupService.isRunningNow || backupService.status.running)

                    Button {
                        Task { await backupService.verifyBackup() }
                    } label: {
                        HStack(spacing: 4) {
                            if backupService.isVerifying {
                                ProgressView().controlSize(.mini)
                            }
                            Text("Verify")
                        }
                    }
                    .disabled(backupService.isVerifying)
                }

                if let result = backupService.testResult {
                    actionResultRow(result)
                }
                if let result = backupService.runResult {
                    actionResultRow(result)
                }
                if let result = backupService.verifyResult {
                    actionResultRow(result)
                }
            }
        }
        .searchAnchor(.fullBackup)
        .task {
            await backupService.refreshFromServer()
            if backupService.config.enabled {
                await syncAppSettingsSnapshot()
            }
        }
        .onChange(of: backupService.config.enabled) { _, newValue in
            if newValue {
                isExpanded = true
                let hasTarget =
                    backupService.config.targetType == .ssh
                    ? !backupService.config.sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    : !backupService.config.localDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard hasTarget else { return }
            }
            Task {
                if newValue {
                    await syncAppSettingsSnapshot()
                }
                await backupService.save()
            }
        }
    }

    @ViewBuilder
    private var statusBanner: some View {
        let st = backupService.status
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor(st))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(statusHeadline(st))
                    .font(.callout)
                    .foregroundStyle(AppTheme.Text.primary)
                if let detail = statusDetail(st) {
                    Text(verbatim: detail)
                        .font(.caption)
                        .foregroundStyle(AppTheme.Text.secondary)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.Surface.subtle, in: RoundedRectangle(cornerRadius: AppTheme.Radius.medium))
    }

    private func statusColor(_ st: FullBackupStatusSnapshot) -> Color {
        if st.running { return AppTheme.Status.warningStrong }
        if st.lastError != nil { return AppTheme.Status.error }
        if st.enabled && st.lastVerifiedAt != nil { return AppTheme.Status.positive }
        return AppTheme.Status.neutral
    }

    private func statusHeadline(_ st: FullBackupStatusSnapshot) -> LocalizedStringKey {
        if st.running { return "Backing up…" }
        if st.lastError != nil { return "Last backup failed (will retry automatically)" }
        if st.enabled && st.lastVerifiedAt != nil { return "Verified & up to date" }
        if st.enabled { return "Enabled · waiting for first backup" }
        return "Off"
    }

    private func statusDetail(_ st: FullBackupStatusSnapshot) -> String? {
        if let err = st.lastError, !err.isEmpty {
            return err
        }
        var parts: [String] = []
        if st.backedUpAudioCount > 0 {
            parts.append("\(st.backedUpAudioCount) audio (\(FullBackupService.formatBytes(st.backedUpAudioBytes)))")
        }
        if let snap = st.lastSnapshotID, !snap.isEmpty {
            parts.append("snapshot \(snap)")
        }
        if let verified = st.lastVerifiedAt, !verified.isEmpty {
            parts.append("verified \(verified)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func actionResultRow(_ result: FullBackupActionResult) -> some View {
        HStack(spacing: 6) {
            AppIcon(
                result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                size: 13,
                tint: result.ok ? AppTheme.Status.positive : AppTheme.Status.error
            )
            Text(verbatim: result.message)
                .font(.caption)
                .foregroundStyle(result.ok ? AppTheme.Status.positive : AppTheme.Status.error)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            backupService.config.localDir = url.path
        }
    }

    private func syncAppSettingsSnapshot() async {
        await ImportExportService.shared.writeAppSettingsBackupSnapshot(
            enhancementService: enhancementService,
            recordingShortcutManager: recordingShortcutManager,
            menuBarManager: menuBarManager,
            mediaController: mediaController,
            playbackController: playbackController,
            recorderUIManager: recorderUIManager,
            modelContext: modelContext
        )
    }

    private static func intervalLabel(_ minutes: Int) -> String {
        switch minutes {
        case 5: return String(localized: "Every 5 minutes")
        case 15: return String(localized: "Every 15 minutes")
        case 30: return String(localized: "Every 30 minutes")
        case 60: return String(localized: "Every hour")
        case 360: return String(localized: "Every 6 hours")
        case 1440: return String(localized: "Daily")
        default: return String(localized: "Every \(minutes) minutes")
        }
    }
}
