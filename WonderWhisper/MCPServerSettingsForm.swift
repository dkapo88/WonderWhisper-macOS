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
  @State private var isConfirmingPublic = false

  /// Accessibility identifiers of the public access controls, for VoiceOver and tests.
  enum ControlID {
    static let turnOffPublic = "mcp.public.turnOff"
    static let turnOnPublic = "mcp.public.turnOn"
    static let checkPublic = "mcp.public.check"
    static let clearLog = "mcp.accessLog.clear"
  }

  /// The access log rows shown; the log itself keeps more.
  static let visibleLogEntries = 50

  var body: some View {
    SettingsPage {
      if let publicURL = controller.publicURL {
        publicWarningSection(publicURL)
      }
      serverSection
      tokenSection
      remoteSection
      publicSection
      accessLogSection
      helpSection
    }
    .onAppear {
      portText = String(controller.port)
      hostnameText = controller.tailscaleHostname
      controller.loadToken()
      if controller.status == .running(port: controller.port),
         controller.publicAccess == .unknown {
        controller.refreshPublicAccess()
      }
    }
    .onDisappear { isTokenRevealed = false }
  }

  // MARK: - Server

  private var serverSection: some View {
    Section {
      SettingsToggleRow(
        "Enable MCP server",
        subtitle: "Agents can read meetings, not change them.",
        isOn: Binding(get: { controller.isEnabled }, set: controller.setEnabled)
      )

      LabeledContent("Status") {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          statusBadge
          if canRetry {
            Button("Try Again") { controller.restart() }
          }
        }
      }

      SettingsRow(
        "Port",
        subtitle: portError ?? "This Mac only.",
        info: "Listens on 127.0.0.1. Default \(MCPServerController.defaultPort)."
      ) {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          TextField("Port", text: $portText)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(width: 80)
            .onSubmit(applyPort)
          if portText != String(controller.port) {
            Button("Apply", action: applyPort)
          }
        }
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
      SettingsSectionTitle(
        "MCP server",
        info: "Lets agents list, read and search your meetings. Off by default; when off, "
          + "nothing listens. Notes and transcripts are read only; agents can't record, edit, "
          + "delete or send anything."
      )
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
      SettingsRow("Access token", info: "Agents send it as Authorization: Bearer <token>.") {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          if let token = controller.token {
            Text(isTokenRevealed ? token : MCPToken.masked(token))
              .font(.callout.monospaced())
              .textSelection(.enabled)
              .lineLimit(1)
              .truncationMode(.middle)
            Button(isTokenRevealed ? "Hide" : "Reveal") { isTokenRevealed.toggle() }
            Button("Copy") { controller.copyToPasteboard(token) }
              .accessibilityLabel("Copy access token")
          } else {
            StatusBadge(.warning, "No token")
          }
        }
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
      SettingsSectionTitle(
        "Access",
        info: "The token is kept in your Keychain. Anyone with it can read your meetings, so "
          + "only give it to agents you trust."
      )
    }
  }

  // MARK: - Remote

  private var remoteSection: some View {
    Section {
      SettingsRow(
        "Tailscale hostname",
        subtitle: controller.tailscaleHostnameIsInvalid
          ? "That isn't a valid hostname."
          : "Optional.",
        info: "Allows requests that Tailscale Serve forwards from this name."
      ) {
        TextField("Tailscale hostname", text: $hostnameText,
                  prompt: Text("your-mac.your-tailnet.ts.net"))
          .labelsHidden()
          .textFieldStyle(.roundedBorder)
          .frame(width: 260)
          .onSubmit { controller.setTailscaleHostname(hostnameText) }
          .onChange(of: hostnameText) { _, value in controller.setTailscaleHostname(value) }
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
      SettingsSectionTitle(
        "Remote access",
        info: "For agents on your other devices, run Tailscale Serve on this Mac to forward "
          + "https://<hostname> to port \(String(controller.port)). WonderWhisper doesn't "
          + "change Serve settings. Only devices on your tailnet can reach it. For cloud "
          + "agents, see Public access."
      )
    }
  }

  // MARK: - Public access

  /// Shown at the top of the page whenever the server is reachable from the internet.
  private func publicWarningSection(_ publicURL: String) -> some View {
    Section {
      HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xSmall) {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxSmall) {
          StatusBadge(.warning, "Publicly reachable")
          Text("Anyone on the internet can reach \(publicURL). Requests still need the "
            + "access token.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: DesignTokens.Spacing.xSmall)
        Button("Turn Off Public Access") { controller.turnOffPublicAccess() }
          .accessibilityIdentifier(ControlID.turnOffPublic)
          .hitTestAnchor(ControlID.turnOffPublic)
      }
    }
  }

  private var publicSection: some View {
    Section {
      LabeledContent("Tailscale Funnel") {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          publicStatusBadge
          Button("Check Again") { controller.refreshPublicAccess() }
            .disabled(isPublicWorking)
            .accessibilityIdentifier(ControlID.checkPublic)
            .hitTestAnchor(ControlID.checkPublic)
        }
      }

      if let publicURL = controller.publicURL {
        LabeledContent("Public URL") {
          HStack(spacing: DesignTokens.Spacing.xSmall) {
            Text(publicURL)
              .font(.callout.monospaced())
              .textSelection(.enabled)
              .lineLimit(1)
              .truncationMode(.middle)
            Button("Copy") { controller.copyToPasteboard(publicURL) }
              .accessibilityLabel("Copy public URL")
          }
        }
      } else {
        SettingsRow(
          "Public access",
          subtitle: controller.publicAccessBlocker ?? "Off. Only this Mac and your tailnet.",
          info: "Cloud agents such as Claude.ai connectors can't join your tailnet. Funnel "
            + "gives them a public HTTPS address that forwards to this Mac."
        ) {
          Button("Make Publicly Reachable…") { isConfirmingPublic = true }
            .disabled(controller.publicAccessBlocker != nil || isPublicWorking)
            .accessibilityIdentifier(ControlID.turnOnPublic)
            .hitTestAnchor(ControlID.turnOnPublic)
            .confirmationDialog(
              "Make the MCP server reachable from the internet?",
              isPresented: $isConfirmingPublic
            ) {
              Button("Make Publicly Reachable", role: .destructive) {
                controller.turnOnPublicAccess()
              }
            } message: {
              Text("Tailscale Funnel publishes https://<this Mac's tailnet name>/mcp. Anyone "
                + "with the access token can read your meetings. You can turn it off at any "
                + "time.")
            }
        }
      }
    } header: {
      SettingsSectionTitle(
        "Public access",
        info: "Uses Tailscale Funnel: Tailscale serves HTTPS on port 443 of this Mac's tailnet "
          + "name and forwards to 127.0.0.1. The server itself still listens only on this "
          + "Mac. Every request needs the access token, and public requests have stricter "
          + "limits. It ends when WonderWhisper quits. Needs Tailscale signed in and Funnel "
          + "allowed for your tailnet."
      )
    }
  }

  private var isPublicWorking: Bool {
    switch controller.publicAccess {
    case .working, .checking: return true
    default: return false
    }
  }

  @ViewBuilder
  private var publicStatusBadge: some View {
    switch controller.publicAccess {
    case .unknown:
      StatusBadge(.neutral, "Not checked")
    case .checking:
      StatusBadge(.info, "Checking…")
    case let .unavailable(reason):
      StatusBadge(.neutral, reason)
    case .off:
      StatusBadge(.neutral, "Off")
    case .on:
      StatusBadge(.warning, "On: publicly reachable")
    case let .conflict(hostname):
      StatusBadge(.error, "https://\(hostname) already serves something else.")
    case let .working(turningOn):
      StatusBadge(.info, turningOn ? "Turning on…" : "Turning off…")
    case let .failed(message):
      StatusBadge(.error, message)
    }
  }

  // MARK: - Access log

  private var accessLogSection: some View {
    Section {
      if controller.accessLog.isEmpty {
        Text("No requests since the app started.")
          .font(.callout)
          .foregroundStyle(.secondary)
      } else {
        ForEach(controller.accessLog.prefix(Self.visibleLogEntries)) { entry in
          MCPAccessLogRow(entry: entry)
        }
      }
    } header: {
      SettingsSectionTitle(
        "Access log",
        info: "The last \(MCPAccessLog.defaultCapacity) requests, kept in memory only. It "
          + "never holds tokens, addresses or what agents searched for."
      ) {
        Button("Clear") { controller.clearAccessLog() }
          .disabled(controller.accessLog.isEmpty)
          .accessibilityIdentifier(ControlID.clearLog)
          .hitTestAnchor(ControlID.clearLog)
      }
    }
  }

  // MARK: - Help

  private var exampleConfig: String {
    """
    {
      "mcpServers": {
        "wonderwhisper": {
          "type": "http",
          "url": "\(controller.publicURL ?? controller.remoteURL ?? controller.localURL)",
          "headers": { "Authorization": "Bearer <your-token>" }
        }
      }
    }
    """
  }

  private var helpSection: some View {
    Section {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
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
      }
    } header: {
      SettingsSectionTitle(
        "How to connect",
        info: "Add WonderWhisper to your agent as a Streamable HTTP MCP server with the URL "
          + "above and the access token in the Authorization header, as in this example. "
          + "Replace <your-token> with the access token. Tools: list_meetings, get_meeting, "
          + "search_meetings."
      )
    }
  }
}

