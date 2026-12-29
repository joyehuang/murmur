import SwiftUI

struct QuickHistoryView: View {
    @ObservedObject var viewModel: QuickHistoryViewModel
    let onPaste: (QuickHistoryItem) -> Void
    let onRunCommand: (MurmurLauncherCommand) -> Void
    let onSaveMurmur: (String) -> Void
    let onRecordVoiceMurmur: () -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isSearchFocused: Bool

    private var hasSearchQuery: Bool {
        !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasAnyResults: Bool {
        !viewModel.matchingCommands.isEmpty || !viewModel.filteredItems.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.isComposingMurmur {
                QuickMurmurComposeView(
                    onBack: {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                            viewModel.isComposingMurmur = false
                        }
                    },
                    onSave: { text in
                        onSaveMurmur(text)
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                            viewModel.isComposingMurmur = false
                            viewModel.clearSearch()
                        }
                    },
                    onRecordVoice: onRecordVoiceMurmur
                )
            } else if viewModel.isShowingDetail {
                detailView
            } else {
                launcherView
            }
        }
        .frame(width: 680, height: 500)
        .background(AppSurfaceBackground())
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                .strokeBorder(AppTheme.Border.control.opacity(0.55), lineWidth: 1)
        }
        .onAppear {
            DispatchQueue.main.async {
                isSearchFocused = true
            }
        }
        .onChange(of: viewModel.isShowingDetail) { _, isShowingDetail in
            if !viewModel.isComposingMurmur {
                isSearchFocused = !isShowingDetail
            }
            if !isShowingDetail {
                viewModel.isShowingInfo = false
            }
        }
        .onChange(of: viewModel.isComposingMurmur) { _, isComposing in
            if !isComposing && !viewModel.isShowingDetail {
                DispatchQueue.main.async {
                    isSearchFocused = true
                }
            }
        }
    }

    private var launcherView: some View {
        QuickPanelScaffold {
            if !hasAnyResults {
                HistoryEmptyState(
                    hasSearchQuery: hasSearchQuery,
                    emptyMessage: "Your recent dictations and murmurs will appear here."
                )
            } else {
                resultsList
            }
        } header: {
            searchHeader
        } footer: {
            keyboardHints
        }
    }

    private var searchHeader: some View {
        HStack(spacing: 12) {
            AppIcon("magnifyingglass", size: 15, tint: AppIconTint.neutral)

            TextField("Search history or commands...", text: $viewModel.searchText)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($isSearchFocused)
                .lineLimit(1)
                .frame(minWidth: 220, maxWidth: .infinity)

            if viewModel.isSearching {
                ProgressView()
                    .controlSize(.small)
            }

            HistoryWindowDragArea()
                .frame(width: 24, height: QuickPanelMetrics.headerHeight)

            Button {
                if let settingsCommand = MurmurLauncherCommand.all.first(where: { $0.id == .openSettings }) {
                    onRunCommand(settingsCommand)
                }
            } label: {
                AppIcon("gearshape", size: 14, tint: AppIconTint.neutral)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Open Settings (⌘,)")

            QuickPanelEscapeButton(help: "Dismiss", action: onDismiss)
        }
        .padding(.horizontal, 18)
        .frame(height: QuickPanelMetrics.headerHeight)
    }

    /// Unified Raycast-style list: matching commands on top, followed by dictations + murmurs grouped by day.
    private var resultsList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !viewModel.matchingCommands.isEmpty {
                        commandsSection
                    }

                    ForEach(QuickHistoryListEntry.entries(for: viewModel.filteredItems)) { entry in
                        switch entry {
                        case .heading(let section):
                            QuickHistoryDayHeading(section: section)
                        case .row(let item, let isFirst, let isLast):
                            rowView(for: item, isFirst: isFirst, isLast: isLast)
                                .historyCardSlice(isFirst: isFirst, isLast: isLast)
                                .padding(.bottom, isLast ? 16 : 0)
                                .id(item.id)
                                .onAppear {
                                    viewModel.loadMoreIfNeeded(for: item.id)
                                }
                        }
                    }

                    if viewModel.hasMore {
                        HStack {
                            Spacer()
                            Button("Load more") {
                                viewModel.loadMore()
                            }
                            .glassSecondaryButton(.regular)
                            Spacer()
                        }
                        .padding(.top, 4)
                        .padding(.bottom, 8)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, HistoryLayout.listTopInset)
                .padding(.bottom, HistoryLayout.listBottomInset)
            }
            .scrollIndicators(.never)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: viewModel.keyboardSelectionID) { _, selectedID in
                guard let selectedID else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                    proxy.scrollTo(selectedID, anchor: .center)
                }
            }
        }
    }

    private var commandsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Commands")
                    .font(.headline)
                    .foregroundStyle(AppTheme.Text.primary)
                Spacer(minLength: 8)
                Text("\(viewModel.matchingCommands.count)")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.Text.muted)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)

            ForEach(Array(viewModel.matchingCommands.enumerated()), id: \.element.id) { index, command in
                let isFirst = index == 0
                let isLast = index == viewModel.matchingCommands.count - 1
                LauncherCommandRow(
                    command: command,
                    showsSeparator: !isFirst,
                    isHighlighted: viewModel.selectedID == command.selectionID,
                    onRun: { onRunCommand(command) }
                )
                .historyCardSlice(isFirst: isFirst, isLast: isLast)
                .padding(.bottom, isLast ? 16 : 0)
                .id(command.selectionID)
            }
        }
    }

    @ViewBuilder
    private func rowView(for item: QuickHistoryItem, isFirst: Bool, isLast: Bool) -> some View {
        switch item {
        case .transcription(let transcription, let linkedMurmur):
            HistoryTranscriptRow(
                transcription: transcription,
                showsSeparator: !isFirst,
                isHighlighted: viewModel.selectedID == item.id,
                onPaste: item.canPaste ? { onPaste(item) } : nil,
                linkedMurmurKind: linkedMurmur?.kind,
                onOpen: { openDetail(item) }
            )
        case .murmur(let murmur):
            QuickHistoryMurmurRow(
                murmur: murmur,
                showsSeparator: !isFirst,
                isHighlighted: viewModel.selectedID == item.id,
                onPaste: item.canPaste ? { onPaste(item) } : nil,
                onOpen: { openDetail(item) }
            )
        }
    }

    private func openDetail(_ item: QuickHistoryItem) {
        viewModel.selectedID = item.id
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            viewModel.isShowingDetail = true
        }
    }

    @ViewBuilder
    private var detailView: some View {
        if let item = viewModel.selectedItem {
            switch item {
            case .transcription(let transcription, _):
                HistoryTranscriptDetail(
                    transcription: transcription,
                    chrome: .panel(onBack: {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            viewModel.isShowingDetail = false
                        }
                    }),
                    onPaste: { onPaste(item) },
                    isShowingInfo: $viewModel.isShowingInfo,
                    onTranscriptionUpdated: { viewModel.reload(selecting: $0) }
                )
                .id(item.id)
            case .murmur(let murmur):
                QuickHistoryMurmurDetail(
                    murmur: murmur,
                    onBack: {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            viewModel.isShowingDetail = false
                        }
                    },
                    onPaste: { onPaste(item) }
                )
                .id(item.id)
            }
        }
    }

    private var keyboardHints: some View {
        HStack(spacing: 10) {
            if let command = viewModel.selectedCommand {
                Text(verbatim: command.subtitle)
                    .font(.caption)
                    .foregroundStyle(AppTheme.Text.muted)
                    .lineLimit(1)

                Spacer()

                GlassCommandButton("Run", shortcut: "↵") {
                    onRunCommand(command)
                }
            } else {
                GlassCommandButton("Details", shortcut: "⌘↵") {
                    if viewModel.selectedItem != nil {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            viewModel.isShowingDetail = true
                        }
                    }
                }
                .disabled(viewModel.selectedItem == nil)

                if !hasSearchQuery {
                    Text("Type > for commands")
                        .font(.caption)
                        .foregroundStyle(AppTheme.Text.muted)
                }

                Spacer()

                GlassCommandButton("Paste Text", shortcut: "↵") {
                    if let item = viewModel.selectedItem {
                        onPaste(item)
                    }
                }
                .disabled(!(viewModel.selectedItem?.canPaste ?? false))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: HistoryLayout.actionBarHeight)
    }
}

