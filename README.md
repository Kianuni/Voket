<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/voket-logo-dark.svg">
    <img src="docs/voket-logo-light.svg" width="196" alt="Voket">
  </picture>
</p>

<p align="center">
  <strong>自备 API Key 的开源 iOS 语音键盘，键盘内直接录音免跳转。</strong>
</p>

<p align="center">
  <a href="https://github.com/Kianuni/Voket/releases/download/v1.3.4/Voket-v1.3.4-unsigned.ipa"><img src="docs/download-ipa-zh.svg" width="268" height="46" alt="下载 Voket 1.3.4 自签名 IPA"></a><br>
  <sub>iOS 18+ · iPhone · 无签名 arm64 IPA 供自签名安装 · <a href="#快速开始">安装说明</a></sub>
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="#隐私与数据流向">隐私说明</a> ·
  <a href="#支持的服务商与模型">支持模型</a> ·
  <a href="https://github.com/Kianuni/Voket/releases">版本发布</a> ·
  <a href="README.en.md">English</a>
</p>

Voket 是一个面向个人 iPhone 的开源语音输入法，在 iOS 键盘扩展内通过 `WKWebView` + `AudioWorklet` 直接采集 16 kHz PCM 音频，不跳转宿主应用，将语音直连发送给你自己配置的云端语音与大模型接口完成转写和整理。

## 快速开始

### 方式一：下载无签名 IPA 自签名安装

