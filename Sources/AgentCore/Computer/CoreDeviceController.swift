import Foundation

/// Normalized OCR text observation from on-device Vision or remote inspection.
public struct ScreenOCRBox: Codable, Sendable, Equatable {
  public let text: String
  /// Normalized horizontal center in [0, 1] from left.
  public let cx: Double
  /// Normalized vertical center in [0, 1] from top.
  public let cy: Double

  public init(text: String, cx: Double, cy: Double) {
    self.text = text
    self.cx = cx
    self.cy = cy
  }

  public var u16X: UInt16 {
    UInt16(max(0, min(65535, Int((cx * 65535.0).rounded()))))
  }

  public var u16Y: UInt16 {
    UInt16(max(0, min(65535, Int((cy * 65535.0).rounded()))))
  }
}

public struct ScreenFrame: Sendable, Equatable {
  public let png: Data
  public let width: Int
  public let height: Int

  public init(png: Data, width: Int, height: Int) {
    self.png = png
    self.width = width
    self.height = height
  }
}

public struct InstalledAppInfo: Codable, Sendable, Equatable {
  public let name: String
  public let bundle_id: String
  public let first_party: Bool
  public let version: String?

  public init(name: String, bundle_id: String, first_party: Bool = false, version: String? = nil) {
    self.name = name
    self.bundle_id = bundle_id
    self.first_party = first_party
    self.version = version
  }
}

public struct AXElementFrame: Codable, Sendable, Equatable {
  public let x: Double
  public let y: Double
  public let w: Double
  public let h: Double

  public init(x: Double, y: Double, w: Double, h: Double) {
    self.x = x
    self.y = y
    self.w = w
    self.h = h
  }

  public var isNonZero: Bool {
    x.isFinite && y.isFinite && w.isFinite && h.isFinite && w > 0 && h > 0
  }

  public func overlapsScreen(rootW: Double, rootH: Double) -> Bool {
    isNonZero && (x + w) > 0 && x < rootW && (y + h) > 0 && y < rootH
  }

  public func normalizedCenter(rootW: Double, rootH: Double) -> (nx: Double, ny: Double)? {
    guard rootW > 0, rootH > 0, overlapsScreen(rootW: rootW, rootH: rootH) else { return nil }
    let nx = max(0.0, min(1.0, (x + w * 0.5) / rootW))
    let ny = max(0.0, min(1.0, (y + h * 0.5) / rootH))
    return (nx, ny)
  }
}

public struct AXTreeElement: Codable, Sendable, Equatable {
  public let index: Int
  public let role: String
  public let class_name: String?
  public let label: String
  public let value: String?
  public let caption: String
  public let identifier: String
  public let actions: [String]
  public let frame: AXElementFrame?
  public let visible: Bool?
  public let visible_known: Bool?

  public init(
    index: Int, role: String, class_name: String? = nil, label: String, value: String? = nil,
    caption: String = "", identifier: String = "", actions: [String] = [],
    frame: AXElementFrame? = nil, visible: Bool? = nil, visible_known: Bool? = nil
  ) {
    self.index = index
    self.role = role
    self.class_name = class_name
    self.label = label
    self.value = value
    self.caption = caption
    self.identifier = identifier
    self.actions = actions
    self.frame = frame
    self.visible = visible
    self.visible_known = visible_known
  }
}

public struct AXTreeSnapshot: Codable, Sendable, Equatable {
  public let source: String
  public let count: Int
  public let elapsed_ms: Int
  public let visuals_on: Bool
  public let text_tree: String
  public let elements: [AXTreeElement]
  public let app_pid: Int?
  public let app_bundle_id: String?
  public let app_name: String?
  public let devicesapp_error: String?
  public let root_w: Double?
  public let root_h: Double?
  public let root_frame_reliable: Bool?

