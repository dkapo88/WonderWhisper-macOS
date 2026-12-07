import SwiftUI

/// Settings → Meetings: transcription, detection, trigger apps, AI notes, live context,
/// companion, Obsidian export, and webhooks. Replaces the collapsible footer under the meeting
/// list.
struct MeetingSettingsPane: View {
  @ObservedObject var coordinator: MeetingCoordinator
  let favoriteModels: [FavoriteOpenRouterModel]
  @State private var customTriggerBundleID = ""
  @State private var showingSummaryPromptEditor = false
  @State private var summaryPromptDraft = ""
  @State private var webhookEditorTarget: WebhookEditorTarget?

  var body: some View {
    SettingsPage {
      transcriptionSection
      speakersSection
      detectionSection
      triggerAppsSection
      notesSection
      liveContextSection
      obsidianSection
      webhooksSection
      if !coordinator.webhooks.deliveries.isEmpty {
        recentDeliveriesSection
      }
    }
    .onAppear { coordinator.refreshLiveMicrophoneApplications() }
    .sheet(isPresented: $showingSummaryPromptEditor) {
      MeetingSummaryPromptEditor(
        prompt: $summaryPromptDraft,
        onCancel: { showingSummaryPromptEditor = false },
        onSave: {
          coordinator.notePrompt = MeetingNoteGenerator.resolvedPrompt(summaryPromptDraft)
          showingSummaryPromptEditor = false
        }
      )
    }
    .sheet(item: $webhookEditorTarget) { target in
      MeetingWebhookEditorSheet(
        webhooks: coordinator.webhooks,
        endpoint: target.endpoint,
        onClose: { webhookEditorTarget = nil }
      )
    }
  }

  // MARK: - Transcription

  private var transcriptionSection: some View {
    Section {
      Picker(selection: $coordinator.transcriptionEngine) {
        ForEach(MeetingTranscriptionEngine.selectableCases) { engine in
          Text(engine.displayName).tag(engine)
        }
      } label: {
        SettingsRowLabel(title: "Engine", info: coordinator.transcriptionEngine.detail)
      }
      .disabled(coordinator.activeSessionID != nil || coordinator.isStarting)

      if coordinator.transcriptionEngine.usesSoniox {
        LabeledContent("Soniox") {
          if coordinator.hasSonioxAPIKey {
            StatusBadge(.ok, "Key saved, about $0.24 per meeting hour")
          } else {
            StatusBadge(.warning, "Add a Soniox key in Settings → Transcription")
          }
        }
      }
      if coordinator.transcriptionEngine.usesXAI {
        LabeledContent("xAI") {
          if coordinator.hasXAIAPIKey {
            StatusBadge(.ok, "Key saved, about $0.20–$0.40 per meeting hour")
          } else {
            StatusBadge(.warning, "Add an xAI key in Settings → Transcription")
          }
        }
      }
    } header: {
      Text("Transcription")
    } footer: {
      if coordinator.activeSessionID != nil {
        Text("The engine can't change while a meeting is recording.")
          .settingsFootnote()
      }
    }
  }

  // MARK: - Speakers

  private var speakersSection: some View {
    Section {
      TextField(
        text: $coordinator.userName,
        prompt: Text(MeetingSpeakerDirectory.defaultUserName)
      ) {
        SettingsRowLabel(title: "Your name", subtitle: "Labels your side of the transcript.")
      }
      Picker(selection: $coordinator.microphoneGateMode) {
        ForEach(MeetingMicrophoneGateMode.allCases) { mode in
          Text(mode.displayName).tag(mode)
        }
      } label: {
        SettingsRowLabel(
          title: "Microphone noise gate",
          info: coordinator.microphoneGateMode.detail
            + " Everything on your microphone is you, so the gate keeps silence and background "
            + "sound off your side; the saved audio is never gated. Mute in the meeting window "
            + "when you mute on the call. The gate applies from the next meeting."
        )
      }
      SettingsToggleRow(
        "Tell call voices apart on this Mac",
        subtitle: "After Parakeet meetings.",
        info: "Runs an on-device model after a Parakeet meeting; it downloads the first time it "
          + "runs. Cloud engines do this live.",
        isOn: $coordinator.localSpeakerPassEnabled
      )
      SettingsToggleRow(
        "Suggest names for unnamed speakers",
        subtitle: "You accept each one.",
        info: "Finds names said in the meeting with the summary model. Needs AI notes on.",
        isOn: $coordinator.speakerNameSuggestionsEnabled
      )
      .disabled(!coordinator.generateMeetingNotes)
    } header: {
      Text("Speakers")
    }
  }

  // MARK: - Detection

