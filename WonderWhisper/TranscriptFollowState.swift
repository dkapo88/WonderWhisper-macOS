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
  /// Upward drift from the reference smaller than this is layout noise, not the reader.
  static let movementTolerance: CGFloat = 0.5

  private(set) var isFollowing = true
  /// Furthest-down offset seen while following, held across updates so slow
  /// scrolling that arrives in sub-tolerance steps still adds up.
  private var referenceOffsetY: CGFloat?

  /// Updates following from a scroll geometry change. Returns true when following changed.
  @discardableResult
  mutating func scrollChanged(from old: Metrics, to new: Metrics) -> Bool {
    let wasFollowing = isFollowing
    if new.distanceFromBottom <= Self.bottomThreshold {
      isFollowing = true
      referenceOffsetY = new.offsetY
    } else if isFollowing {
      let reference = max(referenceOffsetY ?? old.offsetY, old.offsetY)
      if new.offsetY < reference - Self.movementTolerance {
        isFollowing = false
        referenceOffsetY = nil
      } else {
        referenceOffsetY = max(reference, new.offsetY)
      }
    }
    return isFollowing != wasFollowing
  }

  /// "Jump to latest" or a new meeting: follow again.
  mutating func resume() {
    isFollowing = true
    referenceOffsetY = nil
  }
}

/// What changes when live meeting text arrives: a finished token or an in-progress line.
struct MeetingTranscriptFollowTrigger: Equatable {
  let tokenCount: Int
  let previews: [MeetingAudioSource: String]
}
