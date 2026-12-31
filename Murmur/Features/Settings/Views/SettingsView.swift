import Carbon.HIToolbox
import Cocoa
import SwiftUI
import SwiftData

@MainActor
struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var menuBarManager: MenuBarManager
    @EnvironmentObject private var recordingShortcutManager: RecordingShortcutManager
    @EnvironmentObject private var recorderUIManager: RecorderUIManager
    @EnvironmentObject private var transcriptionModelManager: TranscriptionModelManager
    @EnvironmentObject private var enhancementService: AIEnhancementService
    @ObservedObject private var launchAtLoginManager = LaunchAtLoginManager.shared
    @ObservedObject private var mediaController = MediaController.shared
    @ObservedObject private var playbackController = PlaybackController.shared
    @ObservedObject private var localServer = LocalServerMonitor.shared
    @AppStorage("restoreClipboardAfterPaste") private var restoreClipboardAfterPaste = true
    @AppStorage("clipboardRestoreDelay") private var clipboardRestoreDelay = 2.0
    @AppStorage(SmartPunctuation.settingsKey) private var smartPunctuationEnabled = false
    @AppStorage(PasteMethod.userDefaultsKey) private var pasteMethodRawValue = PasteMethod.standard.rawValue
    @AppStorage(AppAppearancePreference.userDefaultsKey) private var appAppearancePreference = AppAppearancePreference
        .system
    @AppStorage(AppLanguagePreference.userDefaultsKey) private var appLanguagePreference = AppLanguagePreference
        .systemValue
    @AppStorage(RecorderDisplaySettingsKeys.showLiveTranscript) private var showLiveTranscript = true
    @AppStorage(FinishAndSendSettings.key) private var finishAndSendKey = FinishAndSendKey.none.rawValue
    @State private var showLanguageRestartAlert = false
    @State private var cancelRecordingShortcutRecorderResetID = 0
    @State private var isImportingSettings = false

    @State private var isRestoreClipboardExpanded = false

    var body: some View {
        SettingsPage(title: "Settings") {
            SettingsSection(
                footer: "Hybrid: press once to start or stop recording, or hold and release to stop."
            ) {
                LabeledContent("Primary Shortcut") {
                    HStack(spacing: 6) {
                        shortcutModePicker(binding: $recordingShortcutManager.primaryRecordingShortcutMode)
                        ShortcutRecorder(action: .primaryRecording) {
                            recordingShortcutManager.primaryRecordingShortcut = .custom
                            recordingShortcutManager.updateShortcutStatus()
                        }
                        .controlSize(.small)
                    }
                }
                .searchAnchor(.primaryShortcut)

                if recordingShortcutManager.secondaryRecordingShortcut != .none {
                    LabeledContent("Secondary Shortcut") {
                        HStack(spacing: 6) {
                            shortcutModePicker(binding: $recordingShortcutManager.secondaryRecordingShortcutMode)
                            ShortcutRecorder(action: .secondaryRecording) {
                                recordingShortcutManager.secondaryRecordingShortcut = .custom
                                recordingShortcutManager.updateShortcutStatus()
                            }
                            .controlSize(.small)
                            Button {
                                withAnimation { recordingShortcutManager.secondaryRecordingShortcut = .none }
                            } label: {
                                AppIcon("xmark.circle.fill", size: 14, tint: AppIconTint.neutral)
                            }
                            .buttonStyle(.plain)
                            .help("Remove")
                        }
                    }
                    .searchAnchor(.secondaryShortcut)
                } else {
                    LabeledContent("Secondary Shortcut") {
                        Button {
                            withAnimation { recordingShortcutManager.secondaryRecordingShortcut = .custom }
                        } label: {
                            HStack(spacing: 4) {
                                AppIcon("plus", size: 11, tint: AppIconTint.slate)
                                Text("Add")
                            }
                        }
                    }
                    .searchAnchor(.secondaryShortcut)
                }

            } header: {
                HStack(spacing: 4) {
                    Text("Shortcuts")
                    InfoTip("Supports keyboard combinations and mouse buttons.")
                }
            }

            SettingsSection("Additional Shortcuts") {
                LabeledContent("Paste Last Transcription (Original)") {
                    ShortcutRecorder(action: .pasteLastTranscription) {
                        recordingShortcutManager.updateShortcutStatus()
                    }
                    .controlSize(.small)
                }
                .searchAnchor(.pasteLastOriginal)

                LabeledContent("Paste Last Transcription (Enhanced)") {
                    ShortcutRecorder(action: .pasteLastEnhancement) {
                        recordingShortcutManager.updateShortcutStatus()
                    }
                    .controlSize(.small)
                }
                .searchAnchor(.pasteLastEnhanced)

                LabeledContent("Open Quick History") {
                    HStack(spacing: 8) {
                        ShortcutRecorder(action: .openQuickHistory) {
                            recordingShortcutManager.updateShortcutStatus()
                        }
                        .controlSize(.small)

                        Button {
                            ShortcutStore.removeShortcutStorage(for: .openQuickHistory)
                            recordingShortcutManager.updateShortcutStatus()
                        } label: {
                            AppIcon("arrow.counterclockwise", size: 13, tint: AppIconTint.neutral)
                        }
                        .buttonStyle(.plain)
                        .help("Reset to default (⌃⌥H)")
                    }
                }
                .searchAnchor(.quickHistoryShortcut)

                LabeledContent("Retry Last Transcription") {
                    ShortcutRecorder(action: .retryLastTranscription) {
                        recordingShortcutManager.updateShortcutStatus()
                    }
                    .controlSize(.small)
                }
                .searchAnchor(.retryLastTranscription)

                LabeledContent {
                    HStack(spacing: 8) {
                        ShortcutRecorder(
                            action: .cancelRecorder,
                            defaultShortcut: Self.defaultCancelRecordingShortcut
                        )
                        .id(cancelRecordingShortcutRecorderResetID)
                        .controlSize(.small)

                        Button {
                            RecorderPanelShortcutManager.resetEscapeConfirmationHint()
                            ShortcutStore.setShortcut(nil, for: .cancelRecorder)
                            cancelRecordingShortcutRecorderResetID += 1
                        } label: {
                            AppIcon("arrow.counterclockwise", size: 13, tint: AppIconTint.neutral)
                        }
                        .buttonStyle(.plain)
                        .help("Reset to default")
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text("Cancel Recording")
                        InfoTip(
                            "The assigned shortcut cancels the recording. Resetting restores the default double-Escape behavior."
                        )
                    }
                }
                .searchAnchor(.cancelRecording)

            }

            SettingsSection("Pasting") {
                SettingsPicker(
                    selection: $finishAndSendKey,
                    options: FinishAndSendKey.allCases.map(\.rawValue),
                    title: { FinishAndSendKey(rawValue: $0)?.displayName ?? $0 }
                ) {
                    HStack(spacing: 4) {
                        Text("Auto Send")
                        InfoTip("Press Return while recording to stop and deliver the result. Murmur will then paste the result and press the selected key to send it. Choose None to disable this feature.")
                    }
                }
                .searchAnchor(.autoSend)

                ReturnToSendRow()
                    .searchAnchor(.returnToSend)

                ExpandableSettingsRow(
                    isExpanded: $isRestoreClipboardExpanded,
                    isEnabled: $restoreClipboardAfterPaste,
                    label: "Keep Clipboard Content",
                    infoMessage:
                        "Default and AppleScript temporarily use the clipboard to paste transcription. When enabled, this restores your previous clipboard content after the selected delay. Both typing methods leave the clipboard unchanged."
                ) {
                    SettingsPicker(
                        "Restore Delay",
                        selection: $clipboardRestoreDelay,
                        options: [0.25, 0.5, 1, 2, 3, 4, 5],
                        title: { Self.restoreDelayTitle($0) }
                    )
                }
                .disabled(!(PasteMethod(rawValue: pasteMethodRawValue)?.usesClipboard ?? true))
                .searchAnchor(.keepClipboardContent)

                Toggle(isOn: $smartPunctuationEnabled) {
                    HStack(spacing: 4) {
                        Text("Smart Punctuation")
                        InfoTip(LocalizedStringKey("Adjust capitalization, punctuation, and spacing to fit the surrounding text when pasting. If context is unavailable, your text is pasted unchanged."))
                    }
                }
                .searchAnchor(.smartPunctuation)

                SettingsPicker(
                    selection: $pasteMethodRawValue,
                    options: PasteMethod.allCases.map(\.rawValue),
                    title: { PasteMethod(rawValue: $0)?.displayName ?? $0 }
                ) {
                    HStack(spacing: 4) {
                        Text("Paste Method")
                        InfoTip(
                            "Default uses Cmd+V. AppleScript offers another way to paste. Direct Typing enters text without using the clipboard and may not work in every app. Remote Desktop Typing is for remote desktops and virtual machines. Characters it cannot type are simplified or skipped."
                        )
                    }
                }
                .onChange(of: pasteMethodRawValue) { _, newValue in
                    guard let method = PasteMethod(rawValue: newValue) else {
                        pasteMethodRawValue = PasteMethod.standard.rawValue
                        return
                    }
                    PasteMethod.setCurrent(method)
                }
                .searchAnchor(.pasteMethod)
            }

            SettingsSection("Interface") {
                SettingsPicker(
                    "Appearance",
                    selection: $appAppearancePreference,
                    options: AppAppearancePreference.allCases,
                    title: { $0.displayName }
                )
                .onChange(of: appAppearancePreference) { _, newValue in
                    newValue.apply()
                }
                .searchAnchor(.appearance)

                SettingsPicker(
                    "Language",
                    selection: $appLanguagePreference,
                    options: AppLanguagePreference.availableOptions.map(\.id),
                    title: { id in
                        AppLanguagePreference.availableOptions.first { $0.id == id }?.displayName ?? id
                    }
                )
                .onChange(of: appLanguagePreference) { oldValue, newValue in
                    guard oldValue != newValue else { return }
                    let normalizedValue = AppLanguagePreference.normalizedRawValue(newValue)
                    if normalizedValue != newValue {
                        appLanguagePreference = normalizedValue
                        return
                    }
                    AppLanguagePreference.apply(rawValue: normalizedValue)
                    showLanguageRestartAlert = true
                }
                .searchAnchor(.appLanguage)

                SettingsPicker(
                    "Recorder Style",
                    selection: $recorderUIManager.recorderPanelStyle,
                    options: RecorderPanelStyle.allCases,
                    title: { $0.displayName }
                )
                .searchAnchor(.recorderStyle)

                Toggle(isOn: $showLiveTranscript) {
                    HStack(spacing: 4) {
                        Text("Live Text Display")
                        InfoTip("Shows live text while recording with realtime models or the Murmur server.")
                    }
                }
                .searchAnchor(.liveTextDisplay)
            }

            SettingsSection("General") {
                Toggle(isOn: $menuBarManager.isMenuBarOnly) {
                    HStack(spacing: 4) {
                        Text("Menu Bar Only (Hide Dock Icon)")
                        InfoTip("Runs in the menu bar without opening the main window at launch or showing a Dock icon.")
                    }
                }
                .searchAnchor(.hideDockIcon)

                Toggle(
                    String(localized: "Launch at Login"),
                    isOn: Binding(
                        get: { launchAtLoginManager.isEnabled },
                        set: { launchAtLoginManager.setEnabled($0) }
                    )
                )
                .disabled(launchAtLoginManager.isUpdating)
                .searchAnchor(.launchAtLogin)

                LabeledContent("Setup Guide") {
                    Button("Open Again") {
                        OnboardingSettings.reopen()
                    }
                    .help("Checks permissions and models again. Your settings stay as they are unless you change them there.")
                }
                .searchAnchor(.resetOnboarding)
            }

            AgentSettingsSection()

            MurmursExportSettingsSection()

            localServerSection

            SettingsSection(
                "Backup",
                footer: "Automatic full backup is one-way and append-only: deleting items locally never removes remote backups. API keys and tokens are never backed up."
            ) {
                FullBackupSettingsSection()

                LabeledContent("Export Settings") {
                    Button("Export") {
                        Task {
                            await ImportExportService.shared.exportSettings(
                                enhancementService: enhancementService,
                                recordingShortcutManager: recordingShortcutManager,
                                menuBarManager: menuBarManager,
                                mediaController: mediaController,
                                playbackController: playbackController,
                                recorderUIManager: recorderUIManager,
                                modelContext: modelContext
                            )
                        }
                    }
                }
                .searchAnchor(.exportSettings)

                LabeledContent("Import Settings") {
                    Button("Import") {
                        guard !isImportingSettings else { return }
                        isImportingSettings = true
                        Task { @MainActor in
                            defer { isImportingSettings = false }
                            await ImportExportService.shared.importSettings(
                                enhancementService: enhancementService,
                                recordingShortcutManager: recordingShortcutManager,
                                menuBarManager: menuBarManager,
                                mediaController: mediaController,
                                playbackController: playbackController,
                                recorderUIManager: recorderUIManager,
                                modelContext: modelContext,
                                transcriptionModelManager: transcriptionModelManager
                            )
                        }
                    }
                    .disabled(isImportingSettings)
                }
                .searchAnchor(.importSettings)
            }

            SettingsSection("Diagnostics") {
                DiagnosticsSettingsView()
                    .searchAnchor(.diagnostics)
            }
        }
        .searchScrollTarget()
        .task {
            if case .unknown = localServer.state {
                await localServer.check()
            }
        }
        .alert("Restart Murmur to Apply Language", isPresented: $showLanguageRestartAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your language change will take full effect after you quit and reopen Murmur.")
        }
    }

    private var localServerSection: some View {
        SettingsSection("Local Server") {
            LabeledContent("Status") {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(localServerStatusColor)
                            .frame(width: 7, height: 7)
                        Text(localServerStatusText)
                            .foregroundStyle(AppTheme.Text.secondary)
                        Text(verbatim: "(\(LocalServerMonitor.address))")
                            .font(.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(AppTheme.Text.muted)
                    }

                    Button {
                        Task { await localServer.reconnect() }
                    } label: {
                        HStack(spacing: 5) {
                            if localServer.isReconnecting {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            Text(localServerActionTitle)
                        }
                    }
                    .disabled(localServer.isReconnecting)
                }
            }

            if case .online(let health) = localServer.state {
                if let speechModel = health.speechModel, !speechModel.isEmpty {
                    LabeledContent("Speech Model") {
                        Text(verbatim: speechModel)
                            .foregroundStyle(AppTheme.Text.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                if let polishModel = health.polishModel, !polishModel.isEmpty {
                    LabeledContent("Polish Model") {
                        Text(verbatim: polishModel)
                            .foregroundStyle(AppTheme.Text.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            } else if case .unreachable(let problem) = localServer.state {
                Text(verbatim: localServer.reconnectError ?? problem.reason)
                    .font(.callout)
                    .foregroundStyle(AppTheme.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var localServerStatusColor: Color {
        switch localServer.state {
        case .online: AppTheme.Status.positive
        case .unreachable: AppTheme.Status.warningStrong
        case .unknown: AppTheme.Status.neutral
        }
    }

    private var localServerStatusText: LocalizedStringKey {
        switch localServer.state {
        case .online: "Online"
        case .unreachable: "Offline"
        case .unknown: "Checking…"
        }
    }

    private var localServerActionTitle: LocalizedStringKey {
        if localServer.isReconnecting { return "Starting…" }
        if case .online = localServer.state { return "Reconnect" }
        return localServer.canStart ? "Start Server" : "Reconnect"
    }

    private static let defaultCancelRecordingShortcut = Shortcut.key(
        keyCode: UInt16(kVK_Escape),
        modifierFlags: []
    )

    private func shortcutModePicker(binding: Binding<RecordingShortcutManager.Mode>) -> some View {
        SettingsMenuPicker(selection: binding, options: RecordingShortcutManager.Mode.allCases) { $0.displayName }
    }

    private static func restoreDelayTitle(_ delay: Double) -> String {
        switch delay {
        case 0.25: String(localized: "250ms")
        case 0.5: String(localized: "500ms")
        case 1: String(localized: "1s")
        case 2: String(localized: "2s")
        case 3: String(localized: "3s")
        case 4: String(localized: "4s")
        case 5: String(localized: "5s")
        default: String(format: "%gs", delay)
        }
    }
}
