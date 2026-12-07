import Foundation
import FluidAudio
import Testing
@testable import WonderWhisper

/// Settings' Download button for a Unified-backend model must fetch that model's own weights:
/// Nemotron Unified must never fetch (or settle for) English Parakeet Unified. Uses a fake
/// fetcher and a temporary models folder, so nothing real downloads.
@MainActor
@Suite(.serialized)
struct UnifiedModelDownloadTests {
  /// Records which family each fetch asked for, and writes (or withholds) its files.
  final class Fetcher: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requested: [UnifiedModelFamily] = []
    var failure: Error?
    var writesFiles = true

    func fetch(_ family: UnifiedModelFamily, _ directory: URL, _ progress: ProgressHandler) throws {
      lock.withLock { requested.append(family) }
      if let failure = lock.withLock({ failure }) { throw failure }
      progress(DownloadProgress(
        fractionCompleted: 0.5, phase: .downloading(completedFiles: 1, totalFiles: 2)
      ))
      guard lock.withLock({ writesFiles }) else { return }
      guard let kind = ParakeetModelKind.allCases.first(where: { $0.unifiedFamily == family }) else {
        return
      }
      let folder = directory.appendingPathComponent(kind.folderName, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      for name in kind.requiredFiles {
        FileManager.default.createFile(atPath: folder.appendingPathComponent(name).path, contents: Data())
      }
    }

    var live: TranscriptionModelStatusCenter.UnifiedFetcher {
      { family, directory, progress in try self.fetch(family, directory, progress) }
    }
  }

  final class Fractions: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func append(_ value: Double) { lock.withLock { values.append(value) } }
    var all: [Double] { lock.withLock { values } }
  }

  struct NetworkDown: LocalizedError {
    var errorDescription: String? { "network down" }
  }

  private static func modelsRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("UnifiedModelDownloadTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private static func present(_ kind: ParakeetModelKind, in root: URL) -> Bool {
    ParakeetManager.missingFiles(kind.requiredFiles, in: root.appendingPathComponent(kind.folderName))
      .isEmpty
  }

  private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() {
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
  }

  @Test func eachUnifiedModelDownloadsItsOwnFamily() async throws {
    let root = try Self.modelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fetcher = Fetcher()
    let fractions = Fractions()

    try await TranscriptionModelStatusCenter.downloadUnified(
      .nemotronUnified, directory: root, progress: { fractions.append($0) }, fetch: fetcher.live
    )
    #expect(fetcher.requested.map(\.repo) == [.nemotronUnified])
    #expect(fetcher.requested.first?.promptId == NemotronUnifiedLanguage.auto.promptId)
    #expect(Self.present(.nemotronUnified, in: root))
    #expect(!Self.present(.unified, in: root), "Nemotron's Download must not fetch English Parakeet")
    #expect(fractions.all == [0.5])

    try await TranscriptionModelStatusCenter.downloadUnified(
      .unified, directory: root, progress: { _ in }, fetch: fetcher.live
    )
    #expect(fetcher.requested.map(\.repo) == [.nemotronUnified, .parakeetUnified])
  }

  /// A fetch that returns without the selected model's files (for example a loader that only
  /// verified the English cache) is a failure, never a finished download.
  @Test func aFetchThatLeavesTheSelectedModelMissingFails() async throws {
    let root = try Self.modelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fetcher = Fetcher()
    try await TranscriptionModelStatusCenter.downloadUnified(
      .unified, directory: root, progress: { _ in }, fetch: fetcher.live
    )
    #expect(Self.present(.unified, in: root))

    fetcher.writesFiles = false
    await #expect(throws: (any Error).self) {
      try await TranscriptionModelStatusCenter.downloadUnified(
        .nemotronUnified, directory: root, progress: { _ in }, fetch: fetcher.live
      )
    }
    #expect(!Self.present(.nemotronUnified, in: root))
  }

  /// Settings > Transcription with Nemotron selected: a failed download shows Retry, and Retry
  /// fetches Nemotron again and ends Downloaded.
  @Test func nemotronDownloadFailureOffersRetryAndRetryFetchesNemotron() async throws {
    let root = try Self.modelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fetcher = Fetcher()
    fetcher.failure = NetworkDown()
    let nemotron = LocalTranscriptionModel.parakeet(.nemotronUnified)
    let center = TranscriptionModelStatusCenter(
      downloader: { model, _, progress in
        guard case .parakeet(let kind) = model else { return }
        try await TranscriptionModelStatusCenter.downloadUnified(
          kind, directory: root, progress: progress, fetch: fetcher.live
        )
      },
      filesPresent: { model in
        guard case .parakeet(let kind) = model else { return false }
        return Self.present(kind, in: root)
      }
    )
    #expect(center.status(for: nemotron) == .notDownloaded)

    center.download(nemotron)
    await waitUntil { center.status(for: nemotron) == .downloadFailed("network down") }
    #expect(center.status(for: nemotron) == .downloadFailed("network down"))
    #expect(center.status(for: nemotron).isRetry)
    #expect(center.status(for: .parakeet(.unified)) == .notDownloaded)

    fetcher.failure = nil
    center.download(nemotron)
    await waitUntil { center.status(for: nemotron) == .downloaded }
    #expect(center.status(for: nemotron) == .downloaded)
    #expect(fetcher.requested.map(\.repo) == [.nemotronUnified, .nemotronUnified])
    #expect(center.status(for: .parakeet(.unified)) == .notDownloaded)
  }

  /// Nemotron weights that are present but fail to load show the load failure; Retry forces a
  /// refetch of Nemotron, and the fresh files hide the old failure.
  @Test func nemotronLoadFailureRetryForcesARefetch() async throws {
    let nemotron = LocalTranscriptionModel.parakeet(.nemotronUnified)
    let forced = Fractions()
    let center = TranscriptionModelStatusCenter(
      downloader: { _, force, _ in forced.append(force ? 1 : 0) },
      filesPresent: { $0 == nemotron }
    )
    center.apply(ParakeetRuntimeSnapshot(sequence: 1, failures: [.nemotronUnified: "corrupt"]))
    #expect(center.status(for: nemotron) == .loadFailed("corrupt"))
    #expect(center.status(for: nemotron).isRetry)

    center.download(nemotron)
    await waitUntil { center.status(for: nemotron) == .downloaded }
    #expect(forced.all == [1])
    #expect(center.status(for: nemotron) == .downloaded)
  }
}
