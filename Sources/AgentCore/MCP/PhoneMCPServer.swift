import CryptoKit
import Foundation
import Network
import os

/// Network binding scope for the on-device TapSeek MCP Streamable HTTP server.
public enum PhoneMCPBindScope: String, CaseIterable, Identifiable, Codable, Sendable {
  case loopbackOnly = "loopback"
  case lan = "lan"

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .loopbackOnly: "仅本机 (127.0.0.1)"
    case .lan: "局域网 (0.0.0.0)"
    }
  }

  public var shortTitle: String {
    switch self {
    case .loopbackOnly: "仅本机"
    case .lan: "局域网"
    }
  }
}

public struct PhoneMCPToolAnnotations: Sendable, Equatable {
  public let readOnlyHint: Bool
  public let destructiveHint: Bool
  public let openWorldHint: Bool

  public init(readOnlyHint: Bool, destructiveHint: Bool, openWorldHint: Bool) {
    self.readOnlyHint = readOnlyHint
    self.destructiveHint = destructiveHint
    self.openWorldHint = openWorldHint
  }

  func jsonObject() -> [String: Any] {
    [
      "readOnlyHint": readOnlyHint,
      "destructiveHint": destructiveHint,
      "openWorldHint": openWorldHint,
    ]
  }
}

/// Sendable JSON-compatible wrapper for MCP tool schemas and arguments (no DSHBridge dependency).
public struct PhoneMCPBox: @unchecked Sendable {
  public let rawValue: Any

  public init(_ rawValue: Any) {
    self.rawValue = rawValue
  }
}

public struct PhoneMCPToolDefinition: Sendable {
  public let name: String
  public let description: String
  public let inputSchema: [String: PhoneMCPBox]
  public let annotations: PhoneMCPToolAnnotations

  public init(
    name: String,
    description: String,
    inputSchema: [String: PhoneMCPBox],
    annotations: PhoneMCPToolAnnotations
  ) {
    self.name = name
    self.description = description
    self.inputSchema = inputSchema
    self.annotations = annotations
  }

  func jsonObject() -> [String: Any] {
    [
      "name": name,
      "description": description,
      "inputSchema": inputSchema.mapValues(\.rawValue),
      "annotations": annotations.jsonObject(),
    ]
  }
}

public enum PhoneMCPContentBlock: Sendable, Equatable {
  case text(String)
  case image(base64: String, mimeType: String)

  func jsonObject() -> [String: Any] {
    switch self {
    case .text(let text):
      return ["type": "text", "text": text]
    case .image(let base64, let mimeType):
      return ["type": "image", "data": base64, "mimeType": mimeType]
    }
  }
}

public struct PhoneMCPToolCallResult: Sendable, Equatable {
  public let content: [PhoneMCPContentBlock]
  public let isError: Bool

  public init(content: [PhoneMCPContentBlock], isError: Bool = false) {
    self.content = content
    self.isError = isError
  }

  public static func text(_ value: String, isError: Bool = false) -> PhoneMCPToolCallResult {
    PhoneMCPToolCallResult(content: [.text(value)], isError: isError)
  }

  func jsonObject() -> [String: Any] {
    [
      "content": content.map { $0.jsonObject() },
      "isError": isError,
    ]
  }
}

public enum PhoneMCPToolCatalog {
  public static let protocolVersion = "2025-06-18"
  public static let serverName = "tapseek-iphone-mcp"
  public static let serverVersion = "0.1.0"

  private static func schema(
    properties: [String: Any],
    required: [String] = []
  ) -> [String: PhoneMCPBox] {
    var out: [String: PhoneMCPBox] = [
      "type": PhoneMCPBox("object"),
      "properties": PhoneMCPBox(properties),
      "additionalProperties": PhoneMCPBox(false),
    ]
    if !required.isEmpty {
      out["required"] = PhoneMCPBox(required)
    }
    return out
  }

