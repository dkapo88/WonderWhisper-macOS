import AppKit
import SwiftUI

/// The app's design tokens: spacing, corner radii, type and colour roles. Every surface picks
/// its values from here instead of inventing literals. See `docs/design-system.md`.
///
/// Settings surfaces lean on the grouped `Form` for row spacing and card shape, so they rarely
/// need these directly; custom surfaces (main window, meetings, overlays) use them throughout.
enum DesignTokens {
  /// A 4-point scale. Gaps inside a row use `xxSmall`/`xSmall`, padding inside a card uses
  /// `medium`, and gaps between cards or sections use `large`.
  enum Spacing {
    static let xxSmall: CGFloat = 4
    static let xSmall: CGFloat = 8
    static let small: CGFloat = 12
    static let medium: CGFloat = 16
    static let large: CGFloat = 24
    static let xLarge: CGFloat = 32
  }

  /// Two radii: `control` for inline controls and chips, `card` for cards and grouped content.
  enum Radius {
    /// Inline controls and small chips.
    static let control: CGFloat = 6
    /// Cards and grouped content inside the main window.
    static let card: CGFloat = 10
    /// Floating windows over other apps: the streaming preview, Beeper response panel, live
    /// meeting panel and its toast. Larger than `card` to match the system window corner.
    static let panel: CGFloat = 16
  }

  /// Five steps, all system text styles so SF and the user's text size apply.
  enum Typography {
    /// One calm heading per page in the main window.
    static let pageTitle = Font.title2.weight(.semibold)
    /// Section titles above cards, and emphasised row titles.
    static let headline = Font.headline
    /// Row titles and body copy.
    static let body = Font.body
    /// The single muted line under a row title, chips and badges.
    static let secondary = Font.callout
    /// Metadata, timestamps and footnotes.
    static let caption = Font.caption
  }

  /// Colour as semantic roles. A dark neutral theme: surfaces step from the black sidebar to
  /// the window to cards, selection is a lighter tone of the surface it sits on (never the
  /// accent), and colour beyond the neutrals carries meaning only. Values come from the Paper
  /// page "Main window directions" (dark: the darkest level; light: the neutral light row).
  enum Palette {
    /// The sidebar column of the main window and Settings.
    static let sidebarBackground = dynamic(light: 0xF2F1F0, dark: 0x000000)
    /// The window and page background.
    static let windowBackground = dynamic(light: 0xFFFFFF, dark: 0x0A0A0B)
    /// A card or grouped surface resting on the window background.
    static let cardFill = dynamic(light: 0xF5F5F5, dark: 0x121214)
    /// The one separator and hairline colour: card edges and row splits.
    static let separator = dynamic(light: 0xE5E5EA, dark: 0x1F1F22)
    /// The edge of an outline button.
    static let outline = dynamic(light: 0xC7C7CC, dark: 0x3A3A3D)
    /// A selected row on the window or a card, with semibold text.
    static let selection = dynamic(light: 0xE8E8EA, dark: 0x1C1C1F)
    /// A selected row in the sidebar.
    static let sidebarSelection = dynamic(light: 0xDEDDDB, dark: 0x1C1C1E)
    /// Unselected sidebar symbols.
    static let sidebarSymbol = dynamic(light: 0x6E6E73, dark: 0x98989D)
    /// The one filled action on a screen (and default buttons), with `onPrimary` text.
    static let primary = dynamic(light: 0x1D1D1F, dark: 0xF5F5F7)
    static let onPrimary = dynamic(light: 0xFFFFFF, dark: 0x1D1D1F)
    /// Neutral tint for checkboxes, progress and other controls that would otherwise take the
    /// accent colour. Switches keep the system accent: blue is only for toggles that are on.
    static let controlTint = dynamic(light: 0x1D1D1F, dark: 0x636366)
    /// Cards and hairlines on the floating panels (live meeting, Hermes response), which sit on
    /// system material over other apps rather than on the window background.
    static let panelCardFill = Color(nsColor: .quaternarySystemFill)
    static let panelSeparator = Color(nsColor: .separatorColor)
    /// The symbol that marks a command in the Timeline.
    static let command = Color(nsColor: .systemPurple)
    /// A live recording (meeting or dictation).
    static let recording = Color.red
    static let success = Color.green
    static let warning = Color.orange
    static let error = Color.red
    /// Experimental features.
    static let experimental = Color.orange

    /// A colour that follows the light or dark appearance of the view it is drawn in.
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
      Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor(hex: isDark ? dark : light)
      })
    }
  }

  enum Width {
    /// Readable width for settings forms; System Settings caps its content similarly.
    static let settingsContent: CGFloat = 720
    /// Fixed size of the Settings window content, sidebar included.
    static let settingsWindow: CGFloat = 840
    static let settingsWindowHeight: CGFloat = 620
    /// The Settings window's sidebar column: the longest selected (bold) label, "Transcription",
    /// in full at the Large sidebar size.
    static let settingsSidebar: CGFloat = 172
    /// Popover text width for `InfoButton`.
    static let infoPopover: CGFloat = 280
  }
}

private extension NSColor {
  convenience init(hex: UInt32) {
    self.init(
      srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
      green: CGFloat((hex >> 8) & 0xFF) / 255,
      blue: CGFloat(hex & 0xFF) / 255,
      alpha: 1
    )
  }
}
