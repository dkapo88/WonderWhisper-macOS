import Foundation

/// "Keep model in memory" (Settings → Transcription): how long the selected on-device model
/// stays loaded after its last use. Stored as whole seconds; 0 means always. Unset (every
/// existing install) reads as the 10-minute default. Cases are in picker order.
enum ParakeetKeepInMemory: Int, CaseIterable, Identifiable {
  case always = 0
  case oneHour = 3600
  case thirtyMinutes = 1800
  case tenMinutes = 600
  case twoMinutes = 120

  static let defaultsKey = "parakeet.keepInMemory"
  static let defaultValue: ParakeetKeepInMemory = .tenMinutes

  var id: Int { rawValue }

  var title: String {
    switch self {
    case .always: return "Always"
    case .oneHour: return "1 hour"
    case .thirtyMinutes: return "30 minutes"
    case .tenMinutes: return "10 minutes"
    case .twoMinutes: return "2 minutes"
    }
  }

  /// Idle seconds before unloading, or nil to keep the model loaded.
  var idleSeconds: TimeInterval? {
    self == .always ? nil : TimeInterval(rawValue)
  }

  static func current(defaults: UserDefaults = AppConfig.defaults) -> ParakeetKeepInMemory {
    guard let stored = defaults.object(forKey: defaultsKey) as? Int else { return defaultValue }
    return ParakeetKeepInMemory(rawValue: stored) ?? defaultValue
  }
}
