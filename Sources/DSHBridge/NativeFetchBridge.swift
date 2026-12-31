import CryptoKit
import Foundation

// MARK: - Upstream DSH Provider Protocols & Models

/// Exact wire protocol identifiers accepted by unmodified upstream
/// `@deepseek-ai/dsh-llm-deepseek` and `@deepseek-ai/dsh-llm-pi-ai`.
public enum LLMAPIProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
  case deepseekMessages = "deepseek-messages"
  case anthropic = "anthropic-messages"
  case openaiChat = "openai-completions"
  case openaiResponses = "openai-responses"
  case googleGemini = "google-generative-ai"

  public var id: String { rawValue }

  public init(from decoder: Decoder) throws {
    let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
    switch raw {
    case "deepseek-messages": self = .deepseekMessages
    case "anthropic-messages", "anthropic": self = .anthropic
    case "openai-completions", "openai_chat": self = .openaiChat
    case "openai-responses", "openai_responses": self = .openaiResponses
    case "google-generative-ai", "gemini": self = .googleGemini
    default: self = .openaiChat
    }
  }

  public var displayName: String {
    switch self {
    case .deepseekMessages: return "DeepSeek 官方 Messages (/anthropic/v1/messages)"
    case .anthropic: return "Anthropic Messages (/v1/messages)"
    case .openaiChat: return "OpenAI Chat Completions (/v1/chat/completions)"
    case .openaiResponses: return "OpenAI Responses (/v1/responses)"
    case .googleGemini: return "Google Gemini (/v1beta/models)"
    }
  }

  public var shortName: String {
    switch self {
    case .deepseekMessages: return "DeepSeek"
    case .anthropic: return "Anthropic"
    case .openaiChat: return "OpenAI Chat"
    case .openaiResponses: return "OpenAI Responses"
    case .googleGemini: return "Gemini"
    }
  }

  public var defaultBaseURLPlaceholder: String {
    switch self {
    case .deepseekMessages: return "https://api.deepseek.com"
    case .anthropic: return "https://api.anthropic.com"
    case .openaiChat, .openaiResponses: return "https://api.openai.com/v1"
    case .googleGemini: return "https://generativelanguage.googleapis.com/v1beta"
    }
  }

  public static func isAllowedLocalHTTPHost(_ host: String) -> Bool {
    let lower = host.lowercased()
    if lower == "127.0.0.1" || lower == "localhost" || lower.hasSuffix(".local") {
      return true
    }
    if lower.hasPrefix("192.168.") || lower.hasPrefix("10.") {
      return true
    }
    if lower.hasPrefix("172.") {
      let parts = lower.split(separator: ".")
      if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
        return true
      }
    }
    return false
  }
}

public struct RemoteModelInfo: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public let name: String?
  public let contextWindow: Int?

  public init(id: String, name: String? = nil, contextWindow: Int? = nil) {
    self.id = id
    self.name = name
    self.contextWindow = contextWindow
  }
}

public struct HarnessProviderConfig: Codable, Sendable, Equatable {
  public let id: String
  public let name: String
  public let baseURL: String
  public let apiProtocol: String
  public let apiKey: String
  public let models: [String]
  public let selectedModel: String

  public init(
    id: String,
    name: String,
    baseURL: String,
    apiProtocol: LLMAPIProtocol,
    apiKey: String,
    models: [String],
    selectedModel: String
  ) {
    self.id = id
    self.name = name
    self.baseURL = baseURL
    self.apiProtocol = apiProtocol.rawValue
    self.apiKey = apiKey
    self.models = models
    self.selectedModel = selectedModel
  }
}

public struct HarnessAttachedImage: Codable, Sendable, Equatable {
  public let base64: String
  public let mediaType: String
  public let width: Int
  public let height: Int

  public init(base64: String, mediaType: String = "image/jpeg", width: Int = 1024, height: Int = 1024) {
    self.base64 = base64
    self.mediaType = mediaType
    self.width = width
    self.height = height
  }
}

// MARK: - Universal Streaming Web Fetch Bridge (URLSession -> JSC globalThis.fetch)

