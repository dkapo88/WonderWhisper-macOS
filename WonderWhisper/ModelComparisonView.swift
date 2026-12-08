import SwiftUI
import AppKit

struct ModelComparisonRequest {
  let model: FavoriteOpenRouterModel
  let reasoning: OpenRouterReasoningMode
}

struct ModelComparisonResult: Identifiable, Equatable {
  let id = UUID()
  let modelID: String
  let modelName: String
  let reasoning: OpenRouterReasoningMode
  let output: String
  let duration: TimeInterval
  let errorMessage: String?

  var succeeded: Bool { errorMessage == nil }
}

/// The recording Compare Models starts from: its transcript, and a line saying what it was.
struct ModelComparisonSource: Equatable {
  let text: String
  /// "9:41 am dictation in Mail".
  let context: String

  init(entry: HistoryEntry) {
    text = entry.transcript
    let time = entry.date.formatted(date: .omitted, time: .shortened)
    let kind = entry.kind == .command ? "command" : "dictation"
    let app = entry.appName.map { " in \($0)" } ?? ""
    context = "\(time) \(kind)\(app)"
  }
}

/// Compare Models (Paper "A · darker · Compare models"): raw text beside the favourite models,
/// then one card per model's result. Opened from a Timeline entry it starts from that
/// recording and offers Back.
struct ModelComparisonView: View {
  @ObservedObject var vm: DictationViewModel
  /// A recording to start from; taken once, then cleared.
  @Binding var source: ModelComparisonSource?
  /// Where Back returns; nil when the page was opened from the More menu.
  var backTitle: String?
  var onBack: () -> Void

  @State private var rawText = ""
  @State private var context: String?
  @State private var selectedModelIDs: Set<String> = []
  @State private var reasoningByModel: [String: OpenRouterReasoningMode] = [:]
  @State private var runMode: ModelComparisonRunMode = .parallel
  @State private var isProcessing = false
  @State private var results: [ModelComparisonResult]

  /// `initialResults` lets renders and previews show the results state.
  init(
    vm: DictationViewModel,
    source: Binding<ModelComparisonSource?>,
    backTitle: String? = nil,
    onBack: @escaping () -> Void = {},
    initialResults: [ModelComparisonResult] = []
  ) {
    self.vm = vm
    _source = source
    self.backTitle = backTitle
    self.onBack = onBack
    _results = State(initialValue: initialResults)
  }

  private var selectedModels: [FavoriteOpenRouterModel] {
    vm.favoriteOpenRouterModels.filter { selectedModelIDs.contains($0.id) }
  }

  private var canProcess: Bool {
    !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !selectedModels.isEmpty
      && !isProcessing
  }

