import AgentCore
import Darwin
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Top-level runtime mode for TapSeek.
/// When `.mcpServerOnly` is selected, TapSeek never downloads or boots the embedded DeepSeek Harness JS runtime.
enum AppOperationMode: String, CaseIterable, Identifiable {
  static let storageKey = "tapseek.operationMode"

  case embeddedAgent = "agent"
  case mcpServerOnly = "mcp_only"

  var id: String { rawValue }

  static var current: AppOperationMode {
    let raw = UserDefaults.standard.string(forKey: storageKey)
    return AppOperationMode(rawValue: raw ?? "") ?? .embeddedAgent
  }

  var title: String {
    switch self {
    case .embeddedAgent: "内置 Agent"
    case .mcpServerOnly: "MCP 服务"
    }
  }

  var subtitle: String {
    switch self {
    case .embeddedAgent: "完整对话与本机 DeepSeek Harness 运行时"
    case .mcpServerOnly: "关闭内置 DSH，仅作为本机 MCP 服务端供外部 Agent 调用"
    }
  }
}

struct PhoneMCPCallLogEntry: Identifiable, Equatable {
  let id = UUID()
  let timestamp: Date
  let toolName: String
  let detail: String
  let elapsedMs: Int
  let isError: Bool
}

@MainActor
@Observable
final class PhoneMCPService {
  static let shared = PhoneMCPService()

  private static let tokenAccount = "tapseek.mcp.bearerToken"
  private static let portDefaultsKey = "tapseek.mcp.port"
  private static let scopeDefaultsKey = "tapseek.mcp.bindScope"

  var isRunning = false
  var isStarting = false
  var activePort: UInt16 = 0
  var lastError: String?
  var recentCalls: [PhoneMCPCallLogEntry] = []
  var totalCallCount = 0
  var detectedAddresses: [(label: String, ip: String)] = []

  var configuredPort: Int {
    didSet {
      let clamped = max(1024, min(65535, configuredPort))
      if clamped != configuredPort { configuredPort = clamped }
      UserDefaults.standard.set(clamped, forKey: Self.portDefaultsKey)
    }
  }

  var bindScope: PhoneMCPBindScope {
    didSet {
      UserDefaults.standard.set(bindScope.rawValue, forKey: Self.scopeDefaultsKey)
    }
  }

  private(set) var bearerToken: String = ""
  private var server: PhoneMCPServer?
  private var serviceEpoch: UInt64 = 0
  private var lastAXLines: [String]?
  private var axSnapshotStale = false

  private init() {
    let savedPort = UserDefaults.standard.integer(forKey: Self.portDefaultsKey)
    self.configuredPort = (1024...65535).contains(savedPort) ? savedPort : 8766
    let savedScope = UserDefaults.standard.string(forKey: Self.scopeDefaultsKey)
    // Default safely to loopback-only (127.0.0.1); LAN listening requires explicit user opt-in.
    self.bindScope = PhoneMCPBindScope(rawValue: savedScope ?? "") ?? .loopbackOnly
    self.bearerToken = Self.loadOrCreateToken()
    refreshNetworkAddresses()
  }

  private static func loadOrCreateToken() -> String {
    if let existing = Credential.load(account: tokenAccount), !existing.isEmpty {
      return existing
    }
    let fresh = PhoneMCPServer.generateToken()
    try? Credential.update(fresh, account: tokenAccount)
    return fresh
  }

  func regenerateToken() {
    serviceEpoch &+= 1
    let fresh = PhoneMCPServer.generateToken()
    try? Credential.update(fresh, account: Self.tokenAccount)
    bearerToken = fresh
    if isRunning {
      Task {
        await stop()
        await start()
      }
    }
  }

  /// Advertises only tools actually usable in this build + currently enabled Apple data sources.
  nonisolated static func advertisedTools(
    driverSupported: Bool,
    policy: AppleDataSourcePolicy
  ) -> [PhoneMCPToolDefinition] {
    let base: [PhoneMCPToolDefinition] = driverSupported
      ? PhoneMCPToolCatalog.defaultTools
      : PhoneMCPToolCatalog.defaultTools.filter { $0.name == "iphone_device_status" }
    return base + AppleDataSourceCatalog.mcpTools(for: policy)
  }

  var currentAdvertisedToolCount: Int {
    Self.advertisedTools(
      driverSupported: ScreenConnection.shared.isSupportedInThisBuild,
      policy: AppleDataSourceManager.shared.policy
    ).count
  }

