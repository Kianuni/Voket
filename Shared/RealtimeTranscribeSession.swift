import Foundation

public struct LiveTranscribeResult: Sendable {
    public let finalText: String
    public let usage: TokenUsage?
    public let postStopMs: Int
}

public struct LivePreviewSegments: Equatable, Sendable {
    public let stable: String
    public let tentative: String

    public init(stable: String, tentative: String) {
        self.stable = stable
        self.tentative = tentative
    }

    public var isEmpty: Bool {
        stable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && tentative.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Splits a confirmed `stable` prefix and an unconfirmed `tentative` tail cleanly without duplicating shared prefixes.
    public static func split(stable: String, tentative: String) -> LivePreviewSegments {
        let cleanStable = stable.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTentative = tentative.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanTentative.isEmpty {
            return LivePreviewSegments(stable: cleanStable, tentative: "")
        }
        if cleanStable.isEmpty {
            return LivePreviewSegments(stable: "", tentative: cleanTentative)
        }
        if cleanTentative.hasPrefix(cleanStable) {
            let tail = String(cleanTentative.dropFirst(cleanStable.count))
            return LivePreviewSegments(stable: cleanStable, tentative: tail)
        }
        if cleanStable.hasSuffix(cleanTentative) {
            return LivePreviewSegments(stable: cleanStable, tentative: "")
        }
        let needsSpace: Bool
        if let last = cleanStable.unicodeScalars.last, let first = cleanTentative.unicodeScalars.first {
            needsSpace = last.isASCII
                && !CharacterSet.whitespacesAndNewlines.contains(last)
                && first.isASCII
                && CharacterSet.alphanumerics.contains(first)
        } else {
            needsSpace = false
        }
        return LivePreviewSegments(
            stable: cleanStable,
            tentative: needsSpace ? " \(cleanTentative)" : cleanTentative
        )
    }

    public var combinedText: String {
        "\(stable)\(tentative)".trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public protocol RealtimeTranscribeSessionProtocol: AnyObject, Sendable {
    var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)? { get set }
    var onPreviewSegmentsChanged: (@Sendable (LivePreviewSegments) -> Void)? { get set }
    var onError: (@Sendable (Error) -> Void)? { get set }
    var createdAt: ContinuousClock.Instant { get }
    var isUsableForPrewarm: Bool { get }

    func appendPCM(_ data: Data)
    func finishAudioAndAwaitFinal(timeoutSeconds: Double) async throws -> LiveTranscribeResult
    func cancel()
}