// MARK: - Command Row

private struct LauncherCommandRow: View {
    let command: MurmurLauncherCommand
    var showsSeparator = false
    var isHighlighted = false
    let onRun: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                AppCardBackground(isSelected: false, cornerRadius: AppTheme.Radius.large)
                AppIcon(command.systemImage, size: 15, tint: command.tint, isActive: isHovered || isHighlighted)
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(command.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppTheme.Text.primary)
                    .lineLimit(1)
                Text(command.subtitle)
                    .font(.callout)
                    .foregroundStyle(AppTheme.Text.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let hint = command.shortcutHint {
                Text(verbatim: hint)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.Text.muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(AppTheme.Surface.subtle))
            }

            Text("Command")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.Text.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isHighlighted ? HistoryInboxColors.selection : (isHovered ? HistoryInboxColors.hover : .clear))
        .overlay(alignment: .top) {
            if showsSeparator && !isHovered && !isHighlighted {
                Rectangle()
                    .fill(HistoryInboxColors.separator)
                    .frame(height: 1)
                    .padding(.leading, 58)
                    .padding(.trailing, 14)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onRun)
        .pointerStyle(.link)
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Inline Quick Murmur Composer

private struct QuickMurmurComposeView: View {
    let onBack: () -> Void
    let onSave: (String) -> Void
    let onRecordVoice: () -> Void

    @State private var draft = ""
    @FocusState private var isInputFocused: Bool

    private var canSave: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onBack) {
                    AppIcon("chevron.left", size: 13, tint: AppIconTint.neutral)
                        .frame(width: 28, height: 28)
                        .modifier(GlassCircleBackground(isActive: false))
                }
                .buttonStyle(.plain)
                .help("Back")

                AppIcon("square.and.pencil", size: 15, tint: AppTheme.Data.purple)
                Text("New Murmur")
                    .font(.headline)
                    .foregroundStyle(AppTheme.Text.primary)

                Spacer()

                Button(action: onRecordVoice) {
                    HStack(spacing: 5) {
                        AppIcon("waveform", size: 12, tint: AppTheme.Data.purple)
                        Text("Voice Murmur")
                            .font(.callout.weight(.medium))
                    }
                }
                .glassSecondaryButton(.regular)
            }
            .padding(.horizontal, 18)
            .frame(height: QuickPanelMetrics.headerHeight)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                TextField("Write a thought, idea, or to-do…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .lineLimit(4...10)
                    .focused($isInputFocused)
                    .onSubmit {
                        if canSave {
                            onSave(draft)
                        }
                    }

                Spacer()
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            HStack(spacing: 10) {
                Text("Esc to go back")
                    .font(.caption)
                    .foregroundStyle(AppTheme.Text.muted)

                Spacer()

                GlassCommandButton("Save Murmur", shortcut: "↵") {
                    if canSave {
                        onSave(draft)
                    }
                }
                .disabled(!canSave)
            }
            .padding(.horizontal, 12)
            .frame(height: HistoryLayout.actionBarHeight)
        }
        .onAppear {
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
    }
}

