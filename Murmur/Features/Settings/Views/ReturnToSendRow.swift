import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One switch per app for pressing Return after pasting.
struct ReturnToSendRow: View {
    @State private var apps = ReturnToSendSettings.apps
    @State private var isExpanded = false

    private struct Row: Identifiable {
        let id: String
        let name: String
        let icon: NSImage?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Text("Press Return After Pasting")
                        InfoTip("Off for every app until you switch it on. In a terminal, Return runs the text at once. Murmur does not press Return when you correct part of a draft or when another app has come to the front.")
                    }
                    Spacer()
                    Text(verbatim: summary)
                        .foregroundStyle(AppTheme.Text.secondary)
                        .lineLimit(1)
                    AppIcon("chevron.right", size: 13, tint: AppIconTint.neutral)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        Toggle(isOn: binding(for: row.id)) {
                            HStack(spacing: 8) {
                                if let icon = row.icon {
                                    Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                                }
                                Text(verbatim: row.name)
                            }
                        }
                    }
                    Button("Add App…", action: addApp)
                }
                .padding(.leading, 4)
                .transition(.opacity)
            }
        }
    }

    private var rows: [Row] {
        let known = ReturnToSendSettings.suggestedBundleIDs
        let added = apps.keys.filter { !known.contains($0) }.sorted()
        return (known + added).compactMap { id in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
                return apps[id] == true ? Row(id: id, name: id, icon: nil) : nil
            }
            return Row(id: id, name: Self.name(of: url), icon: NSWorkspace.shared.icon(forFile: url.path))
        }
    }

    private var summary: String {
        let names = rows.filter { apps[$0.id] == true }.map(\.name)
        return names.isEmpty ? String(localized: "Off") : names.formatted(.list(type: .and, width: .narrow))
    }

    private static func name(of url: URL) -> String {
        FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding(get: { apps[id] == true }, set: { set($0, for: id) })
    }

    private func set(_ isOn: Bool, for id: String) {
        apps[id] = isOn
        ReturnToSendSettings.apps = apps
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.prompt = String(localized: "Add")
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
        set(true, for: id)
    }
}
