import OSLog
import UIKit
import WebKit

private let captureLog = Logger(subsystem: "dev.voket.Voket.Keyboard", category: "capture")

/// High-performance microphone audio capture inside an iOS keyboard extension.
///
/// Upgraded from stephancill/ios-keyboard-dictation (MIT License):
/// 1. Process-wide singleton (`WebAudioCapture.shared`) reuses a single `WKWebView` + `WKWebsiteDataStore.nonPersistent()`
///    across all `UIInputViewController` lifecycles in `VoketKeyboard.appex`, preventing multi-instance `WebContent`
///    and WebKit IPC memory accumulation across app switches while giving 0 ms instant readiness on subsequent opens.
/// 2. Uses a real-time `AudioWorkletNode` (128-frame quantum = ~2.67 ms at 48 kHz) loaded via inline Blob URL
///    with anti-aliased low-pass decimation to 16 kHz Int16 PCM and zero-copy `Transferable` ArrayBuffer IPC.
/// 3. Disables VoIP DSP (`echoCancellation / noiseSuppression / autoGainControl: false`) so iOS CoreAudio uses
///    fast `RemoteIO` instead of heavy `VoiceProcessingIO`, pre-compiles `AudioWorklet` in suspended idle mode
///    (0 mic activation), and uses RMS-adaptive post-roll (0 ms in silence, 120 ms mid-speech).
@MainActor
final class WebAudioCapture: NSObject {
    static let shared = WebAudioCapture()

    enum EndReason: Equatable {
        case stoppedByUser
        case interrupted(String)
        case failed(String)
    }

    static let sampleRate: Double = Double(WAVEncoder.sampleRate)

    var onReady: (() -> Void)?
    var onStarted: ((String?) -> Void)?
    var onAudio: ((Data, Float) -> Void)?
    var onEnded: ((EndReason) -> Void)?

    private(set) var isReady = false
    private(set) var isCapturing = false
    private(set) var activeOwnerID: UUID?
    private(set) var webViewCreationCount = 0

    private var isStopping = false
    private var receivedAudioFrameInSession = false
    private var hasAutoHealedDeadMic = false
    private var pendingAutoHealRestart = false
    private var webView: WKWebView?
    private weak var hostView: UIView?
    private var heartbeat: Timer?
    private var stopFallbackTimer: Timer?
    private var frameWatchdogTimer: Timer?

    override init() {
        super.init()
    }

    private func makeWebView() -> WKWebView {
        webViewCreationCount += 1
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(WeakMessageHandler(self), name: "capture")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view.uiDelegate = self
        view.navigationDelegate = self
        view.alpha = 0.01
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        captureLog.info("created singleton WKWebView #\(self.webViewCreationCount, privacy: .public)")
        return view
    }

    /// Claims ownership for the currently visible `VoketKeyboardViewController` and re-parents the single `WKWebView`.
    func attach(
        to view: UIView,
        ownerID: UUID,
        onReady: @escaping () -> Void,
        onStarted: @escaping (String?) -> Void,
        onAudio: @escaping (Data, Float) -> Void,
        onEnded: @escaping (EndReason) -> Void
    ) {
        if let previousOwner = activeOwnerID, previousOwner != ownerID, isCapturing {
            // Safely stop any dangling capture from an evicted controller before transferring ownership
            stop(immediate: true, ownerID: previousOwner)
        }
        activeOwnerID = ownerID
        self.onReady = onReady
        self.onStarted = onStarted
        self.onAudio = onAudio
        self.onEnded = onEnded
        hostView = view

        if let existing = webView {
            if existing.superview !== view {
                existing.removeFromSuperview()
                view.addSubview(existing)
                view.sendSubviewToBack(existing)
            }
            return
        }
        isReady = false
        let created = makeWebView()
        webView = created
        view.addSubview(created)
        view.sendSubviewToBack(created)
        created.loadHTMLString(
            WebAudioCapturePage.makeHTML(sampleRate: WAVEncoder.sampleRate),
            baseURL: URL(string: "https://keyboard-dictation.invalid/")
        )
    }

