import Combine
import SwiftData
import SwiftUI

@MainActor
final class QuickHistoryViewModel: ObservableObject {
    enum ReturnAction {
        case command(MurmurLauncherCommand)
        case paste(QuickHistoryItem)
    }

    @Published var searchText = "" {
        didSet { scheduleSearch() }
    }
    @Published private(set) var matchingCommands: [MurmurLauncherCommand] = []
    @Published private(set) var items: [QuickHistoryItem] = []
    @Published var selectedID: String?
    @Published private(set) var keyboardSelectionID: String?
    @Published var isShowingDetail = false
    @Published var isShowingInfo = false
    @Published var isComposingMurmur = false
    @Published private(set) var isSearching = false
    @Published private(set) var hasMore = false

    private struct TranscriptionCursor {
        let timestamp: Date
        let id: UUID
    }

    private let modelContext: ModelContext
    private let murmurProvider: @MainActor () -> [Murmur]
    private var searchTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    /// Page size for incremental reveal and SwiftData cursor pagination (no upper cap).
    private let pageSize = 50
    private let transcriptionBatchSize = 60

    private var loadedTranscriptions: [Transcription] = []
    private var transcriptionCursor: TranscriptionCursor?
    private var hasMoreTranscriptions = false
    private var allMergedItems: [QuickHistoryItem] = []
    private var visibleLimit = 50
    private var activeQuery = ""