  public static let defaultTools: [PhoneMCPToolDefinition] = [
    PhoneMCPToolDefinition(
      name: "iphone_device_status",
      description: "Query TapSeek on-device CoreDevice connection state, pairing readiness, and current text input mode (standard vs tapseekKeyboard).",
      inputSchema: schema(properties: [:]),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: true, destructiveHint: false, openWorldHint: false)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_ax_tree",
      description: "Read the native iOS Accessibility Tree of the current foreground app with element indices, roles, labels, and normalized [0..1000] coordinates.",
      inputSchema: schema(properties: [
        "filter": ["type": "string", "description": "Optional substring or regex filter on formatted element lines."],
        "diff_only": ["type": "boolean", "description": "When true, return only lines added or changed since the previous AX snapshot."],
        "max_elements": ["type": "integer", "description": "Maximum elements to inspect (default 80, range 10..200)."],
        "show_visuals": ["type": "boolean", "description": "Optionally show the native iOS AX focus highlight ring."],
      ]),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: true, destructiveHint: false, openWorldHint: false)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_ax_activate",
      description: "Activate (semantically tap) a UI element on screen by element index from the latest iphone_ax_tree or by text query.",
      inputSchema: schema(properties: [
        "index": ["type": "integer", "description": "Element index from the latest iphone_ax_tree snapshot."],
        "query": ["type": "string", "description": "Element label/text query (supports role-prefixed queries like button:Save)."],
      ]),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_focus_element",
      description: "Focus and visually inspect a UI element by index or text query without activating it.",
      inputSchema: schema(properties: [
        "index": ["type": "integer", "description": "Element index from the latest iphone_ax_tree snapshot."],
        "query": ["type": "string", "description": "Element label/text query."],
        "show_visuals": ["type": "boolean", "description": "Draw the native green highlight ring on screen (default true)."],
      ]),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: true, destructiveHint: false, openWorldHint: false)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_screenshot",
      description: "Capture the current iPhone screen as a compressed image. Supports optional region zoom [x1, y1, x2, y2] in normalized 0..1000 coordinates.",
      inputSchema: schema(properties: [
        "region": [
          "type": "array",
          "items": ["type": "number"],
          "minItems": 4,
          "maxItems": 4,
          "description": "Optional crop box [x1, y1, x2, y2] in normalized 0..1000 coordinates.",
        ],
        "max_dim": ["type": "integer", "description": "Maximum output dimension in pixels (default 1024, range 256..2048)."],
        "quality": ["type": "integer", "description": "JPEG quality 30..95 (default 75)."],
      ]),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: true, destructiveHint: false, openWorldHint: false)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_tap",
      description: "Tap at normalized 0..1000 coordinates (x, y) on the iPhone screen.",
      inputSchema: schema(
        properties: [
          "x": ["type": "number", "description": "Horizontal coordinate in 0..1000."],
          "y": ["type": "number", "description": "Vertical coordinate in 0..1000."],
        ],
        required: ["x", "y"]
      ),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_long_press",
      description: "Long-press at normalized 0..1000 coordinates (x, y).",
      inputSchema: schema(
        properties: [
          "x": ["type": "number", "description": "Horizontal coordinate in 0..1000."],
          "y": ["type": "number", "description": "Vertical coordinate in 0..1000."],
          "duration_ms": ["type": "integer", "description": "Press hold duration in milliseconds (default 650, range 150..5000)."],
        ],
        required: ["x", "y"]
      ),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_drag",
      description: "Drag from (x1, y1) to (x2, y2) in normalized 0..1000 coordinates.",
      inputSchema: schema(
        properties: [
          "x1": ["type": "number", "description": "Start X in 0..1000."],
          "y1": ["type": "number", "description": "Start Y in 0..1000."],
          "x2": ["type": "number", "description": "End X in 0..1000."],
          "y2": ["type": "number", "description": "End Y in 0..1000."],
        ],
        required: ["x1", "y1", "x2", "y2"]
      ),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_scroll",
      description: "Scroll the current view up, down, left, or right.",
      inputSchema: schema(
        properties: [
          "direction": [
            "type": "string",
            "enum": ["up", "down", "left", "right"],
            "description": "Page scroll direction.",
          ],
          "amount": [
            "type": "string",
            "enum": ["small", "medium", "large"],
            "description": "Scroll distance (default medium).",
          ],
        ],
        required: ["direction"]
      ),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_type_text",
      description: "Type text into the currently focused iOS input field. When TapSeek Keyboard is enabled in Settings, automatically switches to TapSeek Keyboard and injects text without using the clipboard (do not manually tap the Globe key first); otherwise uses HID keys for ASCII and clipboard paste for non-ASCII.",
      inputSchema: schema(
        properties: [
          "text": ["type": "string", "description": "Text to type."],
          "clear": ["type": "boolean", "description": "Clear existing text in the focused field before typing (default false)."],
        ],
        required: ["text"]
      ),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_press_key",
      description: "Send a hardware key press (enter, backspace, escape, tab, space, up, down, left, right, home).",
      inputSchema: schema(
        properties: [
          "key": ["type": "string", "description": "Key name such as enter, backspace, escape, tab, space, home."],
        ],
        required: ["key"]
      ),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_home",
      description: "Return to the iPhone Home Screen.",
      inputSchema: schema(properties: [:]),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_list_apps",
      description: "List installed apps on the iPhone with display names and bundle IDs.",
      inputSchema: schema(properties: [
        "filter": ["type": "string", "description": "Optional case-insensitive filter on app name or bundle ID."],
      ]),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: true, destructiveHint: false, openWorldHint: false)
    ),
    PhoneMCPToolDefinition(
      name: "iphone_launch_app",
      description: "Launch an installed iOS app by bundle ID (e.g. com.apple.calculator, com.apple.Preferences) or display name.",
      inputSchema: schema(
        properties: [
          "bundle_id": ["type": "string", "description": "Target app bundle ID or display name."],
        ],
        required: ["bundle_id"]
      ),
      annotations: PhoneMCPToolAnnotations(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
    ),
  ]
}