1. 前往 [Releases](https://github.com/Kianuni/Voket/releases/tag/v1.3.4) 下载 `Voket-v1.3.4-unsigned.ipa`。
2. 使用支持 App Group 权限的证书或工具重签安装（如个人 Apple 开发者证书、付费自签证书配合 Feather / ESign / Sideloadly，或 TrollStore）。注意 7 天免费 Apple ID 会被 iOS 剥离 App Group，导致宿主 App 与键盘扩展无法共享配置。
3. Voket 运行时会自动从 `embedded.mobileprovision` 读取当前签名的 App Group 与 Keychain 组，重签修改 Bundle ID 或 Team ID 后无需手改 `Info.plist`。

### 方式二：使用 Xcode 本地编译

1. 克隆仓库并创建本地签名配置（已加入 `.gitignore`，不会提交）：
   ```bash
   cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
   ```
2. 在 `Config/LocalSigning.xcconfig` 中填写你的 `DEVELOPMENT_TEAM` 和唯一的 `VOKET_BUNDLE_PREFIX`（如 `com.yourname`）。
3. 用 Xcode 16+ 打开 `Voket.xcodeproj`（如修改了 `project.yml` 可先执行 `xcodegen generate`），选择 `Voket` scheme 安装到你的 iPhone。

### 首次启用（两种安装方式均需执行）

1. 在 `系统设置 -> 通用 -> 键盘 -> 键盘 -> 添加新键盘` 中添加 **Voket**，并开启 **允许完全访问**。
2. 打开 **Voket** 授予麦克风权限，选择服务商并填入 API Key，点击「测试」后即可在支持第三方键盘的输入框中使用。

## 核心能力

- **键盘内免跳转收音与双色流式预览**：在键盘扩展内通过常驻热复用的 `AudioWorklet` 直接流式采集 16 kHz PCM，支持按尾音能量自适应收尾（静音松手 0 ms 直发、语中松手保留 120 ms 尾音），实时预览区分已定稿（主色）与待定草稿（浅灰），支持轻点开关、按住说话与三向单指手势（左滑取消、上滑锁定免提、提交型输入框内右滑直发/直搜）。
- **紧凑模式切换与两段式「用原话」恢复**：键盘右上角单枚胶囊循环切换当前服务商支持的模式（实时流式、两段式、单次直出），唤起即预热 WebSocket（阿里云百炼 `qwen-audio-4-asr-streaming` 自动启用近场移动 VAD 与 SMART 口语顺滑）。两段式下若整理模型改动了口述内容，顶栏会提供 4 秒可点击的「用原话」提示，带光标校验一键换回一阶段原话并支持撤销还原。
- **选区改字与免选区返工**：选中输入框文字后开口改写；刚上屏后无需拖选区，按住左下角撤销键即可对刚说那句话直接口头改写或翻译，短点仍为撤销整句。
- **134 pt 紧凑双排语音条**：高度约为传统键盘的一半，零多余留白。上排在品牌状态、模式胶囊与毛玻璃实时预览条之间原地变形；下排单手覆盖撤销/长按返工、空格/触控板移光标（支持顶栏放大镜预览，空白处也可横滑）、语音胶囊、两段式长按退格（0.36 秒逐字连删，1.0 秒清空光标前内容并支持撤销恢复）与动态回车键，并自动处理搜索栏去尾句号与英文续说空格。
- **断网保护与一键重试**：流式断线自动以硬件 `AudioToolbox` 压缩的 ~28 kbps M4A 补发；无网失败时将当次录音暂存于 App Group 缓存（键盘常驻脏内存 `0 KB`，15 分钟自动过期），切网后可一键重试。
- **热词词典、本地语音短语与内存看门狗**：逐条管理专词（`SwiftPM`）与纠错映射（`压某 -> YAML`），支持最多 32 条本地语音短语（单独说出触发口令即在本地原样展开，正文不发给整理模型，两段式直接跳过第二阶段 LLM），中英双语随系统自动切换，按各平台官方刊例价分币种（`¥` / `$`）估算费用，并提供 28 MB 闲置内存看门狗与 90 秒长录音提醒。

## 隐私与数据流向

| 数据类型 | 处理方式 |
| --- | --- |
| 录音与转写文本 | 由你的 iPhone 直连发往你自己选择的云端 API，全程使用不落盘缓存、无 Cookie 且禁止 3xx 重定向的临时会话。 |
| API Key | 按服务商与接口域名分槽保存在本机 iOS Keychain 中，仅在 Voket 宿主 App 与键盘扩展间共享。 |
| 历史与失败录音 | 仅保存在本机 App Group 容器内（明细保留最近 25 条；最近一次失败录音及改写时选中的原文可在 15 分钟内重试，会在下次听写成功、过期后的下次 App/键盘检查时清理，也可在「历史与用量」页立即手动清除）。 |
| 中转服务器与统计 | 无。Voket 不包含自有后端服务器、统计 SDK，也不内置任何 API Key。 |

## 支持的服务商与模型

| 服务商 | 支持模式 | 推荐模型 |
| --- | --- | --- |
| Google Gemini | 实时流式、两段式、单次直出 | `gemini-transcribe-live-1`、`gemini-transcribe-1`、`gemini-3.5-flash-lite`、`gemini-helium` |
| 阿里云百炼 (DashScope) | 实时流式、两段式、单次直出 | `qwen-audio-4-asr-streaming`、`qwen3-asr-flash-realtime`、`qwen-audio-4-asr`、`qwen-flash`、`qwen3-omni-flash`（兼容新版 `*.maas.aliyuncs.com` 工作空间域名） |
| 硅基流动 (SiliconFlow) | 两段式 | `FunAudioLLM/SenseVoiceSmall` + `Qwen/Qwen2.5-7B-Instruct` |
| Groq / Mistral / OpenAI / 兼容接口 | 两段式、单次直出（OpenAI） | `whisper-large-v3-turbo` + `openai/gpt-oss-20b`、`voxtral-mini-latest` + `ministral-8b-latest`、`gpt-4o-mini-transcribe` + `gpt-4o-mini`、`gpt-audio-1.5` |

## 使用限制与单元测试

- 需 iOS 18.0 及以上 iPhone，并在键盘设置中开启 **允许完全访问**，否则系统会拦截麦克风采集与网络请求。
- 单次录音上限为 120 秒（约 3.84 MB 原始 PCM），确保键盘扩展进程内存安全。
- 无需签名即可在 macOS 运行核心单元测试：
  ```bash
  xcodebuild test -project Voket.xcodeproj -scheme VoketCoreTests -destination 'platform=macOS,arch=arm64'
  ```

## 开源协议

本项目基于 **GNU General Public License v3.0 (GPL-3.0)** 开源，详见 [LICENSE](LICENSE) 与 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
