import SwiftUI

struct OnboardingCleanupScreen: View {
    let setup: OnboardingSetup
    let onBack: () -> Void
    let onContinue: () -> Void

    private enum Choice: Hashable {
        case current
        case off
        case ollama
        case cloud
    }

    @EnvironmentObject private var aiService: AIService
    @ObservedObject private var server = LocalServerMonitor.shared
    @State private var choice: Choice = .off
    @State private var provider: AIProvider = .groq
    @State private var ollamaModels: [String] = []
    @State private var ollamaModel = ""
    @State private var isCheckingOllama = false
    @State private var keyRevision = 0

    private var serverCleansUp: Bool { OnboardingSetup.usesLocalServer(setup.currentModel) }

    var body: some View {
        OnboardingStepScreen(stage: .cleanup) {
            if serverCleansUp {
                serverCard
            } else {
                choices
            }
        } bottomBar: {
            OnboardingBottomBar(
                leadingTitle: "Back",
                primaryTitle: "Continue",
                isPrimaryEnabled: isReady,
                onLeading: onBack,
                onPrimary: apply
            )
        }
        .task {
            if setup.currentCleanup != nil { choice = .current }
            await checkOllama()
        }
        .onReceive(NotificationCenter.default.publisher(for: .aiProviderKeyChanged)) { _ in keyRevision += 1 }
    }

    private var serverCard: some View {
        HStack(alignment: .top, spacing: 14) {
            AppIcon("sparkles", size: 20, tint: AppIconTint.slate)
            VStack(alignment: .leading, spacing: 6) {
                if case .online(let health) = server.state, health.isPolishConfigured {
                    Text("The server already cleans up your text").font(.body.weight(.semibold))
                    Text("It uses \(health.polishModel ?? "—") with the key on the server. The text is sent to that provider, the audio is not.")
                        .font(.callout).foregroundStyle(AppTheme.Text.secondary)
                } else if case .online = server.state {
                    Text("Cleanup is off on the server").font(.body.weight(.semibold))
                    Text("Dictation works and gives you the plain transcript. To turn cleanup on, set POLISH_API_KEY in server/.env and restart the server.")
                        .font(.callout).foregroundStyle(AppTheme.Text.secondary)
                } else {
                    Text("Cleanup runs on the server, which can't be reached now").font(.body.weight(.semibold))
                    LocalServerReconnectButton()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .appGroupedCard()
    }

    private var choices: some View {
        ScrollView {
            VStack(spacing: 10) {
                if let current = setup.currentCleanup {
                    OnboardingChoiceCard(
                        title: String(localized: "Keep \(current)"),
                        subtitle: String(localized: "What you use now. Nothing changes."),
                        systemImage: "checkmark.seal", isSelected: choice == .current
                    ) { choice = .current }
                }
                OnboardingChoiceCard(
                    title: String(localized: "No cleanup"),
                    subtitle: String(localized: "Fastest, and nothing leaves your Mac. You get what the speech model heard."),
                    systemImage: "text.alignleft", isSelected: choice == .off
                ) { choice = .off }
                OnboardingChoiceCard(
                    title: String(localized: "Ollama on this Mac"),
                    subtitle: String(localized: "Offline cleanup with a model you installed in Ollama."),
                    systemImage: "macbook", isSelected: choice == .ollama
                ) {
                    choice = .ollama
                } details: {
                    ollamaDetails
                }
                OnboardingChoiceCard(
                    title: String(localized: "Cloud model"),
                    subtitle: String(localized: "Uses your own API key. Your text is sent to the provider."),
                    systemImage: "cloud.fill", isSelected: choice == .cloud
                ) {
                    choice = .cloud
                } details: {
                    AIProviderVerificationCard(
                        aiService: aiService,
                        providerOptions: cloudProviders,
                        selectedProvider: $provider,
                        onVerificationChanged: { keyRevision += 1 }
                    )
                }
            }
            .padding(.vertical, 2)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder
    private var ollamaDetails: some View {
        HStack(spacing: 12) {
            if ollamaModels.isEmpty {
                Text(isCheckingOllama ? "Checking…" : "Ollama isn't running, or has no model yet.")
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Check Again") { Task { await checkOllama() } }
                    .glassSecondaryButton(.small)
                    .disabled(isCheckingOllama)
            } else {
                Picker("Model", selection: $ollamaModel) {
                    ForEach(ollamaModels, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                .frame(maxWidth: 320, alignment: .leading)
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 4)
    }

    private var cloudProviders: [AIProvider] {
        let first: [AIProvider] = [.groq, .gemini, .openAI, .openRouter, .anthropic, .cerebras, .mistral]
        return first.filter { $0.supportsEnhancement && $0.requiresAPIKey }
    }

    private func checkOllama() async {
        isCheckingOllama = true
        ollamaModels = await aiService.refreshOllamaAvailability().models.map(\.name)
        if !ollamaModels.contains(ollamaModel) { ollamaModel = ollamaModels.first ?? "" }
        isCheckingOllama = false
    }

    private var isReady: Bool {
        if serverCleansUp { return true }
        switch choice {
        case .current, .off: return true
        case .ollama: return !ollamaModel.isEmpty
        case .cloud: return keyRevision >= 0 && APIKeyManager.shared.hasAPIKey(forProvider: provider.rawValue)
        }
    }

    private func apply() {
        if serverCleansUp {
            setup.turnOffCleanup()
        } else {
            switch choice {
            case .current:
                break
            case .off:
                setup.turnOffCleanup()
            case .ollama:
                aiService.selectedProvider = .ollama
                aiService.selectModel(ollamaModel, for: .ollama)
                setup.cleanUp(with: .ollama, model: ollamaModel)
            case .cloud:
                aiService.selectedProvider = provider
                aiService.selectModel(provider.defaultModel, for: provider)
                setup.cleanUp(with: provider, model: provider.defaultModel)
            }
        }
        onContinue()
    }
}
