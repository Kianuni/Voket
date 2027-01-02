import CoreGraphics
import Foundation

// MARK: - Invisible Context-Aware Formatting (Search Punctuation & Latin Continuity)

public enum TextContextFormatter {
    // Raw values from UIKit's UIKeyboardType & UIReturnKeyType (kept pure so macOS VoketCoreTests can test directly)
    public static let keyboardTypeURLRawValue = 3
    public static let keyboardTypeWebSearchRawValue = 10

    public static let returnKeyGoRawValue = 1
    public static let returnKeyGoogleRawValue = 3
    public static let returnKeySearchRawValue = 6
    public static let returnKeySendRawValue = 7
    public static let returnKeyYahooRawValue = 8
    public static let returnKeyDoneRawValue = 9

    /// Returns `true` for search bars and browser URL bars where a trailing full-stop period feels unnatural.
    public static func isSearchOrURLContext(keyboardTypeRawValue: Int?, returnKeyTypeRawValue: Int?) -> Bool {
        if let kb = keyboardTypeRawValue,
           kb == keyboardTypeURLRawValue || kb == keyboardTypeWebSearchRawValue {
            return true
        }
        if let ret = returnKeyTypeRawValue,
           ret == returnKeySearchRawValue || ret == returnKeyGoogleRawValue || ret == returnKeyYahooRawValue {
            return true
        }
        return false
    }

    /// Strips a single trailing full-stop (`。` or isolated `.`) in search/URL fields while preserving `?`, `!`, `...`, and decimals/versions.
    public static func stripSearchTrailingPeriod(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        if text.hasSuffix("。") {
            let trimmed = String(text.dropLast())
            return trimmed.hasSuffix("。") ? text : trimmed
        }
        if text.hasSuffix(".") {
            let withoutDot = String(text.dropLast())
            guard !withoutDot.isEmpty, !withoutDot.hasSuffix(".") else {
                return text
            }
            return withoutDot
        }
        return text
    }

    /// Inserts a single leading space when continuing ASCII alphanumeric text immediately after an ASCII word/number.
    public static func applyLeadingLatinSpaceIfNeeded(
        _ text: String,
        documentContextBeforeInput: String?
    ) -> String {
        guard !text.isEmpty,
              let before = documentContextBeforeInput,
              let prevScalar = before.unicodeScalars.last,
              let nextScalar = text.unicodeScalars.first,
              isASCIIAlphanumeric(prevScalar),
              isASCIIAlphanumeric(nextScalar)
        else {
            return text
        }
        return " " + text
    }

    /// Combined zero-config formatting applied right before inserting fresh dictation into the host field.
    public static func formatForInsertion(
        _ text: String,
        wasEdit: Bool,
        appendTrailingSpaceForLatin: Bool,
        documentContextBeforeInput: String?,
        keyboardTypeRawValue: Int?,
        returnKeyTypeRawValue: Int?
    ) -> String {
        guard !text.isEmpty else { return text }
        guard !wasEdit else { return text }

        var result = text
        if isSearchOrURLContext(keyboardTypeRawValue: keyboardTypeRawValue, returnKeyTypeRawValue: returnKeyTypeRawValue) {
            result = stripSearchTrailingPeriod(result)
        }
        result = applyLeadingLatinSpaceIfNeeded(result, documentContextBeforeInput: documentContextBeforeInput)

        if appendTrailingSpaceForLatin,
           !isSearchOrURLContext(keyboardTypeRawValue: keyboardTypeRawValue, returnKeyTypeRawValue: returnKeyTypeRawValue),
           let lastScalar = result.unicodeScalars.last,
           isASCIIAlphanumeric(lastScalar) {
            result += " "
        }
        return result
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)
    }
}

// MARK: - Selection-Free Last-Utterance Voice Revision Policy

public enum LastUtteranceRevisionPolicy {
    /// Returns the exact trailing string eligible for voice revision only when the cursor is verified
    /// to sit immediately after the last dictated utterance and no manual selection overrides it.
    public static func resolvableTarget(
        lastInsertedUtterance: String?,
        documentContextBeforeInput: String?,
        hasSelection: Bool
    ) -> String? {
        guard !hasSelection,
              let utterance = lastInsertedUtterance,
              !utterance.isEmpty,
              let before = documentContextBeforeInput,
              before.hasSuffix(utterance)
        else {
            return nil
        }
        return utterance
    }

