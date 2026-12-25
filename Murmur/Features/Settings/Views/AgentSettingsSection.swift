import SwiftUI

/// What Murmur tells agents, and what they may ask.
@MainActor
struct AgentSettingsSection: View {
    @AppStorage(SpeechAttachment.enabledKey) private var attachesContext = false
    @AppStorage(AgentAskCenter.enabledKey) private var showsQuestions = true
    @State private var copied: String?

    var body: some View {
        SettingsSection("Context & Agents") {
            Toggle(isOn: $attachesContext) {
                rowLabel(
                    "Attach Selected and Copied Text",
                    info: "Attaches the text you have selected, and what you copied up to 3 seconds before or while speaking. It helps to spell names and code, and is saved with murmurs, so Webhook, Markdown and your agent get it too. With cloud clean-up it is sent to that provider. Password fields and contents marked as private are never read.",
                    detail: "So your agent knows what “look into this error” means. Needs the Murmur server for clean-up."
                )
            }
            .onChange(of: attachesContext) { _, _ in ClipboardWatcher.shared.refresh() }
            .searchAnchor(.attachContext)

            Toggle(isOn: $showsQuestions) {
                rowLabel(
                    "Answer Agents by Voice",
                    info: "When a coding agent is done or needs a permission, a small panel shows its question. Start a recording as usual to answer it. The panel never speaks and never takes the focus. Needs the Murmur server and a hook in your agent.",
                    detail: "Shows questions from Claude Code, Pi and others at the top of the screen."
                )
            }
            .onChange(of: showsQuestions) { _, _ in AgentAskCenter.shared.refresh() }
            .searchAnchor(.agentQuestions)

            LabeledContent {
                copyButton(AgentIntegrationPaths.mcpInstallCommand, title: "Copy Install Command")
            } label: {
                rowLabel(
                    "Let Agents Search Murmur (MCP)",
                    info: "Run the command in a terminal. It adds Murmur to Claude Code, Codex, Cursor and Pi. Add --dry-run to only see what would change. What an agent looks up, including recent dictations, goes to its model provider.",
                    code: AgentIntegrationPaths.mcpInstallCommand
                )
            }
            .searchAnchor(.agentMCP)

            LabeledContent {
                HStack(spacing: 10) {
                    if AgentIntegrationPaths.hasHookScript {
                        Text("On").foregroundStyle(AppTheme.Status.positive)
                    } else {
                        Text("No script").foregroundStyle(AppTheme.Text.secondary)
                    }
                    copyButton("~/" + AgentIntegrationPaths.hookScript, title: "Copy Path")
                }
            } label: {
                rowLabel(
                    "Your Own Script Before Pasting",
                    info: "Put an executable file at this path. The Murmur server runs it with the finished text as JSON. It can change the text, keep it as a murmur, or use it itself so that nothing is pasted.",
                    code: "~/" + AgentIntegrationPaths.hookScript
                )
            }
            .searchAnchor(.postTranscribeScript)
        }
    }

    private func rowLabel(
        _ title: LocalizedStringKey, info: LocalizedStringKey, detail: LocalizedStringKey? = nil, code: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(title)
                InfoTip(info)
            }
            Group {
                if let detail { Text(detail).font(.caption) }
                if let code {
                    Text(verbatim: code).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            .foregroundStyle(AppTheme.Text.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copyButton(_ text: String, title: LocalizedStringKey) -> some View {
        Button {
            _ = ClipboardManager.copyToClipboard(text)
            copied = text
            Task {
                try? await Task.sleep(for: .seconds(2))
                if copied == text { copied = nil }
            }
        } label: {
            Text(copied == text ? "Copied ✓" : title)
        }
    }
}
