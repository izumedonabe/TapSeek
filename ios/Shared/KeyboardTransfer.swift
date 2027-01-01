import Foundation

/// Ephemeral ack written by TapSeek Keyboard into the shared App Group container so cross-process
/// handshakes work reliably across all third-party iOS apps (even when DevicesApp hides remote
/// keyboard extension AX subtrees). Requires `RequestsOpenAccess = true`; never touches network
/// or system pasteboard.
struct KeyboardAck: Codable, Equatable, Sendable {
  enum Phase: String, Codable, Sendable {
    case alive
    case ready
    case sent
  }

  let phase: Phase
  let requestID: UUID?
  let documentID: String
  let timestamp: Date
  let hasFullAccess: Bool
  let keyboardVisible: Bool?

  init(
    phase: Phase,
    requestID: UUID?,
    documentID: String,
    timestamp: Date,
    hasFullAccess: Bool,
    keyboardVisible: Bool = true
  ) {
    self.phase = phase
    self.requestID = requestID
    self.documentID = documentID
    self.timestamp = timestamp
    self.hasFullAccess = hasFullAccess
    self.keyboardVisible = keyboardVisible
  }

  static let aliveWindow: TimeInterval = 2.5

  var isFreshAlive: Bool {
    (keyboardVisible ?? true) && hasFullAccess && (-timestamp.timeIntervalSinceNow) >= -1.0
      && (-timestamp.timeIntervalSinceNow) <= Self.aliveWindow
  }

  static var location: URL? {
    #if !IUA_KEYBOARD_EXTENSION
    guard KeyboardTransfer.bundled else { return nil }
    #endif
    return KeyboardTransfer.resolvedContainerURL?.appendingPathComponent("keyboard-ack.json")
  }

  static func read() -> Self? {
    guard let location, let data = try? Data(contentsOf: location),
      let ack = try? JSONDecoder().decode(Self.self, from: data)
    else { return nil }
    return ack
  }

