import AVFoundation
import SwiftUI
import UIKit

struct SettingsView: View {
    private enum VendorTab: String, CaseIterable, Identifiable {
        case gemini
        case dashscope
        case siliconFlow
        case otherCompatible

        var id: String { rawValue }

        var title: String {
            switch self {
            case .gemini: "Google Gemini"
            case .dashscope: "阿里云百炼"
            case .siliconFlow: "硅基流动"
            case .otherCompatible: "Groq / 更多"
            }
        }

        var badge: String {
            switch self {
            case .gemini: "流式 SMART"
            case .dashscope: "国内直连流式"
            case .siliconFlow: "国内开源极速"
            case .otherCompatible: "Whisper · Voxtral"
            }
        }
    }

    private enum CompatibleHostPreset: String, CaseIterable, Identifiable {
        case groq
        case mistral
        case openAI
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .groq: "Groq"
            case .mistral: "Mistral Voxtral"
            case .openAI: "OpenAI"
            case .custom: "自定义地址"
            }
        }
    }

    private let store = VoketConfigStore.shared
    private let historyStore = DictationHistoryStore.shared
    private let client = CloudDictationClient()

    @State private var settings: VoketSettings = VoketConfigStore.shared.loadSettings()
    @State private var asrAPIKey: String = ""
    @State private var cleanupAPIKey: String = ""

    @State private var isEditingAPIKey = false
    @State private var revealAPIKey = false
    @State private var showAdvancedOptions = false

    @State private var micPermission = AVAudioApplication.shared.recordPermission
    @State private var testInputText = ""

    @State private var isTestingConnection = false
    @State private var connectionResultMessage = ""
    @State private var connectionResultIsError = false

    @State private var history: [DictationHistoryEntry] = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    heroHeader

                    if micPermission != .granted {
                        onboardingPermissionCard
                    }

                    unifiedEngineAndKeyCard
                    tryKeyboardCard
                    toolsAndSystemCard
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                reloadFromStore()
            }
            .onChange(of: settings) { _, newValue in
                store.saveSettings(newValue)
            }
            .onChange(of: settings.asrProvider) { _, newProvider in
                syncLoadedKeys(provider: newProvider, baseURL: settings.asrBaseURL)
            }
            .onChange(of: settings.asrBaseURL) { _, newBase in
                syncLoadedKeys(provider: settings.asrProvider, baseURL: newBase)
            }
            .onChange(of: settings.cleanupProvider) { _, newProvider in
                let override = store.cleanupOverrideAPIKey()
                cleanupAPIKey = override.isEmpty
                    ? store.apiKey(for: newProvider, baseURL: settings.effectiveCleanupBaseURL)
                    : override
            }
        }
        .tint(.primary)
    }

    // MARK: - 1. Hero Header

    private var heroHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VoketBrandMarkView()
                .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 2) {
                Text("Voket")
                    .font(.system(size: 23, weight: .bold))
                Text(settings.shortStatusBadge)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            HStack(spacing: 5) {
                Circle()
                    .fill(isReadyToDictate ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(isReadyToDictate ? "已就绪" : (micPermission != .granted ? "待授权" : "待填 Key"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
        }
        .padding(.top, 4)
    }

    // MARK: - 2. First-Run Mic Onboarding (Auto-Hides Once Granted)

    private var onboardingPermissionCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.badge.plus")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("需要麦克风权限")
                    .font(.subheadline.weight(.semibold))
                Text("授权后键盘才能在宿主应用内直接免跳转收音")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("立即授权") {
                requestMicPermission()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(Color.primary, in: Capsule())
            .foregroundStyle(Color(.systemBackground))
        }
        .padding(15)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 3. Unified "Select Vendor -> Fill Key -> Pick Mode & Model -> Test" Card

    private var unifiedEngineAndKeyCard: some View {
        let currentTab = activeVendorTab

        return VStack(alignment: .leading, spacing: 14) {
            // Step A: 2x2 Vendor Grid with live key-ready indicator dots
            HStack {
                Text("1. 选择服务商与密钥")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let portalURL = keyPortalURL(for: currentTab) {
                    Link(destination: portalURL) {
                        HStack(spacing: 3) {
                            Text("获取 \(settings.asrShortVendorName) Key")
                            Image(systemName: "arrow.up.right")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    }
                }
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 9), GridItem(.flexible(), spacing: 9)], spacing: 9) {
                ForEach(VendorTab.allCases) { tab in
                    let isSelected = (tab == currentTab)
                    let keyReady = hasSavedKey(for: tab)
                    Button {
                        selectVendorTab(tab)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(tab.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Circle()
                                    .fill(keyReady ? Color.green : Color(.tertiaryLabel))
                                    .frame(width: 7, height: 7)
                            }
                            Text(tab.badge)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(isSelected ? Color(.tertiarySystemGroupedBackground) : Color(.systemBackground).opacity(0.45))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .stroke(isSelected ? Color.primary : Color(.separator).opacity(0.35), lineWidth: isSelected ? 1.5 : 0.7)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // Sub-selector when "Groq / 更多" is active
            if currentTab == .otherCompatible {
                compatibleHostPickerSection
            } else if currentTab == .dashscope {
                dashscopeRegionBar
            }

            // Step B: Inline API Key Row (Auto-expands when missing, compact 1-line summary when saved)
            inlineAPIKeyBox

            Divider()

            // Step C: Pipeline Mode + Recommended Model Chips (Filtered to valid modes for this vendor)
            inlineModeAndModelSection(for: currentTab)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var compatibleHostPickerSection: some View {
        let activeHost = currentCompatibleHost
        return VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(CompatibleHostPreset.allCases) { host in
                        let selected = (host == activeHost)
                        Button {
                            applyCompatibleHost(host)
                        } label: {
                            Text(host.title)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(selected ? Color.primary : Color(.tertiarySystemGroupedBackground))
                                )
                                .foregroundStyle(selected ? Color(.systemBackground) : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if activeHost == .custom {
                TextField("https://api.example.com/v1", text: $settings.asrBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.system(.caption, design: .monospaced))
                    .padding(10)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var dashscopeRegionBar: some View {
        let isIntl = settings.asrBaseURL.lowercased().contains("dashscope-intl")
        return HStack(spacing: 8) {
            Text("接入地域")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            ForEach([("国内北京 (推荐)", "https://dashscope.aliyuncs.com", !isIntl),
                     ("国际新加坡", "https://dashscope-intl.aliyuncs.com", isIntl)], id: \.0) { label, url, active in
                Button {
                    settings.asrBaseURL = url
                    if settings.shareProviderForCleanup {
                        settings.cleanupBaseURL = url
                    }
                    connectionResultMessage = ""
                } label: {
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(active ? Color.primary : Color(.tertiarySystemGroupedBackground)))
                        .foregroundStyle(active ? Color(.systemBackground) : .primary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var inlineAPIKeyBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasAPIKey && !isEditingAPIKey {
                // Compact verified state when key is already saved
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Text("\(settings.asrShortVendorName) Key")
                        .font(.caption.weight(.semibold))
                    Text(maskedKeyPreview(asrAPIKey))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button("换 Key") {
                        withAnimation(.snappy(duration: 0.2)) {
                            isEditingAPIKey = true
                        }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                    connectivityTestButton
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                // Expanded inline editor (shown automatically whenever the selected vendor has no saved key!)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("填写 \(settings.asrShortVendorName) API Key", systemImage: "key.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(hasAPIKey ? Color.primary : Color.orange)
                        Spacer()
                        if !asrAPIKey.isEmpty {
                            Button(revealAPIKey ? "隐藏" : "显示") {
                                revealAPIKey.toggle()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 8) {
                        Group {
                            if revealAPIKey {
                                TextField(keyPlaceholder, text: $asrAPIKey)
                            } else {
                                SecureField(keyPlaceholder, text: $asrAPIKey)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.callout, design: .monospaced))
                        .onChange(of: asrAPIKey) { _, newValue in
                            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            store.setAPIKey(clean, for: settings.asrProvider, baseURL: settings.asrBaseURL)
                        }

                        Button {
                            if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !clip.isEmpty {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                asrAPIKey = clip
                                store.setAPIKey(clip, for: settings.asrProvider, baseURL: settings.asrBaseURL)
                                withAnimation(.snappy(duration: 0.2)) {
                                    isEditingAPIKey = false
                                }
                                runConnectivityTest()
                            }
                        } label: {
                            Text("粘贴并测试")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary, in: Capsule())
                                .foregroundStyle(Color(.systemBackground))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    if hasAPIKey {
                        HStack {
                            Button("完成") {
                                withAnimation(.snappy(duration: 0.2)) {
                                    isEditingAPIKey = false
                                }
                            }
                            .font(.caption.weight(.semibold))

                            Button("清空此 Key", role: .destructive) {
                                asrAPIKey = ""
                                store.setAPIKey("", for: settings.asrProvider, baseURL: settings.asrBaseURL)
                                connectionResultMessage = ""
                            }
                            .font(.caption)
                            .padding(.leading, 8)

                            Spacer()
                            connectivityTestButton
                        }
                    }
                }
                .padding(12)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            }

            if !connectionResultMessage.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: connectionResultIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                    Text(connectionResultMessage)
                        .font(.caption)
                }
                .foregroundStyle(connectionResultIsError ? Color.red : Color.green)
                .padding(.horizontal, 4)
            }
        }
    }

    private var connectivityTestButton: some View {
        Button {
            runConnectivityTest()
        } label: {
            HStack(spacing: 4) {
                if isTestingConnection {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.caption2)
                }
                Text(isTestingConnection ? "测试中" : "测试")
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary, in: Capsule())
            .foregroundStyle(Color(.systemBackground))
        }
        .buttonStyle(.plain)
        .disabled(isTestingConnection || !hasAPIKey)
        .opacity(hasAPIKey ? 1.0 : 0.45)
    }

    @ViewBuilder
    private func inlineModeAndModelSection(for tab: VendorTab) -> some View {
        let supportedModes = availableModes(for: tab)

        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("2. 识别模式与模型")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(modeLatencyHint(for: settings.pipelineMode))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if supportedModes.count > 1 {
                Picker("识别模式", selection: Binding(
                    get: { settings.pipelineMode },
                    set: { switchPipelineMode($0, within: tab) }
                )) {
                    ForEach(supportedModes) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            // Primary ASR / Multimodal Model Chips
            VStack(alignment: .leading, spacing: 6) {
                Text(settings.pipelineMode == .directMultimodal ? "多模态直出模型" : "语音识别模型")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(suggestedASRModels(for: settings.asrProvider, baseURL: settings.asrBaseURL, mode: settings.pipelineMode), id: \.self) { model in
                            modelChip(title: model, isSelected: settings.asrModel == model) {
                                settings.asrModel = model
                                connectionResultMessage = ""
                            }
                        }
                    }
                }
            }

            // Streaming SMART / Disfluency toggle
            if settings.pipelineMode == .realtimeStreaming {
                Toggle(isOn: $settings.enableLiveSmartMode) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("口语顺滑去口癖 (SMART)")
                            .font(.footnote.weight(.medium))
                        Text("流式识别时自动过滤“嗯、呃、那个”并补齐自然标点")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // Stage 2 Cleanup Model Chips when in Two-Stage mode
            if settings.pipelineMode == .twoStage {
                VStack(alignment: .leading, spacing: 7) {
                    Toggle("第二阶段大模型整理（去改口与排版）", isOn: $settings.enableCleanupInTwoStage)
                        .font(.footnote.weight(.medium))

                    if settings.enableCleanupInTwoStage {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 7) {
                                ForEach(suggestedCleanupModels(for: settings.effectiveCleanupProvider, baseURL: settings.effectiveCleanupBaseURL), id: \.self) { model in
                                    modelChip(title: model, isSelected: settings.cleanupModel == model) {
                                        settings.cleanupModel = model
                                        connectionResultMessage = ""
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Collapsible geek options (custom model IDs, language lock, cross-vendor Stage 2)
            DisclosureGroup(isExpanded: $showAdvancedOptions) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("自定义语音模型 ID")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("输入模型 ID", text: $settings.asrModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.caption, design: .monospaced))
                            .padding(8)
                            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if settings.pipelineMode == .twoStage && settings.enableCleanupInTwoStage {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("自定义整理模型 ID")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            TextField("输入整理模型 ID", text: $settings.cleanupModel)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.caption, design: .monospaced))
                                .padding(8)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        Toggle("整理复用同一服务商与 Key", isOn: $settings.shareProviderForCleanup)
                            .font(.caption)

                        if !settings.shareProviderForCleanup {
                            Picker("整理服务商", selection: $settings.cleanupProvider) {
                                ForEach(CloudProviderKind.allCases) { p in
                                    Text(p.shortName).tag(p)
                                }
                            }
                            .font(.caption)

                            TextField("整理 Base URL", text: $settings.cleanupBaseURL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.caption, design: .monospaced))
                                .padding(8)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            SecureField("整理独立 API Key（留空则读取对应服务商 Key）", text: $cleanupAPIKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.caption, design: .monospaced))
                                .padding(8)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .onChange(of: cleanupAPIKey) { _, val in
                                    store.setCleanupOverrideAPIKey(val.trimmingCharacters(in: .whitespacesAndNewlines))
                                }
                        }
                    }

                    HStack {
                        Text("识别语言偏好")
                            .font(.caption)
                        Spacer()
                        Picker("识别语言偏好", selection: $settings.languageHint) {
                            Text("自动检测").tag("")
                            Text("中文").tag("zh")
                            Text("英文").tag("en")
                            Text("日文").tag("ja")
                        }
                        .labelsHidden()
                    }

                    Toggle("英文单词结尾自动补空格", isOn: $settings.appendTrailingSpaceForLatin)
                        .font(.caption)
                }
                .padding(.top, 8)
            } label: {
                Text("自定义模型 ID 与高级参数")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func modelChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(.caption, design: .monospaced).weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(isSelected ? Color.primary : Color(.tertiarySystemGroupedBackground))
                )
                .foregroundStyle(isSelected ? Color(.systemBackground) : Color.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 4. Interactive Try-It Card (Immediately Below Setup!)

    private var tryKeyboardCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("3. 立即试打")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !testInputText.isEmpty {
                    Button("清空") {
                        testInputText = ""
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                }
            }

            TextField("点此唤起键盘，切到 Voket 开口即打字…", text: $testInputText, axis: .vertical)
                .lineLimit(2...5)
                .font(.body)
                .padding(12)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            Text("提示：选中已输入的文字再点麦克风说话，可直接触发「开口改字」。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 5. Secondary Tools (Vocabulary, History, System Keyboard Jump)

    private var toolsAndSystemCard: some View {
        let vocabDetail = settings.parsedVocabularyDetail
        let vocabSubtitle: String = {
            if vocabDetail.isEmpty {
                return "支持专词与「错词 -> 正确词」映射"
            }
            if vocabDetail.mappings.isEmpty {
                return "已配置 \(vocabDetail.asrTerms.count) 个专属热词"
            }
            return "已配置 \(vocabDetail.asrTerms.count) 个热词 · \(vocabDetail.mappings.count) 条纠错映射"
        }()

        let totalTok = history.compactMap(\.totalTokens).reduce(0, +)
        let historySubtitle: String = {
            if history.isEmpty { return "查看每次识别耗时与 Token 明细" }
            if totalTok > 0 { return "最近 \(history.count) 条 · 累计 \(totalTok) tok" }
            return "最近 \(history.count) 条记录"
        }()

        return VStack(spacing: 0) {
            NavigationLink {
                PromptAndVocabularyView(settings: $settings)
            } label: {
                toolRow(
                    icon: "character.book.closed.fill",
                    title: "热词词典与整理规则",
                    subtitle: vocabSubtitle
                )
            }

            Divider().padding(.leading, 48)

            NavigationLink {
                HistoryDetailView(history: $history, historyStore: historyStore)
            } label: {
                toolRow(
                    icon: "clock.arrow.circlepath",
                    title: "历史记录与用量",
                    subtitle: historySubtitle
                )
            }

            Divider().padding(.leading, 48)

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                toolRow(
                    icon: "keyboard.fill",
                    title: "系统键盘与完全访问设置",
                    subtitle: "设置 → 通用 → 键盘 → 开启「允许完全访问」",
                    trailingIcon: "arrow.up.right"
                )
            }
            .buttonStyle(.plain)
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func toolRow(icon: String, title: String, subtitle: String, trailingIcon: String = "chevron.right") -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Image(systemName: trailingIcon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }

    // MARK: - State & Routing Helpers

    private var activeVendorTab: VendorTab {
        switch settings.asrProvider {
        case .gemini:
            return .gemini
        case .dashscope:
            return .dashscope
        case .openAICompatible:
            return settings.asrBaseURL.lowercased().contains("siliconflow") ? .siliconFlow : .otherCompatible
        }
    }

    private var currentCompatibleHost: CompatibleHostPreset {
        let lower = settings.asrBaseURL.lowercased()
        if lower.contains("groq.com") { return .groq }
        if lower.contains("mistral.ai") { return .mistral }
        if lower.contains("openai.com") { return .openAI }
        return .custom
    }

    private var hasAPIKey: Bool {
        !asrAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isReadyToDictate: Bool {
        micPermission == .granted && hasAPIKey
    }

    private var keyPlaceholder: String {
        switch activeVendorTab {
        case .gemini: "粘贴 AIza... 密钥"
        case .dashscope: "粘贴百炼 sk-... 密钥"
        case .siliconFlow: "粘贴硅基流动 sk-... 密钥"
        case .otherCompatible: "粘贴对应平台 API Key"
        }
    }

    private func hasSavedKey(for tab: VendorTab) -> Bool {
        switch tab {
        case .gemini:
            return !store.apiKey(for: .gemini, baseURL: "https://generativelanguage.googleapis.com").isEmpty
        case .dashscope:
            return !store.apiKey(for: .dashscope, baseURL: "https://dashscope.aliyuncs.com").isEmpty
        case .siliconFlow:
            return !store.apiKey(for: .openAICompatible, baseURL: "https://api.siliconflow.cn/v1").isEmpty
        case .otherCompatible:
            let candidates = [
                "https://api.groq.com/openai/v1",
                "https://api.mistral.ai/v1",
                "https://api.openai.com/v1",
                settings.asrBaseURL,
            ]
            return candidates.contains { !store.apiKey(for: .openAICompatible, baseURL: $0).isEmpty }
        }
    }

    private func keyPortalURL(for tab: VendorTab) -> URL? {
        switch tab {
        case .gemini:
            return URL(string: "https://aistudio.google.com/api-keys")
        case .dashscope:
            return URL(string: "https://bailian.console.aliyun.com/?tab=model#/api-key")
        case .siliconFlow:
            return URL(string: "https://cloud.siliconflow.cn/account/ak")
        case .otherCompatible:
            switch currentCompatibleHost {
            case .groq: return URL(string: "https://console.groq.com/keys")
            case .mistral: return URL(string: "https://console.mistral.ai/api-keys")
            case .openAI: return URL(string: "https://platform.openai.com/api-keys")
            case .custom: return nil
            }
        }
    }

    private func selectVendorTab(_ tab: VendorTab) {
        guard tab != activeVendorTab else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connectionResultMessage = ""

        switch tab {
        case .gemini:
            settings.applyPreset(.geminiLiveStream)
        case .dashscope:
            settings.applyPreset(.dashscopeLiveStream)
        case .siliconFlow:
            settings.applyPreset(.siliconFlowSenseVoice)
        case .otherCompatible:
            settings.applyPreset(.groqFast)
        }

        syncLoadedKeys(provider: settings.asrProvider, baseURL: settings.asrBaseURL)
    }

    private func applyCompatibleHost(_ host: CompatibleHostPreset) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connectionResultMessage = ""
        switch host {
        case .groq:
            settings.applyPreset(.groqFast)
        case .mistral:
            settings.pipelineMode = .twoStage
            settings.asrProvider = .openAICompatible
            settings.asrBaseURL = "https://api.mistral.ai/v1"
            settings.asrModel = "voxtral-mini-latest"
            settings.shareProviderForCleanup = true
            settings.cleanupProvider = .openAICompatible
            settings.cleanupBaseURL = "https://api.mistral.ai/v1"
            settings.cleanupModel = "ministral-8b-latest"
        case .openAI:
            settings.applyPreset(.openAI)
        case .custom:
            settings.pipelineMode = .twoStage
            settings.asrProvider = .openAICompatible
            if settings.asrBaseURL.contains("groq.com")
                || settings.asrBaseURL.contains("mistral.ai")
                || settings.asrBaseURL.contains("openai.com")
                || settings.asrBaseURL.contains("siliconflow") {
                settings.asrBaseURL = ""
            }
        }
        syncLoadedKeys(provider: settings.asrProvider, baseURL: settings.asrBaseURL)
    }

    private func availableModes(for tab: VendorTab) -> [PipelineMode] {
        switch tab {
        case .gemini, .dashscope:
            return [.realtimeStreaming, .twoStage, .directMultimodal]
        case .siliconFlow:
            return [.twoStage]
        case .otherCompatible:
            return currentCompatibleHost == .openAI ? [.twoStage, .directMultimodal] : [.twoStage]
        }
    }

    private func switchPipelineMode(_ newMode: PipelineMode, within tab: VendorTab) {
        connectionResultMessage = ""
        settings.pipelineMode = newMode
        switch tab {
        case .gemini:
            switch newMode {
            case .realtimeStreaming:
                settings.asrModel = "gemini-transcribe-live-1"
            case .directMultimodal:
                settings.asrModel = "gemini-3.5-flash-lite"
            case .twoStage:
                settings.asrModel = "gemini-transcribe-1"
                settings.enableCleanupInTwoStage = true
                if settings.cleanupModel.isEmpty { settings.cleanupModel = "gemini-3.5-flash-lite" }
            }
        case .dashscope:
            switch newMode {
            case .realtimeStreaming:
                settings.asrModel = "qwen-audio-4-asr-streaming"
            case .directMultimodal:
                settings.asrModel = "qwen3-omni-flash"
            case .twoStage:
                settings.asrModel = "qwen-audio-4-asr"
                settings.enableCleanupInTwoStage = true
                if settings.cleanupModel.isEmpty || settings.cleanupModel.lowercased() == "qwen-turbo" {
                    settings.cleanupModel = "qwen-flash"
                }
            }
        case .siliconFlow:
            settings.pipelineMode = .twoStage
            settings.asrModel = "FunAudioLLM/SenseVoiceSmall"
            settings.cleanupModel = "Qwen/Qwen2.5-7B-Instruct"
        case .otherCompatible:
            if newMode == .directMultimodal {
                settings.asrModel = "gpt-audio-1.5"
            } else if settings.asrModel.contains("audio-preview") || settings.asrModel.hasPrefix("gpt-audio") {
                settings.asrModel = "gpt-4o-mini-transcribe"
            }
        }
    }

    private func modeLatencyHint(for mode: PipelineMode) -> String {
        switch mode {
        case .realtimeStreaming: "边说边算 · 松手秒出"
        case .twoStage: "转写 + 大模型强改口"
        case .directMultimodal: "音频单次直传成稿"
        }
    }

    private func suggestedASRModels(for provider: CloudProviderKind, baseURL: String, mode: PipelineMode) -> [String] {
        switch provider {
        case .gemini:
            switch mode {
            case .realtimeStreaming: return ["gemini-transcribe-live-1"]
            case .directMultimodal: return ["gemini-3.5-flash-lite", "gemini-helium", "gemini-transcribe-1"]
            case .twoStage: return ["gemini-transcribe-1", "gemini-3.5-flash-lite"]
            }
        case .dashscope:
            switch mode {
            case .realtimeStreaming: return ["qwen-audio-4-asr-streaming", "qwen3-asr-flash-realtime"]
            case .directMultimodal: return ["qwen3-omni-flash", "qwen-audio-4-asr", "qwen3-asr-flash"]
            case .twoStage: return ["qwen-audio-4-asr", "qwen3-asr-flash"]
            }
        case .openAICompatible:
            if mode == .directMultimodal {
                return ["gpt-audio-1.5"]
            }
            let lower = baseURL.lowercased()
            if lower.contains("siliconflow") {
                return ["FunAudioLLM/SenseVoiceSmall", "TeleAI/TeleSpeechASR"]
            }
            if lower.contains("groq.com") {
                return ["whisper-large-v3-turbo", "whisper-large-v3"]
            }
            if lower.contains("mistral.ai") {
                return ["voxtral-mini-latest"]
            }
            if lower.contains("openai.com") {
                return ["gpt-4o-mini-transcribe", "gpt-4o-transcribe"]
            }
            return ["whisper-large-v3-turbo", "FunAudioLLM/SenseVoiceSmall", "voxtral-mini-latest", "gpt-4o-mini-transcribe"]
        }
    }

    private func suggestedCleanupModels(for provider: CloudProviderKind, baseURL: String) -> [String] {
        switch provider {
        case .gemini:
            return ["gemini-3.5-flash-lite", "gemini-helium"]
        case .dashscope:
            return ["qwen-flash", "qwen-plus", "qwen3.8-flash"]
        case .openAICompatible:
            let lower = baseURL.lowercased()
            if lower.contains("siliconflow") {
                return ["Qwen/Qwen2.5-7B-Instruct", "Qwen/Qwen2.5-32B-Instruct"]
            }
            if lower.contains("groq.com") {
                return ["openai/gpt-oss-20b", "qwen/qwen3.8-27b", "openai/gpt-oss-120b"]
            }
            if lower.contains("mistral.ai") {
                return ["ministral-8b-latest", "mistral-small-latest"]
            }
            if lower.contains("openai.com") {
                return ["gpt-4o-mini"]
            }
            return ["Qwen/Qwen2.5-7B-Instruct", "openai/gpt-oss-20b", "gpt-4o-mini"]
        }
    }

    private func maskedKeyPreview(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 10 else { return "••••" }
        return "\(trimmed.prefix(4))••••\(trimmed.suffix(4))"
    }

    private func syncLoadedKeys(provider: CloudProviderKind, baseURL: String) {
        let loaded = store.apiKey(for: provider, baseURL: baseURL)
        asrAPIKey = loaded
        isEditingAPIKey = loaded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let override = store.cleanupOverrideAPIKey()
        cleanupAPIKey = override.isEmpty
            ? store.apiKey(for: settings.cleanupProvider, baseURL: settings.effectiveCleanupBaseURL)
            : override
    }

    private func reloadFromStore() {
        settings = store.loadSettings()
        syncLoadedKeys(provider: settings.asrProvider, baseURL: settings.asrBaseURL)
        micPermission = AVAudioApplication.shared.recordPermission
        history = historyStore.loadEntries()
    }

    private func requestMicPermission() {
        AVAudioApplication.requestRecordPermission { _ in
            Task { @MainActor in
                micPermission = AVAudioApplication.shared.recordPermission
            }
        }
    }

    private func runConnectivityTest() {
        isTestingConnection = true
        connectionResultMessage = ""
        connectionResultIsError = false
        let currentSettings = settings
        let keys = store.resolvedAPIKeys(for: currentSettings)

        Task {
            let start = ContinuousClock.now
            do {
                let message = try await client.testConnectivity(settings: currentSettings, keys: keys)
                let elapsed = start.duration(to: .now)
                let sec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                await MainActor.run {
                    isTestingConnection = false
                    connectionResultIsError = false
                    isEditingAPIKey = false
                    connectionResultMessage = String(format: "%@ (%.2fs)", message, sec)
                }
            } catch {
                await MainActor.run {
                    isTestingConnection = false
                    connectionResultIsError = true
                    connectionResultMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Sub-Page 1: Custom Vocabulary & Cleanup Prompt

private struct PromptAndVocabularyView: View {
    @Binding var settings: VoketSettings

    var body: some View {
        Form {
            Section {
                TextEditor(text: $settings.customVocabularyText)
                    .frame(minHeight: 130)
                    .font(.footnote)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                HStack {
                    Text("专属热词与误听纠错映射")
                    Spacer()
                    Text("已解析 \(settings.parsedVocabulary.count) 词")
                        .font(.caption)
                }
            } footer: {
                Text("支持专词（如 SwiftPM）与误听纠错映射（如 压某 -> YAML），可用换行、逗号或分号分隔；ASR 热词仅注入右侧正确写法，整理模型同时获取纠错对照。")
            }

            Section {
                TextEditor(text: $settings.cleanupPrompt)
                    .frame(minHeight: 170)
                    .font(.footnote)
                Button("恢复默认整理提示词") {
                    settings.cleanupPrompt = VoketSettings.defaultCleanupPrompt
                }
            } header: {
                Text("整理系统提示词（单次直出与两段式生效）")
            }
        }
        .navigationTitle("热词与整理规则")
    }
}

// MARK: - Sub-Page 2: Full History & Token Breakdown

private struct HistoryDetailView: View {
    @Binding var history: [DictationHistoryEntry]
    let historyStore: DictationHistoryStore
    @State private var totals: CumulativeUsageTotals = .zero

    var body: some View {
        List {
            if totals.recordCount > 0 || !history.isEmpty {
                Section {
                    LabeledContent("累计记录条数", value: "\(totals.recordCount) 条")
                    LabeledContent("累计语音时长", value: formatDuration(totals.totalAudioSeconds))
                    LabeledContent("累计消耗 Token", value: "\(totals.totalTokens) tok")
                    LabeledContent(
                        "预估累计费用",
                        value: totals.totalCost.formatted(
                            zeroLabel: totals.successCount > 0 ? "免费" : "¥0.00"
                        )
                    )
                } footer: {
                    Text("按各服务商官方标准刊例价估算（含语音时长与文本 Token，不含新人免费额度或折扣），失败记录不计费。")
                }
            }

            Section("明细") {
                if history.isEmpty {
                    Text("暂无记录")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(history) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(item.providerSummary)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(formatMetrics(item))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let detailLine = formatUsageAndCost(item) {
                                Text(detailLine)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            if let error = item.errorMessage, !error.isEmpty {
                                Text(error)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                            } else {
                                Text(item.finalText)
                                    .font(.subheadline)
                                    .textSelection(.enabled)
                                if !item.rawTranscript.isEmpty && item.rawTranscript != item.finalText {
                                    Text("原句：\(item.rawTranscript)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .contextMenu {
                            if !item.finalText.isEmpty {
                                Button("复制结果") {
                                    UIPasteboard.general.string = item.finalText
                                }
                            }
                        }
                    }
                }
            }

            if !history.isEmpty || totals.recordCount > 0 {
                Section {
                    Button("清空历史记录", role: .destructive) {
                        historyStore.clear()
                        history = []
                        totals = .zero
                    }
                }
            }
        }
        .navigationTitle("历史与用量")
        .onAppear {
            refreshData()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新") {
                    refreshData()
                }
            }
        }
    }

    private func refreshData() {
        history = historyStore.loadEntries()
        totals = historyStore.loadTotals()
    }

    private func formatDuration(_ seconds: Double) -> String {
        if seconds < 60 {
            return String(format: "%.1f 秒", seconds)
        }
        let mins = Int(seconds) / 60
        let rem = seconds - Double(mins * 60)
        return String(format: "%d 分 %.0f 秒", mins, rem)
    }

    private func formatMetrics(_ entry: DictationHistoryEntry) -> String {
        let audio = String(format: "%.1fs语音", entry.audioSeconds)
        let total = String(format: "%.2fs", Double(entry.totalMs) / 1000.0)
        if entry.cleanupMs > 0 {
            let asr = String(format: "%.2f", Double(entry.asrMs) / 1000.0)
            let clean = String(format: "%.2f", Double(entry.cleanupMs) / 1000.0)
            return "\(audio) · \(asr)+\(clean)s"
        }
        return "\(audio) · \(total)"
    }

    private func formatUsageAndCost(_ entry: DictationHistoryEntry) -> String? {
        if let err = entry.errorMessage, !err.isEmpty { return nil }
        var segments: [String] = []
        if let total = entry.totalTokens, total > 0 {
            let input = entry.inputTokens ?? 0
            let output = entry.outputTokens ?? 0
            let thought = entry.thoughtTokens ?? 0
            if thought > 0 {
                segments.append("\(total) tok（入 \(input) · 思 \(thought) · 出 \(output)）")
            } else {
                segments.append("\(total) tok（入 \(input) · 出 \(output)）")
            }
        }
        let cost = entry.resolvedCost
        let costText = cost.formatted(zeroLabel: "免费", prefix: "≈ ")
        segments.append(costText)
        return segments.joined(separator: " · ")
    }
}

// MARK: - Icon B Vector Brand Mark (Isometric Cascading Smoked-to-Frosted Glass Panes)

private struct VoketBrandMarkView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.98, green: 0.985, blue: 0.995),
                            Color(red: 0.91, green: 0.925, blue: 0.95),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.black.opacity(0.09), lineWidth: 0.7)
                )

            // Three cascading isometric glass rhombus panes (bottom smoked obsidian -> slate -> frosted ice top)
            ZStack {
                IsometricPaneShape()
                    .fill(Color(red: 0.16, green: 0.18, blue: 0.21).opacity(0.88))
                    .frame(width: 22, height: 13)
                    .offset(x: -2.6, y: 4.8)

                IsometricPaneShape()
                    .fill(Color(red: 0.44, green: 0.48, blue: 0.53).opacity(0.72))
                    .overlay(IsometricPaneShape().stroke(Color.white.opacity(0.55), lineWidth: 0.6))
                    .frame(width: 22, height: 13)
                    .offset(x: 0, y: 0)

                IsometricPaneShape()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.92), Color(red: 0.86, green: 0.89, blue: 0.93).opacity(0.78)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(IsometricPaneShape().stroke(Color.white.opacity(0.95), lineWidth: 0.8))
                    .shadow(color: Color.black.opacity(0.10), radius: 1.5, x: 0, y: 1)
                    .frame(width: 22, height: 13)
                    .offset(x: 2.6, y: -4.8)
            }
        }
    }
}

private struct IsometricPaneShape: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let hw = rect.width * 0.48
        let hh = rect.height * 0.46
        let top = CGPoint(x: cx, y: cy - hh)
        let right = CGPoint(x: cx + hw, y: cy)
        let bottom = CGPoint(x: cx, y: cy + hh)
        let left = CGPoint(x: cx - hw, y: cy)

        var p = Path()
        p.move(to: CGPoint(x: (left.x + top.x) / 2, y: (left.y + top.y) / 2))
        p.addQuadCurve(to: CGPoint(x: (top.x + right.x) / 2, y: (top.y + right.y) / 2), control: top)
        p.addQuadCurve(to: CGPoint(x: (right.x + bottom.x) / 2, y: (right.y + bottom.y) / 2), control: right)
        p.addQuadCurve(to: CGPoint(x: (bottom.x + left.x) / 2, y: (bottom.y + left.y) / 2), control: bottom)
        p.addQuadCurve(to: CGPoint(x: (left.x + top.x) / 2, y: (left.y + top.y) / 2), control: left)
        p.closeSubpath()
        return p
    }
}