    /// Detaches callbacks and removes the singleton `WKWebView` from the disappearing controller's view
    /// so evicted `UIInputViewController` instances can deallocate immediately while keeping the warm engine reusable.
    func releaseOwnership(ownerID: UUID) {
        guard activeOwnerID == ownerID else { return }
        if isCapturing {
            stop(immediate: true, ownerID: ownerID)
        }
        onReady = nil
        onStarted = nil
        onAudio = nil
        onEnded = nil
        activeOwnerID = nil
        if let existing = webView, existing.superview === hostView {
            existing.removeFromSuperview()
        }
        hostView = nil
    }

    /// Pre-compiles the `AudioWorklet` processor inside a suspended `AudioContext` (never calls `getUserMedia`).
    func prewarmEngine(ownerID: UUID) {
        guard activeOwnerID == ownerID, isReady, !isCapturing, !isStopping, let webView else { return }
        webView.evaluateJavaScript("window.prewarmAudioEngine && window.prewarmAudioEngine(); 0", completionHandler: nil)
    }

    /// Releases the idle `WKWebView` under iOS Jetsam memory pressure; lazily re-attached on next appear/tap.
    func releaseForMemoryWarning() {
        guard !isCapturing, !isStopping, let existing = webView else { return }
        heartbeat?.invalidate()
        heartbeat = nil
        stopFallbackTimer?.invalidate()
        stopFallbackTimer = nil
        frameWatchdogTimer?.invalidate()
        frameWatchdogTimer = nil
        pendingAutoHealRestart = false
        isReady = false
        existing.evaluateJavaScript("window.releaseIdleAudioEngine && window.releaseIdleAudioEngine(); 0", completionHandler: nil)
        existing.stopLoading()
        existing.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
        existing.removeFromSuperview()
        webView = nil
        captureLog.info("released idle WKWebView for memory watchdog/warning")
    }

    func start(ownerID: UUID) {
        guard activeOwnerID == ownerID, isReady, !isCapturing, let webView else { return }
        isCapturing = true
        isStopping = false
        receivedAudioFrameInSession = false
        hasAutoHealedDeadMic = false
        pendingAutoHealRestart = false
        stopFallbackTimer?.invalidate()
        stopFallbackTimer = nil
        frameWatchdogTimer?.invalidate()
        frameWatchdogTimer = nil
        beginJSStart(on: webView)
    }