  public init(
    source: String, count: Int, elapsed_ms: Int, visuals_on: Bool,
    text_tree: String, elements: [AXTreeElement],
    app_pid: Int? = nil, app_bundle_id: String? = nil, app_name: String? = nil,
    devicesapp_error: String? = nil, root_w: Double? = nil, root_h: Double? = nil,
    root_frame_reliable: Bool? = nil
  ) {
    self.source = source
    self.count = count
    self.elapsed_ms = elapsed_ms
    self.visuals_on = visuals_on
    self.text_tree = text_tree
    self.elements = elements
    self.app_pid = app_pid
    self.app_bundle_id = app_bundle_id
    self.app_name = app_name
    self.devicesapp_error = devicesapp_error
    self.root_w = root_w
    self.root_h = root_h
    self.root_frame_reliable = root_frame_reliable
  }

  public var isSelfApp: Bool {
    #if os(iOS)
      if let pid = app_pid, pid > 0, pid == Int(ProcessInfo.processInfo.processIdentifier) {
        return true
      }
    #endif
    if let bid = app_bundle_id?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty {
      let lower = bid.lowercased()
      if let ownBid = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        !ownBid.isEmpty,
        lower == ownBid
      {
        return true
      }
      if lower.hasPrefix("site.izumedonabe.iua")
        || lower.hasPrefix("site.izumedonabe.tapseek")
        || lower == "com.iua.app"
        || lower == "com.tapseek.app"
      {
        return true
      }
    }
    if let name = app_name?.trimmingCharacters(in: .whitespacesAndNewlines),
      name == "TapSeek" || name == "IUA"
    {
      return true
    }
    return false
  }
}

public struct AXFocusResult: Codable, Sendable, Equatable {
  public let focused: AXTreeElement?
  public let activated: AXTreeElement?
  public let visuals_on: Bool

  public init(focused: AXTreeElement? = nil, activated: AXTreeElement? = nil, visuals_on: Bool) {
    self.focused = focused
    self.activated = activated
    self.visuals_on = visuals_on
  }
}

/// Codex-style Accessibility Tree formatter supporting regex/substring `filter` and `diff_only`.
public enum AXTreeFormatter {
  private static func signature(_ line: String) -> String {
    guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return line }
    return String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
  }

  private static func foregroundPrefix(for snapshot: AXTreeSnapshot) -> String {
    var prefixLines: [String] = []
    if snapshot.isSelfApp {
      prefixLines.append(
        "[SELF_APP_FOREGROUND: TapSeek is currently in foreground — chat transcript text below is NOT a target app!]"
      )
    }
    let bid = snapshot.app_bundle_id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let name = snapshot.app_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let pid = snapshot.app_pid
    if !bid.isEmpty || !name.isEmpty || pid != nil {
      let bundlePart = bid.isEmpty ? "unknown" : bid
      var details: [String] = []
      if !name.isEmpty { details.append("\"\(name)\"") }
      if let pid { details.append("pid=\(pid)") }
      if details.isEmpty {
        prefixLines.append("ForegroundApp: \(bundlePart)")
      } else {
        prefixLines.append("ForegroundApp: \(bundlePart) (\(details.joined(separator: ", ")))")
      }
    }
    return prefixLines.isEmpty ? "" : prefixLines.joined(separator: "\n") + "\n"
  }

  public static func format(
    snapshot: AXTreeSnapshot,
    previousLines: [String]?,
    filter: String? = nil,
    diffOnly: Bool = false
  ) -> (formatted: String, nextLines: [String]) {
    let prefix = foregroundPrefix(for: snapshot)
    if let rawErr = snapshot.devicesapp_error?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawErr.isEmpty
    {
      return (
        "\(prefix)AX_DEVICESAPP_UNAVAILABLE (\(rawErr)): 高级无障碍快照（DevicesApp）暂时无法读取当前页面（可能是应用切换动画中或该界面不支持 DevicesApp）。若确认画面已稳定，可调用 iua.getAccessibilityTree({ legacyFallback: true }) 主动启用兼容扫描模式，或调用 inspect(await iua.getScreenshot()) 视觉观察。",
        []
      )
    }

    let rawLines = snapshot.text_tree
      .split(separator: "\n", omittingEmptySubsequences: true)
      .map(String.init)
    var lines = rawLines
    var modeNote = ""

    if diffOnly, let prev = previousLines {
      let prevSet = Set(prev.map(signature))
      let currSet = Set(lines.map(signature))
      let added = lines.filter { !prevSet.contains(signature($0)) }
      let removed = prev.filter { !currSet.contains(signature($0)) }
      if added.isEmpty && removed.isEmpty {
        return (
          "\(prefix)Native iOS Accessibility Tree (\(snapshot.count) elements, \(snapshot.elapsed_ms)ms, no UI changes since last snapshot)",
          rawLines
        )
      }
      var diffLines: [String] = []
      diffLines.append(contentsOf: added.map { "+ \($0)" })
      diffLines.append(contentsOf: removed.prefix(20).map { "- \($0)" })
      lines = diffLines
      modeNote = ", diff +\(added.count)/-\(removed.count)"
    }

    if let rawFilter = filter?.trimmingCharacters(in: .whitespacesAndNewlines), !rawFilter.isEmpty {
      if let regex = try? NSRegularExpression(pattern: rawFilter, options: [.caseInsensitive]) {
        lines = lines.filter { line in
          let range = NSRange(line.startIndex..<line.endIndex, in: line)
          return regex.firstMatch(in: line, options: [], range: range) != nil
        }
      } else {
        let lower = rawFilter.lowercased()
        lines = lines.filter { $0.lowercased().contains(lower) }
      }
      modeNote += ", matched \(lines.count)"
    }

    if snapshot.count == 0 {
      return (
        "\(prefix)AX_EMPTY: Native iOS Accessibility Tree returned 0 elements (\(snapshot.elapsed_ms)ms, source=\(snapshot.source)). Target app may be transitioning or custom-rendered; use screen_capture / iua.getScreenshot() instead of retrying empty filters.",
        []
      )
    }

    let header =
      "Native iOS Accessibility Tree (\(snapshot.count) elements, \(snapshot.elapsed_ms)ms\(modeNote), source=\(snapshot.source)):"
    let body = lines.isEmpty ? "(no matching elements for filter)" : lines.joined(separator: "\n")
    return ("\(prefix)\(header)\n\(body)", rawLines)
  }
}

