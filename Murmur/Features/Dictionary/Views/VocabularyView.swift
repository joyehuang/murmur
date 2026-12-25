import SwiftData
import SwiftUI

struct VocabularyView: View {
    let searchText: String
    @Query private var vocabularyWords: [VocabularyWord]
    @Environment(\.modelContext) private var modelContext
    @State private var newWord = ""
    @State private var showAlert = false
    @State private var alertMessage = ""
    @State private var sortMode: VocabularySortMode = .wordAsc
    @State private var showInfoPopover = false

    init(searchText: String = "") {
        self.searchText = searchText
        _sortMode = State(initialValue: DictionarySortService.shared.savedVocabularyMode())
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredItems: [VocabularyWord] {
        let sorted = DictionarySortService.shared.sortVocabulary(vocabularyWords, by: sortMode)
        guard !trimmedSearch.isEmpty else { return sorted }
        return sorted.filter { $0.word.localizedStandardContains(trimmedSearch) }
    }

    private var canAdd: Bool {
        !newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            listHeader

            VStack(spacing: 0) {
                DictionaryComposerRow(canAdd: canAdd, addHelp: "Add word", onAdd: addWords) {
                    TextField("", text: $newWord, prompt: Text("Add word to vocabulary"))
                        .textFieldStyle(.plain)
                        .font(.body)
                        .onSubmit { addWords() }
                        .labelsHidden()
                }

                Divider()
                    .opacity(0.6)

                if vocabularyWords.isEmpty {
                    DictionaryEmptyState(kind: .vocabulary)
                } else if filteredItems.isEmpty {
                    DictionarySearchEmptyState(message: "No matching vocabulary words.")
                } else {
                    wordFlow
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
            .appGroupedCard()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert("Vocabulary", isPresented: $showAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    private var wordFlow: some View {
        FlowLayout(spacing: 8) {
            ForEach(filteredItems) { item in
                VocabularyWordView(item: item) {
                    removeWord(item)
                }
            }
        }
    }

    private var listHeader: some View {
        DictionaryListHeader(title: "Manual Dictionary", count: filteredItems.count) {
            DictionaryInfoButton(isPresented: $showInfoPopover, help: "Vocabulary examples") {
                VocabularyInfoPopover()
            }
            DictionarySourceLabel(text: "Maintained by you")
        } accessory: {
            if !vocabularyWords.isEmpty {
                DictionarySortMenu<VocabularySortMode>(
                    selection: sortBinding,
                    options: [
                        (.wordAsc, String(localized: "A–Z")),
                        (.wordDesc, String(localized: "Z–A")),
                        (.newest, String(localized: "Newest First")),
                        (.oldest, String(localized: "Oldest First")),
                    ]
                )
            }
        }
    }

    private var sortBinding: Binding<VocabularySortMode> {
        Binding(
            get: { sortMode },
            set: { mode in
                sortMode = mode
                DictionarySortService.shared.saveVocabularyMode(mode)
            }
        )
    }

    private func addWords() {
        let input = newWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        if let error = DictionaryService.addVocabularyWords(
            input, existing: Array(vocabularyWords), context: modelContext)
        {
            alertMessage = error
            showAlert = true
            return
        }
        newWord = ""
    }

    private func removeWord(_ word: VocabularyWord) {
        if let error = DictionaryService.removeVocabularyWord(word, context: modelContext) {
            alertMessage = error
            showAlert = true
        }
    }
}

struct VocabularyInfoPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How to use Vocabulary")
                .font(.body.weight(.semibold))

            Text(
                "Vocabulary helps supported transcription models and AI enhancement preserve important names, technical terms, and unique spellings."
            )
            .dictionaryInfoText()

            Text("Add one entry at a time, or paste multiple entries separated by commas.")
                .dictionaryInfoText()

            Divider()

            Text("Examples")
                .dictionaryInfoLabel()

            Text(verbatim: "Ada, Murmur, SwiftData, WebSocket")
                .dictionaryExampleBox()

        }
        .padding(16)
        .frame(width: 320)
        .popoverAppAppearance()
    }
}

struct VocabularyWordView: View {
    let item: VocabularyWord
    let onDelete: () -> Void

    var body: some View {
        AppPill(onRemove: onDelete, removeHelp: "Remove word") {
            Text(item.word)
                .lineLimit(1)
        }
    }
}