// MARK: - Minimal HTTP/1.1 Framing Parser

struct PhoneMCPHTTPRequest: Sendable {
  let method: String
  let path: String
  let headers: [String: String]
  let body: Data
}

enum PhoneMCPHTTPParseState: Sendable {
  case incomplete
  case complete(PhoneMCPHTTPRequest)
  case error(statusCode: Int, reason: String, message: String)
}

enum PhoneMCPHTTPParser {
  static let maxHeaderBytes = 16 * 1024
  static let maxBodyBytes = 2 * 1024 * 1024

  static func parse(_ buffer: Data) -> PhoneMCPHTTPParseState {
    let delimiter = Data([13, 10, 13, 10])  // \r\n\r\n
    guard let headerRange = buffer.range(of: delimiter) else {
      if buffer.count > maxHeaderBytes {
        return .error(statusCode: 431, reason: "Request Header Fields Too Large", message: "HTTP headers exceed limit")
      }
      return .incomplete
    }

    let headerData = buffer[..<headerRange.lowerBound]
    guard headerData.count <= maxHeaderBytes else {
      return .error(statusCode: 431, reason: "Request Header Fields Too Large", message: "HTTP headers exceed limit")
    }
    guard let headerText = String(data: headerData, encoding: .utf8) else {
      return .error(statusCode: 400, reason: "Bad Request", message: "Invalid UTF-8 in HTTP headers")
    }

    let lines = headerText.components(separatedBy: "\r\n")
    guard let requestLine = lines.first, !requestLine.isEmpty else {
      return .error(statusCode: 400, reason: "Bad Request", message: "Missing HTTP request line")
    }
    let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
    guard parts.count >= 2 else {
      return .error(statusCode: 400, reason: "Bad Request", message: "Malformed HTTP request line")
    }
    let method = String(parts[0]).uppercased()
    let rawTarget = String(parts[1])
    let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

    var headers: [String: String] = [:]
    for line in lines.dropFirst() where !line.isEmpty {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      headers[key] = val
    }

    let bodySlice = Data(buffer[headerRange.upperBound...])
    if let transferEncoding = headers["transfer-encoding"],
      transferEncoding.lowercased().contains("chunked")
    {
      switch decodeChunked(bodySlice) {
      case .incomplete:
        return .incomplete
      case .tooLarge:
        return .error(statusCode: 413, reason: "Payload Too Large", message: "Request body exceeds 2 MB limit")
      case .malformed:
        return .error(statusCode: 400, reason: "Bad Request", message: "Malformed chunked transfer encoding")
      case .complete(let decoded):
        return .complete(PhoneMCPHTTPRequest(method: method, path: path, headers: headers, body: decoded))
      }
    }

    let contentLength: Int
    if let rawLen = headers["content-length"] {
      guard let parsed = Int(rawLen), parsed >= 0 else {
        return .error(statusCode: 400, reason: "Bad Request", message: "Invalid Content-Length")
      }
      if parsed > maxBodyBytes {
        return .error(statusCode: 413, reason: "Payload Too Large", message: "Request body exceeds 2 MB limit")
      }
      contentLength = parsed
    } else {
      contentLength = 0
    }

    guard bodySlice.count >= contentLength else {
      return .incomplete
    }
    let body = Data(bodySlice.prefix(contentLength))
    return .complete(PhoneMCPHTTPRequest(method: method, path: path, headers: headers, body: body))
  }

  private enum ChunkDecodeResult {
    case incomplete
    case tooLarge
    case malformed
    case complete(Data)
  }

