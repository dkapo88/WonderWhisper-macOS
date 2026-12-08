import AppKit
import Foundation
import Testing
@testable import WonderWhisper

/// Uses a private named pasteboard per test; never touches the general pasteboard.
struct PasteboardSnapshotTests {
  private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

  private static func withPrivatePasteboard(_ body: (NSPasteboard) -> Void) {
    let pb = NSPasteboard(name: NSPasteboard.Name("com.danekapoor.hermeswhisper.tests.\(UUID().uuidString)"))
    defer { pb.releaseGlobally() }
    body(pb)
  }

  @Test func snapshotCapturesEveryTypeOfEveryItem() {
    Self.withPrivatePasteboard { pb in
      let first = NSPasteboardItem()
      first.setString("plain", forType: .string)
      first.setData(Data("<b>rich</b>".utf8), forType: .html)
      let second = NSPasteboardItem()
      second.setData(Data([1, 2, 3]), forType: Self.transient)
      pb.clearContents()
      pb.writeObjects([first, second])

      let snapshot = PasteboardSnapshot(from: pb)

      #expect(snapshot.items.count == 2)
      #expect(snapshot.items[0][.string] == Data("plain".utf8))
      #expect(snapshot.items[0][.html] == Data("<b>rich</b>".utf8))
      #expect(snapshot.items[1][Self.transient] == Data([1, 2, 3]))
    }
  }

  @Test func restorePutsTheOriginalItemsBackAfterTheContentsChanged() {
    Self.withPrivatePasteboard { pb in
      let original = NSPasteboardItem()
      original.setString("keep me", forType: .string)
      original.setData(Data("<i>keep</i>".utf8), forType: .html)
      pb.clearContents()
      pb.writeObjects([original])
      let snapshot = PasteboardSnapshot(from: pb)

      pb.clearContents()
      pb.setString("temporary paste payload", forType: .string)
      #expect(pb.string(forType: .string) == "temporary paste payload")

      snapshot.restore(to: pb)

      #expect(pb.string(forType: .string) == "keep me")
      #expect(pb.data(forType: .html) == Data("<i>keep</i>".utf8))
      #expect(pb.pasteboardItems?.count == 1)
    }
  }

  @Test func restoringAnEmptySnapshotLeavesThePasteboardCleared() {
    Self.withPrivatePasteboard { pb in
      pb.clearContents()
      let snapshot = PasteboardSnapshot(from: pb)
      #expect(snapshot.items.isEmpty)

      pb.setString("something copied meanwhile", forType: .string)
      snapshot.restore(to: pb)

      #expect(pb.string(forType: .string) == nil)
      #expect(pb.pasteboardItems?.isEmpty ?? true)
    }
  }
}
