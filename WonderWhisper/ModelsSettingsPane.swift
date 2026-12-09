import SwiftUI

/// Settings → Models: LLM post-processing, favorite models, gateway keys, and OpenRouter
/// request options.
struct ModelsSettingsPane: View {
  @ObservedObject var vm: DictationViewModel
  @State private var showModelBrowser = false
  @State private var localURL = AppConfig.defaults.string(forKey: LocalLLMServer.baseURLKey)
    ?? LocalLLMServer.defaultBaseURL
  @State private var localModels: [String] = []
  @State private var localError: String?
  @State private var isFindingLocalModels = false

  var body: some View {
    SettingsPage {
      Section {
        SettingsToggleRow(
          "Clean up transcripts with an LLM",
          subtitle: "Off inserts the raw transcript.",
          isOn: $vm.simpleLLMEnabled
        )
      } header: {
        Text("Post-processing")
      }

      favoritesSection
      gatewaysSection
      localServerSection
      openRouterOptionsSection
    }
    .sheet(isPresented: $showModelBrowser) {
      OpenRouterModelBrowserView(vm: vm)
    }
  }

  private var favoritesSection: some View {
    Section {
      if vm.favoriteOpenRouterModels.isEmpty {
        Text("No favorites yet.")
          .foregroundStyle(.secondary)
      } else {
        ForEach(vm.favoriteOpenRouterModels) { favorite in
          favoriteRow(favorite)
        }
      }
      HStack {
        Spacer()
        Button("Browse Models…") { showModelBrowser = true }
      }
    } header: {
      SettingsSectionTitle(
        "Favorite models",
        info: "The active model is used for dictation and command cleanup. Favorites also "
          + "appear in the meeting model pickers."
      )
    }
  }

  private func favoriteRow(_ favorite: FavoriteOpenRouterModel) -> some View {
    let isActive = vm.simpleSelectedModel == favorite.id
    return LabeledContent {
      HStack(spacing: DesignTokens.Spacing.small) {
        if isActive {
          StatusBadge(.ok, "Active")
        } else {
          Button("Use") { vm.setActiveOpenRouterModel(id: favorite.id) }
            .accessibilityLabel("Use \(favorite.name)")
        }
        Button {
          vm.removeFavoriteOpenRouterModel(id: favorite.id)
        } label: {
          Image(systemName: "minus.circle")
        }
        .buttonStyle(.borderless)
        .help("Remove \(favorite.name) from favorites")
        .accessibilityLabel("Remove \(favorite.name) from favorites")
      }
    } label: {
      Text(favorite.name)
      Text(favorite.id)
        .monospaced()
    }
  }

  private var gatewaysSection: some View {
    Section {
      APIKeyRow(
        title: "OpenRouter",
        alias: AppConfig.openrouterAPIKeyAlias,
        prompt: "sk-or-…",
        onSave: vm.saveOpenRouterKey
      )
      APIKeyRow(
        title: "Vercel AI Gateway",
        alias: AppConfig.vercelGatewayAPIKeyAlias,
        onSave: vm.saveVercelGatewayKey
      )
    } header: {
      SettingsSectionTitle(
        "LLM gateways",
        info: "Each favorite routes through the gateway it was added from, so you can mix both "
          + "catalogs. Save a key for every gateway you use."
      )
    }
  }

  private var localServerSection: some View {
    Section {
      SettingsRow("Server URL") {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          TextField("Server URL", text: $localURL, prompt: Text(LocalLLMServer.defaultBaseURL))
            .labelsHidden()
            .monospaced()
            .frame(width: 240)
            .onSubmit { Task { await findLocalModels() } }
            .onChange(of: localURL) {
              localModels = []
              localError = nil
            }
          Menu {
            ForEach(LocalLLMServer.suggestions, id: \.url) { suggestion in
              Button(suggestion.name) {
                localURL = suggestion.url
                Task { await findLocalModels() }
              }
            }
          } label: {
            Image(systemName: "ellipsis.circle")
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .accessibilityLabel("Server presets")
        }
      }
      if let localError {
        StatusBadge(.error, localError)
      }
      ForEach(localModels, id: \.self) { model in
        let id = LocalLLMServer.modelPrefix + model
        SettingsRow(model) {
          if vm.favoriteOpenRouterModels.contains(where: { $0.id == id }) {
            StatusBadge(.ok, "Added")
          } else {
            Button("Add") { vm.addFavoriteOpenRouterModel(id: id, name: model) }
              .accessibilityLabel("Add \(model)")
          }
        }
      }
    } header: {
      SettingsSectionTitle(
        "Local server",
        info: "Use a model running on this Mac in Ollama or LM Studio. No key is needed. Plain "
          + "http works only for this Mac (localhost); any other host needs https. If the "
          + "server is not running, the raw transcript is inserted."
      ) {
        Button("Find Models") { Task { await findLocalModels() } }
          .disabled(isFindingLocalModels)
      }
    }
  }

  /// Saves the URL once it is valid, then lists the server's models. Runs only on request.
  private func findLocalModels() async {
    guard let base = LocalLLMServer.validatedBase(localURL) else {
      localError = "Use http only with localhost, 127.0.0.1 or ::1; other hosts need https."
      return
    }
    AppConfig.defaults.set(base.absoluteString, forKey: LocalLLMServer.baseURLKey)
    isFindingLocalModels = true
    defer { isFindingLocalModels = false }
    let result: Result<[String], Error>
    do { result = .success(try await LocalLLMServer.fetchModels(base: base)) } catch {
      result = .failure(error)
    }
    // A slower answer for a URL the user has since changed is dropped.
    guard LocalLLMServer.validatedBase(localURL) == base else { return }
    switch result {
    case .success(let models):
      localModels = models
      localError = models.isEmpty ? "The server has no models yet." : nil
    case .failure(let error):
      localModels = []
      localError = error.localizedDescription
    }
  }

  private var openRouterOptionsSection: some View {
    Section {
      Picker(selection: $vm.openrouterRouting) {
        Text("Auto").tag("auto")
        Text("Latency").tag("latency")
        Text("Throughput").tag("throughput")
      } label: {
        Text("Routing priority")
        Text("Auto picks the fastest provider for dictation cleanup and lets OpenRouter decide for everything else.")
      }
      .pickerStyle(.segmented)

      Picker(selection: $vm.openrouterReasoning) {
        ForEach(OpenRouterReasoningMode.allCases, id: \.self) { mode in
          Text(mode.displayName).tag(mode)
        }
      } label: {
        SettingsRowLabel(title: "Reasoning", info: vm.openrouterReasoning.detail)
      }
    } header: {
      SettingsSectionTitle(
        "OpenRouter options",
        info: "These apply to OpenRouter models only and are ignored for Vercel-routed models."
      )
    }
  }
}
