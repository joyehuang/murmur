import Foundation
import SwiftUI

/// Applies the choices made during setup to the default mode. Setup can be opened again at any time, so
/// nothing changes until a different choice is confirmed; shortcuts and other modes are never touched.
@MainActor
struct OnboardingSetup {
    let models: TranscriptionModelManager
    let enhancement: AIEnhancementService

    static let localServerModelName = "murmur-local-server"

    /// Built-in models worth starting with. The rest are on the AI Models page.
    static let builtInModelNames = [
        "cohere-transcribe-2.0-nano", "sensevoice-small", "cohere-transcribe-2.0", "parakeet-ultra",
        "ggml-large-v3-turbo-q5_0",
    ]

    var builtInModels: [any TranscriptionModel] {
        Self.builtInModelNames.compactMap { name in TranscriptionModelRegistry.models.first { $0.name == name } }
    }

    private var defaultMode: ModeConfig? {
        ModeManager.shared.configurations.first { $0.isDefault && $0.isEnabled }
    }

    // MARK: - Speech model

    /// The model the default mode uses now, if it can still run.
    var currentModel: (any TranscriptionModel)? {
        guard let key = defaultMode?.selectedTranscriptionModelName else { return nil }
        let usable = models.usableModels
        return TranscriptionModelRegistry.model(forSelectionKey: key, in: models.allAvailableModels)
            .flatMap { model in usable.contains { $0.selectionKey == model.selectionKey } ? model : nil }
    }

    static func usesLocalServer(_ model: (any TranscriptionModel)?) -> Bool {
        guard let custom = model as? CustomCloudModel, let url = URL(string: custom.apiEndpoint) else { return false }
        return OpenAICompatibleTranscriptionService.isLocalMurmurServer(url)
    }

    /// The model entry for the local server, added on first use.
    func localServerModel() -> (any TranscriptionModel)? {
        let manager = CustomCloudModelManager.shared
        if let existing = manager.customModels.first(where: { Self.usesLocalServer($0) }) { return existing }
        let model = CustomCloudModel(
            name: Self.localServerModelName,
            displayName: String(localized: "Murmur Server (this Mac)"),
            description: String(localized: "Cohere Transcribe on MLX, through the local Murmur server"),
            apiEndpoint: MurmurAPIClient().baseURL.appendingPathComponent("v1/audio/transcriptions").absoluteString,
            modelName: "cohere-transcribe-2.0"
        )
        // The server has no login, but custom models need some key.
        guard manager.addCustomModel(model, apiKey: "local") else { return nil }
        models.refreshAllAvailableModels()
        return model
    }

    func use(_ model: any TranscriptionModel) {
        let language = TranscriptionLanguageSupport.validLanguageOrFallback("auto", for: model)
        guard var mode = defaultMode else {
            models.setDefaultTranscriptionModel(model)
            StarterModeFactory.install(
                kinds: [.clean],
                provider: .groq,
                modelName: nil,
                transcriptionModelName: model.selectionKey,
                isRealtimeTranscriptionEnabled: TranscriptionRealtimeSupport.isEnabled(for: model),
                selectedLanguage: language
            )
            return
        }
        guard mode.selectedTranscriptionModelName != model.selectionKey else { return }
        models.setDefaultTranscriptionModel(model)
        mode.selectedTranscriptionModelName = model.selectionKey
        mode.isRealtimeTranscriptionEnabled = TranscriptionRealtimeSupport.isEnabled(for: model)
        mode.selectedLanguage = TranscriptionLanguageSupport.validLanguageOrFallback(mode.selectedLanguage, for: model)
        ModeManager.shared.updateConfiguration(mode)
    }

    // MARK: - Cleanup

    /// "Provider · model" of the cleanup the default mode uses now.
    var currentCleanup: String? {
        guard let mode = defaultMode, mode.isAIEnhancementEnabled else { return nil }
        return [mode.selectedAIProvider, mode.selectedAIModel].compactMap { $0 }.joined(separator: " · ")
    }

    func turnOffCleanup() {
        guard var mode = defaultMode, mode.isAIEnhancementEnabled else { return }
        mode.isAIEnhancementEnabled = false
        ModeManager.shared.updateConfiguration(mode)
    }

    func cleanUp(with provider: AIProvider, model: String) {
        guard var mode = defaultMode else { return }
        let seeded = StarterModePromptSeeder.ensurePrompts(for: [.enhance], in: enhancement.customPrompts)
        if seeded.didChange { enhancement.customPrompts = seeded.prompts }
        mode.isAIEnhancementEnabled = true
        mode.selectedAIProvider = provider.rawValue
        mode.selectedAIModel = model
        mode.selectedPrompt = mode.selectedPrompt ?? PromptTemplates.defaultPromptId.uuidString
        ModeManager.shared.updateConfiguration(mode)
    }

    // MARK: - Shortcut

    /// Right Option, unless a shortcut was ever chosen.
    static func ensureShortcut() {
        guard ShortcutStore.rawShortcut(for: .primaryRecording) == nil,
            !ShortcutStore.isShortcutCleared(for: .primaryRecording)
        else { return }
        ShortcutStore.setShortcut(.modifierOnly(keyCode: 61, modifierFlags: .option), for: .primaryRecording)
    }
}

enum OnboardingStorageKeys {
    static let stage = "onboardingStage"
    static let requestedScreenRecording = "onboardingRequestedScreenRecording"

    static let onboardingKeys = [stage, requestedScreenRecording]
}

extension OnboardingSettings {
    /// Shows setup again without changing any setting.
    static func reopen(defaults: UserDefaults = .standard) {
        defaults.set(OnboardingStage.permissions.rawValue, forKey: OnboardingStorageKeys.stage)
        // Without this, quitting halfway would count as a first launch, which clears the modes.
        defaults.set(true, forKey: preparedV2Key)
        defaults.set(false, forKey: completedV2Key)
    }
}
