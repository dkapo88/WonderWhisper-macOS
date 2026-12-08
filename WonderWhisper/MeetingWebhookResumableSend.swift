import Foundation

/// The newest split send of one note to one endpoint, as the delivery log describes it: what
/// "Resend Missing Parts" and "Resend Parts..." work from.
struct MeetingWebhookResumableSend: Equatable, Sendable {
  let sendID: UUID
  let total: Int
  /// The newest record for each part index that has one.
  let partRecords: [Int: MeetingWebhookDeliveryRecord]

  /// Parts whose newest record is not delivered, plus parts with no record at all.
  var missingIndexes: [Int] {
    (1...max(1, total)).filter { partRecords[$0]?.state != .delivered }
  }

  /// True while any part of the send is still queued, sending or retrying.
  var isInFlight: Bool {
    partRecords.values.contains { $0.state.isInFlight }
  }

  /// A record carrying the split parameters, when the send was made by a build that stores
  /// them.
  var splitRecord: MeetingWebhookDeliveryRecord? {
    partRecords.values.sorted { ($0.partIndex ?? 0) < ($1.partIndex ?? 0) }
      .first { $0.supportsPartialResend }
  }

  /// The newest split send of `noteID` to `endpointID` in `records` (newest first), if any.
  static func latest(
    in records: [MeetingWebhookDeliveryRecord],
    noteID: UUID,
    endpointID: UUID
  ) -> MeetingWebhookResumableSend? {
    let split = records.filter {
      $0.noteID == noteID && $0.endpointID == endpointID && $0.event != .test
        && $0.partIndex != nil && $0.partTotal != nil
        // Unsplit sends are part 1 of 1 without split details.
        && ($0.isPartOfSplit || $0.contentFingerprint != nil)
    }
    guard let newest = MeetingWebhookStatusFormatter.newestSend(in: split),
          let total = newest.partTotal else { return nil }
    let parts = split.filter { $0.sendKey == newest.sendKey }
    return MeetingWebhookResumableSend(
      sendID: newest.sendKey,
      total: total,
      partRecords: MeetingWebhookStatusFormatter.newestPerPart(parts)
    )
  }
}

/// Parses the part numbers typed into "Resend Parts...": numbers and ranges separated by
/// commas or spaces, for example `3`, `2,3` or `2-4`.
enum MeetingWebhookPartList {
  /// The sorted, distinct part numbers, or nil when the text is empty, malformed or names a
  /// part outside `1...total`.
  static func parse(_ text: String, total: Int) -> [Int]? {
    let tokens = text.split { $0 == "," || $0.isWhitespace }
    guard !tokens.isEmpty, total >= 1 else { return nil }
    var parts = Set<Int>()
    for token in tokens {
      let bounds = token.split(separator: "-", omittingEmptySubsequences: false)
      guard (1...2).contains(bounds.count),
            let low = Int(bounds[0]),
            let high = Int(bounds[bounds.count - 1]),
            low <= high,
            low >= 1,
            high <= total else { return nil }
      parts.formUnion(low...high)
    }
    return parts.sorted()
  }
}