  static func write(_ ack: Self) {
    guard let location, let data = try? JSONEncoder().encode(ack) else { return }
    try? data.write(to: location, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  static func clear() {
    guard let location else { return }
    try? FileManager.default.removeItem(at: location)
  }
}

/// Persistent lightweight verification marker written by TapSeek Keyboard when it runs with
/// `hasFullAccess == true` and successfully accesses the shared App Group container. Used by
/// Settings UI to verify Full Access + shared container alignment even when the keyboard is hidden.
struct KeyboardCapabilityStatus: Codable, Equatable, Sendable {
  let hasFullAccess: Bool
  let verifiedAt: Date
  let extensionBundleID: String
  let appGroupID: String

  static var location: URL? {
    #if !IUA_KEYBOARD_EXTENSION
    guard KeyboardTransfer.bundled else { return nil }
    #endif
    return KeyboardTransfer.resolvedContainerURL?.appendingPathComponent("keyboard-status.json")
  }

  static func read() -> Self? {
    guard let location, let data = try? Data(contentsOf: location),
      let status = try? JSONDecoder().decode(Self.self, from: data)
    else { return nil }
    return status
  }

  static func write(_ status: Self) {
    guard let location, let data = try? JSONEncoder().encode(status) else { return }
    try? data.write(to: location, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  static func clear() {
    guard let location else { return }
    try? FileManager.default.removeItem(at: location)
  }
}

/// Request written by the host app; acknowledged via `KeyboardAck` (App Group) and AX label.
struct KeyboardTransfer: Codable, Equatable, Sendable {
  static let legacyGroup = "group.site.izumedonabe.IUA.dev.shared"
  static let preference = "iua.useKeyboardExtension"
  static let lifetime: TimeInterval = 12
  let id: UUID
  let issued: Date
  let text: String?

  init(id: UUID = UUID(), issued: Date = Date(), text: String? = nil) {
    self.id = id
    self.issued = issued
    self.text = text
  }

  var ready: String { "iua.keyboard.ready." + id.uuidString }
  var sent: String { "iua.keyboard.sent." + id.uuidString }
  var isCurrent: Bool { (0..<Self.lifetime).contains(-issued.timeIntervalSinceNow) }

  /// Reads `com.apple.security.application-groups` directly from the signed `embedded.mobileprovision`
  /// bundled inside the current host app or keyboard extension so SideStore / AltStore / Sideloadly / Xcode
  /// rewritten App Groups are resolved verbatim without guessing naming rules.
  private static func provisionedAppGroups() -> [String] {
    guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
      let raw = try? Data(contentsOf: url),
      let start = raw.range(of: Data("<plist".utf8))?.lowerBound,
      let end = raw.range(of: Data("</plist>".utf8), in: start..<raw.endIndex)?.upperBound
    else { return [] }
    let xmlSlice = raw[start..<end]
    guard let plist = try? PropertyListSerialization.propertyList(from: xmlSlice, format: nil) as? [String: Any],
      let entitlements = plist["Entitlements"] as? [String: Any],
      let groups = entitlements["com.apple.security.application-groups"] as? [String]
    else { return [] }
    let concrete = groups
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && !$0.contains("*") }
    // Strictly prefer `.shared` groups first so host and extension never split between new `.shared`
    // and legacy `.keyboard` groups when both exist on a device.
    return concrete.sorted { a, b in
      let aShared = a.lowercased().contains(".shared")
      let bShared = b.lowercased().contains(".shared")
      if aShared != bShared { return aShared && !bShared }
      return a < b
    }
  }

  /// Dynamically derives App Group candidates from:
  /// 1. Actual Apple-signed `embedded.mobileprovision` entitlements (exact match for all sideloaders)
  /// 2. `ALTAppGroups` in Info.plist (SideStore / AltStore)
  /// 3. Host Bundle ID patterns (including SideStore `<base>.<TEAMID>` -> `group.<base>.keyboard.<TEAMID>`)
  /// 4. Legacy Xcode App Group ID
  static var candidateGroups: [String] {
    var candidates: [String] = []
    func appendUnique(_ id: String) {
      let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty, !candidates.contains(trimmed) {
        candidates.append(trimmed)
      }
    }

    for groupID in provisionedAppGroups() {
      appendUnique(groupID)
    }
    if let altGroups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
      for groupID in altGroups {
        appendUnique(groupID)
      }
    }
    if let rawBid = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawBid.isEmpty
    {
      let hostBid: String
      if rawBid.hasSuffix(".Keyboard") {
        hostBid = String(rawBid.dropLast(".Keyboard".count))
      } else {
        hostBid = rawBid
      }
      // SideStore / AltStore appends `.<TEAMID>` after `.shared` (e.g. group.site.izumedonabe.IUA.dev.shared.TEAMID1234)
      let parts = hostBid.split(separator: ".")
      if parts.count >= 2, let teamSuffix = parts.last, teamSuffix.count == 10 {
        let baseBid = parts.dropLast().joined(separator: ".")
        appendUnique("group.\(baseBid).shared.\(teamSuffix)")
        appendUnique("group.\(baseBid).\(teamSuffix)")
        appendUnique("group.\(baseBid).keyboard.\(teamSuffix)")
      }
      appendUnique("group.\(hostBid).shared")
      appendUnique("group.\(hostBid)")
      appendUnique("group.\(hostBid).keyboard")
    }
    appendUnique(legacyGroup)
    appendUnique("group.site.izumedonabe.IUA.dev.keyboard")
    return candidates
  }

  /// Resolves a single unambiguous shared App Group identifier & container URL.
  /// Prefers `.shared` groups strictly and fails closed if multiple distinct `.shared` groups are
  /// simultaneously accessible (preventing host/extension split-brain).
  private static func resolveGroup() -> (id: String, url: URL)? {
    let candidates = candidateGroups
    let sharedMatches: [(String, URL)] = candidates
      .filter { $0.lowercased().contains(".shared") }
      .compactMap { id in
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id).map { (id, $0) }
      }
    if sharedMatches.count == 1 { return sharedMatches[0] }
    if sharedMatches.count > 1 { return nil }

    for groupID in candidates where !groupID.lowercased().contains(".shared") {
      if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
        return (groupID, url)
      }
    }
    return nil
  }

  static var resolvedGroupIdentifier: String? {
    resolveGroup()?.id
  }

  static var resolvedContainerURL: URL? {
    resolveGroup()?.url
  }

  #if !IUA_KEYBOARD_EXTENSION
  enum FullAccessState: Equatable, Sendable {
    /// Keyboard is actively displaying right now and wrote a fresh `alive`/`ready`/`sent` ack.
    case liveVerified
    /// Keyboard previously wrote a matching capability record within TTL; user should re-verify if revoked.
    case previouslyVerified(Date)
    /// Never verified or stale/mismatched.
    case unverified

    var isVerified: Bool {
      switch self {
      case .liveVerified, .previouslyVerified: true
      case .unverified: false
      }
    }
  }

  static let capabilityStatusTTL: TimeInterval = 24 * 60 * 60

  /// Distinguishes live active verification from recent cached verification, validating
  /// `extensionBundleID`, `appGroupID`, and `verifiedAt` freshness.
  static func fullAccessState() -> FullAccessState {
    if KeyboardAck.read()?.isFreshAlive == true {
      return .liveVerified
    }
    guard let status = KeyboardCapabilityStatus.read(), status.hasFullAccess else {
      return .unverified
    }
    let age = -status.verifiedAt.timeIntervalSinceNow
    guard age >= -60, age <= capabilityStatusTTL else {
      return .unverified
    }
    if let expectedExtBid = extensionBundleIdentifier?.lowercased(), !expectedExtBid.isEmpty,
      !status.extensionBundleID.isEmpty,
      status.extensionBundleID.lowercased() != expectedExtBid
    {
      return .unverified
    }
    if let currentGroup = resolvedGroupIdentifier, !status.appGroupID.isEmpty,
      status.appGroupID != currentGroup
    {
      return .unverified
    }
    return .previouslyVerified(status.verifiedAt)
  }

  static func isFullAccessVerified() -> Bool {
    fullAccessState().isVerified
  }
  #endif

