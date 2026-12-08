import SwiftUI

/// One row of a sidebar (main window or Settings): an SF Symbol and a short label. The sidebar
/// list draws selection neutrally (`neutralListSelection()`), so a selected row is the
/// sidebar selection tone with semibold text and a full-strength symbol.
struct SidebarItem: View {
  let title: String
  let systemImage: String
  var isSelected = false

  init(_ title: String, systemImage: String, isSelected: Bool = false) {
    self.title = title
    self.systemImage = systemImage
    self.isSelected = isSelected
  }

  var body: some View {
    Label {
      Text(title)
        .fontWeight(isSelected ? .semibold : .regular)
        .foregroundStyle(.primary)
    } icon: {
      Image(systemName: systemImage)
        .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(DesignTokens.Palette.sidebarSymbol))
    }
    .neutralRowBackground(
      isSelected: isSelected,
      fill: DesignTokens.Palette.sidebarSelection,
      inset: DesignTokens.Spacing.small - DesignTokens.Spacing.xxSmall
    )
  }
}

extension View {
  /// The black (light: warm grey) sidebar column under a sidebar `List`.
  func sidebarSurface() -> some View {
    scrollContentBackground(.hidden)
      .background(DesignTokens.Palette.sidebarBackground.ignoresSafeArea())
      .neutralListSelection()
  }
}

#Preview {
  List {
    SidebarItem("General", systemImage: "gearshape", isSelected: true)
    SidebarItem("Audio", systemImage: "mic")
  }
  .listStyle(.sidebar)
  .sidebarSurface()
  .frame(width: 200, height: 120)
}
