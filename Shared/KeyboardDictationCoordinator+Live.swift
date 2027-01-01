import Foundation

// MARK: - Live Streaming Session Finalization & Speak-to-Edit Post-Processing

extension KeyboardDictationCoordinator {
    func finalizeLiveSession(_ live: any RealtimeTranscribeSessionProtocol, captured: MappedPCMSnapshot) {
        let settings = activeSettings
        let editSelection = activeSelectedTextForEdit
        let trailingTarget = activeTrailingReplaceTarget
        let autoSubmit = autoSubmitReturnOnCompletion
        let wasEdit = (editSelection != nil)
        let sessionToken = activeDictationToken ?? UUID()
        activeDictationToken = sessionToken
        activeSelectedTextForEdit = nil
        activeTrailingReplaceTarget = nil
        autoSubmitReturnOnCompletion = false
        let audioSeconds = WAVEncoder.durationSeconds(pcmByteCount: captured.data.count)
        let priorSocketError = liveSessionEncounteredError
        liveSessionEncounteredError = nil
        let releaseInstant = stopInitiatedAt ?? .now
        let capturedMicMs = recordedMicStartupMs

        guard !livePreviewText.isEmpty || WAVEncoder.hasAudibleSpeech(captured.data) else {
            captured.cleanup()
            live.cancel()
            liveSession = nil
            phase = .idle
            onCompletion?(.statusNotice(message: VoketL10n.tr("coordinator.status.no_speech"), isError: false, autoDismissAfter: 2.2))
            return
        }

        if priorSocketError != nil, WAVEncoder.hasAudibleSpeech(captured.data) {
            live.cancel()
            liveSession = nil
            livePreviewText = ""
            autoSubmitReturnOnCompletion = autoSubmit
            submitPCM(
                captured,
                explicitEditSelection: editSelection,
                explicitTrailingReplaceTarget: trailingTarget,
                isAutoFallback: true,
                inheritedSessionToken: sessionToken
            )
            return
        }

        inFlightSnapshotForCancelSave = captured
        inFlightEditSelectionForCancelSave = editSelection
        inFlightTrailingTargetForCancelSave = trailingTarget
        phase = .processing
        if livePreviewText.isEmpty {
            let key = trailingTarget != nil
                ? "coordinator.preview.revising_last"
                : (wasEdit ? "coordinator.preview.finishing_edit" : "coordinator.preview.finalizing")
            onLivePreviewChanged?(VoketL10n.tr(key), true)
        }

        let keys = configStore.resolvedAPIKeys(for: settings)

        processingTask?.cancel()
        processingTask = Task { [weak self] in
            guard let self else {
                captured.cleanup()
                return
            }
            let result: LiveTranscribeResult
            do {
                result = try await live.finishAudioAndAwaitFinal(timeoutSeconds: 3.2)
            } catch is CancellationError {
                self.liveSession = nil
                if self.inFlightSnapshotForCancelSave != nil {
                    self.inFlightSnapshotForCancelSave = nil
                    captured.cleanup()
                }
                self.inFlightEditSelectionForCancelSave = nil
                self.inFlightTrailingTargetForCancelSave = nil
                self.phase = .idle
                self.livePreviewText = ""
                self.onCompletion?(.cancelledToIdle)
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.liveSession = nil
                self.inFlightSnapshotForCancelSave = nil
                self.inFlightEditSelectionForCancelSave = nil
                self.inFlightTrailingTargetForCancelSave = nil
                self.livePreviewText = ""
                if WAVEncoder.hasAudibleSpeech(captured.data) {
                    self.autoSubmitReturnOnCompletion = autoSubmit
                    self.submitPCM(
                        captured,
                        explicitEditSelection: editSelection,
                        explicitTrailingReplaceTarget: trailingTarget,
                        isAutoFallback: true,
                        inheritedSessionToken: sessionToken
                    )
                } else {
                    captured.cleanup()
                    self.phase = .idle
                    self.onCompletion?(.statusNotice(message: error.localizedDescription, isError: true, autoDismissAfter: nil))
                }
                return
            }

            guard !Task.isCancelled else { return }

            // Strictly use the server-finalized transcript (never resurrect unconfirmed interim preview drafts).
            let rawCommandText = result.finalText.trimmingCharacters(in: .whitespacesAndNewlines)

            var resolvedText = rawCommandText
            var editMs = 0
            var editUsage: TokenUsage? = nil
            var totalUsage = result.usage

            if let selectedForEdit = editSelection,
               !selectedForEdit.isEmpty,
               settings.asrProvider != .gemini,
               !rawCommandText.isEmpty {
                self.onLivePreviewChanged?(
                    VoketL10n.tr(trailingTarget != nil ? "coordinator.preview.revising_last" : "coordinator.preview.applying_edit"),
                    true
                )
                let editStart = ContinuousClock.now
                do {
                    let edited = try await self.pipeline.applySpeakToEdit(
                        commandText: rawCommandText,
                        selectedText: selectedForEdit,
                        settings: settings,
                        keys: keys
                    )
                    guard !Task.isCancelled else { return }
                    editMs = GeminiLiveTranscribeSession.elapsedMs(since: editStart)
                    resolvedText = edited.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    editUsage = edited.usage
                    totalUsage = TokenUsage.combine(result.usage, edited.usage)
                } catch is CancellationError {
                    self.liveSession = nil
                    if self.inFlightSnapshotForCancelSave != nil {
                        self.inFlightSnapshotForCancelSave = nil
                        captured.cleanup()
                    }
                    self.inFlightEditSelectionForCancelSave = nil
                    self.inFlightTrailingTargetForCancelSave = nil
                    self.phase = .idle
                    self.livePreviewText = ""
                    self.onCompletion?(.cancelledToIdle)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    let failedEditMs = GeminiLiveTranscribeSession.elapsedMs(since: editStart)
                    self.liveSession = nil
                    self.inFlightSnapshotForCancelSave = nil
                    self.inFlightEditSelectionForCancelSave = nil
                    self.inFlightTrailingTargetForCancelSave = nil
                    self.livePreviewText = ""
                    self.historyStore.append(
                        DictationHistoryEntry(
                            providerSummary: settings.shortStatusBadge,
                            audioSeconds: audioSeconds,
                            asrMs: result.postStopMs,
                            cleanupMs: failedEditMs,
                            totalMs: result.postStopMs + failedEditMs,
                            rawTranscript: rawCommandText,
                            finalText: "",
                            errorMessage: error.localizedDescription
                        )
                    )
                    self.stashFailedRecordingAndNotify(
                        pcm: captured.data,
                        editSelection: editSelection,
                        trailingTarget: trailingTarget,
                        errorMessage: error.localizedDescription
                    )
                    captured.cleanup()
                    return
                }
            }

            let truePostStopMs = GeminiLiveTranscribeSession.elapsedMs(since: releaseInstant)
            let capturedFirstPartialMs = self.recordedFirstPartialMs
            // Sample physical memory right at peak finalize BEFORE releasing the spool file or spawning the next standby socket
            let peakSessionMemoryMB = ProcessMemorySampler.currentPhysicalFootprintMB()

            self.liveSession = nil
            self.inFlightSnapshotForCancelSave = nil
            self.inFlightEditSelectionForCancelSave = nil
            self.inFlightTrailingTargetForCancelSave = nil
            captured.cleanup()
            self.phase = .idle
            self.failedVault.clear()
            self.livePreviewText = ""

            let textCtx = self.textContextProvider?()
            let targetKeyboardType = self.recordingTargetKeyboardTypeRawValue
            let appliedDocID = self.recordingDocumentIdentifier
            let expectedSel = (trailingTarget == nil) ? editSelection : nil
            let safety = self.canInsertResult(for: sessionToken, expectedSelection: expectedSel)
            if self.activeDictationToken == sessionToken {
                self.activeDictationToken = nil
                self.recordingTargetKeyboardTypeRawValue = nil
                self.recordingDocumentIdentifier = nil
            }

            let finalText = self.formatResolvedOutput(
                resolvedText,
                wasEdit: wasEdit,
                trailingTarget: trailingTarget,
                settings: settings,
                documentContextBeforeInput: textCtx?.documentContextBeforeInput,
                targetKeyboardType: targetKeyboardType,
                returnKeyTypeRawValue: textCtx?.returnKeyTypeRawValue
            )

            let liveCost = ModelPricingEstimator.estimate(
                asrProvider: settings.asrProvider,
                asrBaseURL: settings.asrBaseURL,
                asrModel: settings.asrModel,
                audioSeconds: audioSeconds,
                asrUsage: result.usage,
                outputCharCount: finalText.count,
                cleanupProvider: editUsage != nil ? settings.effectiveCleanupProvider : nil,
                cleanupBaseURL: editUsage != nil ? settings.effectiveCleanupBaseURL : nil,
                cleanupModel: editUsage != nil ? CloudDictationPipeline.resolvedSpeakToEditModel(for: settings) : nil,
                cleanupUsage: editUsage
            )

            let telemetry = DictationTelemetry(
                micStartupMs: capturedMicMs,
                firstPartialMs: capturedFirstPartialMs,
                postStopMs: truePostStopMs,
                residentMemoryMB: peakSessionMemoryMB
            )

            self.historyStore.append(
                DictationHistoryEntry(
                    providerSummary: settings.shortStatusBadge,
                    audioSeconds: audioSeconds,
                    asrMs: result.postStopMs,
                    cleanupMs: editMs,
                    totalMs: truePostStopMs,
                    rawTranscript: rawCommandText,
                    finalText: finalText,
                    usage: totalUsage,
                    cost: liveCost,
                    telemetry: telemetry
                )
            )

            self.deliverResolvedOutput(
                finalText: finalText,
                wasEdit: wasEdit,
                replacedSelectionText: expectedSel,
                trailingTarget: trailingTarget,
                appliedDocumentIdentifier: appliedDocID,
                autoSubmitRequested: autoSubmit,
                returnKeyTypeRawValue: textCtx?.returnKeyTypeRawValue,
                safety: safety,
                waitSec: Double(truePostStopMs) / 1000.0,
                usage: totalUsage
            )
        }
    }

