import Foundation
import SQLite3

public enum HarnessToolPolicy: String, Codable, Sendable, CaseIterable, Identifiable {
  case confirmWrites
  case auto
  case readOnly

  public var id: String { rawValue }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = (try? container.decode(String.self)) ?? ""
    switch raw {
    case "confirmWrites": self = .confirmWrites
    case "auto": self = .auto
    case "readOnly": self = .readOnly
    default: self = .confirmWrites
    }
  }

  public var title: String {
    switch self {
    case .confirmWrites: "写入需确认"
    case .auto: "自动执行"
    case .readOnly: "仅只读"
    }
  }

  public var shortLabel: String {
    switch self {
    case .confirmWrites: "确认写入"
    case .auto: "自动"
    case .readOnly: "只读"
    }
  }

  public var detail: String {
    switch self {
    case .confirmWrites: "读取与查询自动放行；写入系统提醒、文件或敏感操作前需人工批准。"
    case .auto: "自动放行已启用的工具调用，不再逐次弹窗确认。"
    case .readOnly: "仅允许查询时间、课表、任务历史与会话计划，禁止写入操作。"
    }
  }
}

public enum HarnessReasoningEffort: String, Codable, Sendable, CaseIterable, Identifiable {
  case off
  case low
  case medium
  case high
  case xhigh
  case max

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .off: return "关闭"
    case .low: return "低（low）"
    case .medium: return "中（medium）"
    case .high: return "高（high）"
    case .xhigh: return "极高（xhigh）"
    case .max: return "最大（max）"
    }
  }

  public var shortLabel: String {
    switch self {
    case .off: return "关闭"
    case .low: return "低"
    case .medium: return "中"
    case .high: return "高"
    case .xhigh: return "极高"
    case .max: return "最大"
    }
  }

  public var isEnabled: Bool { self != .off }
}

public enum HarnessModelPreset: String, Codable, Sendable, CaseIterable, Identifiable {
  case reasoner = "deepseek-reasoner"
  case chat = "deepseek-chat"
  case flash = "deepseek-flash"

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .reasoner: "DeepSeek Reasoner"
    case .chat: "DeepSeek Chat"
    case .flash: "DeepSeek Flash"
    }
  }

  public var shortName: String {
    switch self {
    case .reasoner: "Reasoner"
    case .chat: "Chat"
    case .flash: "Flash"
    }
  }

  public var summary: String {
    switch self {
    case .reasoner: "长程推理与多步工具编排"
    case .chat: "均衡响应与通用对话"
    case .flash: "低延迟快速应答"
    }
  }

  public var defaultsThinkingOn: Bool {
    self == .reasoner
  }
}

public struct HarnessTokenUsage: Codable, Sendable, Equatable {
  public var inputTokens: Int
  public var outputTokens: Int
  public var totalTokens: Int?
  public var cacheReadTokens: Int?
  public var reasoningTokens: Int?

  public init(
    inputTokens: Int = 0,
    outputTokens: Int = 0,
    totalTokens: Int? = nil,
    cacheReadTokens: Int? = nil,
    reasoningTokens: Int? = nil
  ) {
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
    self.totalTokens = totalTokens
    self.cacheReadTokens = cacheReadTokens
    self.reasoningTokens = reasoningTokens
  }

  public var effectiveTotal: Int {
    totalTokens ?? (inputTokens + outputTokens + (cacheReadTokens ?? 0))
  }

  public var formattedShort: String {
    let total = effectiveTotal
    if total >= 1000 {
      return String(format: "%.1fk tok", Double(total) / 1000.0)
    }
    return "\(total) tok"
  }
}

public struct HarnessToolCall: Codable, Sendable, Identifiable, Equatable {
  public enum Status: String, Codable, Sendable {
    case running
    case awaitingApproval
    case succeeded
    case failed
    case denied
  }

