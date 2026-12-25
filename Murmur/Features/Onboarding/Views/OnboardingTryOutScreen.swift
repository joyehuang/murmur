import SwiftUI

struct OnboardingTryOutScreen: View {
    let onBack: () -> Void
    let onFinish: () -> Void

    @EnvironmentObject private var engine: MurmurEngine
    @EnvironmentObject private var recorderUIManager: RecorderUIManager
    @ObservedObject private var murmurs = MurmurStore.shared
    @AppStorage("primaryRecordingShortcutMode")
    private var primaryRecordingShortcutModeRawValue = RecordingShortcutManager.Mode.hybrid.rawValue
    @State private var dictated = ""
    @State private var openedAt = Date()
    @State private var waveTexture: MatrixWaveTexture = .hybrid
    @State private var settledFeedbackActive = false
    @State private var settleResetTask: Task<Void, Never>?
    @State private var didCopyAgentPrompt = false
    @State private var copyFeedbackTask: Task<Void, Never>?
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

    private var stagePhase: MatrixWavePhase {
        switch engine.recordingState {
        case .recording:
            return .recording
        case .transcribing:
            return .transcribing
        case .enhancing:
            return .enhancing
        case .idle, .starting, .busy:
            return settledFeedbackActive ? .settled : .idle
        }
    }

    private var latestDictatedLine: String {
        dictated
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last(where: { !$0.isEmpty }) ?? ""
    }

    private var stageStatusText: String {
        switch engine.recordingState {
        case .recording:
            let partial = engine.partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            return partial.isEmpty ? String(localized: "Listening…") : partial
        case .transcribing:
            return String(localized: "Transcribing")
        case .enhancing:
            return String(localized: "Enhancing")
        case .idle, .starting, .busy:
            if !latestDictatedLine.isEmpty {
                return latestDictatedLine
            }
            if let murmurText = newMurmur?.text.trimmingCharacters(in: .whitespacesAndNewlines), !murmurText.isEmpty {
                return murmurText
            }
            return String(localized: "Hold your shortcut and speak…")
        }
    }

    var body: some View {
        OnboardingStepScreen(stage: .tryOut) {
            ScrollView {
                VStack(spacing: 12) {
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
                    OnboardingMatrixWaveStageCard(
                        phase: stagePhase,
                        texture: $waveTexture,
                        audioMeterProvider: engine.recorder.audioMeterSnapshot,
                        statusText: stageStatusText,
                        recordingStartedAt: engine.recordingStartedAt
                    )
                    HStack(alignment: .top, spacing: 14) {
                        dictationCard
                        murmurCard
                    }
                    .frame(minHeight: 214)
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
            settleResetTask?.cancel()
            settleResetTask = nil
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
            if recorderUIManager.isRecorderPanelVisible {
                NotificationCenter.default.post(name: .dismissRecorderPanel, object: nil)
            }
        }
        .onChange(of: dictated) { _, newValue in
            if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                triggerSettledPulse()
            }
        }
        .onChange(of: newMurmur?.id) { _, newID in
            if newID != nil {
                triggerSettledPulse()
            }
        }
    }

    private func triggerSettledPulse() {
        settleResetTask?.cancel()
        settledFeedbackActive = true
        settleResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            settledFeedbackActive = false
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
                .frame(minHeight: 96)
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
        VStack(alignment: .leading, spacing: 10) {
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

                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Button {
                    copyAgentPrompt()
                } label: {
                    HStack(spacing: 4) {
                        AppIcon(
                            didCopyAgentPrompt ? "checkmark" : "doc.on.doc",
                            size: 12,
                            tint: didCopyAgentPrompt ? AppTheme.Status.positive : AppIconTint.ink
                        )
                        Text("Copy Prompt for Your Agent")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(Text("Copy a ready-to-paste integration prompt for Claude Code, Codex, OpenClaw, or Pi."))

                if didCopyAgentPrompt {
                    Text("Copied ✓")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.Status.positive)
                        .transition(.opacity)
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
            .padding(.leading, 42)
            .animation(.easeOut(duration: 0.16), value: didCopyAgentPrompt)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGroupedCard()
    }

    private func copyAgentPrompt() {
        let prompt = MurmurAgentPromptBuilder.buildCurrentPrompt()
        _ = ClipboardManager.copyToClipboard(prompt)
        copyFeedbackTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            didCopyAgentPrompt = true
        }
        copyFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                didCopyAgentPrompt = false
            }
        }
    }
}

// MARK: - Dark Obsidian Live Voice Stage

struct OnboardingMatrixWaveStageCard: View {
    let phase: MatrixWavePhase
    @Binding var texture: MatrixWaveTexture
    let audioMeterProvider: () -> AudioMeter
    let statusText: String
    let recordingStartedAt: Date?

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
    }

    private var statusDotColor: Color {
        switch phase {
        case .recording:
            return AppTheme.Status.error
        case .transcribing, .enhancing:
            return Color.white.opacity(0.92)
        case .settled:
            return Color.white.opacity(0.75)
        case .idle:
            return Color.white.opacity(0.28)
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MatrixWaveView(
                phase: phase,
                texture: texture,
                presentation: .stageCard,
                audioMeterProvider: audioMeterProvider,
                statusText: statusText,
                prefersSubtleAmbientWave: true
            )

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                        .shadow(color: phase == .recording || phase.isProcessing ? statusDotColor.opacity(0.7) : .clear, radius: 5)

                    stageTimer
                }

                textureSwitcher
            }
            .padding(.top, 14)
            .padding(.trailing, 16)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 128)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.094, green: 0.094, blue: 0.106),
                    Color(red: 0.067, green: 0.067, blue: 0.078),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.14),
                        Color.white.opacity(0.055),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.75
            )
        )
        .shadow(color: Color.black.opacity(0.24), radius: 12, x: 0, y: 5)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var stageTimer: some View {
        if phase == .recording, let recordingStartedAt {
            TimelineView(.periodic(from: recordingStartedAt, by: 1)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(recordingStartedAt)))
                Text(String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.62))
            }
        } else {
            Text(phaseLabel)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white.opacity(phase.isProcessing ? 0.68 : 0.38))
        }
    }

    private var phaseLabel: String {
        switch phase {
        case .recording:
            return "0:00"
        case .transcribing:
            return "ASR"
        case .enhancing:
            return "POLISH"
        case .settled:
            return "OK"
        case .idle:
            return "READY"
        }
    }

    private var textureSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(MatrixWaveTexture.allCases) { option in
                Button {
                    texture = option
                } label: {
                    Text(label(for: option))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(texture == option ? Color.white : Color.white.opacity(0.48))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(texture == option ? Color.white.opacity(0.14) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5)
                )
        )
    }

    private func label(for option: MatrixWaveTexture) -> String {
        switch option {
        case .hybrid:
            return String(localized: "Wave")
        case .ascii:
            return "ASCII"
        case .dotMatrix:
            return String(localized: "Matrix")
        }
    }
}
