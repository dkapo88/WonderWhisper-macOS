import AppKit
import Foundation

/// Every item on a pasteboard with all of its representations, so a temporary paste or copy
/// can put the user's clipboard back afterwards. Each caller decides whether restoring is safe.
struct PasteboardSnapshot {
  let items: [[NSPasteboard.PasteboardType: Data]]
  /// The pasteboard's change count while the items were read, or nil when the pasteboard
  /// changed during the read (the items may then mix two states, so they match no count).
  let changeCount: Int?

  init(from pb: NSPasteboard = .general) {
    let before = pb.changeCount
    items = (pb.pasteboardItems ?? []).map { item in
      var dict: [NSPasteboard.PasteboardType: Data] = [:]
      for t in item.types { if let d = item.data(forType: t) { dict[t] = d } }
      return dict
    }
    changeCount = pb.changeCount == before ? before : nil
  }

  /// Whether `pb` still holds exactly what was read: nothing has been written to it since.
  /// A snapshot taken ahead of time (while recording) may stand in for one taken now only
  /// when this is true.
  func isCurrent(for pb: NSPasteboard = .general) -> Bool {
    changeCount.map { $0 == pb.changeCount } ?? false
  }

  /// Replaces the pasteboard contents with the snapshot. An empty snapshot leaves it cleared.
  func restore(to pb: NSPasteboard = .general) {
    pb.clearContents()
    let newItems: [NSPasteboardItem] = items.map { mapping in
      let item = NSPasteboardItem()
      for (type, data) in mapping { item.setData(data, forType: type) }
      return item
    }
    if !newItems.isEmpty {
      pb.writeObjects(newItems as [NSPasteboardWriting])
    }
  }
}