  private static func decodeChunked(_ data: Data) -> ChunkDecodeResult {
    var cursor = data.startIndex
    var out = Data()
    let crlf = Data([13, 10])

    while true {
      guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
        return .incomplete
      }
      let sizeData = data[cursor..<lineEnd.lowerBound]
      guard let sizeLine = String(data: sizeData, encoding: .utf8) else {
        return .malformed
      }
      let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?
        .trimmingCharacters(in: .whitespaces) ?? ""
      guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
        return .malformed
      }
      let chunkStart = lineEnd.upperBound
      if chunkSize == 0 {
        // Need trailing CRLF (or trailers ending in CRLFCRLF)
        if data.distance(from: chunkStart, to: data.endIndex) < 2 {
          return .incomplete
        }
        return .complete(out)
      }
      if out.count + chunkSize > maxBodyBytes {
        return .tooLarge
      }
      guard data.distance(from: chunkStart, to: data.endIndex) >= chunkSize + 2 else {
        return .incomplete
      }
      let chunkEnd = data.index(chunkStart, offsetBy: chunkSize)
      out.append(data[chunkStart..<chunkEnd])
      cursor = data.index(chunkEnd, offsetBy: 2)
    }
  }
}

// MARK: - Streamable HTTP MCP Server

public enum PhoneMCPServerError: Error, LocalizedError, Sendable {
  case invalidPort(UInt16)
  case emptyToken
  case listenerFailed(String)
  case alreadyStopped

  public var errorDescription: String? {
    switch self {
    case .invalidPort(let p): return "端口 \(p) 无效，请使用 1024–65535。"
    case .emptyToken: return "MCP 访问令牌不能为空。"
    case .listenerFailed(let msg): return "MCP 服务启动失败：\(msg)"
    case .alreadyStopped: return "MCP 服务已停止。"
    }
  }
}

/// Standalone Streamable HTTP (2025-06-18) MCP Server that exposes iPhone control tools
/// directly from TapSeek without loading the embedded DeepSeek Harness JS runtime.
public final class PhoneMCPServer: Sendable {
  public typealias ToolHandler =
    @Sendable (_ name: String, _ arguments: [String: PhoneMCPBox]) async -> PhoneMCPToolCallResult

  public typealias ToolsProvider = @Sendable () -> [PhoneMCPToolDefinition]

  private struct State {
    var listener: NWListener?
    var port: UInt16 = 0
    var sessions: Set<String> = []
    var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    var activeTasks: [UUID: Task<Void, Never>] = [:]
    var epoch: UInt64 = 0
    var stopped: Bool = false
  }

  private let bindScope: PhoneMCPBindScope
  private let requestedPort: UInt16
  private let bearerToken: String
  private let toolsProvider: ToolsProvider
  private let toolHandler: ToolHandler
  private let queue = DispatchQueue(label: "site.izumedonabe.tapseek.mcp-server")
  private let state = OSAllocatedUnfairLock(initialState: State())

  public init(
    port: UInt16,
    bindScope: PhoneMCPBindScope,
    bearerToken: String,
    tools: [PhoneMCPToolDefinition] = PhoneMCPToolCatalog.defaultTools,
    toolHandler: @escaping ToolHandler
  ) {
    self.requestedPort = port
    self.bindScope = bindScope
    self.bearerToken = bearerToken
    self.toolsProvider = { tools }
    self.toolHandler = toolHandler
  }

  public init(
    port: UInt16,
    bindScope: PhoneMCPBindScope,
    bearerToken: String,
    toolsProvider: @escaping ToolsProvider,
    toolHandler: @escaping ToolHandler
  ) {
    self.requestedPort = port
    self.bindScope = bindScope
    self.bearerToken = bearerToken
    self.toolsProvider = toolsProvider
    self.toolHandler = toolHandler
  }

  public var listeningPort: UInt16 {
    state.withLock { $0.port }
  }

  public var currentEpoch: UInt64 {
    state.withLock { $0.epoch }
  }