  public let id: String
  public var name: String
  public var argumentsJSON: String
  public var status: Status
  public var output: String
  public var summary: String
  public var durationMs: Int?

  public init(
    id: String,
    name: String,
    argumentsJSON: String,
    status: Status = .running,
    output: String = "",
    summary: String = "",
    durationMs: Int? = nil
  ) {
    self.id = id
    self.name = name
    self.argumentsJSON = argumentsJSON
    self.status = status
    self.output = output
    self.summary = summary
    self.durationMs = durationMs
  }
}

public struct HarnessPlanItem: Codable, Sendable, Identifiable, Equatable {
  public enum Status: String, Codable, Sendable {
    case pending
    case inProgress
    case done
  }

  public var id: String
  public var title: String
  public var status: Status

  public init(id: String = UUID().uuidString, title: String, status: Status = .pending) {
    self.id = id
    self.title = title
    self.status = status
  }
}

public enum HarnessTurnSegment: Codable, Sendable, Identifiable, Equatable {
  case reasoning(id: String, text: String, durationMs: Int?)
  case text(id: String, text: String)
  case toolCall(id: String)

  public var id: String {
    switch self {
    case .reasoning(let id, _, _): id
    case .text(let id, _): id
    case .toolCall(let id): "tool-\(id)"
    }
  }
}

public struct HarnessTurn: Codable, Sendable, Identifiable, Equatable {
  public enum Role: String, Codable, Sendable {
    case user
    case assistant
  }

  public enum Status: String, Codable, Sendable {
    case streaming
    case completed
    case aborted
    case error
  }

  public let id: UUID
  public var role: Role
  public var isSteer: Bool
  public var createdAt: Date
  public var text: String
  public var reasoning: String
  public var reasoningDurationMs: Int?
  public var toolCalls: [HarnessToolCall]
  public var segments: [HarnessTurnSegment]
  public var usage: HarnessTokenUsage?
  public var stepCount: Int
  public var status: Status
  public var errorMessage: String?
  public var dshEndSeq: Int?

  private enum CodingKeys: String, CodingKey {
    case id, role, isSteer, createdAt, text, reasoning, reasoningDurationMs,
      toolCalls, segments, usage, stepCount, status, errorMessage, dshEndSeq
  }

