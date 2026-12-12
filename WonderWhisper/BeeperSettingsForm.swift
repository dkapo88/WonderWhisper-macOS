import SwiftUI

/// Settings → Integrations → Beeper.
struct BeeperSettingsForm: View {
  @Bindable var beeper: BeeperController
  /// Owns the recording flow behind "Record Message".
  let vm: DictationViewModel
  @State private var isTestingConnection = false

  var body: some View {
    SettingsPage {
      connectionSection
      chatsSection
      sendingSection
      repliesSection
      activitySection
    }
  }

  // MARK: - Connection

  private var connectionSection: some View {
    Section {
      Toggle("Enable Beeper voice send", isOn: $beeper.isEnabled)

      SettingsRow("API URL", info: "Beeper Desktop API usually runs locally on port 23373.") {
        TextField(
          "API URL",
          text: $beeper.baseURLString,
          prompt: Text(AppConfig.defaultBeeperBaseURLString)
        )
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .frame(width: 260)
      }

      APIKeyRow(
        title: "Access token",
        alias: AppConfig.beeperAccessTokenAlias,
        detail: "From Beeper Desktop's Approved connections.",
        onSave: beeper.saveBeeperAccessToken
      )

      LabeledContent {
        HStack(spacing: DesignTokens.Spacing.small) {
          if let status = beeper.connectionStatus {
            StatusBadge.connection(beeper.connectionSucceeded, status)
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
          .accessibilityLabel("Test Beeper connection")
        }
      } label: {
        Text("Connection")
      }
    } header: {
      ExperimentalTitle(title: "Beeper", info: ExperimentalBadge.explanation)
    }
  }

  // MARK: - Chats

  private var chatsSection: some View {
    Section {
      if beeper.chats.isEmpty {
        Text("No chats yet.")
          .foregroundStyle(.secondary)
      } else {
        ForEach($beeper.chats) { $entry in
          chatRow($entry)
        }
      }
    } header: {
      SettingsSectionTitle(
        "Chats",
        info: "Create the access token in Beeper Desktop under Settings → Integrations → "
          + "Approved connections. WonderWhisper only sends to these chats. Checked chats are "
          + "monitored for replies; the starred chat receives new voice messages."
      ) {
        Button {
          beeper.chats.append(BeeperChatEntry())
        } label: {
          Label("Add Chat", systemImage: "plus")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
      }
    }
  }

  private func chatRow(_ entry: Binding<BeeperChatEntry>) -> some View {
    let chat = entry.wrappedValue
    let isDefault = chat.id == defaultChatEntryID
    let name = chat.alias.isEmpty ? "chat" : chat.alias
    return HStack(spacing: DesignTokens.Spacing.xSmall) {
      Toggle("Monitor \(name)", isOn: entry.isEnabled)
        .toggleStyle(.checkbox)
        .tint(DesignTokens.Palette.controlTint)
        .labelsHidden()
        .help(chat.isEnabled ? "Monitored. Uncheck to pause." : "Paused.")
        .accessibilityLabel("Monitor \(name)")

      TextField("Label", text: entry.alias, prompt: Text("Label (e.g. Work group)"))
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: 170)

      TextField("Chat ID", text: entry.chatID, prompt: Text("Chat ID"))
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .font(.body.monospaced())

      Button {
        makeDefault(chat)
      } label: {
        Image(systemName: isDefault ? "star.fill" : "star")
          .foregroundStyle(isDefault ? Color.primary : Color.secondary)
      }
      .buttonStyle(.borderless)
      .disabled(!chat.isEnabled || isDefault)
      .help(isDefault ? "Default chat" : "Make default")
      .accessibilityLabel(isDefault ? "\(name) is the default chat" : "Make \(name) default")

      Button {
        beeper.chats.removeAll { $0.id == chat.id }
      } label: {
        Image(systemName: "minus.circle")
      }
      .buttonStyle(.borderless)
      .help("Remove chat")
      .accessibilityLabel("Remove \(name)")
    }
    .opacity(chat.isEnabled ? 1 : 0.6)
  }

  /// The first enabled row with a non-blank chat ID (matches `beeper.defaultChatID`).
  private var defaultChatEntryID: UUID? {
    beeper.chats.first {
      $0.isEnabled && !$0.chatID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }?.id
  }

  private func makeDefault(_ entry: BeeperChatEntry) {
    guard let index = beeper.chats.firstIndex(where: { $0.id == entry.id }) else { return }
    beeper.chats.insert(beeper.chats.remove(at: index), at: 0)
  }

  // MARK: - Sending

  private var sendingSection: some View {
    Section {
      SettingsToggleRow(
        "LLM post-processing",
        subtitle: "Cleans up with the Dictation prompt.",
        isOn: $beeper.postProcessingEnabled
      )
      SettingsToggleRow(
        "Include copied text",
        subtitle: "Attaches recently copied text.",
        isOn: $beeper.clipboardContextEnabled
      )
      NumberStepperRow(
        title: "Copied text freshness",
        value: $beeper.clipboardTimeoutSeconds,
        range: HermesClipboardContextPolicy.minimumRetentionWindow
          ... HermesClipboardContextPolicy.maximumRetentionWindow,
        unit: "s"
      )
      .disabled(!beeper.clipboardContextEnabled)
    } header: {
      Text("Sending")
    }
  }

  private var repliesSection: some View {
    Section {
      SettingsToggleRow(
        "Show response window",
        subtitle: "Shows the first reply after sending.",
        isOn: $beeper.responseMonitoringEnabled
      )
      if beeper.responseMonitoringEnabled {
        NumberStepperRow(
          title: "Check for replies every",
          value: $beeper.responsePollingIntervalSeconds,
          range: 2...60,
          unit: "s"
        )
        SettingsRow(
          "Ignore replies containing",
          info: "Comma-separated. Skips intermediate tool-call messages."
        ) {
          TextField(
            "Ignore replies containing",
            text: $beeper.responseFilterKeywords,
            prompt: Text("running, bash, tool")
          )
          .labelsHidden()
          .textFieldStyle(.roundedBorder)
          .frame(width: 220)
        }
      }
      SettingsToggleRow(
        "Don't show when Telegram or Beeper is focused",
        isOn: $beeper.suppressWhenChatAppFrontmost
      )
      NumberStepperRow(
        title: "Response window text size",
        subtitle: "Applies to new windows.",
        value: $beeper.responseWindowFontSize,
        range: 11...28,
        unit: "pt"
      )
    } header: {
      Text("Replies")
    }
  }

  // MARK: - Activity

  private var activitySection: some View {
    Section {
      SettingsRow("Try it", subtitle: "Set the shortcut in Shortcuts.") {
        HStack(spacing: DesignTokens.Spacing.small) {
          if beeper.isSending {
            ProgressView().controlSize(.small)
          }
          if beeper.isAwaitingResponse {
            StatusBadge(.neutral, "Waiting for response")
          }
          Button {
            vm.startBeeperRecording()
          } label: {
            Label(
              beeper.isRecording ? "Send Recording" : "Voice Message",
              systemImage: beeper.isRecording ? "paperplane" : "mic"
            )
          }
          .disabled(!beeper.isEnabled || beeper.isSending)
        }
      }

      if !beeper.lastSentText.isEmpty {
        LabeledContent("Last sent") {
          Text(beeper.lastSentText)
            .textSelection(.enabled)
            .multilineTextAlignment(.trailing)
            .lineLimit(4)
        }
      }

      if !beeper.lastResponseText.isEmpty {
        LabeledContent(
          beeper.lastResponseSender.isEmpty
            ? "Last response"
            : "Last response from \(beeper.lastResponseSender)"
        ) {
          Text(beeper.lastResponseText)
            .textSelection(.enabled)
            .multilineTextAlignment(.trailing)
            .lineLimit(4)
        }
      }
    } header: {
      Text("Activity")
    }
  }

  private func testConnection() {
    isTestingConnection = true
    Task {
      await beeper.testBeeperConnection()
      await MainActor.run { isTestingConnection = false }
    }
  }
}