/// Pure HTTP byte-streaming bridge for iOS JavaScriptCore.
/// Contains ZERO LLM protocol, SSE parsing, or Search API logic — all protocol logic
/// runs directly inside unmodified upstream `.cache/dsh` packages.
final class NativeFetchBridge: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  struct Callbacks: Sendable {
    let onHead: @Sendable (_ id: String, _ status: Int, _ finalURL: String, _ headersJSON: String, _ redirected: Bool) -> Void
    let onChunk: @Sendable (_ id: String, _ base64Chunk: String) -> Void
    let onEnd: @Sendable (_ id: String, _ errorMessage: String?) -> Void
  }

  private struct Flight {
    let id: String
    let redirectMode: String
    let originalURL: String
    var redirected: Bool = false
    var task: URLSessionDataTask?
  }

  private let callbacks: Callbacks
  private let lock = NSLock()
  private var byTaskId: [Int: Flight] = [:]
  private var taskIdByFetchId: [String: Int] = [:]
  private lazy var session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.timeoutIntervalForRequest = 120
    config.timeoutIntervalForResource = 600
    let queue = OperationQueue()
    queue.name = "iua.dsh.fetch.delegate"
    queue.maxConcurrentOperationCount = 4
    return URLSession(configuration: config, delegate: self, delegateQueue: queue)
  }()

  init(callbacks: Callbacks) {
    self.callbacks = callbacks
    super.init()
  }

  func start(id: String, requestJSON: String) {
    guard let data = requestJSON.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let urlStr = obj["url"] as? String,
      let url = URL(string: urlStr),
      let scheme = url.scheme?.lowercased(),
      scheme == "https" || scheme == "http"
    else {
      callbacks.onEnd(id, "Invalid or unsupported URL")
      return
    }

    var req = URLRequest(url: url)
    req.httpMethod = ((obj["method"] as? String) ?? "GET").uppercased()
    req.timeoutInterval = 120
    if let headers = obj["headers"] as? [String: String] {
      for (k, v) in headers {
        req.setValue(v, forHTTPHeaderField: k)
      }
    }
    if let bodyText = obj["bodyText"] as? String {
      req.httpBody = bodyText.data(using: .utf8)
    } else if let bodyB64 = obj["bodyBase64"] as? String, let raw = Data(base64Encoded: bodyB64) {
      req.httpBody = raw
    }

    let redirectMode = ((obj["redirect"] as? String) ?? "follow").lowercased()
    let task = session.dataTask(with: req)
    let flight = Flight(id: id, redirectMode: redirectMode, originalURL: urlStr, task: task)
    lock.withLock {
      byTaskId[task.taskIdentifier] = flight
      taskIdByFetchId[id] = task.taskIdentifier
    }
    task.resume()
  }

  func abort(id: String) {
    let task: URLSessionDataTask? = lock.withLock {
      guard let tid = taskIdByFetchId.removeValue(forKey: id) else { return nil }
      return byTaskId.removeValue(forKey: tid)?.task
    }
    task?.cancel()
  }

  func invalidate() {
    let tasks: [URLSessionDataTask] = lock.withLock {
      let all = byTaskId.values.compactMap(\.task)
      byTaskId.removeAll()
      taskIdByFetchId.removeAll()
      return all
    }
    for t in tasks { t.cancel() }
    session.invalidateAndCancel()
  }

  // MARK: URLSessionDataDelegate

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let mode: String? = lock.withLock {
      guard var f = byTaskId[task.taskIdentifier] else { return nil }
      if f.redirectMode == "follow" {
        f.redirected = true
        byTaskId[task.taskIdentifier] = f
      }
      return f.redirectMode
    }
    switch mode {
    case "error":
      task.cancel()
      completionHandler(nil)
    case "manual":
      completionHandler(nil)
    default:
      completionHandler(request)
    }
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    let flight: Flight? = lock.withLock { byTaskId[dataTask.taskIdentifier] }
    guard let flight else {
      completionHandler(.cancel)
      return
    }
    let http = response as? HTTPURLResponse
    let status = http?.statusCode ?? 200
    let finalURL = http?.url?.absoluteString ?? flight.originalURL
    var headerMap: [String: String] = [:]
    if let all = http?.allHeaderFields {
      for (k, v) in all {
        headerMap[String(describing: k).lowercased()] = String(describing: v)
      }
    }
    let headersJSON: String = {
      guard let d = try? JSONSerialization.data(withJSONObject: headerMap),
        let s = String(data: d, encoding: .utf8)
      else { return "{}" }
      return s
    }()
    callbacks.onHead(flight.id, status, finalURL, headersJSON, flight.redirected)
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let fetchId: String? = lock.withLock { byTaskId[dataTask.taskIdentifier]?.id }
    guard let fetchId, !data.isEmpty else { return }
    callbacks.onChunk(fetchId, data.base64EncodedString())
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let flight: Flight? = lock.withLock {
      guard let f = byTaskId.removeValue(forKey: task.taskIdentifier) else { return nil }
      taskIdByFetchId.removeValue(forKey: f.id)
      return f
    }
    guard let flight else { return }
    if let nsErr = error as NSError? {
      if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
        callbacks.onEnd(flight.id, flight.redirectMode == "error" ? "Redirect disallowed" : "ABORTED")
      } else {
        callbacks.onEnd(flight.id, nsErr.localizedDescription)
      }
    } else {
      callbacks.onEnd(flight.id, nil)
    }
  }

  static func sha256Hex(base64Input: String) -> String {
    let data = Data(base64Encoded: base64Input) ?? Data()
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
