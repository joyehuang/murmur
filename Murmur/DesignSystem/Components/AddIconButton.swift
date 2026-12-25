import Foundation
import SwiftUI

struct AddIconButton: View {
    let helpText: LocalizedStringResource
    var size: CGFloat = 18
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            AppIcon("plus", size: max(size * 0.75, 12), tint: AppIconTint.neutral)
                .frame(width: size + 6, height: size + 6)
                .modifier(GlassCircleBackground(isActive: false))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(isDisabled ? 0.35 : 1)
        .help(helpText)
        .accessibilityLabel(helpText)
        .disabled(isDisabled)
    }
}
