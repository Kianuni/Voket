import SwiftUI
import UIKit

struct PromptAndVocabularyView: View {
    @Binding var settings: VoketSettings

    @State private var entries: [VocabularyEntry] = []
    @State private var newRightTerm = ""
    @State private var newWrongTerm = ""
    @State private var newSnippetTrigger = ""
    @State private var newSnippetContent = ""
    @FocusState private var focusedField: AddField?

    private enum AddField {
        case rightTerm
        case wrongTerm
        case snippetTrigger
        case snippetContent
    }

    private var canAddEntry: Bool {
        !newRightTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canAddSnippet: Bool {
        let trigger = newSnippetTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = newSnippetContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty, !content.isEmpty else { return false }
        let normalizedID = VoiceSnippet(trigger: trigger, content: content).id
        let isUpdatingExisting = settings.voiceSnippets.contains(where: { $0.id == normalizedID })
        return isUpdatingExisting || settings.voiceSnippets.count < VoiceSnippet.maxCount
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        TextField(VoketL10n.tr("vocab.right_placeholder"), text: $newRightTerm)
                            .font(.subheadline)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .focused($focusedField, equals: .rightTerm)
                            .onSubmit {
                                commitNewEntry()
                            }

                        Button {
                            commitNewEntry()
                        } label: {
                            Text(VoketL10n.tr("vocab.add"))
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(canAddEntry ? Color.primary : Color(.tertiarySystemFill))
                                )
                                .foregroundStyle(canAddEntry ? Color(.systemBackground) : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canAddEntry)
                    }

                    Divider()

                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        TextField(VoketL10n.tr("vocab.wrong_placeholder"), text: $newWrongTerm)
                            .font(.caption)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .focused($focusedField, equals: .wrongTerm)
                            .onSubmit {
                                commitNewEntry()
                            }
                    }
                }
                .padding(.vertical, 2)

                if entries.isEmpty {
                    Text(VoketL10n.tr("vocab.empty"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(entries) { entry in
                        vocabularyRow(entry)
                    }
                    .onDelete(perform: deleteEntries)
                }
            } header: {
                HStack {
                    Text(VoketL10n.tr("vocab.section_header"))
                    Spacer()
                    Text(VoketL10n.tr("vocab.count", entries.count))
                        .font(.caption)
                }
            } footer: {
                Text(VoketL10n.tr("vocab.section_footer"))
            }

            Section {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        TextField(VoketL10n.tr("vocab.snippets_trigger_placeholder"), text: $newSnippetTrigger)
                            .font(.subheadline)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.next)
                            .focused($focusedField, equals: .snippetTrigger)
                            .onSubmit {
                                focusedField = .snippetContent
                            }

                        Button {
                            commitNewSnippet()
                        } label: {
                            Text(VoketL10n.tr("vocab.add"))
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(canAddSnippet ? Color.primary : Color(.tertiarySystemFill))
                                )
                                .foregroundStyle(canAddSnippet ? Color(.systemBackground) : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canAddSnippet)
                    }

                    Divider()

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "text.insert")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 3)
                        TextField(VoketL10n.tr("vocab.snippets_content_placeholder"), text: $newSnippetContent, axis: .vertical)
                            .lineLimit(1...4)
                            .font(.caption)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .snippetContent)
                    }
                }
                .padding(.vertical, 2)

                if settings.voiceSnippets.isEmpty {
                    Text(VoketL10n.tr("vocab.snippets_empty"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(settings.voiceSnippets) { snippet in
                        Button {
                            newSnippetTrigger = snippet.trigger
                            newSnippetContent = snippet.content
                            focusedField = .snippetContent
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(snippet.trigger)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(snippet.content)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete(perform: deleteSnippets)
                }
            } header: {
                HStack {
                    Text(VoketL10n.tr("vocab.snippets_header"))
                    Spacer()
                    Text(VoketL10n.tr("vocab.snippets_count", settings.voiceSnippets.count, VoiceSnippet.maxCount))
                        .font(.caption)
                }
            } footer: {
                Text(VoketL10n.tr("vocab.snippets_footer"))
            }

            Section {
                TextEditor(text: $settings.cleanupPrompt)
                    .frame(minHeight: 160)
                    .font(.footnote)
                Button(VoketL10n.tr("vocab.reset_prompt")) {
                    settings.cleanupPrompt = VoketSettings.defaultCleanupPrompt
                }
            } header: {
                Text(VoketL10n.tr("vocab.prompt_header"))
            }
        }
        .navigationTitle(VoketL10n.tr("vocab.nav_title"))
        .onAppear {
            entries = VoketSettings.parseVocabularyEntries(settings.customVocabularyText)
        }
        .onChange(of: settings.customVocabularyText) { _, newValue in
            let parsed = VoketSettings.parseVocabularyEntries(newValue)
            if parsed != entries {
                entries = parsed
            }
        }
    }

    @ViewBuilder
    private func vocabularyRow(_ entry: VocabularyEntry) -> some View {
        if entry.isMapping {
            HStack(spacing: 8) {
                Text(entry.wrong)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "arrow.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                Text(entry.right)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(VoketL10n.tr("vocab.badge_fix"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
        } else {
            HStack {
                Text(entry.right)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
            }
        }
    }

    private func commitNewEntry() {
        let rawRight = newRightTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawWrong = newWrongTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawRight.isEmpty else { return }

        var incoming: [VocabularyEntry]
        if rawWrong.isEmpty {
            // Also supports pasting "wrong -> right" or comma/newline-separated lists into the primary box
            incoming = VoketSettings.parseVocabularyEntries(rawRight)
        } else {
            incoming = [VocabularyEntry(wrong: rawWrong, right: rawRight)]
        }
        guard !incoming.isEmpty else { return }

        var updated = entries
        for item in incoming {
            if let existingIdx = updated.firstIndex(where: { $0.id == item.id }) {
                updated.remove(at: existingIdx)
            }
            updated.insert(item, at: 0)
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.snappy(duration: 0.2)) {
            entries = updated
        }
        settings.customVocabularyText = VoketSettings.serializeVocabularyEntries(updated)
        newRightTerm = ""
        newWrongTerm = ""
        focusedField = nil
    }

    private func deleteEntries(at offsets: IndexSet) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        entries.remove(atOffsets: offsets)
        settings.customVocabularyText = VoketSettings.serializeVocabularyEntries(entries)
    }

    private func commitNewSnippet() {
        let item = VoiceSnippet(trigger: newSnippetTrigger, content: newSnippetContent)
        guard !item.trigger.isEmpty, !item.content.isEmpty else { return }

        var updated = settings.voiceSnippets
        if let existingIdx = updated.firstIndex(where: { $0.id == item.id }) {
            updated.remove(at: existingIdx)
        } else if updated.count >= VoiceSnippet.maxCount {
            return
        }
        updated.insert(item, at: 0)

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.snappy(duration: 0.2)) {
            settings.voiceSnippets = updated
        }
        newSnippetTrigger = ""
        newSnippetContent = ""
        focusedField = nil
    }

    private func deleteSnippets(at offsets: IndexSet) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        settings.voiceSnippets.remove(atOffsets: offsets)
    }
}
