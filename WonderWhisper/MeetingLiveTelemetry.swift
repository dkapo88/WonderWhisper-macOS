import Foundation
import Combine

/// A live meeting's high-rate values: partial transcript previews (several a second) and
/// per-source audio levels (up to 30 Hz while the companion is minimised to the bubble).
///
/// They live outside `MeetingCoordinator` so their updates never fire the coordinator's
/// `objectWillChange`, which every meeting view (sidebar, header, Timeline, both overlay panels)
/// observes. Only the live-preview and level-bar views observe this object.
@MainActor
final class MeetingLiveTelemetry: ObservableObject {
  @Published private(set) var transcriptPreviews: [MeetingAudioSource: String] = [:]
  @Published private(set) var audioLevels: [MeetingAudioSource: Float] = [:]

  /// The loudest source's level, 0 when nothing is heard.
  var peakAudioLevel: Float {
    audioLevels.values.max() ?? 0
  }

  /// An empty preview removes the source's line. Repeating the current text publishes nothing.
  func setPreview(_ text: String, for source: MeetingAudioSource) {
    if text.isEmpty {
      guard transcriptPreviews[source] != nil else { return }
      transcriptPreviews.removeValue(forKey: source)
    } else {
      guard transcriptPreviews[source] != text else { return }
      transcriptPreviews[source] = text
    }
  }

  /// Clamped to 0...1. Repeating the current level publishes nothing.
  func setAudioLevel(_ level: Float, for source: MeetingAudioSource) {
    let clamped = min(max(level, 0), 1)
    guard audioLevels[source] != clamped else { return }
    audioLevels[source] = clamped
  }

  /// The meeting ended, was discarded or restarted: nothing live is left to show.
  func reset() {
    if !transcriptPreviews.isEmpty { transcriptPreviews.removeAll() }
    if !audioLevels.isEmpty { audioLevels.removeAll() }
  }
}
