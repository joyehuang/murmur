import SwiftUI

// MARK: - Icon Toggle Button

struct RecorderToggleButton: View {
    let isEnabled: Bool
    let icon: String
    let disabled: Bool
    let action: () -> Void

    @State private var isHovered = false

    init(isEnabled: Bool, icon: String, disabled: Bool = false, action: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.icon = icon
        self.disabled = disabled
        self.action = action
    }

    private var isEmoji: Bool {
        !icon.contains(".") && !icon.contains("-") && icon.unicodeScalars.contains { !$0.isASCII }
    }

    var body: some View {
        Button(action: action) {
            Group {
                if isEmoji {
                    Text(icon).font(.title3)
                } else {
                    AppIcon(icon, size: 15, tint: iconTint, isActive: isHovered && !disabled)
                }
            }
            .foregroundColor(disabled ? AppTheme.OnDark.textDisabled : (isEnabled ? AppTheme.OnDark.text : AppTheme.OnDark.textTertiary))
            .frame(minWidth: 26, minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(disabled)
        .onHover { isHovered = $0 }
    }

    private var iconTint: Color {
        if disabled { return AppIconTint.onAccent.opacity(0.35) }
        return isEnabled ? AppIconTint.onAccent : AppIconTint.onAccent.opacity(0.66)
    }
}

// MARK: - Record Button

struct RecorderRecordButton: View {
    let recordingState: RecordingState
    let action: () -> Void

    @State private var isHovered = false

    private var visualState: VisualState {
        switch recordingState {
        case .idle, .starting, .busy:
            return .ready
        case .recording:
            return .recording
        case .transcribing, .enhancing:
            return .processing
        }
    }

    private var isDisabled: Bool {
        recordingState == .busy
    }

    var body: some View {
        Button(action: action) {
            buttonFace
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .help(accessibilityLabel)
        .accessibilityLabel(Text(accessibilityLabel))
    }

    private var buttonFace: some View {
        ZStack {
            Circle()
                .fill(colors.surface)
                .overlay(
                    Circle()
                        .strokeBorder(colors.border, lineWidth: 0.6)
                )

            stateMark
        }
        .frame(width: 21, height: 21)
        .frame(minWidth: 26, minHeight: 26)
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.16), value: visualState)
    }

    private var colors: StateColors {
        switch visualState {
        case .ready:
            return StateColors(
                surface: AppTheme.HUD.inactiveSurface,
                border: AppTheme.HUD.inactiveBorder,
                mark: AppTheme.HUD.inactiveMark
            )
        case .recording:
            let red = AppTheme.Status.error
            return StateColors(
                surface: red.opacity(0.92),
                border: red.opacity(0.98),
                mark: AppTheme.OnDark.text
            )
        case .processing:
            if isHovered {
                return StateColors(
                    surface: AppTheme.Status.error.opacity(0.24),
                    border: AppTheme.Status.error.opacity(0.72),
                    mark: AppTheme.OnDark.text
                )
            }
            return StateColors(
                surface: AppTheme.OnDark.fill,
                border: AppTheme.OnDark.fillStrong,
                mark: AppTheme.OnDark.textSecondary
            )
        }
    }

    @ViewBuilder
    private var stateMark: some View {
        switch visualState {
        case .ready, .recording:
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .fill(colors.mark)
                .frame(width: 8, height: 8)
        case .processing:
            if isHovered {
                AppIcon("xmark", size: 10, tint: AppIconTint.onAccent, strokeWidth: 2.4)
            } else {
                ProcessingIndicator(color: colors.mark)
            }
        }
    }

    private var accessibilityLabel: String {
        switch recordingState {
        case .idle:
            return String(localized: "Start recording")
        case .starting:
            return String(localized: "Cancel Recording")
        case .recording:
            return String(localized: "Stop recording")
        case .transcribing, .enhancing:
            return String(localized: "Cancel transcription")
        case .busy:
            return String(localized: "Recorder unavailable")
        }
    }

    private enum VisualState: Equatable {
        case ready
        case recording
        case processing
    }

    private struct StateColors {
        let surface: Color
        let border: Color
        let mark: Color
    }
}

// MARK: - Close Button

struct RecorderCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(AppTheme.OnDark.fill)
                    .overlay(
                        Circle()
                            .strokeBorder(AppTheme.OnDark.fillStrong, lineWidth: 0.6)
                    )

