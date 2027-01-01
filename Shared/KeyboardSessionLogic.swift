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

/// Anti-misinsertion target safety guard ensuring async cloud transcripts never land in password fields
/// or mismatched input boxes after rapid app/field switches.
public enum InsertionSafetyPolicy {
    public static func canInsert(
        hasWindow: Bool,
        activeToken: UUID?,
        expectedToken: UUID,
        isSecureTextEntry: Bool,
        expectedKeyboardTypeRawValue: Int?,
        currentKeyboardTypeRawValue: Int?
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
        return true
    }
}

/// Deterministic standby WebSocket prewarm fingerprinting and reuse rules.
public enum StandbyPrewarmPolicy {
    public static func fingerprint(for settings: VoketSettings, apiKey: String) -> String {
        let vocabDigest = stableFNV1a64(settings.customVocabularyText)
        let keyTail = apiKey.trimmingCharacters(in: .whitespacesAndNewlines).suffix(6)
        return "\(settings.pipelineMode.rawValue)|\(settings.asrProvider.rawValue)|\(settings.asrBaseURL)|\(settings.asrModel)|\(settings.enableLiveSmartMode)|\(settings.languageHint)|\(vocabDigest)|\(keyTail)"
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
