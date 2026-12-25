import SwiftUI

/// The next milestone as a goal: a ring for how far along it is, when it lands at the recent pace,
/// and a trail of the milestones already collected.
struct DashboardGoalTile: View {
    let journey: DashboardHomeDetails.Journey?
    /// Average words a day over the last week, today included; nil without history.
    let recentDailyWords: Double?

    @State private var isDrawn = false

    private static let ringSize: CGFloat = 100

    private var next: Int { journey?.next ?? DashboardHomeDetails.milestone(at: 0) }
    private var toGo: Int { journey?.wordsToNext ?? next }
    private var progress: Double { journey?.progressToNext ?? 0 }

    var body: some View {
        DashboardHomeTile {
            HStack(alignment: .firstTextBaseline) {
                DashboardHomeTileLabel("Next milestone")
                Spacer(minLength: 8)
                if let journey {
                    Text(dayLine(journey))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.Text.secondary)
                        .lineLimit(1)
                }
            }

            HStack(alignment: .center, spacing: 20) {
                GoalRing(progress: isDrawn ? progress : 0, target: next)
                    .frame(width: Self.ringSize, height: Self.ringSize)

                VStack(alignment: .leading, spacing: 6) {
                    DashboardHomeFigure(
                        value: Formatters.formattedNumber(toGo),
                        unit: String(localized: "to go", comment: "Words left before the next milestone, after a number."),
                        size: DisplayFontSize.small,
                        color: AppTheme.Dashboard.accentText
                    )

                    Text(paceLine)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(AppTheme.Text.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(collectedLine)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.Text.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 12)

            Spacer(minLength: 10)

            MilestoneTrail(passed: journey?.passed ?? [], next: next, progress: isDrawn ? progress : 0)
                .frame(height: 38)
        }
        .modifier(DashboardDrawIn(isDrawn: $isDrawn))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Next milestone"))
        .accessibilityValue(Text(String(
            localized: "\(Formatters.formattedNumber(toGo)) words to \(Formatters.formattedNumber(next))",
            comment: "Words left until the next milestone, such as '12,188 words to 280,000'."
        )))
    }

    private func dayLine(_ journey: DashboardHomeDetails.Journey) -> String {
        String(
            localized: "Day \(Formatters.formattedNumber(journey.dayCount)) of your journey",
            comment: "Dashboard goal tile: how many days since the first dictation."
        )
    }

    private var paceLine: String {
        guard let daily = recentDailyWords, daily >= 1 else {
            return String(
                localized: "A few dictations a day will get you there.",
                comment: "Dashboard goal tile when there's no recent pace to estimate from."
            )
        }
        let days = Int((Double(toGo) / daily).rounded(.up))
        if days <= 1 {
            return String(localized: "At your recent pace, you'll hit it today or tomorrow.")
        }
        if days > 365 {
            return String(localized: "At your recent pace, more than a year away. Keep talking.")
        }
        return String(
            localized: "At your recent pace, about \(Formatters.formattedNumber(days)) days away.",
            comment: "Dashboard goal tile. The value is a number of days."
        )
    }

    private var collectedLine: String {
        let count = journey?.passed.count ?? 0
        guard count > 0 else {
            return String(localized: "Your first badge unlocks at \(DashboardJourneyTile.milestoneText(next)) words.")
        }
        return String(
            localized: "\(Formatters.formattedNumber(count)) milestones collected",
            comment: "Dashboard goal tile: how many word-count milestones have been passed."
        )
    }
}

// MARK: - Ring

private struct GoalRing: View {
    let progress: Double
    let target: Int

    private static let lineWidth: CGFloat = 11

