import Foundation

extension KeyboardDictationCoordinator {
    func showFinalizingPreview(for intent: DictationIntent) {
        let key: String
        switch intent {
        case .dictate: key = "coordinator.preview.finalizing"
        case .editSelection: key = "coordinator.preview.finishing_edit"
        case .reviseLast: key = "coordinator.preview.revising_last"
        }
        onLivePreviewChanged?(VoketL10n.tr(key), true)
    }

    /// Only transport failure may fall back to file upload. An edit failure
    /// already has a valid transcript and must go straight to the retry vault.
    func resolveStream(
        _ session: any RealtimeTranscribeSessionProtocol,
        request: DictationRequest,
        settings: VoketSettings
    ) async throws -> DictationRecord? {
        let result: LiveTranscribeResult
        do {
            result = try await session.finishAudioAndAwaitFinal(timeoutSeconds: 3.2)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard WAVEncoder.hasAudibleSpeech(request.audio.data) else { throw error }
            return nil
        }

        try Task.checkCancellation()
        let rawTranscript = result.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let audioSeconds = WAVEncoder.durationSeconds(pcmByteCount: request.audio.data.count)
        let intent = request.target.intent
        let snippet = VoiceSnippetMatcher.matchDictation(
            utterance: rawTranscript, isEditing: intent != .dictate, in: settings.voiceSnippets
        )
        let transcript = (intent == .dictate && snippet == nil)
            ? VocabularyAliasReplacer.apply(rawTranscript, mappings: settings.parsedVocabularyDetail.mappings)
            : rawTranscript
        var edit: CloudTextResponse?
        var editMs = 0
        // Gemini edits inside the live session. Other streams return the spoken command.
        if snippet == nil, settings.asrProvider != .gemini, !transcript.isEmpty, let source = intent.source, !source.isEmpty {
            let key = intent.trailingTarget == nil ? "coordinator.preview.applying_edit" : "coordinator.preview.revising_last"
            onLivePreviewChanged?(VoketL10n.tr(key), true)
            let start = ContinuousClock.now
            do {
                edit = try await pipeline.applySpeakToEdit(
                    commandText: transcript, selectedText: source,
                    settings: settings, keys: configStore.resolvedAPIKeys(for: settings)
                )
                editMs = start.elapsedMilliseconds
            } catch {
                try Task.checkCancellation()
                guard !(error is CancellationError) else { throw error }
                let elapsed = start.elapsedMilliseconds
                historyStore.append(DictationHistoryEntry(
                    providerSummary: settings.shortStatusBadge,
                    audioSeconds: audioSeconds,
                    asrMs: result.postStopMs,
                    cleanupMs: elapsed,
                    totalMs: result.postStopMs + elapsed,
                    rawTranscript: rawTranscript,
                    finalText: "",
                    errorMessage: error.localizedDescription
                ))
                throw error
            }
        }
        let outcome = DictationOutcome(
            rawTranscript: rawTranscript,
            finalText: snippet?.content ?? edit?.text ?? transcript,
            audioSeconds: audioSeconds,
            asrMs: result.postStopMs,
            cleanupMs: editMs,
            totalMs: request.stoppedAt.elapsedMilliseconds,
            providerSummary: settings.shortStatusBadge,
            usage: TokenUsage.combine(result.usage, edit?.usage),
            expandedSnippetTrigger: snippet?.trigger,
            didRunCleanup: edit != nil
        )
        return DictationRecord(
            outcome: outcome,
            speechModel: settings.asrModel,
            speechUsage: result.usage,
            cleanupModel: edit?.usage == nil ? nil : CloudDictationPipeline.resolvedSpeakToEditModel(for: settings),
            editUsage: edit?.usage
        )
    }
}