/// Deterministic, fail-closed AX resolver for bounded automatic switching to TapSeek Keyboard.
public enum KeyboardSwitcherResolver {
  public struct NormalizedPoint: Equatable, Sendable {
    public let nx: Double
    public let ny: Double

    public init(nx: Double, ny: Double) {
      self.nx = nx
      self.ny = ny
    }

    public var u16X: UInt16 {
      UInt16(max(0, min(65535, Int((nx * 65535.0).rounded()))))
    }

    public var u16Y: UInt16 {
      UInt16(max(0, min(65535, Int((ny * 65535.0).rounded()))))
    }
  }

  public enum GlobePlan: Equatable, Sendable {
    /// Globe key's AX `value` already points directly to TapSeek Keyboard — one single tap switches to it.
    case tapDirectly(point: NormalizedPoint, value: String)
    /// Globe key is uniquely visible, but next MRU keyboard is not TapSeek — one long-press opens the switcher menu.
    case longPressForMenu(point: NormalizedPoint, value: String?)
    /// Cannot safely locate a unique Globe key.
    case unavailable(reason: String)
  }

  public enum MenuSelection: Equatable, Sendable {
    case tapMenuItem(point: NormalizedPoint, label: String)
    case unavailable(reason: String)
  }

  private static let globeLabels: Set<String> = [
    "下一个键盘",
    "下一個鍵盤",
    "next keyboard",
    "次のキーボード",
    "다음 키보드",
    "globe",
  ]

  public static func isGlobeKey(_ element: AXTreeElement) -> Bool {
    let roleLower = element.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard roleLower == "key" || roleLower == "button" else { return false }
    let labelLower = element.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if globeLabels.contains(labelLower) { return true }
    let captionLower = element.caption.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if globeLabels.contains(captionLower) { return true }
    let idLower = element.identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return idLower.contains("nextkeyboard") || idLower.contains("next_keyboard")
      || idLower == "globe" || idLower.contains("globekey")
  }

