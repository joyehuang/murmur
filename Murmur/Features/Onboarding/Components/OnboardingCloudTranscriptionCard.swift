import AppKit
import SwiftUI

struct OnboardingCloudTranscriptionCard: View {
    let providerOptions: [any CloudProvider]
    @Binding var selectedProviderKey: String

    @EnvironmentObject private var transcriptionModelManager: TranscriptionModelManager
    @State private var apiKey = ""
    @State private var isVerifying = false
    @State private var activeVerificationID: UUID?
    @State private var verificationMessage: String?
    @State private var verificationDetailMessage: String?
    @State private var verificationSucceeded = false
    @State private var isSwitchingProvider = false
    @State private var isLoadingOpenRouterModels = false

    private var selectedProvider: (any CloudProvider)? {
        providerOptions.first {
            $0.providerKey.caseInsensitiveCompare(selectedProviderKey) == .orderedSame
        } ?? providerOptions.first
    }

    private var trimmedAPIKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSelectedProviderConnected: Bool {
        guard let selectedProvider else { return false }
        return APIKeyManager.shared.hasAPIKey(forProvider: selectedProvider.providerKey)
    }

    private var canVerify: Bool {
        !trimmedAPIKey.isEmpty && !isVerifying
    }

    var body: some View {
        cloudSetup
        .onAppear {
            if selectedProviderKey.isEmpty, let selectedProvider {
                selectedProviderKey = selectedProvider.providerKey
            }
            refreshVerificationState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .aiProviderKeyChanged)) { _ in
            refreshVerificationState()
        }
        .onChange(of: selectedProviderKey) { _, _ in
            handleProviderChange()
        }
        .onChange(of: apiKey) { _, _ in
            guard !apiKey.isEmpty else { return }
            verificationSucceeded = false
            verificationMessage = nil
            verificationDetailMessage = nil
        }
        .task(id: selectedProviderKey) {
            await loadOpenRouterModelsIfNeeded()
        }
    }

    private var cloudSetup: some View {
        VStack(alignment: .leading, spacing: 14) {
            providerSummary

            if isSelectedProviderConnected {
                verifiedProviderSummary
                if selectedProvider?.modelProvider == .openRouter,
                    selectedProvider?.models.isEmpty == true
                {
                    HStack(spacing: 8) {
                        if isLoadingOpenRouterModels {
                            ProgressView()
                                .controlSize(.small)
                            Text("Refreshing")
                        } else {
                            Text("No models loaded.")
                            Button("Refresh") {
                                Task { await loadOpenRouterModelsIfNeeded() }
                            }
                        }
                    }
                    .font(.callout)
                    .foregroundColor(AppTheme.Text.secondary)
                }
            } else {
                apiKeyField
                verificationFooter
            }
        }
    }

    private var providerSummary: some View {
        HStack(alignment: .center, spacing: 10) {
            if let selectedProvider {
                ProviderBrandIcon(
                    descriptor: descriptor(for: selectedProvider),
                    fallbackSystemImage: "captions.bubble.fill",
                    isSelected: true,
                    size: 28,
                    iconSize: 15
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(selectedProvider.providerKey)
                        .font(.body.weight(.semibold))
                        .foregroundColor(AppTheme.Text.primary)

                    // The model onboarding sets up: the provider's first real-time model.
                    if let model = selectedProvider.models.first(where: \.supportsStreaming)
                        ?? selectedProvider.models.first
                    {
                        Text(verbatim: model.displayName)
                            .font(.subheadline)
                            .foregroundColor(AppTheme.Text.secondary)
                    }
                }
            }

            Spacer(minLength: 0)

            if providerOptions.count > 1 {
                Button {
                    isSwitchingProvider.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text("Switch provider")
                        AppIcon(isSwitchingProvider ? "chevron.up" : "chevron.down", size: 11, tint: AppIconTint.neutral)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(AppTheme.Text.secondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(AppTheme.Surface.controlActive))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $isSwitchingProvider, arrowEdge: .bottom) {
                    TranscriptionProviderSelectionCard(
                        providerOptions: providerOptions,
                        selectedProviderKey: $selectedProviderKey
                    )
                    .frame(width: 430)
                    .padding(10)
                }
            }
        }
    }

    private var apiKeyField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text(apiKeyLabel)
                    .font(.callout.weight(.semibold))
                    .foregroundColor(AppTheme.Text.primary)

                Spacer()

                if let apiKeyURL {
                    Button {
                        NSWorkspace.shared.open(apiKeyURL)
                    } label: {
                        HStack(spacing: 4) {
                            Text("Get API key")
                            AppIcon("arrow.up.right", size: 11, tint: AppIconTint.neutral)
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(AppTheme.Text.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            SecureField(apiKeyPlaceholder, text: $apiKey)
                .textFieldStyle(.plain)
                .font(.body)
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                        .fill(AppTheme.Surface.control)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                        .stroke(AppTheme.Border.control.opacity(0.45), lineWidth: 1)
                )
        }
    }

    private var verificationFooter: some View {
        HStack(alignment: .center, spacing: 12) {
            statusLine

            Spacer(minLength: 12)

            Button(action: verifyAPIKey) {
                HStack(spacing: 6) {
                    if isVerifying {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Text(isVerifying ? LocalizedStringKey("Testing...") : LocalizedStringKey("Test connection"))
                }
            }
            .glassPrimaryButton(.regular)
            .disabled(!canVerify)
        }
        .padding(.top, 2)
    }

    private var verifiedProviderSummary: some View {
        HStack(alignment: .center, spacing: 9) {
            AppIcon("checkmark.circle.fill", size: 18, tint: AppIconTint.ink)

            Text("Connection verified.")
                .font(.callout.weight(.semibold))
                .foregroundColor(AppTheme.Text.primary)

            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private var statusLine: some View {
        if let verificationMessage {
            HStack(alignment: .top, spacing: 7) {
                AppIcon(
                    verificationSucceeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                    size: 13,
                    tint: verificationSucceeded ? AppIconTint.ink : AppIconTint.danger
                )
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    Text(verificationMessage)
                        .font(.callout.weight(.medium))
                        .foregroundColor(verificationSucceeded ? AppTheme.Text.secondary : AppTheme.Status.error)
                        .fixedSize(horizontal: false, vertical: true)

                    if let verificationDetailMessage, !verificationSucceeded {
                        Text(verificationDetailMessage)
                            .font(.subheadline)
                            .foregroundColor(AppTheme.Status.error.opacity(0.82))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else {
            Text("Test the connection to continue.")
                .font(.callout)
                .foregroundColor(AppTheme.Text.secondary)
        }
    }

    private var apiKeyLabel: String {
        guard let selectedProvider else { return String(localized: "API Key") }
        return String(format: String(localized: "%@ API Key"), selectedProvider.providerKey)
    }

    private var apiKeyPlaceholder: String {
        guard let selectedProvider else { return String(localized: "Paste API key") }
        return String(format: String(localized: "Paste %@ API key"), selectedProvider.providerKey)
    }

    private var apiKeyURL: URL? {
        guard let selectedProvider else { return nil }
        return descriptor(for: selectedProvider).apiConsoleURL
    }

    private func refreshVerificationState() {
        verificationSucceeded = isSelectedProviderConnected
        verificationMessage =
            verificationSucceeded
            ? selectedProvider.map {
                String(format: String(localized: "%@ connection verified."), $0.providerKey)
            }
            : nil
        verificationDetailMessage = nil

        if verificationSucceeded {
            apiKey = ""
        }
    }

    private func handleProviderChange() {
        apiKey = ""
        activeVerificationID = nil
        isVerifying = false
        isSwitchingProvider = false
        refreshVerificationState()
    }

    private func verifyAPIKey() {
        let key = trimmedAPIKey
        guard let selectedProvider, !key.isEmpty else { return }

        let verificationID = UUID()
        activeVerificationID = verificationID
        isVerifying = true
        verificationMessage = nil
        verificationDetailMessage = nil
        verificationSucceeded = false
        let providerKey = selectedProvider.providerKey

        Task {
            let result = await selectedProvider.verifyAPIKey(key)

            await MainActor.run {
                guard self.selectedProvider?.providerKey == providerKey,
                    activeVerificationID == verificationID
                else {
                    return
                }

                activeVerificationID = nil
                isVerifying = false

                verificationSucceeded = result.isValid

                if result.isValid {
                    guard APIKeyManager.shared.saveAPIKey(key, forProvider: providerKey) else {
                        verificationSucceeded = false
                        verificationMessage = String(
                            localized: "The key worked, but Murmur could not save it securely.")
                        verificationDetailMessage = nil
                        return
                    }

                    transcriptionModelManager.refreshAllAvailableModels()
                    apiKey = ""
                    verificationMessage = String(format: String(localized: "%@ connection verified."), providerKey)
                    verificationDetailMessage = nil
                    NotificationCenter.default.post(name: .aiProviderKeyChanged, object: nil)
                    Task { await loadOpenRouterModelsIfNeeded() }
                } else {
                    verificationMessage = String(
                        localized: "Could not verify this API key. Check the key and try again.")
                    verificationDetailMessage = result.errorMessage
                }

            }
        }
    }

    private func loadOpenRouterModelsIfNeeded() async {
        guard selectedProvider?.modelProvider == .openRouter,
            selectedProvider?.models.isEmpty == true,
            isSelectedProviderConnected,
            !isLoadingOpenRouterModels
        else { return }

        isLoadingOpenRouterModels = true
        await transcriptionModelManager.refreshOpenRouterCatalog()
        isLoadingOpenRouterModels = false
    }

    private func descriptor(for provider: any CloudProvider) -> ProviderDescriptor {
        ProviderDescriptor(
            displayName: provider.providerKey,
            providerKey: provider.providerKey,
            aiProvider: nil,
            cloudProvider: provider
        )
    }
}

private struct TranscriptionProviderSelectionCard: View {
    let providerOptions: [any CloudProvider]
    @Binding var selectedProviderKey: String

    var body: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8),
            ],
            alignment: .leading,
            spacing: 8
        ) {
            ForEach(providerOptions.map { $0.providerKey }, id: \.self) { providerKey in
                if let provider = providerOptions.first(where: {
                    $0.providerKey.caseInsensitiveCompare(providerKey) == .orderedSame
                }) {
                    TranscriptionProviderChoiceButton(
                        provider: provider,
                        isSelected: selectedProviderKey.caseInsensitiveCompare(provider.providerKey) == .orderedSame,
                        action: {
                            selectedProviderKey = provider.providerKey
                        }
                    )
                }
            }
        }
        .padding(16)
        .background(AppCardBackground())
    }
}

private struct TranscriptionProviderChoiceButton: View {
    let provider: any CloudProvider
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                ProviderBrandIcon(
                    descriptor: descriptor,
                    fallbackSystemImage: "captions.bubble.fill",
                    isSelected: isSelected,
                    size: 28,
                    iconSize: 15
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(provider.providerKey)
                        .font(.callout.weight(.semibold))
                        .foregroundColor(AppTheme.Text.primary)
                        .lineLimit(1)

                    if isRecommended {
                        RecommendedTranscriptionProviderPill()
                    }
                }

                Spacer(minLength: 0)

                if isSelected {
                    AppIcon("checkmark.circle.fill", size: 14, tint: AppIconTint.neutral)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 54)
            .background(AppCardBackground(isSelected: isSelected))
            .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(provider.providerKey)
    }

    private var descriptor: ProviderDescriptor {
        ProviderDescriptor(
            displayName: provider.providerKey,
            providerKey: provider.providerKey,
            aiProvider: nil,
            cloudProvider: provider
        )
    }

    private var isRecommended: Bool {
        provider.providerKey.caseInsensitiveCompare("AssemblyAI") == .orderedSame
    }
}

private struct RecommendedTranscriptionProviderPill: View {
    var body: some View {
        Text("Recommended")
            .font(.caption.weight(.semibold))
            .foregroundColor(AppTheme.Text.muted)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(AppTheme.Surface.control.opacity(0.55)))
            .overlay(
                Capsule()
                    .stroke(AppTheme.Border.control.opacity(0.28), lineWidth: 1)
            )
    }
}