                AppIcon("xmark", size: 11, tint: AppIconTint.onAccent.opacity(0.85), strokeWidth: 2.4)
            }
            .frame(width: 21, height: 21)
            .frame(minWidth: 26, minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Close")
    }
}

// MARK: - Processing Indicator

struct ProcessingIndicator: View {
    let color: Color

    var body: some View {
        LayerSpinner(color: color, lineWidth: 1.5, trim: 0.1...0.9, period: 1)
            .frame(width: 12, height: 12)
    }
}

// MARK: - Progress Dot Animation

struct ProgressAnimation: View {
    let color: Color
    let animationSpeed: Double

    private let dotCount = 5
    private let dotSize: CGFloat = 3
    private let dotSpacing: CGFloat = 2

    @State private var startDate = Date()

    init(color: Color = .white, animationSpeed: Double = 0.3) {
        self.color = color
        self.animationSpeed = animationSpeed
    }

    var body: some View {
        let interval = max(animationSpeed, 0.05)
        TimelineView(.periodic(from: startDate, by: interval)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(startDate))
            let step = Int(elapsed / interval) % (dotCount + 2)
            let currentDot = step > dotCount ? -1 : step

            HStack(spacing: dotSpacing) {
                ForEach(0..<dotCount, id: \.self) { index in
                    RoundedRectangle(cornerRadius: dotSize / 2)
                        .fill(color.opacity(index <= currentDot ? 0.85 : 0.25))
                        .frame(width: dotSize, height: dotSize)
                }
            }
        }
        .onAppear { startDate = Date() }
    }
}

// MARK: - Mode Button

struct RecorderModeButton: View {
    @ObservedObject private var modeManager = ModeManager.shared
    let buttonSize: CGFloat
    let padding: EdgeInsets

    @State private var isPopoverPresented = false
    @State private var isHoveringButton: Bool = false
    @State private var isHoveringPopover: Bool = false
    @State private var dismissWorkItem: DispatchWorkItem?

    init(buttonSize: CGFloat = 28, padding: EdgeInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 7)) {
        self.buttonSize = buttonSize
        self.padding = padding
    }

    var body: some View {
        RecorderToggleButton(
            isEnabled: !modeManager.enabledConfigurations.isEmpty,
            icon: modeManager.enabledConfigurations.isEmpty
                ? "square.grid.2x2" : (modeManager.currentEffectiveConfiguration?.icon.value ?? "square.grid.2x2"),
            disabled: modeManager.enabledConfigurations.isEmpty
        ) {
            isPopoverPresented.toggle()
        }
        .frame(minWidth: max(buttonSize, 26), minHeight: 26)
        .contentShape(Rectangle())
        .padding(padding)
        .onHover {
            isHoveringButton = $0
            syncPopoverVisibility()
        }
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            ModePopover()
                .onHover {
                    isHoveringPopover = $0
                    syncPopoverVisibility()
                }
        }
    }

    private func syncPopoverVisibility() {
        if isHoveringButton || isHoveringPopover {
            dismissWorkItem?.cancel()
            dismissWorkItem = nil
            isPopoverPresented = true
        } else {
            dismissWorkItem?.cancel()
            let work = DispatchWorkItem { [isPopoverPresentedBinding = $isPopoverPresented] in
                isPopoverPresentedBinding.wrappedValue = false
            }
            dismissWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }
}

// MARK: - Murmur Toggle Button

/// Marks the current recording as a murmur: saved to Murmurs instead of pasted.
/// Per recording only; it resets when the next recording starts.
struct RecorderMurmurButton: View {
    @ObservedObject private var captureState = MurmurCaptureState.shared
    let buttonSize: CGFloat