    var body: some View {
        ZStack {
            Circle()
                .stroke(AppTheme.Dashboard.groove, lineWidth: Self.lineWidth)

            Circle()
                .trim(from: 0, to: max(progress, 0.001))
                .stroke(
                    AngularGradient(
                        colors: [AppTheme.Dashboard.blueSoft, AppTheme.Dashboard.blue, AppTheme.Dashboard.violet],
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(360 * max(progress, 0.05))
                    ),
                    style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .shadow(color: AppTheme.Dashboard.blue.opacity(0.25), radius: 5, y: 2)

            // Tick marks at each quarter, like a watch bezel.
            ForEach(0..<4, id: \.self) { quarter in
                Capsule()
                    .fill(AppTheme.Text.secondary.opacity(0.35))
                    .frame(width: 1.5, height: 5)
                    .offset(y: -(Self.lineWidth + 28))
                    .rotationEffect(.degrees(Double(quarter) * 90))
            }

            VStack(spacing: 0) {
                Text(InsightsFormat.percent(progress))
                    .font(.system(size: 26, weight: .heavy, design: .rounded))
                    .tracking(-0.8)
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.Text.primary)
                    .contentTransition(.numericText())
                Text(String(
                    localized: "of \(DashboardJourneyTile.milestoneText(target))",
                    comment: "Under the goal ring's percentage: the milestone, such as 'of 20K'."
                ))
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.Text.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, Self.lineWidth + 6)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Trail

/// The last few milestones collected, the one in progress, and a couple ahead, on one line.
private struct MilestoneTrail: View {
    let passed: [DashboardHomeDetails.Milestone]
    let next: Int
    let progress: Double

    private static let passedShown = 3
    private static let aheadShown = 2

    private struct Node: Identifiable {
        enum State { case passed, next, ahead }
        let words: Int
        let state: State
        let help: String
        var id: Int { words }
    }

    private var nodes: [Node] {
        var result = passed.suffix(Self.passedShown).map { milestone in
            Node(
                words: milestone.words,
                state: .passed,
                help: String(localized: "\(Formatters.formattedNumber(milestone.words)) words on \(DashboardJourneyTile.dateText(milestone.date))")
            )
        }
        result.append(Node(words: next, state: .next, help: String(localized: "Up next")))
        let nextIndex = passed.count
        for offset in 1...Self.aheadShown {
            let words = DashboardHomeDetails.milestone(at: nextIndex + offset)
            result.append(Node(words: words, state: .ahead, help: Formatters.formattedNumber(words)))
        }
        return result
    }

    var body: some View {
        let nodes = self.nodes

        GeometryReader { proxy in
            let count = nodes.count
            let inset: CGFloat = 16
            let step = count > 1 ? (proxy.size.width - inset * 2) / CGFloat(count - 1) : 0
            let x: (Int) -> CGFloat = { inset + CGFloat($0) * step }
            let lineY: CGFloat = 11
            let nextIndex = nodes.firstIndex { $0.state == .next } ?? 0

            ZStack(alignment: .topLeading) {
                // Ahead: a dashed path.
                Path { path in
                    path.move(to: CGPoint(x: x(nextIndex), y: lineY))
                    path.addLine(to: CGPoint(x: x(count - 1), y: lineY))
                }
                .stroke(AppTheme.Dashboard.groove, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [3, 5]))

                // Behind: solid, then the stretch toward the next node filled by progress.
                if nextIndex > 0 {
                    Capsule()
                        .fill(LinearGradient.dashboardBar)
                        .frame(width: x(nextIndex - 1) - x(0), height: 3)
                        .offset(x: x(0), y: lineY - 1.5)
                    Capsule()
                        .fill(AppTheme.Dashboard.groove)
                        .frame(width: step, height: 3)
                        .offset(x: x(nextIndex - 1), y: lineY - 1.5)
                    Capsule()
                        .fill(LinearGradient.dashboardHighlightBar)
                        .frame(width: step * progress, height: 3)
                        .offset(x: x(nextIndex - 1), y: lineY - 1.5)
                }

                ForEach(Array(nodes.enumerated()), id: \.element.id) { index, node in
                    VStack(spacing: 4) {
                        marker(node.state)
                            .frame(width: 22, height: 22)
                        Text(DashboardJourneyTile.milestoneText(node.words))
                            .font(.caption2.weight(node.state == .next ? .bold : .semibold))
                            .monospacedDigit()
                            .foregroundStyle(node.state == .ahead ? AppTheme.Text.secondary : AppTheme.Text.primary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .help(Text(node.help))
                    .position(x: x(index), y: 19)
                }
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func marker(_ state: Node.State) -> some View {
        switch state {
        case .passed:
            ZStack {
                Circle().fill(LinearGradient.dashboardBar)
                AppIcon("checkmark", size: 10, tint: AppIconTint.onAccent, strokeWidth: 3)
            }
            .shadow(color: AppTheme.Dashboard.blue.opacity(0.3), radius: 3, y: 1)
        case .next:
            ZStack {
                Circle().fill(AppTheme.Dashboard.highlight)
                Circle().strokeBorder(AppTheme.Dashboard.ink, lineWidth: 2)
                AppIcon("flag.fill", size: 9, tint: AppIconTint.slate, strokeWidth: 2.5)
            }
        case .ahead:
            Circle()
                .strokeBorder(AppTheme.Dashboard.groove, lineWidth: 2.5)
                .background(Circle().fill(AppTheme.GroupedCard.fill))
                .padding(3)
        }
    }
}