// MARK: - Unified Day Heading & Murmur Row / Detail

private struct QuickHistoryDayHeading: View {
    let section: QuickHistoryDaySection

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
        var text = AttributedString(localized: "^[\(section.items.count) item](inflect: true)")
        let duration = section.totalDuration
        if duration >= 1 {
            text += AttributedString(" · " + HistoryFormat.totalDuration(duration))
        }
        return text
    }
}

private struct QuickHistoryKindTag: View {
    let kind: MurmurKind

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(kind.color)
                .frame(width: 6, height: 6)
            Text(kind.title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(AppTheme.Text.secondary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(AppTheme.Surface.subtle))
    }
}

private struct QuickHistoryMurmurRow: View {
    let murmur: Murmur
    var showsSeparator = false
    var isHighlighted = false
    var onPaste: (() -> Void)? = nil
    let onOpen: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var didCopy = false
    @State private var isCopyHovered = false

    private var titleLine: String {
        String(murmur.text.prefix(700))
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private var previewLine: String? {
        guard let raw = murmur.raw, raw != murmur.text else { return nil }
        let cleaned = String(raw.prefix(700))
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                AppCardBackground(isSelected: false, cornerRadius: AppTheme.Radius.large)
                Circle()
                    .fill(murmur.kind.color)
                    .frame(width: 9, height: 9)
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(titleLine)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppTheme.Text.primary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    QuickHistoryKindTag(kind: murmur.kind)
                    if let preview = previewLine {
                        Text(preview)
                            .font(.callout)
                            .foregroundStyle(AppTheme.Text.secondary)
                            .lineLimit(1)
                    } else if let app = murmur.app, !app.isEmpty {
                        Text(verbatim: app)
                            .font(.caption)
                            .foregroundStyle(AppTheme.Text.muted)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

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
            .help("Copy murmur")
            .accessibilityLabel(didCopy ? "Copied" : "Copy murmur")

            VStack(alignment: .trailing, spacing: 4) {
                Text(murmur.ts, format: .dateTime.hour().minute())
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.Text.secondary)

                HStack(spacing: 6) {
                    SourceDeviceBadge(device: murmur.origin)
                    Text(murmur.durationLabel ?? " ")
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(AppTheme.Text.muted)
                }
                .frame(height: 22)
            }
            .frame(minWidth: 40, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(isHighlighted ? HistoryInboxColors.selection : (isHovered ? HistoryInboxColors.hover : .clear))
        .overlay(alignment: .top) {
            if showsSeparator && !isHovered && !isHighlighted {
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
            if let onPaste {
                Button("Paste", action: onPaste)
            }
            Button("Copy", action: copy)
        }
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                isHovered = hovering
            }
        }
    }

    private func copy() {
        _ = ClipboardManager.copyToClipboard(murmur.text)
        CopyFeedback.flash(
            $didCopy,
            showing: reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82),
            hiding: reduceMotion ? nil : .easeInOut(duration: 0.25)
        )
    }
}

