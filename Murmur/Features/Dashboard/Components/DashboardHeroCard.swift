import SwiftUI

enum DashboardHeroHeadline {
    case calculatingProgress
    case startRecordingProgress
    case totalWords(String)
}

/// The Home hero: every word dictated so far, with time saved and the book comparison underneath.
struct DashboardHeroCard: View {
    let isLocked: Bool
    let headline: DashboardHeroHeadline
    let subtext: String
    /// Every word so far, for the collection under the headline; zero hides it.
    var totalWords: Int = 0

    /// The blue of "Dictation" in the Modes tile.
    private static let accent = AppTheme.Dashboard.accentText
    private static let marker = "\u{FFFC}"

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    if isLocked {
                        lockedPrompt
                    } else {
                        headlineView

                        Text(subtext)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AppTheme.Text.secondary)
                            .frame(maxWidth: 620, alignment: .leading)
                    }
                }

                Spacer(minLength: 0)
            }

            if !isLocked, totalWords > 0 {
                DashboardCollectionShelf(totalWords: totalWords)
            }
        }
        // The tiles' inset, so the text lines up with theirs.
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppGroupedCardBackground(cornerRadius: AppTheme.Radius.xlarge))
    }

    // MARK: - Headline

    @ViewBuilder
    private var headlineView: some View {
        switch headline {
        case .totalWords(let value):
            // "You have dictated" over a big "128,430 words", like the tiles' label over their figure.
            let parts = wordsParts(value)
            VStack(alignment: .leading, spacing: 0) {
                if !parts.lead.isEmpty {
                    Text(verbatim: parts.lead)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(AppTheme.Text.secondary)
                }
                DashboardHomeFigure(
                    value: value,
                    unit: parts.trail.isEmpty ? nil : parts.trail,
                    size: DisplayFontSize.large,
                    color: Self.accent,
                    unitColor: AppTheme.Text.primary
                )
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(wordsLine(value)))
            .accessibilityAddTraits(.isHeader)
        case .calculatingProgress, .startRecordingProgress:
            Text(progressSentence)
        }
    }

    private func wordsLine(_ value: String) -> String {
        String(
            localized: "You have dictated \(value) words with Murmur",
            comment: "Dashboard hero. The value is the total number of words dictated, shown large."
        )
    }

    /// The words before and after the total, from the one translated sentence.
    private func wordsParts(_ value: String) -> (lead: String, trail: String) {
        let line = wordsLine(Self.marker)
        let parts = line.components(separatedBy: Self.marker)
        guard parts.count == 2 else { return ("", line) }
        return (
            parts[0].trimmingCharacters(in: .whitespaces),
            parts[1].trimmingCharacters(in: .whitespaces)
        )
    }

    private var progressSentence: AttributedString {
        let highlightedValue = String(localized: "Murmur progress")
        var text: AttributedString
        if case .calculatingProgress = headline {
            text = AttributedString(localized: "Calculating \(highlightedValue).")
        } else {
            text = AttributedString(localized: "Start recording to build \(highlightedValue).")
        }

        text.font = .system(size: 23, weight: .bold, design: .rounded)
        text.foregroundColor = AppTheme.Text.primary

        if let range = text.range(of: highlightedValue) {
            text[range].font = .system(size: 30, weight: .black, design: .rounded)
            text[range].foregroundColor = Self.accent
        }

        return text
    }

    private var lockedPrompt: some View {
        HStack(alignment: .center, spacing: 14) {
            AppIcon("lock.fill", size: 20, tint: AppIconTint.amber)
                .frame(width: 42, height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Self.accent.opacity(0.12))
                )

            Text("Continue using Murmur to unlock stats and insights.")
                .font(.system(size: 26, weight: .black, design: .rounded))
                .foregroundStyle(AppTheme.Text.primary)
                .frame(maxWidth: 540, alignment: .leading)
        }
    }
}
