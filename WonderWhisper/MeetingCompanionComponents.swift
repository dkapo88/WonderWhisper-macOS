import Foundation
import SwiftUI

// Presentation-only pieces of the meeting companion. They take plain values instead of
// `MeetingCoordinator`, so they can be rendered in isolation and stay cheap to diff.

enum MeetingCompanionStyle {
  /// Your own voice: neutral, since blue is kept for toggles that are on.
  static let microphoneTint = Color(nsColor: .systemGray)
  static let remoteTint = Color.purple
  /// One colour per voice on the call, in the order they were first heard.
  static let speakerTints: [Color] = [
    .purple, .orange, .teal, .pink, .green, .indigo, .brown, .mint,
  ]

  static func tint(for speaker: MeetingSpeakerKey, in directory: MeetingSpeakerDirectory) -> Color {
    guard let index = directory.colorIndex(for: speaker) else { return microphoneTint }
    return speakerTints[index % speakerTints.count]
  }

  static func tint(for source: MeetingAudioSource) -> Color {
    source == .microphone ? microphoneTint : remoteTint
  }
  static let recordingTint = DesignTokens.Palette.recording

  static func elapsed(since start: Date, now: Date) -> String {
    let total = max(0, Int(now.timeIntervalSince(start).rounded(.down)))
    let hours = total / 3_600
    let minutes = (total % 3_600) / 60
    let seconds = total % 60
    return hours > 0
      ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
      : String(format: "%d:%02d", minutes, seconds)
  }
}

/// Red dot that breathes while recording. Holds still under Reduce Motion.
struct MeetingRecordingDot: View {
  var size: CGFloat = 7
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var dimmed = false

  var body: some View {
    Circle()
      .fill(MeetingCompanionStyle.recordingTint)
      .frame(width: size, height: size)
      .opacity(dimmed ? 0.35 : 1)
      .background {
        Circle()
          .fill(MeetingCompanionStyle.recordingTint.opacity(0.35))
          .frame(width: size * 2, height: size * 2)
          .blur(radius: 3)
          .opacity(dimmed ? 0 : 0.8)
      }
      .onAppear {
        guard !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
          dimmed = true
        }
      }
  }
}

/// Four thin bars that follow the loudest live source.
struct MeetingLevelBars: View {
  let level: CGFloat
  var maxHeight: CGFloat = 14
  private let multipliers: [CGFloat] = [0.55, 1, 0.75, 0.4]

  var body: some View {
    HStack(alignment: .center, spacing: 2) {
      ForEach(multipliers.indices, id: \.self) { index in
        Capsule()
          .frame(
            width: 2.5,
            height: 3 + (maxHeight - 3) * min(1, max(0, level)) * multipliers[index]
          )
      }
    }
    .frame(height: maxHeight)
    .animation(.easeOut(duration: 0.12), value: level)
  }
}

/// The minimized companion: a dark capsule with the recording dot, elapsed time and level.
struct MeetingRecordingPill: View {
  static let size = CGSize(width: 124, height: 36)

  let startedAt: Date
  let level: CGFloat