    /// Preserves a leading boundary space if the original utterance carried one from ASCII continuity.
    public static func formatReplacement(expectedSuffix: String, rewritten: String) -> String {
        let cleaned = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }
        if expectedSuffix.hasPrefix(" "), !cleaned.hasPrefix(" ") {
            return " " + cleaned
        }
        return cleaned
    }
}

// MARK: - Auto-Send Eligibility & Three-Way Hero Drag Math

public enum AutoSendPolicy {
    /// Slide-right-to-send is enabled only when the host explicitly declares a commit-style return key
    /// (Send, Search, Google, Yahoo, Go, Done) and no text is currently selected for editing.
    public static func isEligible(returnKeyTypeRawValue: Int?, hasSelection: Bool) -> Bool {
        guard !hasSelection, let raw = returnKeyTypeRawValue else { return false }
        switch raw {
        case TextContextFormatter.returnKeyGoRawValue,
             TextContextFormatter.returnKeyGoogleRawValue,
             TextContextFormatter.returnKeySearchRawValue,
             TextContextFormatter.returnKeySendRawValue,
             TextContextFormatter.returnKeyYahooRawValue,
             TextContextFormatter.returnKeyDoneRawValue:
            return true
        default:
            return false
        }
    }

    public static func actionCaption(for returnKeyTypeRawValue: Int?) -> String {
        switch returnKeyTypeRawValue {
        case TextContextFormatter.returnKeySendRawValue:
            return VoketL10n.tr("keyboard.autosend.send")
        case TextContextFormatter.returnKeySearchRawValue,
             TextContextFormatter.returnKeyGoogleRawValue,
             TextContextFormatter.returnKeyYahooRawValue:
            return VoketL10n.tr("keyboard.autosend.search")
        case TextContextFormatter.returnKeyGoRawValue:
            return VoketL10n.tr("keyboard.autosend.go")
        case TextContextFormatter.returnKeyDoneRawValue:
            return VoketL10n.tr("keyboard.autosend.done")
        default:
            return VoketL10n.tr("keyboard.autosend.submit")
        }
    }
}

public enum RecordDragZone: Equatable, Sendable {
    case none
    case cancel
    case lock
    case autoSend
}

public struct HeroDragFeedback: Equatable, Sendable {
    public let zone: RecordDragZone
    public let heroOffsetX: CGFloat
    public let heroOffsetY: CGFloat
    public let cancelProximity: CGFloat
    public let autoSendProximity: CGFloat
    public let lockProximity: CGFloat
}

public enum RecordDragEvaluator {
    public static let cancelEnterX: CGFloat = -48
    public static let cancelExitX: CGFloat = -34
    public static let autoSendEnterX: CGFloat = 52
    public static let autoSendExitX: CGFloat = 36
    public static let lockEnterY: CGFloat = -40
    public static let undoCancelEnterX: CGFloat = 38
    public static let undoCancelExitX: CGFloat = 24
    /// Exact horizontal shift (-(dockKeySize 42 + pairSpacing 8)) that slides the right Return button
    /// into the mirror position of the left Cancel button during hold-to-talk.
    public static let symmetricReturnInwardOffsetX: CGFloat = -50

    /// Evaluates the active thumb drag zone from the center hero record button with hysteresis to avoid boundary jitter.
    public static func evaluateHeroDrag(
        dx: CGFloat,
        dy: CGFloat,
        canAutoSend: Bool,
        currentZone: RecordDragZone
    ) -> RecordDragZone {
        // Lock triggers immediately when dragging clearly upward toward the live preview card.
        if dy <= lockEnterY && abs(dy) > abs(dx) * 1.15 {
            return .lock
        }

        // Hysteresis for currently latched horizontal zones
        if currentZone == .cancel {
            return dx <= cancelExitX ? .cancel : .none
        }
        if currentZone == .autoSend {
            return (canAutoSend && dx >= autoSendExitX) ? .autoSend : .none
        }

        if dx <= cancelEnterX && abs(dx) >= abs(dy) * 0.85 {
            return .cancel
        }
        if canAutoSend && dx >= autoSendEnterX && abs(dx) >= abs(dy) * 0.85 {
            return .autoSend
        }
        return .none
    }

