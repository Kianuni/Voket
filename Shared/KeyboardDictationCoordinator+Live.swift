import Foundation

/// Verified state for the transient Two-Stage "Use raw" caption restore action.
public struct RawTranscriptRestoreState: Equatable, Sendable {
    public let insertedText: String
    public let rawText: String
    public let documentIdentifier: UUID?

    public init(insertedText: String, rawText: String, documentIdentifier: UUID? = nil) {
        self.insertedText = insertedText
        self.rawText = rawText
        self.documentIdentifier = documentIdentifier
    }
}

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

            let finalText: String
            let expandedSnippetTrigger: String?
            if !wasEdit,
               trailingTarget == nil,
               let matchedSnippet = VoiceSnippetMatcher.match(utterance: rawCommandText, in: settings.voiceSnippets) {
                finalText = matchedSnippet.content
                expandedSnippetTrigger = matchedSnippet.trigger
            } else {
                expandedSnippetTrigger = nil
                finalText = self.formatResolvedOutput(
                    resolvedText,
                    wasEdit: wasEdit,
                    trailingTarget: trailingTarget,
                    settings: settings,
                    documentContextBeforeInput: textCtx?.documentContextBeforeInput,
                    targetKeyboardType: targetKeyboardType,
                    returnKeyTypeRawValue: textCtx?.returnKeyTypeRawValue
                )
            }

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
                usage: totalUsage,
                expandedSnippetTrigger: expandedSnippetTrigger
            )
        }
    }

    func completeUnaryOutcome(
        _ outcome: DictationOutcome,
        settings: VoketSettings,
        editSelection: String?,
        trailingReplaceTarget: String?,
        autoSubmitRequested: Bool,
        sessionToken: UUID,
        releaseInstant: ContinuousClock.Instant
    ) {
        let wasEdit = (editSelection != nil)
        phase = .idle
        failedVault.clear()
        livePreviewText = ""
        let expectedSel = (trailingReplaceTarget == nil) ? editSelection : nil
        let safety = canInsertResult(for: sessionToken, expectedSelection: expectedSel)
        let targetKeyboardType = recordingTargetKeyboardTypeRawValue
        let appliedDocID = recordingDocumentIdentifier
        if activeDictationToken == sessionToken {
            activeDictationToken = nil
            recordingTargetKeyboardTypeRawValue = nil
            recordingDocumentIdentifier = nil
        }

        let textCtx = textContextProvider?()
        let finalText: String
        if outcome.expandedSnippetTrigger != nil {
            finalText = outcome.finalText
        } else {
            let rawText = outcome.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            finalText = formatResolvedOutput(
                rawText,
                wasEdit: wasEdit,
                trailingTarget: trailingReplaceTarget,
                settings: settings,
                documentContextBeforeInput: textCtx?.documentContextBeforeInput,
                targetKeyboardType: targetKeyboardType,
                returnKeyTypeRawValue: textCtx?.returnKeyTypeRawValue
            )
        }

        var rawRestoreCandidate: String? = nil
        if settings.pipelineMode == .twoStage,
           outcome.didRunCleanup,
           !wasEdit,
           trailingReplaceTarget == nil,
           outcome.expandedSnippetTrigger == nil {
            let rawTrimmed = outcome.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawTrimmed.isEmpty {
                let formattedRaw = formatResolvedOutput(
                    rawTrimmed,
                    wasEdit: false,
                    trailingTarget: nil,
                    settings: settings,
                    documentContextBeforeInput: textCtx?.documentContextBeforeInput,
                    targetKeyboardType: targetKeyboardType,
                    returnKeyTypeRawValue: textCtx?.returnKeyTypeRawValue
                )
                if !formattedRaw.isEmpty && formattedRaw != finalText {
                    rawRestoreCandidate = formattedRaw
                }
            }
        }

        let postStopSec = Double(GeminiLiveTranscribeSession.elapsedMs(since: releaseInstant)) / 1000.0
        deliverResolvedOutput(
            finalText: finalText,
            wasEdit: wasEdit,
            replacedSelectionText: expectedSel,
            trailingTarget: trailingReplaceTarget,
            appliedDocumentIdentifier: appliedDocID,
            autoSubmitRequested: autoSubmitRequested,
            returnKeyTypeRawValue: textCtx?.returnKeyTypeRawValue,
            safety: safety,
            waitSec: postStopSec,
            usage: outcome.usage,
            expandedSnippetTrigger: outcome.expandedSnippetTrigger,
            rawRestoreCandidate: rawRestoreCandidate
        )
    }

    // MARK: - Transient Two-Stage "Use Raw" Restore

    public func clearPendingRawRestore() {
        pendingRawRestore = nil
    }

    public func canExecuteRawRestore(
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> Bool {
        guard let state = pendingRawRestore else { return false }
        if let expectedDoc = state.documentIdentifier,
           let currentDoc = currentDocumentIdentifier,
           expectedDoc != currentDoc {
            return false
        }
        if let sel = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !sel.isEmpty {
            return false
        }
        guard let before = documentContextBeforeInput, before.hasSuffix(state.insertedText) else {
            return false
        }
        return true
    }

    public func consumeVerifiedRawRestore(
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> RawTranscriptRestoreState? {
        guard let state = pendingRawRestore else { return nil }
        pendingRawRestore = nil
        if let expectedDoc = state.documentIdentifier,
           let currentDoc = currentDocumentIdentifier,
           expectedDoc != currentDoc {
            return nil
        }
        if let sel = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !sel.isEmpty {
            return nil
        }
        guard let before = documentContextBeforeInput, before.hasSuffix(state.insertedText) else {
            return nil
        }
        return state
    }

    public func recordRawRestoreApplied(
        rawText: String,
        previousPolishedText: String,
        documentIdentifier: UUID? = nil
    ) {
        pendingRawRestore = nil
        let docID = documentIdentifier ?? lastAppliedDocumentIdentifier ?? targetIdentityProvider?().documentIdentifier
        lastAppliedDocumentIdentifier = docID
        lastInsertedUtterance = rawText
        lastUndoAction = .deleteInserted(count: rawText.count)
        lastUndoVerification = KeyboardUndoVerification(
            expectedInsertedText: rawText,
            restorePreviousText: previousPolishedText,
            documentIdentifier: docID
        )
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
        usage: TokenUsage?,
        expandedSnippetTrigger: String? = nil,
        rawRestoreCandidate: String? = nil
    ) {
        pendingRawRestore = nil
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
        let isSnippet = (expandedSnippetTrigger != nil)
        let hasActiveSelection = !(targetIdentityProvider?().selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let shouldAutoSubmit = autoSubmitRequested
            && !wasEdit
            && !isSnippet
            && AutoSendPolicy.isEligible(returnKeyTypeRawValue: returnKeyTypeRawValue, hasSelection: hasActiveSelection)
        var showHoldUndoHint = false
        var offerRawRestore = false
        if shouldAutoSubmit {
            lastUndoAction = nil
            lastUndoVerification = nil
            lastInsertedUtterance = nil
        } else {
            lastAppliedDocumentIdentifier = appliedDocumentIdentifier
            lastUndoAction = .deleteInserted(count: finalText.count)
            lastUndoVerification = KeyboardUndoVerification(
                expectedInsertedText: finalText,
                restorePreviousText: replacedSelectionText,
                documentIdentifier: appliedDocumentIdentifier
            )
            lastInsertedUtterance = finalText
            if let rawCandidate = rawRestoreCandidate,
               !rawCandidate.isEmpty,
               rawCandidate != finalText,
               !wasEdit,
               !isSnippet {
                pendingRawRestore = RawTranscriptRestoreState(
                    insertedText: finalText,
                    rawText: rawCandidate,
                    documentIdentifier: appliedDocumentIdentifier
                )
                offerRawRestore = true
            } else if !wasEdit && !isSnippet {
                showHoldUndoHint = configStore.consumeHoldUndoHintIfEligible()
            }
        }
        let statusMessage: String
        let dismissDelay: TimeInterval
        if isSnippet {
            statusMessage = DictationStatusFormatter.snippetCompletionMessage(waitSec: waitSec)
            dismissDelay = 2.6
        } else if offerRawRestore {
            statusMessage = DictationStatusFormatter.useRawHintMessage(waitSec: waitSec)
            dismissDelay = 4.0
        } else {
            statusMessage = DictationStatusFormatter.completionMessage(
                waitSec: waitSec,
                totalTokens: usage?.totalTokens,
                wasEdit: wasEdit,
                isLastUtteranceRevision: false,
                autoSubmitted: shouldAutoSubmit,
                includeHoldUndoOnboardingHint: showHoldUndoHint
            )
            dismissDelay = showHoldUndoHint ? 3.6 : 2.4
        }
        onCompletion?(
            .insertedText(
                text: finalText,
                autoSubmitReturn: shouldAutoSubmit,
                statusMessage: statusMessage,
                autoDismissAfter: dismissDelay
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