  var body: some View {
    HStack(spacing: 8) {
      MeetingRecordingDot()
      TimelineView(.periodic(from: .now, by: 1)) { context in
        Text(MeetingCompanionStyle.elapsed(since: startedAt, now: context.date))
          .font(.system(size: 13, weight: .semibold, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(.white)
          .fixedSize()
      }
      Spacer(minLength: 0)
      MeetingLevelBars(level: level)
        .foregroundStyle(.white.opacity(0.85))
    }
    .padding(.leading, 13)
    .padding(.trailing, 14)
    .frame(width: Self.size.width, height: Self.size.height)
    .background {
      Capsule(style: .continuous)
        .fill(Color(white: 0.1).opacity(0.94))
    }
    .overlay {
      Capsule(style: .continuous)
        .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
    }
    .environment(\.colorScheme, .dark)
  }
}

/// Title, live timer and recording actions. The whole bar is the drag handle.
struct MeetingCompanionHeader: View {
  let title: String
  let startedAt: Date
  let isStopping: Bool
  let onMinimize: () -> Void
  let onStop: () -> Void
  var onDiscard: (() -> Void)?
  var isDiscarding = false
  var isMicrophoneMuted = false
  /// Shows the microphone mute button when set.
  var onToggleMicrophoneMute: (() -> Void)?

  private func statusText(now: Date) -> String {
    if isStopping { return isDiscarding ? "Discarding…" : "Saving…" }
    return "Recording · \(MeetingCompanionStyle.elapsed(since: startedAt, now: now))"
  }

  /// One row when the whole title fits beside the controls, otherwise the title gets its own
  /// row (up to two lines) so it is never cut short at the panel's minimum width.
  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          MeetingRecordingDot()
          VStack(alignment: .leading, spacing: 1) {
            titleText.fixedSize()
            status
          }
        }
        .allowsHitTesting(false)
        Spacer(minLength: DesignTokens.Spacing.xSmall)
        controls
      }
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxSmall) {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          MeetingRecordingDot()
          titleText
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
        .allowsHitTesting(false)
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          status
            .allowsHitTesting(false)
          Spacer(minLength: DesignTokens.Spacing.xSmall)
          controls
        }
      }
    }
    .padding(.horizontal, DesignTokens.Spacing.small)
    .padding(.top, DesignTokens.Spacing.small)
    .padding(.bottom, DesignTokens.Spacing.xSmall)
  }

  private var titleText: some View {
    Text(title)
      .font(DesignTokens.Typography.headline)
      .lineLimit(1)
  }

  private var status: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      Text(statusText(now: context.date))
        .font(DesignTokens.Typography.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .fixedSize()
    }
  }

  // Presses on the title and status fall through to the drag handle behind the header; the
  // controls stay clickable.
  private var controls: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      if let onToggleMicrophoneMute {
        Button(action: onToggleMicrophoneMute) {
          circleIcon(
            isMicrophoneMuted ? "mic.slash.fill" : "mic.fill",
            tint: isMicrophoneMuted ? MeetingCompanionStyle.recordingTint : .secondary,
            fill: isMicrophoneMuted
              ? MeetingCompanionStyle.recordingTint.opacity(0.16)
              : DesignTokens.Palette.panelCardFill
          )
        }
        .buttonStyle(.plain)
        .disabled(isStopping)
        .help(isMicrophoneMuted
          ? "Unmute: transcribe your microphone again"
          : "Mute: stop transcribing your microphone (audio is still saved)")
        .accessibilityLabel(isMicrophoneMuted ? "Unmute microphone" : "Mute microphone")
      }
      Button(action: onMinimize) {
        circleIcon("arrow.down.right.and.arrow.up.left")
      }
      .buttonStyle(.plain)
      .help("Collapse to pill")
      .accessibilityLabel("Collapse to pill")
      if let onDiscard {
        Button(role: .destructive, action: onDiscard) {
          circleIcon("trash")
        }
        .buttonStyle(.plain)
        .disabled(isStopping)
        .help("Discard this recording…")
        .accessibilityLabel("Discard recording")
      }
      Button(action: onStop) {
        Text(isStopping ? "Stopping" : "Stop")
          .font(DesignTokens.Typography.secondary.weight(.semibold))
          .foregroundStyle(.white)
          .padding(.horizontal, DesignTokens.Spacing.small)
          .frame(height: 26)
          .background(MeetingCompanionStyle.recordingTint, in: Capsule(style: .continuous))
          .contentShape(Capsule(style: .continuous))
          .fixedSize()
      }
      .buttonStyle(.plain)
      .disabled(isStopping)
      .opacity(isStopping ? 0.6 : 1)
      .help("Stop and save the meeting")
    }
    .fixedSize()
  }

  private func circleIcon(
    _ systemImage: String,
    tint: Color = .secondary,
    fill: Color = DesignTokens.Palette.panelCardFill
  ) -> some View {
    Image(systemName: systemImage)
      .font(DesignTokens.Typography.caption.weight(.semibold))
      .foregroundStyle(tint)
      .frame(width: 26, height: 26)
      .background(fill, in: Circle())
      .contentShape(Circle())
  }
}

enum MeetingOverlayTab: Hashable, CaseIterable {
  case transcript
  case ask
  case context
  case notes

  var title: String {
    switch self {
    case .transcript: return "Transcript"
    case .ask: return "Ask"
    case .context: return "Context"
    case .notes: return "Notes"
    }
  }
}

