import AppKit
import SwiftUI

/// The icon of the app a dictation went into, or a neutral placeholder.
struct AppIconView: View {
  let bundleID: String?
  let size: CGFloat

  var body: some View {
    Group {
      if let bundleID, let icon = AppIconCache.shared.icon(forBundleID: bundleID) {
        Image(nsImage: icon)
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

/// Process-wide app icon lookups by bundle ID. `body` runs on every render, and resolving an
/// icon is a synchronous LaunchServices call plus an icon read, so each bundle ID is resolved at
/// most once per process. Misses (apps no longer installed) are cached too, so a deleted app's
/// rows do not ask LaunchServices again on every render.
@MainActor
final class AppIconCache {
  static let shared = AppIconCache()

  /// Box so a miss can be stored in `NSCache`, which only holds objects.
  private final class Entry {
    let icon: NSImage?
    init(_ icon: NSImage?) { self.icon = icon }
  }

  private let cache = NSCache<NSString, Entry>()
  private let resolve: (String) -> NSImage?

  init(resolve: @escaping (String) -> NSImage? = AppIconCache.workspaceIcon) {
    self.resolve = resolve
    cache.countLimit = 256
  }

  func icon(forBundleID bundleID: String) -> NSImage? {
    let key = bundleID as NSString
    if let entry = cache.object(forKey: key) { return entry.icon }
    let icon = resolve(bundleID)
    cache.setObject(Entry(icon), forKey: key)
    return icon
  }

  nonisolated static func workspaceIcon(forBundleID bundleID: String) -> NSImage? {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      return nil
    }
    return NSWorkspace.shared.icon(forFile: url.path)
  }
}
