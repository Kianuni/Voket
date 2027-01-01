# Voket

[English](README.md) | 简体中文

Voket 是一个面向开发者自编译使用的开源 BYOK（自带 API Key）iOS 云端流式语音输入法键盘，使用纯 Swift 6 编写，零第三方依赖。

键盘借用内嵌 `WKWebView` 的系统独立媒体进程按需采集麦克风音频，不跳转宿主应用，也不在后台常驻占麦。音频从本机直连你自行配置的云端接口完成实时流式识别或文本整理，并将结果写入当前输入框。

<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="120" alt="Voket Icon" />
</p>

## 功能与技术规格

- **键盘内按需收音（`AudioWorklet`）**：在键盘扩展内通过 `128` 帧 `AudioWorkletNode` 独立音频线程采集并抗混叠降采样为 `16 kHz` 单声道 PCM（旧环境自动回退 `ScriptProcessor`），真实起麦首帧到位后再触发触感反馈防丢首字，点击停止时排空残余缓冲防吞尾字。
- **WebSocket 静默预热与双流式协议**：键盘弹出及每次上屏完成后在后台预先建立就绪的 WebSocket 会话（空闲 75 秒或收起键盘自动释放），消除按下麦克风时的连接握手等待。支持 Google Gemini Live（`gemini-transcribe-live-1` `BidiGenerateContent`）与阿里云百炼实时流式（`qwen-audio-4-asr-streaming` 原生二进制双工帧 + 权重 4 即时热词 + 停录 `320 ms` 尾静音排空，兼容 `qwen3-asr-flash-realtime`）。
- **顶部悬浮预览与单轴人体工学底栏**：流式识别期间在键盘上半区悬浮气泡内展示增量文本，手指在底栏操作不遮挡跳字，定稿后仅对 `textDocumentProxy` 执行一次插入，避免在微信、Safari 等宿主输入框内反复回删闪烁。主语音键与两侧编辑键排在底部单条拇指弧线上，右上角提供收起键盘按钮，同时也支持在键盘空白区随手下滑收起键盘。
- **硬件 M4A 压缩与连接预热（非流式模式）**：在「两段式」与「单次直出」模式下，通过 `AudioToolbox` 硬件编码 `~28 kbps` AAC-LC `.m4a`，并自动剥离 CoreAudio 预留的 `~24 KB` ISO `free` 头部空白区（2 秒语音从 `64 KB` WAV 压缩至约 `5 KB` M4A），同时在说话期间预热 HTTP/2 连接。
- **选中文字开口改字（Speak-to-Edit）**：无需额外开关，先在宿主输入框内选中一段文字再点击麦克风口述修改指令（如改时间、缩写、改语气或翻译），自动走 Gemini Live 原生 `sourceText` 或整理改写链路原地替换选中内容。
- **切网自动补发与断网零丢失重试**：流式 WebSocket 若在说话中途因切网断开，停录后会自动改走紧凑 M4A 补发一次完整音频；若当时彻底无网或手动暂停了卡住的请求，当次录音（含开口改字选中的原文）会加密暂存至 App Group 缓存目录（常驻脏内存占用 `0 KB`，重试时通过 `.mappedIfSafe` 只读映射读取），即使切出键盘去开关网络再切回，也可轻点键盘顶部提示条或右下角重试钮一键重发。重发成功、下次口述成功、清空历史或满 15 分钟后自动从磁盘删除。
- **单框双层个人词表与短句直出**：词表同时支持纯专词（如 `SwiftPM`）与误听映射（如 `压某 -> YAML`，支持 `->`、`=>`、`→` 及 `#` 注释行）。喂给 ASR 声学热词时仅提取右侧正确写法以防反向诱导误听；喂给整理模型时同时附带专词表与纠错对照，并用 `<transcript>` 标签隔离口述文本防止模型答非所问。两段式下少于 4 个有效字符且未命中误听映射的短句（如「好的」「收到」）自动跳过第二阶段模型直接上屏。
- **按域名独立保存密钥**：各平台 API Key 按服务商与接口域名分槽存入共享 Keychain，在 Gemini、阿里云百炼、硅基流动、Groq、Mistral、OpenAI 之间来回切换不会互相覆盖密钥。

## 支持的服务商与推荐模型

| 服务商 | 支持模式 | 推荐模型 |
| --- | --- | --- |
| Google Gemini | 实时流式、两段式、单次直出 | `gemini-transcribe-live-1`、`gemini-transcribe-1`、`gemini-3.5-flash-lite` |
| 阿里云百炼 (DashScope) | 实时流式、两段式、单次直出 | `qwen-audio-4-asr-streaming`、`qwen3-asr-flash-realtime`、`qwen-audio-4-asr`、`qwen-flash` |
| 硅基流动 (SiliconFlow) | 两段式 | `FunAudioLLM/SenseVoiceSmall` + `Qwen/Qwen2.5-7B-Instruct` |
| Groq / Mistral / OpenAI / 兼容接口 | 两段式、单次直出（OpenAI） | `whisper-large-v3-turbo` + `openai/gpt-oss-20b`、`voxtral-mini-latest`、`gpt-4o-mini-transcribe` |

## 使用限制与前置条件

- **定位**：Voket 面向有 Xcode 环境、自行签名安装到个人 iPhone 的开发者，不提供托管后端，也不内置任何 API Key。
- **编译环境**：iOS 18.0 及以上 iPhone、macOS + Xcode 16+（重新生成工程文件需安装 `xcodegen`），以及支持签发 App Groups 与 Keychain Access Groups 的 Apple 开发者账号。
- **必须开启「允许完全访问」**：受 iOS 键盘沙盒限制，添加键盘后必须在 `系统设置 -> 通用 -> 键盘 -> 键盘 -> Voket` 中开启 **允许完全访问**，否则键盘扩展无法发起网络请求或使用 WebKit 麦克风收音。
- **单次时长上限**：为严格遵守 iOS 键盘扩展进程内存配额，单次连续录音上限设为 120 秒（约 `3.84 MB` 原始 PCM 缓冲），达到上限自动停录提交。

## 本地编译与安装

1. 克隆仓库并创建本地签名配置文件（已被 `.gitignore` 忽略，不会提交到 Git）：

```bash
cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
```

编辑 `Config/LocalSigning.xcconfig`，填入你的 10 位 Apple 开发者 `DEVELOPMENT_TEAM` 与自定义反向域名 `VOKET_BUNDLE_PREFIX`（例如 `dev.yourname`）。

2. 生成 Xcode 工程并运行核心单元测试：

```bash
xcodegen generate
xcodebuild test -project Voket.xcodeproj -scheme VoketCoreTests -destination 'platform=macOS'
```

3. 用 Xcode 打开 `Voket.xcodeproj`，选择连接好的 iPhone 运行 `Voket` Scheme 安装到真机。

4. 手机端首次启用：
   - 打开 **Voket** 主应用，授予麦克风权限，点选要用的服务商并粘贴 API Key 测试连通性。
   - 打开 **系统设置 -> 通用 -> 键盘 -> 键盘 -> 添加新键盘**，选择 **Voket**，再点进 **Voket** 开启 **允许完全访问**。

## 隐私说明

Voket 不包含账号体系、统计埋点或中转服务器。录音与转写文本仅从你的手机直连你所填写的云端 API 端点；API Key 仅保存在本机 iOS Keychain（`AfterFirstUnlockThisDeviceOnly`）。弱网暂存的单条待重试录音在上屏成功、清空历史或满 15 分钟后立即物理删除。

## 开源协议

基于 [GNU General Public License v3.0 (GPL-3.0)](LICENSE) 开源。第三方参考说明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
