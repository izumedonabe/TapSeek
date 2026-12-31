import Foundation

/// Native Apple on-device data sources that can be selectively exposed to the embedded Agent
/// and/or the standalone TapSeek MCP Server. Intentionally excludes clipboard (avoids paste prompts)
/// and paid-only entitlements (HealthKit / HomeKit) to stay 100% Personal Team compatible.
public enum AppleDataSourceKind: String, CaseIterable, Identifiable, Codable, Sendable {
  case calendar
  case reminders
  case contacts
  case photos
  case location
  case motion
  case deviceStatus
  case notifications

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .calendar: "日历"
    case .reminders: "提醒事项"
    case .contacts: "通讯录"
    case .photos: "相册"
    case .location: "定位与地理"
    case .motion: "步数与运动"
    case .deviceStatus: "设备状态"
    case .notifications: "本地通知"
    }
  }

  public var subtitle: String {
    switch self {
    case .calendar: "查询日程，或按授权创建与删除事件"
    case .reminders: "查看待办清单，或按授权新建与勾选完成"
    case .contacts: "搜索联系人电话与邮箱，或按授权新建联系人"
    case .photos: "检索最近照片/截图，按需压缩传图分析（仅读取）"
    case .location: "单次获取当前城市、街道与经纬度（仅使用期间）"
    case .motion: "通过运动协处理器查询今日及近 7 天步数与距离"
    case .deviceStatus: "电量、充电状态、剩余存储与系统信息（零弹窗）"
    case .notifications: "允许 Agent 或外部 MCP 主动推送定时本地通知"
    }
  }

  public var systemImage: String {
    switch self {
    case .calendar: "calendar"
    case .reminders: "checklist"
    case .contacts: "person.crop.circle"
    case .photos: "photo.on.rectangle.angled"
    case .location: "location.fill"
    case .motion: "figure.walk"
    case .deviceStatus: "iphone.gen3"
    case .notifications: "bell.badge.fill"
    }
  }

  /// Whether this source supports switching between read-only and read-write access.
  public var supportsWriteToggle: Bool {
    switch self {
    case .calendar, .reminders, .contacts: true
    case .photos, .location, .motion, .deviceStatus, .notifications: false
    }
  }
}

public enum AppleDataSourceAccess: String, CaseIterable, Identifiable, Codable, Sendable {
  case readOnly = "read_only"
  case readWrite = "read_write"

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .readOnly: "仅读取"
    case .readWrite: "允许读写"
    }
  }
}

public struct AppleDataSourceConfig: Codable, Equatable, Sendable {
  public var enabled: Bool
  public var access: AppleDataSourceAccess

  public init(enabled: Bool = false, access: AppleDataSourceAccess = .readOnly) {
    self.enabled = enabled
    self.access = access
  }
}

/// User-controlled exposure matrix shared by both the embedded DSH Agent and the standalone MCP Server.
/// Defaults to all sources disabled (fail-closed privacy).
public struct AppleDataSourcePolicy: Codable, Equatable, Sendable {
  public var configs: [String: AppleDataSourceConfig]

  public init(configs: [String: AppleDataSourceConfig] = [:]) {
    self.configs = configs
  }

  public func config(for kind: AppleDataSourceKind) -> AppleDataSourceConfig {
    configs[kind.rawValue] ?? AppleDataSourceConfig(enabled: false, access: .readOnly)
  }

  public mutating func setEnabled(_ enabled: Bool, for kind: AppleDataSourceKind) {
    var cur = config(for: kind)
    cur.enabled = enabled
    configs[kind.rawValue] = cur
  }

  public mutating func setAccess(_ access: AppleDataSourceAccess, for kind: AppleDataSourceKind) {
    var cur = config(for: kind)
    cur.access = kind.supportsWriteToggle ? access : .readOnly
    configs[kind.rawValue] = cur
  }

  public func isEnabled(_ kind: AppleDataSourceKind) -> Bool {
    config(for: kind).enabled
  }

  public func allowsWrite(_ kind: AppleDataSourceKind) -> Bool {
    let cfg = config(for: kind)
    guard cfg.enabled else { return false }
    if kind == .notifications { return true }
    return kind.supportsWriteToggle && cfg.access == .readWrite
  }

  public var enabledKinds: [AppleDataSourceKind] {
    AppleDataSourceKind.allCases.filter { isEnabled($0) }
  }
}

public enum AppleDataSourceCatalog {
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

