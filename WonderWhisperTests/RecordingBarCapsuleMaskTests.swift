import AppKit
import Testing
@testable import WonderWhisper

/// The blur mask under the recording bar is drawn once per half-point of height and reused
/// across animation frames.
@MainActor
struct RecordingBarCapsuleMaskTests {
  @Test func heightsInTheSameHalfPointShareOneImage() {
    let first = RecordingBarCapsuleMask.mask(height: 30.1)
    let second = RecordingBarCapsuleMask.mask(height: 29.9)

    #expect(first === second)
    #expect(first.size.height == 30)
    #expect(first.capInsets.left == 15 && first.capInsets.right == 15)
    #expect(first.resizingMode == .stretch)
  }

  @Test func aDifferentBucketGetsItsOwnImageAndTinyHeightsAreClamped() {
    #expect(RecordingBarCapsuleMask.mask(height: 30) !== RecordingBarCapsuleMask.mask(height: 31))
    #expect(RecordingBarCapsuleMask.bucket(forHeight: 0) == 4)
    #expect(RecordingBarCapsuleMask.mask(height: 0.5).size.height == 2)
  }

  @Test func aLandingAnimationDrawsOnlyAFewMasks() {
    let buckets = Set(stride(from: 0.85, through: 1.0, by: 0.005).map {
      RecordingBarCapsuleMask.bucket(forHeight: 32 * CGFloat($0))
    })

    #expect(buckets.count <= 11)
    #expect(buckets.count < RecordingBarCapsuleMask.cacheLimit)
  }
}
