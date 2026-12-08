import SwiftUI

/// One row of a sidebar (main window or Settings): an SF Symbol and a short label. The sidebar
/// list draws selection neutrally (`neutralListSelection()`), so a selected row is the
/// sidebar selection tone with semibold text and a full-strength symbol.
struct SidebarItem: View {
  let title: String
  let systemImage: String
  var isSelected = false
  /// A count at the trailing edge (main window filters); nil shows none.
  var count: Int?

  init(_ title: String, systemImage: String, isSelected: Bool = false, count: Int? = nil) {
    self.title = title
    self.systemImage = systemImage
    self.isSelected = isSelected
    self.count = count
  }

  var body: some View {
    Label {
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        // Token colours rather than the vibrant label colours, so the text reads the same on
        // the black sidebar whatever material sits behind it.
        Text(title)
          .fontWeight(isSelected ? .semibold : .regular)
          .foregroundStyle(DesignTokens.Palette.primary)
        if let count {
          Spacer(minLength: 0)
          Text(count, format: .number)
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
        }
      }
    } icon: {
      Image(systemName: systemImage)
        .foregroundStyle(isSelected ? DesignTokens.Palette.primary : DesignTokens.Palette.sidebarSymbol)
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