  private static let ro = PhoneMCPToolAnnotations(
    readOnlyHint: true, destructiveHint: false, openWorldHint: false
  )
  private static let rw = PhoneMCPToolAnnotations(
    readOnlyHint: false, destructiveHint: true, openWorldHint: false
  )

  /// Returns the exact set of Apple data-source MCP tool definitions permitted by `policy`.
  public static func mcpTools(for policy: AppleDataSourcePolicy) -> [PhoneMCPToolDefinition] {
    var out: [PhoneMCPToolDefinition] = []

    if policy.isEnabled(.calendar) {
      out.append(PhoneMCPToolDefinition(
        name: "apple_calendar_list",
        description: "List iOS Calendar events in a date range (default: today through +7 days). Read-only EventKit query.",
        inputSchema: schema(properties: [
          "start_date": ["type": "string", "description": "Start date YYYY-MM-DD (inclusive, default today)."],
          "end_date": ["type": "string", "description": "End date YYYY-MM-DD (inclusive, default +7 days)."],
          "calendar_name": ["type": "string", "description": "Optional calendar name filter."],
        ]),
        annotations: ro
      ))
      if policy.allowsWrite(.calendar) {
        out.append(PhoneMCPToolDefinition(
          name: "apple_calendar_create",
          description: "Create a new event in iOS Calendar.",
          inputSchema: schema(
            properties: [
              "title": ["type": "string", "description": "Event title."],
              "start_iso": ["type": "string", "description": "Start timestamp in ISO-8601 (e.g. 2026-12-31T14:00:00+08:00)."],
              "end_iso": ["type": "string", "description": "End timestamp in ISO-8601 (default: start + 1 hour)."],
              "location": ["type": "string", "description": "Optional location string."],
              "notes": ["type": "string", "description": "Optional notes."],
              "calendar_name": ["type": "string", "description": "Optional target calendar title (defaults to system default calendar)."],
              "all_day": ["type": "boolean", "description": "Whether this is an all-day event (default false)."],
            ],
            required: ["title", "start_iso"]
          ),
          annotations: rw
        ))
        out.append(PhoneMCPToolDefinition(
          name: "apple_calendar_delete",
          description: "Delete an iOS Calendar event by its event_id returned from apple_calendar_list.",
          inputSchema: schema(
            properties: [
              "event_id": ["type": "string", "description": "Event identifier from apple_calendar_list."],
            ],
            required: ["event_id"]
          ),
          annotations: rw
        ))
      }
    }

    if policy.isEnabled(.reminders) {
      out.append(PhoneMCPToolDefinition(
        name: "apple_reminders_list",
        description: "List reminders from iOS Reminders (defaults to incomplete reminders).",
        inputSchema: schema(properties: [
          "include_completed": ["type": "boolean", "description": "Include completed reminders (default false)."],
          "list_name": ["type": "string", "description": "Optional reminder list title filter."],
          "limit": ["type": "integer", "description": "Maximum reminders to return (default 50, range 1..150)."],
        ]),
        annotations: ro
      ))
      if policy.allowsWrite(.reminders) {
        out.append(PhoneMCPToolDefinition(
          name: "apple_reminders_create",
          description: "Create a new reminder in iOS Reminders.",
          inputSchema: schema(
            properties: [
              "title": ["type": "string", "description": "Reminder title."],
              "due_iso": ["type": "string", "description": "Optional due date/time in ISO-8601."],
              "notes": ["type": "string", "description": "Optional notes."],
              "list_name": ["type": "string", "description": "Optional reminder list title (defaults to system default list)."],
              "priority": ["type": "integer", "description": "Optional priority 0 (none), 1 (high), 5 (medium), 9 (low)."],
            ],
            required: ["title"]
          ),
          annotations: rw
        ))
        out.append(PhoneMCPToolDefinition(
          name: "apple_reminders_complete",
          description: "Mark an iOS reminder as completed or incomplete by reminder_id from apple_reminders_list.",
          inputSchema: schema(
            properties: [
              "reminder_id": ["type": "string", "description": "Reminder identifier from apple_reminders_list."],
              "completed": ["type": "boolean", "description": "Completion state (default true)."],
            ],
            required: ["reminder_id"]
          ),
          annotations: rw
        ))
      }
    }

    if policy.isEnabled(.contacts) {
      out.append(PhoneMCPToolDefinition(
        name: "apple_contacts_search",
        description: "Search iOS Contacts by name, phone number, email, or organization.",
        inputSchema: schema(
          properties: [
            "query": ["type": "string", "description": "Name, phone, email, or organization search term."],
            "limit": ["type": "integer", "description": "Maximum results (default 20, range 1..50)."],
          ],
          required: ["query"]
        ),
        annotations: ro
      ))
      if policy.allowsWrite(.contacts) {
        out.append(PhoneMCPToolDefinition(
          name: "apple_contacts_create",
          description: "Create a new contact in iOS Contacts.",
          inputSchema: schema(
            properties: [
              "given_name": ["type": "string", "description": "First/given name."],
              "family_name": ["type": "string", "description": "Last/family name."],
              "phone": ["type": "string", "description": "Optional phone number."],
              "email": ["type": "string", "description": "Optional email address."],
              "organization": ["type": "string", "description": "Optional company/organization."],
              "note": ["type": "string", "description": "Optional note."],
            ],
            required: ["given_name"]
          ),
          annotations: rw
        ))
      }
    }

    if policy.isEnabled(.photos) {
      out.append(PhoneMCPToolDefinition(
        name: "apple_photos_list",
        description: "List recent iOS Photo Library assets (metadata + asset_id). Filter by all, screenshots, or favorites.",
        inputSchema: schema(properties: [
          "filter": [
            "type": "string",
            "enum": ["all", "screenshots", "favorites"],
            "description": "Subset to list (default all).",
          ],
          "limit": ["type": "integer", "description": "Maximum items to return (default 15, range 1..50)."],
        ]),
        annotations: ro
      ))
      out.append(PhoneMCPToolDefinition(
        name: "apple_photos_read",
        description: "Load a specific photo or screenshot by asset_id from apple_photos_list as a compressed JPEG image.",
        inputSchema: schema(
          properties: [
            "asset_id": ["type": "string", "description": "PHAsset localIdentifier from apple_photos_list."],
            "max_dim": ["type": "integer", "description": "Maximum dimension in pixels (default 1024, range 256..2048)."],
            "quality": ["type": "integer", "description": "JPEG quality 30..95 (default 75)."],
          ],
          required: ["asset_id"]
        ),
        annotations: ro
      ))
    }

    if policy.isEnabled(.location) {
      out.append(PhoneMCPToolDefinition(
        name: "apple_location_current",
        description: "Request a single current iPhone GPS location and reverse-geocoded city/street address (When-In-Use permission).",
        inputSchema: schema(properties: [:]),
        annotations: ro
      ))
    }

    if policy.isEnabled(.motion) {
      out.append(PhoneMCPToolDefinition(
        name: "apple_motion_steps",
        description: "Query iPhone step count, walking distance, and floors climbed for today or the last N days via CoreMotion CMPedometer.",
        inputSchema: schema(properties: [
          "days": ["type": "integer", "description": "Number of days including today (default 1 = today only, range 1..7)."],
        ]),
        annotations: ro
      ))
    }

    if policy.isEnabled(.deviceStatus) {
      out.append(PhoneMCPToolDefinition(
        name: "apple_device_info",
        description: "Read iPhone battery level, charging state, low-power mode, available storage, iOS version, and timezone.",
        inputSchema: schema(properties: [:]),
        annotations: ro
      ))
    }

    if policy.isEnabled(.notifications) {
      out.append(PhoneMCPToolDefinition(
        name: "apple_notification_send",
        description: "Schedule a local iOS notification banner on the iPhone (immediately or after delay_seconds).",
        inputSchema: schema(
          properties: [
            "title": ["type": "string", "description": "Notification title."],
            "body": ["type": "string", "description": "Notification body text."],
            "delay_seconds": ["type": "integer", "description": "Delay in seconds before delivery (default 1, range 1..86400)."],
          ],
          required: ["title", "body"]
        ),
        annotations: rw
      ))
    }

    return out
  }

  /// Defense-in-depth authorization check before executing any `apple_*` tool.
  public static func isToolAllowed(_ name: String, policy: AppleDataSourcePolicy) -> Bool {
    mcpTools(for: policy).contains(where: { $0.name == name })
  }

  /// Whether the named `apple_*` tool mutates user data or delivers side-effect notifications.
  public static func isWriteTool(_ name: String) -> Bool {
    switch name {
    case "apple_calendar_create",
      "apple_calendar_delete",
      "apple_reminders_create",
      "apple_reminders_complete",
      "apple_contacts_create",
      "apple_notification_send":
      return true
    default:
      return false
    }
  }
}
