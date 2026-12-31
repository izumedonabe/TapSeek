import Foundation
import JavaScriptCore

public enum ChatError: LocalizedError {
  case invalid, bridge
  case http(Int)
  case incomplete
  public var errorDescription: String? {
    switch self {
    case .invalid: "请输入密钥和 1 至 4000 字的问题。"
    case .bridge: "DSH 未完成本次请求。请检查运行包版本。"
    case .http(let code): "模型接口返回 HTTP \(code)。请检查密钥、额度和网络。"
    case .incomplete: "模型未返回完整的文字答复。"
    }
  }
}

extension Engine {
  public func ask(_ question: String, key: String) async throws -> String {
    guard !key.isEmpty, !key.contains(where: \.isWhitespace) else { throw ChatError.invalid }
    return try await ask(question) { prompt in
      var request = URLRequest(url: URL(string: "https://api.deepseek.com/chat/completions")!)
      request.httpMethod = "POST"
      request.timeoutInterval = 60
      request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(
        withJSONObject: [
          "model": "deepseek-flash", "thinking": ["type": "disabled"], "stream": false,
          "messages": [["role": "user", "content": prompt]],
        ] as [String: Any])
      let config = URLSessionConfiguration.ephemeral
      config.httpShouldSetCookies = false
      let session = URLSession(configuration: config)
      defer { session.invalidateAndCancel() }
      let (data, response) = try await session.data(for: request, delegate: NoRedirect())
      let code = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard code == 200 else { throw ChatError.http(code) }
      struct Response: Decodable {
        struct Choice: Decodable {
          struct Message: Decodable { let content: String }
          let message: Message
          let finish_reason: String
        }
        let choices: [Choice]
      }
      guard let choice = try JSONDecoder().decode(Response.self, from: data).choices.first,
        choice.finish_reason == "stop", !choice.message.content.isEmpty
      else { throw ChatError.incomplete }
      return choice.message.content
    }
  }

  func ask(_ question: String, transport: @Sendable (String) async throws -> String) async throws
    -> String
  {
    guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      question.count <= 4000
    else { throw ChatError.invalid }
    try Task.checkCancellation()
    let js = try makeContext()
    js.evaluateScript(script)
    js.setObject(question, forKeyedSubscript: "inputText" as NSString)
    js.evaluateScript("ask(inputText).then(r=>globalThis.answer=r,()=>globalThis.failed=true)")
    guard js.objectForKeyedSubscript("pendingQuestion")?.toString() == question,
      js.exception == nil
    else { throw ChatError.bridge }
    try Task.checkCancellation()
    let output = try await transport(question)
    try Task.checkCancellation()
    js.objectForKeyedSubscript("finishText")?.call(withArguments: [output])
    guard let result = js.objectForKeyedSubscript("answer"), result.isString,
      result.toString() == output
    else { throw ChatError.bridge }
    return output
  }
}
