import SwiftUI

struct PromptAndVocabularyView: View {
    @Binding var settings: VoketSettings

    var body: some View {
        Form {
            Section {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $settings.customVocabularyText)
                        .frame(minHeight: 130)
                        .font(.footnote)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if settings.customVocabularyText.isEmpty {
                        Text("例如：\nSwiftPM\n压某 -> YAML")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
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
