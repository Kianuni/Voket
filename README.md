<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/voket-logo-dark.svg">
    <img src="docs/voket-logo-light.svg" width="196" alt="Voket">
  </picture>
</p>

<p align="center">
  <strong>自备 API Key 的开源 iOS 语音键盘，在键盘里直接录音打字，不跳 App。</strong>
</p>

<p align="center">
  <a href="https://github.com/Kianuni/Voket/releases/download/v1.3.4/Voket-v1.3.4-unsigned.ipa"><img src="docs/download-ipa-zh.svg" width="268" height="46" alt="下载 Voket 1.3.4 自签名 IPA"></a><br>
  <sub>iOS 18+ · iPhone · 无签名 IPA 供自签安装 · <a href="#快速开始">安装说明</a></sub>
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="#隐私说明">隐私说明</a> ·
  <a href="#支持的服务商">支持的服务商</a> ·
  <a href="https://github.com/Kianuni/Voket/releases">版本发布</a> ·
  <a href="README.en.md">English</a>
</p>

Voket 是一个开源的 iPhone 语音键盘。你可以直接在任意输入框里录音转文字，不用跳转到主 App。语音会从手机直连发往你自己配置的云端语音和大模型接口，没有中转服务器。

## 快速开始

### 方式一：下载 IPA 自签安装

1. 前往 [Releases](https://github.com/Kianuni/Voket/releases/tag/v1.3.4) 下载 `Voket-v1.3.4-unsigned.ipa`。
2. 使用支持 App Group 的证书或工具重签安装（如个人 Apple 开发者证书、付费自签证书配合 Feather / ESign / Sideloadly，或 TrollStore）。免费 7 天 Apple ID 会被系统去掉 App Group 权限，主 App 和键盘之间无法同步配置。
3. 重签时改了 Bundle ID 或 Team ID 也能直接用，程序会自动适配，不需要手动修改配置文件。

### 方式二：用 Xcode 编译

1. 克隆仓库并复制本地签名配置（已加入 `.gitignore`，不会提交）：
   ```bash
   cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
   ```
2. 在 `Config/LocalSigning.xcconfig` 里填入你的 `DEVELOPMENT_TEAM` 和唯一的 `VOKET_BUNDLE_PREFIX`（例如 `com.yourname`）。
3. 用 Xcode 16+ 打开 `Voket.xcodeproj`，选择 `Voket` 编译安装到 iPhone。

### 首次启用

1. 打开 `系统设置 -> 通用 -> 键盘 -> 键盘 -> 添加新键盘`，添加 **Voket**，并开启 **允许完全访问**。
2. 打开 **Voket** 授予麦克风权限，选好服务商并填入 API Key，点「测试」通过后就能在键盘里直接使用。

## 主要功能

- **键盘内直接录音**：在聊天框、搜索栏或备忘录里点一下或按住麦克风就能说话，不用来回切 App。按住时左滑取消，上滑锁定免提，在发送或搜索框里右滑可直接发出。
- **三种识别模式**：右上角按钮可切换当前服务商支持的模式（实时流式边说边出字、两段式先转写再去口癖整理、单次直出）。两段式如果把你的话改偏了，顶栏会出现 4 秒「用原话」按钮，点一下换回原始转写。
- **开口改字与改上一句**：选中任意文字后直接说话就能改写；刚说完觉得不满意，也不用拖选区，按住左下角撤销键就能口头修改或翻译上一句，轻点撤销键则撤回整句。
- **半高键盘与常用手势**：高度约为系统键盘的一半，少挡屏幕。按住空格键或在顶栏空白处左右滑可移动光标；长按退格键先逐字连删，按满 1 秒清空光标前文字（点撤销可恢复）。
- **断网保留与一键重试**：弱网、断网或接口报错时，这次录音会在本机暂存 15 分钟，顶栏出现「重试」按钮，恢复网络后点一下就能重新识别，不用重说。
- **热词、语音短语与费用记录**：支持逐条添加专有名词和常见误听纠错（例如 `压某 -> YAML`）；支持最多 32 条本地语音短语，说出设定口令直接插入邮箱、地址等固定文本，不发给整理模型；本机保存最近 25 条记录，并按平台官方定价估算累计花费。

## 隐私说明

| 数据 | 处理方式 |
| --- | --- |
| 录音与转写文字 | 从你的手机直连发往你选定的云端 API，不留本地网络缓存和 Cookie。 |
| API Key | 只保存在本机 iOS 钥匙串里，仅 Voket 主 App 和键盘之间共享。 |
| 历史与失败录音 | 只存在本机。历史保留最近 25 条；失败录音最多保留 15 分钟，下次听写成功或过期后自动删除，也可在「历史与用量」里手动清空。 |
| 自有服务器与统计 | 无。没有中转服务器，没有统计 SDK，也不内置任何 API Key。 |

## 支持的服务商

| 服务商 | 支持模式 | 常用模型 |
| --- | --- | --- |
| Google Gemini | 实时流式、两段式、单次直出 | `gemini-transcribe-live-1`、`gemini-transcribe-1`、`gemini-3.5-flash-lite`、`gemini-helium` |
| 阿里云百炼 | 实时流式、两段式、单次直出 | `qwen-audio-4-asr-streaming`、`qwen3-asr-flash-realtime`、`qwen-audio-4-asr`、`qwen-flash`、`qwen3-omni-flash`（兼容 `*.maas.aliyuncs.com`） |
| 硅基流动 | 两段式 | `FunAudioLLM/SenseVoiceSmall` + `Qwen/Qwen2.5-7B-Instruct` |
| Groq / Mistral / OpenAI / 兼容接口 | 两段式、单次直出（OpenAI） | `whisper-large-v3-turbo`、`voxtral-mini-latest`、`gpt-4o-mini-transcribe`、`gpt-audio-1.5` 等 |

## 使用限制与测试

- 仅支持 iOS 18.0 及以上 iPhone，且必须开启「允许完全访问」，否则系统会阻止键盘录音和联网。
- 单次录音最长 120 秒（到 90 秒会提示），避免超出 iOS 键盘的内存限制。
- 在 macOS 上可直接运行核心单元测试（无需签名）：
  ```bash
  xcodebuild test -project Voket.xcodeproj -scheme VoketCoreTests -destination 'platform=macOS,arch=arm64'
  ```

## 开源协议

本项目基于 **GNU General Public License v3.0 (GPL-3.0)** 开源，详见 [LICENSE](LICENSE) 和 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
