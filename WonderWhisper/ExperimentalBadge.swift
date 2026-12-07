import SwiftUI

/// Marks a feature that is not actively maintained (Codex, Beeper and Hermes). Built on
/// `StatusBadge` so it matches the app's other status chips in both light and dark mode.
struct ExperimentalBadge: View {
  /// The one line of explanation shown alongside the badges.
  static let explanation = "Experimental: not actively maintained and may break."

  var body: some View {
    StatusBadge(.experimental, "Experimental")
      .fixedSize()
      .help(Self.explanation)
      .accessibilityLabel(Self.explanation)
  }
}

/// A section or row title followed by the experimental badge.
struct ExperimentalTitle: View {
  let title: String

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      Text(title)
      ExperimentalBadge()
    }
  }
}

#Preview {
  VStack(alignment: .leading) {
    ExperimentalTitle(title: "Codex")
    Text(ExperimentalBadge.explanation).settingsFootnote()
  }
  .padding()
}
