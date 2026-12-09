import AppKit
import SwiftUI

/// Prompt Details: the prompt, transcript and output, captured context, timing and raw record
/// behind one history entry, opened from an entry's menu in the Timeline. A header with the
/// entry's facts and a close button, a metrics strip, neutral tabs and one scrolling section.
struct PromptDetailsView: View {
  enum Section: String, CaseIterable, Identifiable {
    case prompt
    case output
    case context
    case json

    var id: String { rawValue }

    var title: String {
      switch self {
      case .prompt: return "Prompt"
      case .output: return "Output"
      case .context: return "Context"
      case .json: return "JSON"
      }
    }
  }

  /// Text blocks that carry a Copy button.
  enum Block: String {
    case systemPrompt
    case userPrompt
    case transcript
    case output
    case selectedText
    case activeTextField
    case screenContext
    case json
  }

  /// Accessibility identifiers, for VoiceOver and the off-screen click tests.
  enum ControlID {
    static let close = "promptDetails.close"

    static func tab(_ section: Section) -> String { "promptDetails.tab.\(section.rawValue)" }
    static func copy(_ block: Block) -> String { "promptDetails.copy.\(block.rawValue)" }
    /// Marks the section on show, so tests can tell which one is drawn.
    static func content(_ section: Section) -> String {
      "promptDetails.content.\(section.rawValue)"
    }
  }

  static let size = CGSize(width: 760, height: 640)

  let entry: HistoryEntry
  private let summary: PromptDetailsSummary
  private let copy: (String) -> Void
  private let onClose: (() -> Void)?

  @State private var selection: Section
  @Environment(\.dismiss) private var dismiss