    init(
        modelContext: ModelContext,
        murmurProvider: @escaping @MainActor () -> [Murmur] = { MurmurStore.shared.items }
    ) {
        self.modelContext = modelContext
        self.murmurProvider = murmurProvider
        reload()

        NotificationCenter.default.publisher(for: .transcriptionCompleted)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reloadPreservingSubView()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .remoteTranscriptionsImported)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reloadPreservingSubView()
            }
            .store(in: &cancellables)

        MurmurStore.shared.$items
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reloadPreservingSubView()
            }
            .store(in: &cancellables)
    }

    var filteredItems: [QuickHistoryItem] { items }

    var navigableIDs: [String] {
        matchingCommands.map(\.selectionID) + items.map(\.id)
    }

    var selectedCommand: MurmurLauncherCommand? {
        guard let selectedID else { return nil }
        return matchingCommands.first { $0.selectionID == selectedID }
    }

    var selectedItem: QuickHistoryItem? {
        guard let selectedID else { return nil }
        return filteredItems.first { $0.id == selectedID }
    }

    var isExplicitCommandQuery: Bool {
        MurmurLauncherCommand.isExplicitCommandQuery(searchText)
    }

    func reload() {
        searchTask?.cancel()
        loadFresh(query: searchText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func reload(selecting selectionID: String) {
        searchTask?.cancel()
        loadFresh(query: searchText.trimmingCharacters(in: .whitespacesAndNewlines), selecting: selectionID)
    }

    func reload(selecting transcription: Transcription) {
        reload(selecting: "t:\(transcription.id.uuidString)")
    }

    func clearSearch() {
        searchText = ""
    }

    func actionForReturn(preferredID: String? = nil) -> ReturnAction? {
        if isSearching {
            searchTask?.cancel()
            loadFresh(
                query: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
                selecting: preferredID ?? selectedID
            )
        }

        let targetID = preferredID ?? selectedID
        guard let targetID else { return nil }
        if let command = matchingCommands.first(where: { $0.selectionID == targetID }) {
            return .command(command)
        }
        if let item = filteredItems.first(where: { $0.id == targetID }) {
            return .paste(item)
        }
        return nil
    }

    func itemForPaste(preferredID: String? = nil) -> QuickHistoryItem? {
        if isSearching {
            searchTask?.cancel()
            loadFresh(
                query: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
                selecting: preferredID ?? selectedID
            )
        }

        if let preferredID {
            return filteredItems.first { $0.id == preferredID }
        }

        return selectedItem
    }

    func loadMoreIfNeeded(for itemID: String) {
        guard hasMore else { return }
        guard let index = items.firstIndex(where: { $0.id == itemID }),
            index >= max(0, items.count - 8)
        else {
            return
        }
        loadMore()
    }

    func loadMore() {
        guard hasMore else { return }
        visibleLimit += pageSize

        if activeQuery.isEmpty {
            while hasMoreTranscriptions && allMergedItems.count < visibleLimit {
                fetchNextTranscriptionPage()
                rebuildMergedItems(query: "")
            }
        }
        publishVisibleSlice(preservingSelection: selectedID)
    }

    func moveSelection(by offset: Int) {
        let ids = navigableIDs
        guard !ids.isEmpty else { return }
        guard let selectedID, let index = ids.firstIndex(of: selectedID) else {
            self.selectedID = ids.first
            keyboardSelectionID = self.selectedID
            return
        }

        let nextIndex = min(max(index + offset, 0), ids.count - 1)
        let nextID = ids[nextIndex]
        self.selectedID = nextID
        keyboardSelectionID = nextID

        if offset > 0, let itemIdx = items.firstIndex(where: { $0.id == nextID }),
            itemIdx >= max(0, items.count - 5)
        {
            loadMore()
        }
    }

    private func reloadPreservingSubView() {
        let previousSelection = selectedID
        searchTask?.cancel()
        loadFresh(
            query: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
            selecting: (isShowingDetail || isComposingMurmur) ? previousSelection : nil
        )
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Update matching commands immediately so command discovery feels instantaneous.
        matchingCommands = MurmurLauncherCommand.matching(query)
        isSearching = true

        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            self?.loadFresh(query: query)
        }
    }

    private func loadFresh(query: String, selecting id: String? = nil) {
        activeQuery = query
        matchingCommands = MurmurLauncherCommand.matching(query)
        loadedTranscriptions = []
        transcriptionCursor = nil
        visibleLimit = pageSize

        if MurmurLauncherCommand.isExplicitCommandQuery(query) {
            hasMoreTranscriptions = false
            allMergedItems = []
            publishVisibleSlice(preservingSelection: id)
            isSearching = false
            return
        }

        hasMoreTranscriptions = true
        if query.isEmpty {
            fetchNextTranscriptionPage()
        } else {
            fetchMatchingTranscriptions(query: query)
        }

        rebuildMergedItems(query: query)
        publishVisibleSlice(preservingSelection: id)
        isSearching = false
    }

    private func fetchNextTranscriptionPage() {
        var descriptor = FetchDescriptor<Transcription>(
            sortBy: [
                SortDescriptor(\Transcription.timestamp, order: .reverse),
                SortDescriptor(\Transcription.id, order: .reverse),
            ]
        )

        if let cursor = transcriptionCursor {
            let cursorTimestamp = cursor.timestamp
            let cursorID = cursor.id
            descriptor.predicate = #Predicate<Transcription> { transcription in
                transcription.timestamp < cursorTimestamp
                    || (transcription.timestamp == cursorTimestamp && transcription.id < cursorID)
            }
        }

        descriptor.fetchLimit = transcriptionBatchSize + 1

        do {
            let fetched = try modelContext.fetch(descriptor)
            hasMoreTranscriptions = fetched.count > transcriptionBatchSize
            let page = hasMoreTranscriptions ? Array(fetched.prefix(transcriptionBatchSize)) : fetched
            loadedTranscriptions.append(contentsOf: page)
            if let last = page.last {
                transcriptionCursor = TranscriptionCursor(timestamp: last.timestamp, id: last.id)
            }
        } catch {
            hasMoreTranscriptions = false
        }
    }

    private func fetchMatchingTranscriptions(query: String) {
        var descriptor = FetchDescriptor<Transcription>(
            sortBy: [
                SortDescriptor(\Transcription.timestamp, order: .reverse),
                SortDescriptor(\Transcription.id, order: .reverse),
            ]
        )

        let firstToken = String(query.split(whereSeparator: \.isWhitespace).first ?? Substring(query))
        descriptor.predicate = #Predicate<Transcription> { transcription in
            transcription.text.localizedStandardContains(firstToken)
                || (transcription.enhancedText?.localizedStandardContains(firstToken) ?? false)
                || (transcription.rawText?.localizedStandardContains(firstToken) ?? false)
        }

        do {
            loadedTranscriptions = try modelContext.fetch(descriptor)
        } catch {
            loadedTranscriptions = []
        }
        hasMoreTranscriptions = false
    }

    private func rebuildMergedItems(query: String) {
        let allMurmurs = murmurProvider()
        if query.isEmpty, hasMoreTranscriptions, let oldestDate = loadedTranscriptions.last?.timestamp {
            let windowMurmurs = allMurmurs.filter { $0.ts >= oldestDate }
            allMergedItems = QuickHistoryMerger.merge(
                transcriptions: loadedTranscriptions,
                murmurs: windowMurmurs,
                query: ""
            )
            let hasOlderMurmurs = windowMurmurs.count < allMurmurs.count
            hasMore = hasMoreTranscriptions || hasOlderMurmurs || allMergedItems.count > visibleLimit
        } else {
            allMergedItems = QuickHistoryMerger.merge(
                transcriptions: loadedTranscriptions,
                murmurs: allMurmurs,
                query: query
            )
            hasMore = hasMoreTranscriptions || allMergedItems.count > visibleLimit
        }
    }

    private func publishVisibleSlice(preservingSelection id: String?) {
        let nextSlice = Array(allMergedItems.prefix(visibleLimit))
        items = nextSlice

        if activeQuery.isEmpty && hasMoreTranscriptions {
            hasMore = true
        } else {
            hasMore = allMergedItems.count > nextSlice.count
        }

        let validIDs = matchingCommands.map(\.selectionID) + nextSlice.map(\.id)
        if let id, validIDs.contains(id) {
            selectedID = id
            keyboardSelectionID = nil
        } else {
            selectedID = validIDs.first
            keyboardSelectionID = nil
        }
    }
}