  public init(
    id: UUID = UUID(),
    role: Role,
    isSteer: Bool = false,
    createdAt: Date = .now,
    text: String = "",
    reasoning: String = "",
    reasoningDurationMs: Int? = nil,
    toolCalls: [HarnessToolCall] = [],
    segments: [HarnessTurnSegment] = [],
    usage: HarnessTokenUsage? = nil,
    stepCount: Int = 0,
    status: Status = .completed,
    errorMessage: String? = nil,
    dshEndSeq: Int? = nil
  ) {
    self.id = id
    self.role = role
    self.isSteer = isSteer
    self.createdAt = createdAt
    self.text = text
    self.reasoning = reasoning
    self.reasoningDurationMs = reasoningDurationMs
    self.toolCalls = toolCalls
    self.segments = segments
    self.usage = usage
    self.stepCount = stepCount
    self.status = status
    self.errorMessage = errorMessage
    self.dshEndSeq = dshEndSeq
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    role = try c.decode(Role.self, forKey: .role)
    isSteer = try c.decodeIfPresent(Bool.self, forKey: .isSteer) ?? false
    createdAt = try c.decode(Date.self, forKey: .createdAt)
    text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning) ?? ""
    reasoningDurationMs = try c.decodeIfPresent(Int.self, forKey: .reasoningDurationMs)
    toolCalls = try c.decodeIfPresent([HarnessToolCall].self, forKey: .toolCalls) ?? []
    segments = try c.decodeIfPresent([HarnessTurnSegment].self, forKey: .segments) ?? []
    usage = try c.decodeIfPresent(HarnessTokenUsage.self, forKey: .usage)
    stepCount = try c.decodeIfPresent(Int.self, forKey: .stepCount) ?? 0
    status = try c.decodeIfPresent(Status.self, forKey: .status) ?? .completed
    errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
    dshEndSeq = try c.decodeIfPresent(Int.self, forKey: .dshEndSeq)
  }

  public mutating func appendReasoningDelta(_ delta: String) {
    guard !delta.isEmpty else { return }
    if case .reasoning(let id, let existing, let dur) = segments.last {
      segments[segments.count - 1] = .reasoning(id: id, text: existing + delta, durationMs: dur)
      reasoning += delta
    } else {
      segments.append(.reasoning(id: "r-\(segments.count)", text: delta, durationMs: nil))
      if !reasoning.isEmpty && !reasoning.hasSuffix("\n\n") {
        reasoning += "\n\n"
      }
      reasoning += delta
    }
  }

  public mutating func finishReasoning(durationMs: Int) {
    let clamped = max(0, durationMs)
    if let idx = segments.lastIndex(where: {
      if case .reasoning = $0 { return true }
      return false
    }), case .reasoning(let id, let segText, _) = segments[idx] {
      segments[idx] = .reasoning(id: id, text: segText, durationMs: clamped)
    }
    reasoningDurationMs = (reasoningDurationMs ?? 0) + clamped
  }

  public mutating func appendTextDelta(_ delta: String) {
    guard !delta.isEmpty else { return }
    if case .text(let id, let existing) = segments.last {
      segments[segments.count - 1] = .text(id: id, text: existing + delta)
      text += delta
    } else {
      segments.append(.text(id: "t-\(segments.count)", text: delta))
      if !text.isEmpty {
        let alreadySeparated = text.hasSuffix("\n\n") || delta.hasPrefix("\n\n")
        if !alreadySeparated {
          if text.hasSuffix("\n") || delta.hasPrefix("\n") {
            text += "\n"
          } else {
            text += "\n\n"
          }
        }
      }
      text += delta
    }
  }

  public mutating func recordToolCall(_ call: HarnessToolCall) {
    if !toolCalls.contains(where: { $0.id == call.id }) {
      toolCalls.append(call)
    }
    if !segments.contains(.toolCall(id: call.id)) {
      segments.append(.toolCall(id: call.id))
    }
  }

  public var displaySegments: [HarnessTurnSegment] {
    if !segments.isEmpty { return segments }
    var synthesized: [HarnessTurnSegment] = []
    if !reasoning.isEmpty {
      synthesized.append(.reasoning(id: "legacy-r", text: reasoning, durationMs: reasoningDurationMs))
    }
    for call in toolCalls {
      synthesized.append(.toolCall(id: call.id))
    }
    if !text.isEmpty {
      synthesized.append(.text(id: "legacy-t", text: text))
    }
    return synthesized
  }
}

public struct HarnessSessionRecord: Codable, Sendable, Identifiable, Equatable {
  public let id: String
  public var title: String
  public var createdAt: Date
  public var updatedAt: Date
  public var provider: String
  public var model: String
  public var thinkingEnabled: Bool
  public var reasoningEffort: HarnessReasoningEffort
  public var toolPolicy: HarnessToolPolicy
  public var permissionPreset: String?
  public var isPinned: Bool
  public var titleLockedByUser: Bool
  public var systemPrompt: String
  public var parentSessionId: String?
  public var forkedFromTitle: String?
  public var inheritedEventCount: Int
  public var planItems: [HarnessPlanItem]
  public var turns: [HarnessTurn]
  public var rawEventsJSON: String

  private enum CodingKeys: String, CodingKey {
    case id, title, createdAt, updatedAt, provider, model, thinkingEnabled, reasoningEffort,
      toolPolicy, permissionPreset, isPinned, titleLockedByUser, systemPrompt, parentSessionId,
      forkedFromTitle, inheritedEventCount, planItems, turns, rawEventsJSON
  }