    var body: some View {
        Button {
            captureState.toggle()
        } label: {
            AppIcon(
                captureState.isArmed ? "text.bubble.fill" : "text.bubble",
                size: 15,
                tint: captureState.isArmed ? AppIconTint.amber : AppIconTint.onAccent.opacity(0.66),
                isActive: captureState.isArmed
            )
                .scaleEffect(captureState.isArmed ? 1.08 : 1)
                .animation(.easeOut(duration: 0.12), value: captureState.isArmed)
                .frame(minWidth: max(buttonSize, 26), minHeight: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .help(captureState.isArmed
            ? String(localized: "Murmur: kept, not pasted (click again to paste as usual)")
            : String(localized: "Click to keep this one in Murmurs instead of pasting"))
        .accessibilityLabel(Text(captureState.isArmed ? String(localized: "Murmur Mode On") : String(localized: "Switch to Murmur")))
    }
}

// MARK: - Live Transcript View

struct LiveTranscriptView: View {
    let text: String

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                Text(text)
                    .font(.callout)
                    .foregroundColor(AppTheme.OnDark.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .id("bottom")
            }
            .frame(height: 56)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.18),
                        .init(color: .black, location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: text) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
        .transaction { $0.disablesAnimations = true }
    }
}

// MARK: - Recorder Status Display

struct RecorderStatusDisplay: View {
    let currentState: RecordingState
    let audioMeterProvider: () -> AudioMeter
    let menuBarHeight: CGFloat?
    let recordingStartedAt: Date?

    init(
        currentState: RecordingState,
        audioMeterProvider: @escaping () -> AudioMeter,
        menuBarHeight: CGFloat? = nil,
        recordingStartedAt: Date? = nil
    ) {
        self.currentState = currentState
        self.audioMeterProvider = audioMeterProvider
        self.menuBarHeight = menuBarHeight
        self.recordingStartedAt = recordingStartedAt
    }

    var body: some View {
        Group {
            if currentState == .enhancing {
                ProcessingStatusDisplay(mode: .enhancing, color: AppTheme.OnDark.text).transition(.opacity)
            } else if currentState == .transcribing {
                ProcessingStatusDisplay(mode: .transcribing, color: AppTheme.OnDark.text).transition(.opacity)
            } else if currentState == .recording {
                HStack(spacing: 0) {
                    AudioVisualizer(
                        audioMeterProvider: audioMeterProvider,
                        color: AppTheme.OnDark.text,
                        isActive: true
                    )
                    .scaleEffect(y: menuBarHeight != nil ? min(1.0, (menuBarHeight! - 8) / 25) : 1.0, anchor: .center)

                    if let recordingStartedAt {
                        RecordingDurationBadge(startedAt: recordingStartedAt)
                    }
                }
                .transition(.opacity)
            } else {
                StaticVisualizer(color: AppTheme.OnDark.text)
                    .scaleEffect(y: menuBarHeight != nil ? min(1.0, (menuBarHeight! - 8) / 25) : 1.0, anchor: .center)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: currentState)
    }
}

private struct RecordingDurationBadge: View {
    let startedAt: Date
    private static let visibilityThreshold = 30

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            let elapsed = Int(max(0, context.date.timeIntervalSince(startedAt)))
            if elapsed >= Self.visibilityThreshold {
                Text(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(AppTheme.OnDark.textTertiary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, 5)
                    .transition(.opacity)
            }
        }
    }
}

// MARK: - Assistant Response Panel

struct AssistantPanelView: View {
    @ObservedObject var session: AssistantSession
    let liveFollowUpText: String
    let onSend: (String) -> Void

    @State private var draftMessage = ""
    @FocusState private var isFollowUpFieldFocused: Bool

    private let horizontalPadding: CGFloat = 20
    private let followUpTextColor = AppTheme.OnDark.textSecondary

