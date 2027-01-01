# Voket

English | [简体中文](README.zh-CN.md)

Voket is an open-source, self-compiled BYOK (Bring Your Own Key) cloud streaming voice keyboard for iOS, written in Swift 6 with zero third-party dependencies.

It records speech directly inside the iOS keyboard extension without jumping to the host app, streams or uploads compact audio directly to the cloud API endpoint you configure, and inserts the recognized or polished text into the active input field.

<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="120" alt="Voket Icon" />
</p>

## Functional Specifications

- **In-Keyboard Audio Capture (`AudioWorklet`)**: Uses an embedded `WKWebView` media process (`128`-frame `AudioWorkletNode` with anti-aliasing decimation to `16 kHz` mono PCM and `ScriptProcessor` fallback) so voice capture starts and stops on demand inside the keyboard without keeping a background microphone session active. Stop triggers a buffer flush before closing the stream to avoid clipping the final syllable.
- **Real-Time WebSocket Streaming & Standby Pre-Warming**: Pre-establishes a `setupComplete` WebSocket connection when the keyboard appears (auto-expiring after 75 seconds of inactivity or upon keyboard dismissal). Supports Google Gemini Live (`gemini-transcribe-live-1` over `BidiGenerateContent`) and Alibaba Cloud Bailian (`qwen-audio-4-asr-streaming` binary duplex frames with weighted instant hotwords, plus `qwen3-asr-flash-realtime`).
- **Floating Live Preview & Ergonomic Single-Horizon Dock**: Displays incremental streaming text inside an upper frosted preview bar above your thumb, then writes to `textDocumentProxy` once upon completion to avoid repeated backspace flicker in host apps such as WeChat and Safari. Primary voice trigger and flanking edit controls sit along the bottom thumb arc, with a top-right dismiss button and downward swipe on empty space to collapse the keyboard in full-screen editors.
- **Compact Hardware M4A Upload (Non-Streaming Modes)**: For Two-Stage (`ASR + LLM`) and Direct Multimodal modes, encodes `16 kHz` PCM into `~28 kbps` AAC-LC `.m4a` via `AudioToolbox` and strips CoreAudio's `~24 KB` ISO `free` padding box (`2s` speech shrinks from `64 KB` WAV to `~5 KB` M4A), paired with HTTP/2 connection pre-warming while speaking.
- **Speak-to-Edit**: Selecting text in the host input field before tapping the microphone treats the spoken utterance as an editing instruction (`sourceText` on Gemini Live, or selection-aware prompt rewrite on Two-Stage and Direct modes) and replaces the selection in place.
- **Network Recovery & Failed Recording Retry**: If a streaming WebSocket drops mid-utterance, Voket automatically retries once via compact M4A upload on stop. If the device is offline, the last failed recording is stored in the shared App Group cache (`0 KB` resident dirty RAM, read via `.mappedIfSafe`, auto-deleted on success or after 15 minutes) for one-tap retry from the keyboard status caption or retry button.
- **Dual-Layer Custom Glossary**: Supports plain terms (`SwiftPM`) and explicit correction rules (`wrong -> right`) in one list. Only target spellings on the right side are sent to ASR hotword bias; both target terms and correction pairs are passed to LLM cleanup prompts. Short utterances under 4 characters without glossary mapping hits bypass Stage 2 LLM cleanup automatically.
- **Host-Isolated Keychain Storage**: Stores API keys per provider and endpoint host (`Google Gemini`, `Alibaba Cloud Bailian`, `SiliconFlow`, `Groq`, `Mistral`, `OpenAI`, or custom URLs) in the shared iOS Keychain so switching providers preserves each key.

## Supported Providers

| Provider | Modes | Recommended Models |
| --- | --- | --- |
| Google Gemini | Real-Time Streaming, Two-Stage, Direct | `gemini-transcribe-live-1`, `gemini-transcribe-1`, `gemini-3.5-flash-lite` |
| Alibaba Cloud Bailian (DashScope) | Real-Time Streaming, Two-Stage, Direct | `qwen-audio-4-asr-streaming`, `qwen3-asr-flash-realtime`, `qwen-audio-4-asr`, `qwen-flash` |
| SiliconFlow | Two-Stage | `FunAudioLLM/SenseVoiceSmall` + `Qwen/Qwen2.5-7B-Instruct` |
| Groq / Mistral / OpenAI / Compatible | Two-Stage, Direct (OpenAI) | `whisper-large-v3-turbo` + `openai/gpt-oss-20b`, `voxtral-mini-latest`, `gpt-4o-mini-transcribe` |

## Limitations & Requirements

- **Self-Compiled Developer Tool**: Voket is intended for developers compiling and signing onto their own iPhone with Xcode. It has no backend server and does not bundle API keys.
- **System Requirements**: iOS 18.0 or later (iPhone), macOS with Xcode 16+ (and `xcodegen` if regenerating `Voket.xcodeproj`), plus an Apple Developer account capable of signing App Groups and Keychain Access Groups.
- **Allow Full Access Required**: iOS blocks both network sockets and WebKit microphone capture inside custom keyboards unless **Allow Full Access** is enabled for `Voket` under `Settings -> General -> Keyboard -> Keyboards -> Voket`.
- **Memory & Duration Cap**: Single recordings are capped at 120 seconds (`~3.84 MB` raw PCM buffer) to stay safely under iOS keyboard extension Jetsam memory limits.

## Build & Install

1. Clone the repository and configure your local signing identifiers:

```bash
cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
```

Edit `Config/LocalSigning.xcconfig` (ignored by Git) with your 10-character Apple Developer `DEVELOPMENT_TEAM` and a unique reverse-DNS `VOKET_BUNDLE_PREFIX` (for example `dev.yourname`).

2. Generate the Xcode project (requires `xcodegen`, `brew install xcodegen`) and run the macOS core unit test suite:

```bash
xcodegen generate
xcodebuild test -project Voket.xcodeproj -scheme VoketCoreTests -destination 'platform=macOS'
```

3. Open `Voket.xcodeproj` in Xcode, select your connected iPhone, and run the `Voket` scheme (or build and install via `xcodebuild` + `xcrun devicectl`).

4. On your iPhone:
   - Open **Voket**, grant Microphone access, select a cloud provider, and paste your API key.
   - Open **Settings -> General -> Keyboard -> Keyboards -> Add New Keyboard**, add **Voket**, tap into **Voket**, and turn on **Allow Full Access**.

## Privacy

Voket runs without analytics, accounts, or intermediary servers. Audio and transcripts are sent directly from your device to the API endpoint you configure. API keys are stored only in the local iOS Keychain (`AfterFirstUnlockThisDeviceOnly`). Temporary retry audio is purged immediately after a successful transcription, when history is cleared, or after 15 minutes.

## License

Released under the [GNU General Public License v3.0 (GPL-3.0)](LICENSE). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for upstream attributions.
