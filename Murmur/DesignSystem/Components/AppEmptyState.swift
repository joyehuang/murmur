import SwiftUI

struct AppEmptyState: View {
    let systemImage: String
    let title: LocalizedStringKey
    var message: LocalizedStringKey? = nil

    var body: some View {
        VStack(spacing: 8) {
            AppIcon(systemImage, size: 24, tint: AppIconTint.neutral)
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(AppTheme.Text.primary)
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(AppTheme.Text.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
