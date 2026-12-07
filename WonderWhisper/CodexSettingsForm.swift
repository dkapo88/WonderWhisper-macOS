import SwiftUI

/// Settings → Integrations → Codex.
struct CodexSettingsForm: View {
  @ObservedObject var vm: DictationViewModel
  @State private var isTestingConnection = false

  var body: some View {
    SettingsPage {
      Section {
        Toggle("Enable Codex voice tasks", isOn: $vm.codexEnabled)

        SettingsRow(
          "Task folder",
          info: "New tasks go in a task folder inside today's date folder."
        ) {
          TextField("Task folder", text: $vm.codexRootFolder, prompt: Text(CodexTaskDirectory.defaultRoot))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(width: 280)
        }

        SettingsRow("Connection", info: "Uses Codex's local App Server. No API key needed.") {
          HStack(spacing: DesignTokens.Spacing.small) {
            if let status = vm.codexConnectionStatus {
              StatusBadge.connection(vm.codexConnectionSucceeded, status)
                .textSelection(.enabled)
            }
            Button(action: testConnection) {
              if isTestingConnection {
                ProgressView().controlSize(.small)
              } else {
                Text("Test")
              }
            }
            .disabled(isTestingConnection)
            .accessibilityLabel("Test Codex connection")
          }
        }
      } header: {
        ExperimentalTitle(title: "Codex")
      }

      Section {
        SettingsToggleRow(
          "LLM post-processing",
          subtitle: "Cleans up with the Dictation prompt.",
          isOn: $vm.codexPostProcessingEnabled
        )
        SettingsToggleRow(
          "Include copied text",
          subtitle: "Attaches recently copied text.",
          isOn: $vm.codexClipboardContextEnabled
        )
        NumberStepperRow(
          title: "Copied text freshness",
          value: $vm.codexClipboardTimeoutSeconds,
          range: HermesClipboardContextPolicy.minimumRetentionWindow
            ... HermesClipboardContextPolicy.maximumRetentionWindow,
          unit: "s"
        )
        .disabled(!vm.codexClipboardContextEnabled)
      } header: {
        Text("Voice turns")
      }

      Section {
        SettingsToggleRow(
          "Pin new tasks in Codex",
          info: "Briefly opens the new task and uses Codex's Pin Task shortcut. Needs "
            + "Accessibility permission.",
          isOn: $vm.codexPinNewTasks
        )
        SettingsToggleRow(
          "Monitor all projectless tasks",
          subtitle: "Shows new replies from either app.",
          isOn: $vm.codexMonitorProjectlessTasks
        )
        SettingsRow("Try it", subtitle: "Set the shortcut in Shortcuts.") {
          HStack(spacing: DesignTokens.Spacing.small) {
            if vm.codexIsSending {
              ProgressView().controlSize(.small)
            }
            Button {
              vm.startCodexRecording()
            } label: {
              Label(
                vm.isCodexRecording ? "Send Recording" : "New Voice Task",
                systemImage: vm.isCodexRecording ? "paperplane" : "mic"
              )
            }
            .disabled(!vm.codexEnabled || vm.codexIsSending)
          }
        }
      } header: {
        SettingsSectionTitle(
          "Tasks",
          info: "Codex's local APIs are experimental, so a Codex update may need a "
            + "compatibility fix."
        )
      }
    }
  }

  private func testConnection() {
    isTestingConnection = true
    Task {
      await vm.testCodexConnection()
      await MainActor.run { isTestingConnection = false }
    }
  }
}
