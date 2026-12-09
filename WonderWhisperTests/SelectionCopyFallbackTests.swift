import AppKit
import Foundation
import Testing
@testable import WonderWhisper

/// The copy fallback for reading a selection borrows the clipboard and sends keys, so it must
/// stop once its dictation is cancelled and must never overwrite a copy it did not make.
/// Each test has a private named pasteboard and stand-ins for the Edit menu and Command-C;
/// the general pasteboard is never touched and no key is sent.
struct SelectionCopyFallbackTests {
  private static let custom = NSPasteboard.PasteboardType("org.wonderwhisper.tests.custom")

  /// What the stand-in app and the test's "user" did, and whether the read is cancelled.
  private final class Desk: @unchecked Sendable {
    private let lock = NSLock()
    private var menuPresses = 0
    private var keyPresses = 0
    private var cancelled = false

    var menuCopies: Int { lock.withLock { menuPresses } }
    var commandCs: Int { lock.withLock { keyPresses } }
    var isCancelled: Bool { lock.withLock { cancelled } }

    func noteMenuCopy() { lock.withLock { menuPresses += 1 } }
    func noteCommandC() { lock.withLock { keyPresses += 1 } }
    func cancel() { lock.withLock { cancelled = true } }
  }

  private static func withPrivatePasteboard(_ body: (NSPasteboard) -> Void) {
    let pb = NSPasteboard(name: NSPasteboard.Name("wonderwhisper.tests.\(UUID().uuidString)"))
    defer { pb.releaseGlobally() }
    body(pb)
  }

  /// The user's clipboard before the read: two items, several representations, binary data.
  private static func writeUserClipboard(to pb: NSPasteboard) {
    let first = NSPasteboardItem()
    first.setString("what the user copied earlier", forType: .string)
    first.setData(Data("<b>rich</b>".utf8), forType: .html)
    let second = NSPasteboardItem()
    second.setData(Data((0..<255).map { UInt8($0) }), forType: custom)
    pb.clearContents()
    pb.writeObjects([first, second])
  }

  private static func contents(of pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
    PasteboardSnapshot(from: pb).items
  }

  /// What an app does when it copies: replaces the pasteboard with `text`.
  private static func copy(_ text: String, to pb: NSPasteboard) {
    pb.clearContents()
    pb.setString(text, forType: .string)
  }

  /// A wait that answers at once: the new count if the pasteboard has moved, else a timeout.
  private static func look(_ pb: NSPasteboard, _ base: Int, _ timeout: TimeInterval) -> Int? {
    pb.changeCount > base ? pb.changeCount : nil
  }

  /// A fallback over `pb` whose menu copy and Command-C do what the closures say.
  private static func fallback(
    on pb: NSPasteboard,
    desk: Desk,
    menuCopy: @escaping () -> Bool = { false },
    commandC: @escaping () -> Void = {},
    wait: ((NSPasteboard, Int, TimeInterval) -> Int?)? = look
  ) -> SelectionCopyFallback {
    SelectionCopyFallback(
      pasteboard: pb,
      pressCopy: {
        desk.noteMenuCopy()
        return menuCopy()
      },
      sendCommandC: {
        desk.noteCommandC()
        commandC()
      },
      isCancelled: { desk.isCancelled },
      waitForChange: wait
    )
  }

  // MARK: - Cancellation

  /// Cancelled before it began (Escape while the read was queued): the clipboard is not
  /// cleared, no copy is asked for and no key is sent.
  @Test func aCancelledReadNeverTouchesTheClipboardOrSendsACopy() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let countBefore = pb.changeCount
      let desk = Desk()
      desk.cancel()

      let text = Self.fallback(
        on: pb, desk: desk,
        menuCopy: {
          Self.copy("selected words", to: pb)
          return true
        }
      ).run()

