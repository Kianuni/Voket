import Foundation
import XCTest

/// One isolated set of settings, credentials, recordings and HTTP routes per test.
/// Install `defer { fixture.cleanUp() }` immediately after creation.
final class DictationFixture {
    let store: VoketConfigStore
    let history: DictationHistoryStore
    let vault: FailedDictationVault
    let client: CloudDictationClient
    let pipeline: CloudDictationPipeline

    private enum FixtureError: Error { case isolatedKeychainUnavailable }

    private let id: String
    private let defaults: UserDefaults
    private let directory: URL
    private let keychain: SharedKeychain
    private var keySlots = Set<String>()
    private let session: URLSession

    init() throws {
        let id = "dev.voket.tests." + UUID().uuidString
        self.id = id
        defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        keychain = SharedKeychain(service: id, accessGroup: nil)
        store = VoketConfigStore(defaults: defaults, keychain: keychain)
        history = DictationHistoryStore(defaults: defaults)
        vault = FailedDictationVault(directoryURL: directory)
        session = MockCloudURLProtocol.makeSession(id: id)
        client = CloudDictationClient(session: session)
        pipeline = CloudDictationPipeline(client: client, historyStore: history)
    }

    func cleanUp() {
        session.invalidateAndCancel()
        MockCloudURLProtocol.setHandler(nil, for: id)
        for slot in keySlots { keychain.delete(account: slot) }
        defaults.removePersistentDomain(forName: id)
        try? FileManager.default.removeItem(at: directory)
    }

    func configure(_ settings: VoketSettings) throws {
        store.saveSettings(settings)
        let slot = settings.asrProvider.keychainAccount(forBaseURL: settings.asrBaseURL)
        keySlots.insert(slot)
        let key = "fixture-only"
        store.setAPIKey(key, for: settings.asrProvider, baseURL: settings.asrBaseURL)
        guard store.resolvedAPIKeys(for: settings).asrKey == key else {
            throw FixtureError.isolatedKeychainUnavailable
        }
    }

    @MainActor
    func makeCoordinator(
        realtimeSessionFactory: @escaping KeyboardDictationCoordinator.RealtimeSessionFactory = { _, _, _ in nil }
    ) -> KeyboardDictationCoordinator {
        KeyboardDictationCoordinator(
            configStore: store,
            historyStore: history,
            failedVault: vault,
            pipeline: pipeline,
            realtimeSessionFactory: realtimeSessionFactory
        )
    }

    func stub(_ handler: @escaping MockCloudURLProtocol.Handler) {
        MockCloudURLProtocol.setHandler(handler, for: id)
    }

    func respond(asr: String, cleanup: String) {
        stub { request in
            let url = try XCTUnwrap(request.url)
            let data = url.path.hasSuffix("/audio/transcriptions") ? Data(asr.utf8) : Data(cleanup.utf8)
            return try request.mockSuccess(data)
        }
    }
}

/// Drives a keyboard with isolated endpoints. Real streaming parsers can be injected without a socket.
@MainActor
func withFixture(
    preset: ProviderPreset, live: (any RealtimeTranscribeSessionProtocol)? = nil,
    run: @MainActor (KeyboardDictationCoordinator, MockRealtimeSession, DictationFixture) async throws -> Void
) async throws {
    let fixture = try DictationFixture()
    defer { fixture.cleanUp() }
    var settings = VoketSettings.defaultSettings()
    settings.applyPreset(preset)
    settings.asrBaseURL = "https://a.invalid/v1"
    settings.cleanupBaseURL = settings.asrBaseURL
    try fixture.configure(settings)

    let socket = MockRealtimeSession()
    let coordinator = fixture.makeCoordinator { settings, _, _ in
        settings.pipelineMode == .realtimeStreaming ? (live ?? socket) : nil
    }
    coordinator.insertionContextProvider = { (true, false, 0) }
    coordinator.textContextProvider = { ("", TextContextFormatter.returnKeySendRawValue) }
    _ = coordinator.markCaptureReady()
    try await run(coordinator, socket, fixture)
}

@MainActor
func submit(
    _ coordinator: KeyboardDictationCoordinator,
    selection: String? = nil,
    send: Bool = false,
    disappearBeforeResult: Bool = false,
    keyboardType: Int = 0,
    pcm: Data = Data(repeating: 10, count: 32_000)
) async throws -> CoordinatorCompletionEffect {
    let completion = CompletionRecorder(coordinator)
    try coordinator.prepareToStartRecording(selectedText: selection, targetKeyboardTypeRawValue: keyboardType)
    coordinator.noteCaptureStarted()
    coordinator.appendCapturedAudio(pcm, rms: 0.1)
    coordinator.autoSubmitReturnOnCompletion = send
    coordinator.noteStopInitiated()
    coordinator.handleCaptureEnded(.stoppedByUser)
    if disappearBeforeResult {
        // Invalidate while the live task is pending. Reopen before the HTTP response.
        coordinator.handleViewWillDisappear(isCapturing: false)
        XCTAssertNil(coordinator.activeDictationToken)
        _ = coordinator.reloadActiveSettings()
    }
    return try await completion.next()
}

/// Wait for a submitted recording to finish and fail promptly if it produced no output.
@MainActor
final class CompletionRecorder {
    private let coordinator: KeyboardDictationCoordinator
    private var pending: [CoordinatorCompletionEffect] = []

    init(_ coordinator: KeyboardDictationCoordinator) {
        self.coordinator = coordinator
        coordinator.onCompletion = { [weak self] effect in self?.pending.append(effect) }
    }

    func next(file: StaticString = #filePath, line: UInt = #line) async throws -> CoordinatorCompletionEffect {
        await coordinator.processingTask?.value
        let effect = try XCTUnwrap(pending.first, "No dictation completion", file: file, line: line)
        pending.removeFirst()
        return effect
    }
}

func audiblePCMData(sampleCount: Int = 8_000, amplitude: Int16 = 2400) -> Data {
    var pcm = Data(count: sampleCount * MemoryLayout<Int16>.size)
    pcm.withUnsafeMutableBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for i in samples.indices { samples[i] = amplitude.littleEndian }
    }
    return pcm
}