    // MARK: - Output Formatting, Safe Delivery & Failure Stashing

    func formatResolvedOutput(
        _ rawText: String,
        wasEdit: Bool,
        trailingTarget: String?,
        settings: VoketSettings,
        documentContextBeforeInput: String?,
        targetKeyboardType: Int?,
        returnKeyTypeRawValue: Int?
    ) -> String {
        if let trailingTarget {
            return LastUtteranceRevisionPolicy.formatReplacement(expectedSuffix: trailingTarget, rewritten: rawText)
        }
        return TextContextFormatter.formatForInsertion(
            rawText,
            wasEdit: wasEdit,
            appendTrailingSpaceForLatin: settings.appendTrailingSpaceForLatin,
            documentContextBeforeInput: documentContextBeforeInput,
            keyboardTypeRawValue: targetKeyboardType,
            returnKeyTypeRawValue: returnKeyTypeRawValue
        )
    }

    func deliverResolvedOutput(
        finalText: String,
        wasEdit: Bool,
        replacedSelectionText: String? = nil,
        trailingTarget: String?,
        appliedDocumentIdentifier: UUID? = nil,
        autoSubmitRequested: Bool,
        returnKeyTypeRawValue: Int?,
        safety: (allowed: Bool, hasWindow: Bool),
        waitSec: Double,
        usage: TokenUsage?
    ) {
        if !safety.allowed {
            onCompletion?(.blockedByTargetSwitch(showNoticeIfVisible: safety.hasWindow && !finalText.isEmpty))
            return
        }
        // Empty ASR or empty edit output MUST NEVER delete selected text or the last sentence.
        guard !finalText.isEmpty else {
            let key = (wasEdit || trailingTarget != nil)
                ? "coordinator.status.edit_unchanged"
                : "coordinator.status.no_text"
            onCompletion?(.statusNotice(message: VoketL10n.tr(key), isError: false, autoDismissAfter: 2.2))
            return
        }
        if let trailingTarget {
            lastAppliedDocumentIdentifier = appliedDocumentIdentifier
            let msg = DictationStatusFormatter.completionMessage(
                waitSec: waitSec,
                totalTokens: usage?.totalTokens,
                wasEdit: true,
                isLastUtteranceRevision: true,
                autoSubmitted: false,
                includeHoldUndoOnboardingHint: false
            )
            onCompletion?(
                .replaceTrailingText(
                    expectedSuffix: trailingTarget,
                    replacement: finalText,
                    statusMessage: msg,
                    autoDismissAfter: 2.6
                )
            )
            return
        }
        let hasActiveSelection = !(targetIdentityProvider?().selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let shouldAutoSubmit = autoSubmitRequested
            && !wasEdit
            && AutoSendPolicy.isEligible(returnKeyTypeRawValue: returnKeyTypeRawValue, hasSelection: hasActiveSelection)
        var showHoldUndoHint = false
        if shouldAutoSubmit {
            lastUndoAction = nil
            lastUndoVerification = nil
            lastInsertedUtterance = nil
        } else {
            lastUndoAction = .deleteInserted(count: finalText.count)
            lastUndoVerification = KeyboardUndoVerification(
                expectedInsertedText: finalText,
                restorePreviousText: replacedSelectionText,
                documentIdentifier: appliedDocumentIdentifier
            )
            lastInsertedUtterance = finalText
            if !wasEdit {
                showHoldUndoHint = configStore.consumeHoldUndoHintIfEligible()
            }
        }
        let statusMessage = DictationStatusFormatter.completionMessage(
            waitSec: waitSec,
            totalTokens: usage?.totalTokens,
            wasEdit: wasEdit,
            isLastUtteranceRevision: false,
            autoSubmitted: shouldAutoSubmit,
            includeHoldUndoOnboardingHint: showHoldUndoHint
        )
        onCompletion?(
            .insertedText(
                text: finalText,
                autoSubmitReturn: shouldAutoSubmit,
                statusMessage: statusMessage,
                autoDismissAfter: showHoldUndoHint ? 3.6 : 2.4
            )
        )
    }

    func stashFailedRecordingAndNotify(
        pcm: Data,
        editSelection: String?,
        trailingTarget: String? = nil,
        errorMessage: String
    ) {
        phase = .idle
        if let meta = failedVault.save(
            pcmData: pcm,
            selectedTextForEdit: editSelection,
            errorSummary: errorMessage,
            isTrailingRevision: trailingTarget != nil,
            expectedTrailingTarget: trailingTarget
        ) {
            let secs = max(1, Int(meta.audioSeconds.rounded()))
            let conciseErr = String(errorMessage.prefix(24))
            let message = conciseErr.isEmpty
                ? VoketL10n.tr("coordinator.status.failed_saved", secs)
                : VoketL10n.tr("coordinator.status.failed_saved_with_detail", secs, conciseErr)
            onCompletion?(.statusNotice(message: message, isError: true, autoDismissAfter: nil))
        } else {
            onCompletion?(.statusNotice(message: errorMessage, isError: true, autoDismissAfter: nil))
        }
    }
}