  public init(
    id: String = UUID().uuidString.lowercased(),
    title: String = "新对话",
    createdAt: Date = .now,
    updatedAt: Date = .now,
    provider: String = "deepseek",
    model: String = "deepseek-flash",
    thinkingEnabled: Bool = true,
    reasoningEffort: HarnessReasoningEffort? = nil,
    toolPolicy: HarnessToolPolicy = .confirmWrites,
    permissionPreset: String? = nil,
    isPinned: Bool = false,
    titleLockedByUser: Bool = false,
    systemPrompt: String = HarnessSessionRecord.defaultSystemPrompt,
    parentSessionId: String? = nil,
    forkedFromTitle: String? = nil,
    inheritedEventCount: Int = 0,
    planItems: [HarnessPlanItem] = [],
    turns: [HarnessTurn] = [],
    rawEventsJSON: String = "[]"
  ) {
    self.id = id
    self.title = title
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.provider = provider
    self.model = model
    let resolvedEffort = reasoningEffort ?? (thinkingEnabled ? .high : .off)
    self.reasoningEffort = resolvedEffort
    self.thinkingEnabled = resolvedEffort.isEnabled
    self.toolPolicy = toolPolicy
    self.permissionPreset = permissionPreset
    self.isPinned = isPinned
    self.titleLockedByUser = titleLockedByUser
    self.systemPrompt = systemPrompt
    self.parentSessionId = parentSessionId
    self.forkedFromTitle = forkedFromTitle
    self.inheritedEventCount = inheritedEventCount
    self.planItems = planItems
    self.turns = turns
    self.rawEventsJSON = rawEventsJSON
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    title = try c.decode(String.self, forKey: .title)
    createdAt = try c.decode(Date.self, forKey: .createdAt)
    updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    provider = try c.decode(String.self, forKey: .provider)
    model = try c.decode(String.self, forKey: .model)
    let legacyThinking = (try? c.decode(Bool.self, forKey: .thinkingEnabled)) ?? true
    reasoningEffort =
      (try? c.decode(HarnessReasoningEffort.self, forKey: .reasoningEffort))
      ?? (legacyThinking ? .high : .off)
    thinkingEnabled = reasoningEffort.isEnabled
    toolPolicy = (try? c.decode(HarnessToolPolicy.self, forKey: .toolPolicy)) ?? .confirmWrites
    permissionPreset = try? c.decodeIfPresent(String.self, forKey: .permissionPreset)
    isPinned = (try? c.decodeIfPresent(Bool.self, forKey: .isPinned)) ?? false
    titleLockedByUser = (try? c.decodeIfPresent(Bool.self, forKey: .titleLockedByUser)) ?? false
    systemPrompt =
      (try? c.decode(String.self, forKey: .systemPrompt)) ?? Self.defaultSystemPrompt
    parentSessionId = try? c.decode(String.self, forKey: .parentSessionId)
    forkedFromTitle = try? c.decode(String.self, forKey: .forkedFromTitle)
    inheritedEventCount = (try? c.decode(Int.self, forKey: .inheritedEventCount)) ?? 0
    planItems = (try? c.decode([HarnessPlanItem].self, forKey: .planItems)) ?? []
    turns = (try? c.decode([HarnessTurn].self, forKey: .turns)) ?? []
    rawEventsJSON = (try? c.decode(String.self, forKey: .rawEventsJSON)) ?? "[]"
  }

  public static let defaultSystemPromptVersion = 3

