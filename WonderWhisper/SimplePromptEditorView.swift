import SwiftUI

/// Dictation / Command: the mode's options as a short form, then one prompt editor with a
/// Header | Rules | Footer switch instead of three stacked editors.
struct SimplePromptEditorView: View {
  @ObservedObject var vm: DictationViewModel
  let kind: SimplePromptKind
  @State private var templateDraft: PromptTemplateDraft?
  @State private var pendingTemplateDeletion: SimplePromptTemplate?
  @State private var promptPart: PromptPart = .rules

  enum PromptPart: String, CaseIterable, Identifiable {
    case header = "Header"
    case rules = "Rules"
    case footer = "Footer"

    var id: String { rawValue }

    var detail: String {
      switch self {
      case .header: return "Tone and scaffolding that open the system prompt."
      case .rules: return "The rules that shape the output, between the header and footer."
      case .footer: return "Final guardrails that always trail the rules."
      }
    }
  }

  private var settings: SimplePromptSettings {
    kind == .dictation ? vm.simpleDictation : vm.simpleCommand
  }

  var body: some View {
    SettingsPage {
      shortcutSection
      captureSection
      promptSection
    }
    .sheet(item: $templateDraft) { draft in
      PromptTemplateEditorSheet(draft: draft) { name, rules, footer in
        switch draft.mode {
        case .save:
          vm.saveCurrentDictationPromptTemplate(named: name)
        case .edit(let id):
          vm.updateDictationPromptTemplate(id: id, name: name, rules: rules, footer: footer)
        }
      }
    }
    .confirmationDialog(
      "Delete template?",
      isPresented: Binding(
        get: { pendingTemplateDeletion != nil },
        set: { if !$0 { pendingTemplateDeletion = nil } }
      )
    ) {
      if let template = pendingTemplateDeletion {
        Button("Delete \(template.name)", role: .destructive) {
          vm.deleteDictationPromptTemplate(id: template.id)
          pendingTemplateDeletion = nil
        }
      }
      Button("Cancel", role: .cancel) {
        pendingTemplateDeletion = nil
      }
    }
  }

  // MARK: - Options

  private var shortcutSection: some View {
    Section {
      SettingsRow(
        "Shortcut",
        subtitle: kind == .dictation
          ? "Hold to dictate into the focused app."
          : "Press to transform selected or on-screen text."
      ) {
        PillChip(settings.selection?.displayName ?? "None", systemImage: "keyboard") {
          SettingsRouter.shared.show(.shortcuts)
        }
        .help("Change in Settings")
        .accessibilityLabel(
          "\(kind.title) shortcut, \(settings.selection?.displayName ?? "none")"
        )
        .accessibilityHint("Opens Shortcuts settings")
      }
    } header: {
      Text("Activation")
    }
  }

  private var captureSection: some View {
    Section {
      SettingsToggleRow(
        "Screen context",
        subtitle: "Key terms from the active window.",
        info: "Reads the active window on this Mac (OCR) and sends key terms to the model.",
        isOn: Binding(
          get: { settings.enableScreenContext },
          set: { vm.setSimpleScreenContext($0, for: kind) }
        )
      )

      SettingsToggleRow(
        "Clipboard",
        subtitle: "Recently copied text.",
        isOn: Binding(
          get: { settings.enableClipboardContext },
          set: { vm.setSimpleClipboard($0, for: kind) }
        )
      )

      SettingsToggleRow(
        "Selected text",
        subtitle: "Highlighted text in the current app.",
        info: "Needs screen context or clipboard turned on.",
        isOn: Binding(
          get: { settings.enableSelectedText },
          set: { vm.setSimpleSelectedText($0, for: kind) }
        )
      )
      .disabled(!settings.enableScreenContext && !settings.enableClipboardContext)

      SettingsToggleRow(
        "Active text field",
        subtitle: "The whole field, even with nothing selected.",
        isOn: Binding(
          get: { settings.enableActiveTextField },
          set: { vm.setSimpleActiveTextField($0, for: kind) }
        )
      )
    } header: {
      Text("Context")
    }
  }

