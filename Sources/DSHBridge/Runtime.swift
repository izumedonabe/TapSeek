import CryptoKit
import Foundation

public enum InstallError: LocalizedError, Equatable {
  case address, download, corrupt, invalidTrace
  public var errorDescription: String? {
    switch self {
    case .address: "请使用 HTTPS 地址。调试版也支持本地网络的 .local 地址。"
    case .download: "下载失败。请检查地址和网络。"
    case .corrupt: "运行包校验失败。文件与本版本不匹配。"
    case .invalidTrace: "运行包自检失败。未安装。"
    }
  }
}

public struct Engine: Sendable {
  let script: String
  public let bytes: Int
  public let digest: String
  public let commit: String
  fileprivate init(_ data: Data, pin: String, commit: String) throws {
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    guard digest == pin, let script = String(data: data, encoding: .utf8) else {
      throw InstallError.corrupt
    }
    self.script = script
    self.bytes = data.count
    self.digest = digest
    self.commit = commit
  }
  public func check(_ scenario: Scenario) throws -> String {
    let json = try HarnessProbe.run(scenario, script: script)
    struct Receipt: Decodable {
      struct End: Decodable { let kind: String }
      let actions: [String], feedback: [[String]], end: End, commit: String
    }
    let r = try JSONDecoder().decode(Receipt.self, from: Data(json.utf8))
    let cancel = scenario == .cancel
    guard r.commit == commit, r.end.kind == (cancel ? "aborted" : "completed"),
      r.actions == (cancel ? ["calendar_list"] : ["calendar_list", "reminders_create"]),
      r.feedback
        == (cancel
          ? [] : [["c1", "09:00"], ["c2", scenario == .success ? "verified 08:30" : "error"]])
    else { throw InstallError.invalidTrace }
    return json
  }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) { completionHandler(nil) }
}

/// Allows bounded HTTPS-only redirects (for example GitHub Releases 302 -> release-assets CDN)
/// while blocking HTTP downgrades, embedded credentials, and redirects from DEBUG local URLs.
final class ControlledHTTPSRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private let allowHTTPSRedirects: Bool
  private let lock = NSLock()
  private var hops = 0
  private let maxHops = 3

  init(allowHTTPSRedirects: Bool) {
    self.allowHTTPSRedirects = allowHTTPSRedirects
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard allowHTTPSRedirects,
      let target = request.url,
      target.scheme?.lowercased() == "https",
      target.host != nil,
      target.user == nil,
      target.password == nil
    else {
      completionHandler(nil)
      return
    }
    let allowed = lock.withLock { () -> Bool in
      guard hops < maxHops else { return false }
      hops += 1
      return true
    }
    completionHandler(allowed ? request : nil)
  }
}

public actor RuntimeStore {
  private let folder: URL, pin: String, commit: String
  private var file: URL { folder.appendingPathComponent("runtime.js") }
  public init(folder: URL, pin: String, commit: String) {
    self.folder = folder
    self.pin = pin
    self.commit = commit
  }
  public func cached() throws -> Engine? {
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    return try Engine(Data(contentsOf: file), pin: pin, commit: commit)
  }
  public func installBundled(at bundledURL: URL) throws -> Engine {
    let data = try Data(contentsOf: bundledURL)
    return try install(data)
  }
  func install(_ data: Data) throws -> Engine {
    let engine = try Engine(data, pin: pin, commit: commit)
    for mode in Scenario.allCases { _ = try engine.check(mode) }
    try Task.checkCancellation()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var directory = folder
    var attributes = URLResourceValues()
    attributes.isExcludedFromBackup = true
    try directory.setResourceValues(attributes)
    try data.write(
      to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    return engine
  }
  public func download(_ url: URL) async throws -> Engine {
    guard let host = url.host, url.user == nil, url.password == nil else {
      throw InstallError.address
    }
    var allowed = url.scheme == "https"
    #if DEBUG
      if url.scheme == "http", host.hasSuffix(".local") || host == "127.0.0.1" { allowed = true }
    #endif
    guard allowed else { throw InstallError.address }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = 45
    config.httpShouldSetCookies = false
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let delegate = ControlledHTTPSRedirect(allowHTTPSRedirects: url.scheme == "https")
    let (stream, response) = try await session.bytes(from: url, delegate: delegate)
    let limit = 15 * 1024 * 1024
    guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= limit
    else { throw InstallError.download }
    var data = Data()
    for try await byte in stream {
      guard data.count < limit else { throw InstallError.download }
      data.append(byte)
    }
    return try install(data)
  }
}
