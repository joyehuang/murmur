import SwiftUI

/// Everything dictated so far, counted in everyday things: messages, journal pages, coffee chats, novels.
/// Each one unlocks when the words add up to a whole one, with a ring filling toward the next.
struct DashboardCollectionShelf: View {
    let totalWords: Int

    @State private var isDrawn = false

    struct Item: Identifiable {
        let id: String
        let symbol: String
        /// Words that make one of these.
        let words: Int
        let tint: Color

        var title: String {
            switch id {
            case "message": return String(localized: "Messages", comment: "Dashboard collection: chat messages' worth of words.")
            case "email": return String(localized: "Emails", comment: "Dashboard collection: emails' worth of words.")
            case "journal": return String(localized: "Journal pages", comment: "Dashboard collection: journal pages' worth of words.")
            case "coffee": return String(localized: "Coffee chats", comment: "Dashboard collection: a long chat over coffee's worth of words.")
            case "story": return String(localized: "Short stories", comment: "Dashboard collection: short stories' worth of words.")
            default: return String(localized: "Novels", comment: "Dashboard collection: novels' worth of words.")
            }
        }

        var help: String {
            String(
                localized: "1 \(title.lowercased()) ≈ \(Formatters.formattedNumber(words)) words",
                comment: "Tooltip for a dashboard collection item, such as '1 coffee chats ≈ 1,500 words'."
            )
        }
    }

    static let items: [Item] = [
        Item(id: "message", symbol: "bubble.left.and.bubble.right.fill", words: 30, tint: AppTheme.Dashboard.sky),
        Item(id: "email", symbol: "envelope.fill", words: 150, tint: AppTheme.Dashboard.blueSoft),
        Item(id: "journal", symbol: "book.pages.fill", words: 300, tint: AppTheme.Dashboard.mint),
        Item(id: "coffee", symbol: "cup.and.saucer.fill", words: 1_500, tint: AppTheme.Dashboard.amber),
        Item(id: "story", symbol: "text.book.closed.fill", words: 7_500, tint: AppTheme.Dashboard.violet),
        Item(id: "novel", symbol: "books.vertical.fill", words: 80_000, tint: AppTheme.Dashboard.coral),
    ]

    private var unlockedCount: Int {
        Self.items.filter { totalWords >= $0.words }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("That's about as much as", comment: "Dashboard hero: heading over everyday equivalents of the words dictated, such as '×73 messages'.")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(AppTheme.Text.secondary)
                Spacer(minLength: 8)
                Text(String(
                    localized: "\(Formatters.formattedNumber(unlockedCount)) of \(Formatters.formattedNumber(Self.items.count)) reached",
                    comment: "Dashboard equivalents: how many of them the word count already covers at least once."
                ))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(AppTheme.Text.secondary)
            }

            HStack(spacing: 10) {
                ForEach(Array(Self.items.enumerated()), id: \.element.id) { index, item in
                    CollectionChip(item: item, totalWords: totalWords, isDrawn: isDrawn, delay: Double(index) * 0.05)
                }
            }
        }
        .modifier(DashboardDrawIn(isDrawn: $isDrawn))
    }
}

private struct CollectionChip: View {
    let item: DashboardCollectionShelf.Item
    let totalWords: Int
    let isDrawn: Bool
    let delay: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var count: Int { totalWords / item.words }
    private var isUnlocked: Bool { count > 0 }
    /// Toward the next whole one.
    private var progress: Double { Double(totalWords % item.words) / Double(item.words) }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .stroke(AppTheme.Dashboard.groove, lineWidth: 3)
                Circle()
                    .trim(from: 0, to: isDrawn ? max(progress, 0.001) : 0)
                    .stroke(item.tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .spring(response: 0.9, dampingFraction: 0.85).delay(delay), value: isDrawn)
                AppIcon(item.symbol, size: 16, tint: isUnlocked ? AppIconTint.slate : AppIconTint.neutral.opacity(0.7))
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 1) {
                Text(isUnlocked ? "×\(Formatters.formattedCompactNumber(count))" : InsightsFormat.percent(progress))
                    .font(.system(size: 19, weight: .heavy, design: .rounded))
                    .tracking(-0.4)
                    .monospacedDigit()
                    .foregroundStyle(isUnlocked ? AppTheme.Text.primary : AppTheme.Text.secondary)
                    .contentTransition(.numericText())
                Text(item.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.Text.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Flat, borderless fill: this is information, not something to click.
        .background {
            shape.fill(isUnlocked ? item.tint.opacity(0.08) : AppTheme.Dashboard.groove.opacity(0.35))
        }
        .help(Text(helpText))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(item.title))
        .accessibilityValue(Text(helpText))
    }

    private var helpText: String {
        let next = String(
            localized: "\(InsightsFormat.percent(progress)) toward the next",
            comment: "Dashboard collection tooltip: progress toward the next whole item."
        )
        return "\(item.help) · \(next)"
    }
}
