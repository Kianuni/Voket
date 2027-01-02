<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/voket-logo-dark.svg">
    <img src="docs/voket-logo-light.svg" width="196" alt="Voket">
  </picture>
</p>

<p align="center">
  <strong>Bring-your-own-key open-source iOS voice keyboard. Dictate without leaving the keyboard.</strong>
</p>

<p align="center">
  <a href="https://github.com/Kianuni/Voket/releases/download/v1.3.4/Voket-v1.3.4-unsigned.ipa"><img src="docs/download-ipa-en.svg" width="268" height="46" alt="Download Voket 1.3.4 IPA"></a><br>
  <sub>iOS 18+ · iPhone · Unsigned IPA for self-signing · <a href="#get-started">Install guide</a></sub>
</p>

<p align="center">
  <a href="#get-started">Get started</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="#supported-providers">Providers</a> ·
  <a href="https://github.com/Kianuni/Voket/releases">Releases</a> ·
  <a href="README.md">简体中文</a>
</p>

Voket is an open-source voice keyboard for iPhone. You can record and insert text directly in any text field without switching to a separate app. Audio goes straight from your iPhone to the cloud API you configure, with no relay server in between.

## Get started

### Option 1: Self-sign the release IPA

1. Download `Voket-v1.3.4-unsigned.ipa` from [Releases](https://github.com/Kianuni/Voket/releases/tag/v1.3.4).
2. Re-sign and install with a certificate or tool that supports App Groups (such as a personal Apple Developer certificate, a paid sideload certificate via Feather / ESign / Sideloadly, or TrollStore). Free 7-day Apple ID profiles strip App Groups on iOS, so the app and keyboard cannot share settings.
3. Changing the Bundle ID or Team ID during signing works automatically without editing config files.

### Option 2: Build with Xcode

1. Clone this repository and create your local signing config (gitignored):
   ```bash
   cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
   ```
2. Fill in your `DEVELOPMENT_TEAM` and a unique `VOKET_BUNDLE_PREFIX` (for example `com.yourname`) in `Config/LocalSigning.xcconfig`.
3. Open `Voket.xcodeproj` in Xcode 16+ and run the `Voket` scheme on your iPhone.

### First-Time Setup

1. Go to `Settings -> General -> Keyboard -> Keyboards -> Add New Keyboard -> Voket`, then turn on **Allow Full Access**.
2. Open **Voket**, grant Microphone access, pick a provider, paste your API key, and tap **Test**.

## Features

- **In-keyboard recording**: Tap to start/stop or hold to speak directly in any app without switching away. While holding, slide left to cancel, slide up to lock hands-free, or slide right in send/search fields to submit right away.
- **Three dictation modes**: Switch modes from the top-right button depending on your provider (Real-Time Streaming for live text, Two-Stage for transcription plus cleanup, or Direct audio-to-text). If Two-Stage rewrites something you preferred as spoken, tap `Use raw` within 4 seconds to swap back to the original transcript.
- **Voice editing**: Select text anywhere and speak to rewrite it. Right after dictating, hold the Undo key to revise or translate your last sentence without selecting text; tap Undo to undo the sentence as usual.
- **Half-height bar & gestures**: Roughly half the height of the system keyboard so more of the screen stays visible. Hold the Space key (or drag across the empty top bar) to move the cursor; hold Backspace to delete continuously, and keep holding for 1 second to clear text before the cursor (recoverable via Undo).
- **Offline safety & retry**: If the network drops or a request fails, the recording stays saved locally for 15 minutes with a `Retry` button in the top bar so you do not have to say it again.
- **Glossary, snippets & cost tracking**: Add custom terms and correction pairs one per line (`wrong -> right`), set up to 32 local Voice Snippets (say a trigger phrase to insert fixed text like an email or address locally without sending it to a cleanup model), view the last 25 entries, and see estimated cumulative API cost.

## Privacy

| Data | How it is handled |
| --- | --- |
| Audio & transcripts | Sent directly from your iPhone to the API you choose, with no disk cache or cookies. |
| API keys | Stored locally in the iOS Keychain and shared only between the Voket app and keyboard. |
| History & failed audio | Stored only on your device (last 25 text entries; failed audio is kept for up to 15 minutes and removed on the next successful dictation, after expiry, or manually in History & Usage). |
| Relay servers & analytics | None. No backend server, no analytics SDK, and no built-in API keys. |

## Supported Providers

| Provider | Modes | Common Models |
| --- | --- | --- |
| Google Gemini | Real-Time Streaming, Two-Stage, Direct | `gemini-transcribe-live-1`, `gemini-transcribe-1`, `gemini-3.5-flash-lite`, `gemini-helium` |
| Alibaba Cloud Bailian (DashScope) | Real-Time Streaming, Two-Stage, Direct | `qwen-audio-4-asr-streaming`, `qwen3-asr-flash-realtime`, `qwen-audio-4-asr`, `qwen-flash`, `qwen3-omni-flash` (supports `*.maas.aliyuncs.com`) |
| SiliconFlow | Two-Stage | `FunAudioLLM/SenseVoiceSmall` + `Qwen/Qwen2.5-7B-Instruct` |
| Groq / Mistral / OpenAI / Compatible | Two-Stage, Direct (OpenAI) | `whisper-large-v3-turbo`, `voxtral-mini-latest`, `gpt-4o-mini-transcribe`, `gpt-audio-1.5`, etc. |

## Limitations & Tests

- Requires iOS 18.0+ (iPhone) with **Allow Full Access** enabled so the keyboard can use the microphone and network.
- Recordings are capped at 120 seconds (with a reminder at 90 seconds) to stay within iOS keyboard memory limits.
- Run macOS core tests locally without signing:
  ```bash
  xcodebuild test -project Voket.xcodeproj -scheme VoketCoreTests -destination 'platform=macOS,arch=arm64'
  ```

## License

Voket is licensed under the **GNU General Public License v3.0 (GPL-3.0)**. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
