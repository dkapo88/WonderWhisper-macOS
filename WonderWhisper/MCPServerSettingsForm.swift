import SwiftUI

/// Settings → Integrations → MCP server: lets AI agents read meetings through a local MCP
/// endpoint with a bearer token.
struct MCPServerSettingsForm: View {
  @ObservedObject var controller: MCPServerController
  @State private var portText = ""
  @State private var hostnameText = ""
  @State private var isTokenRevealed = false
  @State private var isConfirmingRegenerate = false
  @State private var portError: String?

  var body: some View {
    SettingsPage {
      serverSection
      tokenSection
      remoteSection
      helpSection
    }
    .onAppear {
      portText = String(controller.port)
      hostnameText = controller.tailscaleHostname
      controller.loadToken()
    }
    .onDisappear { isTokenRevealed = false }
  }

  // MARK: - Server

  private var serverSection: some View {
    Section {
      Toggle(isOn: Binding(get: { controller.isEnabled }, set: controller.setEnabled)) {
        Text("Enable MCP server")
        Text("Agents can list, read and search your meetings. They can't change anything.")
      }

      LabeledContent("Status") {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          statusBadge
          if canRetry {
            Button("Try Again") { controller.restart() }
          }
        }
      }

      LabeledContent {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          TextField("Port", text: $portText)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(width: 80)
            .onSubmit(applyPort)
            .accessibilityLabel("Port")
          if portText != String(controller.port) {
            Button("Apply", action: applyPort)
          }
        }
      } label: {
        Text("Port")
        Text(portError ?? "Listens on this Mac only (127.0.0.1). Default \(MCPServerController.defaultPort).")
      }

      LabeledContent("Local URL") {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          Text(controller.localURL)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .fixedSize()
          Button("Copy") { controller.copyToPasteboard(controller.localURL) }
            .accessibilityLabel("Copy local URL")
        }
      }
    } header: {
      Text("MCP server")
    } footer: {
      Text("Off by default. When off, nothing listens. Meeting notes and transcripts are read "
        + "only; agents can't record, edit, delete or send anything.")
        .settingsFootnote()
    }
  }

  @ViewBuilder
  private var statusBadge: some View {
    switch controller.status {
    case .stopped:
      StatusBadge(.neutral, "Stopped")
    case .starting:
      StatusBadge(.info, "Starting…")
    case let .running(port):
      StatusBadge(.ok, "Running on port \(port)")
    case let .portInUse(port):
      StatusBadge(.error, "Port \(port) is in use. Choose another port.")
    case let .failed(message):
      StatusBadge(.error, "Couldn't start: \(message)")
    }
  }

  private var canRetry: Bool {
    switch controller.status {
    case .portInUse, .failed: return true
    default: return false
    }
  }

  private func applyPort() {
    let trimmed = portText.trimmingCharacters(in: .whitespaces)
    guard let value = Int(trimmed), controller.setPort(value) else {
      portError = "Enter a port from \(MCPServerController.portRange.lowerBound) to "
        + "\(MCPServerController.portRange.upperBound)."
      return
    }
    portError = nil
    portText = String(controller.port)
  }

  // MARK: - Token

  private var tokenSection: some View {
    Section {
      LabeledContent {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          if let token = controller.token {
            Text(isTokenRevealed ? token : MCPToken.masked(token))
              .font(.callout.monospaced())
              .textSelection(.enabled)
              .lineLimit(1)
              .truncationMode(.middle)
              .accessibilityLabel(isTokenRevealed ? "Access token" : "Access token, hidden")
            Button(isTokenRevealed ? "Hide" : "Reveal") { isTokenRevealed.toggle() }
            Button("Copy") { controller.copyToPasteboard(token) }
              .accessibilityLabel("Copy access token")
          } else {
            StatusBadge(.warning, "No token")
          }
        }
      } label: {
        Text("Access token")
        Text("Agents send it as Authorization: Bearer <token>.")
      }

      if let error = controller.tokenError {
        StatusBadge(.error, error)
      }

      Button("Regenerate Token…") { isConfirmingRegenerate = true }
        .confirmationDialog(
          "Regenerate the access token?",
          isPresented: $isConfirmingRegenerate
        ) {
          Button("Regenerate", role: .destructive) {
            controller.regenerateToken()
          }
        } message: {
          Text("The current token stops working at once. Give your agents the new one.")
        }
    } header: {
      Text("Access")
    } footer: {
      Text("The token is kept in your Keychain. Anyone with it can read your meetings, so "
        + "only give it to agents you trust.")
        .settingsFootnote()
    }
  }

  // MARK: - Remote

  private var remoteSection: some View {
    Section {
      LabeledContent {
        TextField("Tailscale hostname", text: $hostnameText,
                  prompt: Text("your-mac.your-tailnet.ts.net"))
          .labelsHidden()
          .textFieldStyle(.roundedBorder)
          .frame(width: 260)
          .onSubmit { controller.setTailscaleHostname(hostnameText) }
          .onChange(of: hostnameText) { _, value in controller.setTailscaleHostname(value) }
          .accessibilityLabel("Tailscale hostname")
      } label: {
        Text("Tailscale hostname")
        Text(controller.tailscaleHostnameIsInvalid
          ? "That isn't a valid hostname."
          : "Optional. Allows requests that Tailscale Serve forwards from this name.")
      }

      if let remoteURL = controller.remoteURL {
        LabeledContent("Remote URL") {
          HStack(spacing: DesignTokens.Spacing.xSmall) {
            Text(remoteURL)
              .font(.callout.monospaced())
              .textSelection(.enabled)
              .lineLimit(1)
              .truncationMode(.middle)
            Button("Copy") { controller.copyToPasteboard(remoteURL) }
              .accessibilityLabel("Copy remote URL")
          }
        }
      }
    } header: {
      Text("Remote access")
    } footer: {
      Text("For agents on your other devices, run Tailscale Serve on this Mac to forward "
        + "https://<hostname> to port \(String(controller.port)). WonderWhisper doesn't "
        + "change your Tailscale settings. Only devices on your tailnet can reach it.")
        .settingsFootnote()
    }
  }

  // MARK: - Help

  private var exampleConfig: String {
    """
    {
      "mcpServers": {
        "wonderwhisper": {
          "type": "http",
          "url": "\(controller.remoteURL ?? controller.localURL)",
          "headers": { "Authorization": "Bearer <your-token>" }
        }
      }
    }
    """
  }

  private var helpSection: some View {
    Section {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
        Text("Add WonderWhisper to your agent as a Streamable HTTP MCP server with the URL "
          + "above and the access token in the Authorization header. For example:")
          .settingsFootnote()
        Text(exampleConfig)
          .font(.caption.monospaced())
          .textSelection(.enabled)
          .padding(DesignTokens.Spacing.xSmall)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
              .fill(Color(nsColor: .textBackgroundColor))
          )
        HStack {
          Spacer()
          Button("Copy Example") { controller.copyToPasteboard(exampleConfig) }
            .accessibilityLabel("Copy example configuration")
        }
        Text("Replace <your-token> with the access token. Tools: list_meetings, get_meeting, "
          + "search_meetings.")
          .settingsFootnote()
      }
    } header: {
      Text("How to connect")
    }
  }
}
