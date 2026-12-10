import Foundation
import Testing
@testable import WonderWhisper

/// OpenRouter stopped serving the earlier default cleanup models, so a stored earlier default
/// resolves to the current one while any model the user picked is kept.
@MainActor
struct RetiredDefaultModelTests {
  private func scratchDefaults() -> (UserDefaults, String) {
    let suite = "ww-retired-default-model-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
  }

  @Test func defaultCleanupModelIsKimiK26OnOpenRouter() {
    #expect(SimpleModeDefaults.defaultModelID == "moonshotai/kimi-k2.6")
    #expect(AppConfig.defaultLLMModel == SimpleModeDefaults.defaultModelID)
    let route = AppConfig.llmRoute(for: SimpleModeDefaults.defaultModelID)
    #expect(route.endpoint == AppConfig.openrouterChatCompletions)
    #expect(route.requestModel == "moonshotai/kimi-k2.6")
  }

  @Test func retiredDefaultOpenRouterModelsResolveToTheCurrentDefault() {
    for retired in ["moonshotai/kimi-k2-0905", "moonshotai/kimi-k2-instruct", " moonshotai/kimi-k2-0905\n"] {
      #expect(SimpleModeDefaults.replacingRetiredDefaultModel(retired) == "moonshotai/kimi-k2.6")
    }
  }

  @Test func explicitUserModelChoicesAreKept() {
    let choices = [
      "z-ai/glm-4.6",
      "deepseek/deepseek-chat-v3.1",
      "anthropic/claude-haiku-latest",
      "moonshotai/kimi-k2.5",
      "moonshotai/kimi-k2-0905:nitro",
      "vercel:moonshotai/kimi-k2-0905",
      "\(LocalLLMServer.modelPrefix)moonshotai/kimi-k2-0905"
    ]
    for choice in choices {
      #expect(SimpleModeDefaults.replacingRetiredDefaultModel(choice) == choice)
    }
  }

  @Test func storedRetiredDefaultsLoadAsTheCurrentDefault() {
    let (defaults, suite) = scratchDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("moonshotai/kimi-k2-0905", forKey: SimpleDefaultsKey.selectedModel)
    defaults.set("moonshotai/kimi-k2-instruct", forKey: "llm.model")
    #expect(DictationViewModel.loadSimpleSelectedModel(defaults: defaults) == "moonshotai/kimi-k2.6")
    #expect(DictationViewModel.loadLLMModel(defaults: defaults) == "moonshotai/kimi-k2.6")
  }

  @Test func storedUserChoicesLoadUnchanged() {
    let (defaults, suite) = scratchDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("z-ai/glm-4.6", forKey: SimpleDefaultsKey.selectedModel)
    defaults.set("vercel:moonshotai/kimi-k2-0905", forKey: "llm.model")
    #expect(DictationViewModel.loadSimpleSelectedModel(defaults: defaults) == "z-ai/glm-4.6")
    #expect(DictationViewModel.loadLLMModel(defaults: defaults) == "vercel:moonshotai/kimi-k2-0905")
  }

  @Test func newInstallLoadsTheCurrentDefault() {
    let (defaults, suite) = scratchDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(DictationViewModel.loadSimpleSelectedModel(defaults: defaults) == "moonshotai/kimi-k2.6")
    #expect(DictationViewModel.loadLLMModel(defaults: defaults) == "moonshotai/kimi-k2.6")
    defaults.set("   ", forKey: SimpleDefaultsKey.selectedModel)
    #expect(DictationViewModel.loadSimpleSelectedModel(defaults: defaults) == "moonshotai/kimi-k2.6")
  }
}
