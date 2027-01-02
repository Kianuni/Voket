import Foundation

/// Pure, zero-UIKit undo state transitions shared by `VoketKeyboardViewController` and unit tests.
public enum KeyboardUndoAction: Equatable, Sendable {
    case deleteInserted(count: Int)
    case restoreCleared(text: String)

    /// Updates undo tracking after a single manual backspace.
    public func decrementingAfterSingleBackspace() -> KeyboardUndoAction? {
        switch self {
        case .deleteInserted(let count) where count > 1:
            return .deleteInserted(count: count - 1)
        case .deleteInserted, .restoreCleared:
            return nil
        }
    }

    /// Reconstructs the full cleared text in reading order from batched backward deletions (`remainingChunks`)
    /// plus individual characters/selections deleted during the 0–1.0s hold ramp (`deletedPieces`).
    public static func reconstructClearedText(remainingChunks: [String], deletedPieces: [String]) -> String {
        let earlierText = remainingChunks.reversed().joined()
        let prefixDeleted = deletedPieces.reversed().joined()
        return earlierText + prefixDeleted
    }
}

/// Contextual verification metadata captured alongside `KeyboardUndoAction` so short-tap Undo
/// never deletes unrelated characters after the user moves the cursor or switches documents.
public struct KeyboardUndoVerification: Equatable, Sendable {
    public let expectedInsertedText: String?
    public let restorePreviousText: String?
    public let documentIdentifier: UUID?

    public init(
        expectedInsertedText: String?,
        restorePreviousText: String? = nil,
        documentIdentifier: UUID? = nil
    ) {
        self.expectedInsertedText = expectedInsertedText
        self.restorePreviousText = restorePreviousText
        self.documentIdentifier = documentIdentifier
    }

    public func decrementingAfterSingleBackspace() -> KeyboardUndoVerification? {
        guard let expected = expectedInsertedText, expected.count > 1 else {
            return nil
        }
        return KeyboardUndoVerification(
            expectedInsertedText: String(expected.dropLast()),
            restorePreviousText: nil,
            documentIdentifier: documentIdentifier
        )
    }
}

public enum VerifiedUndoCommand: Equatable, Sendable {
    case deleteText(expectedSuffix: String)
    case replaceText(expectedSuffix: String, restoreText: String)
    case insertText(String)
    case contextMismatch
}

public enum UndoExecutionPolicy {
    public static func evaluate(
        action: KeyboardUndoAction,
        verification: KeyboardUndoVerification?,
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> VerifiedUndoCommand {
        if let expectedDoc = verification?.documentIdentifier,
           let currentDoc = currentDocumentIdentifier,
           expectedDoc != currentDoc {
            return .contextMismatch
        }
        if let sel = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !sel.isEmpty {
            return .contextMismatch
        }
        switch action {
        case .deleteInserted:
            guard let expected = verification?.expectedInsertedText, !expected.isEmpty else {
                return .contextMismatch
            }
            guard let before = documentContextBeforeInput, before.hasSuffix(expected) else {
                return .contextMismatch
            }
            if let restore = verification?.restorePreviousText, !restore.isEmpty {
                return .replaceText(expectedSuffix: expected, restoreText: restore)
            }
            return .deleteText(expectedSuffix: expected)

        case .restoreCleared(let text):
            guard !text.isEmpty else { return .contextMismatch }
            if let before = documentContextBeforeInput, !before.isEmpty {
                return .contextMismatch
            }
            return .insertText(text)
        }
    }
}

/// Anti-misinsertion target safety guard ensuring async cloud transcripts never land in password fields,
/// mismatched documents, changed selections, or mismatched input boxes after rapid app/field switches.
public enum InsertionSafetyPolicy {
    public static func canInsert(
        hasWindow: Bool,
        activeToken: UUID?,
        expectedToken: UUID,
        isSecureTextEntry: Bool,
        expectedKeyboardTypeRawValue: Int?,
        currentKeyboardTypeRawValue: Int?,
        expectedDocumentIdentifier: UUID? = nil,
        currentDocumentIdentifier: UUID? = nil,
        expectedSelectedText: String? = nil,
        currentSelectedText: String? = nil,
        enforceSelectionMatch: Bool = false
    ) -> Bool {
        guard hasWindow,
              activeToken == expectedToken,
              !isSecureTextEntry
        else {
            return false
        }
        if let expected = expectedKeyboardTypeRawValue,
           let current = currentKeyboardTypeRawValue,
           current != expected {
            return false
        }
        if let expectedDoc = expectedDocumentIdentifier,
           let currentDoc = currentDocumentIdentifier,
           currentDoc != expectedDoc {
            return false
        }
        if enforceSelectionMatch, let expectedSelection = expectedSelectedText, !expectedSelection.isEmpty {
            let normExpected = expectedSelection.trimmingCharacters(in: .whitespacesAndNewlines)
            let normCurrent = currentSelectedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if normCurrent != normExpected {
                return false
            }
        }
        return true
    }
}

/// Deterministic standby WebSocket prewarm fingerprinting and reuse rules.
public enum StandbyPrewarmPolicy {
    public static func fingerprint(for settings: VoketSettings, apiKey: String) -> String {
        let vocabDigest = stableFNV1a64(settings.customVocabularyText)
        let snippetTriggers = settings.voiceSnippets.map(\.trigger).joined(separator: "\n")
        let snippetDigest = stableFNV1a64(snippetTriggers)
        let keyTail = apiKey.trimmingCharacters(in: .whitespacesAndNewlines).suffix(6)
        return "\(settings.pipelineMode.rawValue)|\(settings.asrProvider.rawValue)|\(settings.asrBaseURL)|\(settings.asrModel)|\(settings.enableLiveSmartMode)|\(settings.languageHint)|\(vocabDigest)|\(snippetDigest)|\(keyTail)"
    }

    /// Gemini Live binds `sourceText` in its initial WebSocket setup frame so selected-text edits require a fresh socket;
    /// DashScope Live transcribes voice commands independently and can always reuse a warm standby socket.
    public static func canReuseStandby(
        provider: CloudProviderKind,
        selectedSourceText: String?,
        standbyFingerprint: String,
        currentFingerprint: String,
        isSessionUsable: Bool,
        ageSeconds: Double,
        maxAgeSeconds: Double
    ) -> Bool {
        let trimmedSource = selectedSourceText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let allowedForSelection = trimmedSource.isEmpty || provider == .dashscope
        return allowedForSelection
            && !standbyFingerprint.isEmpty
            && standbyFingerprint == currentFingerprint
            && isSessionUsable
            && ageSeconds >= 0
            && ageSeconds < maxAgeSeconds
    }

    private static func stableFNV1a64(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}
