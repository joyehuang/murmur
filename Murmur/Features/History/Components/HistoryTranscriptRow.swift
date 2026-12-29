import SwiftData
import SwiftUI

// MARK: - Colours

enum HistoryInboxColors {
    static let separator = AppTheme.Border.subtle
    static let hover = AppTheme.Surface.subtle
    static let selection = AppTheme.Surface.card
    static let checkboxFill = AppTheme.Surface.control
}

// MARK: - Day Heading

struct HistoryDayHeading: View {
    let section: HistoryDaySection

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(section.title)
                .font(.headline)
                .foregroundStyle(AppTheme.Text.primary)
            Spacer(minLength: 8)
            Text(summary)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(AppTheme.Text.muted)
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var summary: AttributedString {
        var text = AttributedString(localized: "^[\(section.items.count) recording](inflect: true)")
        let duration = section.totalDuration
        if duration >= 1 {
            text += AttributedString(" · " + HistoryFormat.totalDuration(duration))
        }
        return text
    }
}

// MARK: - Day Group

/// A short run of rows in one card. Scrolling lists use `historyCardSlice` on each row instead.
struct HistoryDayGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .appGroupedCard()
    }
}

/// One row's part of a day's card, so each row can be its own item in a lazy list.
private struct HistoryCardSlice: ViewModifier {
    let isFirst: Bool
    let isLast: Bool

    private let radius = AppTheme.Radius.xlarge

    func body(content: Content) -> some View {
        content
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: isFirst ? radius : 0,
                    bottomLeadingRadius: isLast ? radius : 0,
                    bottomTrailingRadius: isLast ? radius : 0,
                    topTrailingRadius: isFirst ? radius : 0,
                    style: .continuous
                )
            )
            .background {
                // The whole card runs past the row's open edges and is cut to the row, so slices meet without seams.
                AppGroupedCardBackground(cornerRadius: radius)
                    .padding(.top, isFirst ? 0 : -radius * 2)
                    .padding(.bottom, isLast ? 0 : -radius * 2)
                    .mask {
                        Rectangle()
                            .padding(.horizontal, -6)
                            .padding(.top, isFirst ? -6 : 0)
                            .padding(.bottom, isLast ? -6 : 0)
                    }
                    // The mask only hides the overhang; it would still take clicks and hover from the rows next to it.
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func historyCardSlice(isFirst: Bool, isLast: Bool) -> some View {
        modifier(HistoryCardSlice(isFirst: isFirst, isLast: isLast))
    }
}

// MARK: - Row

/// One recording row for History and Quick History; optional callbacks add actions.
struct HistoryTranscriptRow: View {
    let transcription: Transcription
    var showsSeparator = false
    var isSelected = false
    var isSelecting = false
    var isHighlighted = false
    var onToggleCheck: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onPaste: (() -> Void)? = nil
    var linkedMurmurKind: MurmurKind? = nil
    /// A click anywhere on the row outside its buttons.
    let onOpen: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @State private var didCopy = false
    @State private var isCopyHovered = false

    private var state: HistoryEntryState { transcription.historyEntryState }
    private var failed: Bool { state.isUntranscribed }

    private var lines: (title: String, preview: String) {
        if failed {
            let title = state == .failed ? String(localized: "Couldn’t transcribe") : String(localized: "Canceled")
            let preview = transcription.availableHistoryAudioURL != nil
                ? String(localized: "The audio was kept, so you can try again.")
                : String(localized: "Audio unavailable")
            return (title, preview)
        }
        let rowLines = transcription.historyRowLines
        return (rowLines.original, rowLines.enhanced)
    }

