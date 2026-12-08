import Foundation

/// "Keep microphone warm" (Settings → Audio): how long the dictation microphone stays open after
/// a dictation ends, so the next one starts without a Bluetooth headset's switch to call mode.
/// Stored as whole seconds; unset or any other value reads as off. Cases are in picker order.
enum DictationMicrophoneWarmth: Int, CaseIterable, Identifiable {
  case off = 0
  case thirtySeconds = 30
  case twoMinutes = 120
  case fiveMinutes = 300

  static let defaultsKey = "audio.input.keepWarmSeconds"

  var id: Int { rawValue }

  var title: String {
    switch self {
    case .off: return "Off"
    case .thirtySeconds: return "30 seconds"
    case .twoMinutes: return "2 minutes"
    case .fiveMinutes: return "5 minutes"
    }
  }

  static func current(defaults: UserDefaults = AppConfig.defaults) -> DictationMicrophoneWarmth {
    DictationMicrophoneWarmth(rawValue: defaults.integer(forKey: defaultsKey)) ?? .off
  }
}