/// The Transcript / Ask / Context / Notes selector, deliberately holding no reference to
/// `MeetingCoordinator`.
///
/// Inline in `MeetingOverlayView.body`, this control was bound straight to `@State` via
/// `$selectedTab`. A `Binding` carries closures, so SwiftUI could never prove the Picker
/// unchanged, and every one of `MeetingCoordinator`'s 43 published properties re-entered the
/// AppKit `NSSegmentedControl` sizing path behind `.pickerStyle(.segmented)`, measured at
/// roughly twice the CPU per publish of having no tab control at all. Extracted here, the view
/// value is a tab plus a callback and compares equal across publishes, so the subtree
/// short-circuits. `.equatable()` at the call site makes that short-circuit explicit and pinned
/// by test rather than dependent on SwiftUI's implicit view comparison. The control is now
/// drawn in SwiftUI, so there is no AppKit sizing path left either.
struct MeetingOverlayTabPicker: View, Equatable {
  static let maxWidth: CGFloat = 320

  let selection: MeetingOverlayTab
  let onSelect: (MeetingOverlayTab) -> Void
  @Namespace private var selectionNamespace

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.selection == rhs.selection
  }

  var body: some View {
    HStack(spacing: 2) {
      ForEach(MeetingOverlayTab.allCases, id: \.self) { tab in
        Button {
          withAnimation(.snappy(duration: 0.22)) { onSelect(tab) }
        } label: {
          Text(tab.title)
            .font(DesignTokens.Typography.secondary.weight(tab == selection ? .semibold : .medium))
            .foregroundStyle(tab == selection ? .primary : .secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background {
              if tab == selection {
                Capsule(style: .continuous)
                  .fill(Color.primary.opacity(0.09))
                  .matchedGeometryEffect(id: "selection", in: selectionNamespace)
              }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(tab == selection ? .isSelected : [])
      }
    }
    .padding(2)
    .background(Color.primary.opacity(0.04), in: Capsule(style: .continuous))
    .frame(maxWidth: Self.maxWidth)
  }
}

/// One speaker turn: tinted speaker name, quiet timestamp, then the words.
struct MeetingSpeakerTurnView: View {
  let speaker: String
  let timestamp: String
  let text: String
  let tint: Color
  var isLive = false

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxSmall) {
      HStack(spacing: DesignTokens.Spacing.xxSmall) {
        Circle()
          .fill(tint)
          .frame(width: 6, height: 6)
        Text(speaker)
          .font(DesignTokens.Typography.caption.weight(.semibold))
          .foregroundStyle(tint)
        Text(timestamp)
          .font(DesignTokens.Typography.caption)
          .monospacedDigit()
          .foregroundStyle(.tertiary)
      }
      Text(text)
        .font(DesignTokens.Typography.body)
        .lineSpacing(2)
        .foregroundStyle(isLive ? .secondary : .primary)
        .textSelection(.enabled)
        .padding(.leading, DesignTokens.Spacing.small)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// A short status line ("Searching your vault…") with an optional spinner.
struct MeetingCompanionStatusRow: View {
  let text: String
  var isBusy = false

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      if isBusy {
        ProgressView()
          .controlSize(.mini)
      } else {
        Image(systemName: "waveform")
          .font(DesignTokens.Typography.caption)
          .foregroundStyle(.tertiary)
      }
      Text(text)
        .font(DesignTokens.Typography.secondary)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct MeetingContextChip: Identifiable {
  let id: UUID
  let title: String
  let path: String
}

/// A context card: the topic heard in the meeting, what the vault says about it, and the notes
/// it came from.
struct MeetingContextCardView: View {
  let term: String
  let summary: String
  let chips: [MeetingContextChip]
  let hasTicket: Bool
  let onOpenTicket: () -> Void
  let onOpenChip: (MeetingContextChip) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
      HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xSmall) {
        Text(term)
          .font(DesignTokens.Typography.headline)
          .lineLimit(2)
        Spacer(minLength: DesignTokens.Spacing.xSmall)
        if hasTicket {
          Button(action: onOpenTicket) {
            Label("Ticket", systemImage: "arrow.up.right")
              .labelStyle(.titleAndIcon)
              .font(DesignTokens.Typography.caption.weight(.medium))
              .foregroundStyle(.secondary)
              .padding(.horizontal, DesignTokens.Spacing.xSmall)
              .frame(height: 20)
              .background(DesignTokens.Palette.panelCardFill, in: Capsule(style: .continuous))
              .contentShape(Capsule(style: .continuous))
          }
          .buttonStyle(.plain)
          .help("Open the linked ticket")
        }
      }
      Text(summary)
        .font(DesignTokens.Typography.secondary)
        .lineSpacing(1.5)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      if !chips.isEmpty {
        MeetingChipFlowLayout {
          ForEach(chips) { chip in
            MeetingNoteChip(title: chip.title, help: chip.path) { onOpenChip(chip) }
          }
        }
      }
    }
    .padding(DesignTokens.Spacing.small)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      DesignTokens.Palette.panelCardFill,
      in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
    )
  }
}

