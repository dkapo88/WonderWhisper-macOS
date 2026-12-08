import AppKit
import Foundation

/// Every item on a pasteboard with all of its representations, so a temporary paste or copy
/// can put the user's clipboard back afterwards. Each caller decides whether restoring is safe.
struct PasteboardSnapshot {
  let items: [[NSPasteboard.PasteboardType: Data]]

  init(from pb: NSPasteboard = .general) {
    items = (pb.pasteboardItems ?? []).map { item in
      var dict: [NSPasteboard.PasteboardType: Data] = [:]
      for t in item.types { if let d = item.data(forType: t) { dict[t] = d } }
      return dict
    }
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
