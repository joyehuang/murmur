import SwiftUI

struct OnboardingEngineScreen: View {
    let setup: OnboardingSetup
    let onBack: () -> Void
    let onContinue: () -> Void

    private enum Choice: Hashable {
        case current
        case builtIn
        case server
        case cloud
    }

    @EnvironmentObject private var models: TranscriptionModelManager
    @EnvironmentObject private var whisper: WhisperModelManager
    @EnvironmentObject private var fluidAudio: FluidAudioModelManager
    @ObservedObject private var transcribeCpp = TranscribeCppModelManager.shared
    @ObservedObject private var server = LocalServerMonitor.shared
    @State private var choice: Choice = .builtIn
    @State private var userTouchedChoice = false
    @State private var builtInName = OnboardingSetup.builtInModelNames[0]
    @State private var cloudProviderKey = ""
    @State private var isChecking = false
    @State private var applyError: String?

    var body: some View {
        OnboardingStepScreen(stage: .engine) {
            ScrollView {
                VStack(spacing: 10) {
                    detectionBar
                    if let current = setup.currentModel {
                        OnboardingChoiceCard(
                            title: String(localized: "Keep \(current.displayName)"),
                            subtitle: String(localized: "What you use now. Nothing changes."),
                            systemImage: "checkmark.seal", isSelected: choice == .current
                        ) { selectChoice(.current) }
                    }
                    OnboardingChoiceCard(
                        title: String(localized: "Built-in model"),
                        subtitle: String(localized: "Runs in Murmur, offline. Download once and you are ready."),
                        systemImage: "macbook", isSelected: choice == .builtIn
                    ) {
                        selectChoice(.builtIn)
                    } details: {
                        builtInModels
                    }
                    OnboardingChoiceCard(
                        title: String(localized: "Murmur server on this Mac"),
                        subtitle: String(localized: "Cohere Transcribe on MLX, with cleanup and a dictionary that learns. Needs Python and a short setup."),
                        systemImage: "server.rack", isSelected: choice == .server
                    ) {
                        selectChoice(.server)
                    } details: {
                        VStack(alignment: .leading, spacing: 6) {
                            OnboardingServerStatus(isChecking: isChecking)
                            if let applyError {
                                HStack(spacing: 6) {
                                    AppIcon("exclamationmark.circle.fill", size: 13, tint: AppIconTint.danger)
                                    Text(verbatim: applyError)
                                        .font(.callout)
                                        .foregroundStyle(AppTheme.Status.error)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    OnboardingChoiceCard(
                        title: String(localized: "Cloud provider"),
                        subtitle: String(localized: "Uses your own API key. Your recordings are sent to the provider."),
                        systemImage: "cloud.fill", isSelected: choice == .cloud
                    ) {
                        selectChoice(.cloud)
                    } details: {
                        OnboardingCloudTranscriptionCard(
                            providerOptions: CloudProviderRegistry.allProviders,
                            selectedProviderKey: $cloudProviderKey
                        )
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize)
        } bottomBar: {
            OnboardingBottomBar(
                leadingTitle: "Back",
                primaryTitle: "Continue",
                isPrimaryEnabled: chosenModelIsReady,
                onLeading: onBack,
                onPrimary: apply
            )
        }
        .task {
            await detect()
            guard !userTouchedChoice else { return }
            if setup.currentModel != nil {
                choice = .current
            } else if case .online = server.state {
                choice = .server
            } else if let downloaded = setup.builtInModels.first(where: { download(for: $0).isDownloaded }) {
                builtInName = downloaded.name
            }
        }
    }

    // MARK: - Detection

    private var detectionBar: some View {
        HStack(spacing: 8) {
            Text(verbatim: detectionSummary)
                .font(.callout)
                .foregroundStyle(AppTheme.Text.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Task { await detect() }
            } label: {
                HStack(spacing: 6) {
                    if isChecking { ProgressView().controlSize(.small) }
                    Text("Check This Mac")
                }
            }
            .glassSecondaryButton(.regular)
            .disabled(isChecking)
        }
        .padding(.horizontal, 4)
    }

    private var detectionSummary: String {
        if isChecking { return String(localized: "Looking for speech models on this Mac…") }
        var found = setup.builtInModels.filter { download(for: $0).isDownloaded }.map(\.displayName)
        if case .online = server.state { found.append(String(localized: "Murmur server")) }
        guard !found.isEmpty else { return String(localized: "No speech model is ready on this Mac yet.") }
        return String(localized: "Ready on this Mac: \(found.formatted(.list(type: .and)))")
    }

    private func detect() async {
        isChecking = true
        whisper.loadAvailableModels()
        models.refreshAllAvailableModels()
        await server.check()
        isChecking = false
    }

    // MARK: - Built-in models

    private var builtInModels: some View {
        VStack(spacing: 0) {
            ForEach(setup.builtInModels, id: \.name) { model in
                if model.name != OnboardingSetup.builtInModelNames[0] { Divider().padding(.leading, 34) }
                OnboardingBuiltInModelRow(
                    model: model,
                    download: download(for: model),
                    isRecommended: model.name == OnboardingSetup.builtInModelNames[0],
                    isSelected: builtInName == model.name
                ) {
                    builtInName = model.name
                    userTouchedChoice = true
                    applyError = nil
                }
            }
        }
    }

    private func download(for model: any TranscriptionModel) -> OnboardingModelDownload {
        switch model {
        case let model as TranscribeCppModel:
            return OnboardingModelDownload(
                size: model.size,
                isDownloaded: transcribeCpp.isModelDownloaded(model),
                progress: transcribeCpp.isModelDownloading(model)
                    ? transcribeCpp.downloadStatus(for: model)?.fractionCompleted ?? 0 : nil,
                start: { transcribeCpp.startDownload(model) },
                cancel: { transcribeCpp.cancelDownload(model) })
        case let model as FluidAudioModel:
            return OnboardingModelDownload(
                size: model.size,
                isDownloaded: fluidAudio.isFluidAudioModelDownloaded(model),
                progress: fluidAudio.isFluidAudioModelDownloading(model)
                    ? fluidAudio.downloadStatus(for: model)?.fractionCompleted ?? 0 : nil,
                start: { fluidAudio.startDownload(model) },
                cancel: { fluidAudio.cancelDownload(model) })
        case let model as WhisperModel:
            return OnboardingModelDownload(
                size: model.size,
                isDownloaded: whisper.availableModels.contains { $0.name == model.name },
                progress: whisper.isDownloading(modelNamed: model.name)
                    ? whisper.downloadFraction(modelNamed: model.name) : nil,
                start: { whisper.startDownload(model) },
                cancel: { whisper.cancelDownload(model) })
        default:
            return OnboardingModelDownload(size: "", isDownloaded: false, progress: nil, start: {}, cancel: {})
        }
    }

    // MARK: - Result

    private var chosenBuiltIn: (any TranscriptionModel)? {
        setup.builtInModels.first { $0.name == builtInName }
    }

    private var cloudModel: (any TranscriptionModel)? {
        guard
            let provider = CloudProviderRegistry.allProviders.first(where: {
                $0.providerKey.caseInsensitiveCompare(cloudProviderKey) == .orderedSame
            }), APIKeyManager.shared.hasAPIKey(forProvider: provider.providerKey)
        else { return nil }
        return provider.models.first(where: \.supportsStreaming) ?? provider.models.first
    }

    private var chosenModelIsReady: Bool {
        switch choice {
        case .current: return setup.currentModel != nil
        case .builtIn: return chosenBuiltIn.map { download(for: $0).isDownloaded } ?? false
        case .server:
            if case .online = server.state { return true }
            return false
        case .cloud: return cloudModel != nil
        }
    }

    private func selectChoice(_ newChoice: Choice) {
        choice = newChoice
        userTouchedChoice = true
        applyError = nil
    }

    private func apply() {
        applyError = nil
        switch choice {
        case .current:
            onContinue()
        case .builtIn:
            guard let model = chosenBuiltIn else { return }
            setup.use(model)
            onContinue()
        case .server:
            guard let model = setup.localServerModel() else {
                applyError = String(localized: "Could not save the Murmur server model. Please try again.")
                return
            }
            setup.use(model)
            onContinue()
        case .cloud:
            guard let model = cloudModel else { return }
            setup.use(model)
            onContinue()
        }
    }
}

struct OnboardingModelDownload {
    let size: String
    let isDownloaded: Bool
    /// Nil unless a download is running.
    let progress: Double?
    let start: () -> Void
    let cancel: () -> Void
}

private struct OnboardingBuiltInModelRow: View {
    let model: any TranscriptionModel
    let download: OnboardingModelDownload
    let isRecommended: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            OnboardingRadio(isSelected: isSelected)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: model.displayName).font(.callout.weight(.semibold))
                    Text(verbatim: download.size).font(.caption).foregroundStyle(AppTheme.Text.secondary)
                    if isRecommended {
                        Text("Recommended").font(.caption.weight(.semibold)).foregroundStyle(AppTheme.Text.secondary)
                    }
                }
                Text(verbatim: blurb)
                    .font(.caption)
                    .foregroundStyle(AppTheme.Text.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let progress = download.progress {
                ProgressView(value: progress).frame(width: 80)
                Text(progress, format: .percent.precision(.fractionLength(0)))
                    .font(.caption).monospacedDigit().foregroundStyle(AppTheme.Text.secondary)
                Button("Cancel", action: download.cancel).glassSecondaryButton(.small)
            } else if download.isDownloaded {
                Text("Ready").font(.caption.weight(.semibold)).foregroundStyle(AppTheme.Status.positive)
            } else {
                Button("Download") {
                    onSelect()
                    download.start()
                }
                .glassSecondaryButton(.small)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var blurb: String {
        switch model.name {
        case "cohere-transcribe-2.0-nano": return String(localized: "Fast and light. Chinese, English and 12 more languages.")
        case "sensevoice-small": return String(localized: "Smallest. Chinese, Cantonese, English, Japanese and Korean.")
        case "cohere-transcribe-2.0": return String(localized: "Most accurate for 14 languages, but slower.")
        case "parakeet-ultra": return String(localized: "Very fast for European languages. No Chinese.")
        default: return String(localized: "Whisper, for languages the others do not cover.")
        }
    }
}

/// The one-click check of the local server, with the way forward for each result.
private struct OnboardingServerStatus: View {
    let isChecking: Bool
    @ObservedObject private var server = LocalServerMonitor.shared

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            switch server.state {
            case .online(let health):
                OnboardingDoneMark(size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connected to \(LocalServerMonitor.address)").font(.callout.weight(.semibold))
                    if let model = health.speechModel {
                        Text(verbatim: model).font(.caption).foregroundStyle(AppTheme.Text.secondary)
                    }
                }
                Spacer(minLength: 0)
            case .unknown:
                ProgressView().controlSize(.small)
                Text("Checking…").font(.callout)
                Spacer(minLength: 0)
            case .unreachable(let problem):
                AppIcon("exclamationmark.triangle.fill", size: 18, tint: AppIconTint.warning)
                Text(verbatim: server.reconnectError ?? problem.reason)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !server.canStart {
                    Link(
                        "How to Install",
                        destination: AppIdentity.repositoryURL.appending(path: "blob/main/server/README.md"))
                }
                LocalServerReconnectButton()
            }
        }
        .padding(.vertical, 4)
    }
}