    var body: some View {
        let lines = self.lines

        HStack(spacing: 12) {
            icon

            VStack(alignment: .leading, spacing: 3) {
                Text(lines.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(failed ? state.tint : AppTheme.Text.primary)
                    .lineLimit(1)
                if linkedMurmurKind != nil || !lines.preview.isEmpty {
                    HStack(spacing: 6) {
                        if let linkedMurmurKind {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(linkedMurmurKind.color)
                                    .frame(width: 6, height: 6)
                                Text(linkedMurmurKind.title)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AppTheme.Text.secondary)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(AppTheme.Surface.subtle))
                        }
                        if !lines.preview.isEmpty {
                            Text(lines.preview)
                                .font(.callout)
                                .foregroundStyle(AppTheme.Text.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Always visible, and left of the time so the times stay in one column.
            if !failed {
                copyButton
            } else if transcription.availableHistoryAudioURL != nil {
                HistoryRetryButton(transcription: transcription)
            }

            VStack(alignment: .trailing, spacing: 4) {
                Text(transcription.timestamp, format: .dateTime.hour().minute())
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.Text.secondary)

                HStack(spacing: 6) {
                    SourceDeviceBadge(device: transcription.historySourceDevice)
                    Text(transcription.duration > 0 ? HistoryFormat.clock(transcription.duration) : " ")
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(AppTheme.Text.muted)
                        .help(transcription.serverTimingSummary.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
                }
                .frame(height: 22)
            }
            .frame(minWidth: 40, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(rowFill)
        .overlay(alignment: .top) {
            if showsSeparator && !isHovered && !isSelected && !isHighlighted {
                Rectangle()
                    .fill(HistoryInboxColors.separator)
                    .frame(height: 1)
                    .padding(.leading, 58)
                    .padding(.trailing, 14)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .pointerStyle(.link)
        .contextMenu {
            Button("Open Details", action: onOpen)
            if !failed {
                if let onPaste {
                    Button("Paste", action: onPaste)
                }
                Button("Copy", action: copy)
            }
            if let onToggleCheck {
                Button(isSelected ? "Deselect" : "Select", action: onToggleCheck)
            }
            if let audioURL = transcription.availableHistoryAudioURL {
                Button("Show in Finder") {
                    HistoryDetailActions.revealInFinder(audioURL)
                }
            }
            if let onDelete {
                Divider()
                Button("Delete…", role: .destructive, action: onDelete)
            }
        }
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                isHovered = hovering
            }
        }
        // A sheet over the list swallows the exit event, which would leave the row highlighted.
        .onChange(of: isEnabled) { _, isEnabled in
            if !isEnabled { isHovered = false }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(lines.title)
        .accessibilityAddTraits(isSelected || isHighlighted ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onOpen)
        .accessibilityAction(named: "Open details", onOpen)
        .accessibilityAction(named: isSelected ? "Deselect" : "Select") { onToggleCheck?() }
    }

    private var rowFill: Color {
        if isSelected || isHighlighted { return HistoryInboxColors.selection }
        return isHovered ? HistoryInboxColors.hover : .clear
    }

    @ViewBuilder
    private var icon: some View {
        // Only a checkbox once something is selected; before that it opens the entry like the rest of the row.
        if isSelecting, let onToggleCheck {
            Button(action: onToggleCheck) {
                iconContent
            }
            .buttonStyle(.plain)
            .help(isSelected ? "Deselect" : "Select")
            .accessibilityLabel(isSelected ? "Deselect" : "Select")
        } else {
            iconContent
                .accessibilityHidden(true)
        }
    }

    private var iconContent: some View {
        ZStack {
            // The checkbox is smaller than the icon spot, centred in it, so rows don't shift.
            if isSelected {
                Circle()
                    .fill(AppTheme.Accent.primary)
                    .frame(width: 20, height: 20)
                AppIcon("checkmark", size: 11, tint: AppIconTint.onAccent)
            } else if isSelecting {
                Circle()
                    .fill(HistoryInboxColors.checkboxFill)
                    .frame(width: 20, height: 20)
                Circle()
                    .strokeBorder(AppTheme.Border.control, lineWidth: 1.5)
                    .frame(width: 20, height: 20)
            } else if failed {
                Circle()
                    .fill(state.tint.opacity(0.14))
                AppIcon("exclamationmark", size: 16, tint: state == .failed ? AppIconTint.danger : AppIconTint.neutral, isActive: isHovered)
            } else {
                AppCardBackground(isSelected: false, cornerRadius: AppTheme.Radius.large)
                modeGlyph
            }
        }
        .frame(width: 32, height: 32)
        .contentShape(Circle())
    }

    @ViewBuilder
    private var modeGlyph: some View {
        if let icon = transcription.recordedHistoryModeIcon {
            ModeIconView(icon: icon, size: icon.kind == .emoji ? 17 : 13)
        } else {
            AppIcon("waveform", size: 16, tint: AppIconTint.slate, isActive: isHovered)
        }
    }

    private var copyButton: some View {
        Button(action: copy) {
            ZStack {
                AppIcon("doc.on.doc", size: 13, tint: AppIconTint.neutral, isActive: isCopyHovered)
                    .scaleEffect(didCopy ? 0.5 : 1)
                    .opacity(didCopy ? 0 : 1)
                AppIcon("checkmark", size: 12, tint: AppIconTint.ink)
                    .scaleEffect(didCopy ? 1 : 0.5)
                    .opacity(didCopy ? 1 : 0)
            }
            .frame(width: 24, height: 24)
            .modifier(GlassCircleBackground(isActive: false))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)
        .onHover { isCopyHovered = $0 }
        .help("Copy transcription")
        .accessibilityLabel(didCopy ? "Copied" : "Copy transcription")
    }

    private func copy() {
        _ = ClipboardManager.copyToClipboard(transcription.preferredHistoryText)
        CopyFeedback.flash(
            $didCopy,
            showing: reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82),
            hiding: reduceMotion ? nil : .easeInOut(duration: 0.25)
        )
    }
}

/// Transcribes a failed recording again with the current mode, right from its row.
private struct HistoryRetryButton: View {
    let transcription: Transcription

    @EnvironmentObject private var engine: MurmurEngine
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var retranscriber = HistoryRetranscriber.shared

    var body: some View {
        let isRunning = retranscriber.isRunning(transcription)

        // Not disabled while running: a click on a disabled button would open the row instead.
        Button {
            retranscriber.start(transcription, engine: engine, modelContext: modelContext)
        } label: {
            HStack(spacing: 6) {
                if isRunning {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    AppIcon("arrow.clockwise", size: 13, tint: AppIconTint.slate)
                }
                Text(isRunning ? "Transcribing…" : "Retry")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(AppTheme.Text.primary)
            }
            .fixedSize()
        }
        .glassSecondaryButton(.regular)
        .pointerStyle(.default)
        .help("Transcribe again")
    }
}
