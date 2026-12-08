import SwiftUI

/// Settings → General: iCloud sync, dictation output and updates. The exemplar page for the
/// design system: three cards, one short line per row, longer help behind info buttons.
struct GeneralSettingsPane: View {
  @ObservedObject var vm: DictationViewModel
  @ObservedObject private var updater = UpdaterController.shared

  var body: some View {
    SettingsPage {
      SettingsSyncSection(sync: SettingsSyncService.shared, records: vm.recordSync)

      Section("Dictation") {
        SettingsToggleRow(
          "Paste as rich text",
          subtitle: "Keeps lists and bold in apps that support them.",
          info: "Bullets, numbered lists and bold or italic text arrive as real formatting in "
            + "apps that accept it, such as Slack, Notes and Mail. Plain text is always "
            + "included.",
          isOn: $vm.pasteFormatted
        )
        HistoryRetentionRow(history: vm.history)
      }

      Section("Updates") {
        SettingsRow(
          "Version \(Self.displayVersion)",
          subtitle: "Checks daily.",
          info: "Updates are verified against the developer signature before installing, so "
            + "your macOS permissions carry over."
        ) {
          Button("Check for Updates…") { updater.checkForUpdates() }
            .disabled(!updater.canCheckForUpdates)
        }
      }
    }
  }

  static var displayVersion: String {
    let info = Bundle.main.infoDictionary
    let short = info?["CFBundleShortVersionString"] as? String ?? "unknown"
    let build = info?["CFBundleVersion"] as? String ?? ""
    return build.isEmpty || build == short ? short : "\(short) (\(build))"
  }
}