  #if !IUA_KEYBOARD_EXTENSION
  static let bundled = Bundle.main.builtInPlugInsURL.map {
    FileManager.default.fileExists(atPath: $0.appendingPathComponent("IUAKeyboard.appex").path)
  } ?? false

  static var extensionBundleIdentifier: String? {
    guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("IUAKeyboard.appex") else {
      return nil
    }
    return Bundle(url: url)?.bundleIdentifier
  }

  /// Returns `true` if TapSeek Keyboard appears in iOS active keyboards, `false` if iOS returned
  /// a keyboard list without it, or `nil` if the OS did not expose the global keyboard list.
  static func systemKeyboardStatus() -> Bool? {
    guard let extBid = extensionBundleIdentifier?.lowercased(), !extBid.isEmpty else { return false }
    guard let keyboards = UserDefaults.standard.array(forKey: "AppleKeyboards") as? [String],
      !keyboards.isEmpty
    else { return nil }
    return keyboards.contains { $0.lowercased() == extBid }
  }
  #endif

  static var location: URL? {
    #if !IUA_KEYBOARD_EXTENSION
    guard bundled else { return nil }
    #endif
    return resolvedContainerURL?.appendingPathComponent("keyboard-request.json")
  }

  static func read() -> Self? {
    guard let location, let data = try? Data(contentsOf: location),
      let message = try? JSONDecoder().decode(Self.self, from: data),
      message.isCurrent else { return nil }
    return message
  }
}

#if !IUA_KEYBOARD_EXTENSION
/// Exactly one outstanding request per host. Never queue or retry an insertion.
@MainActor
enum KeyboardSender {
  static private(set) var pending: KeyboardTransfer?
  /// Monotonically incremented whenever the user disables keyboard input or clears global state,
  /// invalidating any in-flight auto-switch or handshake transaction.
  static private(set) var generation: UInt64 = 0
  /// Whether the user opted into TapSeek Keyboard input (independent of App Group health, so missing
  /// App Group fails closed inside `prepare()` rather than silently falling back to pasteboard/HID).
  static var enabled: Bool {
    KeyboardTransfer.bundled && UserDefaults.standard.bool(forKey: KeyboardTransfer.preference)
  }
  static var isAvailable: Bool {
    KeyboardTransfer.bundled && KeyboardTransfer.location != nil
  }

  static func currentAck() -> KeyboardAck? {
    KeyboardAck.read()
  }

  static func isKeyboardAlive() -> Bool {
    KeyboardAck.read()?.isFreshAlive == true
  }

  static func invalidateTransactions() {
    generation &+= 1
  }

  static func clear(_ request: KeyboardTransfer? = nil) {
    if let request, request.id != pending?.id { return }
    if request == nil {
      generation &+= 1
    }
    pending = nil
    if let url = KeyboardTransfer.location, FileManager.default.fileExists(atPath: url.path) {
      do { try FileManager.default.removeItem(at: url) }
      catch { print("IUA_KEYBOARD cleanup_failed") }
    }
    if let ack = KeyboardAck.read() {
      if request == nil && (!ack.isFreshAlive || ack.phase != .alive) {
        KeyboardAck.clear()
      } else if ack.keyboardVisible == false {
        KeyboardAck.clear()
      }
    }
  }

  private static func publish(_ message: KeyboardTransfer) throws {
    guard let url = KeyboardTransfer.location else { throw DeviceIssue("未取得键盘共享容器。请检查 App Groups 签名。") }
    try JSONEncoder().encode(message).write(
      to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  static func prepare(expectedGeneration: UInt64? = nil, requireEnabled: Bool = false) throws -> KeyboardTransfer {
    if requireEnabled && !enabled {
      throw DeviceIssue("用户已关闭 TapSeek 键盘输入，已中止。")
    }
    if let expectedGeneration, expectedGeneration != generation {
      throw DeviceIssue("键盘输入事务已取消，已中止。")
    }
    guard pending == nil else { throw DeviceIssue("已有键盘输入请求，已停止发送。") }
    let request = KeyboardTransfer()
    try publish(request)
    pending = request
    Task {
      try? await Task.sleep(for: .seconds(KeyboardTransfer.lifetime))
      clear(request)
    }
    return request
  }

  static func commit(
    _ text: String,
    for request: KeyboardTransfer,
    expectedGeneration: UInt64? = nil,
    requireEnabled: Bool = false
  ) throws {
    if requireEnabled && !enabled {
      throw DeviceIssue("用户已关闭 TapSeek 键盘输入，未发送文本。")
    }
    if let expectedGeneration, expectedGeneration != generation {
      throw DeviceIssue("键盘输入事务已取消，未发送文本。")
    }
    guard pending == request, request.text == nil, request.isCurrent, !text.isEmpty,
      KeyboardTransfer.read() == request else { throw DeviceIssue("键盘请求已失效。未发送文本。") }
    let message = KeyboardTransfer(id: request.id, issued: request.issued, text: text)
    try publish(message)
    pending = message
  }
}
#endif