  private var detectionSection: some View {
    Section {
      SettingsToggleRow(
        "Start automatically when a call begins",
        subtitle: "Watches the trigger apps below.",
        isOn: $coordinator.automaticDetectionEnabled
      )
      SettingsToggleRow(
        "Show meeting companion",
        subtitle: "A floating window while recording.",
        info: "Shows the live transcript, context and notes.",
        isOn: $coordinator.meetingOverlayEnabled
      )
    } header: {
      SettingsSectionTitle(
        "Detection",
        info: "Manual meetings capture your microphone and all Mac audio. Automatic meetings "
          + "only capture system audio from the detected call app."
      )
    }
  }

  private var triggerAppsSection: some View {
    Section {
      ForEach(coordinator.triggerRules) { rule in
        LabeledContent {
          Button {
            coordinator.removeTriggerRule(rule)
          } label: {
            Image(systemName: "minus.circle")
          }
          .buttonStyle(.borderless)
          .help("Remove \(rule.displayName)")
          .accessibilityLabel("Remove \(rule.displayName)")
        } label: {
          Text(rule.displayName)
          Text("\(triggerModeLabel(rule.detectionMode)) · \(rule.bundleIDPrefix)")
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }

      ForEach(availableMicrophoneApplications) { application in
        LabeledContent {
          Button("Add") { coordinator.addTriggerApplication(application) }
            .accessibilityLabel("Add \(application.name)")
        } label: {
          Text(application.name)
          Text("Using the microphone now · \(application.bundleID)")
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }

      SettingsRow("Add by bundle ID") {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          TextField("Bundle ID", text: $customTriggerBundleID, prompt: Text("com.example.app"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(width: 200)
            .onSubmit(addCustomBundleID)
          Button("Add", action: addCustomBundleID)
            .disabled(trimmedCustomBundleID.isEmpty)
            .accessibilityLabel("Add bundle ID")
        }
      }

      HStack {
        Spacer()
        Button("Restore Defaults") { coordinator.restoreDefaultTriggerRules() }
      }
    } header: {
      SettingsSectionTitle(
        "Trigger apps",
        info: "Google Meet browsers still need an active Meet window, and Slack needs a Huddle. "
          + "Other apps start a meeting when they use the microphone."
      ) {
        Button {
          coordinator.refreshLiveMicrophoneApplications()
        } label: {
          Label("Refresh", systemImage: "arrow.clockwise")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help("Look for apps using the microphone now")
        .accessibilityLabel("Refresh apps using the microphone")
      }
    }
  }

  private var availableMicrophoneApplications: [MeetingMicrophoneApplication] {
    coordinator.liveMicrophoneApplications.filter {
      !coordinator.isTriggerApplicationConfigured($0)
    }
  }

  private var trimmedCustomBundleID: String {
    customTriggerBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func addCustomBundleID() {
    guard !trimmedCustomBundleID.isEmpty else { return }
    coordinator.addTriggerBundleID(trimmedCustomBundleID)
    customTriggerBundleID = ""
  }

  private func triggerModeLabel(_ mode: MeetingTriggerRule.DetectionMode) -> String {
    switch mode {
    case .slackHuddle: return "Huddle detection"
    case .googleMeet: return "Google Meet detection"
    case .microphone: return "Microphone activity"
    }
  }

  // MARK: - AI

  private var notesSection: some View {
    Section {
      SettingsToggleRow(
        "Generate notes after each meeting",
        subtitle: "Summarises with OpenRouter.",
        isOn: $coordinator.generateMeetingNotes
      )
      if coordinator.generateMeetingNotes {
        ModelPickerRow(
          title: "Summary model",
          selection: $coordinator.noteModel,
          favoriteModels: favoriteModels
        )
        SettingsRow("Summary prompt", subtitle: "Shapes the generated notes.") {
          Button("Edit…") {
            summaryPromptDraft = coordinator.notePrompt
            showingSummaryPromptEditor = true
          }
          .accessibilityLabel("Edit meeting summary prompt")
        }
      }
    } header: {
      SettingsSectionTitle(
        "AI notes",
        info: "When on, the finished transcript and your manual notes are sent to OpenRouter."
      )
    }
  }

  private var liveContextSection: some View {
    Section {
      SettingsToggleRow(
        "Search Obsidian during meetings",
        subtitle: "Shows related notes in the companion.",
        isOn: $coordinator.liveObsidianContextEnabled
      )
      if coordinator.liveObsidianContextEnabled {
        ModelPickerRow(
          title: "Context model",
          selection: $coordinator.contextModel,
          favoriteModels: favoriteModels
        )
      }
    } header: {
      SettingsSectionTitle(
        "Live context",
        info: "The vault is searched locally. A short recent transcript window and matching "
          + "note excerpts are sent to OpenRouter."
      )
    }
  }

  // MARK: - Obsidian

  private var obsidianSection: some View {
    Section {
      FolderPickerRow(
        title: "Vault",
        path: coordinator.obsidianVaultPath,
        placeholder: "No vault selected",
        showsClear: coordinator.obsidianVaultPath != nil,
        clearTitle: "Clear Vault and Export Folder",
        onChoose: coordinator.chooseObsidianVault,
        onClear: coordinator.clearObsidianVault
      )
      FolderPickerRow(
        title: "Export folder",
        path: coordinator.effectiveObsidianExportFolderPath,
        placeholder: coordinator.obsidianVaultPath == nil
          ? "Choose a vault first"
          : "Vault root",
        canChoose: coordinator.obsidianVaultPath != nil,
        showsClear: coordinator.obsidianExportFolderPath != nil,
        clearTitle: "Use Vault Root",
        onChoose: coordinator.chooseObsidianExportFolder,
        onClear: coordinator.clearObsidianExportFolder
      )
      SettingsToggleRow(
        "Export automatically",
        subtitle: "Saves each meeting as a Markdown note.",
        isOn: $coordinator.automaticallyExportToObsidian
      )
    } header: {
      Text("Obsidian")
    }
  }

  // MARK: - Webhooks

  private var webhooksSection: some View {
    Section {
      ForEach(coordinator.webhooks.endpoints) { endpoint in
        webhookRow(endpoint)
      }
      HStack {
        Spacer()
        Button("Add Webhook…") {
          webhookEditorTarget = WebhookEditorTarget(endpoint: nil)
        }
      }
    } header: {
      SettingsSectionTitle(
        "Webhooks",
        info: "When a meeting note finishes, WonderWhisper POSTs it as JSON (the same Markdown "
          + "as the Obsidian export, or just the summary) to every enabled webhook, retrying up "
          + "to 5 times, optionally split into several requests. Endpoints and their Keychain "
          + "secrets stay on this Mac."
      )
    }
  }

  private func webhookRow(_ endpoint: MeetingWebhookEndpoint) -> some View {
    LabeledContent {
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        Button("Send Test") { coordinator.webhooks.sendTest(to: endpoint.id) }
          .accessibilityLabel("Send a test to \(endpoint.displayName)")
        Button("Edit…") {
          webhookEditorTarget = WebhookEditorTarget(endpoint: endpoint)
        }
        .accessibilityLabel("Edit \(endpoint.displayName)")
        Toggle(
          "Enabled",
          isOn: Binding(
            get: { endpoint.isEnabled },
            set: { coordinator.webhooks.setEnabled($0, for: endpoint.id) }
          )
        )
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .accessibilityLabel("Enable \(endpoint.displayName)")
      }
    } label: {
      Text(endpoint.displayName)
      Text(endpoint.url)
        .lineLimit(1)
        .truncationMode(.middle)
      if let record = coordinator.webhooks.latestRecord(forEndpoint: endpoint.id) {
        webhookResult(record)
      }
    }
  }

  @ViewBuilder
  private func webhookResult(_ record: MeetingWebhookDeliveryRecord) -> some View {
    let prefix = record.event == .test ? "Test: " : ""
    let text = prefix + MeetingWebhookStatusFormatter.text(for: record)
    switch record.state {
    case .delivered:
      StatusBadge(StatusBadge.Kind.webhookDelivered(record), text)
    case .failed:
      StatusBadge(.error, text)
    case .queued, .sending, .retrying:
      StatusBadge(.neutral, text)
    }
  }

  private var recentDeliveriesSection: some View {
    Section {
      DisclosureGroup("Recent deliveries") {
        ForEach(coordinator.webhooks.deliveries.prefix(25)) { record in
          LabeledContent {
            if record.state == .failed {
              Button("Retry") { coordinator.retryWebhookDelivery(record) }
                .accessibilityLabel("Retry \(record.noteTitle)")
            }
          } label: {
            Text(record.event == .test ? "Test delivery" : record.noteTitle)
              .lineLimit(1)
            webhookResult(record)
            Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
          }
        }
      }
    } header: {
      SettingsSectionTitle(
        "Delivery history",
        info: "Only delivery results are kept, never the note content, secrets or header values."
      )
    }
  }
}

/// Which endpoint the webhook editor sheet is showing; nil endpoint means a new one.
private struct WebhookEditorTarget: Identifiable {
  let id = UUID()
  let endpoint: MeetingWebhookEndpoint?
}
