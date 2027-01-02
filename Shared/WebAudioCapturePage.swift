import Foundation

/// Shared inline HTML + AudioWorklet capture page loaded by `WebAudioCapture` in the iOS keyboard extension
/// and verified directly inside a real `WKWebView` + `OfflineAudioContext` in `VoketTests`.
public enum WebAudioCapturePage {
    public static func makeHTML(sampleRate: Int = WAVEncoder.sampleRate) -> String {
        """
        <!doctype html><html><body><script>
        const targetRate = \(sampleRate);
        const post = message => {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.capture) {
            window.webkit.messageHandlers.capture.postMessage(message);
          }
        };
        const hasNativeToBase64 = typeof Uint8Array.prototype.toBase64 === 'function';
        const encode = hasNativeToBase64
          ? (bytes => bytes.toBase64())
          : (bytes => {
              let binary = '';
              for (let i = 0; i < bytes.length; i += 0x8000) {
                binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
              }
              return btoa(binary);
            });

        // RMS-adaptive post-roll: 0 ms when the last ~96 ms window is already quiet, 120 ms when releasing mid-word.
        window.__voketComputeAdaptivePostRollMs = windowSamples => {
          const peak = Math.max(windowSamples[0] || 0, windowSamples[1] || 0, windowSamples[2] || 0);
          return peak >= 0.014 ? 120 : 0;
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
              this.pool = [];
              this.outBuf = new Int16Array(this.chunkSize);
              this.outIdx = 0;
              this.energyAcc = 0;
              this.energyCount = 0;
              this.flushing = false;
              this.port.onmessage = e => {
                const msg = e.data;
                if (msg === 'flush') {
                  this.flushRemaining();
                  this.port.postMessage({ type: 'flushed' });
                  this.flushing = true;
                } else if (msg && msg.type === 'recycle' && msg.buffer && msg.buffer.byteLength === this.chunkSize * 2 && this.pool.length < 4) {
                  this.pool.push(msg.buffer);
                }
              };
            }

            acquireOutputBuffer() {
              if (this.pool.length > 0) {
                return new Int16Array(this.pool.pop());
              }
              return new Int16Array(this.chunkSize);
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
                    this.outBuf = this.acquireOutputBuffer();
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
        window.__voketWorkletSource = workletSource;

        let lastHeartbeat = performance.now();
        window.captureHeartbeat = () => { lastHeartbeat = performance.now(); };
        let stopImmediateFn = () => {};
        let flushAndStopFn = () => { post({ type: 'flushed' }); };
        window.stopCaptureImmediate = () => stopImmediateFn();
        window.flushAndStopCapture = () => flushAndStopFn();

        let sharedContext = null;
        let sharedSink = null;
        let workletLoaded = false;
        let prewarmPromise = null;

        function resumeWithTimeout(ctx, ms) {
          return Promise.race([
            ctx.resume().then(() => true).catch(() => false),
            new Promise(resolve => setTimeout(() => resolve(false), ms)),
          ]);
        }

        function resetSharedAudioContext() {
          const ctx = sharedContext;
          sharedContext = null;
          sharedSink = null;
          workletLoaded = false;
          prewarmPromise = null;
          if (ctx && ctx.state !== 'closed') {
            ctx.close().catch(() => {});
          }
        }

        async function buildContextAndWorklet(preferredRate, keepSuspended) {
          let ctx;
          try {
            ctx = preferredRate > 0
              ? new AudioContext({ latencyHint: 'interactive', sampleRate: preferredRate })
              : new AudioContext({ latencyHint: 'interactive' });
          } catch (_) {
            ctx = new AudioContext({ latencyHint: 'interactive' });
          }
          const sink = ctx.createGain();
          sink.gain.value = 0;
          sink.connect(ctx.destination);
          let loaded = false;
          if (ctx.audioWorklet && window.Blob && window.URL) {
            try {
              const blob = new Blob([workletSource], { type: 'application/javascript' });
              const url = URL.createObjectURL(blob);
              await ctx.audioWorklet.addModule(url);
              URL.revokeObjectURL(url);
              loaded = true;
            } catch (_) {
              loaded = false;
            }
          }
          if (keepSuspended && ctx.state === 'running') {
            await ctx.suspend().catch(() => {});
          } else if (!keepSuspended && ctx.state === 'suspended') {
            await resumeWithTimeout(ctx, 450);
          }
          sharedContext = ctx;
          sharedSink = sink;
          workletLoaded = loaded;
          return ctx;
        }

        // Pre-compiles AudioWorklet module in idle time without touching getUserMedia (0 mic usage, 0 orange dot).
        window.prewarmAudioEngine = async () => {
          if (sharedContext && sharedContext.state !== 'closed' && sharedContext.state !== 'interrupted' && workletLoaded) {
            return true;
          }
          if (prewarmPromise) {
            await prewarmPromise;
            return workletLoaded;
          }
          prewarmPromise = buildContextAndWorklet(0, true).finally(() => { prewarmPromise = null; });
          await prewarmPromise;
          return workletLoaded;
        };

        window.releaseIdleAudioEngine = () => {
          resetSharedAudioContext();
        };

        async function ensureWarmAudioContext(preferredRate = 0) {
          if (prewarmPromise) {
            try { await prewarmPromise; } catch (_) {}
          }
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
          return await buildContextAndWorklet(preferredRate, false);
        }

        // Disable WebRTC VoIP DSP (echoCancellation / noiseSuppression / AGC) so iOS CoreAudio uses
        // lightweight RemoteIO (~150-200 ms startup, preserves Bluetooth stereo A2DP & background music)
        // instead of heavy VoiceProcessingIO (~650-760 ms startup).
        function isBuiltInMicLabel(label) {
          return /(iphone|ipad|built[- ]?in|内置)/i.test(String(label || ''));
        }

        async function listAudioInputs() {
          if (!navigator.mediaDevices || typeof navigator.mediaDevices.enumerateDevices !== 'function') {
            return [];
          }
          try {
            const all = await navigator.mediaDevices.enumerateDevices();
            return Array.isArray(all) ? all.filter(d => d && d.kind === 'audioinput') : [];
          } catch (_) {
            return [];
          }
        }

        function pickExternalMic(inputs) {
          return inputs.find(d => d.deviceId && d.label && !isBuiltInMicLabel(d.label)) || null;
        }

        async function acquireMicStream(audioSession, isCancelled, registerStream, stopTracks) {
          const baseAudio = {
            channelCount: 1,
            echoCancellation: false,
            noiseSuppression: false,
            autoGainControl: false,
          };
          if (isCancelled()) return null;
          const preInputs = await listAudioInputs();
          if (isCancelled()) return null;
          const preExternal = pickExternalMic(preInputs);
          const initialAudio = preExternal
            ? Object.assign({}, baseAudio, { deviceId: { ideal: preExternal.deviceId } })
            : baseAudio;
          const rawConstraints = { audio: initialAudio, video: false };

          let acquired = null;
          try {
            acquired = await navigator.mediaDevices.getUserMedia(rawConstraints);
          } catch (primaryErr) {
            if (isCancelled()) return null;
            if (audioSession) {
              try {
                audioSession.type = 'play-and-record';
                acquired = await navigator.mediaDevices.getUserMedia(rawConstraints);
              } catch (_) {}
            }
            if (!acquired) {
              if (isCancelled()) return null;
              throw primaryErr;
            }
          }
          if (!registerStream(acquired)) {
            return null;
          }

          // After permission is active, re-enumerate: if WebKit landed on the built-in mic while
          // AirPods or an external headset is connected, explicitly switch to the external input.
          const postInputs = await listAudioInputs();
          if (isCancelled()) return null;
          const track = acquired && acquired.getAudioTracks ? acquired.getAudioTracks()[0] : null;
          const micLabel = (track && track.label) ? String(track.label) : '';
          if (isBuiltInMicLabel(micLabel)) {
            const ext = pickExternalMic(postInputs);
            if (ext && ext.deviceId) {
              try {
                if (isCancelled()) return null;
                const switched = await navigator.mediaDevices.getUserMedia({
                  audio: Object.assign({}, baseAudio, { deviceId: { exact: ext.deviceId } }),
                  video: false,
                });
                if (!registerStream(switched)) {
                  return null;
                }
                stopTracks(acquired);
                return switched;
              } catch (_) {
                if (isCancelled()) return null;
                // Keep the original working stream if WebKit rejects switching routes.
              }
            }
          }
          return isCancelled() ? null : acquired;
        }

        let screenWakeLock = null;
        function releaseWakeLock() {
          const wl = screenWakeLock;
          screenWakeLock = null;
          if (wl && typeof wl.release === 'function') {
            wl.release().catch(() => {});
          }
        }
        async function requestWakeLock() {
          if (!navigator.wakeLock || typeof navigator.wakeLock.request !== 'function') return;
          try {
            const wl = await navigator.wakeLock.request('screen');
            screenWakeLock = wl;
            wl.onrelease = () => { if (screenWakeLock === wl) screenWakeLock = null; };
          } catch (_) {}
        }

        window.startCapture = async () => {
          let stopping = false, stream, context, source, workletNode, processor, watchdog;
          let postRollTimer = null, flushTimer = null;
          let recentRMSWindow = [0, 0, 0];
          let recentRMSCursor = 0;
          const pushRMS = v => {
            recentRMSWindow[recentRMSCursor] = v;
            recentRMSCursor = (recentRMSCursor + 1) % recentRMSWindow.length;
          };
          const audioSession = navigator.audioSession;
          const cleanup = (dropContext = false) => {
            if (stopping) return;
            stopping = true;
            releaseWakeLock();
            clearTimeout(postRollTimer);
            clearTimeout(flushTimer);
            clearInterval(watchdog);
            stopImmediateFn = () => {};
            flushAndStopFn = () => { post({ type: 'flushed' }); };
            if (audioSession) audioSession.onstatechange = null;
            if (workletNode) {
              workletNode._onFlushed = null;
              workletNode.port.onmessage = null;
              try { workletNode.port.close(); } catch (_) {}
              workletNode.disconnect();
              workletNode = null;
            }
            if (processor) {
              processor.onaudioprocess = null;
              processor.disconnect();
              processor = null;
            }
            if (source) {
              source.disconnect();
              source = null;
            }
            if (stream) {
              stream.getTracks().forEach(track => {
                track.onended = null;
                track.stop();
              });
              stream = null;
            }
            if (dropContext) {
              resetSharedAudioContext();
            } else if (context && context.state === 'running') {
              context.onstatechange = null;
              context.suspend().catch(() => {});
            }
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
                flushTimer = setTimeout(finishFlush, 55);
                try {
                  workletNode.port.postMessage('flush');
                } catch (_) {
                  finishFlush();
                }
                workletNode._onFlushed = finishFlush;
              } else {
                flushTimer = setTimeout(() => { cleanup(false); post({ type: 'flushed' }); }, 25);
              }
            };
            const postRollMs = window.__voketComputeAdaptivePostRollMs(recentRMSWindow);
            if (postRollMs > 0) {
              postRollTimer = setTimeout(beginFlush, postRollMs);
            } else {
              beginFlush();
            }
          };

          const stopTracks = s => {
            if (!s || !s.getTracks) return;
            s.getTracks().forEach(track => {
              track.onended = null;
              try { track.stop(); } catch (_) {}
            });
          };
          const registerStream = s => {
            if (!s) return false;
            if (stopping) {
              stopTracks(s);
              return false;
            }
            stream = s;
            return true;
          };
          const trackAudioContext = promise => promise.then(c => {
            if (stopping) {
              if (c && c.state === 'running') c.suspend().catch(() => {});
              return null;
            }
            context = c;
            return c;
          });

          try {
            const [mediaStream, warmCtx] = await Promise.all([
              acquireMicStream(audioSession, () => stopping, registerStream, stopTracks),
              trackAudioContext(ensureWarmAudioContext()),
            ]);
            if (stopping || !mediaStream || !warmCtx) {
              stopTracks(mediaStream);
              return;
            }
            stream = mediaStream;
            context = warmCtx;
            const track = stream.getAudioTracks()[0];
            const trackRate = (track && track.getSettings) ? (track.getSettings().sampleRate || 0) : 0;
            if (trackRate > 0 && Math.abs(context.sampleRate - trackRate) > 100) {
              const rateCtx = await trackAudioContext(ensureWarmAudioContext(trackRate));
              if (stopping || !rateCtx) {
                cleanup(false);
                return;
              }
              context = rateCtx;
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
                    const b64 = encode(new Uint8Array(msg.buffer));
                    if (!stopping && workletNode && msg.buffer.byteLength === 1024) {
                      try { workletNode.port.postMessage({ type: 'recycle', buffer: msg.buffer }, [msg.buffer]); } catch (_) {}
                    }
                    post({ type: 'audio', data: b64, rms: msg.rms });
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

            const micLabel = (track && track.label) ? String(track.label) : '';
            post({ type: 'started', sampleRate: context.sampleRate, worklet: usingWorklet, micLabel });
            requestWakeLock();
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
}
