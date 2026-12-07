import Foundation
import Testing
@testable import WonderWhisper

struct TranscriptFollowStateTests {
  private typealias Metrics = TranscriptFollowState.Metrics

  private func metrics(offset: CGFloat, content: CGFloat, visible: CGFloat = 400) -> Metrics {
    Metrics(offsetY: offset, contentHeight: content, visibleHeight: visible)
  }

  @Test func followingIsOnForANewMeeting() {
    #expect(TranscriptFollowState().isFollowing)
  }

  @Test func contentGrowingAtTheBottomKeepsFollowing() {
    var state = TranscriptFollowState()
    let atBottom = metrics(offset: 600, content: 1_000)
    let grown = metrics(offset: 600, content: 1_300)
    let changed = state.scrollChanged(from: atBottom, to: grown)
    #expect(!changed)
    #expect(state.isFollowing)
  }

  @Test func scrollingUpPastTheThresholdPausesFollowing() {
    var state = TranscriptFollowState()
    let changed = state.scrollChanged(
      from: metrics(offset: 600, content: 1_000),
      to: metrics(offset: 300, content: 1_000)
    )
    #expect(changed)
    #expect(!state.isFollowing)
  }

  @Test func smallNudgeNearTheBottomKeepsFollowing() {
    var state = TranscriptFollowState()
    state.scrollChanged(
      from: metrics(offset: 600, content: 1_000),
      to: metrics(offset: 590, content: 1_000)
    )
    #expect(state.isFollowing)
  }

  @Test func newTextWhilePausedDoesNotResumeFollowing() {
    var state = TranscriptFollowState()
    state.scrollChanged(
      from: metrics(offset: 600, content: 1_000),
      to: metrics(offset: 200, content: 1_000)
    )
    // In-progress line grows and finished turns land while the reader stays put.
    let changed = state.scrollChanged(
      from: metrics(offset: 200, content: 1_000),
      to: metrics(offset: 200, content: 1_250)
    )
    #expect(!changed)
    #expect(!state.isFollowing)
  }

  @Test func scrollingDownWithoutReachingTheBottomStaysPaused() {
    var state = TranscriptFollowState()
    state.scrollChanged(
      from: metrics(offset: 600, content: 1_000),
      to: metrics(offset: 100, content: 1_000)
    )
    state.scrollChanged(
      from: metrics(offset: 100, content: 1_000),
      to: metrics(offset: 400, content: 1_000)
    )
    #expect(!state.isFollowing)
  }

  @Test func scrollingBackToTheBottomByHandResumesFollowing() {
    var state = TranscriptFollowState()
    state.scrollChanged(
      from: metrics(offset: 600, content: 1_000),
      to: metrics(offset: 100, content: 1_000)
    )
    let changed = state.scrollChanged(
      from: metrics(offset: 100, content: 1_000),
      to: metrics(offset: 590, content: 1_000)
    )
    #expect(changed)
    #expect(state.isFollowing)
  }

  @Test func jumpToLatestResumesFollowing() {
    var state = TranscriptFollowState()
    state.scrollChanged(
      from: metrics(offset: 600, content: 1_000),
      to: metrics(offset: 100, content: 1_000)
    )
    state.resume()
    #expect(state.isFollowing)
  }

  @Test func shortTranscriptThatFitsAlwaysFollows() {
    var state = TranscriptFollowState()
    state.scrollChanged(
      from: metrics(offset: 0, content: 200),
      to: metrics(offset: -20, content: 200)
    )
    #expect(state.isFollowing)
  }

  @Test func distanceFromBottomNeverGoesNegative() {
    #expect(metrics(offset: 700, content: 1_000).distanceFromBottom == 0)
    #expect(metrics(offset: 300, content: 1_000).distanceFromBottom == 300)
  }

  @Test func followTriggerChangesWhenAPreviewLineGrows() {
    let before = MeetingTranscriptFollowTrigger(tokenCount: 4, previews: [.microphone: "Hel"])
    let after = MeetingTranscriptFollowTrigger(tokenCount: 4, previews: [.microphone: "Hello"])
    #expect(before != after)
  }
}
