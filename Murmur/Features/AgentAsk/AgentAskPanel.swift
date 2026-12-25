import AppKit
import SwiftUI

/// A small panel under the menu bar. Clicks work, but it never becomes key, so typing stays where it was.
@MainActor
final class AgentAskPanelController {
    // Room for the longest question; the empty part is transparent and lets clicks through.
    private static let size = NSSize(width: 460, height: 320)
    private var panel: NSPanel?

    func show(center: AgentAskCenter) {
        guard panel == nil else { return }
        guard let screen = RecorderScreenResolver.resolve() else { return }
        // The notch recorder uses the same place.
        let offset: CGFloat = RecorderPanelStyle.stored == .notch ? 64 : 4
        let area = screen.visibleFrame
        let frame = NSRect(
            x: area.midX - Self.size.width / 2, y: area.maxY - offset - Self.size.height,
            width: Self.size.width, height: Self.size.height)
        let panel = AgentAskPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Murmur Agent Question"
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setHostedContent(NSHostingView(rootView: AgentAskView(center: center)))
        panel.setFrame(frame, display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.animator().alphaValue = 1
        self.panel = panel
    }

    func hide() {
        guard let panel else { return }
        self.panel = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { panel.close() }
        }
    }
}

private final class AgentAskPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct AgentAskView: View {
    @ObservedObject var center: AgentAskCenter

    var body: some View {
        VStack(spacing: 0) {
            if let ask = center.shown {
                card(for: ask)
                    .id(ask.id)
                    .transition(.opacity)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .animation(.easeOut(duration: 0.18), value: center.shown?.id)
        .animation(.easeOut(duration: 0.18), value: center.phase)
        .preferredColorScheme(.dark)
    }

    private func card(for ask: AgentAsk) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header(for: ask)
            if ask.isPermission {
                PermissionText(text: ask.message)
            } else {
                Text(verbatim: ask.summary)
                    .font(.callout)
                    .foregroundStyle(AppTheme.OnDark.text)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(Text(verbatim: ask.message))
            }
            if ask.isAnswerable {
                footer(for: ask)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HUDPanelBackground(cornerRadius: AppTheme.Radius.large))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                .strokeBorder(AppTheme.OnDark.fill, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
    }

    private func header(for ask: AgentAsk) -> some View {
        HStack(spacing: 6) {
            AppIcon("apple.terminal.fill", size: 14, tint: AppIconTint.onAccent.opacity(0.66), style: .line)
            Text(verbatim: ask.agent)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.OnDark.text)
            if let title = ask.title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.OnDark.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if center.waitingCount > 0 {
                Text("\(center.waitingCount) more")
                    .font(.caption)
                    .foregroundStyle(AppTheme.OnDark.textTertiary)
            }
            Button {
                center.dismiss(ask)
            } label: {
                AppIcon("xmark", size: 11, tint: AppIconTint.onAccent.opacity(0.66), label: String(localized: "Close without answering"))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("Close without answering"))
            .disabled(center.phase != .waiting)
        }
    }

    @ViewBuilder
    private func footer(for ask: AgentAsk) -> some View {
        HStack(spacing: 8) {
            switch center.phase {
            case .waiting:
                hint
                Spacer(minLength: 8)
                if ask.isPermission {
                    AgentAskButton(title: "Deny") { center.decide(ask, allow: false) }
                    AgentAskButton(title: "Allow", isProminent: true) { center.decide(ask, allow: true) }
                }
            case .listening:
                Circle().fill(AppTheme.Status.error).frame(width: 7, height: 7)
                status("Listening. Your answer goes to \(ask.agent).")
                Spacer(minLength: 8)
                AgentAskButton(title: "Paste Instead") { center.stopAnswering() }
            case .transcribing, .sending:
                ProgressView().controlSize(.mini)
                status("Sending…")
            case .done(let text):
                AppIcon("checkmark", size: 12, tint: AppTheme.Status.positive, strokeWidth: 2.5)
                Text(verbatim: text).font(.caption.weight(.medium)).foregroundStyle(AppTheme.OnDark.textSecondary)
            }
        }
        .frame(minHeight: 24)
    }

    private var hint: some View {
        let shortcut = ShortcutStore.shortcut(for: .primaryRecording)?.displayString
        let mode = UserDefaults.standard.string(forKey: "primaryRecordingShortcutMode")
        return Group {
            if let shortcut, mode == RecordingShortcutManager.Mode.hybrid.rawValue
                || mode == RecordingShortcutManager.Mode.pushToTalk.rawValue
            {
                status("Hold \(shortcut) and speak to answer")
            } else if let shortcut {
                status("Press \(shortcut) and speak to answer")
            } else {
                status("Start a recording to answer")
            }
        }
    }

    private func status(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(AppTheme.OnDark.textTertiary)
            .lineLimit(1)
    }
}

/// The whole command, scrollable: nobody should allow what they cannot see.
private struct PermissionText: View {
    let text: String
    @State private var height: CGFloat = 20

    var body: some View {
        ScrollView(.vertical) {
            Text(verbatim: text)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(AppTheme.OnDark.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollIndicators(height > 130 ? .visible : .hidden)
        .frame(height: min(height, 130))
        .background(AppTheme.OnDark.fillSubtle, in: RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous))
    }
}

private struct AgentAskButton: View {
    let title: LocalizedStringKey
    var isProminent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isProminent ? Color.black : AppTheme.OnDark.text)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(isProminent ? Color.white.opacity(0.92) : AppTheme.OnDark.fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