  public static func generateToken() -> String {
    var bytes = [UInt8](repeating: 0, count: 24)
    for i in bytes.indices {
      bytes[i] = UInt8.random(in: 0...255)
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  /// Starts listening and resolves with the actual bound TCP port (supports `port == 0` for tests).
  public func start() async throws -> UInt16 {
    guard !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw PhoneMCPServerError.emptyToken
    }
    if requestedPort != 0 && requestedPort < 1024 {
      throw PhoneMCPServerError.invalidPort(requestedPort)
    }

    let params = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    if bindScope == .loopbackOnly {
      let portObj = NWEndpoint.Port(rawValue: requestedPort) ?? .any
      params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: portObj)
    }

    let listener: NWListener
    do {
      if bindScope == .loopbackOnly || requestedPort == 0 {
        listener = try NWListener(using: params)
      } else if let nwPort = NWEndpoint.Port(rawValue: requestedPort) {
        listener = try NWListener(using: params, on: nwPort)
      } else {
        throw PhoneMCPServerError.invalidPort(requestedPort)
      }
    } catch let err as PhoneMCPServerError {
      throw err
    } catch {
      throw PhoneMCPServerError.listenerFailed(error.localizedDescription)
    }

    let resumed = OSAllocatedUnfairLock(initialState: false)
    return try await withCheckedThrowingContinuation { cont in
      listener.stateUpdateHandler = { [weak self] newState in
        switch newState {
        case .ready:
          let boundPort = listener.port?.rawValue ?? self?.requestedPort ?? 0
          self?.state.withLock {
            $0.listener = listener
            $0.port = boundPort
            $0.epoch &+= 1
            $0.stopped = false
          }
          let shouldResume = resumed.withLock { done -> Bool in
            guard !done else { return false }
            done = true
            return true
          }
          if shouldResume { cont.resume(returning: boundPort) }
        case .failed(let error):
          listener.cancel()
          let shouldResume = resumed.withLock { done -> Bool in
            guard !done else { return false }
            done = true
            return true
          }
          if shouldResume {
            cont.resume(throwing: PhoneMCPServerError.listenerFailed(error.localizedDescription))
          }
        case .cancelled:
          let shouldResume = resumed.withLock { done -> Bool in
            guard !done else { return false }
            done = true
            return true
          }
          if shouldResume {
            cont.resume(throwing: PhoneMCPServerError.alreadyStopped)
          }
        default:
          break
        }
      }

      listener.newConnectionHandler = { [weak self] connection in
        self?.handleConnection(connection)
      }
      listener.start(queue: queue)
    }
  }

  public func stop() {
    let (listener, conns, tasks): (NWListener?, [NWConnection], [Task<Void, Never>]) = state.withLock {
      $0.stopped = true
      $0.epoch &+= 1
      $0.port = 0
      $0.sessions.removeAll()
      let l = $0.listener
      $0.listener = nil
      let c = Array($0.activeConnections.values)
      $0.activeConnections.removeAll()
      let t = Array($0.activeTasks.values)
      $0.activeTasks.removeAll()
      return (l, c, t)
    }
    listener?.cancel()
    for t in tasks { t.cancel() }
    for c in conns { c.cancel() }
  }

  // MARK: - Connection & HTTP Handling

  private static let maxCumulativeBytes = PhoneMCPHTTPParser.maxHeaderBytes + PhoneMCPHTTPParser.maxBodyBytes + 4096
  private static let receiveTimeoutSeconds: Double = 15.0

  private func registerConnection(_ connection: NWConnection) -> ObjectIdentifier {
    let id = ObjectIdentifier(connection)
    state.withLock { $0.activeConnections[id] = connection }
    return id
  }

  private func closeConnection(_ connection: NWConnection) {
    let id = ObjectIdentifier(connection)
    _ = state.withLock { $0.activeConnections.removeValue(forKey: id) }
    connection.cancel()
  }

  private func isPeerAllowed(_ connection: NWConnection) -> Bool {
    guard case .hostPort(let host, _) = connection.endpoint else { return true }
    let raw: String
    switch host {
    case .ipv4(let v4):
      raw = "\(v4)"
    case .ipv6(let v6):
      raw = "\(v6)"
    case .name(let n, _):
      raw = n
    @unknown default:
      return false
    }
    let clean = raw.split(separator: "%", maxSplits: 1).first.map(String.init)?.lowercased() ?? raw.lowercased()
    if clean == "127.0.0.1" || clean == "::1" || clean == "::ffff:127.0.0.1" || clean == "localhost" {
      return true
    }
    if bindScope == .loopbackOnly { return false }
    // LAN / Tunnel mode strictly accepts RFC1918, RFC6598 (CGNAT 100.64.0.0/10),
    // link-local (169.254/16, fe80::/10), and ULA (fc00::/7) peers — rejects public Internet IPs.
    let v4Candidate = clean.hasPrefix("::ffff:") ? String(clean.dropFirst(7)) : clean
    let octets = v4Candidate.split(separator: ".").compactMap { Int($0) }
    if octets.count == 4 {
      let (a, b) = (octets[0], octets[1])
      if a == 10 { return true }
      if a == 172 && (16...31).contains(b) { return true }
      if a == 192 && b == 168 { return true }
      if a == 100 && (64...127).contains(b) { return true }  // RFC6598 CGNAT / private overlay
      if a == 169 && b == 254 { return true }
      return false
    }
    if clean.hasPrefix("fe80:") || clean.hasPrefix("fc") || clean.hasPrefix("fd") {
      return true
    }
    return false
  }

