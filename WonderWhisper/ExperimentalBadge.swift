import SwiftUI

/// Marks a feature that is not actively maintained (Beeper). Built on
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

/// A section or row title followed by the experimental badge and, when given, an info button
/// holding the longer explanation (one click away instead of a footnote on the page).
struct ExperimentalTitle: View {
  let title: String
  var info: String?

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      Text(title)
      ExperimentalBadge()
      if let info {
        InfoButton(title, message: info)
      }
    }
  }
}

#Preview {
  VStack(alignment: .leading) {
    ExperimentalTitle(title: "Beeper")
    Text(ExperimentalBadge.explanation).settingsFootnote()
  }
  .padding()
}
