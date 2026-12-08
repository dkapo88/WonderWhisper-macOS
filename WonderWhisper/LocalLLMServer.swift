import Foundation

/// A local OpenAI-compatible server (Ollama, LM Studio) for LLM cleanup. Its models are saved
/// as favorites with a `local:` prefix; the base URL is kept on each Mac. Nothing is contacted
/// until the user picks one of its models or presses Find Models.
enum LocalLLMServer {
  static let modelPrefix = "local:"
  static let baseURLKey = "llm.localServer.baseURL"
  static let defaultBaseURL = "http://127.0.0.1:11434/v1"
  /// Never set by the app: a local server needs no key, so the lookup finds nothing.
  static let keyAlias = "LOCAL_LLM_API_KEY"
  static let suggestions: [(name: String, url: String)] = [
    ("Ollama", defaultBaseURL),
    ("LM Studio", "http://127.0.0.1:1234/v1")
  ]

  static func isLoopback(host: String?) -> Bool {
    guard let host = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    else { return false }
    return host == "localhost" || host == "127.0.0.1" || host == "::1"
  }

  /// The base URL if it is usable: plain HTTP only to this Mac, any other host over HTTPS.
  static func validatedBase(_ text: String) -> URL? {
    var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasSuffix("/") { trimmed.removeLast() }
    guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty,
          url.query == nil, url.fragment == nil, url.user == nil,
          (1...65_535).contains(url.port ?? 1) else { return nil }
    switch url.scheme?.lowercased() {
    case "https": return url
    case "http": return isLoopback(host: host) ? url : nil
    default: return nil
    }
  }

  private static let fallbackBase: URL = {
    guard let url = URL(string: defaultBaseURL) else { fatalError("Invalid local server URL") }
    return url
  }()

  static func baseURL(defaults: UserDefaults = AppConfig.defaults) -> URL {
    defaults.string(forKey: baseURLKey).flatMap(validatedBase) ?? fallbackBase
  }

  static func chatCompletions(defaults: UserDefaults = AppConfig.defaults) -> URL {
    baseURL(defaults: defaults).appendingPathComponent("chat/completions")
  }

  /// Local requests never follow a redirect: a 307 or 308 would resend the transcript elsewhere.
  final class RedirectRefuser: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }
  static let refuseRedirects = RedirectRefuser()

  private struct ModelList: Decodable {
    struct Entry: Decodable { let id: String }
    let data: [Entry]
  }

  /// The models the server has (`GET <base>/models`), sorted.
  static func fetchModels(base: URL, session: URLSession = OpenRouterHTTPClient.session) async throws
    -> [String] {
    var req = URLRequest(url: base.appendingPathComponent("models"),
                         cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    do {
      let (data, resp) = try await session.data(for: req, delegate: refuseRedirects)
      if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
        throw ProviderError.http(status: http.statusCode,
                                 body: OpenRouterStreamParser.errorMessage(in: data))
      }
      return try JSONDecoder().decode(ModelList.self, from: data).data.map(\.id).sorted()
    } catch {
      throw readable(error, base: base)
    }
  }

  /// A clear message when the server is not running or too slow; other errors pass through.
  static func readable(_ error: Error, base: URL) -> Error {
    guard let urlError = error as? URLError else { return error }
    let place = base.host.map { host in base.port.map { "\(host):\($0)" } ?? host } ?? "the server"
    switch urlError.code {
    case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
      return ProviderError.networkError(
        "No local model server is running at \(place). Start Ollama or LM Studio, or pick "
          + "another model.")
    case .timedOut:
      return ProviderError.networkError(
        "The local model server at \(place) did not answer in time. The model may still be "
          + "loading.")
    default:
      return error
    }
  }
}