    /// Computes both the latched drag zone and continuous damped follow / approach progress (`0...1`)
    /// so the hero capsule, left cancel target, right auto-send target, and top lock icon feel physically alive.
    public static func computeDragFeedback(
        dx: CGFloat,
        dy: CGFloat,
        canAutoSend: Bool,
        currentZone: RecordDragZone
    ) -> HeroDragFeedback {
        let nextZone = evaluateHeroDrag(dx: dx, dy: dy, canAutoSend: canAutoSend, currentZone: currentZone)

        let maxRightX: CGFloat = canAutoSend ? 10.0 : 3.5
        let maxLeftX: CGFloat = 10.0
        let heroOffsetX: CGFloat = dx >= 0
            ? maxRightX * CGFloat(tanh(Double(dx) / 60.0))
            : -maxLeftX * CGFloat(tanh(Double(-dx) / 60.0))
        let heroOffsetY: CGFloat = dy < 0
            ? -6.0 * CGFloat(tanh(Double(-dy) / 50.0))
            : 0

        let cancelProximity: CGFloat
        if nextZone == .cancel {
            cancelProximity = 1.0
        } else if dx < -10 && abs(dx) >= abs(dy) * 0.7 {
            cancelProximity = min(1.0, max(0.0, (-dx - 10.0) / (abs(cancelEnterX) - 10.0)))
        } else {
            cancelProximity = 0.0
        }

        let autoSendProximity: CGFloat
        if nextZone == .autoSend {
            autoSendProximity = 1.0
        } else if canAutoSend && dx > 10 && abs(dx) >= abs(dy) * 0.7 {
            autoSendProximity = min(1.0, max(0.0, (dx - 10.0) / (autoSendEnterX - 10.0)))
        } else {
            autoSendProximity = 0.0
        }

        let lockProximity: CGFloat
        if nextZone == .lock {
            lockProximity = 1.0
        } else if dy < -12 && abs(dy) > abs(dx) {
            lockProximity = min(1.0, max(0.0, (-dy - 12.0) / (abs(lockEnterY) - 12.0)))
        } else {
            lockProximity = 0.0
        }

        return HeroDragFeedback(
            zone: nextZone,
            heroOffsetX: heroOffsetX,
            heroOffsetY: heroOffsetY,
            cancelProximity: cancelProximity,
            autoSendProximity: autoSendProximity,
            lockProximity: lockProximity
        )
    }

    /// Evaluates right-drag cancellation while holding the bottom-left Undo button (sliding onto the adjacent `×` cancel slot).
    public static func evaluateHoldUndoCancel(dx: CGFloat, dy: CGFloat, isCurrentlyCancelling: Bool) -> Bool {
        if isCurrentlyCancelling {
            return dx >= undoCancelExitX
        }
        return dx >= undoCancelEnterX && abs(dx) >= abs(dy) * 0.8
    }
}

// MARK: - Concise Completion Status & Progressive Hold-Undo Onboarding

public enum DictationStatusFormatter {
    public static let holdUndoHintMaxShows = 2

    public static func completionMessage(
        waitSec: Double,
        totalTokens: Int?,
        wasEdit: Bool,
        isLastUtteranceRevision: Bool,
        autoSubmitted: Bool,
        includeHoldUndoOnboardingHint: Bool
    ) -> String {
        let timeStr = String(format: "%.2fs", waitSec)
        let tokSuffix = (totalTokens ?? 0) > 0 ? " · \(totalTokens!) tok" : ""

        if isLastUtteranceRevision {
            return VoketL10n.tr("keyboard.complete.revised_last", timeStr, tokSuffix)
        }
        if autoSubmitted {
            return VoketL10n.tr("keyboard.complete.submitted", timeStr, tokSuffix)
        }
        if wasEdit {
            return VoketL10n.tr("keyboard.complete.edited", timeStr, tokSuffix)
        }
        if includeHoldUndoOnboardingHint {
            return VoketL10n.tr("keyboard.complete.hold_undo_hint", timeStr)
        }
        return "\(timeStr)\(tokSuffix)"
    }

    public static func snippetCompletionMessage(waitSec: Double) -> String {
        let timeStr = String(format: "%.2fs", waitSec)
        return VoketL10n.tr("keyboard.complete.snippet", timeStr)
    }

    public static func useRawHintMessage(waitSec: Double) -> String {
        let timeStr = String(format: "%.2fs", waitSec)
        return VoketL10n.tr("keyboard.complete.use_raw_hint", timeStr)
    }
}

