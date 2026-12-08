import AppKit
import SwiftUI

/// Neutral list selection: a selected row is a lighter tone of the surface it sits on, with
/// semibold text, instead of the accent-coloured highlight. The list keeps its native selection
/// (click, arrow keys, type-select, VoiceOver); only the drawing changes. See
/// `docs/design-system.md`.
extension View {
  /// On a `List`: turns off the system selection highlight so rows can draw their own, and
  /// lets the surface behind the list show.
  func neutralListSelection() -> some View {
    scrollContentBackground(.hidden)
      .background(SelectionHighlightRemover())
  }

  /// On a row of a list that uses `neutralListSelection()`.
  func neutralRowBackground(
    isSelected: Bool,
    fill: Color = DesignTokens.Palette.selection,
    inset: CGFloat = DesignTokens.Spacing.xxSmall
  ) -> some View {
    listRowBackground(
      RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
        .fill(isSelected ? fill : .clear)
        .padding(.horizontal, inset)
    )
  }
}

/// Finds the table that backs the enclosing SwiftUI `List` and stops it drawing a highlight.
private struct SelectionHighlightRemover: NSViewRepresentable {
  func makeNSView(context: Context) -> HighlightRemoverView { HighlightRemoverView() }
  func updateNSView(_ nsView: HighlightRemoverView, context: Context) { nsView.apply() }

  final class HighlightRemoverView: NSView {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      apply()
      // The table is built after this view joins the window on first layout.
      DispatchQueue.main.async { [weak self] in self?.apply() }
    }

    func apply() {
      // The nearest ancestor that holds a table holds this list's table.
      var ancestor = superview
      while let view = ancestor {
        let tables = Self.tables(in: view)
        if !tables.isEmpty {
          for table in tables where table.selectionHighlightStyle != .none {
            table.selectionHighlightStyle = .none
          }
          return
        }
        ancestor = view.superview
      }
    }

    private static func tables(in view: NSView) -> [NSTableView] {
      if let table = view as? NSTableView { return [table] }
      return view.subviews.flatMap { tables(in: $0) }
    }
  }
}
