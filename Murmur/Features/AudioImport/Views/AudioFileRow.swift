import SwiftUI

struct AudioFileRow: View {
    @ObservedObject var item: AudioFileQueueItem
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onRemove: () -> Void
    let onRetry: () -> Void

    @State private var showsOriginal = false
    @State private var showsChanges = false
    @State private var changes: [HistoryDiffLine]?

    /// The result to read and copy: the enhanced text if enhancement worked, else the original.
    private var finalText: String {
        item.transcription?.preferredHistoryText ?? ""
    }

    // One stack so the list treats an expanded transcript as a single row.
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch item.status {
            case .pending:
                pendingRow
            case .processing(let phase):
                processingRow(phase: phase)
            case .completed:
                completedRows
            case .failed(let message):
                failedRow(message: message)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Pending

    private var pendingRow: some View {
        HStack(spacing: 10) {
            AppIcon("clock", size: 15, tint: AppIconTint.amber)
                .frame(width: 18)

            Text(item.filename)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            Text("Waiting")
                .font(.caption)
                .foregroundColor(AppTheme.Text.secondary)

            Button {
                onRemove()
            } label: {
                AppIcon("xmark.circle.fill", size: 15, tint: AppIconTint.neutral)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Processing

    private func processingRow(phase: QueueItemStatus.ProcessingPhase) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 18)

            Text(item.filename)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            Text(LocalizedStringKey(phase.rawValue))
                .font(.caption)
                .foregroundColor(AppTheme.Accent.primary)
        }
    }

    // MARK: - Completed

    @ViewBuilder
    private var completedRows: some View {
        HStack(spacing: 10) {
            AppIcon("checkmark.circle.fill", size: 15, tint: AppIconTint.ink)
                .frame(width: 18)

            Text(item.filename)
                .foregroundColor(AppTheme.Text.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            if !isExpanded, item.transcription != nil {
                Text(finalText)
                    .foregroundColor(AppTheme.Text.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if let transcription = item.transcription {
                HStack(spacing: 2) {
                    CopyIconButton(textToCopy: finalText)
                    SaveIconButton(
                        textToSave: finalText,
                        suggestedBaseName: item.url.deletingPathExtension().lastPathComponent
                    )
                }

                if transcription.duration > 0 {
                    Text(formatDuration(transcription.duration))
                        .font(.caption.weight(.medium))
                        .foregroundColor(AppTheme.Text.secondary)
                }
            }

            AppIcon("chevron.right", size: 10, tint: AppIconTint.neutral)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .animation(.easeInOut(duration: 0.2), value: isExpanded)
        }
        .contentShape(Rectangle())
        .onTapGesture { onToggleExpand() }

        if isExpanded, let transcription = item.transcription {
            transcriptDetail(transcription)
        }
    }

    @ViewBuilder
    private func transcriptDetail(_ transcription: Transcription) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let enhanced = transcription.enhancedHistoryText {
                if showsOriginal {
                    originalBlock(transcription.text)
                        .transition(.opacity)
                }

                if showsChanges, let changes {
                    TranscriptChangesView(changes: changes)
                } else {
                    MarkdownContentView(enhanced, fontSize: 15, foregroundColor: AppTheme.Text.primary)
                }

                HStack(spacing: 14) {
                    JournalLink(
                        showsOriginal ? "Hide" : "What you said",
                        systemImage: "text.quote",
                        isActive: showsOriginal
                    ) {
                        withAnimation(.easeOut(duration: 0.16)) { showsOriginal.toggle() }
                    }
                    .help("Show the transcript before enhancement")

                    JournalLink(
                        showsChanges ? "Hide changes" : "Show changes",
                        systemImage: "plus.forwardslash.minus",
                        isActive: showsChanges
                    ) {
                        if changes == nil {
                            changes = HistoryTextDiff.lines(from: transcription.text, to: enhanced)
                        }
                        withAnimation(.easeOut(duration: 0.16)) { showsChanges.toggle() }
                    }
                    .help("Show what enhancement changed")
                }
            } else {
                MarkdownContentView(transcription.text, fontSize: 15, foregroundColor: AppTheme.Text.primary)

                // Enhancement ran but failed; its message explains why only the original is shown.
                if let failure = transcription.historyEnhancementDetailText {
                    Label {
                        Text(failure)
                    } icon: {
                        AppIcon("exclamationmark.triangle.fill", size: 11, tint: AppIconTint.danger)
                    }
                        .font(.caption)
                        .foregroundStyle(AppTheme.Status.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 12) {
                if let model = transcription.transcriptionModelName {
                    Label {
                        Text(model)
                    } icon: {
                        AppIcon("cpu", size: 11, tint: AppIconTint.neutral)
                    }
                }
                if let prompt = transcription.promptName {
                    Label {
                        Text(prompt)
                    } icon: {
                        AppIcon("sparkles", size: 11, tint: AppIconTint.neutral)
                    }
                }
            }
            .font(.caption)
            .foregroundColor(AppTheme.Text.secondary)
        }
        .padding(.leading, 28)
    }

    private func originalBlock(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Original")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.Text.muted)
            Text(text)
                .font(.body)
                .lineSpacing(3)
                .foregroundStyle(AppTheme.Text.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                .fill(AppTheme.Surface.subtle)
        )
    }

    // MARK: - Failed

    private func failedRow(message: String) -> some View {
        HStack(spacing: 10) {
            AppIcon("exclamationmark.circle.fill", size: 15, tint: AppIconTint.danger)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(message)
                    .font(.caption)
                    .foregroundColor(AppTheme.Status.error.opacity(0.80))
                    .lineLimit(2)
            }

            Spacer()

            Button {
                onRetry()
            } label: {
                Label {
                    Text("Retry")
                } icon: {
                    AppIcon("arrow.counterclockwise", size: 13, tint: AppIconTint.slate)
                }
            }
            .glassSecondaryButton()
        }
    }

    // MARK: - Helpers

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
