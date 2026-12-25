import Combine
import SwiftData
import SwiftUI

/// The words the local server learned, below the ones the user maintains.
struct LearnedDictionaryView: View {
    let kind: LearnedEntry.Kind
    var searchText: String = ""

    @ObservedObject private var store = LearnedDictionaryStore.shared
    @ObservedObject private var server = LocalServerMonitor.shared
    @Environment(\.modelContext) private var modelContext
    @Query private var vocabularyWords: [VocabularyWord]
    @Query private var wordReplacements: [WordReplacement]
    @State private var showsCandidates = false
    @State private var showInfoPopover = false
    @State private var errorMessage: String?

    private let refreshTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var isOffline: Bool { store.loadError != nil }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let all = store.entries(of: kind)
        let matching = trimmedSearch.isEmpty
            ? all
            : all.filter {
                $0.right.localizedStandardContains(trimmedSearch)
                    || $0.wrong.localizedStandardContains(trimmedSearch)
            }
        let listed = matching.filter { $0.status != .candidate }
        let candidates = matching.filter { $0.status == .candidate }
        let expandCandidates = showsCandidates || !trimmedSearch.isEmpty

        VStack(alignment: .leading, spacing: 0) {
            DictionaryListHeader(title: "Learned Dictionary", count: listed.count) {
                DictionaryInfoButton(isPresented: $showInfoPopover, help: "About the learned dictionary") {
                    LearnedDictionaryInfoPopover()
                }
                DictionarySourceLabel(text: "Learned by the local server")
            } accessory: {
                EmptyView()
            }

            if isOffline {
                offlineNotice
                    .padding(.bottom, 10)
            }

            if store.hasLoaded {
                VStack(spacing: 0) {
                    if all.isEmpty {
                        message("Nothing learned yet. Correct a word after it is pasted and it will appear here.")
                    } else if matching.isEmpty {
                        DictionarySearchEmptyState(message: "No matching learned entries.")
                    }
                    rows(listed)
                    if !candidates.isEmpty {
                        if !listed.isEmpty { Divider().opacity(0.6) }
                        candidatesToggle(count: candidates.count, isExpanded: expandCandidates)
                        if expandCandidates {
                            Divider().opacity(0.6)
                            rows(candidates)
                        }
                    }
                }
                .appGroupedCard()
                .disabled(isOffline)
                .opacity(isOffline ? 0.55 : 1)
            } else if !isOffline {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .appGroupedCard()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await store.load() }
        .onReceive(refreshTimer) { _ in Task { await store.load() } }
        .onChange(of: server.state) { _, state in
            if case .online = state, isOffline { Task { await store.load() } }
        }
        .alert(
            "Learned Dictionary",
            isPresented: .init(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var offlineNotice: some View {
        let consequence = String(localized: "Your manual dictionary still works. Learned words come back when the server runs again.")
        if server.problem != nil, server.isInUse {
            LocalServerBanner(consequence: consequence)
        } else {
            HStack(spacing: 12) {
                AppIcon("exclamationmark.triangle.fill", size: 18, tint: AppIconTint.warning)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Can't load the learned dictionary")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AppTheme.Text.primary)
                    let detail = [store.loadError ?? "", consequence]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    Text(verbatim: detail)
                        .font(.callout)
                        .foregroundStyle(AppTheme.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Try Again") { Task { await store.load() } }
                    .glassPrimaryButton(.regular)
            }
            .padding(14)
            .appGroupedCard(cornerRadius: AppTheme.Radius.large)
        }
    }

    private func message(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(AppTheme.Text.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(20)
    }

    private func candidatesToggle(count: Int, isExpanded: Bool) -> some View {
        Button {
            showsCandidates.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.bold))
                    .frame(width: 12)
                Text("\(count) candidates, not used yet")
                    .font(.callout)
                Spacer(minLength: 0)
            }
            .foregroundStyle(AppTheme.Text.secondary)
            .padding(.horizontal, ModelCatalogLayout.rowInset)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rows(_ entries: [LearnedEntry]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(entries) { entry in
                LearnedEntryRow(
                    entry: entry,
                    isInManualDictionary: isInManualDictionary(entry),
                    isBusy: store.busyIDs.contains(entry.id),
                    onSetEnabled: { isEnabled in run { await store.setEnabled(isEnabled, for: entry) } },
                    onSetAutoApply: { autoApply in run { await store.setAutoApply(autoApply, for: entry) } },
                    onPromote: { promote(entry) },
                    onDelete: { run { await store.delete(entry) } }
                )
                .overlay(alignment: .top) {
                    if entry.id != entries.first?.id { Divider().opacity(0.6) }
                }
            }
        }
    }

    private func run(_ action: @escaping () async -> String?) {
        Task {
            if let error = await action() { errorMessage = error }
        }
    }

    private func isInManualDictionary(_ entry: LearnedEntry) -> Bool {
        switch entry.kind {
        case .term:
            let key = WordReplacementVariants.key(for: entry.right)
            return vocabularyWords.contains { WordReplacementVariants.key(for: $0.word) == key }
        case .fix:
            let destination = WordReplacementVariants.destinationKey(for: entry.right)
            return wordReplacements.contains {
                WordReplacementVariants.destinationKey(for: $0.replacementText) == destination
                    && WordReplacementVariants.contains(entry.wrong, in: WordReplacementVariants.parse($0.originalText))
            }
        }
    }

    private func promote(_ entry: LearnedEntry) {
        switch entry.kind {
        case .term:
            errorMessage = DictionaryService.addVocabularyWord(
                entry.right, existing: vocabularyWords, context: modelContext)
        case .fix:
            let destinationKey = WordReplacementVariants.destinationKey(for: entry.right)
            if let conflicting = wordReplacements.first(where: { existing in
                WordReplacementVariants.contains(entry.wrong, in: WordReplacementVariants.parse(existing.originalText))
                    && WordReplacementVariants.destinationKey(for: existing.replacementText) != destinationKey
            }) {
                errorMessage = String(
                    localized: "“\(entry.wrong)” already maps to “\(conflicting.replacementText)” in your manual dictionary. Edit or delete that rule first."
                )
                return
            }
            errorMessage = DictionaryService.addWordReplacement(
                original: entry.wrong, replacement: entry.right, existing: wordReplacements, context: modelContext)
        }
    }
}

/// Says where a dictionary's words come from, next to its title.
struct DictionarySourceLabel: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(AppTheme.Text.secondary)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(AppTheme.Surface.subtle))
    }
}