  private var allSelected: Bool {
    selectedModelIDs.count == vm.favoriteOpenRouterModels.count
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        if let backTitle {
          backButton(backTitle)
            .padding(.bottom, 10)
        }
        header
        ViewThatFits(in: .horizontal) {
          HStack(alignment: .top, spacing: DesignTokens.Spacing.large) {
            rawTextColumn
            modelsColumn
          }
          .frame(minWidth: Layout.sideBySide)
          VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            rawTextColumn
            modelsColumn
          }
        }
        .padding(.top, 14)
        resultsSection
          .padding(.top, 20)
      }
      .frame(maxWidth: Layout.column, alignment: .leading)
      .padding(.horizontal, DesignTokens.Spacing.large)
      .padding(.top, 22)
      .padding(.bottom, DesignTokens.Spacing.xLarge)
      .frame(maxWidth: .infinity)
    }
    .onAppear {
      ensureInitialSelection()
      if let source {
        rawText = source.text
        context = source.context
        results = []
        self.source = nil
      }
    }
    .onChange(of: vm.favoriteOpenRouterModels) { _, _ in
      reconcileSelectionWithFavorites()
    }
  }

  // MARK: - Header

  private func backButton(_ title: String) -> some View {
    Button(action: onBack) {
      HStack(spacing: 5) {
        Image(systemName: "chevron.left")
          .font(.system(size: 11, weight: .semibold))
        Text(title)
          .font(.system(size: 13))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .keyboardShortcut("[", modifiers: .command)
    .help("Back to \(title)")
    .accessibilityLabel("Back to \(title)")
  }

  /// "9:41 am dictation in Mail · each model cleans the raw text with the Dictation prompt
  /// (Clean prose)".
  private var subtitle: String {
    let template = vm.dictationPromptTemplates
      .first { $0.id == vm.selectedDictationPromptTemplateID }
      .map { " (\($0.name))" } ?? ""
    let rule = "each model cleans the raw text with the Dictation prompt\(template)"
    guard let context else { return rule.prefix(1).uppercased() + rule.dropFirst() }
    return "\(context) · \(rule)"
  }

  private var header: some View {
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .bottom, spacing: DesignTokens.Spacing.small) {
        titleBlock
        Spacer(minLength: DesignTokens.Spacing.small)
        runControls
      }
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
        titleBlock
        runControls
      }
    }
  }

  private var titleBlock: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Compare Models")
        .font(.system(size: 28, weight: .bold))
        .tracking(-0.56)
        .accessibilityAddTraits(.isHeader)
      Text(subtitle)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var runControls: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      Picker("Run mode", selection: $runMode) {
        ForEach(ModelComparisonRunMode.allCases) { mode in
          Text(mode.title).tag(mode)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .disabled(isProcessing)
      .help("Run models at the same time or one after another")
      Button {
        Task { await runComparison() }
      } label: {
        Label("Compare", systemImage: "play.fill")
      }
      .buttonStyle(.primary)
      .controlSize(.small)
      .disabled(!canProcess)
      .help("Run the raw text through every selected model")
    }
  }

  // MARK: - Raw text and models

  private func sectionLabel(_ title: String) -> some View {
    Text(title.uppercased())
      .font(.system(size: 11, weight: .semibold))
      .tracking(0.5)
      .foregroundStyle(.secondary)
      .accessibilityAddTraits(.isHeader)
  }

  private var rawTextColumn: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
      sectionLabel("Raw text")
        .frame(height: 16)
      TextEditor(text: $rawText)
        .font(.system(size: 13))
        .scrollContentBackground(.hidden)
        .frame(minHeight: 104)
        .cardSurface(padding: DesignTokens.Spacing.xSmall)
        .accessibilityLabel("Raw text to compare")
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var modelsColumn: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
      HStack {
        sectionLabel("Models")
        Spacer()
        Button(allSelected ? "Clear Selection" : "Select All") {
          if allSelected { clearSelectedModels() } else { selectAllModels() }
        }
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .medium))
        .underline()
        .disabled(vm.favoriteOpenRouterModels.isEmpty || isProcessing)
      }
      .frame(height: 16)
      if vm.favoriteOpenRouterModels.isEmpty {
        Text("Add favourite models in Settings › Models to compare them.")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
          .cardSurface(padding: 12)
      } else {
        VStack(spacing: 0) {
          ForEach(Array(vm.favoriteOpenRouterModels.enumerated()), id: \.element.id) { index, model in
            if index > 0 {
              Rectangle().fill(DesignTokens.Palette.separator).frame(height: 0.5)
            }
            modelRow(model)
          }
        }
        .padding(.horizontal, 12)
        .cardSurface(padding: 0)
        Text("Favourite models come from Settings › Models.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func modelRow(_ model: FavoriteOpenRouterModel) -> some View {
    let isSelected = Binding(
      get: { selectedModelIDs.contains(model.id) },
      set: { newValue in
        if newValue != selectedModelIDs.contains(model.id) { toggle(model) }
      }
    )
    let reasoning = reasoningBinding(for: model.id)
    return HStack(spacing: DesignTokens.Spacing.small) {
      Toggle(isOn: isSelected) {
        VStack(alignment: .leading, spacing: 1) {
          Text(model.name)
            .font(.system(size: 13))
            .lineLimit(1)
          Text(model.id)
            .font(.system(size: 10).monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      .toggleStyle(.checkbox)
      .tint(DesignTokens.Palette.controlTint)
      .disabled(isProcessing)
      .layoutPriority(1)

      Spacer(minLength: DesignTokens.Spacing.xSmall)

      Menu {
        Picker("Reasoning", selection: reasoning) {
          ForEach(OpenRouterReasoningMode.allCases, id: \.self) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .pickerStyle(.inline)
      } label: {
        Text("Reasoning: \(reasoning.wrappedValue.displayName)")
      }
      .menuStyle(.button)
      .controlSize(.small)
      .fixedSize()
      .disabled(isProcessing || !isSelected.wrappedValue)
      .accessibilityLabel("Reasoning for \(model.name)")
    }
    .padding(.vertical, 6)
  }

  // MARK: - Results

  private var resultsSection: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
      sectionLabel("Results")
      if results.isEmpty {
        Text(isProcessing ? "Processing\u{2026}" : "Results appear here after you run a comparison.")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
          .cardSurface(padding: 14)
      } else {
        LazyVGrid(
          columns: [GridItem(.adaptive(minimum: Layout.resultMinimum), spacing: 12, alignment: .top)],
          alignment: .leading,
          spacing: 12
        ) {
          ForEach(results) { result in
            resultCard(result)
          }
        }
      }
    }
  }

  private func resultCard(_ result: ModelComparisonResult) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xSmall) {
        Text(result.modelName)
          .font(.system(size: 13, weight: .semibold))
          .lineLimit(1)
        Spacer(minLength: DesignTokens.Spacing.xSmall)
        if result.succeeded {
          Button {
            copy(result.output)
          } label: {
            Image(systemName: "doc.on.doc")
              .font(.system(size: 12))
              .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
          }
          .buttonStyle(.plain)
          .help("Copy output")
          .accessibilityLabel("Copy \(result.modelName) output")
        }
      }
      Text("\(String(format: "%.2f", result.duration)) s · Reasoning \(result.reasoning.displayName)")
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
      if let error = result.errorMessage {
        StatusBadge(.error, error)
          .textSelection(.enabled)
      } else {
        Text(result.output.isEmpty ? "No output." : result.output)
          .font(.system(size: 15))
          .lineSpacing(4)
          .foregroundStyle(result.output.isEmpty ? .secondary : .primary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .textSelection(.enabled)
      }
    }
    .cardSurface(padding: 14)
  }

  enum Layout {
    /// Paper: the compare column is 812 wide.
    static let column: CGFloat = 812
    /// Below this, models sit under the raw text instead of beside it.
    static let sideBySide: CGFloat = 620
    static let resultMinimum: CGFloat = 220
  }

  private func toggle(_ model: FavoriteOpenRouterModel) {
    if selectedModelIDs.contains(model.id) {
      selectedModelIDs.remove(model.id)
    } else {
      selectedModelIDs.insert(model.id)
      reasoningByModel[model.id] = reasoningByModel[model.id] ?? .off
    }
  }

  private func selectAllModels() {
    selectedModelIDs = Set(vm.favoriteOpenRouterModels.map(\.id))
    for model in vm.favoriteOpenRouterModels {
      reasoningByModel[model.id] = reasoningByModel[model.id] ?? .off
    }
  }

  private func clearSelectedModels() {
    selectedModelIDs.removeAll()
  }

  private func reasoningBinding(for modelID: String) -> Binding<OpenRouterReasoningMode> {
    Binding(
      get: { reasoningByModel[modelID] ?? .off },
      set: { reasoningByModel[modelID] = $0 }
    )
  }

  private func ensureInitialSelection() {
    guard selectedModelIDs.isEmpty else { return }
    let active = vm.simpleSelectedModel.lowercased()
    if let activeFavorite = vm.favoriteOpenRouterModels.first(where: { $0.id.lowercased() == active }) {
      selectedModelIDs.insert(activeFavorite.id)
      reasoningByModel[activeFavorite.id] = .off
    } else if let first = vm.favoriteOpenRouterModels.first {
      selectedModelIDs.insert(first.id)
      reasoningByModel[first.id] = .off
    }
  }

  private func reconcileSelectionWithFavorites() {
    let validIDs = Set(vm.favoriteOpenRouterModels.map(\.id))
    selectedModelIDs = selectedModelIDs.intersection(validIDs)
    reasoningByModel = reasoningByModel.filter { validIDs.contains($0.key) }
    ensureInitialSelection()
  }

  private func runComparison() async {
    let models = selectedModels
    guard canProcess, !models.isEmpty else { return }
    isProcessing = true
    defer { isProcessing = false }

    results = await vm.compareRawTextAcrossModels(
      rawText,
      models: models,
      reasoningByModel: reasoningByModel,
      runConcurrently: runMode == .parallel
    )
  }

  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

private enum ModelComparisonRunMode: String, CaseIterable, Identifiable {
  case parallel
  case sequential

  var id: String { rawValue }

  var title: String {
    switch self {
    case .parallel: return "Parallel"
    case .sequential: return "Sequential"
    }
  }
}

#Preview {
  ModelComparisonView(vm: DictationViewModel(), source: .constant(nil))
}
