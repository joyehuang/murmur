import Combine
import AppKit
import SwiftUI

struct MurmursView: View {
    @ObservedObject private var store = MurmurStore.shared
    @ObservedObject private var server = LocalServerMonitor.shared
    @State private var draft = ""
    @State private var searchText = ""
    @State private var kindFilter: MurmurKind?
    @State private var deviceFilter: SourceDevice?
    @State private var collapsedDays: Set<Date> = []
    @State private var editing: Murmur?
    @State private var isSubmitHovered = false
    @State private var isSayItHovered = false
    @FocusState private var isComposerFocused: Bool
    @FocusState private var isSearchFocused: Bool

    private let horizontalInset: CGFloat = 24
    private let refreshTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    var body: some View {
        let filtered = filteredItems
        VStack(spacing: 0) {
            header
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 18) {
                    LocalServerBanner(consequence: String(localized: "Your murmurs are all on this Mac, so you can still read, search and add them."))
                    if let storageError = store.storageError {
                        Text("Murmurs can't be saved on this Mac: \(storageError)")
                            .font(.callout)
                            .foregroundStyle(AppTheme.Status.error)
                            .textSelection(.enabled)
                    }
                    composer
                    overview
                    filterBar(filteredCount: filtered.count)
                    timeline(items: filtered)
                }
                .padding(.horizontal, horizontalInset)
                .padding(.top, 4)
                .padding(.bottom, 32)
                .frame(maxWidth: 920, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .frame(minWidth: 600, minHeight: 500)
        .background(searchShortcut)
        .task { await store.refresh() }
        .onReceive(refreshTimer) { _ in
            Task { await store.refresh() }
        }
        .sheet(item: $editing) { murmur in
            MurmurEditor(murmur: murmur) { store.edit(murmur, text: $0) }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppScreenHeader(title: "Murmurs") {
                HStack(spacing: 10) {
                    connectionBadge
                    GlassIconButton(systemImage: "arrow.clockwise", help: "Refresh") {
                        Task { await store.refresh(complete: true) }
                    }
                }
            }
            Text(String(localized: "Say it, keep it. \(store.stats.total) in total · Today \(store.stats.today) · Last 7 days \(store.stats.week)", comment: "Murmurs page subtitle with the counts of all, today's and recent murmurs"))
                .font(.callout)
                .foregroundStyle(AppTheme.Text.secondary)
                .padding(.horizontal, horizontalInset)
                .padding(.top, -10)
                .padding(.bottom, 12)
        }
    }

    private var connectionBadge: some View {
        let (color, label): (Color, String) = {
            switch server.state {
            case .online: return (AppTheme.Status.positive, String(localized: "Saved on This Mac · Synced"))
            case .unreachable where server.isInUse:
                return (AppTheme.Status.warningStrong, String(localized: "Saved on This Mac · Not Synced"))
            case .unknown, .unreachable: return (AppTheme.Status.positive, String(localized: "Saved on This Mac"))
            }
        }()
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: label)
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.Text.secondary)
        }
        .help(Text(verbatim: MurmurStore.directory.path))
    }

    // MARK: - Composer

    private var composer: some View {
        HStack(spacing: 10) {
            AppIcon("text.bubble", size: 16, tint: AppIconTint.neutral, isActive: isComposerFocused)

            TextField(text: $draft, axis: .vertical) {
                Text("Jot down a thought, press Return to keep it…")
            }
            .textFieldStyle(.plain)
            .font(.body)
            .lineLimit(1...4)
            .focused($isComposerFocused)
            .onSubmit(submitDraft)

            if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: submitDraft) {
                    AppIcon("arrow.up.circle.fill", size: 22, tint: AppIconTint.slate, isActive: isSubmitHovered)
                }
                .buttonStyle(.plain)
                .onHover { isSubmitHovered = $0 }
                .help(Text("Keep (Return)"))
            }

            Button(action: startVoiceMurmur) {
                Label {
                    Text("Say It")
                } icon: {
                    AppIcon("mic.fill", size: 14, tint: AppIconTint.onAccent, isActive: isSayItHovered)
                }
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(height: 30)
                .foregroundStyle(AppTheme.Text.onAccent)
                .background(Capsule().fill(AppTheme.Accent.primary))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { isSayItHovered = $0 }
            .help(Text("Start recording. This one is only kept in Murmurs, never pasted. Click again or press your shortcut to stop."))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .appGroupedCard(cornerRadius: AppTheme.Radius.large)
        .overlay(alignment: .bottomLeading) {
            Text(String(localized: "While dictating, click 💬 in the recorder to keep that one here instead of pasting. \(primaryShortcutLabel) dictation works as usual."))
                .font(.caption)
                .foregroundStyle(AppTheme.Text.muted)
                .offset(x: 4, y: 20)
        }
        .padding(.bottom, 14)
    }

    private var primaryShortcutLabel: String {
        ShortcutStore.shortcut(for: .primaryRecording)?.displayString ?? String(localized: "Right Option")
    }

    private func submitDraft() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        store.add(text: text, source: "text", app: nil)
        isComposerFocused = true
    }

    private func startVoiceMurmur() {
        MurmurCaptureState.shared.armNext()
        NotificationCenter.default.post(name: .toggleRecorderPanel, object: nil)
    }

    // MARK: - Overview (today + heatmap)

    private var overview: some View {
        HStack(alignment: .top, spacing: 14) {
            todayCard
            heatmapCard
        }
    }

    private var todayCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Today")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.Text.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: "\(store.stats.today)")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("murmurs", comment: "Unit after the count of today's murmurs")
                    .font(.callout)
                    .foregroundStyle(AppTheme.Text.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                statLine(icon: "flame.fill", tint: AppIconTint.amber, text: String(localized: "\(store.stats.streakDays)-day streak"))
                statLine(icon: "waveform", tint: AppIconTint.slate, text: String(localized: "Spoke \(formatSeconds(store.stats.todayVoiceSeconds))", comment: "How long the person talked in murmurs today"))
                statLine(icon: "tray.full.fill", tint: AppIconTint.neutral, text: String(localized: "\(store.stats.total) in total", comment: "Total number of murmurs"))
            }
        }
        .padding(16)
        .frame(width: 170, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .appGroupedCard(cornerRadius: AppTheme.Radius.large)
    }

    private func statLine(icon: String, tint: Color, text: String) -> some View {
        HStack(spacing: 6) {
            AppIcon(icon, size: 12, tint: tint)
                .frame(width: 14)
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(AppTheme.Text.secondary)
        }
    }

    private var heatmapCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Last 20 Weeks")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.Text.secondary)
                Spacer()
                kindLegend
            }
            MurmurHeatmap(byDay: store.stats.byDay, weeks: 20)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGroupedCard(cornerRadius: AppTheme.Radius.large)
    }

    private var kindLegend: some View {
        HStack(spacing: 10) {
            ForEach(MurmurKind.allCases) { kind in
                HStack(spacing: 4) {
                    Circle().fill(kind.color).frame(width: 6, height: 6)
                    Text(verbatim: "\(kind.title) \(store.stats.byKind[kind, default: 0])")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.Text.muted)
                        .monospacedDigit()
                }
            }
        }
    }

    // MARK: - Filter

    private func resultCount(_ count: Int) -> some View {
        Text(String(localized: "\(count) of \(store.items.count) murmurs", comment: "How many murmurs match the search and filters"))
            .font(.caption)
            .foregroundStyle(AppTheme.Text.secondary)
            .monospacedDigit()
    }

    /// Two rows so nothing competes for width: search + device source on top, the kind
    /// chips below in a wrapping flow. The search field is the only flexible piece.
    private func filterBar(filteredCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                searchField
                    .frame(minWidth: 160, maxWidth: .infinity)
                SourceDeviceFilterControl(selection: $deviceFilter)
                    .layoutPriority(1)
            }
            kindChips
            if !searchText.isEmpty || kindFilter != nil || deviceFilter != nil { resultCount(filteredCount) }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            AppIcon(
                "magnifyingglass",
                size: 14,
                tint: isSearchFocused ? AppIconTint.slate : AppIconTint.neutral,
                style: .line,
                isActive: isSearchFocused
            )
            TextField(text: $searchText) {
                Text("Search Murmurs")
            }
            .textFieldStyle(.plain)
            .lineLimit(1)
            .focused($isSearchFocused)
            .onKeyPress(.escape) {
                searchText = ""
                isSearchFocused = false
                return .handled
            }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    AppIcon("xmark.circle.fill", size: 14, tint: AppIconTint.neutral, style: .line)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 30)
        .background(Capsule().fill(AppTheme.Surface.subtle))
        .overlay(Capsule().strokeBorder(isSearchFocused ? AppTheme.Accent.border : AppTheme.Border.subtle, lineWidth: 1))
    }

    /// Wraps onto another line instead of scrolling or clipping when the window is narrow.
    private var kindChips: some View {
        FlowLayout(spacing: 6) {
            MurmurKindChip(title: String(localized: "All"), color: nil, count: store.items.count, isSelected: kindFilter == nil) {
                kindFilter = nil
            }
            ForEach(MurmurKind.allCases) { kind in
                MurmurKindChip(
                    title: kind.title,
                    color: kind.color,
                    count: store.stats.byKind[kind, default: 0],
                    isSelected: kindFilter == kind
                ) {
                    kindFilter = kindFilter == kind ? nil : kind
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var searchShortcut: some View {
        Button("Search Murmurs") {
            isSearchFocused = true
        }
        .keyboardShortcut("f", modifiers: [.command, .shift])
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Timeline

    private var filteredItems: [Murmur] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.items.filter { item in
            if let kindFilter, item.kind != kindFilter { return false }
            if let deviceFilter, item.origin != deviceFilter { return false }
            guard !query.isEmpty else { return true }
            return item.matches(query)
        }
    }

    private func groupedDays(from items: [Murmur]) -> [(day: Date, items: [Murmur])] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: items) { calendar.startOfDay(for: $0.ts) }
        return groups.keys.sorted(by: >).map { ($0, groups[$0]!.sorted { $0.ts > $1.ts }) }
    }

    @ViewBuilder
    private func timeline(items: [Murmur]) -> some View {
        let days = groupedDays(from: items)
        if days.isEmpty {
            emptyState
        } else {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(days, id: \.day) { group in
                    MurmurDaySection(
                        day: group.day,
                        items: group.items,
                        isCollapsed: searchText.isEmpty && collapsedDays.contains(group.day),
                        onToggle: { toggleCollapsed(group.day) },
                        onEdit: { editing = $0 }
                    )
                }
            }
        }
    }

    private func toggleCollapsed(_ day: Date) {
        withAnimation(.easeInOut(duration: 0.18)) {
            if collapsedDays.contains(day) { collapsedDays.remove(day) } else { collapsedDays.insert(day) }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            AppIcon(store.items.isEmpty ? "text.bubble" : "magnifyingglass", size: 34, tint: AppIconTint.neutral)
            Text(store.items.isEmpty ? String(localized: "No Murmurs Yet") : String(localized: "No Matching Murmurs"))
                .font(.headline)
            Text(store.items.isEmpty
                ? String(localized: "Write one above, or click 💬 in the recorder while dictating. It's kept, never pasted.")
                : String(localized: "Try another keyword, or clear the tag filter."))
                .font(.callout)
                .foregroundStyle(AppTheme.Text.secondary)
            if !store.items.isEmpty {
                Button("Show All Murmurs") {
                    searchText = ""
                    kindFilter = nil
                    deviceFilter = nil
                }
                .glassSecondaryButton(.regular)
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func formatSeconds(_ seconds: Int) -> String {
        seconds < 60
            ? String(localized: "\(seconds) sec", comment: "Murmur talk time under a minute")
            : String(localized: "\(seconds / 60) min \(seconds % 60) sec", comment: "Murmur talk time in minutes and seconds")
    }
}

// MARK: - Day section

private struct MurmurDaySection: View {
    let day: Date
    let items: [Murmur]
    let isCollapsed: Bool
    let onToggle: () -> Void
    let onEdit: (Murmur) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    AppIcon("chevron.right", size: 10, tint: AppIconTint.neutral, strokeWidth: 2.5)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .foregroundStyle(AppTheme.Text.muted)
                    Text(verbatim: MurmurDateText.dayTitle(day))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AppTheme.Text.primary)
                    Text(verbatim: MurmurDateText.daySubtitle(day))
                        .font(.callout)
                        .foregroundStyle(AppTheme.Text.secondary)
                    Text(String(localized: "· \(items.count)", comment: "Number of murmurs in a day, after the date"))
                        .font(.callout)
                        .foregroundStyle(AppTheme.Text.muted)
                    if isCollapsed {
                        HStack(spacing: 3) {
                            ForEach(Array(items.prefix(12))) { item in
                                Circle().fill(item.kind.color).frame(width: 5, height: 5)
                            }
                        }
                        .padding(.leading, 4)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isCollapsed {
                LazyVStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        MurmurRow(murmur: item, onEdit: { onEdit(item) })
                        if index < items.count - 1 {
                            Divider().padding(.leading, 76)
                        }
                    }
                }
                .appGroupedCard(cornerRadius: AppTheme.Radius.large)
            }
        }
    }
}