/// A note the companion drew on, as a chip that opens it. Used by context cards and Ask answers.
struct MeetingNoteChip: View {
  let title: String
  let help: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: DesignTokens.Spacing.xxSmall) {
        Image(systemName: "doc.text")
          .foregroundStyle(.tertiary)
        Text(title)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .font(DesignTokens.Typography.caption)
      .padding(.horizontal, DesignTokens.Spacing.xSmall)
      .frame(height: 22)
      .frame(maxWidth: 240)
      .fixedSize(horizontal: true, vertical: false)
      .background(DesignTokens.Palette.panelCardFill, in: Capsule(style: .continuous))
      .contentShape(Capsule(style: .continuous))
    }
    .buttonStyle(.plain)
    .help(help)
  }
}

/// Compact empty state that fits a 300pt-wide panel, unlike `ContentUnavailableView`.
struct MeetingCompanionEmptyState: View {
  let systemImage: String
  let title: String
  let message: String

  var body: some View {
    VStack(spacing: DesignTokens.Spacing.xxSmall) {
      Image(systemName: systemImage)
        .font(.system(size: 20, weight: .light))
        .foregroundStyle(.tertiary)
        .padding(.bottom, DesignTokens.Spacing.xxSmall)
      Text(title)
        .font(DesignTokens.Typography.headline)
      Text(message)
        .font(DesignTokens.Typography.secondary)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: 240)
    .frame(maxWidth: .infinity)
    .padding(.top, DesignTokens.Spacing.xLarge)
  }
}

/// Lays chips out left to right and wraps to a new row when the card runs out of width.
struct MeetingChipFlowLayout: Layout {
  var spacing: CGFloat = DesignTokens.Spacing.xxSmall

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
    let width = rows.map { $0.width }.max() ?? 0
    let height = rows.map { $0.height }.reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
    return CGSize(width: width, height: height)
  }

  func placeSubviews(
    in bounds: CGRect,
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout ()
  ) {
    var y = bounds.minY
    for row in arrange(width: bounds.width, subviews: subviews) {
      var x = bounds.minX
      for index in row.indices {
        let size = subviews[index].sizeThatFits(.unspecified)
        subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
        x += size.width + spacing
      }
      y += row.height + spacing
    }
  }

  private struct Row {
    var indices: [Int] = []
    var width: CGFloat = 0
    var height: CGFloat = 0
  }

  private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
    var rows: [Row] = []
    var current = Row()
    for index in subviews.indices {
      let size = subviews[index].sizeThatFits(.unspecified)
      let proposedWidth = current.indices.isEmpty ? size.width : current.width + spacing + size.width
      if proposedWidth > width, !current.indices.isEmpty {
        rows.append(current)
        current = Row()
      }
      current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
      current.height = max(current.height, size.height)
      current.indices.append(index)
    }
    if !current.indices.isEmpty { rows.append(current) }
    return rows
  }
}

extension View {
  /// The floating meeting surfaces (live panel, auto-start toast): material on the panel radius
  /// with a hairline edge.
  func meetingPanelSurface() -> some View {
    background(
      .regularMaterial,
      in: RoundedRectangle(cornerRadius: DesignTokens.Radius.panel, style: .continuous)
    )
    .overlay {
      RoundedRectangle(cornerRadius: DesignTokens.Radius.panel, style: .continuous)
        .strokeBorder(DesignTokens.Palette.panelSeparator, lineWidth: 0.5)
    }
  }
}
