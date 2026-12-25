import SwiftUI

/// Where a recording was made. iPhone captures go through the Shortcuts app to the server
/// and are mirrored here by the local backend; everything else was dictated on a Mac.
enum SourceDevice: String, CaseIterable, Identifiable {
    case mac
    case iphone

    var id: String { rawValue }

    /// Tolerant mapping of backend values (`iphone`, `mac`, or legacy host names like `macbook-pro`).
    init(serverValue: String?) {
        let value = serverValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let phoneTokens = ["iphone", "ipad", "ios", "phone", "mobile"]
        self = phoneTokens.contains(where: value.contains) ? .iphone : .mac
    }

    /// Product names, not translated.
    var title: String {
        switch self {
        case .mac: return "Mac"
        case .iphone: return "iPhone"
        }
    }

    /// SF Symbol name; `AppIconMap` draws it as the Kubai laptop / smartphone.
    var symbol: String {
        switch self {
        case .mac: return "laptopcomputer"
        case .iphone: return "iphone"
        }
    }

    /// Slate blue marks the phone; the Mac, which is most rows, stays grey.
    var tint: Color {
        switch self {
        case .mac: return AppIconTint.neutral
        case .iphone: return AppIconTint.slate
        }
    }
}

/// A small, static "icon + name" tag. No hover motion.
struct SourceDeviceBadge: View {
    let device: SourceDevice

    var body: some View {
        HStack(spacing: 3) {
            AppIcon(device.symbol, size: 11, tint: device.tint, style: .line, isActive: false)
            Text(verbatim: device.title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(device.tint)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(Capsule().fill(device.tint.opacity(0.10)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: device.title))
    }
}

/// All Devices / Mac / iPhone, styled like the app's other filter pills. The first segment says
/// "All Devices" rather than "All" so it never reads as a twin of a neighbouring "All" chip.
struct SourceDeviceFilterControl: View {
    @Binding var selection: SourceDevice?

    var body: some View {
        HStack(spacing: 2) {
            segment(isSelected: selection == nil, label: nil) { selection = nil }
            ForEach(SourceDevice.allCases) { device in
                segment(isSelected: selection == device, label: device) {
                    selection = selection == device ? nil : device
                }
            }
        }
        .padding(2)
        .frame(height: 28)
        .overlay(Capsule().strokeBorder(AppTheme.Border.control, lineWidth: 1))
        .fixedSize()
    }

    private func segment(isSelected: Bool, label device: SourceDevice?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let device {
                    AppIcon(
                        device.symbol,
                        size: 11,
                        tint: isSelected ? AppIconTint.onAccent : AppIconTint.neutral,
                        style: .line,
                        isActive: false
                    )
                    Text(verbatim: device.title)
                } else {
                    Text("All Devices")
                }
            }
            .lineLimit(1)
            .fixedSize()
            .font(.callout.weight(.semibold))
            .foregroundStyle(isSelected ? AppTheme.Text.onAccent : AppTheme.Text.secondary)
            .padding(.horizontal, 9)
            .frame(maxHeight: .infinity)
            .background(Capsule().fill(isSelected ? AppTheme.Accent.primary : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(device.map { Text(verbatim: $0.title) } ?? Text("All Devices"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