private struct QuickHistoryMurmurDetail: View {
    let murmur: Murmur
    let onBack: () -> Void
    let onPaste: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var didCopy = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onBack) {
                    AppIcon("chevron.left", size: 13, tint: AppIconTint.neutral)
                        .frame(width: 28, height: 28)
                        .modifier(GlassCircleBackground(isActive: false))
                }
                .buttonStyle(.plain)
                .help("Back")

                QuickHistoryKindTag(kind: murmur.kind)

                Text(verbatim: HistoryFormat.dayTitle(for: murmur.ts) + " · " + murmur.ts.formatted(.dateTime.hour().minute()))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(AppTheme.Text.secondary)

                Spacer()

                if let app = murmur.app, !app.isEmpty {
                    Text(verbatim: app)
                        .font(.caption)
                        .foregroundStyle(AppTheme.Text.muted)
                }

                SourceDeviceBadge(device: murmur.origin)
            }
            .padding(.horizontal, 18)
            .frame(height: QuickPanelMetrics.headerHeight)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(murmur.text)
                        .font(.body)
                        .foregroundStyle(AppTheme.Text.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let raw = murmur.raw, raw != murmur.text, !raw.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Original")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.Text.muted)
                            Text(raw)
                                .font(.callout)
                                .foregroundStyle(AppTheme.Text.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: AppTheme.Radius.medium).fill(AppTheme.Surface.subtle))
                    }
                }
                .padding(22)
            }
            .scrollIndicators(.never)

            Divider()

            HStack(spacing: 10) {
                GlassCommandButton(didCopy ? "Copied" : "Copy") {
                    _ = ClipboardManager.copyToClipboard(murmur.text)
                    CopyFeedback.flash(
                        $didCopy,
                        showing: reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82),
                        hiding: reduceMotion ? nil : .easeInOut(duration: 0.25)
                    )
                }

                Spacer()

                GlassCommandButton("Paste Text", shortcut: "↵", action: onPaste)
            }
            .padding(.horizontal, 12)
            .frame(height: HistoryLayout.actionBarHeight)
        }
    }
}
