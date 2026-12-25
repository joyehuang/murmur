import Foundation
import SwiftUI

struct ModelDetailActionLabel: View {
    let title: LocalizedStringKey
    var icon: String = "chevron.right"

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .lineLimit(1)

            AppIcon(icon, size: 11, tint: AppIconTint.slate, isActive: isHovered)
                .offset(x: isHovered ? 2 : 0)
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(AppTheme.Accent.primary)
        .opacity(isHovered ? 0.8 : 1)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) { isHovered = hovering }
        }
    }
}

struct InsightEmptyState: View {
    let title: LocalizedStringKey
    let icon: String

    var body: some View {
        HStack(spacing: 8) {
            AppIcon(icon, size: 13, tint: AppIconTint.neutral)

            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(AppTheme.Text.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
    }
}

extension ModelInsightKind {
    var localizedTitle: String {
        switch self {
        case .transcription:
            return String(localized: "Transcription")
        case .enhancement:
            return String(localized: "Enhancement")
        }
    }
}
