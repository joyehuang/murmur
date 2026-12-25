import AppKit
import Foundation
import os

@MainActor
final class TranscriptionDelivery {
    private let logger = Logger(subsystem: "app.murmur", category: "TranscriptionDelivery")

    struct Request {
        let transcription: Transcription
        let text: String?
        let output: OutputRuntimeConfiguration
        let responseConfig: EnhancementRuntimeConfiguration?
        let responseError: String?
        let isAssistantFollowUp: Bool
        let sendAfterPaste: Bool
        let inlineEditContext: InlineEditContext?
        let attachment: SpeechAttachment
        /// Set when the user's post-transcribe script decided where the text goes.
        let hookRoute: String?

        init(
            transcription: Transcription,
            text: String?,
            output: OutputRuntimeConfiguration,
            responseConfig: EnhancementRuntimeConfiguration?,
            responseError: String?,
            isAssistantFollowUp: Bool,
            sendAfterPaste: Bool,
            inlineEditContext: InlineEditContext? = nil,
            attachment: SpeechAttachment = SpeechAttachment(),
            hookRoute: String? = nil
        ) {
            self.transcription = transcription
            self.text = text
            self.output = output
            self.responseConfig = responseConfig
            self.responseError = responseError
            self.isAssistantFollowUp = isAssistantFollowUp
            self.sendAfterPaste = sendAfterPaste
            self.inlineEditContext = inlineEditContext
            self.attachment = attachment
            self.hookRoute = hookRoute
        }
    }

    struct Actions {
        let setState: (RecordingState) -> Void
        let dismiss: () async -> Void
        let sendFollowUp: (String, Transcription) async -> Void
        let showResponse: (String, String?) async -> Void
        let failResponse: (String) async -> Void
    }

    /// Returns the app the text was delivered to, or nil when it stayed in Murmur.
    @discardableResult
    func deliver(_ request: Request, actions: Actions) async -> SessionMetricRecorder.TargetApp? {
        guard request.transcription.transcriptionStatus == TranscriptionStatus.completed.rawValue else {
            MurmurCaptureState.shared.keepForRetry(request.transcription.id)
            await actions.dismiss()
            return nil
        }

        if request.isAssistantFollowUp {
            await deliverFollowUp(request, actions: actions)
            return nil
        }

        // Murmur mode: keep it, never paste. Only when the user marked this recording.
        if MurmurCaptureState.shared.consume() {
            await deliverMurmur(request, actions: actions)
            return nil
        }

        if let ask = AgentAskCenter.shared.takeAnswering() {
            actions.setState(.idle)
            SoundManager.shared.playStopSound()
            await actions.dismiss()
            AgentAskCenter.shared.answer(ask, with: request.text ?? "")
            return nil
        }

        if let route = request.hookRoute, route != "paste" {
            await finishRoutedByScript(route, actions: actions)
            return nil
        }

        if request.output.outputMode == .respond,
            request.responseConfig != nil || request.responseError != nil
        {
            await deliverResponse(request, actions: actions)
            return nil
        }

        if request.output.outputMode == .customCommand {
            return await deliverCustomCommand(request, actions: actions)
        }

        if let text = request.text {
            let sendKey = request.sendAfterPaste ? FinishAndSendSettings.selectedKey : request.output.autoSendKey
            return await paste(
                text,
                sendKey: sendKey,
                inlineEditContext: request.inlineEditContext,
                actions: actions
            )
        } else {
            await actions.dismiss()
            return nil
        }
    }

    private func deliverFollowUp(_ item: Request, actions: Actions) async {
        SoundManager.shared.playStopSound()

        guard let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            return
        }

