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

extension RawTranscriptRestoreState {
    func matches(context: String?, selection: String?, document: UUID?) -> Bool {
        if let documentIdentifier, let document, documentIdentifier != document { return false }
        if let selection, !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        return context?.hasSuffix(insertedText) == true
    }
}

/// An undo action and its verification always change together. A single manual
/// backspace can shorten undo while invalidating both revision and raw restore.
struct KeyboardEditHistory {
    struct Entry {
        let action: KeyboardUndoAction
        let verification: KeyboardUndoVerification
    }

    private(set) var undo: Entry?
    private(set) var lastUtterance: String?
    var rawRestore: RawTranscriptRestoreState?
    var lastDocument: UUID?

    mutating func clear() {
        undo = nil
        lastUtterance = nil
        rawRestore = nil
    }

    mutating func backspace() {
        lastUtterance = nil
        rawRestore = nil
        guard let action = undo?.action.decrementingAfterSingleBackspace(),
              let verification = undo?.verification.decrementingAfterSingleBackspace() else {
            undo = nil
            return
        }
        undo = Entry(action: action, verification: verification)
    }

    mutating func recordClear(_ text: String, in document: UUID?) {
        lastUtterance = nil
        rawRestore = nil
        guard !text.isEmpty else { return }
        undo = Entry(
            action: .restoreCleared(text: text),
            verification: KeyboardUndoVerification(expectedInsertedText: nil, documentIdentifier: document)
        )
    }

    mutating func recordInsertion(_ text: String, replacing previous: String?, in document: UUID?) {
        lastDocument = document
        lastUtterance = text
        rawRestore = nil
        undo = Entry(
            action: .deleteInserted(count: text.count),
            verification: KeyboardUndoVerification(
                expectedInsertedText: text, restorePreviousText: previous, documentIdentifier: document
            )
        )
    }

    func command(context: String?, selection: String?, document: UUID?) -> VerifiedUndoCommand? {
        guard let undo else { return nil }
        return UndoExecutionPolicy.evaluate(
            action: undo.action,
            verification: undo.verification,
            documentContextBeforeInput: context,
            selectedText: selection,
            currentDocumentIdentifier: document
        )
    }
}

extension KeyboardDictationCoordinator {
    public var lastUndoAction: KeyboardUndoAction? { edits.undo?.action }
    public var lastUndoVerification: KeyboardUndoVerification? { edits.undo?.verification }
    public var lastInsertedUtterance: String? { edits.lastUtterance }
    public var pendingRawRestore: RawTranscriptRestoreState? { edits.rawRestore }

    public func consumeUndo() -> KeyboardUndoAction? {
        defer { edits.clear() }
        return lastUndoAction
    }

    public func canExecuteUndo(
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> Bool {
        let command = edits.command(context: documentContextBeforeInput, selection: selectedText, document: currentDocumentIdentifier)
        return command != nil && command != .contextMismatch
    }

    public func consumeVerifiedUndo(
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> VerifiedUndoCommand? {
        guard let command = edits.command(
            context: documentContextBeforeInput, selection: selectedText, document: currentDocumentIdentifier
        ) else { return nil }
        edits.clear()
        return command
    }

    public func clearUndo() {
        edits.clear()
    }

    public func noteSingleBackspace() {
        edits.backspace()
    }

    public func recordClearAllUndo(_ clearedText: String, documentIdentifier: UUID? = nil) {
        let document = documentIdentifier ?? targetIdentityProvider?().documentIdentifier
        edits.recordClear(clearedText, in: document)
    }

    public func resolvableLastUtteranceForRevision(
        documentContextBeforeInput: String?,
        hasSelection: Bool
    ) -> String? {
        LastUtteranceRevisionPolicy.resolvableTarget(
            lastInsertedUtterance: lastInsertedUtterance,
            documentContextBeforeInput: documentContextBeforeInput,
            hasSelection: hasSelection
        )
    }

    public func recordTrailingReplacementApplied(newText: String, replacedSuffix: String, documentIdentifier: UUID? = nil) {
        let document = documentIdentifier ?? edits.lastDocument ?? targetIdentityProvider?().documentIdentifier
        if newText.isEmpty {
            edits.recordClear(replacedSuffix, in: document)
        } else {
            edits.recordInsertion(newText, replacing: replacedSuffix, in: document)
        }
    }

    // MARK: - Transient Two-Stage "Use Raw" Restore

    public func clearPendingRawRestore() {
        edits.rawRestore = nil
    }

    public func canExecuteRawRestore(
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> Bool {
        pendingRawRestore?.matches(
            context: documentContextBeforeInput, selection: selectedText, document: currentDocumentIdentifier
        ) == true
    }

    public func consumeVerifiedRawRestore(
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> RawTranscriptRestoreState? {
        defer { clearPendingRawRestore() }
        guard canExecuteRawRestore(
            documentContextBeforeInput: documentContextBeforeInput,
            selectedText: selectedText,
            currentDocumentIdentifier: currentDocumentIdentifier
        ) else { return nil }
        return pendingRawRestore
    }

    public func recordRawRestoreApplied(
        rawText: String,
        previousPolishedText: String,
        documentIdentifier: UUID? = nil
    ) {
        let document = documentIdentifier ?? edits.lastDocument ?? targetIdentityProvider?().documentIdentifier
        edits.recordInsertion(rawText, replacing: previousPolishedText, in: document)
    }

    // MARK: - Cross-Field Blocked Transcript Recovery

    public func consumeBlockedRecoveryText() -> String? {
        defer { pendingBlockedRecoveryText = nil }
        return pendingBlockedRecoveryText
    }

    public func clearPendingBlockedRecovery() {
        pendingBlockedRecoveryText = nil
    }

    public func recordManualInsertionUndo(_ text: String, documentIdentifier: UUID? = nil) {
        guard !text.isEmpty else { return }
        let document = documentIdentifier ?? targetIdentityProvider?().documentIdentifier
        edits.recordInsertion(text, replacing: nil, in: document)
    }
}
