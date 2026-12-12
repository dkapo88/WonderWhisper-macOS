import AppKit
import Foundation
import Testing
@testable import WonderWhisper

/// Timeline rows resolve each app icon once per process, found or not, instead of asking
/// LaunchServices on every render.
@MainActor
struct AppIconCacheTests {
  private final class Resolver {
    var calls: [String] = []
    let icon = NSImage(size: NSSize(width: 4, height: 4))
    func resolve(_ bundleID: String) -> NSImage? {
      calls.append(bundleID)
      return bundleID == "com.example.installed" ? icon : nil
    }
  }

  @Test func aFoundIconIsResolvedOnceAndThenServedFromTheCache() {
    let resolver = Resolver()
    let cache = AppIconCache(resolve: resolver.resolve)

    let first = cache.icon(forBundleID: "com.example.installed")
    for _ in 0..<30 { _ = cache.icon(forBundleID: "com.example.installed") }

    #expect(first === resolver.icon)
    #expect(cache.icon(forBundleID: "com.example.installed") === resolver.icon)
    #expect(resolver.calls == ["com.example.installed"])
  }

  /// An app that is no longer installed is a cached miss, not a lookup per render.
  @Test func aMissingAppIsCachedAsAMiss() {
    let resolver = Resolver()
    let cache = AppIconCache(resolve: resolver.resolve)

    for _ in 0..<30 { #expect(cache.icon(forBundleID: "com.example.deleted") == nil) }

    #expect(resolver.calls == ["com.example.deleted"])
  }

  @Test func eachBundleIDIsResolvedSeparately() {
    let resolver = Resolver()
    let cache = AppIconCache(resolve: resolver.resolve)

    _ = cache.icon(forBundleID: "com.example.installed")
    _ = cache.icon(forBundleID: "com.example.deleted")
    _ = cache.icon(forBundleID: "com.example.installed")
    _ = cache.icon(forBundleID: "com.example.deleted")

    #expect(resolver.calls == ["com.example.installed", "com.example.deleted"])
  }

  @Test func theWorkspaceResolverReturnsNilForAnUnknownBundleID() {
    #expect(AppIconCache.workspaceIcon(forBundleID: "invalid.example.not-installed-\(UUID())") == nil)
  }
}
