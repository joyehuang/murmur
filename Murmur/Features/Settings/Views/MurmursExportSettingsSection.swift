import AppKit
import SwiftUI

@MainActor
struct MurmursExportSettingsSection: View {
    @ObservedObject private var exportService = MurmurExportService.shared
    @State private var isMarkdownExpanded = false
    @State private var isWebhookExpanded = false
    @State private var isAdvancedExpanded = false
    @State private var didCopyAgentPrompt = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        SettingsSection(
            "Murmurs & Integrations",
            footer: "Murmurs are always saved in your local notebook and searchable offline. Enable Markdown export or a Webhook anytime to connect Obsidian or your own Agent."
        ) {
            // Tier 1a: Default Local Notebook (always on)
            LabeledContent {
                HStack(spacing: 6) {
                    Circle()
                        .fill(AppTheme.Status.positive)
                        .frame(width: 7, height: 7)
                    Text("Saved locally & searchable")
                        .foregroundStyle(AppTheme.Text.secondary)
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Local Notebook")
                    Text("Default")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.Text.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(AppTheme.Surface.subtle, in: Capsule())
                }
            }

            // Quick Agent Integration Prompt (one-click copy for Claude Code / Codex / OpenClaw / Pi)
            LabeledContent {
                HStack(spacing: 10) {
                    if didCopyAgentPrompt {
                        HStack(spacing: 4) {
                            AppIcon("checkmark.circle.fill", size: 13, tint: AppTheme.Status.positive)
                            Text("Copied ✓")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(AppTheme.Status.positive)
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }

                    Button {
                        copyAgentPrompt()
                    } label: {
                        HStack(spacing: 5) {
                            AppIcon(
                                didCopyAgentPrompt ? "checkmark" : "doc.on.doc",
                                size: 13,
                                tint: didCopyAgentPrompt ? AppTheme.Status.positive : AppIconTint.ink
                            )
                            Text("Copy Prompt for Your Agent")
                        }
                    }
                    .help(Text("Copy a ready-to-paste integration prompt for Claude Code, Codex, OpenClaw, or Pi."))
                }
                .animation(.easeOut(duration: 0.16), value: didCopyAgentPrompt)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("Connect Your Agent")
                        InfoTip("Copy a self-contained setup prompt with Murmur's local endpoints, data paths, Webhook payload, and CLI stdin JSON contract for Claude Code, Codex, OpenClaw, or Pi.")
                    }
                    Text("Paste into Claude Code, Codex, OpenClaw, or Pi to set up scripts, Webhooks, or daily digests.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Tier 1b: Local Markdown Folder Export
            ExpandableSettingsRow(
                isExpanded: $isMarkdownExpanded,
                isEnabled: $exportService.config.markdownEnabled,
                label: "Local Markdown Folder",
                infoMessage: "Automatically write or append new murmurs as Markdown files in a local folder such as an Obsidian Vault Inbox."
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField(
                            "e.g. ~/Documents/Obsidian/Inbox",
                            text: $exportService.config.markdownDirectory
                        )
                        .textFieldStyle(.roundedBorder)

                        Button("Choose Folder…") {
                            chooseMarkdownFolder()
                        }

                        if !exportService.config.markdownDirectory.isEmpty {
                            Button("Open") {
                                openMarkdownFolder()
                            }
                        }
                    }

                    SettingsPicker(
                        "File Layout",
                        selection: $exportService.config.markdownFileMode,
                        options: MurmurMarkdownFileMode.allCases,
                        title: { $0.displayName }
                    )

                    HStack(spacing: 10) {
                        Button {
                            Task { await exportService.save() }
                        } label: {
                            Text("Save")
                        }
                        .disabled(exportService.isSaving)

                        Button {
                            Task { await exportService.testMarkdownDirectory() }
                        } label: {
                            HStack(spacing: 4) {
                                if exportService.isTestingMarkdown {
                                    ProgressView().controlSize(.mini)
                                }
                                Text("Verify Folder")
                            }
                        }
                        .disabled(exportService.isTestingMarkdown)

                        if let result = exportService.markdownTestResult {
                            statusLabel(for: result)
                        }
                    }
                }
            }

            // Tier 2: Generic Webhook (HTTP POST)
            ExpandableSettingsRow(
                isExpanded: $isWebhookExpanded,
                isEnabled: $exportService.config.webhookEnabled,
                label: "Webhook (HTTP POST)",
                infoMessage: "Automatically POST structured JSON (id, text, created_at, device) to your own endpoint or agent whenever a new murmur is saved."
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("Webhook URL") {
                        TextField("https://example.com/webhooks/murmur", text: $exportService.config.webhookURL)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 420)
                    }

                    LabeledContent("Bearer Token") {
                        HStack(spacing: 6) {
                            SecureField(
                                exportService.serverHasWebhookToken
                                    ? String(localized: "Saved (\(exportService.serverWebhookTokenPreview)) — enter to replace")
                                    : String(localized: "Optional"),
                                text: $exportService.webhookToken
                            )
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 420)

                            if !exportService.webhookToken.isEmpty || exportService.serverHasWebhookToken {
                                Button("Clear") {
                                    exportService.clearWebhookToken()
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    LabeledContent {
                        TextField(
                            "X-Source: murmur (one Header: Value per line)",
                            text: $exportService.customHeadersText,
                            axis: .vertical
                        )
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...3)
                        .frame(maxWidth: 420)
                    } label: {
                        HStack(spacing: 4) {
                            Text("Custom Headers")
                            InfoTip("Optional HTTP headers sent with each request, one \"Header: Value\" pair per line.")
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { await exportService.save() }
                        } label: {
                            Text("Save")
                        }
                        .disabled(exportService.isSaving)

                        Button {
                            Task { await exportService.testWebhook() }
                        } label: {
                            HStack(spacing: 5) {
                                if exportService.isTestingWebhook {
                                    ProgressView().controlSize(.mini)
                                }
                                Text("Send Test")
                            }
                        }
                        .disabled(exportService.isTestingWebhook || exportService.config.webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if let result = exportService.webhookTestResult {
                            statusLabel(for: result)
                        }
                    }
                }
            }

            // Tier 3: Collapsible Advanced SSH / Local CLI Handoff
            ExpandableSettingsRow(
                title: "Advanced: SSH / Local Command",
                isExpanded: $isAdvancedExpanded
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    if exportService.serverHandoffConfigured && exportService.config.handoffSSHHost.isEmpty && exportService.config.handoffLocalCommand.isEmpty {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(AppTheme.Status.positive)
                                .frame(width: 7, height: 7)
                            Text(
                                exportService.serverEffectiveSSHHost.isEmpty
                                    ? String(localized: "Active via server environment (\(HandoffAgent.name) · SSH). Leave fields empty to keep your existing setup.")
                                    : String(localized: "Active via server environment (\(exportService.serverEffectiveSSHHost)). Leave fields empty to keep your existing setup.")
                            )
                            .font(.callout)
                            .foregroundStyle(AppTheme.Text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppTheme.Surface.subtle, in: RoundedRectangle(cornerRadius: AppTheme.Radius.medium))
                    }

                    SettingsPicker(
                        "Delivery Channel",
                        selection: $exportService.config.handoffTransport,
                        options: MurmurHandoffTransport.allCases,
                        title: { $0.displayName }
                    )

                    if exportService.config.handoffTransport == .ssh {
                        LabeledContent("SSH Host") {
                            TextField("user@host", text: $exportService.config.handoffSSHHost)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 380)
                        }
                        LabeledContent("Remote Command") {
                            TextField("python3 ~/bin/murmur-ingest.py", text: $exportService.config.handoffSSHCommand)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 380)
                        }
                        LabeledContent("SSH Key Path") {
                            TextField("Optional (defaults to ~/.ssh/id_ed25519)", text: $exportService.config.handoffSSHKey)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 380)
                        }
                    } else {
                        LabeledContent("Local Command") {
                            TextField("e.g. ~/bin/my-agent-ingest (reads JSON from stdin)", text: $exportService.config.handoffLocalCommand)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 420)
                        }
                    }

                    LabeledContent("Agent Name") {
                        TextField("Agent", text: $exportService.agentName)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 220)
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { await exportService.save() }
                        } label: {
                            Text("Save")
                        }
                        .disabled(exportService.isSaving)

                        Button {
                            Task { await exportService.testHandoff() }
                        } label: {
                            HStack(spacing: 5) {
                                if exportService.isTestingHandoff {
                                    ProgressView().controlSize(.mini)
                                }
                                Text("Test Connection")
                            }
                        }
                        .disabled(exportService.isTestingHandoff)

                        if let result = exportService.handoffTestResult {
                            statusLabel(for: result)
                        }
                    }
                }
            }

            if let saveError = exportService.saveError {
                Text(verbatim: saveError)
                    .font(.callout)
                    .foregroundStyle(AppTheme.Status.warningStrong)
            } else if exportService.lastSavedAt != nil {
                Text("Export settings saved.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.Status.positive)
            }
        }
        .searchAnchor(.murmursExport)
        .onAppear {
            isMarkdownExpanded = exportService.config.markdownEnabled
            isWebhookExpanded = exportService.config.webhookEnabled
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
        .task {
            await exportService.refreshFromServer()
            if exportService.config.markdownEnabled { isMarkdownExpanded = true }
            if exportService.config.webhookEnabled { isWebhookExpanded = true }
        }
    }

    @ViewBuilder
    private func statusLabel(for result: MurmurExportTestResult) -> some View {
        HStack(spacing: 5) {
            AppIcon(
                result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                size: 13,
                tint: result.ok ? AppTheme.Status.positive : AppTheme.Status.warningStrong
            )
            Text(verbatim: result.message)
                .font(.caption)
                .foregroundStyle(result.ok ? AppTheme.Status.positive : AppTheme.Status.warningStrong)
                .lineLimit(2)
        }
    }

    private func chooseMarkdownFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose Folder")
        if !exportService.config.markdownDirectory.isEmpty {
            let expanded = (exportService.config.markdownDirectory as NSString).expandingTildeInPath
            panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
        }
        if panel.runModal() == .OK, let url = panel.url {
            exportService.config.markdownDirectory = url.path
            exportService.config.markdownEnabled = true
            isMarkdownExpanded = true
            Task { await exportService.save() }
        }
    }

    private func copyAgentPrompt() {
        let prompt = MurmurAgentPromptBuilder.buildCurrentPrompt()
        _ = ClipboardManager.copyToClipboard(prompt)
        copyFeedbackTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            didCopyAgentPrompt = true
        }
        copyFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                didCopyAgentPrompt = false
            }
        }
    }

    private func openMarkdownFolder() {
        let expanded = (exportService.config.markdownDirectory as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: expanded, isDirectory: true))
    }
}