private struct MurmurRow: View {
    let murmur: Murmur
    let onEdit: () -> Void
    @ObservedObject private var pa = MurmurPAStore.shared
    @State private var isHovered = false
    @State private var isCopied = false

    var body: some View {
        let status = pa.status(for: murmur)
        HStack(alignment: .top, spacing: 14) {
            Text(verbatim: MurmurDateText.time(murmur.ts))
                .font(.callout.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(AppTheme.Text.secondary)
                .frame(width: 48, alignment: .trailing)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 7) {
                Text(verbatim: murmur.text)
                    .font(.body)
                    .foregroundStyle(AppTheme.Text.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if let selection = murmur.selection { contextQuote(selection, systemImage: "text.cursor") }
                if let clipboard = murmur.clipboard { contextQuote(clipboard, systemImage: "doc.on.clipboard") }

                HStack(spacing: 8) {
                    MurmurKindCapsule(kind: murmur.kind)
                    SourceDeviceBadge(device: murmur.origin)
                    AppIcon(murmur.isVoice ? "mic.fill" : "keyboard", size: 11, tint: AppIconTint.neutral)
                    if let duration = murmur.durationLabel {
                        Text(verbatim: duration)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(AppTheme.Text.secondary)
                    }
                    if let app = murmur.app, !app.isEmpty {
                        Text(verbatim: "· \(app)")
                            .font(.caption)
                            .foregroundStyle(AppTheme.Text.secondary)
                            .lineLimit(1)
                    }
                    if !murmur.synced {
                        Label {
                            Text("Not Synced")
                        } icon: {
                            AppIcon("icloud.slash", size: 11, tint: AppIconTint.warning)
                        }
                        .font(.caption)
                        .foregroundStyle(AppTheme.Status.warningStrong)
                        .help(Text("Saved on this Mac. It is sent to the server when that is reachable."))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            actionColumn(status: status)
                .fixedSize()
                .layoutPriority(1)
                .padding(.top, -3)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(isHovered ? AppTheme.Surface.subtle.opacity(0.6) : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu { contextMenuItems(status: status) }
        .help(murmur.raw.map { Text(String(localized: "Original: \($0)", comment: "Tooltip with the murmur's raw transcript")) } ?? Text(verbatim: ""))
    }

    /// What was selected or copied when it was said.
    private func contextQuote(_ text: String, systemImage: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            AppIcon(systemImage, size: 11, tint: AppIconTint.neutral)
            Text(verbatim: text)
                .font(.callout)
                .foregroundStyle(AppTheme.Text.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
                .textSelection(.enabled)
        }
        .padding(.leading, 8)
        .overlay(alignment: .leading) {
            Capsule().fill(AppTheme.Border.control).frame(width: 2)
        }
        .help(Text(verbatim: text))
    }

    // MARK: Actions

    /// Hand it to the agent, copy it, or open the menu with the rest.
    private func actionColumn(status: MurmurPAStatus) -> some View {
        let isSent = status != .pending
        let isSending = pa.isSending(murmur)
        let channel = pa.state(for: murmur)?.channel

        return HStack(spacing: 6) {
            MurmurCapsuleButton(
                title: isCopied ? String(localized: "Copied", comment: "Murmur copy button right after copying") : String(localized: "Copy"),
                systemImage: isCopied ? "checkmark" : "doc.on.doc",
                tint: isCopied ? AppTheme.Status.positive : nil,
                help: String(localized: "Copy")
            ) {
                copy(murmur.text)
                withAnimation(.snappy(duration: 0.18)) { isCopied = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    withAnimation(.easeOut(duration: 0.2)) { isCopied = false }
                }
            }

            if isSent {
                // Sent: a quiet label, not another button to manage.
                Label {
                    Text(channel == .clipboard
                        ? String(localized: "Copied for \(HandoffAgent.name)")
                        : String(localized: "Sent", comment: "Murmur already handed to the agent"))
                } icon: {
                    AppIcon("checkmark", size: 13, tint: AppIconTint.ink, strokeWidth: 2.5)
                }
                .labelStyle(.titleAndIcon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(AppTheme.Status.positive)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .help(Text(channel == .clipboard
                    ? String(localized: "The backend sync channel isn't available, so it was copied to the clipboard. Paste it to \(HandoffAgent.name).")
                    : String(localized: "The server confirmed it received this")))
            } else {
                MurmurCapsuleButton(
                    title: String(localized: "Send to \(HandoffAgent.name)"),
                    systemImage: "paperplane",
                    tint: nil,
                    isBusy: isSending,
                    help: sendHelp
                ) {
                    Task { await pa.sendToAgent(murmur) }
                }
                .disabled(isSending)
            }

            Menu {
                contextMenuItems(status: status)
            } label: {
                AppIcon("ellipsis.circle", size: 15, tint: AppIconTint.neutral, label: String(localized: "More"))
                    .frame(width: 22, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var sendHelp: String {
        switch murmur.kind {
        case .todo: return String(localized: "Ask \(HandoffAgent.name) to follow up on this (copied to the clipboard if the backend channel isn't available)")
        case .question: return String(localized: "Ask \(HandoffAgent.name) about this (copied to the clipboard if the backend channel isn't available)")
        case .idea: return String(localized: "Give this idea to \(HandoffAgent.name) (copied to the clipboard if the backend channel isn't available)")
        case .mood, .note: return String(localized: "Share this with \(HandoffAgent.name) (copied to the clipboard if the backend channel isn't available)")
        }
    }

    @ViewBuilder
    private func contextMenuItems(status: MurmurPAStatus) -> some View {
        Button {
            Task { await pa.sendToAgent(murmur) }
        } label: {
            Text(status == .pending ? String(localized: "Send to \(HandoffAgent.name)") : String(localized: "Send to \(HandoffAgent.name) Again"))
        }
        Divider()
        Button { copy(murmur.text) } label: { Text("Copy") }
        if let raw = murmur.raw, !raw.isEmpty {
            Button { copy(raw) } label: { Text("Copy Original") }
        }
        Divider()
        Button("Edit…", action: onEdit)
        Button("Delete", role: .destructive) { MurmurStore.shared.delete(murmur) }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The row actions, in the same capsule language as the tag filter chips above.
private struct MurmurCapsuleButton: View {
    let title: String
    let systemImage: String
    /// Set for a confirmed state, such as the green tick after copying.
    let tint: Color?
    var isBusy = false
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isBusy {
                    ProgressView().controlSize(.mini)
                } else {
                    AppIcon(
                        systemImage,
                        size: 14,
                        tint: tint == nil ? AppIconTint.slate : AppIconTint.ink,
                        isActive: isHovered
                    )
                }
                Text(verbatim: title)
                    .font(.callout.weight(.semibold))
            }
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(AppTheme.Text.secondary))
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(Capsule().fill(tint.map { $0.opacity(0.12) } ?? (isHovered ? AppTheme.Surface.subtle : Color.clear)))
            .overlay(Capsule().strokeBorder(tint.map { $0.opacity(0.45) } ?? AppTheme.Border.control, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(Text(verbatim: help))
    }
}

// MARK: - Small pieces

struct MurmurKindCapsule: View {
    let kind: MurmurKind

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(kind.color).frame(width: 6, height: 6)
            Text(verbatim: kind.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(kind.color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(kind.color.opacity(0.13)))
    }
}

private struct MurmurKindChip: View {
    let title: String
    let color: Color?
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let color {
                    Circle().fill(isSelected ? AppTheme.Text.onAccent : color).frame(width: 6, height: 6)
                }
                Text(verbatim: title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(verbatim: "\(count)")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .opacity(0.7)
            }
            .fixedSize()
            .foregroundStyle(isSelected ? AnyShapeStyle(AppTheme.Text.onAccent) : AnyShapeStyle(AppTheme.Text.secondary))
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(Capsule().fill(isSelected ? AppTheme.Accent.primary : Color.clear))
            .overlay(Capsule().strokeBorder(isSelected ? Color.clear : AppTheme.Border.control, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct MurmurHeatmap: View {
    let byDay: [Date: Int]
    let weeks: Int

    private let cell: CGFloat = 11
    private let gap: CGFloat = 3

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        // Columns are weeks (oldest first), rows are weekdays; the last column ends today.
        let weekdayOffset = (calendar.component(.weekday, from: today) - calendar.firstWeekday + 7) % 7
        let lastColumnStart = calendar.date(byAdding: .day, value: -weekdayOffset, to: today) ?? today
        let maxCount = max(byDay.values.max() ?? 1, 1)

        HStack(alignment: .top, spacing: gap) {
            ForEach(0..<weeks, id: \.self) { column in
                VStack(spacing: gap) {
                    ForEach(0..<7, id: \.self) { row in
                        let start = calendar.date(byAdding: .day, value: -7 * (weeks - 1 - column) + row, to: lastColumnStart) ?? today
                        let count = byDay[start, default: 0]
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(fill(count: count, max: maxCount, isFuture: start > today))
                            .frame(width: cell, height: cell)
                            .help(Text(String(localized: "\(MurmurDateText.daySubtitle(start)): \(count)", comment: "Heatmap cell tooltip: date and number of murmurs")))
                    }
                }
            }
        }
        .frame(height: cell * 7 + gap * 6)
    }

    private func fill(count: Int, max: Int, isFuture: Bool) -> Color {
        if isFuture { return Color.clear }
        guard count > 0 else { return AppTheme.Surface.card }
        let level = Double(count) / Double(max)
        return AppTheme.Accent.primary.opacity(0.25 + 0.75 * level)
    }
}

enum MurmurDateText {
    /// The app's display language, so dates read naturally next to the translated UI.
    private static var uiLocale: Locale {
        Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = uiLocale
        formatter.setLocalizedDateFormatFromTemplate("EEEMMMd")
        return formatter
    }()

    static func time(_ date: Date) -> String { timeFormatter.string(from: date) }

    static func daySubtitle(_ day: Date) -> String { dayFormatter.string(from: day) }

    static func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return String(localized: "Today") }
        if calendar.isDateInYesterday(day) { return String(localized: "Yesterday") }
        let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: Date())).day ?? 0
        return days < 7 ? String(localized: "\(days) days ago", comment: "Murmur day header for the past week") : (calendar.isDate(day, equalTo: Date(), toGranularity: .year) ? "" : "\(calendar.component(.year, from: day))")
    }
}

// MARK: - Editor

private struct MurmurEditor: View {
    let murmur: Murmur
    let onSave: (String) -> Void

    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(murmur: Murmur, onSave: @escaping (String) -> Void) {
        self.murmur = murmur
        self.onSave = onSave
        _text = State(initialValue: murmur.text)
    }

    private var canSave: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != murmur.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Murmur")
                .font(.headline)
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 160)
                .background(AppTheme.Surface.subtle, in: RoundedRectangle(cornerRadius: AppTheme.Radius.medium))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(text)
                    dismiss()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .glassPrimaryButton(.regular)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
