import UIKit
import WebKit

/// High-performance microphone audio capture inside an iOS keyboard extension.
///
/// Upgraded from stephancill/ios-keyboard-dictation (MIT License):
/// 1. Uses a real-time `AudioWorkletNode` (128-frame quantum = ~2.67 ms at 48 kHz) loaded via inline Blob URL
///    with anti-aliased low-pass decimation to 16 kHz Int16 PCM and zero-copy `Transferable` ArrayBuffer IPC
///    (automatically falls back to `ScriptProcessor(512)` if AudioWorklet is unavailable).
/// 2. Reuses a warm `AudioContext` + pre-registered `AudioWorklet` module across recordings (saving 50-100 ms
///    on subsequent taps) and uses RMS-adaptive post-roll (0 ms when already silent, 120 ms when lifting mid-word).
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
        created.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard-dictation.invalid/"))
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

    private static let page = """
    <!doctype html><html><body><script>
    const targetRate = \(Int(sampleRate));
    const post = message => window.webkit.messageHandlers.capture.postMessage(message);
    const encode = bytes => {
      let binary = '';
      for (let i = 0; i < bytes.length; i += 0x8000) {
        binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
      }
      return btoa(binary);
    };

    const workletSource = `
      class VoketPCMWorklet extends AudioWorkletProcessor {
        constructor() {
          super();
          this.ratio = sampleRate / ${targetRate};
          this.pos = 0;
          this.sum = 0;
          this.count = 0;
          this.prevSample = 0;
          this.chunkSize = 512; // 32 ms @ 16 kHz = crisp low-latency cadence
          this.outBuf = new Int16Array(this.chunkSize);
          this.outIdx = 0;
          this.energyAcc = 0;
          this.energyCount = 0;
          this.flushing = false;
          this.port.onmessage = e => {
            if (e.data === 'flush') {
              this.flushRemaining();
              this.port.postMessage({ type: 'flushed' });
              this.flushing = true;
            }
          };
        }

        flushRemaining() {
          if (this.count > 0) {
            const s = Math.max(-1, Math.min(1, this.sum / this.count));
            this.outBuf[this.outIdx++] = s < 0 ? s * 32768 : s * 32767;
            this.sum = 0;
            this.count = 0;
          }
          if (this.outIdx > 0) {
            const slice = this.outBuf.slice(0, this.outIdx);
            const rms = this.energyCount > 0 ? Math.sqrt(this.energyAcc / this.energyCount) : 0;
            this.port.postMessage({ type: 'pcm', buffer: slice.buffer, rms }, [slice.buffer]);
            this.outIdx = 0;
            this.energyAcc = 0;
            this.energyCount = 0;
          }
        }

        process(inputs) {
          if (this.flushing) return false;
          const input = inputs[0];
          if (!input || !input[0]) return true;
          const ch = input[0];
          for (let i = 0; i < ch.length; i++) {
            // Lightweight 2-tap anti-aliasing smoothing before decimation
            const raw = ch[i];
            const filtered = 0.72 * raw + 0.28 * this.prevSample;
            this.prevSample = raw;

            this.energyAcc += raw * raw;
            this.energyCount += 1;
            this.sum += filtered;
            this.count += 1;
            this.pos += 1;

            if (this.pos >= this.ratio) {
              this.pos -= this.ratio;
              const avg = Math.max(-1, Math.min(1, this.sum / this.count));
              this.outBuf[this.outIdx++] = avg < 0 ? avg * 32768 : avg * 32767;
              this.sum = 0;
              this.count = 0;

              if (this.outIdx >= this.chunkSize) {
                const packet = this.outBuf;
                const rms = this.energyCount > 0 ? Math.sqrt(this.energyAcc / this.energyCount) : 0;
                this.port.postMessage({ type: 'pcm', buffer: packet.buffer, rms }, [packet.buffer]);
                this.outBuf = new Int16Array(this.chunkSize);
                this.outIdx = 0;
                this.energyAcc = 0;
                this.energyCount = 0;
              }
            }
          }
          return true;
        }
      }
      registerProcessor('voket-pcm', VoketPCMWorklet);
    `;

    let lastHeartbeat = performance.now();
    window.captureHeartbeat = () => { lastHeartbeat = performance.now(); };
    let stopImmediateFn = () => {};
    let flushAndStopFn = () => { post({ type: 'flushed' }); };
    window.stopCaptureImmediate = () => stopImmediateFn();
    window.flushAndStopCapture = () => flushAndStopFn();

    // Reuse warm AudioContext + compiled AudioWorklet module across sessions to shave 50-100 ms off startup
    let sharedContext = null;
    let sharedSink = null;
    let workletLoaded = false;

    function resumeWithTimeout(ctx, ms) {
      return Promise.race([
        ctx.resume().then(() => true).catch(() => false),
        new Promise(resolve => setTimeout(() => resolve(false), ms)),
      ]);
    }

    async function ensureWarmAudioContext(preferredRate = 0) {
      if (sharedContext && sharedContext.state !== 'closed' && sharedContext.state !== 'interrupted') {
        const rateMatches = !preferredRate || Math.abs(sharedContext.sampleRate - preferredRate) <= 100;
        if (rateMatches) {
          if (sharedContext.state === 'suspended') {
            const ok = await resumeWithTimeout(sharedContext, 400);
            if (ok && sharedContext.state === 'running') {
              return sharedContext;
            }
          } else if (sharedContext.state === 'running') {
            return sharedContext;
          }
        }
      }
      resetSharedAudioContext();
      try {
        sharedContext = preferredRate > 0
          ? new AudioContext({ latencyHint: 'interactive', sampleRate: preferredRate })
          : new AudioContext({ latencyHint: 'interactive' });
      } catch (_) {
        sharedContext = new AudioContext({ latencyHint: 'interactive' });
      }
      await resumeWithTimeout(sharedContext, 500);
      sharedSink = sharedContext.createGain();
      sharedSink.gain.value = 0;
      sharedSink.connect(sharedContext.destination);
      if (sharedContext.audioWorklet && window.Blob && window.URL) {
        try {
          const blob = new Blob([workletSource], { type: 'application/javascript' });
          const url = URL.createObjectURL(blob);
          await sharedContext.audioWorklet.addModule(url);
          URL.revokeObjectURL(url);
          workletLoaded = true;
        } catch (_) {
          workletLoaded = false;
        }
      }
      return sharedContext;
    }

    function resetSharedAudioContext() {
      const ctx = sharedContext;
      sharedContext = null;
      sharedSink = null;
      workletLoaded = false;
      if (ctx && ctx.state !== 'closed') {
        ctx.close().catch(() => {});
      }
    }

    window.startCapture = async () => {
      let stopping = false, stream, context, source, workletNode, processor, watchdog;
      let postRollTimer = null;
      let recentRMSWindow = [0, 0, 0];
      let recentRMSCursor = 0;
      const pushRMS = v => {
        recentRMSWindow[recentRMSCursor] = v;
        recentRMSCursor = (recentRMSCursor + 1) % recentRMSWindow.length;
      };
      const peakRecentRMS = () => Math.max(recentRMSWindow[0], recentRMSWindow[1], recentRMSWindow[2]);
      const audioSession = navigator.audioSession;
      const previousType = audioSession?.type ?? 'auto';
      const cleanup = (dropContext = false) => {
        if (stopping) return;
        stopping = true;
        clearTimeout(postRollTimer);
        clearInterval(watchdog);
        if (workletNode) { workletNode.port.onmessage = null; workletNode.disconnect(); }
        if (processor) { processor.onaudioprocess = null; processor.disconnect(); }
        source?.disconnect();
        stream?.getTracks().forEach(track => track.stop());
        if (dropContext) {
          resetSharedAudioContext();
        } else if (context && context.state === 'running') {
          context.onstatechange = null;
          context.suspend().catch(() => {});
        }
        try { if (audioSession) audioSession.type = previousType; } catch (_) {}
      };
      const interrupted = reason => { if (!stopping) { cleanup(true); post({ type: 'interrupted', reason }); } };
      stopImmediateFn = () => cleanup(false);
      flushAndStopFn = () => {
        if (stopping) { post({ type: 'flushed' }); return; }
        const beginFlush = () => {
          if (stopping) { post({ type: 'flushed' }); return; }
          if (workletNode) {
            let done = false;
            const finishFlush = () => {
              if (done) return;
              done = true;
              cleanup(false);
              post({ type: 'flushed' });
            };
            setTimeout(finishFlush, 55);
            try {
              workletNode.port.postMessage('flush');
            } catch (_) {
              finishFlush();
            }
            workletNode._onFlushed = finishFlush;
          } else {
            setTimeout(() => { cleanup(false); post({ type: 'flushed' }); }, 25);
          }
        };
        // RMS-adaptive post-roll: 0 ms if the last ~96 ms is already quiet, 120 ms only when releasing mid-speech
        const postRollMs = peakRecentRMS() >= 0.014 ? 120 : 0;
        if (postRollMs > 0) {
          postRollTimer = setTimeout(beginFlush, postRollMs);
        } else {
          beginFlush();
        }
      };

      try {
        try { if (audioSession) audioSession.type = 'play-and-record'; } catch (_) {}
        const [mediaStream, warmCtx] = await Promise.all([
          navigator.mediaDevices.getUserMedia({
            audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true },
          }),
          ensureWarmAudioContext(),
        ]);
        stream = mediaStream;
        context = warmCtx;
        if (stopping) { stream.getTracks().forEach(track => track.stop()); return; }
        const track = stream.getAudioTracks()[0];
        const trackRate = (track && track.getSettings) ? (track.getSettings().sampleRate || 0) : 0;
        if (trackRate > 0 && Math.abs(context.sampleRate - trackRate) > 100) {
          context = await ensureWarmAudioContext(trackRate);
          if (stopping) { stream.getTracks().forEach(t => t.stop()); return; }
        }
        track.onended = () => interrupted('track-ended');

        source = context.createMediaStreamSource(stream);
        const sink = sharedSink;

        let usingWorklet = false;
        if (workletLoaded) {
          try {
            workletNode = new AudioWorkletNode(context, 'voket-pcm');
            workletNode.port.onmessage = ev => {
              const msg = ev.data;
              if (msg.type === 'pcm') {
                pushRMS(msg.rms || 0);
                post({ type: 'audio', data: encode(new Uint8Array(msg.buffer)), rms: msg.rms });
              } else if (msg.type === 'flushed' && workletNode._onFlushed) {
                workletNode._onFlushed();
              }
            };
            source.connect(workletNode);
            workletNode.connect(sink);
            usingWorklet = true;
          } catch (_) {
            usingWorklet = false;
          }
        }

        if (!usingWorklet) {
          processor = context.createScriptProcessor(512, 1, 1);
          processor.connect(sink);
          source.connect(processor);
          const step = context.sampleRate / targetRate;
          let position = 0, sum = 0, count = 0;
          processor.onaudioprocess = event => {
            const input = event.inputBuffer.getChannelData(0);
            const output = new Int16Array(Math.ceil(input.length / step) + 1);
            let written = 0, energy = 0;
            for (const sample of input) {
              energy += sample * sample; sum += sample; count += 1; position += 1;
              if (position >= step) {
                position -= step;
                output[written++] = Math.max(-1, Math.min(1, sum / count)) * 32767;
                sum = 0; count = 0;
              }
            }
            if (written > 0) {
              const rmsVal = Math.sqrt(energy / input.length);
              pushRMS(rmsVal);
              const view = new Uint8Array(output.buffer, 0, written * 2);
              post({ type: 'audio', data: encode(view), rms: rmsVal });
            }
          };
        }

        context.onstatechange = () => { if (!stopping && context.state !== 'running') interrupted('context-' + context.state); };
        if (audioSession) audioSession.onstatechange = () => { if (audioSession.state === 'interrupted') interrupted('audio-session-interrupted'); };
        lastHeartbeat = performance.now();
        watchdog = setInterval(() => { if (performance.now() - lastHeartbeat > 3000) interrupted('native-heartbeat-expired'); }, 500);

        post({ type: 'started', sampleRate: context.sampleRate, worklet: usingWorklet });
      } catch (error) {
        if (stopping) return;
        cleanup(true);
        post({ type: 'failed', reason: error.name + ': ' + error.message });
      }
    };
    post({ type: 'ready' });
    </script></body></html>
    """
}

extension WebAudioCapture: WKUIDelegate, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isReady = false
        finish(reason: .interrupted("web-process-terminated"))
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard-dictation.invalid/"))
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
