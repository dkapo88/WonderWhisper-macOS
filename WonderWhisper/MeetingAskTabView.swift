import Foundation
import SwiftUI

/// The live meeting window's Ask tab: a small chat about the meeting so far.
///
/// Observes only `MeetingAskController`, never the coordinator, so streamed answers redraw
/// this tab alone.
struct MeetingAskTabView: View {
  @ObservedObject var controller: MeetingAskController
  @FocusState private var inputFocused: Bool

  var body: some View {
    VStack(spacing: 0) {
      if case .missing(let model, let keyName) = controller.providerStatus {
        missingProvider(model: model, keyName: keyName)
      } else {
        conversation
      }
      Divider().opacity(0.6)
      composer
    }
    .onAppear { controller.refreshProviderStatus() }
  }

  // MARK: - Conversation

  private var conversation: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 16) {
          if controller.turns.isEmpty, controller.pending == nil {
            MeetingCompanionEmptyState(
              systemImage: "bubble.left.and.text.bubble.right",
              title: "Ask about this meeting",
              message: controller.notesSearchActive
                ? "Answers use the transcript so far and can look in your Obsidian notes."
                : "Answers use the transcript so far."
            )
          }
          ForEach(controller.turns) { turn in
            MeetingAskTurnView(
              question: turn.question,
              answer: turn.answer,
              sources: turn.sources,
              vaultRootPath: controller.vaultRootPath
            )
            .id(turn.id)
          }
          if let pending = controller.pending {
            pendingView(pending)
              .id("pending")
          }
          Color.clear.frame(height: 1).id("bottom")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
      }
      .onChange(of: controller.turns.count) { _, _ in
        proxy.scrollTo("bottom", anchor: .bottom)
      }
      .onChange(of: controller.pending) { _, _ in
        proxy.scrollTo("bottom", anchor: .bottom)
      }
      .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
    }
  }

  @ViewBuilder
  private func pendingView(_ pending: MeetingAskController.PendingTurn) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      MeetingAskQuestionBubble(text: pending.question)
      switch pending.phase {
      case .searchingNotes:
        MeetingCompanionStatusRow(text: "Searching your notes…", isBusy: true)
      case .thinking:
        MeetingCompanionStatusRow(text: "Thinking…", isBusy: true)
      case .streaming:
        MeetingAskAnswerText(text: MeetingAskSourcesParser.streamingDisplay(pending.answer))
      case .failed(let message):
        VStack(alignment: .leading, spacing: 8) {
          Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 12))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
          HStack(spacing: 8) {
            Button("Retry", action: controller.retry)
              .controlSize(.small)
              .buttonStyle(.borderedProminent)
            Button("Dismiss", action: controller.dismissFailure)
              .controlSize(.small)
          }
        }
      }
      if let warning = pending.notesWarning {
        Label(warning, systemImage: "books.vertical")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func missingProvider(model: String, keyName: String) -> some View {
    VStack(spacing: 10) {
      MeetingCompanionEmptyState(
        systemImage: "key",
        title: "No AI provider configured",
        message: model.isEmpty
          ? "Choose a meeting notes model in Settings → Meetings to ask questions."
          : "Add your \(keyName) API key in Settings → Models to ask questions."
      )
      Button("Open Settings") {
        SettingsRouter.shared.show(model.isEmpty ? .meetings : .models)
      }
      .controlSize(.small)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  // MARK: - Composer

  private var composer: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Toggle(isOn: Binding(
          get: { controller.notesSearchActive },
          set: { controller.searchNotes = $0 }
        )) {
          Text("Search my Obsidian notes")
            .font(.system(size: 11.5))
            .foregroundStyle(controller.notesAvailable ? .secondary : .tertiary)
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .disabled(!controller.notesAvailable)
        .help(controller.notesAvailable
          ? "Look in your Obsidian folder (read-only) when answering. Off: nothing from it is read or sent."
          : "Choose an Obsidian folder in Settings → Meetings to search your notes.")
        Spacer(minLength: 0)
      }
      if !controller.notesAvailable {
        Text("Choose an Obsidian folder in Settings → Meetings to search your notes.")
          .font(.system(size: 11))
          .foregroundStyle(.tertiary)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack(alignment: .bottom, spacing: 8) {
        TextField("Ask about this meeting…", text: $controller.draft, axis: .vertical)
          .textFieldStyle(.plain)
          .font(.system(size: 13))
          .lineLimit(1...4)
          .focused($inputFocused)
          .onSubmit(controller.send)
          .disabled(!isReady)
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .background(
            Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
          )
          .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
          }
          .accessibilityLabel("Question")
        if controller.isBusy {
          Button(action: controller.stop) {
            Image(systemName: "stop.circle.fill")
              .font(.system(size: 20))
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .help("Stop this answer")
          .accessibilityLabel("Stop answer")
        } else {
          Button(action: controller.send) {
            Image(systemName: "arrow.up.circle.fill")
              .font(.system(size: 20))
              .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.5))
          }
          .buttonStyle(.plain)
          .disabled(!canSend)
          .help("Ask (Return)")
          .accessibilityLabel("Send question")
        }
      }
    }
    .padding(.horizontal, 14)
    .padding(.top, 10)
    .padding(.bottom, 12)
  }

  private var isReady: Bool {
    if case .ready = controller.providerStatus { return true }
    return false
  }

  private var canSend: Bool {
    isReady && !controller.isBusy
      && !controller.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}

/// One finished question and answer, with the notes it named.
struct MeetingAskTurnView: View {
  let question: String
  let answer: String
  let sources: [MeetingAskSource]
  let vaultRootPath: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      MeetingAskQuestionBubble(text: question)
      MeetingAskAnswerText(text: answer)
      if !sources.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          Text("From your notes")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
          MeetingChipFlowLayout(spacing: 5) {
            ForEach(sources, id: \.self) { source in
              Button { open(source) } label: {
                HStack(spacing: 4) {
                  Image(systemName: "doc.text")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                  Text(source.title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .frame(maxWidth: 170)
                .fixedSize(horizontal: true, vertical: false)
                .background(Color.primary.opacity(0.05), in: Capsule(style: .continuous))
                .contentShape(Capsule(style: .continuous))
              }
              .buttonStyle(.plain)
              .help(source.relativePath)
              .disabled(vaultRootPath == nil)
            }
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func open(_ source: MeetingAskSource) {
    guard let vaultRootPath,
          let vault = try? MeetingAskVault(rootPath: vaultRootPath),
          let path = try? vault.resolve(relativePath: source.relativePath) else { return }
    MeetingObsidianExporter.open(URL(fileURLWithPath: path))
  }
}

struct MeetingAskQuestionBubble: View {
  let text: String

  var body: some View {
    HStack {
      Spacer(minLength: 36)
      Text(text)
        .font(.system(size: 13))
        .textSelection(.enabled)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
          Color.accentColor.opacity(0.14),
          in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        )
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct MeetingAskAnswerText: View {
  let text: String

  var body: some View {
    Text(Self.attributed(text))
      .font(.system(size: 13))
      .lineSpacing(2)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  static func attributed(_ text: String) -> AttributedString {
    (try? AttributedString(
      markdown: text,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    )) ?? AttributedString(text)
  }
}
