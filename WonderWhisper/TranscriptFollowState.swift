import Foundation

/// Decides whether a live transcript keeps following new text or holds the reader's place.
///
/// Fed with the scroll position before and after each geometry change. Content growing at
/// the bottom never pauses following, because it leaves the offset where it was; only the
/// offset moving up (the reader scrolling back) does. Reaching the bottom again resumes.
struct TranscriptFollowState: Equatable {
  struct Metrics: Equatable {
    var offsetY: CGFloat
    var contentHeight: CGFloat
    var visibleHeight: CGFloat

    var distanceFromBottom: CGFloat {
      max(0, contentHeight - (offsetY + visibleHeight))
    }
  }

  /// How close to the bottom still counts as "at the bottom", in points.
  static let bottomThreshold: CGFloat = 24
  /// Scroll target placed after the last transcript row.
  static let bottomAnchorID = "transcript-bottom"
  /// Offset jitter smaller than this is ignored.
  static let movementTolerance: CGFloat = 0.5

  private(set) var isFollowing = true

  /// Updates following from a scroll geometry change. Returns true when the state changed.
  @discardableResult
  mutating func scrollChanged(from old: Metrics, to new: Metrics) -> Bool {
    let wasFollowing = isFollowing
    if new.distanceFromBottom <= Self.bottomThreshold {
      isFollowing = true
    } else if new.offsetY < old.offsetY - Self.movementTolerance {
      isFollowing = false
    }
    return isFollowing != wasFollowing
  }

  /// "Jump to latest" or a new meeting: follow again.
  mutating func resume() {
    isFollowing = true
  }
}

/// What changes when live meeting text arrives: a finished token or an in-progress line.
struct MeetingTranscriptFollowTrigger: Equatable {
  let tokenCount: Int
  let previews: [MeetingAudioSource: String]
}