  public static func hasVisibleSecureTextField(in snapshot: AXTreeSnapshot) -> Bool {
    snapshot.elements.contains { el in
      el.visible != false
        && el.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "securetextfield"
    }
  }

  /// Returns `true` when the AX snapshot visibly displays an iOS system keyboard
  /// (e.g. `UIKeyboardLayoutStar` or >= 6 visible character keys in the lower half of the screen).
  public static func isSystemKeyboardVisible(in snapshot: AXTreeSnapshot) -> Bool {
    let rootW = snapshot.root_w
    let rootH = snapshot.root_h
    var visibleCharKeys = 0
    for el in snapshot.elements {
      guard el.visible != false else { continue }
      let labelLower = el.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let captionLower = el.caption.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let classLower = (el.class_name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if labelLower.contains("uikeyboardlayoutstar") || captionLower.contains("uikeyboardlayoutstar")
        || classLower.contains("uikeyboardlayoutstar") || classLower.contains("uikeyboardlayout")
      {
        return true
      }
      let roleLower = el.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if roleLower == "key", !isGlobeKey(el) {
        let idLower = el.identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if idLower == "dictation" || labelLower == "听写" || labelLower == "dictation" {
          continue
        }
        if let frame = el.frame, let w = rootW, let h = rootH, w > 0, h > 0,
          let center = frame.normalizedCenter(rootW: w, rootH: h)
        {
          if center.ny >= 0.55 { visibleCharKeys += 1 }
        } else {
          visibleCharKeys += 1
        }
        if visibleCharKeys >= 6 { return true }
      }
    }
    return false
  }

  /// Returns `true` when a third-party keyboard extension host (`RemoteViewBridge`) or TapSeek
  /// keyboard UI element (`iua.keyboard.*`) is visibly mounted in the AX snapshot.
  public static func isRemoteCustomKeyboardVisible(in snapshot: AXTreeSnapshot) -> Bool {
    snapshot.elements.contains { el in
      guard el.visible != false else { return false }
      let idLower = el.identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if idLower.hasPrefix("iua.keyboard.") { return true }
      let labelLower = el.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let captionLower = el.caption.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let classLower = (el.class_name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return labelLower.contains("remoteviewbridge") || captionLower.contains("remoteviewbridge")
        || classLower.contains("remoteviewbridge") || classLower.contains("_uiremoteview")
    }
  }

  private static func rolePriority(_ role: String) -> Int {
    switch role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "button", "key", "menuitem": return 3
    case "cell": return 2
    default: return 1
    }
  }

  private static func deduplicateSpatially<T>(
    _ items: [(point: NormalizedPoint, priority: Int, payload: T)],
    dxThreshold: Double,
    dyThreshold: Double
  ) -> [(point: NormalizedPoint, priority: Int, payload: T)] {
    var clusters: [(point: NormalizedPoint, priority: Int, payload: T)] = []
    for item in items {
      if let idx = clusters.firstIndex(where: {
        abs($0.point.nx - item.point.nx) <= dxThreshold
          && abs($0.point.ny - item.point.ny) <= dyThreshold
      }) {
        if item.priority > clusters[idx].priority {
          clusters[idx] = item
        }
      } else {
        clusters.append(item)
      }
    }
    return clusters
  }

  private static func isConfirmedVisible(_ element: AXTreeElement) -> Bool {
    element.visible == true && element.visible_known != false
  }

  /// Resolves the unique visible Globe key in a third-party app snapshot.
  public static func resolveGlobePlan(from snapshot: AXTreeSnapshot) -> GlobePlan {
    guard !snapshot.isSelfApp else {
      return .unavailable(reason: "当前前台为 TapSeek 自身，请先切回目标 App 并聚焦输入框。")
    }
    guard let bundle = snapshot.app_bundle_id?.trimmingCharacters(in: .whitespacesAndNewlines),
      !bundle.isEmpty
    else {
      return .unavailable(reason: "未能确认当前前台 App，已停止自动切换键盘。")
    }
    guard snapshot.root_frame_reliable != false,
      let rootW = snapshot.root_w, let rootH = snapshot.root_h, rootW > 0, rootH > 0
    else {
      return .unavailable(reason: "无障碍树缺少可信屏幕尺寸元数据，无法安全定位地球键。")
    }

    var candidates: [(point: NormalizedPoint, priority: Int, payload: AXTreeElement)] = []
    for el in snapshot.elements {
      guard isConfirmedVisible(el), isGlobeKey(el),
        let frame = el.frame,
        let center = frame.normalizedCenter(rootW: rootW, rootH: rootH),
        center.ny >= 0.72
      else { continue }
      candidates.append((NormalizedPoint(nx: center.nx, ny: center.ny), rolePriority(el.role), el))
    }

    let unique = deduplicateSpatially(candidates, dxThreshold: 0.035, dyThreshold: 0.025)
    guard unique.count == 1, let target = unique.first else {
      if unique.isEmpty {
        return .unavailable(reason: "当前屏幕未检测到键盘切换键（地球键），请先聚焦目标输入框。")
      }
      return .unavailable(reason: "检测到多个键盘切换键（\(unique.count) 个），为避免误触已停止切换。")
    }

    let value = target.payload.value?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let value, !value.isEmpty, value.lowercased().contains("tapseek") {
      return .tapDirectly(point: target.point, value: value)
    }
    return .longPressForMenu(point: target.point, value: value)
  }

  private static func matchesTapSeekMenuText(_ raw: String) -> Bool {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !text.isEmpty else { return false }
    if text.contains("tapseek keyboard") { return true }
    if text == "tapseek" { return true }
    if text.hasPrefix("tapseek —") || text.hasPrefix("tapseek -") || text.hasPrefix("tapseek—") {
      return true
    }
    return false
  }

  private static func isInteractiveSwitcherMenuCandidate(_ element: AXTreeElement) -> Bool {
    let roleLower = element.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard roleLower == "cell" || roleLower == "menuitem" || roleLower == "button" || roleLower == "key" else {
      return false
    }
    return true
  }

  private static func hasSwitcherMenuClass(_ element: AXTreeElement) -> Bool {
    guard let cls = element.class_name?.lowercased(), !cls.isEmpty else { return false }
    return cls.contains("inputswitcher") || cls.contains("keyboard") || cls.contains("menu")
      || cls.contains("popover")
  }

  /// Resolves the unique visible "TapSeek Keyboard" item in the long-press keyboard switcher menu.
  public static func resolveMenuItem(
    from snapshot: AXTreeSnapshot,
    expectedBundleID: String,
    expectedPID: Int?
  ) -> MenuSelection {
    guard !snapshot.isSelfApp else {
      return .unavailable(reason: "切换菜单期间前台切回 TapSeek，已中止。")
    }
    let bundle = snapshot.app_bundle_id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard bundle == expectedBundleID else {
      return .unavailable(reason: "切换菜单期间前台 App 发生变化，已中止。")
    }
    if let expectedPID, expectedPID > 0, let actualPID = snapshot.app_pid, actualPID > 0,
      actualPID != expectedPID
    {
      return .unavailable(reason: "切换菜单期间前台进程发生变化，已中止。")
    }
    guard snapshot.root_frame_reliable != false,
      let rootW = snapshot.root_w, let rootH = snapshot.root_h, rootW > 0, rootH > 0
    else {
      return .unavailable(reason: "无障碍树缺少可信屏幕尺寸元数据，无法定位键盘菜单项。")
    }

    // Confirm a keyboard switcher menu is actually present (either explicit UIInputSwitcher class
    // or >= 2 visible switcher cell/menuitem rows in the popover band).
    let hasExplicitSwitcherClass = snapshot.elements.contains { el in
      isConfirmedVisible(el) && hasSwitcherMenuClass(el)
    }
    let switcherBandMenuRows = snapshot.elements.filter { el in
      guard isConfirmedVisible(el), !isGlobeKey(el),
        let frame = el.frame, frame.h <= rootH * 0.16,
        let center = frame.normalizedCenter(rootW: rootW, rootH: rootH),
        center.ny >= 0.22 && center.ny <= 0.94
      else { return false }
      let roleLower = el.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return roleLower == "cell" || roleLower == "menuitem"
    }.count

    guard hasExplicitSwitcherClass || switcherBandMenuRows >= 2 else {
      return .unavailable(reason: "未检测到系统键盘切换菜单，为避免误点页面内容已停止切换。")
    }

    var candidates: [(point: NormalizedPoint, priority: Int, payload: String)] = []
    for el in snapshot.elements {
      guard isConfirmedVisible(el), !isGlobeKey(el), isInteractiveSwitcherMenuCandidate(el),
        let frame = el.frame,
        frame.h <= rootH * 0.16,
        let center = frame.normalizedCenter(rootW: rootW, rootH: rootH),
        center.ny >= 0.22 && center.ny <= 0.94
      else { continue }
      // If explicit UIInputSwitcher cells exist in this snapshot, only match those menu cells.
      if hasExplicitSwitcherClass && !hasSwitcherMenuClass(el) {
        let roleLower = el.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if roleLower != "cell" && roleLower != "menuitem" { continue }
      }
      let displayLabel = !el.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? el.label.trimmingCharacters(in: .whitespacesAndNewlines)
        : el.caption.trimmingCharacters(in: .whitespacesAndNewlines)
      if matchesTapSeekMenuText(el.label) || matchesTapSeekMenuText(el.caption) {
        candidates.append((NormalizedPoint(nx: center.nx, ny: center.ny), rolePriority(el.role), displayLabel))
      }
    }

    let unique = deduplicateSpatially(candidates, dxThreshold: 0.05, dyThreshold: 0.025)
    guard unique.count == 1, let target = unique.first else {
      if unique.isEmpty {
        let secureNote = hasVisibleSecureTextField(in: snapshot)
          ? "（若当前聚焦密码框，iOS 会禁止第三方键盘）"
          : ""
        return .unavailable(
          reason: "键盘切换菜单中未找到 TapSeek Keyboard\(secureNote)。请确认已在系统「设置 → 通用 → 键盘 → 键盘」中添加 TapSeek Keyboard 并开启「允许完全访问」。"
        )
      }
      return .unavailable(reason: "键盘菜单中匹配到多个 TapSeek 项（\(unique.count) 个），已停止点击。")
    }

    return .tapMenuItem(point: target.point, label: target.payload)
  }
}

/// Abstract transport-independent CoreDevice backend implemented by live Rust FFI
/// on physical iPhone builds or mock doubles in unit tests.
public protocol ScreenAutomationBackend: Sendable {
  var servicesCount: Int { get }
  func screenshot() async throws -> ScreenFrame
  func tap(x: UInt16, y: UInt16) async throws
  func tapBatch(points: [(x: UInt16, y: UInt16)], holdMs: UInt32, gapMs: UInt32) async throws -> Int
  func longPress(x: UInt16, y: UInt16, durationMs: UInt32) async throws
  func drag(x1: UInt16, y1: UInt16, x2: UInt16, y2: UInt16, steps: UInt32, delayMs: UInt32)
    async throws
  func typeText(_ text: String) async throws
  func pasteText(_ text: String) async throws
  func clearFocusedText() async throws
  func pressKey(usage: UInt64) async throws
  func goHome() async throws
  func launchApp(bundleID: String) async throws
  func listApps() async throws -> [InstalledAppInfo]
  func axTree(maxElements: Int, showVisuals: Bool, legacyFallback: Bool) async throws
    -> AXTreeSnapshot
  func axFocus(index: Int?, query: String?, showVisuals: Bool) async throws -> AXFocusResult
  func axActivate(index: Int?, query: String?) async throws -> AXFocusResult
  func axVisuals(enabled: Bool) async throws
  func releaseControl() async throws
  func close() async
}

public extension ScreenAutomationBackend {
  var servicesCount: Int { 0 }

