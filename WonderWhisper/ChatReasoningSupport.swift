import Foundation

/// Chat models that answered HTTP 400 to "reasoning off" (`reasoning: {effort: "none"}`): models
/// whose reasoning cannot be turned off. Dictation cleanup asks for reasoning off by default, so
/// without this every cleanup on such a model would pay a refused request first. Remembered per
/// gateway host and model in UserDefaults (it survives a restart), and only after the request
/// without the field has worked. A remembered model is sent no `reasoning` field at all; any
/// other reasoning level the user picks is still sent as it is.
enum ChatReasoningSupport {
  /// Remembered models, oldest dropped first.
  static let capacity = 32
  static let defaultsKey = "llm.reasoningOff.rejectedModels"
  private static let lock = NSLock()

  static func rejectsOff(url: URL, model: String, defaults: UserDefaults = AppConfig.defaults) -> Bool {
    let key = key(url: url, model: model)
    return lock.withLock { stored(in: defaults).contains(key) }
  }

  static func markRejected(url: URL, model: String, defaults: UserDefaults = AppConfig.defaults) {
    let key = key(url: url, model: model)
    lock.withLock {
      var rejecting = stored(in: defaults).filter { $0 != key }
      rejecting.append(key)
      if rejecting.count > capacity { rejecting.removeFirst(rejecting.count - capacity) }
      defaults.set(rejecting, forKey: defaultsKey)
    }
  }

  private static func stored(in defaults: UserDefaults) -> [String] {
    defaults.stringArray(forKey: defaultsKey) ?? []
  }

  private static func key(url: URL, model: String) -> String {
    "\(url.host ?? "")|\(model.lowercased())"
  }
}
