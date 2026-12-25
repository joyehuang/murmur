import SwiftUI

/// Home's archive: everything Insights used to hold, laid out on the page itself.
/// The top row is live (streak, today, since you started); the rest follows the period switcher.
struct DashboardArchiveView: View {
    @Binding var selectedPeriod: DashboardInsightPeriod
    let summary: DashboardStatsSummary
    let home: DashboardHomeModel
    let details: DashboardHomeDetails
    let width: CGFloat
    let onViewModelUsage: () -> Void
    let onViewModelPerformance: () -> Void

    private static let gap = DashboardHomeGrid.gap

    private var column: CGFloat { max((width - Self.gap * 3) / 4, 0) }
    private var double: CGFloat { column * 2 + Self.gap }

    private var modelUsage: ModelUsageSummary {
        summary.modelUsage(for: selectedPeriod)
    }

    private var modelPerformance: [ModelPerformanceSummary] {
        summary.modelPerformance(for: selectedPeriod)
    }

    var body: some View {
        let model = InsightsPeriodModel(summary: summary, period: selectedPeriod)
        let colors = InsightModelColors(usage: modelUsage, performance: modelPerformance)
        let journey = DashboardHomeDetails.journey(summary: summary)

        VStack(alignment: .leading, spacing: Self.gap) {
            // Live: not tied to the period below.
            row(minHeight: DashboardHomeGrid.topRowHeight) {
                DashboardStreakTile(
                    days: home.streakDays,
                    week: home.streakWeek,
                    longest: DashboardHomeDetails.longestStreak(summary: summary),
                    activeLast30: DashboardHomeDetails.activeDays(summary: summary)
                )
                .frame(width: column)
                DashboardTodayTile(
                    words: home.todayWords,
                    typicalDay: details.typicalDay,
                    totals: summary.totals(for: .today),
                    hourly: summary.peakHours(for: .today).hourlyActivity.sorted { $0.hour < $1.hour }.map(\.wordCount)
                )
                .frame(width: column)
                DashboardGoalTile(
                    journey: journey,
                    recentDailyWords: DashboardHomeDetails.recentDailyWords(summary: summary, journey: journey)
                )
                .frame(width: double)
            }

            if showsDeepSeekCard {
                DashboardDeepSeekCard()
                    .frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 12) {
                sectionHeader

                DashboardHomeStory(
                    pieces: model.story,
                    accessibilityText: model.storyText,
                    fontSize: DisplayFontSize.small
                )
            }
            .padding(.top, 18)
            .padding(.bottom, 6)

            row(minHeight: 196) {
                InsightsSavedTile(saved: model.saved, words: model.totals.words)
                    .frame(width: column)
                InsightsDictationsTile(totals: model.totals)
                    .frame(width: column)
                DashboardPagesTile(words: model.totals.words)
                    .frame(width: double)
            }

            row(minHeight: 184) {
                DashboardModesTile(modes: model.modes)
                    .frame(width: double)
                DashboardAppsTile(apps: model.apps, trackedWords: model.trackedWords)
                    .frame(width: double)
            }

            // Reliability stands in when "On this Mac" isn't worth showing.
            row(minHeight: 184) {
                DashboardWaitTile(wait: model.wait)
                    .frame(width: column)
                DashboardEnhancementTile(enhanced: model.enhancedSessions, sessions: model.sessions, mix: model.polishMix)
                    .frame(width: column)
                if let share = model.localShare, share.isWorthShowing {
                    InsightsOnDeviceTile(share: share)
                        .frame(width: column)
                } else {
                    DashboardReliabilityTile(reliability: model.reliability, emptyText: "Nothing recorded in this period.")
                        .frame(width: column)
                }
                DashboardDaypartsTile(dayparts: model.dayparts)
                    .frame(width: column)
            }

            row(minHeight: 0) {
                ModelUsageCard(
                    usage: modelUsage,
                    colors: colors,
                    onViewDetails: onViewModelUsage
                )
                .frame(width: double)

                ModelPerformanceCard(
                    performance: modelPerformance,
                    activity: summary.activity(for: selectedPeriod),
                    colors: colors,
                    onViewDetails: onViewModelPerformance
                )
                .frame(width: double)
            }
        }
        .frame(width: width, alignment: .topLeading)
    }

    /// Only for dictation through a server on this Mac, which is what reports DeepSeek usage.
    private var showsDeepSeekCard: Bool {
        DeepSeekUsageModel.isRelevant
    }

    private func row<Content: View>(minHeight: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: Self.gap) {
            content()
        }
        .environment(\.dashboardTileMinHeight, minHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var sectionHeader: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Language Archive")
                    .font(.title2.weight(.bold))
                    .tracking(-0.4)
                    .foregroundStyle(AppTheme.Text.primary)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Text("Everything you've said, collected and sorted.")
                    .font(.callout)
                    .foregroundStyle(AppTheme.Text.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 16)

            // Chosen by header width only, so changing the period never flips it.
            ViewThatFits(in: .horizontal) {
                InsightsPeriodSwitcher(selection: $selectedPeriod, style: .segmented)
                InsightsPeriodSwitcher(selection: $selectedPeriod, style: .compact)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