  private func handleConnection(_ connection: NWConnection) {
    let (isStopped, connEpoch) = state.withLock { ($0.stopped, $0.epoch) }
    guard !isStopped, isPeerAllowed(connection) else {
      connection.cancel()
      return
    }
    _ = registerConnection(connection)
    connection.start(queue: queue)
    let timeoutTask = Task { [weak self, weak connection] in
      try? await Task.sleep(for: .seconds(Self.receiveTimeoutSeconds))
      guard !Task.isCancelled, let self, let connection else { return }
      self.closeConnection(connection)
    }
    receiveLoop(connection: connection, buffer: Data(), expectedEpoch: connEpoch, timeoutTask: timeoutTask)
  }

  private func receiveLoop(
    connection: NWConnection,
    buffer: Data,
    expectedEpoch: UInt64,
    timeoutTask: Task<Void, Never>
  ) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
      [weak self] data, _, isComplete, error in
      guard let self else {
        timeoutTask.cancel()
        connection.cancel()
        return
      }
      let stillActive = self.state.withLock { !$0.stopped && $0.epoch == expectedEpoch }
      guard stillActive, error == nil else {
        timeoutTask.cancel()
        self.closeConnection(connection)
        return
      }
      var acc = buffer
      if let data, !data.isEmpty {
        acc.append(data)
      }
      if acc.count > Self.maxCumulativeBytes {
        timeoutTask.cancel()
        self.sendHTTP(
          connection: connection,
          statusCode: 413,
          reason: "Payload Too Large",
          jsonBody: ["error": "Request exceeds maximum allowed size"]
        )
        return
      }

