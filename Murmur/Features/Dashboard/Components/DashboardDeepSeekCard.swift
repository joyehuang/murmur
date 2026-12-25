import Charts
import SwiftUI

/// DeepSeek balance and spend from the local server, so there's no need to open the DeepSeek platform.
struct DashboardDeepSeekCard: View {
    @StateObject private var model = DeepSeekUsageModel()

    var body: some View {
        DashboardHomeTile {
            header

            HStack(alignment: .bottom, spacing: 0) {
                stat(
                    title: String(localized: "Balance", comment: "DeepSeek card: account balance."),
                    value: summary.map { $0.money($0.balanceAmount) },
                    detail: balanceDetail,
                    emphasis: true
                )
                divider
                stat(
                    title: String(localized: "Today", comment: "DeepSeek card: spend today."),
                    value: summary.map { $0.money($0.cost($0.spend?.today)) },
                    detail: polishCount(summary?.polish?.today?.polishedCount)
                )
                divider
                stat(
                    title: summary?.recentWindow?.days == 7
                        ? String(localized: "Last 7 days", comment: "DeepSeek card: spend in the last 7 days.")
                        : String(localized: "Last 30 days", comment: "DeepSeek card: spend in the last 30 days."),
                    value: summary.map { usage in usage.money(usage.cost(usage.recentWindow?.spend)) },
                    detail: callCount(summary?.recentWindow?.spend.calls)
                )
                divider
                stat(
                    title: String(localized: "All time", comment: "DeepSeek card: spend since tracking started."),
                    value: summary.map { $0.money($0.cost($0.spend?.total)) },
                    detail: polishCount(summary?.polish?.polishedCount, percent: summary?.polish?.polishPercent)
                )
                spendChart
                    .frame(minWidth: 160, maxWidth: 260)
                    .padding(.leading, 18)
            }
            .padding(.top, 14)
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .accessibilityElement(children: .combine)
    }

    private var summary: DeepSeekUsageSummary? { model.lastSummary }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            AppIcon("sparkles", size: 15, tint: AppIconTint.onAccent)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(LinearGradient(
                            colors: [AppTheme.Dashboard.blueSoft, AppTheme.Dashboard.blueDeep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                )
                .accessibilityHidden(true)

            DashboardHomeTileLabel("DeepSeek polish spend")

            if let modelName = summary?.model {
                Text(verbatim: modelName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.Text.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(AppTheme.Dashboard.groove))
            }

            Spacer(minLength: 8)

            statusBadge
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusText)
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(AppTheme.Text.secondary)
        .help(Text(statusHelp))
    }

    private var statusColor: Color {
        switch model.state {
        case .live(let summary):
            return summary.isLowBalance ? AppTheme.Status.warningStrong : AppTheme.Status.positive
        case .loading: return AppTheme.Status.neutral.opacity(0.5)
        case .notAvailableYet, .offline: return AppTheme.Status.neutral
        }
    }

    private var statusText: String {
        switch model.state {
        case .loading:
            return String(localized: "Checking…", comment: "DeepSeek card status while loading.")
        case .live(let summary):
            if summary.isLowBalance {
                return String(localized: "Balance running low", comment: "DeepSeek card status.")
            }
            guard let updatedAt = model.updatedAt else { return String(localized: "Live", comment: "DeepSeek card status.") }
            return String(
                localized: "Live · \(updatedAt.formatted(date: .omitted, time: .shortened))",
                comment: "DeepSeek card status with the time of the last update."
            )
        case .notAvailableYet:
            return String(localized: "Waiting for the local service", comment: "DeepSeek card status before the backend serves usage.")
        case .offline:
            return model.lastSummary == nil
                ? String(localized: "Local service offline", comment: "DeepSeek card status.")
                : String(localized: "Showing last known", comment: "DeepSeek card status after a failed refresh.")
        }
    }

    private var statusHelp: String {
        switch model.state {
        case .notAvailableYet:
            return String(localized: "Balance and spend appear once the local service serves /v1/usage/summary.")
        case .offline:
            return String(localized: "Couldn't reach the local transcription service. It will retry every minute.")
        default:
            if summary?.spend?.isEstimate != false, summary?.spend != nil {
                return String(localized: "Spend is estimated from token usage; the balance comes from DeepSeek.")
            }
            return String(localized: "Updated every minute from the local transcription service.")
        }
    }

    // MARK: Stats

    private var divider: some View {
        Rectangle()
            .fill(AppTheme.GroupedCard.border)
            .frame(width: 1, height: 38)
            .padding(.horizontal, 16)
    }

    private func stat(title: String, value: String?, detail: String?, emphasis: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.Text.secondary)
            Text(verbatim: value ?? "—")
                .font(.system(size: emphasis ? 26 : 20, weight: .heavy, design: .rounded))
                .tracking(-0.5)
                .monospacedDigit()
                .foregroundStyle(
                    value == nil
                        ? AppTheme.Text.secondary.opacity(0.6)
                        : (emphasis && summary?.isLowBalance == true ? AppTheme.Status.warningStrong : AppTheme.Text.primary)
                )
                .contentTransition(.numericText())
            Text(verbatim: detail ?? " ")
                .font(.caption)
                .foregroundStyle(AppTheme.Text.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var balanceDetail: String? {
        guard let summary else { return nil }
        if summary.isBalanceUnavailable {
            return String(localized: "Balance unavailable", comment: "DeepSeek card: the balance couldn't be fetched.")
        }
        if summary.balance?.stale == true {
            return String(localized: "Last known balance", comment: "DeepSeek card: the balance is from an older fetch.")
        }
        if let since = summary.spend?.since {
            return String(localized: "Tracking since \(since)", comment: "DeepSeek card: when spend tracking began.")
        }
        return nil
    }

    private func callCount(_ calls: Int?) -> String? {
        guard let calls else { return nil }
        return String(
            localized: "\(Formatters.formattedNumber(calls)) API calls",
            comment: "DeepSeek card: how many DeepSeek requests were made."
        )
    }

    private func polishCount(_ count: Int?, percent: Double? = nil) -> String? {
        guard let count else { return nil }
        if let percent {
            return String(
                localized: "\(Formatters.formattedNumber(count)) polishes · \(InsightsFormat.percent(percent / 100))",
                comment: "DeepSeek card: polish count and the share of dictations polished, such as '116 polishes · 96%'."
            )
        }
        return String(
            localized: "\(Formatters.formattedNumber(count)) polishes",
            comment: "DeepSeek card: how many dictations DeepSeek polished."
        )
    }

    // MARK: Chart

    @ViewBuilder
    private var spendChart: some View {
        if let summary, let byDay = summary.spend?.byDay, !byDay.isEmpty {
            let slots = Self.fourteenDaySlots(byDay, cost: summary.cost(of:))
            let peak = max(slots.map(\.cost).max() ?? 0, 0.000_001)
            // Fixed thin bars, one per day for 14 consecutive days: a single day of data can
            // never stretch into one wide block, and empty days keep a 2pt baseline.
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(slots) { slot in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(slot.cost > 0 ? AnyShapeStyle(LinearGradient.dashboardBar) : AnyShapeStyle(AppTheme.Dashboard.groove))
                        .frame(width: 5, height: slot.cost > 0 ? max(4, 52 * CGFloat(slot.cost / peak)) : 2)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .help(Text(verbatim: "\(slot.date)  \(summary.money(slot.cost))"))
                }
            }
            .frame(height: 52, alignment: .bottom)
            .help(Text("Daily spend, last 14 days"))
            .accessibilityHidden(true)
        } else {
            // Ghost bars, so the layout holds while there's nothing to plot.
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(0..<14, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(AppTheme.Dashboard.groove)
                        .frame(width: 5, height: CGFloat([14, 22, 10, 30, 18, 26, 12, 34, 20, 16, 28, 24, 12, 22][index]))
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .frame(height: 52, alignment: .bottom)
            .accessibilityHidden(true)
        }
    }

    private struct SpendSlot: Identifiable {
        let date: String
        let cost: Double
        var id: String { date }
    }

    /// 14 consecutive days ending today (or the newest reported day, if later), zero where
    /// the server reported nothing.
    private static func fourteenDaySlots(
        _ days: [DeepSeekUsageSummary.SpendDay],
        cost: (DeepSeekUsageSummary.SpendDay) -> Double
    ) -> [SpendSlot] {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"

        var costs: [String: Double] = [:]
        for day in days { costs[String(day.date.prefix(10)), default: 0] += cost(day) }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let newest = days.compactMap { formatter.date(from: String($0.date.prefix(10))) }.max() ?? today
        let end = max(today, calendar.startOfDay(for: newest))

        return (0..<14).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: end) else { return nil }
            let key = formatter.string(from: date)
            return SpendSlot(date: key, cost: costs[key] ?? 0)
        }
    }
}