  func refreshNetworkAddresses() {
    var list: [(String, String)] = []
    var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
      defer { freeifaddrs(ifaddrPtr) }
      var cursor: UnsafeMutablePointer<ifaddrs>? = first
      while let current = cursor {
        defer { cursor = current.pointee.ifa_next }
        let flags = Int32(current.pointee.ifa_flags)
        guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
          let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET)
        else { continue }
        let name = String(cString: current.pointee.ifa_name)
        var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = getnameinfo(
          addr,
          socklen_t(addr.pointee.sa_len),
          &hostBuf,
          socklen_t(hostBuf.count),
          nil,
          0,
          NI_NUMERICHOST
        )
        guard rc == 0 else { continue }
        let ip = String(
          decoding: hostBuf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)),
          as: UTF8.self
        )
        if name == "en0" {
          list.insert(("Wi-Fi (en0)", ip), at: 0)
        } else if name.hasPrefix("utun") && ip.hasPrefix("100.") {
          list.append(("虚拟内网 (\(name))", ip))
        } else if name.hasPrefix("en") {
          list.append(("局域网 (\(name))", ip))
        }
      }
    }
    var deduped: [(String, String)] = []
    var seen = Set<String>()
    for item in list where seen.insert(item.1).inserted {
      deduped.append(item)
    }
    if bindScope == .loopbackOnly || deduped.isEmpty {
      deduped.append(("本机环回", "127.0.0.1"))
    }
    detectedAddresses = deduped
  }

  var primaryEndpointURL: String {
    let port = activePort > 0 ? Int(activePort) : configuredPort
    if bindScope == .loopbackOnly {
      return "http://127.0.0.1:\(port)/mcp"
    }
    let host = detectedAddresses.first?.ip ?? "127.0.0.1"
    return "http://\(host):\(port)/mcp"
  }

  var mcpClientConfigSnippet: String {
    """
    {
      "mcpServers": {
        "tapseek-iphone": {
          "type": "http",
          "url": "\(primaryEndpointURL)",
          "headers": {
            "Authorization": "Bearer \(bearerToken)"
          }
        }
      }
    }
    """
  }

  func start() async {
    guard !isRunning && !isStarting else { return }
    isStarting = true
    lastError = nil
    refreshNetworkAddresses()
    defer { isStarting = false }

    if bearerToken.isEmpty {
      bearerToken = Self.loadOrCreateToken()
    }

    serviceEpoch &+= 1
    let expectedEpoch = serviceEpoch
    let dataSourceManager = AppleDataSourceManager.shared
    let driverSupported = ScreenConnection.shared.isSupportedInThisBuild
    let srv = PhoneMCPServer(
      port: UInt16(configuredPort),
      bindScope: bindScope,
      bearerToken: bearerToken,
      toolsProvider: {
        PhoneMCPService.advertisedTools(
          driverSupported: driverSupported,
          policy: dataSourceManager.currentPolicySnapshot()
        )
      }
    ) { [weak self] name, args in
      guard let self else {
        return .text("TapSeek MCP service unavailable", isError: true)
      }
      return await self.executeTool(name: name, arguments: args, expectedEpoch: expectedEpoch)
    }

    do {
      let boundPort = try await srv.start()
      guard serviceEpoch == expectedEpoch else {
        srv.stop()
        return
      }
      server = srv
      activePort = boundPort
      isRunning = true
      BackgroundKeepAlive.shared.acquire(
        reason: "mcp-server",
        title: "TapSeek MCP 服务运行中",
        subtitle: "监听 \(bindScope == .lan ? "0.0.0.0" : "127.0.0.1"):\(boundPort)"
      )
      Haptics.success()
    } catch {
      srv.stop()
      server = nil
      activePort = 0
      isRunning = false
      lastError = error.localizedDescription
      Haptics.warning()
    }
  }

  func stop() async {
    serviceEpoch &+= 1
    server?.stop()
    server = nil
    isRunning = false
    activePort = 0
    KeyboardSender.clear()
    BackgroundKeepAlive.shared.release(reason: "mcp-server")
    await ScreenConnection.shared.releaseControlIfConnected()
  }

  func clearLogs() {
    recentCalls.removeAll()
  }

  // MARK: - Tool Execution (DSH-Free, Direct CoreDevice + TapSeek Keyboard)

  private func executeTool(
    name: String,
    arguments: [String: PhoneMCPBox],
    expectedEpoch: UInt64
  ) async -> PhoneMCPToolCallResult {
    guard isRunning, serviceEpoch == expectedEpoch, !Task.isCancelled else {
      return .text("MCP service has stopped or credentials were rotated.", isError: true)
    }

    let start = ContinuousClock.now
    let rawArgs = arguments.mapValues(\.rawValue)

    let result: PhoneMCPToolCallResult
    if name.hasPrefix("apple_") {
      result = await AppleDataSourceManager.shared.executeMCPTool(
        name: name,
        arguments: arguments,
        executionGuard: { [weak self] in
          guard let self, self.isRunning, self.serviceEpoch == expectedEpoch, !Task.isCancelled else {
            throw DeviceIssue("MCP 服务已停止或访问令牌已重置，操作已取消。")
          }
        }
      )
    } else {
      do {
        result = try await dispatchTool(name: name, args: rawArgs, expectedEpoch: expectedEpoch)
      } catch {
        result = .text("Error: \(error.localizedDescription)", isError: true)
      }
    }

    guard isRunning, serviceEpoch == expectedEpoch, !Task.isCancelled else {
      return .text("MCP service stopped during execution.", isError: true)
    }

    let elapsed = start.duration(to: .now)
    let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    let summary = Self.compactSummary(for: name, args: rawArgs, result: result)
    let entry = PhoneMCPCallLogEntry(
      timestamp: Date(),
      toolName: name,
      detail: summary,
      elapsedMs: max(1, ms),
      isError: result.isError
    )
    totalCallCount += 1
    recentCalls.insert(entry, at: 0)
    if recentCalls.count > 50 {
      recentCalls.removeLast(recentCalls.count - 50)
    }
    BackgroundKeepAlive.shared.updateStatus(
      title: "TapSeek MCP · \(name)",
      subtitle: result.isError ? "调用出错 (\(entry.elapsedMs)ms)" : "已完成 (\(entry.elapsedMs)ms)"
    )
    return result
  }

  private func dispatchTool(
    name: String,
    args: [String: Any],
    expectedEpoch: UInt64
  ) async throws -> PhoneMCPToolCallResult {
    guard isRunning, serviceEpoch == expectedEpoch, !Task.isCancelled else {
      throw DeviceIssue("MCP 服务已停止。")
    }
    let connection = ScreenConnection.shared

    if name == "iphone_device_status" {
      let pairingReady = OnDevicePairingStore.resolvePath() != nil
      let payload: [String: Any] = [
        "mode": "mcp_only",
        "driver_supported": connection.isSupportedInThisBuild,
        "coredevice_state": connection.state.label,
        "coredevice_connected": connection.state.isConnected,
        "pairing_ready": pairingReady,
        "text_input_mode": KeyboardSender.enabled ? "tapseekKeyboard" : "standard",
        "mcp_endpoint": primaryEndpointURL,
      ]
      let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
      return .text(String(decoding: data, as: UTF8.self))
    }

    guard connection.isSupportedInThisBuild else {
      throw DeviceIssue("当前构建未链接同机 CoreDevice 驱动，请使用含驱动的 Debug 构建。")
    }

    switch name {
    case "iphone_ax_tree":
      let maxElements = max(10, min(200, Self.intArg(args, "max_elements", default: 80)))
      let showVisuals = (args["show_visuals"] as? Bool) ?? false
      let filter = args["filter"] as? String
      let diffOnly = (args["diff_only"] as? Bool) ?? false
      let snap = try await connection.perform(retryRead: true) { backend in
        try await backend.axTree(maxElements: maxElements, showVisuals: showVisuals, legacyFallback: false)
      }
      let (formatted, rawLines) = AXTreeFormatter.format(
        snapshot: snap,
        previousLines: lastAXLines,
        filter: filter,
        diffOnly: diffOnly
      )
      lastAXLines = rawLines
      axSnapshotStale = false
      return .text(formatted)

    case "iphone_ax_activate":
      let idx = args["index"] as? Int
      let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      if idx != nil && axSnapshotStale {
        throw DeviceIssue("STALE_SNAPSHOT: 屏幕状态已变化，请先重新调用 iphone_ax_tree 再按索引点击。")
      }
      guard idx != nil || (query != nil && !query!.isEmpty) else {
        throw DeviceIssue("请提供 index 或 query 参数。")
      }
      axSnapshotStale = true
      let res = try await connection.perform { backend in
        try await backend.axActivate(index: idx, query: query)
      }
      let label = res.activated?.label ?? res.focused?.label ?? query ?? "#\(idx ?? 0)"
      return .text("Activated element: \(label)")

    case "iphone_focus_element":
      let idx = args["index"] as? Int
      let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let showVisuals = (args["show_visuals"] as? Bool) ?? true
      guard idx != nil || (query != nil && !query!.isEmpty) else {
        throw DeviceIssue("请提供 index 或 query 参数。")
      }
      let res = try await connection.perform(retryRead: true) { backend in
        try await backend.axFocus(index: idx, query: query, showVisuals: showVisuals)
      }
      let label = res.focused?.label ?? query ?? "#\(idx ?? 0)"
      return .text("Focused element: \(label) (visuals=\(res.visuals_on))")

    case "iphone_screenshot":
      let maxDim = max(256, min(2048, Self.intArg(args, "max_dim", default: 1024)))
      let quality = max(30, min(95, Self.intArg(args, "quality", default: 75)))
      var region: [Int]?
      if let arr = args["region"] as? [Any], arr.count == 4 {
        let nums = arr.compactMap { ($0 as? NSNumber)?.intValue }
        if nums.count == 4 { region = nums }
      }
      let frame = try await connection.perform(retryRead: true) { backend in
        try await backend.screenshot()
      }
      if let compressed = OnDeviceScreenProcessor.compressJPEG(
        imageData: frame.png,
        region: region,
        maxDim: maxDim,
        quality: CGFloat(quality) / 100.0
      ) {
        return PhoneMCPToolCallResult(
          content: [
            .image(base64: compressed.jpeg.base64EncodedString(), mimeType: "image/jpeg"),
            .text("Screenshot \(compressed.width)x\(compressed.height) JPEG (\(compressed.jpeg.count) bytes)"),
          ]
        )
      }
      return PhoneMCPToolCallResult(
        content: [
          .image(base64: frame.png.base64EncodedString(), mimeType: "image/png"),
          .text("Screenshot \(frame.width)x\(frame.height) PNG (\(frame.png.count) bytes)"),
        ]
      )

    case "iphone_tap":
      let x = Self.doubleArg(args, "x", default: 500)
      let y = Self.doubleArg(args, "y", default: 500)
      axSnapshotStale = true
      try await connection.perform { backend in
        try await backend.tap(x: Self.normToU16(x / 1000.0), y: Self.normToU16(y / 1000.0))
      }
      return .text("Tapped (\(Int(x.rounded())), \(Int(y.rounded())))")

    case "iphone_long_press":
      let x = Self.doubleArg(args, "x", default: 500)
      let y = Self.doubleArg(args, "y", default: 500)
      let dur = UInt32(max(150, min(5000, Self.intArg(args, "duration_ms", default: 650))))
      axSnapshotStale = true
      try await connection.perform { backend in
        try await backend.longPress(
          x: Self.normToU16(x / 1000.0),
          y: Self.normToU16(y / 1000.0),
          durationMs: dur
        )
      }
      return .text("Long-pressed (\(Int(x.rounded())), \(Int(y.rounded()))) for \(dur)ms")

    case "iphone_drag":
      let x1 = Self.doubleArg(args, "x1", default: 500)
      let y1 = Self.doubleArg(args, "y1", default: 700)
      let x2 = Self.doubleArg(args, "x2", default: 500)
      let y2 = Self.doubleArg(args, "y2", default: 300)
      axSnapshotStale = true
      try await connection.perform { backend in
        try await backend.drag(
          x1: Self.normToU16(x1 / 1000.0),
          y1: Self.normToU16(y1 / 1000.0),
          x2: Self.normToU16(x2 / 1000.0),
          y2: Self.normToU16(y2 / 1000.0),
          steps: 10,
          delayMs: 12
        )
      }
      return .text("Dragged (\(Int(x1)),\(Int(y1))) -> (\(Int(x2)),\(Int(y2)))")

    case "iphone_scroll":
      let dir = ((args["direction"] as? String) ?? "down").lowercased()
      let amountKey = ((args["amount"] as? String) ?? "medium").lowercased()
      let span: Double = switch amountKey {
      case "small": 0.22
      case "large": 0.62
      default: 0.42
      }
      let half = span / 2.0
      let coords: (Double, Double, Double, Double) = switch dir {
      case "up": (0.5, max(0.08, 0.5 - half), 0.5, min(0.92, 0.5 + half))
      case "left": (max(0.08, 0.5 - half), 0.5, min(0.92, 0.5 + half), 0.5)
      case "right": (min(0.92, 0.5 + half), 0.5, max(0.08, 0.5 - half), 0.5)
      default: (0.5, min(0.92, 0.5 + half), 0.5, max(0.08, 0.5 - half))
      }
      axSnapshotStale = true
      try await connection.perform { backend in
        try await backend.drag(
          x1: Self.normToU16(coords.0),
          y1: Self.normToU16(coords.1),
          x2: Self.normToU16(coords.2),
          y2: Self.normToU16(coords.3),
          steps: 10,
          delayMs: 12
        )
      }
      return .text("Scrolled \(dir) (\(amountKey))")

    case "iphone_type_text":
      let text = (args["text"] as? String) ?? ""
      let clearFirst = (args["clear"] as? Bool) ?? false
      guard !text.utf8.contains(0) else {
        throw DeviceIssue("文本包含空字符，未执行操作。")
      }
      let paste = !text.unicodeScalars.allSatisfy(\.isASCII)
      if !paste && text.utf8.contains(where: { !((32...126).contains($0) || [9, 10, 13].contains($0)) }) {
        throw DeviceIssue("文本包含不支持的控制字符，未执行操作。")
      }
      axSnapshotStale = true
      let useKeyboard = KeyboardSender.enabled && !text.isEmpty
      let msg = try await connection.perform { backend in
        if useKeyboard {
          return try await KeyboardInputCoordinator.inputText(
            text,
            clearFirst: clearFirst,
            backend: backend,
            validateContext: {
              try await MainActor.run {
                guard self.isRunning, self.serviceEpoch == expectedEpoch, !Task.isCancelled else {
                  throw DeviceIssue("MCP 服务已停止，取消键盘输入。")
                }
              }
            }
          )
        }
        if clearFirst { try await backend.clearFocusedText() }
        guard !text.isEmpty else { return clearFirst ? "已清空输入框" : "文本为空，未输入" }
        if paste { try await backend.pasteText(text) } else { try await backend.typeText(text) }
        return "已发送\(paste ? "粘贴" : "HID 按键")（\(text.count) 字符）。"
      }
      return .text(msg)

    case "iphone_press_key":
      let keyName = ((args["key"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      axSnapshotStale = true
      if keyName.lowercased() == "home" {
        try await connection.perform { backend in try await backend.goHome() }
        return .text("Returned to Home Screen")
      }
      guard let usage = HIDKeyMap.usage(for: keyName) else {
        throw DeviceIssue("不支持的按键：\(keyName)")
      }
      let useKeyboardReturn = usage == 0x28 && KeyboardSender.enabled && KeyboardSender.isKeyboardAlive()
      let msg = try await connection.perform { backend in
        if useKeyboardReturn {
          return try await KeyboardInputCoordinator.pressReturn(
            backend: backend,
            validateContext: {
              try await MainActor.run {
                guard self.isRunning, self.serviceEpoch == expectedEpoch, !Task.isCancelled else {
                  throw DeviceIssue("MCP 服务已停止，取消按键输入。")
                }
              }
            }
          )
        }
        try await backend.pressKey(usage: usage)
        return "Pressed key: \(keyName)"
      }
      return .text(msg)

    case "iphone_home":
      axSnapshotStale = true
      try await connection.perform { backend in try await backend.goHome() }
      return .text("Returned to Home Screen")

    case "iphone_list_apps":
      let filter = ((args["filter"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let apps = try await connection.perform(retryRead: true) { backend in
        try await backend.listApps()
      }
      let filtered = filter.isEmpty
        ? apps
        : apps.filter {
          $0.name.lowercased().contains(filter) || $0.bundle_id.lowercased().contains(filter)
        }
      let lines = filtered.prefix(80).map { "\($0.name) (\($0.bundle_id))" }
      return .text(lines.isEmpty ? "No matching apps." : lines.joined(separator: "\n"))

    case "iphone_launch_app":
      let rawTarget = ((args["bundle_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawTarget.isEmpty else { throw DeviceIssue("缺少 bundle_id 参数。") }
      axSnapshotStale = true
      let resolved: String = try await connection.perform { backend in
        if rawTarget.contains(".") {
          try await backend.launchApp(bundleID: rawTarget)
          return rawTarget
        }
        let apps = try await backend.listApps()
        let lower = rawTarget.lowercased()
        guard let match = apps.first(where: { $0.name.lowercased() == lower })
          ?? apps.first(where: { $0.name.lowercased().contains(lower) })
        else {
          throw DeviceIssue("未找到应用「\(rawTarget)」，请先调用 iphone_list_apps 查询精确 bundle_id。")
        }
        try await backend.launchApp(bundleID: match.bundle_id)
        return match.bundle_id
      }
      return .text("Launched \(resolved)")

    default:
      return .text("Unknown tool: \(name)", isError: true)
    }
  }

  private static func normToU16(_ v: Double) -> UInt16 {
    UInt16(max(0, min(65535, Int((max(0, min(1, v)) * 65535.0).rounded()))))
  }

  private static func doubleArg(_ dict: [String: Any], _ key: String, default fallback: Double) -> Double {
    if let n = dict[key] as? NSNumber { return n.doubleValue }
    return fallback
  }

  private static func intArg(_ dict: [String: Any], _ key: String, default fallback: Int) -> Int {
    if let n = dict[key] as? NSNumber { return n.intValue }
    return fallback
  }

  private static func compactSummary(
    for name: String,
    args: [String: Any],
    result: PhoneMCPToolCallResult
  ) -> String {
    if result.isError {
      if case .text(let msg) = result.content.first {
        return String(msg.prefix(80))
      }
      return "执行失败"
    }
    if let bid = args["bundle_id"] as? String { return bid }
    if let q = args["query"] as? String { return q }
    if let dir = args["direction"] as? String { return dir }
    if let key = args["key"] as? String { return key }
    if let text = args["text"] as? String { return "输入 \(text.count) 字符" }
    if let x = args["x"] as? NSNumber, let y = args["y"] as? NSNumber {
      return "(\(x.intValue), \(y.intValue))"
    }
    return "OK"
  }
}

// MARK: - Standalone MCP Service Mode Dashboard (Calm Apple HIG Layout)

struct MCPServerDashboardView: View {
  @Environment(\.colorScheme) private var scheme
  @AppStorage(AppIconPreference.storageKey) private var appIconRaw = AppIconPreference.standard.rawValue
  @State private var mcp = PhoneMCPService.shared
  @State private var dataSources = AppleDataSourceManager.shared
  @State private var coreDevice = ScreenConnection.shared
  @State private var showSettings = false
  @State private var copiedTag: String?

  private var activeBrandIcon: AppIconPreference {
    AppIconPreference(rawValue: appIconRaw) ?? .standard
  }

  private func copyText(_ value: String, tag: String, sensitive: Bool = false) {
    if sensitive {
      UIPasteboard.general.setItems(
        [[UTType.utf8PlainText.identifier: value]],
        options: [
          .localOnly: true,
          .expirationDate: Date().addingTimeInterval(120),
        ]
      )
    } else {
      UIPasteboard.general.string = value
    }
    Haptics.tap()
    copiedTag = tag
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(1.8))
      if copiedTag == tag { copiedTag = nil }
    }
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          HStack(spacing: 14) {
            Image(activeBrandIcon.previewAssetName)
              .resizable()
              .scaledToFit()
              .frame(width: 48, height: 48)
              .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
              .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                  .strokeBorder(HarnessTheme.hairline(scheme), lineWidth: 0.5)
              )
              .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
              Text("TapSeek MCP")
                .font(.headline)
              Label(
                mcp.isRunning ? "监听中 · 端口 \(mcp.activePort)" : "已停止 · 内置 DSH 已关闭",
                systemImage: mcp.isRunning ? "dot.radiowaves.left.and.right" : "pause.circle"
              )
              .font(.caption)
              .foregroundStyle(mcp.isRunning ? HarnessTheme.success : .secondary)
            }

            Spacer(minLength: 8)

            Button {
              Haptics.tap()
              Task {
                if mcp.isRunning {
                  await mcp.stop()
                } else {
                  await mcp.start()
                }
              }
            } label: {
              if mcp.isStarting {
                ProgressView().controlSize(.small)
              } else {
                Text(mcp.isRunning ? "停止" : "启动")
                  .font(.subheadline.weight(.semibold))
              }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .tint(mcp.isRunning ? HarnessTheme.danger : HarnessTheme.accent)
            .disabled(mcp.isStarting)
            .accessibilityIdentifier("mcp.toggle")
          }
          .padding(.vertical, 4)

          if let err = mcp.lastError, !err.isEmpty {
            Label(err, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(HarnessTheme.warning)
          }
        } header: {
          Text("MCP 服务模式")
        } footer: {
          Text("此模式下不会下载或加载 DeepSeek Harness 运行包，当前共启用 \(mcp.currentAdvertisedToolCount) 个 MCP 工具。")
        }

        Section {
          if mcp.isRunning {
            HStack(spacing: 10) {
              VStack(alignment: .leading, spacing: 2) {
                Text("连接地址（\(mcp.bindScope.shortTitle)）")
                  .font(.caption)
                  .foregroundStyle(.secondary)
                Text(mcp.primaryEndpointURL)
                  .font(.footnote.monospaced())
                  .textSelection(.enabled)
              }
              Spacer()
              Button(copiedTag == "url" ? "已复制" : "复制") {
                copyText(mcp.primaryEndpointURL, tag: "url")
              }
              .buttonStyle(.borderless)
              .font(.subheadline.weight(.medium))
              .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            }

            Button {
              copyText(mcp.mcpClientConfigSnippet, tag: "json", sensitive: true)
            } label: {
              Label(
                copiedTag == "json" ? "已复制客户端配置（2 分钟后失效）" : "复制 MCP 客户端配置",
                systemImage: copiedTag == "json" ? "checkmark.circle.fill" : "doc.on.doc"
              )
            }
            .accessibilityIdentifier("mcp.copyConfig")
          } else {
            Label("启动服务后将显示连接地址与客户端配置", systemImage: "network.slash")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }

          NavigationLink {
            MCPConnectionSettingsView()
          } label: {
            HStack {
              Label("连接设置", systemImage: "slider.horizontal.3")
              Spacer()
              Text("\(mcp.bindScope.shortTitle) · \(mcp.configuredPort)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
          }
          .accessibilityIdentifier("mcp.connectionSettings")
        } header: {
          Text("连接与接入")
        }

        Section("能力与权限") {
          HStack {
            Label("同机 CoreDevice", systemImage: "iphone.radiowaves.left.and.right")
            Spacer()
            Text(coreDevice.state.label)
              .font(.subheadline)
              .foregroundStyle(coreDevice.state.isConnected ? HarnessTheme.success : .secondary)
          }

          if coreDevice.isSupportedInThisBuild {
            Button(coreDevice.state.isConnected ? "断开同机通道" : "连接同机 CoreDevice") {
              Haptics.tap()
              Task {
                if coreDevice.state.isConnected {
                  await coreDevice.disconnect()
                } else {
                  do {
                    try await coreDevice.connect()
                    Haptics.success()
                  } catch {
                    Haptics.warning()
                  }
                }
              }
            }
          } else {
            Text("当前构建未链接同机控屏驱动，仅支持设备状态与已启用的 Apple 数据源工具。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          NavigationLink {
            DataSourcesSettingsView()
          } label: {
            let count = dataSources.policy.enabledKinds.count
            HStack {
              Label("Apple 数据源", systemImage: "hand.raised.square.on.square")
              Spacer()
              Text(count == 0 ? "未启用" : "已启用 \(count) 项")
                .font(.subheadline)
                .foregroundStyle(count > 0 ? HarnessTheme.accent : .secondary)
            }
          }
          .accessibilityIdentifier("mcp.dataSources")
        }

        Section {
          if mcp.recentCalls.isEmpty {
            Text("尚未收到外部 MCP 调用")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            ForEach(mcp.recentCalls.prefix(20)) { entry in
              HStack(spacing: 10) {
                Image(systemName: entry.isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                  .font(.subheadline)
                  .foregroundStyle(entry.isError ? HarnessTheme.danger : HarnessTheme.success)
                  .accessibilityLabel(entry.isError ? "失败" : "成功")
                VStack(alignment: .leading, spacing: 2) {
                  Text(entry.toolName)
                    .font(.footnote.monospaced().weight(.medium))
                  Text(entry.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer()
                Text("\(entry.elapsedMs)ms")
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.tertiary)
              }
            }
          }
        } header: {
          HStack {
            Text("最近调用（累计 \(mcp.totalCallCount)）")
            Spacer()
            if !mcp.recentCalls.isEmpty {
              Button("清空") { mcp.clearLogs() }
                .buttonStyle(.borderless)
                .font(.caption)
            }
          }
        }
      }
      .listStyle(.insetGrouped)
      .navigationTitle("TapSeek")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            Haptics.tap()
            showSettings = true
          } label: {
            Image(systemName: "gearshape")
              .font(.body.weight(.medium))
          }
          .accessibilityLabel("设置")
          .accessibilityIdentifier("settings.open")
        }
      }
      .sheet(isPresented: $showSettings) {
        SettingsSheetView(controller: HarnessController.shared)
      }
      .onAppear {
        appIconRaw = AppIconPreference.current.rawValue
        mcp.refreshNetworkAddresses()
      }
    }
  }
}

private struct MCPConnectionSettingsView: View {
  @State private var mcp = PhoneMCPService.shared
  @State private var portDraft = ""
  @State private var revealToken = false
  @State private var showResetConfirm = false
  @State private var copiedTag: String?

  private func copyText(_ value: String, tag: String, sensitive: Bool = false) {
    if sensitive {
      UIPasteboard.general.setItems(
        [[UTType.utf8PlainText.identifier: value]],
        options: [
          .localOnly: true,
          .expirationDate: Date().addingTimeInterval(120),
        ]
      )
    } else {
      UIPasteboard.general.string = value
    }
    Haptics.tap()
    copiedTag = tag
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(1.8))
      if copiedTag == tag { copiedTag = nil }
    }
  }

  var body: some View {
    List {
      Section {
        Picker("监听范围", selection: $mcp.bindScope) {
          ForEach(PhoneMCPBindScope.allCases) { scope in
            Text(scope.title).tag(scope)
          }
        }
        .disabled(mcp.isRunning)
        .onChange(of: mcp.bindScope) { _, _ in
          mcp.refreshNetworkAddresses()
        }

        HStack {
          Text("监听端口")
          Spacer()
          TextField("8766", text: $portDraft)
            .keyboardType(.numberPad)
            .multilineTextAlignment(.trailing)
            .frame(width: 90)
            .disabled(mcp.isRunning)
            .onSubmit { commitPort() }
        }
      } header: {
        Text("网络监听")
      } footer: {
        if mcp.bindScope == .lan {
          Text("局域网模式使用 HTTP + 访问令牌鉴权。请仅在可信私人 Wi-Fi 或 WireGuard 加密内网下开启，切勿在公共 Wi-Fi 使用。")
        } else {
          Text("默认仅监听本机环回 127.0.0.1，如需电脑端连接可切换为局域网并建议配合加密内网使用。修改监听配置前请先停止服务。")
        }
      }

      if mcp.bindScope == .lan && !mcp.detectedAddresses.isEmpty {
        Section("可用地址") {
          ForEach(mcp.detectedAddresses, id: \.ip) { item in
            let url = "http://\(item.ip):\(mcp.activePort > 0 ? Int(mcp.activePort) : mcp.configuredPort)/mcp"
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(item.label)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                Text(url)
                  .font(.footnote.monospaced())
                  .textSelection(.enabled)
              }
              Spacer()
              Button(copiedTag == item.ip ? "已复制" : "复制") {
                copyText(url, tag: item.ip)
              }
              .buttonStyle(.borderless)
              .font(.subheadline.weight(.medium))
              .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            }
          }
        }
      }

      Section {
        VStack(alignment: .leading, spacing: 8) {
          Text(revealToken ? mcp.bearerToken : String(repeating: "•", count: 24))
            .font(.footnote.monospaced())
            .foregroundStyle(.primary)
            .textSelection(.enabled)

          HStack(spacing: 16) {
            Button(revealToken ? "隐藏令牌" : "显示令牌") {
              revealToken.toggle()
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
            .frame(minHeight: 44)

            Button(copiedTag == "token" ? "已复制（2 分钟后失效）" : "复制令牌") {
              copyText(mcp.bearerToken, tag: "token", sensitive: true)
            }
            .buttonStyle(.borderless)
            .font(.subheadline.weight(.medium))
            .frame(minHeight: 44)
          }
        }
        .padding(.vertical, 2)

        Button("重置访问令牌", role: .destructive) {
          showResetConfirm = true
        }
        .confirmationDialog(
          "确定要重置访问令牌吗？",
          isPresented: $showResetConfirm,
          titleVisibility: .visible
        ) {
          Button("立即重置", role: .destructive) {
            Haptics.warning()
            mcp.regenerateToken()
          }
          Button("取消", role: .cancel) {}
        } message: {
          Text("重置后所有已连接的外部 MCP 客户端都需要更新为新令牌；正在进行中的旧连接将被立即中断。")
        }
      } header: {
        Text("访问令牌（Authorization: Bearer）")
      } footer: {
        Text("复制的令牌仅保留在本机剪贴板并在 2 分钟后自动清除，不会通过通用剪贴板同步。")
      }
    }
    .listStyle(.insetGrouped)
    .navigationTitle("连接设置")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      portDraft = String(mcp.configuredPort)
      mcp.refreshNetworkAddresses()
    }
    .onChange(of: portDraft) { _, newValue in
      if let parsed = Int(newValue), (1024...65535).contains(parsed) {
        mcp.configuredPort = parsed
      }
    }
  }

  private func commitPort() {
    if let parsed = Int(portDraft), (1024...65535).contains(parsed) {
      mcp.configuredPort = parsed
    } else {
      portDraft = String(mcp.configuredPort)
    }
  }
}
