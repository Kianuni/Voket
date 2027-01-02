import Foundation

/// Owns at most one unused socket. Taking a session transfers its ownership to
/// the recording, so an old expiry timer can never cancel an active socket.
@MainActor
final class RealtimeStandby {
    private struct Entry: Sendable {
        let session: any RealtimeTranscribeSessionProtocol
        let fingerprint: String
        let expiry: Task<Void, Never>
    }

    private let factory: KeyboardDictationCoordinator.RealtimeSessionFactory
    private let maxAge: Double = 75
    private var entry: Entry?

    init(factory: @escaping KeyboardDictationCoordinator.RealtimeSessionFactory) {
        self.factory = factory
    }

    deinit {
        entry?.expiry.cancel()
        entry?.session.cancel()
    }

    func prewarm(settings: VoketSettings, apiKey: String) {
        let fingerprint = StandbyPrewarmPolicy.fingerprint(for: settings, apiKey: apiKey)
        if canReuse(settings.asrProvider, fingerprint: fingerprint, source: nil) { return }

        cancel()
        guard let session = try? factory(settings, apiKey, nil) else { return }
        let expiry = Task { [weak self, maxAge] in
            try? await Task.sleep(for: .seconds(maxAge))
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
        entry = Entry(session: session, fingerprint: fingerprint, expiry: expiry)
    }

    func takeOrCreate(settings: VoketSettings, apiKey: String, sourceText: String?) throws -> (any RealtimeTranscribeSessionProtocol)? {
        let source = sourceText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let entry, canReuse(
            settings.asrProvider,
            fingerprint: StandbyPrewarmPolicy.fingerprint(for: settings, apiKey: apiKey),
            source: source
        ) {
            entry.expiry.cancel()
            self.entry = nil
            return entry.session
        }
        cancel()
        return try factory(settings, apiKey, source.isEmpty ? nil : source)
    }

    func cancel() {
        entry?.expiry.cancel()
        entry?.session.cancel()
        entry = nil
    }

    private func canReuse(_ provider: CloudProviderKind, fingerprint: String, source: String?) -> Bool {
        guard let entry else { return false }
        let age = entry.session.createdAt.duration(to: .now).components
        return StandbyPrewarmPolicy.canReuseStandby(
            provider: provider,
            selectedSourceText: source,
            standbyFingerprint: entry.fingerprint,
            currentFingerprint: fingerprint,
            isSessionUsable: entry.session.isUsableForPrewarm,
            ageSeconds: Double(age.seconds) + Double(age.attoseconds) / 1e18,
            maxAgeSeconds: maxAge
        )
    }
}

extension KeyboardDictationCoordinator {
    public static func defaultRealtimeSessionFactory(
        settings: VoketSettings,
        apiKey: String,
        sourceText: String?
    ) throws -> (any RealtimeTranscribeSessionProtocol)? {
        guard settings.pipelineMode == .realtimeStreaming else { return nil }
        switch settings.asrProvider {
        case .gemini:
            let live = GeminiLiveTranscribeSession()
            let model = settings.asrModel.isEmpty ? ProviderCatalog.geminiLiveModel : settings.asrModel
            try live.start(
                baseURL: settings.asrBaseURL,
                model: model,
                apiKey: apiKey,
                smartMode: settings.enableLiveSmartMode,
                vocabulary: settings.effectiveASRVocabulary,
                languageHint: settings.languageHint,
                sourceText: sourceText
            )
            return live

        case .dashscope:
            let live = DashScopeLiveTranscribeSession()
            let lowerModel = settings.asrModel.lowercased()
            let model = (lowerModel.contains("streaming") || lowerModel.contains("realtime"))
                ? settings.asrModel
                : ProviderCatalog.dashScopeLiveModel
            try live.start(
                baseURL: settings.asrBaseURL,
                model: model,
                apiKey: apiKey,
                smartMode: settings.enableLiveSmartMode,
                vocabulary: settings.effectiveASRVocabulary,
                languageHint: settings.languageHint
            )
            return live

        case .openAICompatible:
            return nil
        }
    }
}
