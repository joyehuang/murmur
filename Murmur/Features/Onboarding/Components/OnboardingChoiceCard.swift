import SwiftUI

/// One option of a step. Its details show only while it is selected.
struct OnboardingChoiceCard<Details: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let isSelected: Bool
    let onSelect: () -> Void
    @ViewBuilder let details: Details

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onSelect) {
                HStack(spacing: 12) {
                    OnboardingRadio(isSelected: isSelected)
                    AppIcon(systemImage, size: 18, tint: isSelected ? AppIconTint.slate : AppIconTint.neutral)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(AppTheme.Text.primary)
                        Text(verbatim: subtitle)
                            .font(.callout)
                            .foregroundStyle(AppTheme.Text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if isSelected, Details.self != EmptyView.self {
                details.padding(.leading, 28)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGroupedCard(cornerRadius: AppTheme.Radius.large)
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                .strokeBorder(isSelected ? AppTheme.Accent.primary : .clear, lineWidth: 1.5)
                .allowsHitTesting(false)
        )
    }
}

extension OnboardingChoiceCard where Details == EmptyView {
    init(title: String, subtitle: String, systemImage: String, isSelected: Bool, onSelect: @escaping () -> Void) {
        self.init(
            title: title, subtitle: subtitle, systemImage: systemImage, isSelected: isSelected, onSelect: onSelect
        ) { EmptyView() }
    }
}

struct OnboardingRadio: View {
    let isSelected: Bool

    var body: some View {
        Circle()
            .strokeBorder(isSelected ? AppTheme.Accent.primary : AppTheme.Border.control, lineWidth: isSelected ? 5 : 1.5)
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}