    private var statusText: String? {
        switch session.phase {
        case .responding, .sendingFollowUp:
            return String(localized: "Thinking")
        case .failed(let message):
            return message
        case .inactive, .ready:
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            messageList
            followUpRow
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 10)
        .frame(height: 320)
        .onAppear(perform: focusFollowUpFieldIfAvailable)
        .onChange(of: session.phase) {
            focusFollowUpFieldIfAvailable()
        }
    }

    private var fullConversationText: String {
        session.messages.map { msg in
            let prefix = msg.role == .user ? String(localized: "You") : String(localized: "Assistant")
            return "\(prefix): \(msg.content)"
        }.joined(separator: "\n\n")
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 8) {
                    ForEach(session.messages) { message in
                        AssistantMessageBubble(message: message)
                            .id(message.id)
                    }

                    if let statusText {
                        Text(statusText)
                            .font(.subheadline)
                            .foregroundColor(AppTheme.OnDark.textTertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("status")
                    }
                }
                .padding(.vertical, 2)
                .overlay(alignment: .topLeading) {
                    if !session.messages.isEmpty {
                        CopyIconButton(textToCopy: fullConversationText)
                            .scaleEffect(0.72)
                    }
                }
            }
            .onChange(of: session.messages.count) {
                scrollToBottom(proxy)
            }
            .onChange(of: session.phase) {
                scrollToBottom(proxy)
            }
        }
    }

    private var followUpRow: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                if shouldShowLiveFollowUpText {
                    Text(liveFollowUpText)
                        .font(.callout)
                        .foregroundStyle(followUpTextColor)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .allowsHitTesting(false)
                }

                TextField("", text: $draftMessage)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(followUpTextColor)
                    .tint(followUpTextColor)
                    .disabled(!session.canSendFollowUp)
                    .focused($isFollowUpFieldFocused)
                    .onSubmit(sendDraftMessage)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(AppTheme.OnDark.fillSubtle)
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous))

            Button(action: sendDraftMessage) {
                AppIcon(
                    "paperplane.fill",
                    size: 13,
                    tint: canSendDraft ? AppIconTint.slate : AppIconTint.onAccent.opacity(0.35),
                    strokeWidth: 2.2
                )
                    .frame(width: 24, height: 24)
                    .background(canSendDraft ? AppTheme.OnDark.textSecondary : AppTheme.OnDark.fillSubtle)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSendDraft)
            .help("Send follow up")
        }
    }

    private var shouldShowLiveFollowUpText: Bool {
        draftMessage.isEmpty && !liveFollowUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSendDraft: Bool {
        session.canSendFollowUp && !draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendDraftMessage() {
        let trimmed = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session.canSendFollowUp, !trimmed.isEmpty else { return }
        draftMessage = ""
        onSend(trimmed)
        focusFollowUpFieldIfAvailable()
    }

    private func focusFollowUpFieldIfAvailable() {
        guard session.canSendFollowUp else { return }
        DispatchQueue.main.async {
            isFollowUpFieldFocused = true
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.18)) {
                if let last = session.messages.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                } else {
                    proxy.scrollTo("status", anchor: .bottom)
                }
            }
        }
    }
}

private struct AssistantMessageBubble: View {
    let message: AssistantDisplayMessage

    private var isUser: Bool {
        message.role == .user
    }

    var body: some View {
        HStack {
            if isUser {
                Spacer(minLength: 36)
            }

            MarkdownContentView(
                message.content,
                fontSize: 12,
                foregroundColor: isUser ? AppTheme.OnDark.text : AppTheme.OnDark.textSecondary,
                alignment: .leading
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(isUser ? AppTheme.OnDark.fill : AppTheme.OnDark.fillSubtle)
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                if !isUser {
                    CopyIconButton(textToCopy: message.content)
                        .scaleEffect(0.72)
                        .padding(0)
                }
            }
            .help(isUser ? message.content : "")

            if !isUser {
                Spacer(minLength: 36)
            }
        }
    }
}
