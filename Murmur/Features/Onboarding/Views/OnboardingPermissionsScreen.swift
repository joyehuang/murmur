import SwiftUI

struct OnboardingPermissionsScreen: View {
    let onContinue: () -> Void
    @StateObject private var permissions = OnboardingPermissionController()

    var body: some View {
        OnboardingStepScreen(stage: .permissions) {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 0) {
                        ForEach(OnboardingPermissionKind.allCases) { permission in
                            if permission != .microphone { Divider().padding(.leading, 60) }
                            OnboardingPermissionRow(
                                permission: permission,
                                status: permissions.status(for: permission),
                                action: { permissions.request(permission) }
                            )
                        }
                    }
                    .appGroupedCard()
                }
                .padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize)
        } bottomBar: {
            OnboardingBottomBar(
                leadingTitle: "Recheck",
                primaryTitle: "Continue",
                isPrimaryEnabled: permissions.areRequiredGranted,
                onLeading: permissions.refresh,
                onPrimary: onContinue
            )
        }
        .onAppear(perform: permissions.refresh)
        .onReceive(LifecycleObserver.shared.publisher(for: .applicationDidBecomeActive)) { _ in permissions.refresh() }
        .onDisappear(perform: permissions.stopPolling)
    }
}

private struct OnboardingPermissionRow: View {
    let permission: OnboardingPermissionKind
    let status: OnboardingPermissionStatus
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                if status.isGranted {
                    OnboardingDoneMark(size: 30)
                } else {
                    AppIcon(permission.systemImage, size: 16, tint: AppIconTint.slate)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(AppTheme.Surface.controlActive))
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: permission.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(AppTheme.Text.primary)
                        if !permission.isRequired {
                            Text("Optional")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(AppTheme.Text.secondary)
                        }
                    }
                    Text(verbatim: permission.subtitle)
                        .font(.callout)
                        .foregroundStyle(AppTheme.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if status.isGranted {
                    Text(verbatim: status.label)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AppTheme.Text.secondary)
                } else {
                    if let help = OnboardingPermissionHelp.help(for: permission, status: status) {
                        PermissionHelpButton(help: help)
                    }
                    Button(status == .needsAccess ? "Allow" : "Open Settings", action: action)
                        .glassPrimaryButton(.regular)
                }
            }

            if status == .pendingRestart { pendingRestartNotice.padding(.leading, 44) }
            if status == .stale { staleNotice.padding(.leading, 44) }
            if status == .limited, let note = ControlPermission.statusNote {
                Text(verbatim: note)
                    .font(.callout)
                    .foregroundStyle(AppTheme.Status.error)
                    .padding(.leading, 44)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var pendingRestartNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Turn on Murmur in System Settings, then restart Murmur for Screen Recording to take effect.")
                .font(.callout)
                .foregroundStyle(AppTheme.Text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Restart Murmur", action: AppRelauncher.relaunch)
                .glassSecondaryButton(.small)
        }
    }

    /// System Settings keeps showing the switch as on, so say what to do instead of asking for it again.
    private var staleNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Already on in System Settings? macOS still refuses it, because Murmur was updated or rebuilt since. Turn Murmur off and on again there, or remove it with − and add it back. Then restart Murmur.")
                .font(.callout)
                .foregroundStyle(AppTheme.Status.warningStrong)
                .fixedSize(horizontal: false, vertical: true)
            Button("Restart Murmur", action: AppRelauncher.relaunch)
                .glassSecondaryButton(.small)
        }
    }
}

/// Opens step-by-step help for a permission.
private struct PermissionHelpButton: View {
    let help: OnboardingPermissionHelp
    @State private var isShowingHelp = false

    var body: some View {
        Button {
            isShowingHelp.toggle()
        } label: {
            AppIcon("questionmark.circle", size: 16, tint: AppIconTint.slate)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: help.title))
        .accessibilityLabel(Text(verbatim: help.title))
        .popover(isPresented: $isShowingHelp, arrowEdge: .bottom) {
            PermissionHelpContent(help: help)
        }
        .onChange(of: help) { _, _ in
            isShowingHelp = false
        }
    }
}

private struct PermissionHelpContent: View {
    let help: OnboardingPermissionHelp

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(help.title)
                .font(.body.weight(.semibold))
                .foregroundColor(AppTheme.Text.primary)

            VStack(alignment: .leading, spacing: 9) {
                ForEach(Array(help.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: 10) {
                        Text(verbatim: "\(index + 1)")
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                            .foregroundColor(AppTheme.Text.primary)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(AppTheme.Surface.controlActive))

                        Text(step)
                            .font(.callout)
                            .foregroundColor(AppTheme.Text.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
            }

            if let fix = help.fix {
                Text(fix)
                    .font(.callout)
                    .foregroundColor(AppTheme.Status.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let note = help.note {
                Divider()

                Text(note)
                    .font(.subheadline)
                    .foregroundColor(AppTheme.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(width: 340, alignment: .leading)
    }
}
