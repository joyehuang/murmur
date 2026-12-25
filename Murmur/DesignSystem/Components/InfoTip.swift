import SwiftUI

/// A reusable info tip component that displays helpful information in a popover
struct InfoTip: View {
    // Content configuration
    var message: LocalizedStringKey
    var learnMoreLink: URL?

    // Appearance customization
    var iconName: String = "info.circle"
    var iconSize: Image.Scale = .medium
    var iconColor: Color = .primary
    var width: CGFloat = 280

    // State
    @State private var isShowingTip: Bool = false

    private var appIconSize: CGFloat {
        switch iconSize {
        case .small: return 12
        case .large: return 18
        default: return 14
        }
    }

    /// Maps the caller's colour onto the app's icon tints (primary -> slate, secondary -> neutral).
    private var appIconTint: Color {
        if iconColor == .primary { return AppIconTint.slate }
        if iconColor == .secondary { return AppIconTint.neutral }
        return iconColor
    }

    var body: some View {
        AppIcon(iconName, size: appIconSize, tint: appIconTint)
            .padding(5)
            .contentShape(Rectangle())
            .popover(isPresented: $isShowingTip) {
                VStack(alignment: .leading, spacing: 0) {
                    if learnMoreLink != nil {
                        (Text(message)
                            .foregroundColor(AppTheme.Text.secondary)
                            + Text(" ")
                            + Text("Learn more")
                            .foregroundColor(AppTheme.Accent.primary))
                            .font(.callout)
                    } else {
                        Text(message)
                            .font(.callout)
                            .foregroundColor(AppTheme.Text.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: width, alignment: .leading)
                .padding(14)
                .onTapGesture {
                    if let url = learnMoreLink {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            .onTapGesture {
                isShowingTip.toggle()
            }
    }
}

// MARK: - Convenience initializers

extension InfoTip {
    /// Creates an InfoTip with just a message
    init(_ message: LocalizedStringKey) {
        self.message = message
        self.learnMoreLink = nil
    }

    /// Creates an InfoTip with a dynamic string message
    init(_ message: String) {
        self.message = LocalizedStringKey(message)
        self.learnMoreLink = nil
    }

    /// Creates an InfoTip with a learn more link
    init(_ message: LocalizedStringKey, learnMoreURL: String) {
        self.message = message
        self.learnMoreLink = URL(string: learnMoreURL)
    }

    /// Creates an InfoTip with a dynamic string message and learn more link
    init(_ message: String, learnMoreURL: String) {
        self.message = LocalizedStringKey(message)
        self.learnMoreLink = URL(string: learnMoreURL)
    }
}
