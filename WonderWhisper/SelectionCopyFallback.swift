import Foundation
import AppKit

/// Reads the selection of an app that does not expose it to Accessibility, by copying it to the
/// pasteboard and then putting the previous contents back.
///
/// It borrows the user's clipboard and sends keys to the frontmost app, so it keeps three rules:
/// - Once `isCancelled` answers true (the dictation it reads for is over) it starts nothing more:
///   no clear, no copy, no retry. It asks right before each of them, so a cancel that arrives
///   while the clipboard is being read or the menu searched is seen. A read cancelled before
///   its clear touches nothing; one cancelled after it puts the clipboard back and stops.
/// - It clears the pasteboard only when the pasteboard is still as this read left it. A change it
///   did not make is somebody else's copy.
/// - It puts the old contents back only while the change count is still the one its own clear or
///   copy left. A later change is the user's (or another app's) and is never overwritten.
struct SelectionCopyFallback {
  var pasteboard: NSPasteboard = .general
  /// Asks the frontmost app to copy through its Edit menu; false when that was not possible.
  var pressCopy: () -> Bool
  var sendCommandC: () -> Void
  var isCancelled: () -> Bool = { false }
  /// Waits for the change count to pass `base` and returns the new count, or nil when nothing
  /// changed in time. Tests replace it; the default polls (see `pollForChange`).
  var waitForChange: ((_ pasteboard: NSPasteboard, _ base: Int, _ timeout: TimeInterval) -> Int?)?

  static let firstCopyTimeout: TimeInterval = 0.35
  static let retryTimeout: TimeInterval = 0.25
  private static let pollInterval: useconds_t = 10_000

  /// The selected text, or nil when the app copied none (or the read was cancelled).
  func run() -> String? {
    guard !isCancelled() else { return nil }
    let snapshot = PasteboardSnapshot(from: pasteboard)
    // Reading a large clipboard takes a while, and so does walking the Edit menu below. The
    // cancellation is asked again after each, right before the step that would act on it.
    guard !isCancelled() else { return nil }

    // The change count after the last change this read made or caused.
    var ours = clear()
    if !pressCopy(), !isCancelled() { sendCommandC() }
    var text = copiedText(ours: &ours, timeout: Self.firstCopyTimeout)

    // Some apps ignore the menu path now and then: once more with the keys.
    if text == nil, !isCancelled(), pasteboard.changeCount == ours {
      ours = clear()
      sendCommandC()
      text = copiedText(ours: &ours, timeout: Self.retryTimeout)
    }

    if pasteboard.changeCount == ours { snapshot.restore(to: pasteboard) }
    return text
  }

  private func clear() -> Int {
    pasteboard.clearContents()
    return pasteboard.changeCount
  }

  /// The text the copy put on the pasteboard. `ours` moves to the copy's change count when one
  /// arrived. Text is only trusted when the pasteboard did not change again while it was read.
  private func copiedText(ours: inout Int, timeout: TimeInterval) -> String? {
    let wait = waitForChange ?? pollForChange
    guard let copied = wait(pasteboard, ours, timeout) else { return nil }
    ours = copied
    guard let text = Self.readString(from: pasteboard),
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          pasteboard.changeCount == copied else { return nil }
    return text
  }

  /// Polls every 10 ms, stopping early once cancelled. After the first change it looks once
  /// more a poll later, so an app that writes its copy in two steps is read whole.
  private func pollForChange(_ pasteboard: NSPasteboard, since base: Int, timeout: TimeInterval) -> Int? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline, !isCancelled() {
      if pasteboard.changeCount > base {
        usleep(Self.pollInterval)
        return pasteboard.changeCount
      }
      usleep(Self.pollInterval)
    }
    return nil
  }

  /// Plain text first, then the text of rich text.
  static func readString(from pasteboard: NSPasteboard) -> String? {
    guard pasteboard.pasteboardItems?.isEmpty == false else { return nil }
    if let string = pasteboard.string(forType: .string), !string.isEmpty { return string }
    if let rtfData = pasteboard.data(forType: .rtf),
       let attributed = try? NSAttributedString(
        data: rtfData,
        options: [.documentType: NSAttributedString.DocumentType.rtf],
        documentAttributes: nil
       ) {
      let text = attributed.string
      if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
    }
    return nil
  }
}
