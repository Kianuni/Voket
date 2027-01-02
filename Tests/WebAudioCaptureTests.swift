import Foundation
import WebKit
import XCTest

final class WebAudioCaptureTests: XCTestCase {
    @MainActor
    func testRealWKWebViewAudioWorkletDSPAntiAliasingAndFlush() async throws {
        final class ReadyProbe: NSObject, WKScriptMessageHandler {
            var onReady: (() -> Void)?
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                if let body = message.body as? [String: Any], (body["type"] as? String) == "ready" {
                    onReady?()
                    onReady = nil
                }
            }
        }

        let probe = ReadyProbe()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(probe, name: "capture")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 8, height: 8), configuration: config)
        defer {
            config.userContentController.removeScriptMessageHandler(forName: "capture")
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            probe.onReady = { cont.resume() }
            webView.loadHTMLString(
                WebAudioCapturePage.makeHTML(sampleRate: 16_000),
                baseURL: URL(string: "https://keyboard-dictation.invalid/")
            )
        }

        // Execute the ACTUAL `VoketPCMWorklet` inside WebKit's real AudioWorklet engine via OfflineAudioContext
        // across both 48 kHz (iPhone built-in mic) and 24 kHz (Bluetooth headset), including mid-chunk `flush` tail recovery!
        let jsHarness = """
        async function runHarness(inputRate, totalFrames) {
          const offline = new OfflineAudioContext(1, totalFrames + 256, inputRate);
          const blob = new Blob([window.__voketWorkletSource], { type: 'application/javascript' });
          const url = URL.createObjectURL(blob);
          await offline.audioWorklet.addModule(url);
          URL.revokeObjectURL(url);

          const audioBuf = offline.createBuffer(1, totalFrames, inputRate);
          const ch = audioBuf.getChannelData(0);
          for (let i = 0; i < totalFrames; i++) {
            ch[i] = 0.5 * Math.sin(2.0 * Math.PI * 440.0 * i / inputRate);
          }

          const src = offline.createBufferSource();
          src.buffer = audioBuf;
          const worklet = new AudioWorkletNode(offline, 'voket-pcm');

          let totalSamples = 0;
          let maxAbs = 0;
          let rmsSum = 0;
          let rmsPackets = 0;
          let sawFlushed = false;
          let flushResolve = null;
          const flushedPromise = new Promise(r => { flushResolve = r; });

          worklet.port.onmessage = ev => {
            const msg = ev.data;
            if (msg.type === 'pcm') {
              const arr = new Int16Array(msg.buffer);
              totalSamples += arr.length;
              for (let i = 0; i < arr.length; i++) {
                const a = Math.abs(arr[i]);
                if (a > maxAbs) maxAbs = a;
              }
              if (arr.length >= 256) {
                rmsSum += msg.rms;
                rmsPackets += 1;
              }
            } else if (msg.type === 'flushed') {
              sawFlushed = true;
              flushResolve();
            }
          };

          src.connect(worklet);
          worklet.connect(offline.destination);
          src.start(0);

          const suspendTime = totalFrames / inputRate;
          offline.suspend(suspendTime).then(async () => {
            worklet.port.postMessage('flush');
            await Promise.race([flushedPromise, new Promise(r => setTimeout(r, 400))]);
            offline.resume();
          });

          await offline.startRendering();
          return {
            totalSamples,
            maxAbs,
            meanRms: rmsPackets > 0 ? (rmsSum / rmsPackets) : 0,
            sawFlushed,
          };
        }

        // 15,000 frames @ 48 kHz -> 5,000 samples @ 16 kHz = 9 * 512 + 392 tail samples (proves flushRemaining() recovers sub-512 tail!)
        const r48 = await runHarness(48000, 15000);
        // 12,000 frames @ 24 kHz -> 8,000 samples @ 16 kHz = 15 * 512 + 320 tail samples (proves Bluetooth non-integer 1.5x ratio!)
        const r24 = await runHarness(24000, 12000);

        return {
          samples48: r48.totalSamples,
          maxAbs48: r48.maxAbs,
          meanRms48: r48.meanRms,
          flushed48: r48.sawFlushed,
          samples24: r24.totalSamples,
          flushed24: r24.sawFlushed,
          quietPostRoll: window.__voketComputeAdaptivePostRollMs([0.002, 0.005, 0.001]),
          speechPostRoll: window.__voketComputeAdaptivePostRollMs([0.004, 0.038, 0.009]),
        };
        """

        let rawResult = try await webView.callAsyncJavaScript(
            jsHarness,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let dict = try XCTUnwrap(rawResult as? [String: Any])

        let samples48 = try XCTUnwrap((dict["samples48"] as? NSNumber)?.intValue)
        let maxAbs48 = try XCTUnwrap((dict["maxAbs48"] as? NSNumber)?.intValue)
        let meanRms48 = try XCTUnwrap((dict["meanRms48"] as? NSNumber)?.doubleValue)
        let flushed48 = try XCTUnwrap((dict["flushed48"] as? NSNumber)?.boolValue)
        let samples24 = try XCTUnwrap((dict["samples24"] as? NSNumber)?.intValue)
        let flushed24 = try XCTUnwrap((dict["flushed24"] as? NSNumber)?.boolValue)
        let quietPostRoll = try XCTUnwrap((dict["quietPostRoll"] as? NSNumber)?.intValue)
        let speechPostRoll = try XCTUnwrap((dict["speechPostRoll"] as? NSNumber)?.intValue)

        XCTAssertTrue(flushed48)
        XCTAssertTrue(flushed24)
        // OfflineAudioContext.suspend() aligns to 128-frame render quanta:
        // - ceil(15,000 / 128) * 128 = 15,104 frames @ 48 kHz -> 15,104 / 3 = 5,034.67 -> 5,035 samples (vs 4,608 without flushRemaining!)
        // - ceil(12,000 / 128) * 128 = 12,032 frames @ 24 kHz -> 12,032 / 1.5 = 8,021.33 -> 8,021 samples (vs 7,680 without flushRemaining!)
        XCTAssertEqual(samples48, 5_035, accuracy: 2)
        XCTAssertEqual(samples24, 8_021, accuracy: 2)
        XCTAssertTrue((13_500...16_600).contains(maxAbs48), "Unexpected 440Hz sine peak \(maxAbs48)")
        XCTAssertEqual(meanRms48, 0.3535, accuracy: 0.04)
        XCTAssertEqual(quietPostRoll, 0)
        XCTAssertEqual(speechPostRoll, 120)
    }

    @MainActor
    func testLateGetUserMediaAfterAudioContextFailureAndCleanLiveFinishControls() async throws {
        // 1. Late getUserMedia resolving AFTER AudioContext already rejected must still stop acquired tracks
        let html = WebAudioCapturePage.makeHTML()
        let start = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>")).lowerBound
        let program = """
        let stops = 0, requests = 0;
        const signals = [];
        const window = { webkit: { messageHandlers: { capture: {
          postMessage: msg => signals.push(msg.type)
        } } } };
        const navigator = { mediaDevices: {
          getUserMedia() {
            requests += 1;
            return new Promise(resolve => setTimeout(() => {
              resolve({ getTracks: () => [{ stop: () => { stops += 1; } }] });
            }, 30));
          }
        } };
        class AudioContext { constructor() { throw new Error('audio unavailable'); } }
        \(html[start..<end])
        await window.startCapture();
        await new Promise(resolve => setTimeout(resolve, 60));
        return [requests, signals.includes('failed') ? 1 : 0, stops];
        """
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: cfg)
        let rawCounters = try await webView.callAsyncJavaScript(program, arguments: [:], in: nil, contentWorld: .page)
        let counters = try XCTUnwrap(rawCounters as? [Int])
        XCTAssertEqual(counters, [1, 1, 1], "Late getUserMedia resolution must still stop its track after failure")

        // 2. Clean server finish positive controls on real Gemini & DashScope parsers
        let gemini = GeminiLiveTranscribeSession()
        gemini.handleIncomingData(Data(#"{"setupComplete":{}}"#.utf8))
        gemini.handleIncomingData(Data(#"{"serverContent":{"inputTranscription":{"text":"干净定稿"},"turnComplete":true}}"#.utf8))
        let geminiRes = try await gemini.finishAudioAndAwaitFinal(timeoutSeconds: 0.5)
        XCTAssertEqual(geminiRes.finalText, "干净定稿")

        let dash = DashScopeLiveTranscribeSession()
        dash.handleIncomingData(Data(#"{"header":{"event":"task-started"}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"百炼整句。","sentence_end":true}}}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"task-finished"}}"#.utf8))
        let dashRes = try await dash.finishAudioAndAwaitFinal(timeoutSeconds: 0.5)
        XCTAssertEqual(dashRes.finalText, "百炼整句。")
    }

    @MainActor
    func testFailedAudioContextStopsAcquiredTrack() async throws {
        let html = WebAudioCapturePage.makeHTML()
        let start = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>")).lowerBound
        // Shadow both resources before loading the production script. No hardware is used.
        let program = """
        let stops = 0, requests = 0;
        const signals = [];
        const window = { webkit: { messageHandlers: { capture: {
          postMessage: msg => signals.push(msg.type)
        } } } };
        const navigator = { mediaDevices: {
          async getUserMedia() {
            requests += 1;
            return { getTracks: () => [{ stop: () => { stops += 1; } }] };
          }
        } };
        class AudioContext { constructor() { throw new Error('audio unavailable'); } }
        \(html[start..<end])
        await window.startCapture();
        await new Promise(resolve => setTimeout(resolve, 10));
        return [requests, signals.includes('failed') ? 1 : 0, stops];
        """
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: cfg)
        let result = try await webView.callAsyncJavaScript(program, arguments: [:], in: nil, contentWorld: .page)
        let counters = try XCTUnwrap(result as? [Int])
        XCTAssertEqual(counters[1], 1, "Expected a capture failure")
        XCTAssertEqual(counters[2], counters[0], "Stop every acquired stream on failure")
    }

    @MainActor
    func testBluetoothExternalMicPreferenceRoutingInWebKit() async throws {
        let html = WebAudioCapturePage.makeHTML()
        let start = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>")).lowerBound
        // Simulate pre-permission empty labels, built-in mic acquired initially, then post-grant AirPods discovered -> exact switch!
        let program = """
        let granted = false;
        let builtInStopped = 0;
        let switchedExactId = '';
        let startedLabel = '';
        const window = { webkit: { messageHandlers: { capture: {
          postMessage: msg => { if (msg.type === 'started') startedLabel = msg.micLabel || ''; }
        } } } };
        const navigator = { mediaDevices: {
          async enumerateDevices() {
            if (!granted) return [{ kind: 'audioinput', deviceId: '', label: '' }];
            return [
              { kind: 'audioinput', deviceId: 'builtin-1', label: 'iPhone Microphone' },
              { kind: 'audioinput', deviceId: 'airpods-2', label: 'An’s AirPods Pro' },
            ];
          },
          async getUserMedia(constraints) {
            granted = true;
            if (constraints.audio && constraints.audio.deviceId && constraints.audio.deviceId.exact) {
              switchedExactId = constraints.audio.deviceId.exact;
              const t = { label: 'An’s AirPods Pro', stop() {}, getSettings: () => ({ sampleRate: 24000 }) };
              return { getAudioTracks: () => [t], getTracks: () => [t] };
            }
            const t = { label: 'iPhone Microphone', stop() { builtInStopped += 1; }, getSettings: () => ({ sampleRate: 48000 }) };
            return { getAudioTracks: () => [t], getTracks: () => [t] };
          }
        } };
        class AudioContext {
          constructor() { this.sampleRate = 24000; this.state = 'running'; }
          createGain() { return { gain: { value: 0 }, connect() {} }; }
          createMediaStreamSource() { return { connect() {}, disconnect() {} }; }
          createScriptProcessor() { return { connect() {}, disconnect() {} }; }
          suspend() { return Promise.resolve(); }
          resume() { return Promise.resolve(); }
          close() { return Promise.resolve(); }
        }
        \(html[start..<end])
        await window.startCapture();
        window.stopCaptureImmediate();
        return { builtInStopped, switchedExactId, startedLabel };
        """
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: cfg)
        let raw = try await webView.callAsyncJavaScript(program, arguments: [:], in: nil, contentWorld: .page)
        let dict = try XCTUnwrap(raw as? [String: Any])
        XCTAssertEqual((dict["builtInStopped"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(dict["switchedExactId"] as? String, "airpods-2")
        XCTAssertEqual(dict["startedLabel"] as? String, "An’s AirPods Pro")
    }
}

final class Voket132CaptureReviewTests: XCTestCase {
    @MainActor
    func testCancelDuringDeviceEnumeration() async throws {
        let html = WebAudioCapturePage.makeHTML()
        let start = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>")).lowerBound
        let program = """
        let enumerations = 0, stopCount = 0, afterCancel = 0, started = 0;
        let cancelled = false, liveAtCancel = -1, open = 0;
        const window = { webkit: { messageHandlers: { capture: {
          postMessage: m => { if (m.type === 'started' || m.type === 'audio') started++; }
        } } } };
        const navigator = { mediaDevices: {
          async enumerateDevices() {
            enumerations++;
            if (enumerations === cancelAt) {
              await Promise.resolve();
              cancelled = true;
              window.stopCaptureImmediate();
              liveAtCancel = open;
            }
            return enumerations === 1 ? [] : [{ kind:'audioinput', deviceId:'bt', label:'AirPods Pro' }];
          },
          async getUserMedia(options) {
            if (cancelled) afterCancel++;
            open++;
            let ended = false;
            const t = {label: options.audio.deviceId ? 'AirPods Pro' : 'iPhone Microphone',
                       stop() { if (!ended) { open--; stopCount++; ended = true; } },
                       getSettings: () => ({sampleRate:24000})};
            return {getAudioTracks: () => [t], getTracks: () => [t]};
          }
        }};
        class AudioContext {
          constructor() { this.sampleRate = 24000; this.state = 'running'; }
          createGain() { return { gain: {value:0}, connect(){} }; }
          createMediaStreamSource() { return {connect(){}, disconnect(){}}; }
          createScriptProcessor() { return {connect(){}, disconnect(){}}; }
          suspend() { return Promise.resolve(); }
          resume() { return Promise.resolve(); }
          close() { return Promise.resolve(); }
        }
        \(html[start..<end])
        await window.startCapture();
        return [afterCancel, liveAtCancel, open, started, stopCount];
        """
        for stage in 1...2 {
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: .zero, configuration: cfg)
            let raw = try await web.callAsyncJavaScript(program, arguments: ["cancelAt": stage], in: nil, contentWorld: .page)
            let counts = try XCTUnwrap(raw as? [Int])
            print("ENUM_CANCEL stage=\(stage) counts=\(counts)")
            XCTAssertEqual(counts[0], 0, "No new capture requests after cancellation at stage \(stage)")
            XCTAssertEqual(counts[1], 0, "Immediately stop existing tracks at stage \(stage)")
            XCTAssertEqual(counts[2], 0, "No live tracks after startup settles")
            XCTAssertEqual(counts[3], 0, "No started/audio events")
        }
    }
}

final class CaptureHandoffTests: XCTestCase {
    @MainActor
    func testImmediateStopRetiresPendingFlushBeforeNextRecording() async throws {
        let html = WebAudioCapturePage.makeHTML()
        let start = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>")).lowerBound
        let program = """
        const events = [];
        // Drive the pending flush callbacks explicitly. No sleeps or clock assumptions.
        let sequence = 0;
        const callbacks = new Map();
        const setTimeout = fn => { callbacks.set(++sequence, fn); return sequence; };
        const clearTimeout = id => callbacks.delete(id);
        const drainTimers = () => {
          for (const [id, fn] of callbacks) {
            callbacks.delete(id);
            fn();
          }
        };
        const window = { Blob, URL, webkit: { messageHandlers: { capture: {
          postMessage: m => events.push(m.type === "started" ? (m.worklet ? "worklet" : "processor") : m.type)
        } } } };
        const navigator = { mediaDevices: {
          async enumerateDevices() { return []; },
          async getUserMedia() {
            const track = { label: "iPhone Microphone", stop() {}, getSettings: () => ({sampleRate:24000}) };
            return { getAudioTracks: () => [track], getTracks: () => [track] };
          }
        } };
        // Emulate a worklet still waiting to acknowledge flush, or the ScriptProcessor path.
        class AudioWorkletNode {
          constructor() { this.port = { postMessage() {}, close() {} }; }
          connect() {}
          disconnect() {}
        }
        class AudioContext {
          constructor() {
            this.sampleRate = 24000;
            this.state = 'running';
            if (worklet) this.audioWorklet = { async addModule() {} };
          }
          createGain() { return { gain: { value: 0 }, connect() {} }; }
          createMediaStreamSource() { return { connect() {}, disconnect() {} }; }
          createScriptProcessor() { return { connect() {}, disconnect() {} }; }
          suspend() { this.state = 'suspended'; return Promise.resolve(); }
          resume() { this.state = 'running'; return Promise.resolve(); }
          close() { this.state = 'closed'; return Promise.resolve(); }
        }
        \(html[start..<end])
        await window.startCapture();
        window.flushAndStopCapture();
        if (handoff) {
          window.stopCaptureImmediate();
          await window.startCapture();
        }
        drainTimers();
        window.stopCaptureImmediate();
        return events;
        """
        for worklet in [false, true] {
            let mode = worklet ? "worklet" : "processor"
            for handoff in [false, true] {
                let config = WKWebViewConfiguration()
                config.websiteDataStore = .nonPersistent()
                let view = WKWebView(frame: .zero, configuration: config)
                let raw = try await view.callAsyncJavaScript(
                    program, arguments: ["handoff": handoff, "worklet": worklet], in: nil, contentWorld: .page
                )
                let events = try XCTUnwrap(raw as? [String])
                XCTAssertEqual(events, handoff ? ["ready", mode, mode] : ["ready", mode, "flushed"])
            }
        }
    }

    @MainActor
    func testBluetoothSwitchFailureFallbackAndMidRecordingTrackDisconnect() async throws {
        let html = WebAudioCapturePage.makeHTML()
        let start = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>")).lowerBound

        // 1. External mic switch throws OverconstrainedError -> keeps working built-in stream intact.
        // 2. Active Bluetooth track disconnects mid-recording (track.onended) -> posts interrupted('track-ended') and stops track.
        let program = """
        const events = [];
        let builtInStopped = 0;
        let btTrack = null;
        let btStopped = 0;
        const window = { webkit: { messageHandlers: { capture: {
          postMessage: m => events.push(m)
        } } } };
        const navigator = { mediaDevices: {
          async enumerateDevices() {
            return [
              { kind: 'audioinput', deviceId: 'builtin-1', label: 'iPhone Microphone' },
              { kind: 'audioinput', deviceId: 'airpods-2', label: 'AirPods Pro' },
            ];
          },
          async getUserMedia(constraints) {
            if (mode === 'switchFail') {
              if (constraints.audio && constraints.audio.deviceId && constraints.audio.deviceId.exact) {
                throw new Error('OverconstrainedError');
              }
              const t = { label: 'iPhone Microphone', stop() { builtInStopped++; }, getSettings: () => ({ sampleRate: 48000 }) };
              return { getAudioTracks: () => [t], getTracks: () => [t] };
            }
            btTrack = { label: 'AirPods Pro', stop() { btStopped++; }, getSettings: () => ({ sampleRate: 24000 }) };
            return { getAudioTracks: () => [btTrack], getTracks: () => [btTrack] };
          }
        } };
        class AudioContext {
          constructor() { this.sampleRate = 48000; this.state = 'running'; }
          createGain() { return { gain: { value: 0 }, connect() {} }; }
          createMediaStreamSource() { return { connect() {}, disconnect() {} }; }
          createScriptProcessor() { return { connect() {}, disconnect() {} }; }
          suspend() { return Promise.resolve(); }
          resume() { return Promise.resolve(); }
          close() { return Promise.resolve(); }
        }
        \(html[start..<end])
        await window.startCapture();
        if (mode === 'disconnect' && btTrack && typeof btTrack.onended === 'function') {
          btTrack.onended();
        } else {
          window.stopCaptureImmediate();
        }
        return {
          startedLabel: (events.find(e => e.type === 'started') || {}).micLabel || '',
          interruptedReason: (events.find(e => e.type === 'interrupted') || {}).reason || '',
          builtInStopped,
          btStopped,
        };
        """

        let cfg1 = WKWebViewConfiguration()
        cfg1.websiteDataStore = .nonPersistent()
        let wv1 = WKWebView(frame: .zero, configuration: cfg1)
        let raw1 = try await wv1.callAsyncJavaScript(program, arguments: ["mode": "switchFail"], in: nil, contentWorld: .page)
        let r1 = try XCTUnwrap(raw1 as? [String: Any])
        XCTAssertEqual(r1["startedLabel"] as? String, "iPhone Microphone")
        XCTAssertEqual(r1["interruptedReason"] as? String, "")
        XCTAssertEqual((r1["builtInStopped"] as? NSNumber)?.intValue, 1, "Fallback stream stays alive until stopCaptureImmediate")

        let cfg2 = WKWebViewConfiguration()
        cfg2.websiteDataStore = .nonPersistent()
        let wv2 = WKWebView(frame: .zero, configuration: cfg2)
        let raw2 = try await wv2.callAsyncJavaScript(program, arguments: ["mode": "disconnect"], in: nil, contentWorld: .page)
        let r2 = try XCTUnwrap(raw2 as? [String: Any])
        XCTAssertEqual(r2["startedLabel"] as? String, "AirPods Pro")
        XCTAssertEqual(r2["interruptedReason"] as? String, "track-ended")
        XCTAssertEqual((r2["btStopped"] as? NSNumber)?.intValue, 1)
    }
}