// MARK: - Local Voice Snippet Exact-Utterance Matcher

public enum VoiceSnippetMatcher {
    private static let trailingPunctuation = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "。.,!！?？;；:：、\"'“”‘’"))

    /// Trims outer whitespace and trailing sentence punctuation, and lowercases ASCII for deterministic matching.
    public static func normalize(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = result.unicodeScalars.last, trailingPunctuation.contains(last) {
            result.unicodeScalars.removeLast()
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// In edit mode even an exact trigger is a spoken instruction, never a shortcut.
    static func matchDictation(utterance: String, isEditing: Bool, in snippets: [VoiceSnippet]) -> VoiceSnippet? {
        guard !isEditing else { return nil }
        return match(utterance: utterance, in: snippets)
    }

    /// Expands a snippet ONLY when the entire normalized utterance matches a saved trigger (never substrings).
    public static func match(utterance: String, in snippets: [VoiceSnippet]) -> VoiceSnippet? {
        guard !snippets.isEmpty else { return nil }
        let normalizedUtterance = normalize(utterance)
        guard !normalizedUtterance.isEmpty else { return nil }
        return snippets.first { snippet in
            guard !snippet.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            let normalizedTrigger = normalize(snippet.trigger)
            return !normalizedTrigger.isEmpty && normalizedTrigger == normalizedUtterance
        }
    }
}

// MARK: - Proactive Jetsam Memory Watchdog & Long-Recording Warning

public enum MemoryWatchdogPolicy {
    /// Proactive idle cleanup threshold kept safely below the iOS ~45-55 MB keyboard extension Jetsam limit.
    public static let idleReleaseThresholdMB: Double = 28.0

    /// Returns `true` when the keyboard disappears while idle and physical footprint has reached the watchdog threshold.
    public static func shouldReleaseIdleEngine(
        footprintMB: Double?,
        isCapturing: Bool,
        phase: KeyboardPhase
    ) -> Bool {
        guard !isCapturing, phase == .idle || phase == .loading, let mb = footprintMB else {
            return false
        }
        return mb >= idleReleaseThresholdMB
    }
}

public enum RecordingDurationWarningPolicy {
    /// Subtle amber timer tint starts at 90s while approaching the 120s (`WAVEncoder.maxPCMBytes`) hard cap.
    public static let warningThresholdSeconds: Double = 90.0

    public static func isApproachingLimit(seconds: Double) -> Bool {
        seconds >= warningThresholdSeconds
    }
}

// MARK: - Wide-Area Horizontal Trackpad Activation

public enum TrackpadPanTrigger {
    public static let activationDistanceX: CGFloat = 10

    /// Starts wide-area background cursor scrubbing only on an intentional horizontal pan.
    public static func shouldActivate(dx: CGFloat, dy: CGFloat) -> Bool {
        abs(dx) >= activationDistanceX && abs(dx) >= abs(dy) * 1.25
    }
}

// MARK: - Grapheme-Aware Spacebar Trackpad & Top-Bar Cursor Magnifier

public struct CursorTrackpadPreview: Equatable, Sendable {
    public let prefix: String
    public let suffix: String
    public let hasMoreBefore: Bool
    public let hasMoreAfter: Bool
}

public struct CursorTrackpadState: Sendable {
    public private(set) var beforeText: String
    public private(set) var afterText: String

    public init(before: String?, after: String?) {
        self.beforeText = before ?? ""
        self.afterText = after ?? ""
    }

    public mutating func sync(before: String?, after: String?) {
        self.beforeText = before ?? ""
        self.afterText = after ?? ""
    }

    /// Moves the optimistic cursor by 1 visible grapheme cluster and returns the exact UTF-16 offset
    /// to pass into `UITextDocumentProxy.adjustTextPosition(byCharacterOffset:)`.
    /// Returns `nil` when already at the known document boundary.
    public mutating func step(right: Bool) -> Int? {
        if right {
            guard !afterText.isEmpty else { return nil }
            let nextEnd = afterText.index(after: afterText.startIndex)
            let cluster = afterText[afterText.startIndex..<nextEnd]
            let utf16Count = cluster.utf16.count
            beforeText.append(contentsOf: cluster)
            afterText.removeSubrange(afterText.startIndex..<nextEnd)
            return utf16Count
        } else {
            guard !beforeText.isEmpty else { return nil }
            let prevStart = beforeText.index(before: beforeText.endIndex)
            let cluster = beforeText[prevStart..<beforeText.endIndex]
            let utf16Count = cluster.utf16.count
            afterText.insert(contentsOf: cluster, at: afterText.startIndex)
            beforeText.removeSubrange(prevStart..<beforeText.endIndex)
            return -utf16Count
        }
    }

    /// Produces a clean single-line slice around the caret for rendering inside the top preview card.
    public func preview(maxSideChars: Int = 11) -> CursorTrackpadPreview {
        let sanitizedBefore = beforeText.replacingOccurrences(of: "\n", with: "↵")
        let sanitizedAfter = afterText.replacingOccurrences(of: "\n", with: "↵")

        let hasMoreBefore = sanitizedBefore.count > maxSideChars
        let hasMoreAfter = sanitizedAfter.count > maxSideChars

        let prefix = hasMoreBefore ? String(sanitizedBefore.suffix(maxSideChars)) : sanitizedBefore
        let suffix = hasMoreAfter ? String(sanitizedAfter.prefix(maxSideChars)) : sanitizedAfter

        return CursorTrackpadPreview(
            prefix: prefix,
            suffix: suffix,
            hasMoreBefore: hasMoreBefore,
            hasMoreAfter: hasMoreAfter
        )
    }
}

// MARK: - Runtime-Safe Objective-C Document Identifier Reader

/// Safely reads Objective-C `UITextDocumentProxy.documentIdentifier` without crashing if
/// `_UITextDocumentInterface` returns `nil` at runtime despite UIKit's `nonnull NSUUID *` header.
public enum SafeDocumentIdentifier {
    private static let selector = Selector(("documentIdentifier"))

    public static func read(from proxy: AnyObject?) -> UUID? {
        guard let proxy,
              proxy.responds(to: selector),
              let unmanaged = proxy.perform(selector)
        else { return nil }
        return (unmanaged.takeUnretainedValue() as? NSUUID) as UUID?
    }
}

// MARK: - External / Bluetooth Audio Input Badge Display

public struct ExternalMicDisplay: Equatable, Sendable {
    public let symbolName: String
    public let shortName: String
}

/// Resolves a concise icon + short label strictly for external/Bluetooth microphones.
/// Returns `nil` for built-in iPhone/iPad microphones so the normal built-in path adds zero UI chrome.
public enum AudioInputDisplay {
    public static func externalDisplay(for rawLabel: String?) -> ExternalMicDisplay? {
        guard let raw = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower.contains("iphone") || lower.contains("ipad") || lower.contains("built-in") || lower.contains("built in") || raw.contains("内置") {
            return nil
        }

        let symbol: String
        if lower.contains("airpods max") {
            symbol = "airpodsmax"
        } else if lower.contains("airpods pro") {
            symbol = "airpodspro"
        } else if lower.contains("airpods") {
            symbol = "airpods.gen3"
        } else if lower.contains("beats") || lower.contains("headphone") || lower.contains("earbud") || lower.contains("buds") || lower.contains("bluetooth") || raw.contains("耳机") {
            symbol = "headphones"
        } else {
            symbol = "mic.badge.plus"
        }

        var short = raw
        if let range = short.range(of: "’s ") ?? short.range(of: "'s ") {
            let suffix = String(short[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty { short = suffix }
        } else if let range = short.range(of: "的") {
            let suffix = String(short[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty { short = suffix }
        }
        if short.count > 12 {
            short = String(short.prefix(11)) + "…"
        }
        return ExternalMicDisplay(symbolName: symbol, shortName: short)
    }
}

// MARK: - Unified Keyboard UI State & Top-Bar Priority Decision

public enum KeyboardReadinessIssue: Equatable, Sendable {
    case missingFullAccess
    case missingMicrophonePermission
    case missingEndpoint
    case missingAPIKey(vendorShortName: String)

    public var message: String {
        switch self {
        case .missingFullAccess:
            VoketL10n.tr("keyboard.error.full_access")
        case .missingMicrophonePermission:
            VoketL10n.tr("keyboard.error.mic_permission")
        case .missingEndpoint:
            VoketL10n.tr("keyboard.error.missing_endpoint")
        case .missingAPIKey(let vendor):
            VoketL10n.tr("keyboard.error.missing_key", vendor)
        }
    }
}

public enum KeyboardTopBarTrailingControl: Equatable, Sendable {
    case modePill
    case retryPill
    case recoveryPills(showInsert: Bool)
    case dismissOnly
    case hidden
}

public enum KeyboardCaptionTone: Equatable, Sendable {
    case error
    case primary
    case muted
}

public struct KeyboardIdleCaption: Equatable, Sendable {
    public let text: String
    public let isError: Bool
}

/// Snapshot of keyboard state inputs captured once per UI refresh so permissions,
/// Keychain presence, and failed-vault state are never queried twice in one update pass.
public struct KeyboardUIStateInput: Equatable, Sendable {
    public let phase: KeyboardPhase
    public let isTrackpadMode: Bool
    public let hasFullAccess: Bool
    public let hasMicPermission: Bool
    public let hasValidEndpoint: Bool
    public let hasAPIKey: Bool
    public let vendorShortName: String
    public let savedRecordingSeconds: Int?
    public let hasSelectedText: Bool
    public let isSecureTextEntry: Bool
    public let hasPendingRecovery: Bool
    public let hasPendingRawRestore: Bool
    public let captionText: String
    public let isCaptionError: Bool

    public init(
        phase: KeyboardPhase,
        isTrackpadMode: Bool,
        hasFullAccess: Bool,
        hasMicPermission: Bool,
        hasValidEndpoint: Bool,
        hasAPIKey: Bool,
        vendorShortName: String,
        savedRecordingSeconds: Int?,
        hasSelectedText: Bool,
        isSecureTextEntry: Bool,
        hasPendingRecovery: Bool,
        hasPendingRawRestore: Bool,
        captionText: String,
        isCaptionError: Bool
    ) {
        self.phase = phase
        self.isTrackpadMode = isTrackpadMode
        self.hasFullAccess = hasFullAccess
        self.hasMicPermission = hasMicPermission
        self.hasValidEndpoint = hasValidEndpoint
        self.hasAPIKey = hasAPIKey
        self.vendorShortName = vendorShortName
        self.savedRecordingSeconds = savedRecordingSeconds
        self.hasSelectedText = hasSelectedText
        self.isSecureTextEntry = isSecureTextEntry
        self.hasPendingRecovery = hasPendingRecovery
        self.hasPendingRawRestore = hasPendingRawRestore
        self.captionText = captionText
        self.isCaptionError = isCaptionError
    }

    public var readinessIssue: KeyboardReadinessIssue? {
        if !hasFullAccess { return .missingFullAccess }
        if !hasMicPermission { return .missingMicrophonePermission }
        if !hasValidEndpoint { return .missingEndpoint }
        if !hasAPIKey { return .missingAPIKey(vendorShortName: vendorShortName) }
        return nil
    }

    public var isReadyToRecord: Bool { readinessIssue == nil }

    public func withCaption(text: String, isError: Bool) -> KeyboardUIStateInput {
        KeyboardUIStateInput(
            phase: phase,
            isTrackpadMode: isTrackpadMode,
            hasFullAccess: hasFullAccess,
            hasMicPermission: hasMicPermission,
            hasValidEndpoint: hasValidEndpoint,
            hasAPIKey: hasAPIKey,
            vendorShortName: vendorShortName,
            savedRecordingSeconds: savedRecordingSeconds,
            hasSelectedText: hasSelectedText,
            isSecureTextEntry: isSecureTextEntry,
            hasPendingRecovery: hasPendingRecovery,
            hasPendingRawRestore: hasPendingRawRestore,
            captionText: text,
            isCaptionError: isError
        )
    }
}

public struct KeyboardUIStateDecision: Equatable, Sendable {
    public let isFocusedVoiceMode: Bool
    public let isCapturingVoice: Bool
    public let showTopPreviewCard: Bool
    public let showBrandStack: Bool
    public let showCaption: Bool
    public let captionTone: KeyboardCaptionTone
    public let isCaptionInteractive: Bool
    public let topBarTrailing: KeyboardTopBarTrailingControl
    public let showDismissButton: Bool
    public let showProcessingCancel: Bool
    public let showLiveMicBadge: Bool
    public let isReturnKeyInteractive: Bool

    public var showRetryPill: Bool { topBarTrailing == .retryPill }
    public var showRecoveryPills: Bool {
        if case .recoveryPills = topBarTrailing { return true }
        return false
    }
    public var showRecoveryInsertButton: Bool {
        if case .recoveryPills(let showInsert) = topBarTrailing { return showInsert }
        return false
    }
    public var showModePill: Bool { topBarTrailing == .modePill }
}

public enum KeyboardUIStateEvaluator {
    /// Computes the default idle caption when no transient notice overrides the top bar.
    public static func idleCaption(for input: KeyboardUIStateInput) -> KeyboardIdleCaption {
        if let issue = input.readinessIssue {
            return KeyboardIdleCaption(text: issue.message, isError: true)
        }
        if let seconds = input.savedRecordingSeconds {
            return KeyboardIdleCaption(text: VoketL10n.tr("keyboard.status.retry_saved", max(1, seconds)), isError: false)
        }
        if input.hasSelectedText {
            return KeyboardIdleCaption(text: VoketL10n.tr("keyboard.status.selected_to_edit"), isError: false)
        }
        return KeyboardIdleCaption(text: "", isError: false)
    }

    /// Evaluates top-bar chrome priority, caption tone/interactivity, and voice-mode visibility from one input snapshot.
    ///
    /// Top-bar priority:
    /// 1. Active voice (`startingMic` / `recording` / `processing`) or trackpad preview card -> `.hidden`.
    /// 2. Permission or setup error banner (`!isReadyToRecord && showErrorBanner`) -> `.dismissOnly`.
    /// 3. Cross-field blocked recovery pills (`Insert` + `Copy`, with `Insert` hidden on password fields).
    /// 4. Saved failed-recording `↻ Retry` pill (idle + ready + valid saved recording).
    /// 5. Other error banner (`showErrorBanner`) -> `.dismissOnly`.
    /// 6. Default idle chrome -> `.modePill`.
    public static func evaluate(_ input: KeyboardUIStateInput) -> KeyboardUIStateDecision {
        let isFocusedVoiceMode = (input.phase == .startingMic || input.phase == .recording || input.phase == .processing)
        let isCapturingVoice = (input.phase == .startingMic || input.phase == .recording)
        let showTopPreviewCard = isFocusedVoiceMode || input.isTrackpadMode
        let hasCaption = !input.captionText.isEmpty
        let isErrorCaption = input.isCaptionError && hasCaption
        let showErrorBanner = !showTopPreviewCard && isErrorCaption

        let topBarTrailing: KeyboardTopBarTrailingControl
        if showTopPreviewCard {
            topBarTrailing = .hidden
        } else if !input.isReadyToRecord && showErrorBanner {
            topBarTrailing = .dismissOnly
        } else if input.phase == .idle && input.hasPendingRecovery && input.hasFullAccess {
            topBarTrailing = .recoveryPills(showInsert: !input.isSecureTextEntry)
        } else if input.phase == .idle && input.isReadyToRecord && input.savedRecordingSeconds != nil {
            topBarTrailing = .retryPill
        } else if showErrorBanner {
            topBarTrailing = .dismissOnly
        } else {
            topBarTrailing = .modePill
        }

        let showRetryPill = (topBarTrailing == .retryPill)
        let showRecoveryPills: Bool = {
            if case .recoveryPills = topBarTrailing { return true }
            return false
        }()

        let captionTone: KeyboardCaptionTone
        if isErrorCaption {
            captionTone = .error
        } else if input.hasPendingRawRestore || showRetryPill || showRecoveryPills {
            captionTone = .primary
        } else {
            captionTone = .muted
        }

        return KeyboardUIStateDecision(
            isFocusedVoiceMode: isFocusedVoiceMode,
            isCapturingVoice: isCapturingVoice,
            showTopPreviewCard: showTopPreviewCard,
            showBrandStack: !showTopPreviewCard && !hasCaption,
            showCaption: !showTopPreviewCard && hasCaption,
            captionTone: captionTone,
            isCaptionInteractive: !showTopPreviewCard && hasCaption && (input.hasPendingRawRestore || showRetryPill),
            topBarTrailing: topBarTrailing,
            showDismissButton: !showTopPreviewCard,
            showProcessingCancel: input.phase == .processing,
            showLiveMicBadge: isCapturingVoice && !input.isTrackpadMode,
            isReturnKeyInteractive: (input.phase == .idle || input.phase == .loading) && !input.isTrackpadMode
        )
    }
}