  func tapBatch(points: [(x: UInt16, y: UInt16)], holdMs: UInt32 = 24, gapMs: UInt32 = 40)
    async throws -> Int
  {
    for (idx, pt) in points.enumerated() {
      try await tap(x: pt.x, y: pt.y)
      if idx + 1 < points.count {
        try await Task.sleep(for: .milliseconds(Int(gapMs)))
      }
    }
    return points.count
  }

  func pasteText(_ text: String) async throws {
    try await typeText(text)
  }

  func clearFocusedText() async throws { throw ComputerError.unsupported }

  func goHome() async throws {
    try await drag(x1: 32768, y1: 64800, x2: 32768, y2: 42000, steps: 8, delayMs: 10)
  }

  func listApps() async throws -> [InstalledAppInfo] {
    throw ComputerError.unsupported
  }

  func axTree(maxElements: Int = 60, showVisuals: Bool = false, legacyFallback: Bool = false)
    async throws -> AXTreeSnapshot
  {
    throw ComputerError.unsupported
  }

  func axTree(maxElements: Int, showVisuals: Bool) async throws -> AXTreeSnapshot {
    try await axTree(maxElements: maxElements, showVisuals: showVisuals, legacyFallback: false)
  }

  func axFocus(index: Int? = nil, query: String? = nil, showVisuals: Bool = true) async throws
    -> AXFocusResult
  {
    throw ComputerError.unsupported
  }

