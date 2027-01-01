import AVFoundation
import Observation
import UIKit

@MainActor
@Observable
final class SettingsViewModel {
    let store: VoketConfigStore
    let historyStore: DictationHistoryStore
    private let client: CloudDictationClient

    var settings: VoketSettings
    var asrAPIKey: String = ""
    var cleanupAPIKey: String = ""

    var isEditingAPIKey = false
    var revealAPIKey = false
    var showAdvancedOptions = false

    var micPermission = AVAudioApplication.shared.recordPermission
    var testInputText = ""

    var isTestingConnection = false
    var connectionResultMessage = ""
    var connectionResultIsError = false

    var history: [DictationHistoryEntry] = []
    var historyTotals: CumulativeUsageTotals = .zero

    init(
        store: VoketConfigStore = .shared,
        historyStore: DictationHistoryStore = .shared,
        client: CloudDictationClient = CloudDictationClient()
    ) {
        self.store = store
        self.historyStore = historyStore
        self.client = client
        self.settings = store.loadSettings()
    }

    var activeVendorTab: VendorTab {
        ProviderCatalog.activeVendorTab(for: settings)
    }

    var currentCompatibleHost: CompatibleHostPreset {
        ProviderCatalog.compatibleHost(for: settings.asrBaseURL)
    }

    var hasAPIKey: Bool {
        !asrAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isReadyToDictate: Bool {
        micPermission == .granted && settings.hasValidASREndpoint && hasAPIKey
    }

    var keyPlaceholder: String {
        ProviderCatalog.keyPlaceholder(for: activeVendorTab)
    }

    func keyPortalURL(for tab: VendorTab) -> URL? {
        ProviderCatalog.keyPortalURL(for: tab, compatibleHost: currentCompatibleHost)
    }

    func availableModes(for tab: VendorTab) -> [PipelineMode] {
        ProviderCatalog.availableModes(for: tab, compatibleHost: currentCompatibleHost)
    }

    func hasSavedKey(for tab: VendorTab) -> Bool {
        switch tab {
        case .gemini:
            return !store.apiKey(for: .gemini, baseURL: "https://generativelanguage.googleapis.com").isEmpty
        case .dashscope:
            return !store.apiKey(for: .dashscope, baseURL: "https://dashscope.aliyuncs.com").isEmpty
        case .siliconFlow:
            return !store.apiKey(for: .openAICompatible, baseURL: "https://api.siliconflow.cn/v1").isEmpty
        case .otherCompatible:
            var candidates = [
                "https://api.groq.com/openai/v1",
                "https://api.mistral.ai/v1",
                "https://api.openai.com/v1",
            ]
            if CloudProviderKind.normalizedHostPort(from: settings.asrBaseURL) != nil {
                candidates.append(settings.asrBaseURL)
            }
            return candidates.contains { !store.apiKey(for: .openAICompatible, baseURL: $0).isEmpty }
        }
    }

    func maskedKeyPreview(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 10 else { return "••••" }
        return "\(trimmed.prefix(4))••••\(trimmed.suffix(4))"
    }

    func reloadFromStore() {
        settings = store.loadSettings()
        syncLoadedKeys(provider: settings.asrProvider, baseURL: settings.asrBaseURL)
        micPermission = AVAudioApplication.shared.recordPermission
        history = historyStore.loadEntries()
        historyTotals = historyStore.loadTotals()
        // Proactively purge any expired cached failed recording when the host app opens
        _ = FailedDictationVault.shared.peekValidMeta()
    }

    func persistSettings() {
        store.saveSettings(settings)
    }

    func syncLoadedKeys(provider: CloudProviderKind, baseURL: String) {
        let loaded = store.apiKey(for: provider, baseURL: baseURL)
        asrAPIKey = loaded
        isEditingAPIKey = loaded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        syncCleanupKey()
    }

    func syncCleanupKey() {
        let baseURL = settings.effectiveCleanupBaseURL
        let override = store.cleanupOverrideAPIKey(for: settings.cleanupProvider, baseURL: baseURL)
        cleanupAPIKey = override.isEmpty
            ? store.apiKey(for: settings.cleanupProvider, baseURL: baseURL)
            : override
    }

    func saveASRAPIKey(_ raw: String) {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        store.setAPIKey(clean, for: settings.asrProvider, baseURL: settings.asrBaseURL)
    }

    func clearCurrentAPIKey() {
        asrAPIKey = ""
        store.setAPIKey("", for: settings.asrProvider, baseURL: settings.asrBaseURL)
        connectionResultMessage = ""
    }

    func saveCleanupOverrideAPIKey(_ raw: String) {
        store.setCleanupOverrideAPIKey(
            raw.trimmingCharacters(in: .whitespacesAndNewlines),
            for: settings.cleanupProvider,
            baseURL: settings.effectiveCleanupBaseURL
        )
    }

    func selectVendorTab(_ tab: VendorTab) {
        guard tab != activeVendorTab else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connectionResultMessage = ""
        ProviderCatalog.applyVendorTab(tab, to: &settings)
        syncLoadedKeys(provider: settings.asrProvider, baseURL: settings.asrBaseURL)
    }

    func applyCompatibleHost(_ host: CompatibleHostPreset) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connectionResultMessage = ""
        ProviderCatalog.applyCompatibleHost(host, to: &settings)
        syncLoadedKeys(provider: settings.asrProvider, baseURL: settings.asrBaseURL)
    }

    func selectDashScopeBaseURL(_ url: String) {
        settings.asrBaseURL = url
        if settings.shareProviderForCleanup {
            settings.cleanupBaseURL = url
        }
        connectionResultMessage = ""
    }

    func switchPipelineMode(_ newMode: PipelineMode, within tab: VendorTab) {
        connectionResultMessage = ""
        ProviderCatalog.applyPipelineMode(newMode, within: tab, to: &settings)
    }

    func requestMicPermission() {
        AVAudioApplication.requestRecordPermission { [weak self] _ in
            Task { @MainActor in
                self?.micPermission = AVAudioApplication.shared.recordPermission
            }
        }
    }

    func runConnectivityTest() {
        isTestingConnection = true
        connectionResultMessage = ""
        connectionResultIsError = false
        let currentSettings = settings
        let keys = store.resolvedAPIKeys(for: currentSettings)

        Task { [weak self] in
            guard let self else { return }
            let start = ContinuousClock.now
            do {
                let message = try await self.client.testConnectivity(settings: currentSettings, keys: keys)
                let elapsed = start.duration(to: .now)
                let sec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                self.isTestingConnection = false
                self.connectionResultIsError = false
                self.isEditingAPIKey = false
                self.connectionResultMessage = String(format: "%@ (%.2fs)", message, sec)
            } catch {
                self.isTestingConnection = false
                self.connectionResultIsError = true
                self.connectionResultMessage = error.localizedDescription
            }
        }
    }
}
