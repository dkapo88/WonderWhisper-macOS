import AppKit

@main
@MainActor
enum RecordingBarDemo {
  static func main() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch arguments.first {
    case "--live" where arguments.count == 1:
      let app = NSApplication.shared
      let demo = LiveDemo()
      app.setActivationPolicy(.regular)
      app.delegate = demo
      withExtendedLifetime(demo) { app.run() }
    case "--render" where arguments.count == 2:
      guard let format = AuditLayout.Format(rawValue: arguments[1]) else {
        throw RenderError.arguments
      }
      try AuditRenderer.video(format)
    case "--stills" where arguments.count == 2:
      let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
      try AuditRenderer.stills(in: directory)
    case "--benchmark" where arguments.count == 1:
      try Benchmark.run(seconds: 5)
    default:
      print("RecordingBarDemo --live | --stills DIRECTORY | --benchmark")
      print("RecordingBarDemo --render hero|wallpapers|reduced (1440×900 RGBA at 60 fps)")
    }
  }
}