  private var templateRow: some View {
    SettingsRow(
      "Template",
      subtitle: templateDetail,
      info: "Choosing a template replaces the rules and footer. Save a built-in template as "
        + "your own to edit it."
    ) {
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        Picker("Template", selection: Binding<UUID?>(
          get: { vm.selectedDictationPromptTemplateID },
          set: { newValue in
            guard let id = newValue else {
              vm.selectedDictationPromptTemplateID = nil
              return
            }
            vm.applyDictationPromptTemplate(id: id)
          }
        )) {
          Text("None").tag(UUID?.none)
          ForEach(vm.dictationPromptTemplates) { template in
            Text(template.name).tag(Optional(template.id))
          }
        }
        .labelsHidden()
        .fixedSize()

        templateActions
      }
    }
  }

  /// Save, edit and delete in one menu beside the picker.
  private var templateActions: some View {
    Menu {
      Button("Save as Template…") {
        templateDraft = PromptTemplateDraft(
          mode: .save,
          title: "Save Template",
          name: suggestedTemplateName,
          rules: settings.rules,
          footer: settings.footer
        )
      }
      Button("Edit Template…") {
        guard let template = selectedEditableTemplate else { return }
        templateDraft = PromptTemplateDraft(
          mode: .edit(template.id),
          title: "Edit Template",
          name: template.name,
          rules: template.rules,
          footer: template.footer
        )
      }
      .disabled(selectedEditableTemplate == nil)
      Divider()
      Button("Delete Template…", role: .destructive) {
        pendingTemplateDeletion = selectedEditableTemplate
      }
      .disabled(selectedEditableTemplate == nil)
    } label: {
      Image(systemName: "ellipsis.circle")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Template actions")
    .accessibilityLabel("Template actions")
  }

  /// Whose template it is, and that the Timeline header switches it too.
  private var templateDetail: String {
    let switchable = "Also switchable from the Timeline."
    guard let selected = selectedTemplate else { return switchable }
    return (selected.isBuiltIn ? "Built-in. " : "Custom. ") + switchable
  }

  // MARK: - Prompt

  private var promptSection: some View {
    Section {
      if kind == .dictation {
        templateRow
      }
      ZStack(alignment: .topLeading) {
        TextEditor(text: binding(for: promptPart))
          .font(.body.monospaced())
          .scrollContentBackground(.hidden)
          .frame(minHeight: 380)
          .accessibilityLabel("\(kind.title) prompt \(promptPart.rawValue.lowercased())")

        if binding(for: promptPart).wrappedValue
          .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Text(emptyPlaceholder(for: promptPart))
            .font(.body.monospaced())
            .foregroundStyle(.tertiary)
            .padding(.leading, 5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
      }
    } header: {
      SettingsSectionTitle("Prompt", info: promptPart.detail) {
        Picker("Prompt part", selection: $promptPart) {
          ForEach(PromptPart.allCases) { part in
            Text(part.rawValue).tag(part)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel("Prompt part")
      }
    } footer: {
      HStack {
        Spacer()
        Button(promptPart == .rules ? "Restore Default Rules" : "Restore Default") {
          restoreDefault(promptPart)
        }
        .controlSize(.small)
      }
    }
  }

  private func binding(for part: PromptPart) -> Binding<String> {
    switch part {
    case .header: return headerBinding
    case .rules: return rulesBinding
    case .footer: return footerBinding
    }
  }

  /// An empty part is not sent empty: its default applies when the prompt is used.
  private func emptyPlaceholder(for part: PromptPart) -> String {
    let restore = part == .rules ? "Restore Default Rules" : "Restore Default"
    let name = part == .rules ? "rules are" : "\(part.rawValue.lowercased()) is"
    return "Empty, so the default \(name) used.\n"
      + "Type a replacement, or choose \(restore) to edit the default."
  }

  private func restoreDefault(_ part: PromptPart) {
    switch part {
    case .header: vm.restoreSimpleHeader(for: kind)
    case .rules: vm.restoreSimpleRules(for: kind)
    case .footer: vm.restoreSimpleFooter(for: kind)
    }
  }
}

#Preview {
  SimplePromptEditorView(vm: DictationViewModel(), kind: .dictation)
}

private struct PromptTemplateDraft: Identifiable {
  enum Mode {
    case save
    case edit(UUID)
  }

  let id = UUID()
  let mode: Mode
  let title: String
  let name: String
  let rules: String
  let footer: String
}

private struct PromptTemplateEditorSheet: View {
  let draft: PromptTemplateDraft
  let onSave: (String, String, String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var rules: String
  @State private var footer: String

  init(draft: PromptTemplateDraft, onSave: @escaping (String, String, String) -> Void) {
    self.draft = draft
    self.onSave = onSave
    _name = State(initialValue: draft.name)
    _rules = State(initialValue: draft.rules)
    _footer = State(initialValue: draft.footer)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(draft.title)
        .font(.title3.weight(.semibold))

      VStack(alignment: .leading, spacing: 6) {
        Text("Name")
          .font(.callout.weight(.semibold))
          .foregroundStyle(.secondary)
        TextField("Template name", text: $name)
          .textFieldStyle(.roundedBorder)
      }

      VStack(alignment: .leading, spacing: 6) {
        Text("Prompt body")
          .font(.callout.weight(.semibold))
          .foregroundStyle(.secondary)
        TextEditor(text: $rules)
          .font(.body)
          .frame(minHeight: 220)
          .padding(8)
          .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
              .fill(Color(nsColor: .textBackgroundColor))
          )
          .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
              .stroke(Color.secondary.opacity(0.2))
          )
      }

      VStack(alignment: .leading, spacing: 6) {
        Text("Footer")
          .font(.callout.weight(.semibold))
          .foregroundStyle(.secondary)
        TextEditor(text: $footer)
          .font(.body)
          .frame(minHeight: 120)
          .padding(8)
          .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
              .fill(Color(nsColor: .textBackgroundColor))
          )
          .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
              .stroke(Color.secondary.opacity(0.2))
          )
      }

      HStack {
        Spacer()
        Button("Cancel") {
          dismiss()
        }
        Button("Save") {
          onSave(name, rules, footer)
          dismiss()
        }
        .buttonStyle(.primary)
        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(24)
    .frame(width: 680, height: 640)
  }
}