/// One access log line: time, where it came from, what was asked and how it ended.
struct MCPAccessLogRow: View {
  let entry: MCPAccessLogEntry

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      Text(entry.date, format: .dateTime.hour().minute().second())
        .font(.callout.monospacedDigit())
        .foregroundStyle(.secondary)
      Text(entry.isPublic ? "Public" : "Local")
        .font(.caption)
        .foregroundStyle(entry.isPublic ? DesignTokens.Palette.warning : .secondary)
      Text(entry.summary)
        .font(.callout.monospaced())
        .lineLimit(1)
        .truncationMode(.tail)
      if entry.repeats > 1 {
        Text("×\(entry.repeats)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: DesignTokens.Spacing.xSmall)
      StatusBadge(Self.kind(entry.outcome), "\(Self.label(entry.outcome)) (\(entry.status))")
    }
    .accessibilityElement(children: .combine)
  }

  static func kind(_ outcome: MCPAccessOutcome) -> StatusBadge.Kind {
    switch outcome {
    case .allowed: return .ok
    case .badRequest, .publicAccessOff: return .neutral
    case .unauthorized, .forbidden, .rateLimited, .lockedOut: return .warning
    case .failed: return .error
    }
  }

  static func label(_ outcome: MCPAccessOutcome) -> String {
    switch outcome {
    case .allowed: return "OK"
    case .unauthorized: return "Wrong token"
    case .lockedOut: return "Locked out"
    case .rateLimited: return "Rate limited"
    case .forbidden: return "Refused"
    case .publicAccessOff: return "Public access off"
    case .badRequest: return "Bad request"
    case .failed: return "Error"
    }
  }
}
