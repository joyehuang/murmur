import SwiftUI

/// Says why the local server cannot be reached and starts it again. Empty while everything works.
struct LocalServerBanner: View {
    @ObservedObject private var monitor = LocalServerMonitor.shared
    /// What still works without the server, for the page the banner is on.
    var consequence: String = ""

    var body: some View {
        if let problem = monitor.problem, monitor.isInUse {
            let detail = [monitor.reconnectError ?? problem.reason, consequence]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            HStack(alignment: .center, spacing: 12) {
                AppIcon("exclamationmark.triangle.fill", size: 18, tint: AppIconTint.warning)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Can't reach the local server")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AppTheme.Text.primary)
                    Text(verbatim: detail)
                        .font(.callout)
                        .foregroundStyle(AppTheme.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                LocalServerReconnectButton()
            }
            .padding(14)
            .appGroupedCard(cornerRadius: AppTheme.Radius.large)
        }
    }
}

struct LocalServerReconnectButton: View {
    @ObservedObject private var monitor = LocalServerMonitor.shared

    var body: some View {
        Button {
            Task { await monitor.reconnect() }
        } label: {
            HStack(spacing: 6) {
                if monitor.isReconnecting { ProgressView().controlSize(.small) }
                Text(title)
            }
        }
        .glassPrimaryButton(.regular)
        .disabled(monitor.isReconnecting)
    }

    private var title: LocalizedStringKey {
        if monitor.isReconnecting { return "Starting…" }
        return monitor.canStart ? "Start Server" : "Try Again"
    }
}