      #expect(text == nil)
      #expect(pb.changeCount == countBefore)
      #expect(Self.contents(of: pb) == before)
      #expect(desk.menuCopies == 0 && desk.commandCs == 0)
    }
  }

  /// Cancelled while the clipboard was being read for the snapshot (the second time the read
  /// asks): still nothing is cleared, no copy is asked for and no key is sent.
  @Test func aReadCancelledWhileTheClipboardIsReadTouchesNothing() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let countBefore = pb.changeCount
      let desk = Desk()
      var asked = 0

      var fallback = Self.fallback(on: pb, desk: desk, menuCopy: { true })
      fallback.isCancelled = {
        asked += 1
        return asked >= 2
      }
      let text = fallback.run()

      #expect(text == nil)
      #expect(pb.changeCount == countBefore)
      #expect(Self.contents(of: pb) == before)
      #expect(desk.menuCopies == 0 && desk.commandCs == 0)
    }
  }

  /// Cancelled while the Edit menu was searched, which found no Copy item: Command-C is not
  /// sent in its place, nothing is retried, and the cleared clipboard is put back.
  @Test func aReadCancelledDuringTheMenuSearchSendsNoKeys() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let desk = Desk()

      let text = Self.fallback(
        on: pb, desk: desk,
        menuCopy: {
          desk.cancel()
          return false
        },
        commandC: { Self.copy("selected words", to: pb) }
      ).run()

      #expect(text == nil)
      #expect(desk.menuCopies == 1)
      #expect(desk.commandCs == 0)
      #expect(Self.contents(of: pb) == before)
    }
  }

  /// Cancelled while waiting for the first copy: no retry with Command-C, and the clipboard
  /// (still as this read left it) is put back.
  @Test func aReadCancelledWhileWaitingNeverRetries() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let desk = Desk()

      let text = Self.fallback(
        on: pb, desk: desk,
        menuCopy: { true },
        wait: { _, _, _ in
          desk.cancel()
          return nil
        }
      ).run()

      #expect(text == nil)
      #expect(desk.menuCopies == 1)
      #expect(desk.commandCs == 0)
      #expect(Self.contents(of: pb) == before)
    }
  }

  /// The default wait (real polling) stops once cancelled and reports nothing copied.
  @Test func theRealWaitStopsOnceCancelled() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let desk = Desk()

      let text = Self.fallback(
        on: pb, desk: desk,
        menuCopy: {
          // The app is slow to answer, and the dictation is cancelled meanwhile.
          desk.cancel()
          return true
        },
        wait: nil
      ).run()

      #expect(text == nil)
      #expect(desk.commandCs == 0)
      #expect(Self.contents(of: pb) == before)
    }
  }

  // MARK: - Reading the selection

  /// The app copies through its menu: the text is returned and every item and representation
  /// of the user's clipboard is back afterwards. Uses the real polling wait.
  @Test func theSelectionIsReadAndTheClipboardPutBack() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let desk = Desk()

      let text = Self.fallback(
        on: pb, desk: desk,
        menuCopy: {
          Self.copy("selected words", to: pb)
          return true
        },
        wait: nil
      ).run()

      #expect(text == "selected words")
      #expect(desk.menuCopies == 1 && desk.commandCs == 0)
      #expect(Self.contents(of: pb) == before)
    }
  }

  /// No Copy item in the menu: Command-C is sent instead, once.
  @Test func withoutAMenuCopyTheKeysAreSent() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let desk = Desk()

      let text = Self.fallback(
        on: pb, desk: desk,
        commandC: { Self.copy("selected words", to: pb) }
      ).run()

      #expect(text == "selected words")
      #expect(desk.menuCopies == 1 && desk.commandCs == 1)
      #expect(Self.contents(of: pb) == before)
    }
  }

  /// The menu path is ignored: one retry with Command-C reads the selection.
  @Test func anIgnoredMenuCopyIsRetriedOnceWithTheKeys() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let desk = Desk()

      let text = Self.fallback(
        on: pb, desk: desk,
        menuCopy: { true },
        commandC: { Self.copy("selected words", to: pb) }
      ).run()

      #expect(text == "selected words")
      #expect(desk.commandCs == 1)
      #expect(Self.contents(of: pb) == before)
    }
  }

  /// Nothing is copied either time: one retry, no text, and the clipboard is put back.
  @Test func whenNothingIsCopiedTheClipboardIsPutBack() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let before = Self.contents(of: pb)
      let desk = Desk()

      let text = Self.fallback(on: pb, desk: desk, menuCopy: { true }).run()

      #expect(text == nil)
      #expect(desk.menuCopies == 1 && desk.commandCs == 1)
      #expect(Self.contents(of: pb) == before)
    }
  }

  // MARK: - Somebody else's copy

  /// The user copies something right after the read's own copy landed. The pasteboard is no
  /// longer at the count that copy left, so the old clipboard is not written over it, the
  /// pasteboard is not cleared for a retry, and the user's text is not taken for the selection.
  @Test func aUserCopyAfterTheReadsOwnCopyIsNeverOverwritten() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let desk = Desk()

      let text = Self.fallback(
        on: pb, desk: desk,
        menuCopy: {
          Self.copy("selected words", to: pb)
          return true
        },
        wait: { pb, _, _ in
          let ours = pb.changeCount
          Self.copy("what the user copied just now", to: pb)
          return ours
        }
      ).run()

      #expect(text == nil)
      #expect(desk.commandCs == 0)
      #expect(pb.string(forType: .string) == "what the user copied just now")
    }
  }

  /// The app never answers the copy, and the user copies something while the read waits. It
  /// is theirs: no retry clears it and the old clipboard is not written over it.
  @Test func aUserCopyWhileNothingWasCopiedIsLeftAlone() {
    Self.withPrivatePasteboard { pb in
      Self.writeUserClipboard(to: pb)
      let desk = Desk()

      let text = Self.fallback(
        on: pb, desk: desk,
        menuCopy: { true },
        wait: { pb, _, _ in
          Self.copy("what the user copied just now", to: pb)
          return nil
        }
      ).run()

      #expect(text == nil)
      #expect(desk.commandCs == 0)
      #expect(pb.string(forType: .string) == "what the user copied just now")
    }
  }
}
