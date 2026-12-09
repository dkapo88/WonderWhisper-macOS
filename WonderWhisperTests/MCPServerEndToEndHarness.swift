import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WonderWhisper

/// Opt-in helpers for hands-on checks of the MCP server inside the Debug app process (the test
/// host), with made-up meetings only. Neither runs in a normal test pass.
///
/// End-to-end with a real client:
/// `TEST_RUNNER_WW_MCP_E2E_SECONDS=120 TEST_RUNNER_WW_MCP_E2E_PORT=47373
///  TEST_RUNNER_WW_MCP_E2E_TOKEN=wwmcp_made-up xcodebuild test
///  -only-testing:WonderWhisperTests/MCPServerEndToEndHarness/serveMadeUpMeetings()`
/// then point an MCP client at `http://127.0.0.1:47373/mcp`.
///
/// Settings renders: `TEST_RUNNER_WW_RENDER_DIR=/path xcodebuild test
///  -only-testing:WonderWhisperTests/MCPServerEndToEndHarness/renderSettings()`.
@MainActor
struct MCPServerEndToEndHarness {
  private static let environment = ProcessInfo.processInfo.environment
  private static let serveSeconds = environment["WW_MCP_E2E_SECONDS"].flatMap(Double.init)
  private static let renderDirectory = environment["WW_RENDER_DIR"]

  @Test(.enabled(if: serveSeconds != nil))
  func serveMadeUpMeetings() async throws {
    let seconds = try #require(Self.serveSeconds)
    let port = Int(Self.environment["WW_MCP_E2E_PORT"] ?? "") ?? 47373
    let token = try #require(Self.environment["WW_MCP_E2E_TOKEN"])
    let store = try MCPTestMeetingStore()
    let base = Date(timeIntervalSince1970: 1_796_000_000)
    try store.add(MCPTestMeetingStore.meeting(
      title: "Made-up budget review", startedAt: base, minutes: 45,
      attendees: ["Priya Natarajan", "Tom Okafor"],
      notes: "## Summary\nAgreed the made-up Q3 budget for the café refit.",
      tokens: [
        MCPTestMeetingStore.token(.microphone, 0, " Let's start with the budget."),
        MCPTestMeetingStore.token(.systemAudio, 5, " The refit quote came in high.",
                                  speaker: "1"),
        MCPTestMeetingStore.token(.microphone, 12, " Then we trim the lighting.")
      ]
    ), manualNotes: "Email Tom about the zebra lamp.")
    try store.add(MCPTestMeetingStore.meeting(
      title: "Made-up hiring sync", startedAt: base.addingTimeInterval(86_400), minutes: 20,
      notes: "Two made-up candidates for the coach role.",
      tokens: [MCPTestMeetingStore.token(.systemAudio, 3,
                                         " We should call the second candidate back.",
                                         speaker: "1")]
    ))
    let gate = MCPRequestGate(
      policy: MCPHostPolicy(port: port, tailscaleHostname: nil),
      authenticator: MCPBearerTokenAuthenticator(token: token)
    )
    let server = MCPHTTPServer(
      port: port, gate: gate,
      handler: MCPProtocolHandler(tools: MCPMeetingTools(
        reader: MCPMeetingReader(rootDirectory: store.meetingsDirectory),
        timeZone: TimeZone(identifier: "UTC") ?? .current))
    )
    server.start()
    defer { server.stop() }
    for _ in 0..<200 where server.state != .running(port: UInt16(port)) {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(server.state == .running(port: UInt16(port)))
    print("MCP E2E server ready on http://127.0.0.1:\(port)/mcp")
    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
  }

  @Test(.enabled(if: renderDirectory != nil))
  func renderSettings() async throws {
    let directory = try #require(Self.renderDirectory)
    try FileManager.default.createDirectory(atPath: directory,
                                            withIntermediateDirectories: true)
    let suite = "WonderWhisperTests.MCPRender.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let store = try MCPTestMeetingStore()

    let running = MCPServerController(
      defaults: defaults, tokenStore: MCPInMemoryTokenStore(),
      meetingsDirectory: { store.meetingsDirectory }, funnel: .disabled)
    defer { running.shutdown() }
    running.setPort(MCPRawHTTP.freePort())
    running.setTailscaleHostname("my-mac.tailnet-name.ts.net")
    running.setEnabled(true)
    try await Task.sleep(nanoseconds: 300_000_000)
    try await render(MCPServerSettingsForm(controller: running), directory: directory,
                     name: "mcp-settings-running")

    let blocked = MCPRawHTTP.freePort()
    let holder = try #require(MCPRawHTTP.occupy(port: blocked))
    defer { close(holder) }
    let otherSuite = "WonderWhisperTests.MCPRender.\(UUID().uuidString)"
    let otherDefaults = try #require(UserDefaults(suiteName: otherSuite))
    defer { UserDefaults().removePersistentDomain(forName: otherSuite) }
    let inUse = MCPServerController(
      defaults: otherDefaults, tokenStore: MCPInMemoryTokenStore(),
      meetingsDirectory: { store.meetingsDirectory }, funnel: .disabled)
    defer { inUse.shutdown() }
    inUse.setPort(blocked)
    inUse.setEnabled(true)
    try await Task.sleep(nanoseconds: 300_000_000)
    try await render(MCPServerSettingsForm(controller: inUse), directory: directory,
                     name: "mcp-settings-port-in-use")
    inUse.setEnabled(false)
    try await render(MCPServerSettingsForm(controller: inUse), directory: directory,
                     name: "mcp-settings-off")
  }

  private func render<V: View>(_ view: V, directory: String, name: String) async throws {
    for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
      let size = CGSize(width: DesignTokens.Width.settingsWindow, height: 1250)
      let window = NSWindow(
        contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
        styleMask: [.borderless], backing: .buffered, defer: false
      )
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: appearance)
      let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
      host.frame = NSRect(origin: .zero, size: size)
      window.contentView = host
      window.orderFrontRegardless()
      window.alphaValue = 0.01
      try await Task.sleep(nanoseconds: 1_200_000_000)
      host.layoutSubtreeIfNeeded()
      guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
      host.cacheDisplay(in: host.bounds, to: rep)
      window.orderOut(nil)
      window.close()
      let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(suffix).png")
      try rep.representation(using: .png, properties: [:])?.write(to: url)
    }
  }
}
