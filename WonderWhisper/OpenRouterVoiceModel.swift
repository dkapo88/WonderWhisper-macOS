import Foundation

/// OpenRouter speech-to-text model IDs the app offers, and the upgrade path for retired ones.
enum OpenRouterVoiceModel {
  /// OpenAI's current file transcription model (released 28 July 2026).
  static let gptTranscribe = "openai/gpt-transcribe"

  /// Models offered in the menu bar picker. Settings lists OpenRouter's live catalogue instead.
  static let menuOptions: [String] = [gptTranscribe]

  /// OpenAI deprecated these on 26 August 2026 and shuts them down on 26 February 2027.
  /// Its named replacement for file transcription is `gpt-transcribe`.
  static let retired: Set<String> = [
    "openai/gpt-4o-mini-transcribe",
    "openai/gpt-4o-mini-transcribe-2025-03-20",
    "openai/gpt-4o-mini-transcribe-2025-12-15",
    "openai/gpt-4o-transcribe",
    "openai/gpt-4o-transcribe-diarize",
    "openai/whisper-1"
  ]

  /// The model to store and send for `model`: a retired ID becomes `gpt-transcribe`, an empty
  /// one becomes the default, and anything else (including custom IDs) is kept as typed.
  static func upgraded(_ model: String) -> String {
    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return AppConfig.defaultOpenRouterTranscriptionModel }
    if retired.contains(trimmed.lowercased()) { return gptTranscribe }
    return trimmed
  }

  /// The saved model under `key`. A retired ID saved by an earlier version is moved to its
  /// replacement and written back; no other setting is touched.
  static func loadSaved(defaults: UserDefaults, key: String) -> String {
    let stored = defaults.string(forKey: key)
    let model = upgraded(stored ?? "")
    if let stored, !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
       stored != model {
      defaults.set(model, forKey: key)
    }
    return model
  }

  /// Short name for menus.
  static func displayName(for model: String) -> String {
    switch model.lowercased() {
    case gptTranscribe: return "GPT Transcribe"
    default: return model
    }
  }
}