        actions.setState(.enhancing)
        await actions.sendFollowUp(text, item.transcription)
    }

    /// The user's script kept the text from being pasted: the server saved it as a murmur, or the script used it.
    private func finishRoutedByScript(_ route: String, actions: Actions) async {
        actions.setState(.idle)
        SoundManager.shared.playStopSound()
        await actions.dismiss()
        if route == "murmur" {
            NotificationManager.shared.showNotification(
                title: String(localized: "Your script saved this to Murmurs"), type: .success, duration: 2.0)
            Task { await MurmurStore.shared.refresh() }
        } else {
            NotificationManager.shared.showNotification(
                title: String(localized: "Handled by your script"), type: .success, duration: 1.5)
        }
    }

    private func deliverMurmur(_ item: Request, actions: Actions) async {
        actions.setState(.idle)
        SoundManager.shared.playStopSound()
        await actions.dismiss()

        let text = (item.text ?? item.transcription.enhancedText ?? item.transcription.text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let raw = item.transcription.rawText ?? item.transcription.text
        let duration = item.transcription.duration
        let saved = MurmurStore.shared.add(
            text: text,
            raw: raw,
            source: "voice",
            app: Self.frontmostTargetApp()?.name,
            durationMs: duration > 0 ? Int(duration * 1000) : nil,
            attachment: item.attachment
        )
        guard saved != nil else { return }
        logger.notice("Murmur captured chars=\(text.count, privacy: .public)")
        NotificationManager.shared.showNotification(
            title: String(localized: "Saved to Murmurs · \(saved?.kind.title ?? "")", comment: "Notification after a murmur is captured; the value is its tag"),
            type: .success,
            duration: 2.0,
            onTap: {
                MainWindowNavigation.shared.navigate(to: .murmurs)
                if WindowManager.shared.currentMainWindow() == nil {
                    WindowManager.shared.prepareForUserRequestedMainWindow()
                    NotificationCenter.default.post(name: .showMainWindowRequested, object: nil)
                } else {
                    WindowManager.shared.showMainWindow()
                }
            }
        )
    }

    private func deliverResponse(_ item: Request, actions: Actions) async {
        SoundManager.shared.playStopSound()

        if let responseError = item.responseError {
            await actions.failResponse(String(format: String(localized: "Enhancement failed: %@"), responseError))
        } else if let text = item.text,
            item.responseConfig != nil
        {
            await actions.showResponse(text, item.transcription.aiRequestSystemMessage)
        } else {
            await actions.failResponse(String(localized: "No response was generated."))
        }
    }

    private func deliverCustomCommand(_ item: Request, actions: Actions) async -> SessionMetricRecorder.TargetApp? {
        guard let text = item.text else {
            notifyCustomCommandFailure(CustomCommandDeliveryError.noTextToDeliver)
            SoundManager.shared.playStopSound()
            await actions.dismiss()
            return nil
        }

        guard let customCommand = item.output.customCommand,
            let command = customCommand.trimmedCommand
        else {
            notifyCustomCommandFailure(CustomCommandDeliveryError.commandNotConfigured)
            SoundManager.shared.playStopSound()
            await actions.dismiss()
            return nil
        }

        let commandText = text
        let finishAndSendKey: FinishAndSendKey = item.sendAfterPaste ? FinishAndSendSettings.selectedKey : .none
        SoundManager.shared.playStopSound()
        await actions.dismiss()

        // Same as paste: credit the app in front.
        let targetApp = Self.frontmostTargetApp()
        Task {
            await runCustomCommand(command: command, commandText: commandText, finishAndSendKey: finishAndSendKey)
        }
        return targetApp
    }

    private func runCustomCommand(command: String, commandText: String, finishAndSendKey: FinishAndSendKey) async {
        let startTime = Date()
        logger.notice("Custom command started")

        do {
            let result = try await CustomCommandDeliveryRunner.run(
                command: command,
                timeout: 10,
                context: CustomCommandDeliveryContext(transcript: commandText)
            )

            let duration = Date().timeIntervalSince(startTime)
            let stdoutBytes = result.stdout.utf8.count
            let stderrBytes = result.stderr.utf8.count

            if !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                logger.notice(
                    "Custom command stdout bytes=\(stdoutBytes, privacy: .public): \(result.stdout, privacy: .public)")
            }

            if !result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                logger.notice(
                    "Custom command succeeded with stderr duration=\(Self.formattedDuration(duration), privacy: .public)s stdoutBytes=\(stdoutBytes, privacy: .public) stderrBytes=\(stderrBytes, privacy: .public): \(result.stderr, privacy: .public)"
                )
            } else {
                logger.notice(
                    "Custom command succeeded duration=\(Self.formattedDuration(duration), privacy: .public)s stdoutBytes=\(stdoutBytes, privacy: .public) stderrBytes=\(stderrBytes, privacy: .public)"
                )
            }

            if finishAndSendKey.isEnabled {
                // Let the target app finish pasting before sending.
                try await Task.sleep(nanoseconds: 150_000_000)
                CursorPaster.performSendKey(finishAndSendKey)
            }
        } catch {
            notifyCustomCommandFailure(error, duration: Date().timeIntervalSince(startTime))
        }
    }

    private func notifyCustomCommandFailure(_ error: Error, duration: TimeInterval? = nil) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if let duration {
            logger.error(
                "Custom command failed duration=\(Self.formattedDuration(duration), privacy: .public)s: \(message, privacy: .public)"
            )
        } else {
            logger.error("Custom command failed: \(message, privacy: .public)")
        }
    }

    private static func formattedDuration(_ duration: TimeInterval) -> String {
        String(format: "%.3f", duration)
    }

    static func formattedPasteText(
        _ text: String,
        appendTrailingSpace: Bool,
        inlineEditContext: InlineEditContext?
    ) -> String {
        if let ctx = inlineEditContext, ctx.isInlineEdit {
            return InlineEditContext.normalizeBoundarySpaces(text, before: ctx.before, after: ctx.after)
        }
        return text + (appendTrailingSpace ? " " : "")
    }

    private func paste(
        _ text: String,
        sendKey: FinishAndSendKey,
        inlineEditContext: InlineEditContext?,
        actions: Actions
    ) async -> SessionMetricRecorder.TargetApp? {
        actions.setState(.idle)
        SoundManager.shared.playStopSound()
        await actions.dismiss()

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let textToPaste = text
        let appendSpace = UserDefaults.standard.bool(forKey: "AppendTrailingSpace")
        let pastedText = Self.formattedPasteText(
            textToPaste,
            appendTrailingSpace: appendSpace,
            inlineEditContext: inlineEditContext
        )

        // Read once, right before pasting: the app in front is the one receiving the text.
        let targetApp = Self.frontmostTargetApp()
        let sendKey = ReturnToSendSettings.sendKey(
            chosen: sendKey,
            bundleID: targetApp?.bundleID,
            isInlineEdit: inlineEditContext?.isInlineEdit == true,
            apps: ReturnToSendSettings.apps
        )
        let pasteTask = CursorPaster.startPasteAtCursor(pastedText, sendKey: sendKey)

        Task { @MainActor in
            let pasteOutcome = await pasteTask.value

            if sendKey.isEnabled && pasteOutcome.result.didPostPasteCommand {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if let generation = pasteOutcome.autoLearnGeneration {
                    await AutoLearnService.shared.cancelForAutoSend(generation: generation)
                }
                // Return in another app could send or run something there.
                guard Self.frontmostTargetApp()?.bundleID == targetApp?.bundleID else {
                    logger.notice("Send key skipped: another app came to the front")
                    return
                }
                CursorPaster.performSendKey(sendKey)
            }
        }

        return targetApp
    }

    /// The app in front, unless it is Murmur itself. Needs no permission and never blocks.
    private static func frontmostTargetApp() -> SessionMetricRecorder.TargetApp? {
        guard let app = NSWorkspace.shared.frontmostApplication,
            let bundleID = app.bundleIdentifier,
            !bundleID.isEmpty,
            bundleID != Bundle.main.bundleIdentifier
        else {
            return nil
        }

        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SessionMetricRecorder.TargetApp(bundleID: bundleID, name: name.isEmpty ? bundleID : name)
    }
}