private extension SimplePromptEditorView {
  var selectedTemplate: SimplePromptTemplate? {
    guard let id = vm.selectedDictationPromptTemplateID else { return nil }
    return vm.dictationPromptTemplates.first(where: { $0.id == id })
  }

  var selectedEditableTemplate: SimplePromptTemplate? {
    guard let template = selectedTemplate, !template.isBuiltIn else { return nil }
    return template
  }

  var suggestedTemplateName: String {
    var counter = vm.customDictationPromptTemplates.count + 1
    var candidate = "Custom template \(counter)"
    let existing = Set(vm.dictationPromptTemplates.map { $0.name.lowercased() })
    while existing.contains(candidate.lowercased()) {
      counter += 1
      candidate = "Custom template \(counter)"
    }
    return candidate
  }

  var headerBinding: Binding<String> {
    Binding(
      get: { settings.header },
      set: { vm.updateSimpleHeader(kind: kind, text: $0) }
    )
  }

  var rulesBinding: Binding<String> {
    Binding(
      get: { settings.rules },
      set: { vm.updateSimpleRules(kind: kind, text: $0) }
    )
  }

  var footerBinding: Binding<String> {
    Binding(
      get: { settings.footer },
      set: { vm.updateSimpleFooter(kind: kind, text: $0) }
    )
  }
}
