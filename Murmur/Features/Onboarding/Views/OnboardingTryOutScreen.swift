import SwiftUI

struct OnboardingTryOutScreen: View {
    let onBack: () -> Void
    let onFinish: () -> Void

    @EnvironmentObject private var recorderUIManager: RecorderUIManager
    @ObservedObject private var murmurs = MurmurStore.shared
    @AppStorage("primaryRecordingShortcutMode")
    private var primaryRecordingShortcutModeRawValue = RecordingShortcutManager.Mode.hybrid.rawValue
    @State private var dictated = ""
    @State private var openedAt = Date()
    @FocusState private var isFieldFocused: Bool

    /// The murmur kept while this page is open.
    private var newMurmur: Murmur? {
        murmurs.items.first { $0.ts >= openedAt && $0.isVoice }
    }

    private var primaryRecordingShortcutMode: RecordingShortcutManager.Mode {
        RecordingShortcutManager.Mode(rawValue: primaryRecordingShortcutModeRawValue) ?? .hybrid
    }

    private var shortcutModeHint: String {
        switch primaryRecordingShortcutMode {
        case .hybrid:
            return String(localized: "Tap to start and tap again to stop, or hold while you speak.")
        case .toggle:
            return String(localized: "Tap to start and tap again to stop.")
        case .pushToTalk:
            return String(localized: "Hold while you speak, and release to stop.")
        case .doubleTap:
            return String(localized: "Double-tap to start and tap again to stop.")
        }
    }

    var body: some View {
        OnboardingStepScreen(stage: .tryOut) {
            ScrollView {
                VStack(spacing: 14) {
                    HStack(spacing: 10) {
                        Text("Your shortcut").font(.callout.weight(.semibold))
                        ShortcutRecorder(action: .primaryRecording, restoresOnCancel: true)
                            .fixedSize()
                        Text(verbatim: shortcutModeHint)
                            .font(.callout)
                            .foregroundStyle(AppTheme.Text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    LocalServerBanner(consequence: "")
                    HStack(alignment: .top, spacing: 14) {
                        dictationCard
                        murmurCard
                    }
                    .frame(minHeight: 250)
                    .fixedSize(horizontal: false, vertical: true)
                    murmurExportHintBar
                }
                .padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize)
        } bottomBar: {
            OnboardingBottomBar(
                leadingTitle: "Back",
                primaryTitle: "Start Using Murmur",
                isPrimaryEnabled: true,
                onLeading: onBack,
                onPrimary: onFinish
            )
        }
        .onAppear {
            openedAt = Date()
            OnboardingSetup.ensureShortcut()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { isFieldFocused = true }
        }
        .onDisappear {
            if recorderUIManager.isRecorderPanelVisible {
                NotificationCenter.default.post(name: .dismissRecorderPanel, object: nil)
            }
        }
    }

    private var dictationCard: some View {
        card(
            title: String(localized: "1. Dictate"),
            text: String(localized: "Click in the field, press your shortcut and say something. The text lands at the cursor, as it does in any app."),
            isDone: !dictated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ) {
            TextEditor(text: $dictated)
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused($isFieldFocused)
                .frame(minHeight: 120)
                .padding(8)
                .background(AppTheme.Surface.subtle, in: RoundedRectangle(cornerRadius: AppTheme.Radius.medium))
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                        .strokeBorder(isFieldFocused ? AppTheme.Accent.border : AppTheme.Border.subtle)
                )
        }
    }

    private var murmurCard: some View {
        card(
            title: String(localized: "2. Keep a murmur"),
            text: String(localized: "For a thought you only want to keep. While recording, click 💬 in the recorder, and it is saved under Murmurs instead of pasted."),
            isDone: newMurmur != nil
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if let newMurmur {
                    Text(verbatim: newMurmur.text)
                        .font(.body)
                        .lineLimit(3)
                    MurmurKindCapsule(kind: newMurmur.kind)
                }
                Button {
                    if !recorderUIManager.isRecorderPanelVisible {
                        MurmurCaptureState.shared.armNext()
                    }
                    NotificationCenter.default.post(name: .toggleRecorderPanel, object: nil)
                } label: {
                    Label(
                        recorderUIManager.isRecorderPanelVisible
                            ? LocalizedStringKey("Stop recording")
                            : LocalizedStringKey("Say It"),
                        systemImage: recorderUIManager.isRecorderPanelVisible ? "stop.fill" : "mic.fill"
                    )
                }
                .glassSecondaryButton(.regular)
                .help(
                    recorderUIManager.isRecorderPanelVisible
                        ? Text("Click or press your shortcut to stop recording.")
                        : Text("Start recording. This one is only kept in Murmurs, never pasted. Click again or press your shortcut to stop.")
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func card<Content: View>(
        title: String, text: String, isDone: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: title).font(.body.weight(.semibold))
                Spacer()
                if isDone { OnboardingDoneMark(size: 20) }
            }
            Text(verbatim: text)
                .font(.callout)
                .foregroundStyle(AppTheme.Text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .appGroupedCard()
    }

    private var murmurExportHintBar: some View {
        HStack(spacing: 12) {
            AppIcon("tray.and.arrow.up", size: 16, tint: AppIconTint.slate)
                .frame(width: 30, height: 30)
                .background(AppTheme.Surface.subtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text("Murmurs work locally out of the box")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(AppTheme.Text.primary)
                Text("Saved locally and searchable right away. Anytime later, export to a Markdown folder (like Obsidian) or connect your own Agent via Webhook.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                onFinish()
                MainWindowNavigation.shared.open(.page(.settings), highlighting: .murmursExport)
            } label: {
                Text("Configure Export…")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGroupedCard()
    }
}
