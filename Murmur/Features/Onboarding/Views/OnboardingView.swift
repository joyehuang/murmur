import AppKit
import SwiftUI

/// Setup in four steps: permissions, speech model, cleanup, first try. Every step can be skipped.
struct OnboardingView: View {
    @Binding var hasCompletedOnboardingV2: Bool
    @EnvironmentObject private var models: TranscriptionModelManager
    @EnvironmentObject private var enhancement: AIEnhancementService
    @AppStorage(OnboardingStorageKeys.stage) private var storedStage = OnboardingStage.permissions.rawValue

    private var stage: OnboardingStage { OnboardingStage(rawValue: storedStage) ?? .permissions }
    private var setup: OnboardingSetup { OnboardingSetup(models: models, enhancement: enhancement) }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            OnboardingBackground()

            Group {
                switch stage {
                case .permissions:
                    OnboardingPermissionsScreen(onContinue: { go(to: .engine) })
                case .engine:
                    OnboardingEngineScreen(
                        setup: setup, onBack: { go(to: .permissions) }, onContinue: { go(to: .cleanup) })
                case .cleanup:
                    OnboardingCleanupScreen(setup: setup, onBack: { go(to: .engine) }, onContinue: { go(to: .tryOut) })
                case .tryOut:
                    OnboardingTryOutScreen(onBack: { go(to: .cleanup) }, onFinish: finish)
                }
            }
            .transition(.opacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            OnboardingProgressBadge(currentStep: stage.stepNumber, totalSteps: OnboardingStage.allCases.count)
                .padding(.leading, 28)
                .padding(.bottom, 26)
                .allowsHitTesting(false)
        }
        .frame(minWidth: AppWindowLayout.minimumWidth, minHeight: AppWindowLayout.minimumHeight)
        .overlay(alignment: .topTrailing) {
            Button("Skip Setup", action: finish)
                .buttonStyle(.borderless)
                .font(.body.weight(.medium))
                .foregroundStyle(AppTheme.Text.primary)
                .padding(8)
                .contentShape(Rectangle())
                .help("You can open setup again in Settings.")
                .padding(.trailing, 28)
                .padding(.top, 20)
        }
        .animation(.easeInOut(duration: 0.22), value: stage)
    }

    private func go(to stage: OnboardingStage) {
        storedStage = stage.rawValue
    }

    private func finish() {
        OnboardingSetup.ensureShortcut()
        OnboardingStorageKeys.onboardingKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        hasCompletedOnboardingV2 = true
    }
}