    private func beginJSStart(on webView: WKWebView) {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                _ = try? await self?.webView?.evaluateJavaScript("captureHeartbeat()")
            }
        }
        webView.evaluateJavaScript("startCapture(); 0") { [weak self] _, error in
            if let error {
                Task { @MainActor in
                    self?.finish(reason: .failed(VoketL10n.tr("capture.error.start_failed", error.localizedDescription)))
                }
            }
        }
    }

    /// Guards against iOS WebKit resolving `getUserMedia` into a wedged `AudioContext` that delivers 0 frames.
    /// Automatically recreates the WebView once before failing fast so the user never speaks into a dead mic.
    private func armDeadMicFrameWatchdog() {
        frameWatchdogTimer?.invalidate()
        frameWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.handleDeadMicWatchdogTimeout()
            }
        }
    }

    private func handleDeadMicWatchdogTimeout() {
        frameWatchdogTimer = nil
        guard isCapturing, !isStopping, !receivedAudioFrameInSession else { return }
        if !hasAutoHealedDeadMic, let hostView {
            hasAutoHealedDeadMic = true
            pendingAutoHealRestart = true
            captureLog.warning("no audio frames within 1.2s after started; recreating WKWebView once")
            destroyCurrentWebView()
            let created = makeWebView()
            webView = created
            hostView.addSubview(created)
            hostView.sendSubviewToBack(created)
            created.loadHTMLString(
                WebAudioCapturePage.makeHTML(sampleRate: WAVEncoder.sampleRate),
                baseURL: URL(string: "https://keyboard-dictation.invalid/")
            )
            return
        }
        finish(reason: .failed(VoketL10n.tr("capture.error.no_audio_frames")))
    }

    private func destroyCurrentWebView() {
        heartbeat?.invalidate()
        heartbeat = nil
        frameWatchdogTimer?.invalidate()
        frameWatchdogTimer = nil
        isReady = false
        if let existing = webView {
            existing.evaluateJavaScript("stopCaptureImmediate && stopCaptureImmediate(); 0", completionHandler: nil)
            existing.stopLoading()
            existing.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
            existing.removeFromSuperview()
            webView = nil
        }
    }

    /// Uses RMS-adaptive post-roll (0 ms when already quiet, 120 ms mid-speech) then drains remaining AudioWorklet frames.
    func stop(immediate: Bool = false, ownerID: UUID) {
        guard activeOwnerID == ownerID, isCapturing else { return }
        if immediate {
            webView?.evaluateJavaScript("stopCaptureImmediate(); 0")
            finish(reason: .stoppedByUser)
            return
        }
        guard !isStopping else { return }
        isStopping = true
        webView?.evaluateJavaScript("flushAndStopCapture(); 0")
        stopFallbackTimer?.invalidate()
        stopFallbackTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.finish(reason: .stoppedByUser)
            }
        }
    }

    func tearDown() {
        if let owner = activeOwnerID {
            stop(immediate: true, ownerID: owner)
        }
        heartbeat?.invalidate()
        heartbeat = nil
        stopFallbackTimer?.invalidate()
        stopFallbackTimer = nil
        frameWatchdogTimer?.invalidate()
        frameWatchdogTimer = nil
        pendingAutoHealRestart = false
        isReady = false
        onReady = nil
        onStarted = nil
        onAudio = nil
        onEnded = nil
        activeOwnerID = nil
        if let existing = webView {
            existing.evaluateJavaScript("window.releaseIdleAudioEngine && window.releaseIdleAudioEngine(); 0", completionHandler: nil)
            existing.stopLoading()
            existing.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
            existing.removeFromSuperview()
            webView = nil
        }
    }

    private func finish(reason: EndReason) {
        heartbeat?.invalidate()
        heartbeat = nil
        stopFallbackTimer?.invalidate()
        stopFallbackTimer = nil
        frameWatchdogTimer?.invalidate()
        frameWatchdogTimer = nil
        pendingAutoHealRestart = false
        isStopping = false
        guard isCapturing else { return }
        isCapturing = false
        onEnded?(reason)
    }

    fileprivate func handle(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String else { return }
        switch type {
        case "ready":
            isReady = true
            if pendingAutoHealRestart, isCapturing, let webView {
                pendingAutoHealRestart = false
                beginJSStart(on: webView)
            } else {
                onReady?()
            }
        case "started":
            let micLabel = (message["micLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            armDeadMicFrameWatchdog()
            onStarted?(micLabel?.isEmpty == false ? micLabel : nil)
        case "audio":
            guard isCapturing,
                  let base64 = message["data"] as? String,
                  let data = Data(base64Encoded: base64)
            else { return }
            if !data.isEmpty && !receivedAudioFrameInSession {
                receivedAudioFrameInSession = true
                frameWatchdogTimer?.invalidate()
                frameWatchdogTimer = nil
            }
            let rms = (message["rms"] as? NSNumber)?.floatValue ?? 0
            onAudio?(data, rms)
        case "flushed":
            finish(reason: .stoppedByUser)
        case "interrupted":
            let detail = message["reason"] as? String ?? "unknown"
            finish(reason: .interrupted(detail))
        case "failed":
            let detail = message["reason"] as? String ?? "unknown"
            finish(reason: .failed(detail))
        default:
            break
        }
    }
}

extension WebAudioCapture: WKUIDelegate, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone && origin.host == "keyboard-dictation.invalid" ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        isReady = false
        if isCapturing || pendingAutoHealRestart {
            finish(reason: .interrupted("web-process-terminated"))
        }
        // Never auto-reload an idle WKWebView after Jetsam termination:
        // unbounded respawn loops under keyboard memory pressure can freeze the extension.
        destroyCurrentWebView()
    }
}

/// Breaks the retain cycle between `WKUserContentController` and `WebAudioCapture`.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebAudioCapture?
    init(_ target: WebAudioCapture) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { target?.handle(message.body) }
    }
}
