import AppKit
import SwiftUI

/// The icon of the app a dictation went into, or a neutral placeholder.
struct AppIconView: View {
  let bundleID: String?
  let size: CGFloat

  var body: some View {
    Group {
      if let bundleID,
         let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
          .resizable()
      } else {
        Image(systemName: "app.dashed")
          .resizable()
          .foregroundStyle(.secondary)
      }
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }
}
