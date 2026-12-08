import AppKit
import SwiftUI

/// Status, Download / Retry and Show in Finder for the selected on-device model, beside the
/// transcription picker. Everything shown comes from `TranscriptionModelStatusCenter`, which
/// outlives the Settings window.
struct LocalModelStatusRow: View {
  let model: LocalTranscriptionModel
  @ObservedObject var status: TranscriptionModelStatusCenter
  /// The dictation language, which decides Qwen's fallback.
  var language: String?

  var body: some View {
    let current = status.status(for: model)
    LabeledContent {
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        // Short, settled states sit beside the buttons; progress and errors get their own row.
        if isInline(current) {
          badge(for: current)
        }
        if current.offersDownload {
          Button(current.isRetry ? "Retry" : "Download") {
            status.download(model)
          }
        }
        if model == .cohereNano, case .loadFailed = current {
          // Retry only reloads; replacing the files is always the user's choice.
          Button("Download again") { status.download(model, replacing: true) }
        }
        Button("Show in Finder") {
          NSWorkspace.shared.selectFile(finderPath, inFileViewerRootedAtPath: "")
        }
      }
    } label: {
      SettingsRowLabel(title: "Status", subtitle: sizeDetail, info: statusInfo)
    }

    if !isInline(current) {
      badge(for: current)
    }

    if case .parakeet(let kind) = model, let fallback = status.fallback(for: kind) {
      StatusBadge(.warning, "Dictation uses \(fallback.shortName) until \(kind.shortName) is downloaded.")
    }
    if model == .qwen, case .loadFailed = current {
      StatusBadge(.warning, "Until Qwen loads, dictation falls back to \(qwenFallbackName).")
    }
  }

  @ViewBuilder private func badge(for current: LocalModelStatus) -> some View {
    switch current {
    case .frameworkMissing:
      StatusBadge(.error, "Framework missing")
    case .unsupported(let reason):
      StatusBadge(.error, reason)
    case .notDownloaded:
      StatusBadge(.neutral, notDownloadedText)
    case .downloading(let progress):
      if let progress {
        ProgressView(value: progress, total: 1) {
          Text("Downloading \(model.displayName)… \(Int((progress * 100).rounded()))%")
            .settingsFootnote()
        }
        .tint(DesignTokens.Palette.controlTint)
      } else {
        HStack(spacing: DesignTokens.Spacing.xSmall) {
          ProgressView().controlSize(.small)
          Text("Downloading \(model.displayName)…").settingsFootnote()
        }
      }
    case .downloadFailed(let message):
      StatusBadge(.error, "Download failed: \(message)")
    case .downloaded:
      StatusBadge(.neutral, downloadedText)
    case .loading:
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        ProgressView().controlSize(.small)
        Text("Loading \(model.displayName)…").settingsFootnote()
      }
    case .ready:
      StatusBadge(.ok, "Ready")
    case .loadFailed(let message):
      StatusBadge(.error, "Couldn't load \(model.displayName): \(message)")
    }
  }

  /// The engine Qwen's fallback runs for this language (`QwenASRFallback`).
  private var qwenFallbackName: String {
    switch QwenASRFallback.choice(language: language) {
    case .parakeet(let kind): return kind.shortName
    case .groq: return "Groq Whisper (cloud)"
    }
  }

  private func isInline(_ current: LocalModelStatus) -> Bool {
    switch current {
    case .notDownloaded, .downloaded, .ready: return true
    default: return false
    }
  }

  private var notDownloadedText: String { "Not downloaded" }

  private var downloadedText: String { "Downloaded" }

  /// What the short badges leave out. With a downloaded stand-in, the fallback line below the
  /// row says what dictation runs instead.
  private var statusInfo: String {
    switch model {
    case .parakeet(let kind):
      if status.fallback(for: kind) != nil {
        return "Downloaded models load when you dictate."
      }
      return "If you don't download it now, it downloads on your first dictation. Downloaded "
        + "models load when you dictate."
    case .qwen, .cohereNano: return "Downloaded models load when you dictate."
    }
  }

  private var sizeDetail: String {
    switch model {
    case .parakeet(let kind): return "\(kind.approximateDownloadSize), then fully offline."
    case .qwen: return "About 1 GB from Hugging Face, then fully offline."
    case .cohereNano:
      return "\(CohereNanoTranscriptionProvider.approximateDownloadSize) from Hugging Face, then fully offline."
    }
  }

  private var finderPath: String {
    switch model {
    case .parakeet(let kind): return ParakeetManager.effectiveModelsDirectory(for: kind).path
    case .qwen: return QwenASRManager.effectiveCacheDirectory().path
    case .cohereNano:
      return CohereNanoTranscriptionProvider.modelsPresent()
        ? CohereNanoTranscriptionProvider.modelDirectory.path : ParakeetManager.modelsDirectory.path
    }
  }
}
