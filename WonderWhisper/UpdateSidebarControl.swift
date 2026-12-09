import SwiftUI

/// The update control at the trailing end of the main window sidebar's Settings row.
///
/// Idle it is a small refresh icon that runs a quiet check, then shows a spinner and a brief
/// tick (or a warning when the check failed) in the same spot. Once an update is known it is a
/// small filled "Update" capsule (text only, so Settings keeps its row at the sidebar's 180 pt
/// minimum) that opens Sparkle's update window to install it.
struct UpdateSidebarControl: View {
  @ObservedObject var updates: UpdateAvailability

  /// Identifiers for off-screen click tests (`hitTestAnchor`).
  enum ControlID {
    static let check = "sidebar.update.check"
    static let install = "sidebar.update.install"
  }

  enum Layout {
    static let iconSize: CGFloat = 22
  }

  var body: some View {
    Group {
      switch updates.status {
      case .updateAvailable(let version):
        installButton(version: version)
      case .idle, .checking, .upToDate, .unavailable:
        checkButton
      }
    }
    .animation(.easeOut(duration: 0.15), value: updates.status)
  }

  private var checkButton: some View {
    Button(action: updates.performPrimaryAction) {
      checkSymbol
        .frame(width: Layout.iconSize, height: Layout.iconSize)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(updates.status == .checking)
    .hitTestAnchor(ControlID.check)
    .help(checkHelp)
    .accessibilityLabel(checkHelp)
  }

  @ViewBuilder private var checkSymbol: some View {
    switch updates.status {
    case .checking:
      ProgressView()
        .controlSize(.mini)
        .tint(DesignTokens.Palette.controlTint)
    case .upToDate:
      Image(systemName: "checkmark.circle")
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(DesignTokens.Palette.success)
    case .unavailable:
      Image(systemName: "exclamationmark.triangle")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(DesignTokens.Palette.warning)
    case .idle, .updateAvailable:
      Image(systemName: "arrow.triangle.2.circlepath")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
    }
  }

  private var checkHelp: String {
    switch updates.status {
    case .checking: return "Checking for updates"
    case .upToDate: return "WonderWhisper is up to date"
    case .unavailable: return "Couldn\u{2019}t check for updates. Click to try again."
    case .idle, .updateAvailable: return "Check for Updates"
    }
  }

  private func installButton(version: String?) -> some View {
    let help = version.map { "Version \($0) is ready to install" } ?? "An update is ready to install"
    return Button(action: updates.performPrimaryAction) {
      Text("Update")
        .font(.system(size: 11, weight: .semibold))
        .lineLimit(1)
        .foregroundStyle(DesignTokens.Palette.onPrimary)
        .padding(.horizontal, DesignTokens.Spacing.xSmall)
        .frame(height: Layout.iconSize - 4)
        .background(Capsule().fill(DesignTokens.Palette.primary))
        .contentShape(Capsule())
        // The row keeps the check icon's height, so it does not move when this appears.
        .frame(height: Layout.iconSize)
    }
    .buttonStyle(.plain)
    .fixedSize()
    .hitTestAnchor(ControlID.install)
    .help(help)
    .accessibilityLabel(help)
  }
}
