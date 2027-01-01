import AVFoundation
import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var vm = SettingsViewModel()

    var body: some View {
        @Bindable var vm = vm

        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    heroHeader

                    if vm.micPermission != .granted {
                        onboardingPermissionCard
                    }

                    unifiedEngineAndKeyCard(vm: $vm)
                    tryKeyboardCard(vm: $vm)
                    toolsAndSystemCard(vm: $vm)
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                vm.reloadFromStore()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    vm.reloadFromStore()
                }
            }
            .onChange(of: vm.settings) { _, _ in
                vm.persistSettings()
            }
            .onChange(of: vm.settings.asrProvider) { _, newProvider in
                vm.syncLoadedKeys(provider: newProvider, baseURL: vm.settings.asrBaseURL)
            }
            .onChange(of: vm.settings.asrBaseURL) { _, newBase in
                vm.syncLoadedKeys(provider: vm.settings.asrProvider, baseURL: newBase)
            }
            .onChange(of: vm.settings.cleanupProvider) { _, _ in
                vm.syncCleanupKey()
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
                Text(vm.settings.shortStatusBadge)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            HStack(spacing: 5) {
                Circle()
                    .fill(vm.isReadyToDictate ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(vm.isReadyToDictate ? "已就绪" : (vm.micPermission != .granted ? "待授权" : "待填 Key"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
        }
        .padding(.top, 4)
    }

    // MARK: - 2. First-Run Mic Onboarding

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
                vm.requestMicPermission()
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

    private func unifiedEngineAndKeyCard(vm: Bindable<SettingsViewModel>) -> some View {
        let currentTab = self.vm.activeVendorTab

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("1. 选择服务商与密钥")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let portalURL = self.vm.keyPortalURL(for: currentTab) {
                    Link(destination: portalURL) {
                        HStack(spacing: 3) {
                            Text("获取 \(self.vm.settings.asrShortVendorName) Key")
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
                    let keyReady = self.vm.hasSavedKey(for: tab)
                    Button {
                        self.vm.selectVendorTab(tab)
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

            if currentTab == .otherCompatible {
                compatibleHostPickerSection(vm: vm)
            } else if currentTab == .dashscope {
                dashscopeRegionBar
            }

            inlineAPIKeyBox(vm: vm)

            Divider()

            inlineModeAndModelSection(for: currentTab, vm: vm)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func compatibleHostPickerSection(vm: Bindable<SettingsViewModel>) -> some View {
        let activeHost = self.vm.currentCompatibleHost
        return VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(CompatibleHostPreset.allCases) { host in
                        let selected = (host == activeHost)
                        Button {
                            self.vm.applyCompatibleHost(host)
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
                TextField("https://api.example.com/v1", text: vm.settings.asrBaseURL)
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
        let isIntl = vm.settings.asrBaseURL.lowercased().contains("dashscope-intl")
        return HStack(spacing: 8) {
            Text("接入地域")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            ForEach([("国内北京 (推荐)", "https://dashscope.aliyuncs.com", !isIntl),
                     ("国际新加坡", "https://dashscope-intl.aliyuncs.com", isIntl)], id: \.0) { label, url, active in
                Button {
                    vm.selectDashScopeBaseURL(url)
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

    private func inlineAPIKeyBox(vm: Bindable<SettingsViewModel>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if self.vm.hasAPIKey && !self.vm.isEditingAPIKey {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Text("\(self.vm.settings.asrShortVendorName) Key")
                        .font(.caption.weight(.semibold))
                    Text(self.vm.maskedKeyPreview(self.vm.asrAPIKey))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button("换 Key") {
                        withAnimation(.snappy(duration: 0.2)) {
                            self.vm.isEditingAPIKey = true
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("填写 \(self.vm.settings.asrShortVendorName) API Key", systemImage: "key.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(self.vm.hasAPIKey ? Color.primary : Color.orange)
                        Spacer()
                        if !self.vm.asrAPIKey.isEmpty {
                            Button(self.vm.revealAPIKey ? "隐藏" : "显示") {
                                self.vm.revealAPIKey.toggle()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 8) {
                        Group {
                            if self.vm.revealAPIKey {
                                TextField(self.vm.keyPlaceholder, text: vm.asrAPIKey)
                            } else {
                                SecureField(self.vm.keyPlaceholder, text: vm.asrAPIKey)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.callout, design: .monospaced))
                        .onChange(of: self.vm.asrAPIKey) { _, newValue in
                            self.vm.saveASRAPIKey(newValue)
                        }

                        Button {
                            if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !clip.isEmpty {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                self.vm.asrAPIKey = clip
                                self.vm.saveASRAPIKey(clip)
                                withAnimation(.snappy(duration: 0.2)) {
                                    self.vm.isEditingAPIKey = false
                                }
                                self.vm.runConnectivityTest()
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

                    if self.vm.hasAPIKey {
                        HStack {
                            Button("完成") {
                                withAnimation(.snappy(duration: 0.2)) {
                                    self.vm.isEditingAPIKey = false
                                }
                            }
                            .font(.caption.weight(.semibold))

                            Button("清空此 Key", role: .destructive) {
                                self.vm.clearCurrentAPIKey()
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

            if !self.vm.connectionResultMessage.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: self.vm.connectionResultIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                    Text(self.vm.connectionResultMessage)
                        .font(.caption)
                }
                .foregroundStyle(self.vm.connectionResultIsError ? Color.red : Color.green)
                .padding(.horizontal, 4)
            }
        }
    }

    private var connectivityTestButton: some View {
        Button {
            vm.runConnectivityTest()
        } label: {
            HStack(spacing: 4) {
                if vm.isTestingConnection {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.caption2)
                }
                Text(vm.isTestingConnection ? "测试中" : "测试")
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary, in: Capsule())
            .foregroundStyle(Color(.systemBackground))
        }
        .buttonStyle(.plain)
        .disabled(vm.isTestingConnection || !vm.hasAPIKey)
        .opacity(vm.hasAPIKey ? 1.0 : 0.45)
    }

    @ViewBuilder
    private func inlineModeAndModelSection(for tab: VendorTab, vm: Bindable<SettingsViewModel>) -> some View {
        let supportedModes = self.vm.availableModes(for: tab)

        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("2. 识别模式与模型")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(ProviderCatalog.modeLatencyHint(for: self.vm.settings.pipelineMode))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if supportedModes.count > 1 {
                Picker("识别模式", selection: Binding(
                    get: { self.vm.settings.pipelineMode },
                    set: { self.vm.switchPipelineMode($0, within: tab) }
                )) {
                    ForEach(supportedModes) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(self.vm.settings.pipelineMode == .directMultimodal ? "多模态直出模型" : "语音识别模型")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(
                            ProviderCatalog.suggestedASRModels(
                                for: self.vm.settings.asrProvider,
                                baseURL: self.vm.settings.asrBaseURL,
                                mode: self.vm.settings.pipelineMode
                            ),
                            id: \.self
                        ) { model in
                            modelChip(title: model, isSelected: self.vm.settings.asrModel == model) {
                                self.vm.settings.asrModel = model
                                self.vm.connectionResultMessage = ""
                            }
                        }
                    }
                }
            }

            if self.vm.settings.pipelineMode == .realtimeStreaming {
                Toggle(isOn: vm.settings.enableLiveSmartMode) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("口语顺滑去口癖 (SMART)")
                            .font(.footnote.weight(.medium))
                        Text("流式识别时自动过滤“嗯、呃、那个”并补齐自然标点")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.green)
            }

            if self.vm.settings.pipelineMode == .twoStage {
                VStack(alignment: .leading, spacing: 7) {
                    Toggle("第二阶段大模型整理（去改口与排版）", isOn: vm.settings.enableCleanupInTwoStage)
                        .font(.footnote.weight(.medium))
                        .tint(.green)

                    if self.vm.settings.enableCleanupInTwoStage {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 7) {
                                ForEach(
                                    ProviderCatalog.suggestedCleanupModels(
                                        for: self.vm.settings.effectiveCleanupProvider,
                                        baseURL: self.vm.settings.effectiveCleanupBaseURL
                                    ),
                                    id: \.self
                                ) { model in
                                    modelChip(title: model, isSelected: self.vm.settings.cleanupModel == model) {
                                        self.vm.settings.cleanupModel = model
                                        self.vm.connectionResultMessage = ""
                                    }
                                }
                            }
                        }
                    }
                }
            }

            DisclosureGroup(isExpanded: vm.showAdvancedOptions) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("自定义语音模型 ID")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("输入模型 ID", text: vm.settings.asrModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.caption, design: .monospaced))
                            .padding(8)
                            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if self.vm.settings.pipelineMode == .twoStage && self.vm.settings.enableCleanupInTwoStage {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("自定义整理模型 ID")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            TextField("输入整理模型 ID", text: vm.settings.cleanupModel)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.caption, design: .monospaced))
                                .padding(8)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        Toggle("整理复用同一服务商与 Key", isOn: vm.settings.shareProviderForCleanup)
                            .font(.caption)
                            .tint(.green)

                        if !self.vm.settings.shareProviderForCleanup {
                            Picker("整理服务商", selection: vm.settings.cleanupProvider) {
                                ForEach(CloudProviderKind.allCases) { p in
                                    Text(p.shortName).tag(p)
                                }
                            }
                            .font(.caption)

                            TextField("整理 Base URL", text: vm.settings.cleanupBaseURL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.caption, design: .monospaced))
                                .padding(8)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            SecureField("整理独立 API Key（留空则读取对应服务商 Key）", text: vm.cleanupAPIKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.caption, design: .monospaced))
                                .padding(8)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .onChange(of: self.vm.cleanupAPIKey) { _, val in
                                    self.vm.saveCleanupOverrideAPIKey(val)
                                }
                        }
                    }

                    HStack {
                        Text("识别语言偏好")
                            .font(.caption)
                        Spacer()
                        Picker("识别语言偏好", selection: vm.settings.languageHint) {
                            Text("自动检测").tag("")
                            Text("中文").tag("zh")
                            Text("英文").tag("en")
                            Text("日文").tag("ja")
                        }
                        .labelsHidden()
                    }

                    Toggle("英文单词结尾自动补空格", isOn: vm.settings.appendTrailingSpaceForLatin)
                        .font(.caption)
                        .tint(.green)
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

    // MARK: - 4. Interactive Try-It Card

    private func tryKeyboardCard(vm: Bindable<SettingsViewModel>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("3. 立即试打")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !self.vm.testInputText.isEmpty {
                    Button("清空") {
                        self.vm.testInputText = ""
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                }
            }

            TextField("点此唤起键盘，切到 Voket 开口即打字…", text: vm.testInputText, axis: .vertical)
                .lineLimit(2...5)
                .font(.body)
                .padding(12)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 7) {
                gestureTipRow(icon: "waveform", title: "按住说话", detail: "左滑取消 · 上滑锁定 · 搜索/发送框右滑直发")
                gestureTipRow(icon: "arrow.uturn.backward", title: "长按撤销", detail: "免选区改写或翻译上句（选中文字也可开口改）")
                gestureTipRow(icon: "arrow.left.and.right", title: "滑移光标", detail: "按住空格或在顶栏空白处左右滑")
                gestureTipRow(icon: "delete.left", title: "长按退格", detail: "持续连删，按满 1 秒清空前文（点撤销可恢复）")
            }
            .padding(.top, 2)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func gestureTipRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 15, alignment: .center)

            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize()

            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 5. Secondary Tools

    private func toolsAndSystemCard(vm: Bindable<SettingsViewModel>) -> some View {
        let vocabDetail = self.vm.settings.parsedVocabularyDetail
        let vocabSubtitle: String = {
            if vocabDetail.isEmpty {
                return "支持专词与「错词 -> 正确词」映射"
            }
            if vocabDetail.mappings.isEmpty {
                return "已配置 \(vocabDetail.asrTerms.count) 个专属热词"
            }
            return "已配置 \(vocabDetail.asrTerms.count) 个热词 · \(vocabDetail.mappings.count) 条纠错映射"
        }()

        let totals = self.vm.historyTotals
        let historySubtitle: String = {
            if totals.recordCount == 0 && self.vm.history.isEmpty {
                return "查看每次识别耗时与费用明细"
            }
            let count = max(totals.recordCount, self.vm.history.count)
            let costStr = totals.totalCost.formatted(zeroLabel: "")
            if !costStr.isEmpty {
                return "累计 \(count) 条 · 约 \(costStr)"
            }
            if totals.totalTokens > 0 {
                return "累计 \(count) 条 · \(totals.totalTokens) tok"
            }
            return "累计 \(count) 条记录"
        }()

        return VStack(spacing: 0) {
            NavigationLink {
                PromptAndVocabularyView(settings: vm.settings)
            } label: {
                toolRow(
                    icon: "character.book.closed.fill",
                    title: "热词词典与整理规则",
                    subtitle: vocabSubtitle
                )
            }

            Divider().padding(.leading, 48)

            NavigationLink {
                HistoryDetailView(history: vm.history, historyStore: self.vm.historyStore)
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
}
