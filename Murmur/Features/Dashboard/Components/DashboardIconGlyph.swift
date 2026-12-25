import SwiftUI

struct DashboardIconGlyph: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 15
    var frameSize: CGFloat = 20
    var isActive: Bool? = nil

    var body: some View {
        AppIcon(systemName, size: frameSize, tint: color, isActive: isActive)
            .frame(width: frameSize, height: frameSize)
    }
}
