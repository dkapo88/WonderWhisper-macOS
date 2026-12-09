import AppKit
import Foundation
import Testing
@testable import WonderWhisper

/// The clipboard snapshot a paste restores can be taken while recording, and is used only when
/// the clipboard has not changed since. Each test has a private named pasteboard; the general
/// pasteboard is never touched.
struct PreparedPasteboardSnapshotTests {
  private static let custom = NSPasteboard.PasteboardType("org.wonderwhisper.tests.custom")

  private static func withPrivatePasteboard(_ body: (NSPasteboard) -> Void) {
    let pb = NSPasteboard(name: NSPasteboard.Name("wonderwhisper.tests.\(UUID().uuidString)"))
    defer { pb.releaseGlobally() }
    body(pb)
  }

  /// Two items, several representations each, including binary data.
  private static func writeRichContents(to pb: NSPasteboard) {
    let first = NSPasteboardItem()
    first.setString("plain text", forType: .string)
    first.setData(Data("<b>rich</b>".utf8), forType: .html)
    first.setData(Data("{\\rtf1 rich}".utf8), forType: .rtf)
    let second = NSPasteboardItem()
    second.setData(Data((0..<255).map { UInt8($0) }), forType: custom)
    second.setData(Data([0x89, 0x50, 0x4E, 0x47, 0, 1, 2, 3]), forType: .png)
    pb.clearContents()
    pb.writeObjects([first, second])
  }

  private static func contents(of pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
    PasteboardSnapshot(from: pb).items
  }

  @Test func aSnapshotKnowsWhetherThePasteboardChangedSinceItWasRead() {
    Self.withPrivatePasteboard { pb in
      Self.writeRichContents(to: pb)
      let snapshot = PasteboardSnapshot(from: pb)
      #expect(snapshot.changeCount == pb.changeCount)
      #expect(snapshot.isCurrent(for: pb))

      pb.clearContents()
      pb.setString("something else", forType: .string)
      #expect(!snapshot.isCurrent(for: pb))
    }
  }

  @Test func thePreparedSnapshotIsReusedWhenTheClipboardIsUnchanged() {
    Self.withPrivatePasteboard { pb in
      Self.writeRichContents(to: pb)
      let original = Self.contents(of: pb)
      let prepared = PreparedPasteboardSnapshot()
      prepared.prepare(from: pb)

      let taken = prepared.take(for: pb)
      #expect(taken.wasPrepared)
      // Complete: every item, every type, every byte.
      #expect(taken.snapshot.items == original)
      #expect(taken.snapshot.items.count == 2)
      #expect(taken.snapshot.items.first?[.string] == Data("plain text".utf8))
      #expect(taken.snapshot.items.first?[.html] == Data("<b>rich</b>".utf8))
      #expect(taken.snapshot.items.first?[.rtf] == Data("{\\rtf1 rich}".utf8))
      #expect(taken.snapshot.items.last?[Self.custom] == Data((0..<255).map { UInt8($0) }))
      #expect(taken.snapshot.items.last?[.png] == Data([0x89, 0x50, 0x4E, 0x47, 0, 1, 2, 3]))

      // The paste writes the dictation; restoring the prepared snapshot puts it all back.
      pb.clearContents()
      pb.setString("dictated text", forType: .string)
      taken.snapshot.restore(to: pb)
      #expect(Self.contents(of: pb) == original)
    }
  }

  /// The user copied something else while dictating: the snapshot taken earlier is stale, so
  /// the paste reads a new one and restores what is on the clipboard now.
  @Test func aClipboardThatChangedWhileRecordingIsSnapshottedAgain() {
    Self.withPrivatePasteboard { pb in
      pb.clearContents()
      pb.setString("copied before dictating", forType: .string)
      let prepared = PreparedPasteboardSnapshot()
      prepared.prepare(from: pb)

      Self.writeRichContents(to: pb)
      let current = Self.contents(of: pb)

      let taken = prepared.take(for: pb)
      #expect(!taken.wasPrepared)
      #expect(taken.snapshot.items == current)
      #expect(taken.snapshot.isCurrent(for: pb))
    }
  }

  @Test func thePreparedSnapshotIsUsedOnce() {
    Self.withPrivatePasteboard { pb in
      Self.writeRichContents(to: pb)
      let prepared = PreparedPasteboardSnapshot()
      prepared.prepare(from: pb)
      #expect(prepared.take(for: pb).wasPrepared)
      // Nothing is kept after a paste: the next one reads the clipboard itself.
      let second = prepared.take(for: pb)
      #expect(!second.wasPrepared)
      #expect(second.snapshot.items == Self.contents(of: pb))
    }
  }

  @Test func withoutPreparationThePasteReadsTheClipboardItself() {
    Self.withPrivatePasteboard { pb in
      Self.writeRichContents(to: pb)
      let taken = PreparedPasteboardSnapshot().take(for: pb)
      #expect(!taken.wasPrepared)
      #expect(taken.snapshot.items == Self.contents(of: pb))
    }
  }

  /// A cancelled dictation releases the snapshot.
  @Test func aDiscardedSnapshotIsNotUsed() {
    Self.withPrivatePasteboard { pb in
      Self.writeRichContents(to: pb)
      let prepared = PreparedPasteboardSnapshot()
      prepared.prepare(from: pb)
      prepared.discard()
      let taken = prepared.take(for: pb)
      #expect(!taken.wasPrepared)
      #expect(taken.snapshot.items == Self.contents(of: pb))
    }
  }

  @Test func anEmptyClipboardRoundTripsAsEmpty() {
    Self.withPrivatePasteboard { pb in
      pb.clearContents()
      let prepared = PreparedPasteboardSnapshot()
      prepared.prepare(from: pb)
      let taken = prepared.take(for: pb)
      #expect(taken.wasPrepared)
      #expect(taken.snapshot.items.isEmpty)
      pb.clearContents()
      pb.setString("dictated text", forType: .string)
      taken.snapshot.restore(to: pb)
      #expect(pb.pasteboardItems?.isEmpty ?? true)
    }
  }
}