  func axActivate(index: Int? = nil, query: String? = nil) async throws -> AXFocusResult {
    throw ComputerError.unsupported
  }

  func axVisuals(enabled: Bool) async throws {
    throw ComputerError.unsupported
  }

  func releaseControl() async throws {}
}

/// Maps HID key names from OpenAI / Anthropic Computer Use schemas to USB HID Keyboard usages (page 0x07).
public enum HIDKeyMap {
  public static func usage(for keyName: String) -> UInt64? {
    if keyName == " " { return 0x2C }
    let lower = keyName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch lower {
    case "return", "enter": return 0x28
    case "esc", "escape": return 0x29
    case "backspace", "delete_backward": return 0x2A
    case "tab": return 0x2B
    case "space": return 0x2C
    case "delete", "del", "forward_delete": return 0x4C
    case "right", "arrowright": return 0x4F
    case "left", "arrowleft": return 0x50
    case "down", "arrowdown": return 0x51
    case "up", "arrowup": return 0x52
    case "home": return 0x4A
    case "end": return 0x4D
    case "pageup", "page_up": return 0x4B
    case "pagedown", "page_down": return 0x4E
    default:
      if lower.count == 1, let ch = lower.first {
        if ch >= "a" && ch <= "z" {
          return UInt64(0x04 + (ch.asciiValue! - Character("a").asciiValue!))
        }
        if ch >= "1" && ch <= "9" {
          return UInt64(0x1E + (ch.asciiValue! - Character("1").asciiValue!))
        }
        if ch == "0" { return 0x27 }
      }
      return nil
    }
  }
}

/// Product-layer `ComputerDriver` + `BatchPressDriver` bridging `ComputerSession`
/// (Anthropic Messages & OpenAI Responses) onto a persistent CoreDevice session.
@MainActor
public final class CoreDeviceComputerDriver: BatchPressDriver {
  public let display: Pixel
  public let disabledMembers: Set<String> = [
    "right_click", "middle_click", "triple_click", "cursor_position", "hold_key", "zoom",
  ]

