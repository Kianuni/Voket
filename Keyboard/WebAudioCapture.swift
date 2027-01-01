import UIKit
import WebKit

/// High-performance microphone audio capture inside an iOS keyboard extension.
///
/// Upgraded from stephancill/ios-keyboard-dictation (MIT License):
/// 1. Uses a real-time `AudioWorkletNode` (128-frame quantum = ~2.67 ms at 48 kHz) loaded via inline Blob URL
///    with anti-aliased low-pass decimation to 16 kHz Int16 PCM and zero-copy `Transferable` ArrayBuffer IPC.
/// 2. Disables VoIP DSP (`echoCancellation / noiseSuppression / autoGainControl: false`) so iOS CoreAudio uses
///    fast `RemoteIO` instead of heavy `VoiceProcessingIO`, pre-compiles `AudioWorklet` in suspended idle mode
///    (0 mic activation), and uses RMS-adaptive post-roll (0 ms in silence, 120 ms mid-speech).
@MainActor
final class WebAudioCapture: NSObject {
    enum EndReason: Equatable {
        case stoppedByUser
        case interrupted(String)
        case failed(String)
    }

    static let sampleRate: Double = Double(WAVEncoder.sampleRate)

    var onReady: (() -> Void)?
    var onStarted: (() -> Void)?
    var onAudio: ((Data, Float) -> Void)?
    var onEnded: ((EndReason) -> Void)?

    private(set) var isReady = false
    private(set) var isCapturing = false
    private var isStopping = false
    private var webView: WKWebView?
    private weak var hostView: UIView?
    private var heartbeat: Timer?
    private var stopFallbackTimer: Timer?

    override init() {
        super.init()
    }

    private func makeWebView() -> WKWebView {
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
        return view
    }

    /// The web view must remain attached in the keyboard's view hierarchy for WebKit audio capture.
    func attach(to view: UIView) {
        hostView = view
        if let existing = webView {
            if existing.superview == nil {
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

    /// Pre-compiles the `AudioWorklet` processor inside a suspended `AudioContext` (never calls `getUserMedia`).
    func prewarmEngine() {
        guard isReady, !isCapturing, !isStopping, let webView else { return }
        webView.evaluateJavaScript("window.prewarmAudioEngine && window.prewarmAudioEngine(); 0", completionHandler: nil)
    }

    /// Releases the idle `WKWebView` under iOS Jetsam memory pressure; lazily re-attached on next appear/tap.
    func releaseForMemoryWarning() {
        guard !isCapturing, !isStopping, let existing = webView else { return }
        heartbeat?.invalidate()
        heartbeat = nil
        stopFallbackTimer?.invalidate()
        stopFallbackTimer = nil
        isReady = false
        existing.stopLoading()
        existing.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
        existing.removeFromSuperview()
        webView = nil
    }

    func start() {
        guard isReady, !isCapturing, let webView else { return }
        isCapturing = true
        isStopping = false
        stopFallbackTimer?.invalidate()
        stopFallbackTimer = nil
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                _ = try? await self?.webView?.evaluateJavaScript("captureHeartbeat()")
            }
        }
        webView.evaluateJavaScript("startCapture(); 0") { [weak self] _, error in
            if let error {
                Task { @MainActor in
                    self?.finish(reason: .failed("启动录音失败：\(error.localizedDescription)"))
                }
            }
        }
    }

    /// Uses RMS-adaptive post-roll (0 ms when already quiet, 120 ms mid-speech) then drains remaining AudioWorklet frames.
    func stop(immediate: Bool = false) {
        guard isCapturing else { return }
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
        stop(immediate: true)
        heartbeat?.invalidate()
        heartbeat = nil
        stopFallbackTimer?.invalidate()
        stopFallbackTimer = nil
        isReady = false
        if let existing = webView {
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
            onReady?()
        case "started":
            onStarted?()
        case "audio":
            guard isCapturing,
                  let base64 = message["data"] as? String,
                  let data = Data(base64Encoded: base64)
            else { return }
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
        isReady = false
        finish(reason: .interrupted("web-process-terminated"))
        webView.loadHTMLString(
            WebAudioCapturePage.makeHTML(sampleRate: WAVEncoder.sampleRate),
            baseURL: URL(string: "https://keyboard-dictation.invalid/")
        )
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