  public static let defaultSystemPrompt =
    "你是运行在 iPhone 本地的自主 Agent —— TapSeek（基于 DeepSeek Harness）。执行多步任务时先用 workspace_plan 同步进度（实时展示在灵动岛 /goal 步进清单）。所有 iPhone 屏幕与 App 自动化统一通过 iua_run_code 执行异步 JS 脚本（内置持久 iua 对象、操作感知无障碍缓存与 inspect(...)），单次脚本预算为 16 步 / 30 秒：1) 打开不确定的 App 前先用 iua.listApps(filter) 查精确 bundleId，再用 iua.launchApp(target, {expectForeground}) 启动；2) 将“观察 → 判断 → 点击 → 断言”合并到单轮脚本，优先使用 iua.waitFor / iua.find / iua.exists / iua.click(target, {expect?, absent?, verifyChange?}) / iua.home()，不要在 catch 中吞错空转；3) 需要观察视觉布局或无障碍树不足时，在脚本内调用 inspect(await iua.getScreenshot())；4) 遇到转账、删除、发送消息等不可逆敏感操作时务必谨慎核对。回答简洁、准确、以实测结果为准。"

  private static let legacyDefaultPromptV2 =
    "你是运行在 iPhone 本地的自主 Agent —— IUA（基于 DeepSeek Harness）。执行多步任务时先用 workspace_plan 同步进度（实时展示在灵动岛 /goal 步进清单）。所有 iPhone 屏幕与 App 自动化统一通过 iua_run_code 执行异步 JS 脚本（内置持久 iua 对象、操作感知无障碍缓存与 inspect(...)），单次脚本预算为 16 步 / 30 秒：1) 打开不确定的 App 前先用 iua.listApps(filter) 查精确 bundleId，再用 iua.launchApp(target, {expectForeground}) 启动；2) 将“观察 → 判断 → 点击 → 断言”合并到单轮脚本，优先使用 iua.waitFor / iua.find / iua.exists / iua.click(target, {expect?, absent?, verifyChange?}) / iua.home()，不要在 catch 中吞错空转；3) 需要观察视觉布局或无障碍树不足时，在脚本内调用 inspect(await iua.getScreenshot())；4) 遇到转账、删除、发送消息等不可逆敏感操作时务必谨慎核对。回答简洁、准确、以实测结果为准。"

  private static let legacyDefaultPromptV1 =
    "你是运行在 iPhone 本地的自主 Agent —— IUA（基于 DeepSeek Harness）。执行多步任务时先用 workspace_plan 同步进度（实时展示在灵动岛 /goal 步进清单）。所有 iPhone 屏幕与 App 自动化统一通过 iua_run_code 执行异步 JS 脚本（内置持久 iua 对象、操作感知无障碍缓存与 inspect(...)），底层由原生 DevicesApp 深层无障碍快照提供精确坐标与单步 HID 触控：1) 把“打开 App → 等待元素 → 查找/判断 → 语义点击 → 观察变化”合并到单轮 iua_run_code 脚本完成，减少思考往返；2) 优先使用 iua.launchApp / iua.waitFor / iua.find / iua.exists / iua.click(target, {verifyChange}) / iua.getAccessibilityTree({filter, showDiff})，缓存会在变更操作后自动失效，不猜坐标且无视灵动岛遮挡；3) 需要查看视觉布局、图标状态或复杂画面时，在脚本内调用 inspect(await iua.getScreenshot()) 直接传回压缩视觉图；4) 遇到转账、删除、发送消息等不可逆敏感操作时务必谨慎核对。回答简洁、准确、以实测结果为准。"

  public static func isLegacyDefaultSystemPrompt(_ prompt: String) -> Bool {
    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return true }
    if trimmed == defaultSystemPrompt { return false }
    if trimmed == legacyDefaultPromptV2 || trimmed == legacyDefaultPromptV1 { return true }

    let hasBuiltinPrefix =
      trimmed.hasPrefix("你是运行在 iPhone") || trimmed.hasPrefix("你是运行在本地")
    guard hasBuiltinPrefix else { return false }

