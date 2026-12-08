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

  /// Colour as semantic roles. Surfaces step from sidebar (material) to window to card;
  /// colour beyond the neutrals carries meaning only.
  enum Palette {
    /// The window and page background.
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    /// A card or chip resting on the window background: one step lighter in dark mode, one
    /// step darker in light mode, and stronger with Increase Contrast.
    static let cardFill = Color(nsColor: .quaternarySystemFill)
    /// The one separator and hairline colour.
    static let separator = Color(nsColor: .separatorColor)
    /// A live recording (meeting or dictation).
    static let recording = Color.red
    static let success = Color.green
    static let warning = Color.orange
    static let error = Color.red
    /// Experimental features.
    static let experimental = Color.orange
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
