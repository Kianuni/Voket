import Foundation

/// The model's edit source and the suffix checked against the document can differ
/// on retry. In particular, the suffix must retain its leading and trailing spaces.
enum DictationIntent: Equatable, Sendable {
    case dictate
    case editSelection(String)
    case reviseLast(source: String, suffix: String)

    init(selection: String?, trailingTarget: String?) {
        if let suffix = trailingTarget, !suffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self = .reviseLast(source: suffix, suffix: suffix)
        } else if let selection {
            self = .editSelection(selection)
        } else {
            self = .dictate
        }
    }

    /// Old vault entries lack isTrailingRevision. Only recover their suffix if it
    /// still sits immediately before the cursor and no selection took its place.
    static func retry(
        _ meta: FailedDictationMeta,
        hasSelection: Bool,
        contextBeforeInput: String?
    ) -> Self {
        let source = meta.selectedTextForEdit
        if let suffix = meta.expectedTrailingTarget ?? source, !suffix.isEmpty,
           meta.isTrailingRevision == true || (!hasSelection && contextBeforeInput?.hasSuffix(suffix) == true) {
            return .reviseLast(source: source ?? suffix, suffix: suffix)
        }
        return source.map(Self.editSelection) ?? .dictate
    }

    var source: String? {
        switch self {
        case .dictate: nil
        case .editSelection(let text), .reviseLast(let text, _): text
        }
    }

    var expectedSelection: String? {
        guard case .editSelection(let text) = self else { return nil }
        return text
    }

    var trailingTarget: String? {
        guard case .reviseLast(_, let suffix) = self else { return nil }
        return suffix
    }

    var preparingMessage: String {
        switch self {
        case .dictate: VoketL10n.tr("coordinator.preview.preparing")
        case .editSelection: VoketL10n.tr("coordinator.preview.preparing_edit")
        case .reviseLast: VoketL10n.tr("coordinator.preview.preparing_revise_last")
        }
    }

    var listeningMessage: String {
        switch self {
        case .dictate: VoketL10n.tr("coordinator.preview.listening")
        case .editSelection: VoketL10n.tr("coordinator.preview.listening_edit")
        case .reviseLast: VoketL10n.tr("coordinator.preview.listening_revise_last")
        }
    }
}

/// Identity never changes during a transport fallback. A keyboard dismissal can
/// revoke permission to insert without cancelling transcription or history.
struct DictationTarget: Sendable {
    let token = UUID()
    let intent: DictationIntent
    let keyboardType: Int?
    let documentID: UUID?
}

/// One immutable request travels from the microphone to completion or retry.
struct DictationRequest: Sendable {
    let target: DictationTarget
    let audio: MappedPCMSnapshot
    let autoSubmit: Bool
    let stoppedAt: ContinuousClock.Instant
    let micStartupMs: Int?

    func save(in vault: FailedDictationVault, reason: String) -> FailedDictationMeta? {
        let intent = target.intent
        return vault.save(
            pcmData: audio.data,
            selectedTextForEdit: intent.source,
            errorSummary: reason,
            isTrailingRevision: intent.trailingTarget != nil,
            expectedTrailingTarget: intent.trailingTarget
        )
    }
}
