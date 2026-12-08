import Foundation
import Testing

@testable import WonderWhisper

struct MeetingWebhookHelperTests {
  @Test func fingerprintMatchesKnownSHA256Vectors() {
    #expect(
      MeetingWebhookFingerprint.of("")
        == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    )
    #expect(
      MeetingWebhookFingerprint.of("abc")
        == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    )
  }

  @Test func javaScriptStringLengthMatchesTheSerializedUTF16Width() {
    // JSON.stringify and the webhook serializer escape the same scalars, so a string's
    // formatted length is the UTF-16 width of its serialized form.
    let samples = [
      "a\"b\\c/d\n\r\t\u{08}\u{0C}\u{01}\u{1F}\u{7F}\u{2028}é😀", "好的。", "👨‍👩‍👧‍👦", "", "\r\n\u{00}"
    ]
    for sample in samples {
      let serialized = MeetingWebhookJSONValue.string(sample).serialized
      #expect(MeetingWebhookJSONValue.javaScriptStringLength(sample) == serialized.utf16.count)
    }
  }

  @Test func escapedLengthsPerScalar() {
    let cases: [(scalar: Unicode.Scalar, bytes: Int, units: Int)] = [
      ("a", 1, 1), ("\"", 2, 2), ("\\", 2, 2), ("\n", 2, 2), ("\u{08}", 2, 2),
      ("\u{01}", 6, 6), ("\u{1F}", 6, 6), ("\u{7F}", 1, 1), ("é", 2, 1), ("好", 3, 1),
      ("😀", 4, 2)
    ]
    for item in cases {
      #expect(MeetingWebhookJSONValue.escapedByteCount(of: item.scalar) == item.bytes)
      #expect(MeetingWebhookJSONValue.javaScriptEscapedLength(of: item.scalar) == item.units)
    }
  }

  private static func part(
    _ index: Int,
    sendID: UUID,
    sendOrder: Double?,
    createdAt: Date = Date(timeIntervalSince1970: 1_760_000_000),
    noteID: UUID,
    endpointID: UUID
  ) -> MeetingWebhookDeliveryRecord {
    MeetingWebhookDeliveryRecord(
      id: UUID(),
      endpointID: endpointID,
      endpointName: "Bot",
      noteID: noteID,
      noteTitle: "Planning",
      event: .noteCompleted,
      state: .delivered,
      attempts: 1,
      maximumAttempts: 5,
      createdAt: createdAt,
      updatedAt: createdAt,
      sendID: sendID,
      sendOrder: sendOrder,
      partIndex: index,
      partTotal: 2
    )
  }

  @Test func newestSendPicksTheHighestRankAndKeepsTheEarlierRecordOnATie() {
    let noteID = UUID()
    let endpointID = UUID()
    let first = UUID()
    let second = UUID()
    let third = UUID()
    func record(_ send: UUID, _ order: Double?) -> MeetingWebhookDeliveryRecord {
      Self.part(1, sendID: send, sendOrder: order, noteID: noteID, endpointID: endpointID)
    }

    // Records are newest first: `first` and `second` tie, so `first` (earlier in the list) wins.
    let tied = [record(first, 5), record(second, 5), record(third, 1)]
    #expect(MeetingWebhookStatusFormatter.latestSend(in: tied)?.sendKey == first)
    #expect(
      MeetingWebhookResumableSend.latest(in: tied, noteID: noteID, endpointID: endpointID)?
        .sendID == first
    )

    // A higher rank later in the list still wins.
    let ranked = [record(first, 1), record(second, 9), record(third, 5)]
    #expect(MeetingWebhookStatusFormatter.latestSend(in: ranked)?.sendKey == second)
    #expect(
      MeetingWebhookResumableSend.latest(in: ranked, noteID: noteID, endpointID: endpointID)?
        .sendID == second
    )

    // Without `sendOrder` the rank falls back to the creation time.
    let early = Self.part(
      1, sendID: first, sendOrder: nil, createdAt: Date(timeIntervalSince1970: 1),
      noteID: noteID, endpointID: endpointID
    )
    let late = Self.part(
      1, sendID: second, sendOrder: nil, createdAt: Date(timeIntervalSince1970: 2),
      noteID: noteID, endpointID: endpointID
    )
    #expect(MeetingWebhookStatusFormatter.latestSend(in: [early, late])?.sendKey == second)
    #expect(
      MeetingWebhookResumableSend.latest(
        in: [early, late], noteID: noteID, endpointID: endpointID
      )?.sendID == second
    )
  }

  @Test func deliveryLogReadsBackItsHighestSendOrderAndRecords() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("webhook-helper-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let noteID = UUID()
    let endpointID = UUID()
    let a = Self.part(1, sendID: UUID(), sendOrder: 3.5, noteID: noteID, endpointID: endpointID)
    let b = Self.part(1, sendID: UUID(), sendOrder: 7.25, noteID: noteID, endpointID: endpointID)
    let log = MeetingWebhookDeliveryLog(fileURL: url)
    await log.save([a, b], generation: 1)

    #expect(log.highestPersistedSendOrder() == 7.25)
    let loaded = await MeetingWebhookDeliveryLog(fileURL: url).load()
    #expect(loaded == [a, b])
  }
}