      switch PhoneMCPHTTPParser.parse(acc) {
      case .incomplete:
        if isComplete {
          timeoutTask.cancel()
          self.sendHTTP(
            connection: connection,
            statusCode: 400,
            reason: "Bad Request",
            jsonBody: ["error": "Incomplete HTTP request"]
          )
        } else {
          self.receiveLoop(
            connection: connection,
            buffer: acc,
            expectedEpoch: expectedEpoch,
            timeoutTask: timeoutTask
          )
        }
      case .error(let code, let reason, let message):
        timeoutTask.cancel()
        self.sendHTTP(
          connection: connection,
          statusCode: code,
          reason: reason,
          jsonBody: ["error": message]
        )
      case .complete(let request):
        timeoutTask.cancel()
        let taskID = UUID()
        let task = Task { [weak self] in
          guard let self else {
            connection.cancel()
            return
          }
          defer {
            _ = self.state.withLock { $0.activeTasks.removeValue(forKey: taskID) }
          }
          await self.routeRequest(request, connection: connection, expectedEpoch: expectedEpoch)
        }
        self.state.withLock { $0.activeTasks[taskID] = task }
      }
    }
  }

  private func isOriginAllowed(headers: [String: String]) -> Bool {
    guard let rawOrigin = headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawOrigin.isEmpty
    else {
      // Non-browser MCP clients do not send Origin.
      return true
    }
    guard let url = URL(string: rawOrigin),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = url.host?.lowercased()
    else {
      return false
    }
    return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
  }

  private static let supportedProtocolVersions: Set<String> = [
    "2025-06-18",
    "2025-03-26",
    "2024-11-05",
  ]

  private func routeRequest(
    _ request: PhoneMCPHTTPRequest,
    connection: NWConnection,
    expectedEpoch: UInt64
  ) async {
    guard state.withLock({ !$0.stopped && $0.epoch == expectedEpoch }) else {
      closeConnection(connection)
      return
    }

    guard isOriginAllowed(headers: request.headers) else {
      sendHTTP(
        connection: connection,
        statusCode: 403,
        reason: "Forbidden",
        jsonBody: ["error": "Forbidden Origin header"]
      )
      return
    }

    if request.path == "/health" && request.method == "GET" {
      sendHTTP(
        connection: connection,
        statusCode: 200,
        reason: "OK",
        jsonBody: [
          "ok": true,
          "service": PhoneMCPToolCatalog.serverName,
          "protocolVersion": PhoneMCPToolCatalog.protocolVersion,
        ]
      )
      return
    }

    guard request.path == "/mcp" || request.path == "/mcp/" else {
      sendHTTP(
        connection: connection,
        statusCode: 404,
        reason: "Not Found",
        jsonBody: ["error": "Endpoint not found. Use POST /mcp"]
      )
      return
    }

    if request.method == "OPTIONS" {
      sendRawHTTP(
        connection: connection,
        statusCode: 204,
        reason: "No Content",
        extraHeaders: [
          "Allow": "POST, DELETE, OPTIONS",
        ],
        body: Data()
      )
      return
    }

    guard isAuthorized(headers: request.headers) else {
      sendHTTP(
        connection: connection,
        statusCode: 401,
        reason: "Unauthorized",
        extraHeaders: ["WWW-Authenticate": "Bearer realm=\"TapSeek MCP\""],
        jsonBody: ["error": "Unauthorized: valid Authorization: Bearer <token> header required"]
      )
      return
    }

    if let protoVer = request.headers["mcp-protocol-version"]?.trimmingCharacters(in: .whitespaces),
      !protoVer.isEmpty,
      !Self.supportedProtocolVersions.contains(protoVer)
    {
      sendHTTP(
        connection: connection,
        statusCode: 400,
        reason: "Bad Request",
        jsonBody: ["error": "Unsupported MCP-Protocol-Version: \(protoVer)"]
      )
      return
    }

    if request.method == "DELETE" {
      if let sid = request.headers["mcp-session-id"]?.trimmingCharacters(in: .whitespaces), !sid.isEmpty {
        let removed = state.withLock { $0.sessions.remove(sid) != nil }
        if !removed {
          sendHTTP(connection: connection, statusCode: 404, reason: "Not Found", jsonBody: ["error": "Session not found"])
          return
        }
      }
      sendHTTP(connection: connection, statusCode: 200, reason: "OK", jsonBody: ["ok": true])
      return
    }

    guard request.method == "POST" else {
      sendHTTP(
        connection: connection,
        statusCode: 405,
        reason: "Method Not Allowed",
        extraHeaders: ["Allow": "POST, DELETE, OPTIONS"],
        jsonBody: ["error": "Method not allowed; use POST /mcp for JSON-RPC"]
      )
      return
    }

    await handleJSONRPC(request: request, connection: connection, expectedEpoch: expectedEpoch)
  }

  private func handleJSONRPC(
    request: PhoneMCPHTTPRequest,
    connection: NWConnection,
    expectedEpoch: UInt64
  ) async {
    guard let parsed = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
      sendHTTP(
        connection: connection,
        statusCode: 400,
        reason: "Bad Request",
        jsonBody: rpcError(id: NSNull(), code: -32700, message: "Parse error: invalid JSON object")
      )
      return
    }

    let method = (parsed["method"] as? String) ?? ""
    let hasID = parsed["id"] != nil
    let idValue: Any = parsed["id"] ?? NSNull()
    let params = (parsed["params"] as? [String: Any]) ?? [:]

    // Per MCP 2025-06-18 Streamable HTTP spec, if client sends Mcp-Session-Id on non-initialize calls,
    // verify it matches an active session; otherwise return 404 so client re-initializes cleanly.
    if method != "initialize",
      let sid = request.headers["mcp-session-id"]?.trimmingCharacters(in: .whitespaces),
      !sid.isEmpty
    {
      let validSession = state.withLock { $0.sessions.contains(sid) }
      if !validSession {
        sendHTTP(
          connection: connection,
          statusCode: 404,
          reason: "Not Found",
          jsonBody: ["error": "Unknown or expired Mcp-Session-Id"]
        )
        return
      }
    }

    // JSON-RPC notifications carry no `id` and expect 202 Accepted.
    if !hasID {
      sendRawHTTP(connection: connection, statusCode: 202, reason: "Accepted", body: Data())
      return
    }

    switch method {
    case "initialize":
      let sessionID = UUID().uuidString.lowercased()
      _ = state.withLock { $0.sessions.insert(sessionID) }
      let result: [String: Any] = [
        "protocolVersion": PhoneMCPToolCatalog.protocolVersion,
        "capabilities": [
          "tools": ["listChanged": false],
        ],
        "serverInfo": [
          "name": PhoneMCPToolCatalog.serverName,
          "version": PhoneMCPToolCatalog.serverVersion,
        ],
      ]
      sendHTTP(
        connection: connection,
        statusCode: 200,
        reason: "OK",
        extraHeaders: ["Mcp-Session-Id": sessionID],
        jsonBody: rpcResult(id: idValue, result: result)
      )

    case "ping":
      sendHTTP(
        connection: connection,
        statusCode: 200,
        reason: "OK",
        jsonBody: rpcResult(id: idValue, result: [:])
      )

    case "tools/list":
      let currentTools = toolsProvider()
      let result: [String: Any] = [
        "tools": currentTools.map { $0.jsonObject() },
      ]
      sendHTTP(
        connection: connection,
        statusCode: 200,
        reason: "OK",
        jsonBody: rpcResult(id: idValue, result: result)
      )

    case "tools/call":
      guard let toolName = params["name"] as? String, !toolName.isEmpty else {
        sendHTTP(
          connection: connection,
          statusCode: 200,
          reason: "OK",
          jsonBody: rpcError(id: idValue, code: -32602, message: "Missing tool name")
        )
        return
      }
      let rawArgs = (params["arguments"] as? [String: Any]) ?? [:]
      let sendableArgs = rawArgs.mapValues { PhoneMCPBox($0) }
      let currentTools = toolsProvider()
      let outcome: PhoneMCPToolCallResult
      if currentTools.contains(where: { $0.name == toolName }) {
        guard !Task.isCancelled, state.withLock({ !$0.stopped && $0.epoch == expectedEpoch }) else {
          closeConnection(connection)
          return
        }
        outcome = await toolHandler(toolName, sendableArgs)
        guard !Task.isCancelled, state.withLock({ !$0.stopped && $0.epoch == expectedEpoch }) else {
          closeConnection(connection)
          return
        }
      } else {
        outcome = .text("Unknown or disabled tool: \(toolName)", isError: true)
      }
      sendHTTP(
        connection: connection,
        statusCode: 200,
        reason: "OK",
        jsonBody: rpcResult(id: idValue, result: outcome.jsonObject())
      )

    default:
      sendHTTP(
        connection: connection,
        statusCode: 200,
        reason: "OK",
        jsonBody: rpcError(id: idValue, code: -32601, message: "Method not found: \(method)")
      )
    }
  }

  private func isAuthorized(headers: [String: String]) -> Bool {
    guard let auth = headers["authorization"] else { return false }
    let prefix = "bearer "
    guard auth.count > prefix.count,
      auth.prefix(prefix.count).lowercased() == prefix
    else {
      return false
    }
    let provided = String(auth.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    return Self.constantTimeEquals(provided, bearerToken)
  }

  private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let aBytes = Array(a.utf8)
    let bBytes = Array(b.utf8)
    guard aBytes.count == bBytes.count, !aBytes.isEmpty else { return false }
    var diff: UInt8 = 0
    for i in 0..<aBytes.count {
      diff |= aBytes[i] ^ bBytes[i]
    }
    return diff == 0
  }

  private func rpcResult(id: Any, result: [String: Any]) -> [String: Any] {
    ["jsonrpc": "2.0", "id": id, "result": result]
  }

  private func rpcError(id: Any, code: Int, message: String) -> [String: Any] {
    ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
  }

  private func sendHTTP(
    connection: NWConnection,
    statusCode: Int,
    reason: String,
    extraHeaders: [String: String] = [:],
    jsonBody: [String: Any]
  ) {
    let data = (try? JSONSerialization.data(withJSONObject: jsonBody, options: [])) ?? Data("{}".utf8)
    var headers = extraHeaders
    headers["Content-Type"] = "application/json; charset=utf-8"
    sendRawHTTP(
      connection: connection,
      statusCode: statusCode,
      reason: reason,
      extraHeaders: headers,
      body: data
    )
  }

  private func sendRawHTTP(
    connection: NWConnection,
    statusCode: Int,
    reason: String,
    extraHeaders: [String: String] = [:],
    body: Data
  ) {
    var lines = [
      "HTTP/1.1 \(statusCode) \(reason)",
      "Content-Length: \(body.count)",
      "Connection: close",
      "Cache-Control: no-store",
    ]
    for (k, v) in extraHeaders.sorted(by: { $0.key < $1.key }) {
      lines.append("\(k): \(v)")
    }
    var payload = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    payload.append(body)
    connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
      self?.closeConnection(connection)
    })
  }
}
