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
                    versionFooter
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 24)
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
            .onChange(of: vm.settings.cleanupBaseURL) { _, _ in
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
                Text(
                    vm.isReadyToDictate
                        ? VoketL10n.tr("app.status.ready")
                        : (vm.micPermission != .granted
                            ? VoketL10n.tr("app.status.mic_needed")
                            : (!vm.settings.hasValidASREndpoint
                                ? VoketL10n.tr("app.status.url_needed")
                                : VoketL10n.tr("app.status.key_needed")))
                )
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
                Text(VoketL10n.tr("app.permission.title"))
                    .font(.subheadline.weight(.semibold))
                Text(VoketL10n.tr("app.permission.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(VoketL10n.tr("app.permission.allow")) {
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
                Text(VoketL10n.tr("app.section.provider"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let portalURL = self.vm.keyPortalURL(for: currentTab) {
                    Link(destination: portalURL) {
                        HStack(spacing: 3) {
                            Text(VoketL10n.tr("app.link.get_key", self.vm.settings.asrShortVendorName))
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
                if let host = self.vm.settings.resolvedASREndpointHost {
                    Text(VoketL10n.tr("app.endpoint.host_hint", host))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
        }
    }

    private var dashscopeRegionBar: some View {
        let isIntl = vm.settings.asrBaseURL.lowercased().contains("dashscope-intl")
        return HStack(spacing: 8) {
            Text(VoketL10n.tr("app.dashscope.region"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            ForEach([(VoketL10n.tr("app.dashscope.beijing"), "https://dashscope.aliyuncs.com", !isIntl),
                     (VoketL10n.tr("app.dashscope.singapore"), "https://dashscope-intl.aliyuncs.com", isIntl)], id: \.1) { label, url, active in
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
                    Text(VoketL10n.tr("app.key.label", self.vm.settings.asrShortVendorName))
                        .font(.caption.weight(.semibold))
                    Text(self.vm.maskedKeyPreview(self.vm.asrAPIKey))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button(VoketL10n.tr("app.key.change")) {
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
                        Label(VoketL10n.tr("app.key.enter_title", self.vm.settings.asrShortVendorName), systemImage: "key.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(self.vm.hasAPIKey ? Color.primary : Color.orange)
                        Spacer()
                        if !self.vm.asrAPIKey.isEmpty {
                            Button(VoketL10n.tr(self.vm.revealAPIKey ? "app.key.hide" : "app.key.show")) {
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
                            Text(VoketL10n.tr("app.key.paste_and_test"))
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
                            Button(VoketL10n.tr("app.key.done")) {
                                withAnimation(.snappy(duration: 0.2)) {
                                    self.vm.isEditingAPIKey = false
                                }
                            }
                            .font(.caption.weight(.semibold))

                            Button(VoketL10n.tr("app.key.clear"), role: .destructive) {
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
                Text(VoketL10n.tr(vm.isTestingConnection ? "app.key.testing" : "app.key.test"))
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary, in: Capsule())
            .foregroundStyle(Color(.systemBackground))
        }
        .buttonStyle(.plain)
        .disabled(vm.isTestingConnection || !vm.hasAPIKey || !vm.settings.hasValidASREndpoint)
        .opacity((vm.hasAPIKey && vm.settings.hasValidASREndpoint) ? 1.0 : 0.45)
    }

    @ViewBuilder
    private func inlineModeAndModelSection(for tab: VendorTab, vm: Bindable<SettingsViewModel>) -> some View {
        let supportedModes = self.vm.availableModes(for: tab)

        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(VoketL10n.tr("app.section.mode"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(ProviderCatalog.modeLatencyHint(for: self.vm.settings.pipelineMode))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if supportedModes.count > 1 {
                Picker(VoketL10n.tr("app.picker.mode"), selection: Binding(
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
                Text(VoketL10n.tr(self.vm.settings.pipelineMode == .directMultimodal ? "app.model.multimodal" : "app.model.asr"))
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
                        Text(VoketL10n.tr("app.toggle.smart_title"))
                            .font(.footnote.weight(.medium))
                        Text(VoketL10n.tr("app.toggle.smart_subtitle"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.green)
            }

            if self.vm.settings.pipelineMode == .twoStage {
                VStack(alignment: .leading, spacing: 7) {
                    Toggle(VoketL10n.tr("app.toggle.two_stage_cleanup"), isOn: vm.settings.enableCleanupInTwoStage)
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
                        Text(VoketL10n.tr("app.advanced.custom_asr"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField(VoketL10n.tr("app.advanced.custom_asr_placeholder"), text: vm.settings.asrModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.caption, design: .monospaced))
                            .padding(8)
                            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if self.vm.settings.pipelineMode == .twoStage && self.vm.settings.enableCleanupInTwoStage {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(VoketL10n.tr("app.advanced.custom_cleanup"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            TextField(VoketL10n.tr("app.advanced.custom_cleanup_placeholder"), text: vm.settings.cleanupModel)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.caption, design: .monospaced))
                                .padding(8)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        Toggle(VoketL10n.tr("app.advanced.share_provider"), isOn: vm.settings.shareProviderForCleanup)
                            .font(.caption)
                            .tint(.green)

                        if !self.vm.settings.shareProviderForCleanup {
                            Picker(VoketL10n.tr("app.advanced.cleanup_provider"), selection: vm.settings.cleanupProvider) {
                                ForEach(CloudProviderKind.allCases) { p in
                                    Text(p.shortName).tag(p)
                                }
                            }
                            .font(.caption)

                            TextField(VoketL10n.tr("app.advanced.cleanup_base_url"), text: vm.settings.cleanupBaseURL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.caption, design: .monospaced))
                                .padding(8)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            if let cleanupHost = self.vm.settings.resolvedCleanupEndpointHost {
                                Text(VoketL10n.tr("app.endpoint.host_hint", cleanupHost))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            SecureField(VoketL10n.tr("app.advanced.cleanup_key_placeholder"), text: vm.cleanupAPIKey)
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
                        Text(VoketL10n.tr("app.advanced.language_hint"))
                            .font(.caption)
                        Spacer()
                        Picker(VoketL10n.tr("app.advanced.language_hint"), selection: vm.settings.languageHint) {
                            Text(VoketL10n.tr("app.language.auto")).tag("")
                            Text(VoketL10n.tr("app.language.zh")).tag("zh")
                            Text(VoketL10n.tr("app.language.en")).tag("en")
                            Text(VoketL10n.tr("app.language.ja")).tag("ja")
                        }
                        .labelsHidden()
                    }

                    Toggle(VoketL10n.tr("app.advanced.trailing_latin_space"), isOn: vm.settings.appendTrailingSpaceForLatin)
                        .font(.caption)
                        .tint(.green)
                }
                .padding(.top, 8)
            } label: {
                Text(VoketL10n.tr("app.advanced.title"))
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
                Text(VoketL10n.tr("app.section.try"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !self.vm.testInputText.isEmpty {
                    Button(VoketL10n.tr("app.try.clear")) {
                        self.vm.testInputText = ""
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                }
            }

            TextField(VoketL10n.tr("app.try.placeholder"), text: vm.testInputText, axis: .vertical)
                .lineLimit(2...5)
                .font(.body)
                .padding(12)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 7) {
                gestureTipRow(icon: "waveform", title: VoketL10n.tr("app.tip.hold_title"), detail: VoketL10n.tr("app.tip.hold_detail"))
                gestureTipRow(icon: "arrow.uturn.backward", title: VoketL10n.tr("app.tip.undo_title"), detail: VoketL10n.tr("app.tip.undo_detail"))
                gestureTipRow(icon: "arrow.left.and.right", title: VoketL10n.tr("app.tip.trackpad_title"), detail: VoketL10n.tr("app.tip.trackpad_detail"))
                gestureTipRow(icon: "delete.left", title: VoketL10n.tr("app.tip.delete_title"), detail: VoketL10n.tr("app.tip.delete_detail"))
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
        let snippetCount = self.vm.settings.voiceSnippets.count
        let vocabSubtitle: String = {
            if vocabDetail.isEmpty && snippetCount == 0 {
                return VoketL10n.tr("app.tools.vocab_empty")
            }
            if vocabDetail.isEmpty {
                return VoketL10n.tr("app.tools.vocab_snippets_only", snippetCount)
            }
            let base: String = vocabDetail.mappings.isEmpty
                ? VoketL10n.tr("app.tools.vocab_terms_only", vocabDetail.asrTerms.count)
                : VoketL10n.tr("app.tools.vocab_terms_and_maps", vocabDetail.asrTerms.count, vocabDetail.mappings.count)
            if snippetCount > 0 {
                return VoketL10n.tr("app.tools.vocab_with_snippets", base, snippetCount)
            }
            return base
        }()

        let totals = self.vm.historyTotals
        let historySubtitle: String = {
            if totals.recordCount == 0 && self.vm.history.isEmpty {
                return VoketL10n.tr("app.tools.history_empty")
            }
            let count = max(totals.recordCount, self.vm.history.count)
            let costStr = totals.totalCost.formatted(zeroLabel: "")
            if !costStr.isEmpty {
                return VoketL10n.tr("app.tools.history_with_cost", count, costStr)
            }
            if totals.totalTokens > 0 {
                return VoketL10n.tr("app.tools.history_with_tokens", count, totals.totalTokens)
            }
            return VoketL10n.tr("app.tools.history_count_only", count)
        }()

        return VStack(spacing: 0) {
            NavigationLink {
                PromptAndVocabularyView(settings: vm.settings)
            } label: {
                toolRow(
                    icon: "character.book.closed.fill",
                    title: VoketL10n.tr("app.tools.vocab_title"),
                    subtitle: vocabSubtitle
                )
            }

            Divider().padding(.leading, 48)

            NavigationLink {
                HistoryDetailView(history: vm.history, historyStore: self.vm.historyStore)
            } label: {
                toolRow(
                    icon: "clock.arrow.circlepath",
                    title: VoketL10n.tr("app.tools.history_title"),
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
                    title: VoketL10n.tr("app.tools.system_keyboard_title"),
                    subtitle: VoketL10n.tr("app.tools.system_keyboard_subtitle"),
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

    private var versionFooter: some View {
        let info = Bundle.main.infoDictionary
        let shortVersion = info?["CFBundleShortVersionString"] as? String ?? ""
        let buildNumber = info?["CFBundleVersion"] as? String ?? ""
        let label = buildNumber.isEmpty ? "Voket \(shortVersion)" : "Voket \(shortVersion) (\(buildNumber))"
        return Text(label)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 2)
    }
}
