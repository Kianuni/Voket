import Foundation

public struct DictationHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let providerSummary: String
    public let audioSeconds: Double
    public let asrMs: Int
    public let cleanupMs: Int
    public let totalMs: Int
    public let rawTranscript: String
    public let finalText: String
    public let errorMessage: String?
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let thoughtTokens: Int?
    public let totalTokens: Int?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        providerSummary: String,
        audioSeconds: Double,
        asrMs: Int,
        cleanupMs: Int,
        totalMs: Int,
        rawTranscript: String,
        finalText: String,
        errorMessage: String? = nil,
        usage: TokenUsage? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.providerSummary = providerSummary
        self.audioSeconds = audioSeconds
        self.asrMs = asrMs
        self.cleanupMs = cleanupMs
        self.totalMs = totalMs
        self.rawTranscript = rawTranscript
        self.finalText = finalText
        self.errorMessage = errorMessage
        self.inputTokens = usage?.inputTokens
        self.outputTokens = usage?.outputTokens
        self.thoughtTokens = usage?.thoughtTokens
        self.totalTokens = usage?.totalTokens
    }
}

public final class DictationHistoryStore: @unchecked Sendable {
    public static let shared = DictationHistoryStore()

    private static let storageKey = "voket.history.v1"
    private let maxItems = 25
    private let defaults: UserDefaults

    public init(defaults: UserDefaults? = UserDefaults(suiteName: VoketConfigStore.appGroupID)) {
        self.defaults = defaults ?? .standard
    }

    public func loadEntries() -> [DictationHistoryEntry] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let entries = try? JSONDecoder().decode([DictationHistoryEntry].self, from: data)
        else {
            return []
        }
        return entries
    }

    public func append(_ entry: DictationHistoryEntry) {
        var entries = loadEntries()
        entries.insert(entry, at: 0)
        if entries.count > maxItems {
            entries = Array(entries.prefix(maxItems))
        }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.storageKey)
            defaults.synchronize()
        }
    }

    public func clear() {
        defaults.removeObject(forKey: Self.storageKey)
        defaults.synchronize()
        FailedDictationVault.shared.clear()
    }
}

// MARK: - Zero-Dirty-Memory Failed Dictation Vault (Survives Keyboard Dismiss & Network Switches)

public struct FailedDictationMeta: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let audioSeconds: Double
    public let selectedTextForEdit: String?
    public let errorSummary: String

    public init(
        timestamp: Date = Date(),
        audioSeconds: Double,
        selectedTextForEdit: String?,
        errorSummary: String
    ) {
        self.timestamp = timestamp
        self.audioSeconds = audioSeconds
        self.selectedTextForEdit = selectedTextForEdit
        self.errorSummary = errorSummary
    }
}

public struct FailedDictationSnapshot: Equatable, Sendable {
    public let meta: FailedDictationMeta
    public let pcmData: Data
}

/// Persists only the single most recent failed recording in App Group `Library/Caches` (0 KB resident dirty RAM
/// in the keyboard extension, mapped read-only via `.mappedIfSafe` on retry, auto-purged after 15 minutes or on success).
public final class FailedDictationVault: @unchecked Sendable {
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
            let meta = FailedDictationMeta(
                timestamp: now,
                audioSeconds: WAVEncoder.durationSeconds(pcmByteCount: pcmData.count),
                selectedTextForEdit: (trimmedEdit?.isEmpty == false) ? trimmedEdit : nil,
                errorSummary: errorSummary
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