    let legacyMarkers = [
      "screen_ax_tree",
      "Vision OCR",
      "cua_run_code",
      "screen_run_actions",
      "受限日历范围",
    ]
    return legacyMarkers.contains { trimmed.contains($0) }
  }

  public var userTurnCount: Int {
    turns.filter { $0.role == .user }.count
  }

  public var totalTokens: Int {
    turns.compactMap(\.usage?.effectiveTotal).reduce(0, +)
  }

  public var lastMessagePreview: String {
    if let last = turns.last(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
      let cleaned = last.text.replacingOccurrences(of: "\n", with: " ")
      return String(cleaned.prefix(72))
    }
    return "空白会话"
  }
}

public actor HarnessStore {
  private let file: URL

  public init(_ file: URL) throws {
    self.file = file
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Self.withDB(file) { db in
      guard
        sqlite3_exec(
          db,
          """
          CREATE TABLE IF NOT EXISTS harness_sessions (
            id TEXT PRIMARY KEY,
            updated_at REAL NOT NULL,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            payload BLOB NOT NULL
          );
          CREATE INDEX IF NOT EXISTS idx_harness_sessions_updated ON harness_sessions(updated_at DESC);
          """, nil, nil, nil) == SQLITE_OK
      else { throw CoreError.store }
      // Safe schema migration for existing SQLite databases created before `is_pinned` existed.
      _ = sqlite3_exec(
        db,
        "ALTER TABLE harness_sessions ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0;",
        nil, nil, nil
      )
      _ = sqlite3_exec(
        db,
        "CREATE INDEX IF NOT EXISTS idx_harness_sessions_pinned_updated ON harness_sessions(is_pinned DESC, updated_at DESC);",
        nil, nil, nil
      )
    }
  }

  private static func withDB<T>(_ file: URL, _ action: (OpaquePointer) throws -> T) throws -> T {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    guard sqlite3_open(file.path, &handle) == SQLITE_OK, let handle else { throw CoreError.store }
    sqlite3_busy_timeout(handle, 2000)
    return try action(handle)
  }

  public func save(_ record: HarnessSessionRecord) throws {
    try Self.withDB(file) { db in
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      let sql =
        """
        INSERT INTO harness_sessions(id, updated_at, is_pinned, payload) VALUES(?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          updated_at = excluded.updated_at,
          is_pinned = excluded.is_pinned,
          payload = excluded.payload
        """
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw CoreError.store }
      let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      let data = try JSONEncoder().encode(record)
      guard sqlite3_bind_text(stmt, 1, record.id, -1, transient) == SQLITE_OK,
        sqlite3_bind_double(stmt, 2, record.updatedAt.timeIntervalSince1970) == SQLITE_OK,
        sqlite3_bind_int(stmt, 3, record.isPinned ? 1 : 0) == SQLITE_OK,
        data.withUnsafeBytes({
          sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32(data.count), transient)
        }) == SQLITE_OK,
        sqlite3_step(stmt) == SQLITE_DONE
      else { throw CoreError.store }
    }
  }

  public func load(id: String) throws -> HarnessSessionRecord? {
    try Self.withDB(file) { db in
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      guard sqlite3_prepare_v2(db, "SELECT payload FROM harness_sessions WHERE id = ?", -1, &stmt, nil)
        == SQLITE_OK
      else { throw CoreError.store }
      let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      guard sqlite3_bind_text(stmt, 1, id, -1, transient) == SQLITE_OK else { throw CoreError.store }
      let status = sqlite3_step(stmt)
      if status == SQLITE_DONE { return nil }
      guard status == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) else { throw CoreError.store }
      let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
      return try JSONDecoder().decode(HarnessSessionRecord.self, from: data)
    }
  }

  /// Returns ALL pinned sessions first (never dropped by `limit`), followed by up to `limit`
  /// unpinned sessions ordered by `updated_at DESC`.
  public func list(limit: Int = 60) throws -> [HarnessSessionRecord] {
    try Self.withDB(file) { db in
      var results: [HarnessSessionRecord] = []

      // 1. All pinned sessions (unbounded so old pinned sessions never disappear)
      do {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard
          sqlite3_prepare_v2(
            db,
            "SELECT payload FROM harness_sessions WHERE is_pinned = 1 ORDER BY updated_at DESC",
            -1, &stmt, nil) == SQLITE_OK
        else { throw CoreError.store }
        while true {
          let status = sqlite3_step(stmt)
          if status == SQLITE_DONE { break }
          guard status == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) else {
            throw CoreError.store
          }
          let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
          if let rec = try? JSONDecoder().decode(HarnessSessionRecord.self, from: data) {
            results.append(rec)
          }
        }
      }

      // 2. Paginated unpinned sessions
      do {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard
          sqlite3_prepare_v2(
            db,
            "SELECT payload FROM harness_sessions WHERE is_pinned = 0 ORDER BY updated_at DESC LIMIT ?",
            -1, &stmt, nil) == SQLITE_OK
        else { throw CoreError.store }
        guard sqlite3_bind_int(stmt, 1, Int32(max(0, limit))) == SQLITE_OK else {
          throw CoreError.store
        }
        while true {
          let status = sqlite3_step(stmt)
          if status == SQLITE_DONE { break }
          guard status == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) else {
            throw CoreError.store
          }
          let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
          if let rec = try? JSONDecoder().decode(HarnessSessionRecord.self, from: data) {
            results.append(rec)
          }
        }
      }
      return results
    }
  }

  public func count() throws -> Int {
    try Self.withDB(file) { db in
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM harness_sessions", -1, &stmt, nil) == SQLITE_OK
      else { throw CoreError.store }
      guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
      return Int(sqlite3_column_int64(stmt, 0))
    }
  }

  /// Full-history search across ALL saved sessions (not capped by `list(limit:)`).
  public func search(query: String, limit: Int = 80) throws -> [HarnessSessionRecord] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return try list(limit: limit) }
    return try Self.withDB(file) { db in
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      guard
        sqlite3_prepare_v2(
          db,
          "SELECT payload FROM harness_sessions ORDER BY is_pinned DESC, updated_at DESC",
          -1, &stmt, nil) == SQLITE_OK
      else { throw CoreError.store }
      var matches: [HarnessSessionRecord] = []
      while matches.count < limit {
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { break }
        guard status == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) else {
          throw CoreError.store
        }
        let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
        guard let rec = try? JSONDecoder().decode(HarnessSessionRecord.self, from: data) else {
          continue
        }
        let hit =
          rec.title.localizedCaseInsensitiveContains(q)
          || rec.lastMessagePreview.localizedCaseInsensitiveContains(q)
          || rec.turns.contains { $0.text.localizedCaseInsensitiveContains(q) }
        if hit {
          matches.append(rec)
        }
      }
      return matches
    }
  }

  public func delete(id: String) throws {
    try Self.withDB(file) { db in
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      guard sqlite3_prepare_v2(db, "DELETE FROM harness_sessions WHERE id = ?", -1, &stmt, nil)
        == SQLITE_OK
      else { throw CoreError.store }
      let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      guard sqlite3_bind_text(stmt, 1, id, -1, transient) == SQLITE_OK,
        sqlite3_step(stmt) == SQLITE_DONE
      else { throw CoreError.store }
    }
  }

  public func deleteAll() throws {
    try Self.withDB(file) { db in
      guard sqlite3_exec(db, "DELETE FROM harness_sessions", nil, nil, nil) == SQLITE_OK else {
        throw CoreError.store
      }
    }
  }

  /// Renames a session and marks `titleLockedByUser = true` WITHOUT touching `updatedAt`.
  public func rename(id: String, title: String) throws {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, var existing = try load(id: id) else { return }
    existing.title = trimmed
    existing.titleLockedByUser = true
    try save(existing)
  }

  /// Toggles pin state WITHOUT touching `updatedAt`.
  public func setPinned(id: String, isPinned: Bool) throws {
    guard var existing = try load(id: id) else { return }
    existing.isPinned = isPinned
    try save(existing)
  }
}
