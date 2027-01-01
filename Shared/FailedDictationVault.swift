import Foundation

// MARK: - Zero-Dirty-Memory Failed Dictation Vault (Survives Keyboard Dismiss & Network Switches)

public struct FailedDictationMeta: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let audioSeconds: Double
    public let selectedTextForEdit: String?
    public let errorSummary: String
    /// When `true`, the failed recording was a selection-free Hold-Undo revision of `expectedTrailingTarget`.
    public let isTrailingRevision: Bool?
    /// Exact verbatim edit target (preserving boundary spaces such as `"Hello "`) for suffix verification on retry.
    public let expectedTrailingTarget: String?

    public init(
        timestamp: Date = Date(),
        audioSeconds: Double,
        selectedTextForEdit: String?,
        errorSummary: String,
        isTrailingRevision: Bool? = nil,
        expectedTrailingTarget: String? = nil
    ) {
        self.timestamp = timestamp
        self.audioSeconds = audioSeconds
        self.selectedTextForEdit = selectedTextForEdit
        self.errorSummary = errorSummary
        self.isTrailingRevision = isTrailingRevision
        self.expectedTrailingTarget = expectedTrailingTarget
    }
}

public struct FailedDictationSnapshot: Equatable, Sendable {
    public let meta: FailedDictationMeta
    public let pcmData: Data
}

/// Persists only the single most recent failed recording in App Group `Library/Caches` (0 KB resident dirty RAM
/// in the keyboard extension, mapped read-only via `.mappedIfSafe` on retry, auto-purged after 15 minutes or on success).
public final class FailedDictationVault: Sendable {
    public static let shared = FailedDictationVault()

    public let maxAgeSeconds: TimeInterval
    private let directoryURL: URL
    private var pcmURL: URL { directoryURL.appendingPathComponent("last_failed.pcm") }
    private var metaURL: URL { directoryURL.appendingPathComponent("last_failed_meta.json") }

    public init(directoryURL: URL? = nil, maxAgeSeconds: TimeInterval = 15 * 60) {
        self.maxAgeSeconds = maxAgeSeconds
        if let directoryURL {
            self.directoryURL = directoryURL
        } else if let groupContainer = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: VoketConfigStore.appGroupID
        ) {
            self.directoryURL = groupContainer
                .appendingPathComponent("Library/Caches/failed_dictation", isDirectory: true)
        } else {
            self.directoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("voket_failed_dictation", isDirectory: true)
        }
    }

    @discardableResult
    public func save(
        pcmData: Data,
        selectedTextForEdit: String?,
        errorSummary: String,
        isTrailingRevision: Bool = false,
        expectedTrailingTarget: String? = nil,
        now: Date = Date()
    ) -> FailedDictationMeta? {
        guard WAVEncoder.hasAudibleSpeech(pcmData) else { return nil }
        let fm = FileManager.default
        #if os(iOS)
        let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let writeOptions: Data.WritingOptions = [.atomic]
        #endif
        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try pcmData.write(to: pcmURL, options: writeOptions)
            let trimmedEdit = selectedTextForEdit?.trimmingCharacters(in: .whitespacesAndNewlines)
            // Keep trimmed text for prompt clarity while preserving verbatim boundary spaces (e.g. "Hello ")
            // in `expectedTrailingTarget` so trailing-utterance retry suffix matching never drifts.
            let rawVerbatim = expectedTrailingTarget ?? selectedTextForEdit
            let preservedTarget: String? = {
                guard let raw = rawVerbatim,
                      !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return nil }
                return raw
            }()
            let meta = FailedDictationMeta(
                timestamp: now,
                audioSeconds: WAVEncoder.durationSeconds(pcmByteCount: pcmData.count),
                selectedTextForEdit: (trimmedEdit?.isEmpty == false) ? trimmedEdit : nil,
                errorSummary: errorSummary,
                isTrailingRevision: isTrailingRevision ? true : nil,
                expectedTrailingTarget: preservedTarget
            )
            let encoded = try JSONEncoder().encode(meta)
            try encoded.write(to: metaURL, options: writeOptions)
            return meta
        } catch {
            return nil
        }
    }

    /// Lightweight metadata check (does NOT read PCM into memory) used by `viewWillAppear` / `updateIdleHint`.
    public func peekValidMeta(now: Date = Date()) -> FailedDictationMeta? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: metaURL.path),
              fm.fileExists(atPath: pcmURL.path),
              let raw = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(FailedDictationMeta.self, from: raw)
        else {
            return nil
        }
        if now.timeIntervalSince(meta.timestamp) > maxAgeSeconds {
            clear()
            return nil
        }
        return meta
    }

    /// Loads the saved snapshot using clean-page memory mapping (`.mappedIfSafe`) when the user taps Retry.
    public func loadSnapshot(now: Date = Date()) -> FailedDictationSnapshot? {
        guard let meta = peekValidMeta(now: now),
              let pcm = try? Data(contentsOf: pcmURL, options: [.mappedIfSafe]),
              !pcm.isEmpty
        else {
            return nil
        }
        return FailedDictationSnapshot(meta: meta, pcmData: pcm)
    }

    public func clear() {
        let fm = FileManager.default
        try? fm.removeItem(at: pcmURL)
        try? fm.removeItem(at: metaURL)
    }
}