  private let backend: any ScreenAutomationBackend
  private let hevcDecoder: HEVCFrameDecoder?
  private let onTouchEvent: (@MainActor (_ from: Pixel, _ to: Pixel?) -> Void)?

  public init(
    display: Pixel,
    backend: any ScreenAutomationBackend,
    hevcDecoder: HEVCFrameDecoder? = nil,
    onTouchEvent: (@MainActor (_ from: Pixel, _ to: Pixel?) -> Void)? = nil
  ) {
    self.display = display
    self.backend = backend
    self.hevcDecoder = hevcDecoder
    self.onTouchEvent = onTouchEvent
  }

  public func toU16(_ point: Pixel) -> (x: UInt16, y: UInt16) {
    let maxX = max(1, display.x - 1)
    let maxY = max(1, display.y - 1)
    let nx = Double(max(0, min(maxX, point.x))) / Double(maxX)
    let ny = Double(max(0, min(maxY, point.y))) / Double(maxY)
    return (
      UInt16(max(0, min(65535, Int((nx * 65535.0).rounded())))),
      UInt16(max(0, min(65535, Int((ny * 65535.0).rounded()))))
    )
  }

  public func perform(_ action: ComputerAction) async throws -> ComputerResult {
    switch action {
    case .screenshot:
      if let dec = hevcDecoder, dec.hasFreshFrame(maxAgeMs: 600),
        let fast = dec.latestFrame(asJPEG: false)
      {
        return .png(fast.png)
      }
      let frame = try await backend.screenshot()
      return .png(frame.png)

    case .click(let button, let point, let count, let keys):
      guard button == .left, keys.isEmpty, let point else {
        throw ComputerError.unsupported
      }
      let coords = toU16(point)
      onTouchEvent?(point, nil)
      for i in 0..<max(1, count) {
        try await backend.tap(x: coords.x, y: coords.y)
        if i + 1 < count {
          try await Task.sleep(for: .milliseconds(60))
        }
      }
      return .ok

    case .drag(let path, let keys):
      guard keys.isEmpty, let start = path.first, let end = path.last, path.count >= 2 else {
        throw ComputerError.invalidInput
      }
      let s = toU16(start)
      let e = toU16(end)
      onTouchEvent?(start, end)
      try await backend.drag(x1: s.x, y1: s.y, x2: e.x, y2: e.y, steps: 12, delayMs: 12)
      return .ok

    case .scroll(let scroll, let point, let keys):
      guard keys.isEmpty, let origin = point else { throw ComputerError.coordinateRequired }
      let dx: Int
      let dy: Int
      switch scroll {
      case .pixels(let x, let y):
        dx = x
        dy = y
      case .wheel(let dir, let amount):
        let step = max(1, amount) * 120
        switch dir {
        case .up: (dx, dy) = (0, -step)
        case .down: (dx, dy) = (0, step)
        case .left: (dx, dy) = (-step, 0)
        case .right: (dx, dy) = (step, 0)
        }
      }
      // Scroll gesture drags the screen in the opposite direction of the viewport movement.
      let target = Pixel(
        max(0, min(display.x - 1, origin.x - dx)),
        max(0, min(display.y - 1, origin.y - dy))
      )
      let s = toU16(origin)
      let e = toU16(target)
      onTouchEvent?(origin, target)
      try await backend.drag(x1: s.x, y1: s.y, x2: e.x, y2: e.y, steps: 10, delayMs: 12)
      return .ok

    case .type(let text):
      try await backend.typeText(text)
      return .ok

    case .key(let chord, let count):
      guard let first = chord.first, chord.count == 1, let usage = HIDKeyMap.usage(for: first)
      else { throw ComputerError.unsupported }
      for _ in 0..<max(1, count) {
        try await backend.pressKey(usage: usage)
      }
      return .ok

    case .wait(let seconds):
      let ms = max(10, min(5000, Int((seconds * 1000.0).rounded())))
      try await Task.sleep(for: .milliseconds(ms))
      return .ok

    case .move, .leftDown, .leftUp, .zoom, .cursor, .hold:
      throw ComputerError.unsupported
    }
  }

  public func press(at point: Pixel, seconds: Double, dragTo end: Pixel?) async throws {
    let s = toU16(point)
    onTouchEvent?(point, end)
    if let end {
      let e = toU16(end)
      if seconds > 0.05 {
        try await backend.longPress(
          x: s.x, y: s.y, durationMs: UInt32(min(5000, Int((seconds * 1000.0).rounded()))))
      }
      try await backend.drag(x1: s.x, y1: s.y, x2: e.x, y2: e.y, steps: 12, delayMs: 14)
    } else if seconds > 0.05 {
      try await backend.longPress(
        x: s.x, y: s.y, durationMs: UInt32(min(5000, Int((seconds * 1000.0).rounded()))))
    } else {
      try await backend.tap(x: s.x, y: s.y)
    }
  }
}
