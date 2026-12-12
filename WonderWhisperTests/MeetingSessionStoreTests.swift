import Foundation
import Testing
@testable import WonderWhisper

/// `manifest.json` is written compact, and manifests written pretty-printed by earlier builds
/// still load in the store, the MCP reader and sync.
struct MeetingSessionStoreTests {
  @Test func manifestIsWrittenCompactAndLoadsBack() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let session = Self.session()

    try await store.save(session)

    let url = root.appendingPathComponent(session.id.uuidString).appendingPathComponent("manifest.json")
    let data = try Data(contentsOf: url)
    let text = try #require(String(data: data, encoding: .utf8))
    #expect(!text.contains("\n"), "manifest is pretty-printed")
    #expect(!text.contains("\" : "))
    let pretty = try Self.prettyManifest(session)
    #expect(data.count < pretty.count * 9 / 10, "compact \(data.count) vs pretty \(pretty.count)")

    let loaded = try #require(await store.loadAll().first { $0.id == session.id })
    Self.expectSameContent(loaded, session)
    let served = try #require(await MCPMeetingReader(rootDirectory: root).session(id: session.id))
    Self.expectSameContent(served, session)
  }

  @Test func prettyPrintedManifestFromAnEarlierBuildStillLoads() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let session = Self.session()
    let directory = root.appendingPathComponent(session.id.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Self.prettyManifest(session).write(to: directory.appendingPathComponent("manifest.json"))

    let store = MeetingSessionStore(rootDirectory: root)
    let loaded = try #require(await store.loadAll().first { $0.id == session.id })
    Self.expectSameContent(loaded, session)
    #expect(!(await store.lastLoadIncomplete))
    let served = try #require(await MCPMeetingReader(rootDirectory: root).session(id: session.id))
    Self.expectSameContent(served, session)

    // Saved again by this build: compact, same content.
    try await store.save(loaded)
    let rewritten = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
    #expect(!String(decoding: rewritten, as: UTF8.self).contains("\n"))
    let reloaded = try #require(await store.loadAll().first { $0.id == session.id })
    Self.expectSameContent(reloaded, session)
  }

  // MARK: - Helpers

  private static func makeRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("MeetingSessionStoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  /// Whole seconds, since ISO 8601 dates drop fractions.
  private static func session() -> MeetingSession {
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    return MeetingSession(
      title: "Roadmap review",
      startedAt: start,
      endedAt: start.addingTimeInterval(1_800),
      recordedDuration: 1_800,
      status: .completed,
      notesMarkdown: "## Decisions\n- Ship https://example.test/plan on Friday",
      attendees: ["Priya", "Ravi"],
      speakerNames: ["system-1": "Priya"]
    )
  }

  private static func prettyManifest(_ session: MeetingSession) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(session)
  }

  private static func expectSameContent(_ loaded: MeetingSession, _ session: MeetingSession) {
    #expect(loaded.title == session.title)
    #expect(loaded.startedAt == session.startedAt)
    #expect(loaded.endedAt == session.endedAt)
    #expect(loaded.status == session.status)
    #expect(loaded.notesMarkdown == session.notesMarkdown)
    #expect(loaded.attendees == session.attendees)
    #expect(loaded.speakerNames == session.speakerNames)
  }
}
