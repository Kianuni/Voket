<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/voket-logo-dark.svg">
    <img src="docs/voket-logo-light.svg" width="196" alt="Voket">
  </picture>
</p>

<p align="center">
  <strong>Bring-your-own-key iOS voice keyboard. No host app switching.</strong>
</p>

<p align="center">
  <a href="https://github.com/Kianuni/Voket/releases/download/v1.1.1/Voket-v1.1.1-unsigned.ipa"><img src="docs/download-ipa-en.svg" width="268" height="46" alt="Download Voket 1.1.1 IPA"></a><br>
  <sub>iOS 18+ · iPhone · Unsigned arm64 IPA for self-signing · <a href="#get-started">Install guide</a></sub>
</p>

<p align="center">
  <a href="#get-started">Get started</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="#supported-providers">Providers</a> ·
  <a href="https://github.com/Kianuni/Voket/releases">Releases</a> ·
  <a href="README.zh-CN.md">简体中文</a>
</p>

Voket is an open-source iOS keyboard extension that captures microphone audio directly inside the keyboard via an embedded `WKWebView` + `AudioWorklet` pipeline and sends speech directly to the cloud ASR or multimodal API you configure.

## Get started

### Option 1: Self-sign the release IPA

1. Download `Voket-v1.1.1-unsigned.ipa` from [Releases](https://github.com/Kianuni/Voket/releases/tag/v1.1.1).
2. Re-sign and install with a certificate or tool that supports App Groups (for example a personal Apple Developer certificate, paid sideload certificate via Feather / ESign / Sideloadly, or TrollStore). Standard free 7-day Apple ID profiles strip App Groups on iOS, which prevents the host app and keyboard extension from sharing settings.
3. Voket reads the live App Group and Keychain Access Group from `embedded.mobileprovision` at runtime, so changing the Bundle ID or Team ID during signing works without editing `Info.plist`.

### Option 2: Build from source with Xcode

1. Clone this repository and create your local gitignored signing config:
   ```bash
   cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
   ```
2. Set `DEVELOPMENT_TEAM` and a unique `VOKET_BUNDLE_PREFIX` (for example `com.yourname`) inside `Config/LocalSigning.xcconfig`.
3. Open `Voket.xcodeproj` in Xcode 16+ (or run `xcodegen generate` after editing `project.yml`) and run the `Voket` scheme on your iPhone.
4. Enable the keyboard in `Settings -> General -> Keyboard -> Keyboards -> Add New Keyboard -> Voket`, then turn on **Allow Full Access**.
5. Open **Voket**, grant Microphone permission, pick a provider, enter your API key, and try dictating.

## Features

- **In-Keyboard Capture**: Streams 16 kHz PCM from a reusable warm `AudioWorklet` inside the keyboard extension with RMS-adaptive post-roll (0 ms when lifting in silence, 120 ms mid-speech), supporting both tap-to-toggle and press-and-hold without switching back to the host app.
- **Three Pipelines**: Switch between Real-Time Streaming WebSocket (pre-warmed on open), Two-Stage (ASR + LLM cleanup), and Direct Multimodal right from the keyboard top bar.
- **Speak-to-Edit**: Select existing text in any input field and speak an edit command to rewrite it in place.
- **Compact 134 pt Voice Bar**: Half the height of a standard keyboard with zero wasted dead space. Top row morphs in place between branding/status/mode controls and a frosted live preview strip; bottom dock puts Undo, Space/Retry, voice capsule, two-stage long-press Backspace (0.36 s character repeat, 1.0 s clear-all before cursor with Undo recovery), and Return within one-handed reach. Respects iOS Reduce Motion.
- **Network Recovery & Retry**: Compacts fallback uploads to ~28 kbps M4A via hardware `AudioToolbox` and saves failed recordings to App Group cache (`0 KB` resident dirty RAM, 15-minute expiry) for one-tap retry.
- **Dual-Layer Glossary & Usage Tracking**: Single-box vocabulary supporting plain terms (`SwiftPM`) and correction pairs (`wrong -> right`), plus cumulative token and official list-price cost estimates in each provider's native currency (`¥` / `$`).

## Privacy

| Data | Where it goes |
| --- | --- |
| Audio & transcripts | Sent directly from your iPhone to the API endpoint you select, using an ephemeral `URLSession` with no disk cache, no cookies, and HTTP redirects disabled. |
| API keys | Stored per provider and endpoint host in the local iOS Keychain shared only between the Voket app and keyboard extension. |
| History & failed audio | Stored locally in the App Group container (`25` recent text entries; last failed recording auto-deleted on success or after 15 minutes). |
| Telemetry & servers | None. Voket has no backend server, no analytics SDK, and no bundled API keys. |

## Supported Providers

| Provider | Modes | Recommended Models |
| --- | --- | --- |
| Google Gemini | Real-Time Streaming, Two-Stage, Direct | `gemini-transcribe-live-1`, `gemini-transcribe-1`, `gemini-3.5-flash-lite`, `gemini-helium` |
| Alibaba Cloud Bailian (DashScope) | Real-Time Streaming, Two-Stage, Direct | `qwen-audio-4-asr-streaming`, `qwen3-asr-flash-realtime`, `qwen-audio-4-asr`, `qwen-flash`, `qwen3-omni-flash` (supports regional `*.maas.aliyuncs.com` workspace domains) |
| SiliconFlow | Two-Stage | `FunAudioLLM/SenseVoiceSmall` + `Qwen/Qwen2.5-7B-Instruct` |
| Groq / Mistral / OpenAI / Compatible | Two-Stage, Direct (OpenAI) | `whisper-large-v3-turbo` + `openai/gpt-oss-20b`, `voxtral-mini-latest` + `ministral-8b-latest`, `gpt-4o-mini-transcribe` + `gpt-4o-mini`, `gpt-audio-1.5` |

## Limitations & Tests

- Requires iOS 18.0+ (iPhone) and **Allow Full Access** enabled for `Voket` so the keyboard extension can access WebKit microphone capture and network sockets.
- Single recordings are capped at 120 seconds (~3.84 MB raw PCM) to stay within iOS keyboard extension memory limits.
- Run macOS core tests locally without signing:
  ```bash
  xcodebuild test -project Voket.xcodeproj -scheme VoketCoreTests -destination 'platform=macOS,arch=arm64'
  ```

## License

Voket is licensed under the **GNU General Public License v3.0 (GPL-3.0)**. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
