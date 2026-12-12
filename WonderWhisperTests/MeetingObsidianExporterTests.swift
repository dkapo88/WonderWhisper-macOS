import Foundation
import Testing
@testable import WonderWhisper

/// The exported Obsidian note and its filename, with the shared (built once) formatters.
struct MeetingObsidianExporterTests {
  private static let start = Date(timeIntervalSince1970: 1_796_000_000) // 2026-11-30T00:53:20Z

  private static func session(title: String = "Weekly sync") -> MeetingSession {
    MeetingSession(
      title: title,
      startedAt: start,
      endedAt: start.addingTimeInterval(1_800),
      recordedDuration: 1_800,
      detectedApp: "Zoom",
      status: .completed,
      notesMarkdown: "## Summary\n\n- Done."
    )
  }

  @Test func frontMatterDateIsTheUTCInternetDateTime() {
    let document = MeetingObsidianExporter.document(for: Self.session())
    #expect(document.contains("2026-11-30T00:53:20Z"))
    // Repeated exports reuse the same formatter and give identical text.
    #expect(MeetingObsidianExporter.document(for: Self.session()) == document)
  }

  @Test func exportedFilenameUsesTheLocalStartTimeAndNeverOverwrites() throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("MeetingObsidianExporterTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let first = try MeetingObsidianExporter.export(session: Self.session(), to: folder)
    let second = try MeetingObsidianExporter.export(session: Self.session(), to: folder)

    let expected = DateFormatter()
    expected.dateFormat = "yyyy-MM-dd HHmm"
    let stamp = expected.string(from: Self.start)
    #expect(first.lastPathComponent == "\(stamp) — Weekly sync.md")
    #expect(second.lastPathComponent == "\(stamp) — Weekly sync 2.md")
    #expect(try String(contentsOf: first, encoding: .utf8) == MeetingObsidianExporter.document(for: Self.session()))
  }
}
