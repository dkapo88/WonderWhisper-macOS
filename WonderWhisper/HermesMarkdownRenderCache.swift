import Foundation
import AppKit

/// Memoises `HermesMarkdownContent` rendering for `HermesMarkdownView`, which used to parse its
/// HTML (AppKit's synchronous HTML importer) or Markdown on every SwiftUI re-render.
///
/// Entries are keyed by the kind of rendering, the base font size it was made at and the text.
/// Colours are the dynamic system ones (`labelColor`, link colour), so one rendering serves light
/// and dark appearance, and width only affects layout, not the string.
@MainActor
enum HermesMarkdownRenderCache {
  private final class Entry {
    let attributed: NSAttributedString?
    let text: AttributedString?

    init(attributed: NSAttributedString?) {
      self.attributed = attributed
      text = nil
    }

    init(text: AttributedString) {
      attributed = nil
      self.text = text
    }
  }

  private enum Kind: String {
    case html
    case markdown
    case text
  }

  private static let cache: NSCache<NSString, Entry> = {
    let cache = NSCache<NSString, Entry>()
    cache.countLimit = 64
    return cache
  }()

  /// `HermesMarkdownContent.htmlAttributedString(from:)`; nil (also remembered) when the HTML
  /// cannot be imported.
  static func html(_ html: String) -> NSAttributedString? {
    let key = cacheKey(.html, html)
    if let entry = cache.object(forKey: key) { return entry.attributed }
    let rendered = HermesMarkdownContent.htmlAttributedString(from: html)
    cache.setObject(Entry(attributed: rendered), forKey: key)
    return rendered
  }

  /// `HermesMarkdownContent.nsAttributedString(from:)`.
  static func markdown(_ markdown: String) -> NSAttributedString {
    let key = cacheKey(.markdown, markdown)
    if let rendered = cache.object(forKey: key)?.attributed { return rendered }
    let rendered = HermesMarkdownContent.nsAttributedString(from: markdown)
    cache.setObject(Entry(attributed: rendered), forKey: key)
    return rendered
  }

  /// `HermesMarkdownContent.attributedString(from:)`, for SwiftUI `Text`.
  static func text(_ markdown: String) -> AttributedString {
    let key = cacheKey(.text, markdown)
    if let rendered = cache.object(forKey: key)?.text { return rendered }
    let rendered = HermesMarkdownContent.attributedString(from: markdown)
    cache.setObject(Entry(text: rendered), forKey: key)
    return rendered
  }

  private static func cacheKey(_ kind: Kind, _ text: String) -> NSString {
    "\(kind.rawValue)|\(HermesMarkdownContent.baseFontSize)|\(text)" as NSString
  }
}