  /// - Parameters:
  ///   - initialSection: the section shown first; Prompt when the entry has one, else Output.
  ///   - copy: puts a block's text on the pasteboard (tests pass a recorder).
  ///   - onClose: closes the sheet; the presenting sheet's dismiss when left out.
  init(
    entry: HistoryEntry,
    initialSection: Section? = nil,
    copy: @escaping (String) -> Void = CopyButton.copyToPasteboard,
    onClose: (() -> Void)? = nil
  ) {
    self.entry = entry
    let summary = PromptDetailsSummary(entry: entry)
    self.summary = summary
    self.copy = copy
    self.onClose = onClose
    _selection = State(initialValue: initialSection ?? (summary.hasPrompt ? .prompt : .output))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      if !summary.metrics.isEmpty {
        metricsStrip
          .padding(.horizontal, DesignTokens.Spacing.large)
      }
      NeutralTabBar(
        tabs: Section.allCases,
        selection: $selection,
        label: "Section",
        tabWidth: 96,
        title: { $0.title },
        controlID: { ControlID.tab($0) }
      )
      .padding(.horizontal, DesignTokens.Spacing.large)
      .padding(.top, DesignTokens.Spacing.medium)
      .padding(.bottom, DesignTokens.Spacing.small)
      Rectangle()
        .fill(DesignTokens.Palette.separator)
        .frame(height: 1)
      ScrollView {
        sectionContent
          .padding(DesignTokens.Spacing.large)
          .frame(maxWidth: .infinity, alignment: .topLeading)
          .hitTestAnchor(ControlID.content(selection))
      }
      .id(selection)
    }
    .frame(width: Self.size.width, height: Self.size.height)
    .background(DesignTokens.Palette.windowBackground)
  }

  // MARK: - Header

  private var header: some View {
    HStack(alignment: .top, spacing: DesignTokens.Spacing.small) {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
        Text("Prompt Details")
          .font(DesignTokens.Typography.pageTitle)
          .accessibilityAddTraits(.isHeader)
        FactFlow(spacing: 6) {
          ForEach(summary.facts) { fact in
            PillChip(fact.title, systemImage: fact.systemImage)
          }
        }
      }
      Spacer(minLength: DesignTokens.Spacing.small)
      closeButton
    }
    .padding(.horizontal, DesignTokens.Spacing.large)
    .padding(.top, 20)
    .padding(.bottom, DesignTokens.Spacing.medium)
  }

  private var closeButton: some View {
    Button(action: close) {
      Image(systemName: "xmark")
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(width: 24, height: 24)
        .background(DesignTokens.Palette.cardFill, in: Circle())
        .overlay(Circle().strokeBorder(DesignTokens.Palette.separator, lineWidth: 1))
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .keyboardShortcut(.cancelAction)
    .help("Close")
    .accessibilityLabel("Close")
    .accessibilityIdentifier(ControlID.close)
    .hitTestAnchor(ControlID.close)
  }

  private func close() {
    if let onClose {
      onClose()
    } else {
      dismiss()
    }
  }

  // MARK: - Metrics

  private var metricsStrip: some View {
    let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
    return HStack(spacing: 0) {
      ForEach(Array(summary.metrics.enumerated()), id: \.element.id) { index, metric in
        if index > 0 {
          Rectangle()
            .fill(DesignTokens.Palette.separator)
            .frame(width: 1)
            .padding(.vertical, DesignTokens.Spacing.small)
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(metric.title)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(.secondary)
          Text(metric.value)
            .font(DesignTokens.Typography.body.weight(.semibold).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DesignTokens.Spacing.small)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .background(DesignTokens.Palette.cardFill, in: shape)
    .overlay(shape.strokeBorder(DesignTokens.Palette.separator, lineWidth: 1))
  }

  // MARK: - Sections

  @ViewBuilder
  private var sectionContent: some View {
    switch selection {
    case .prompt: promptSection
    case .output: outputSection
    case .context: contextSection
    case .json: jsonSection
    }
  }

  @ViewBuilder
  private var promptSection: some View {
    if summary.hasPrompt {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.large) {
        if let system = summary.systemPrompt {
          textBlock("System prompt", text: system, block: .systemPrompt)
        }
        if let user = summary.userPrompt {
          textBlock("User message", text: user, block: .userPrompt)
        }
      }
    } else {
      emptyState(
        "No prompt was sent",
        systemImage: "text.bubble",
        message: "This dictation went in as transcribed, without a model."
      )
    }
  }

  @ViewBuilder
  private var outputSection: some View {
    if summary.transcript == nil && summary.output == nil {
      emptyState("No text", systemImage: "text.alignleft", message: "Nothing was transcribed.")
    } else {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.large) {
        if let transcript = summary.transcript {
          textBlock("Transcript", text: transcript, block: .transcript)
        }
        if let output = summary.output {
          textBlock(
            "Output",
            note: summary.outputDiffers ? nil : "Same as the transcript",
            text: output,
            block: .output
          )
        }
      }
    }
  }

  @ViewBuilder
  private var contextSection: some View {
    if summary.hasContext {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.large) {
        if !summary.contextRows.isEmpty {
          factsCard
        }
        if let selected = summary.selectedText {
          textBlock("Selected text", text: selected, block: .selectedText)
        }
        if let field = summary.activeTextField {
          textBlock("Text field", text: field, block: .activeTextField)
        }
        if let screen = summary.screenContext {
          textBlock("Screen context", text: screen, block: .screenContext)
        }
      }
    } else {
      emptyState(
        "No context captured",
        systemImage: "rectangle.dashed",
        message: "No app, selection or screen was recorded for this dictation."
      )
    }
  }

  private var factsCard: some View {
    Grid(
      alignment: .leading,
      horizontalSpacing: DesignTokens.Spacing.medium,
      verticalSpacing: DesignTokens.Spacing.xSmall
    ) {
      ForEach(summary.contextRows) { row in
        GridRow {
          Text(row.title)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.leading)
          Text(row.value)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(DesignTokens.Typography.secondary)
      }
    }
    .cardSurface()
  }

  @ViewBuilder
  private var jsonSection: some View {
    if let json = entryAsJSON() {
      textBlock("History record", text: json, block: .json)
    } else {
      emptyState("No record", systemImage: "curlybraces", message: nil)
    }
  }

  // MARK: - Pieces

  /// A titled block of monospaced text on a card, with its Copy button.
  private func textBlock(
    _ title: String,
    note: String? = nil,
    text: String,
    block: Block
  ) -> some View {
    let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
    return VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
      HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xSmall) {
        Text(title)
          .font(DesignTokens.Typography.headline)
          .accessibilityAddTraits(.isHeader)
        Text(note ?? Self.characterCount(text))
          .font(DesignTokens.Typography.caption)
          .foregroundStyle(.secondary)
        Spacer(minLength: DesignTokens.Spacing.xSmall)
        CopyButton(
          text: text,
          controlID: ControlID.copy(block),
          accessibilityLabel: "Copy \(title.lowercased())",
          copy: copy
        )
      }
      Text(text)
        .font(.system(.callout, design: .monospaced))
        .lineSpacing(2)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(DesignTokens.Spacing.small)
        .background(DesignTokens.Palette.cardFill, in: shape)
        .overlay(shape.strokeBorder(DesignTokens.Palette.separator, lineWidth: 1))
    }
  }

  private func emptyState(_ title: String, systemImage: String, message: String?) -> some View {
    EmptyStateView(title, systemImage: systemImage, message: message)
      .frame(minHeight: 280)
  }

  private static func characterCount(_ text: String) -> String {
    let count = text.count
    return "\(count.formatted(.number)) \(count == 1 ? "character" : "characters")"
  }

  private func entryAsJSON() -> String? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(entry) else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

/// Lays its children out left to right and wraps onto further rows, for the header's fact chips.
private struct FactFlow: Layout {
  var spacing: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
    let width = rows.map(\.width).max() ?? 0
    let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
    return CGSize(width: width, height: height)
  }

  func placeSubviews(
    in bounds: CGRect,
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout ()
  ) {
    var y = bounds.minY
    for row in arrange(width: bounds.width, subviews: subviews) {
      var x = bounds.minX
      for index in row.indices {
        let size = subviews[index].sizeThatFits(.unspecified)
        let width = min(size.width, bounds.width)
        subviews[index].place(
          at: CGPoint(x: x, y: y),
          proposal: ProposedViewSize(width: width, height: size.height)
        )
        x += width + spacing
      }
      y += row.height + spacing
    }
  }

  private struct Row {
    var indices: [Int] = []
    var width: CGFloat = 0
    var height: CGFloat = 0
  }

  private func arrange(width maxWidth: CGFloat, subviews: Subviews) -> [Row] {
    var rows: [Row] = []
    var current = Row()
    for index in subviews.indices {
      let size = subviews[index].sizeThatFits(.unspecified)
      let width = min(size.width, maxWidth)
      let needed = current.indices.isEmpty ? width : current.width + spacing + width
      if needed > maxWidth, !current.indices.isEmpty {
        rows.append(current)
        current = Row()
      }
      current.width = current.indices.isEmpty ? width : current.width + spacing + width
      current.height = max(current.height, size.height)
      current.indices.append(index)
    }
    if !current.indices.isEmpty { rows.append(current) }
    return rows
  }
}
