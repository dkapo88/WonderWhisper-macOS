import AppKit
import Foundation

/// The clipboard snapshot a paste will restore, taken ahead of the paste while the user is
/// still talking. Reading a large clipboard (an image, a spreadsheet range) can take long
/// enough to notice, so it is done then instead of between the transcript and the paste.
/// The snapshot is always complete, and it is used only if the clipboard has not changed
/// since; otherwise the paste reads a fresh one, exactly as it would without this.
final class PreparedPasteboardSnapshot: @unchecked Sendable {
  private let lock = NSLock()
  private var snapshot: PasteboardSnapshot?
  /// Bumped by `discard`, so a read that was already running stores nothing afterwards.
  private var generation = 0

  /// Reads `pb` now and keeps the result for `take`.
  func prepare(from pb: NSPasteboard = .general) {
    let startedAt = lock.withLock { generation }
    let taken = PasteboardSnapshot(from: pb)
    lock.withLock {
      guard generation == startedAt else { return }
      snapshot = taken
    }
  }

  /// The snapshot to restore after a paste: the prepared one when `pb` is unchanged since it
  /// was read, otherwise a new one. Either way the prepared one is released.
  func take(for pb: NSPasteboard = .general) -> (snapshot: PasteboardSnapshot, wasPrepared: Bool) {
    let prepared = lock.withLock { () -> PasteboardSnapshot? in
      defer { snapshot = nil }
      return snapshot
    }
    if let prepared, prepared.isCurrent(for: pb) { return (prepared, true) }
    return (PasteboardSnapshot(from: pb), false)
  }

  /// Releases a snapshot that will not be used (the dictation was cancelled or pasted nothing).
  func discard() {
    lock.withLock {
      snapshot = nil
      generation += 1
    }
  }
}
