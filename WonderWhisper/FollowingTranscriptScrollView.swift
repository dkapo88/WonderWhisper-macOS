import Foundation
import SwiftUI

/// A transcript scroll view that follows new text while the reader is at the bottom and
/// holds still once they scroll up, with a "Jump to latest" pill to get back.
struct FollowingTranscriptScrollView<Content: View, Trigger: Equatable>: View {
  /// Follows only while true (a live meeting); past meetings never show the pill.
  let isLive: Bool
  /// Changes whenever transcript text arrives; drives the follow scroll.
  let trigger: Trigger
  /// Changes per meeting; following resets to on.
  let sessionID: UUID
  var animated = false
  @ViewBuilder let content: () -> Content

  /// The follow state lives in a box so per-frame bookkeeping does not re-render the view;
  /// only `isFollowing` below is observed.
  @State private var followBox = TranscriptFollowBox()
  @State private var isFollowing = true

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        content()
        Color.clear
          .frame(height: 1)
          .id(TranscriptFollowState.bottomAnchorID)
      }
      .onScrollGeometryChange(for: TranscriptFollowState.Metrics.self) { geometry in
        TranscriptFollowState.Metrics(
          offsetY: geometry.contentOffset.y + geometry.contentInsets.top,
          contentHeight: geometry.contentSize.height,
          visibleHeight: geometry.containerSize.height
        )
      } action: { old, new in
        if followBox.state.scrollChanged(from: old, to: new) {
          isFollowing = followBox.state.isFollowing
        }
      }
      .onChange(of: trigger) { _, _ in
        guard isLive, isFollowing else { return }
        scrollToBottom(proxy, animated: animated)
      }
      .onChange(of: sessionID) { _, _ in
        resume()
      }
      .overlay(alignment: .bottom) {
        if isLive, !isFollowing {
          TranscriptJumpToLatestButton {
            resume()
            scrollToBottom(proxy, animated: true)
          }
          .padding(.bottom, DesignTokens.Spacing.small)
          .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
      }
      .animation(.easeOut(duration: 0.15), value: isFollowing)
    }
  }

  private func resume() {
    followBox.state.resume()
    isFollowing = true
  }

  private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
    if animated {
      withAnimation(.easeOut(duration: 0.2)) {
        proxy.scrollTo(TranscriptFollowState.bottomAnchorID, anchor: .bottom)
      }
    } else {
      proxy.scrollTo(TranscriptFollowState.bottomAnchorID, anchor: .bottom)
    }
  }
}

/// Unobserved holder for `TranscriptFollowState`.
private final class TranscriptFollowBox {
  var state = TranscriptFollowState()
}

/// Small capsule shown over a paused live transcript.
struct TranscriptJumpToLatestButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Label("Jump to latest", systemImage: "arrow.down")
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay {
          Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .help("Scroll to the newest transcript and keep following")
    .accessibilityIdentifier("transcript.jumpToLatest")
  }
}
