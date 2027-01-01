import Foundation

/// Read-only memory-mapped snapshot of a recorded PCM spool file (`VM_MEMORY_MAPPED_FILE` clean pages,
/// ~0 KB resident dirty heap charged against the iOS keyboard extension Jetsam limit).
public struct MappedPCMSnapshot: Sendable {
    public let data: Data
    private let fileURL: URL?

    public init(data: Data, fileURL: URL? = nil) {
        self.data = data
        self.fileURL = fileURL
    }

    public func cleanup() {
        guard let fileURL else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }
}

/// Streams incoming 16 kHz Int16 PCM chunks sequentially to an App Group cache file whenever in-memory staging
/// reaches 16 KB, capping heap dirty PCM memory at <= 16 KB even during 90–120 second (~3.84 MB) recordings.
public final class PCMSpoolBuffer {
    public static let flushThresholdBytes = 16_384 // 16 KB = 0.512s @ 16 kHz Int16 mono

    private let spoolDirectory: URL
    private var staging = Data()
    private var activeFileURL: URL?
    private var fileHandle: FileHandle?
    public private(set) var totalByteCount: Int = 0

    internal var currentStagingBytesForTesting: Int {
        staging.count
    }

    public init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.spoolDirectory = directoryURL
        } else if let groupContainer = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: VoketConfigStore.appGroupID
        ) {
            self.spoolDirectory = groupContainer
                .appendingPathComponent("Library/Caches/pcm_spool", isDirectory: true)
        } else {
            self.spoolDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("voket_pcm_spool", isDirectory: true)
        }
        staging.reserveCapacity(Self.flushThresholdBytes * 2)
        purgeStaleFiles(olderThanSeconds: 15 * 60)
    }

    deinit {
        discard()
    }

    public func resetForNewRecording() {
        discard()
        staging.reserveCapacity(Self.flushThresholdBytes * 2)
    }

    public func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        staging.append(chunk)
        totalByteCount += chunk.count
        if staging.count >= Self.flushThresholdBytes {
            flushStagingToDisk()
        }
    }

    /// Flushes remaining staged bytes, closes the write handle, releases heap staging, and returns a clean-page `mmap` view.
    public func finalizeMappedSnapshot() -> MappedPCMSnapshot {
        // Short clips (< 16 KB = < 0.5s) that never spilled to disk avoid file creation overhead completely
        if activeFileURL == nil && totalByteCount <= Self.flushThresholdBytes {
            let inline = staging
            staging.removeAll(keepingCapacity: false)
            totalByteCount = 0
            return MappedPCMSnapshot(data: inline, fileURL: nil)
        }

        flushStagingToDisk()
        try? fileHandle?.close()
        fileHandle = nil

        let url = activeFileURL
        activeFileURL = nil
        let fallbackInline = staging
        staging.removeAll(keepingCapacity: false)
        totalByteCount = 0

        if let url {
            if let mapped = try? Data(contentsOf: url, options: [.alwaysMapped]) {
                return MappedPCMSnapshot(data: mapped, fileURL: url)
            }
            if let mappedSafe = try? Data(contentsOf: url, options: [.mappedIfSafe]) {
                return MappedPCMSnapshot(data: mappedSafe, fileURL: url)
            }
            if let raw = try? Data(contentsOf: url) {
                try? FileManager.default.removeItem(at: url)
                return MappedPCMSnapshot(data: raw, fileURL: nil)
            }
            try? FileManager.default.removeItem(at: url)
        }
        return MappedPCMSnapshot(data: fallbackInline, fileURL: nil)
    }

    public func discard() {
        try? fileHandle?.close()
        fileHandle = nil
        if let url = activeFileURL {
            try? FileManager.default.removeItem(at: url)
            activeFileURL = nil
        }
        staging.removeAll(keepingCapacity: false)
        totalByteCount = 0
    }

    private func flushStagingToDisk() {
        guard !staging.isEmpty else { return }
        let fm = FileManager.default
        do {
            if fileHandle == nil {
                try fm.createDirectory(at: spoolDirectory, withIntermediateDirectories: true)
                let url = spoolDirectory.appendingPathComponent("spool-\(UUID().uuidString).pcm")
                #if os(iOS)
                let attrs: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
                #else
                let attrs: [FileAttributeKey: Any]? = nil
                #endif
                _ = fm.createFile(atPath: url.path, contents: nil, attributes: attrs)
                fileHandle = try FileHandle(forWritingTo: url)
                activeFileURL = url
            }
            if let handle = fileHandle {
                try handle.write(contentsOf: staging)
                staging.removeAll(keepingCapacity: true)
            }
        } catch {
            // If disk spooling fails under extreme storage pressure, retain staged bytes safely in memory
        }
    }

    private func purgeStaleFiles(olderThanSeconds maxAge: TimeInterval) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: spoolDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for url in urls {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }
}