private struct LearnedEntryRow: View {
    let entry: LearnedEntry
    let isInManualDictionary: Bool
    let isBusy: Bool
    let onSetEnabled: (Bool) -> Void
    let onSetAutoApply: (Bool) -> Void
    let onPromote: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    private var isActive: Bool { entry.status == .active }

    var body: some View {
        HStack(spacing: 10) {
            if entry.kind == .fix {
                Text(verbatim: entry.wrong)
                    .font(.body)
                    .foregroundStyle(isActive ? AppTheme.Text.primary : AppTheme.Text.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(Text(verbatim: entry.wrong))

                AppIcon("arrow.right", size: 11, tint: AppIconTint.neutral)
                    .frame(width: 11)
            }

            Text(verbatim: entry.right)
                .font(.body.weight(.semibold))
                .foregroundStyle(isActive ? AppTheme.Text.primary : AppTheme.Text.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(Text(verbatim: entry.right))

            if entry.kind == .fix, isActive {
                usageMenu
                    .frame(width: 130, alignment: .trailing)
            }

            Text(entry.confidence, format: .percent.precision(.fractionLength(0)))
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(AppTheme.Text.secondary)
                .frame(width: 42, alignment: .trailing)
                .help("Confidence")
                .accessibilityLabel(Text("Confidence"))
                .accessibilityValue(Text(entry.confidence, format: .percent.precision(.fractionLength(0))))

            Button(action: onPromote) {
                AppIcon(
                    isInManualDictionary ? "checkmark.circle.fill" : "text.badge.plus", size: 15,
                    tint: isInManualDictionary ? AppIconTint.neutral : AppIconTint.slate)
            }
            .buttonStyle(.borderless)
            .disabled(isInManualDictionary)
            .frame(width: 20)
            .help(isInManualDictionary ? "Already in your manual dictionary" : "Add to Manual Dictionary")
            .accessibilityLabel(
                Text(isInManualDictionary ? "Already in your manual dictionary" : "Add to Manual Dictionary"))

            Toggle("Use this entry", isOn: .init(get: { isActive }, set: onSetEnabled))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("Use this entry")

            Button(action: onDelete) {
                AppIcon("trash", size: 14, tint: AppIconTint.neutral)
            }
            .buttonStyle(.borderless)
            .frame(width: 18)
            .help("Delete. It will not be learned again.")
            .accessibilityLabel(Text("Delete"))
        }
        .disabled(isBusy)
        .padding(.horizontal, ModelCatalogLayout.rowInset)
        .frame(minHeight: 44)
        .background(isHovered ? AppTheme.Surface.subtle : .clear)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Add to Manual Dictionary", action: onPromote)
                .disabled(isInManualDictionary)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
    }

    private var usageMenu: some View {
        Menu {
            Picker("Usage", selection: .init(get: { entry.autoApply }, set: onSetAutoApply)) {
                Text("Always replace").tag(true)
                Text("Depends on context").tag(false)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 3) {
                Text(entry.autoApply ? "Always replace" : "Depends on context")
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
            }
            .font(.subheadline)
            .foregroundStyle(entry.autoApply ? AppTheme.Text.primary : AppTheme.Text.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

private struct LearnedDictionaryInfoPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("About the learned dictionary")
                .font(.body.weight(.semibold))
            Text("The local server learns these from words you correct after pasting, from your dictations and from your agents.")
                .dictionaryInfoText()
            Text("“Always replace” changes the word every time. “Depends on context” lets the polish model decide.")
                .dictionaryInfoText()
            Text("Add an entry to the manual dictionary to keep it on this Mac, even when the server is not running.")
                .dictionaryInfoText()
        }
        .padding(16)
        .frame(width: 340)
        .popoverAppAppearance()
    }
}
