import ActivityKit
import AgentCore
import AppIntents
import DSHBridge
import EventKit
import Foundation
import Observation
import Security
import SwiftUI

enum HostRuntime {
  static let liveActivityExtensionBundled: Bool = {
    Bundle.main.builtInPlugInsURL.map {
      FileManager.default.fileExists(
        atPath: $0.appendingPathComponent("IUALiveActivityExtension.appex").path)
    } ?? false
  }()

  static let supportsLiveActivities: Bool = {
    guard liveActivityExtensionBundled else { return false }
    return (Bundle.main.object(forInfoDictionaryKey: "NSSupportsLiveActivities") as? Bool) == true
  }()

  static var liveActivitiesAuthorized: Bool {
    guard supportsLiveActivities else { return false }
    return ActivityAuthorizationInfo().areActivitiesEnabled
  }
}

enum Local {
  static func setting(_ key: String) -> String {
    Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
  }
  static let pin = setting("RuntimePin")
  static let commit = setting("RuntimeCommit")
  static let runtimeVersion = setting("RuntimeVersion")
  static let appVersion = setting("CFBundleShortVersionString")
  static let buildNumber = setting("CFBundleVersion")
  static let calendarScopeName = "IUA 课表"
  static let reminderScopeName = "IUA 测试"

  static let store = RuntimeStore(
    folder: URL.applicationSupportDirectory.appending(path: "DSH"),
    pin: pin, commit: commit)

  static var bundledRuntimeURL: URL? {
    Bundle.main.url(forResource: "dsh-runtime", withExtension: "js")
  }

  static let address: String = {
    let url = setting("RuntimeURL")
    if !url.isEmpty { return url }
    #if DEBUG && targetEnvironment(simulator)
      return "http://127.0.0.1:8765/dsh.js"
    #elseif DEBUG
      let host = setting("RuntimeHost")
      if !host.isEmpty { return "http://\(host):8765/dsh.js" }
      return ""
    #else
      return ""
    #endif
  }()

  enum URLValidation {
    case empty
    case https
    case debugLocal
    case invalid

    var label: String {
      switch self {
      case .empty: "未填写"
      case .https: "HTTPS"
      case .debugLocal: "调试局域网"
      case .invalid: "地址无效"
      }
    }

    var color: Color {
      switch self {
      case .empty: .secondary
      case .https: HarnessTheme.success
      case .debugLocal: HarnessTheme.accent
      case .invalid: HarnessTheme.warning
      }
    }

    var isUsable: Bool { self == .https || self == .debugLocal }
  }

  static func validateAddress(_ raw: String) -> URLValidation {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .empty }
    guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty,
      url.user == nil, url.password == nil
    else { return .invalid }
    if url.scheme == "https" { return .https }
    #if DEBUG
      if url.scheme == "http", host.hasSuffix(".local") || host == "127.0.0.1" {
        return .debugLocal
      }
    #endif
    return .invalid
  }

  static func journal() throws -> Journal {
    try Journal(URL.applicationSupportDirectory.appending(path: "tasks.sqlite"))
  }

  static func harnessStore() throws -> HarnessStore {
    try HarnessStore(URL.applicationSupportDirectory.appending(path: "harness_sessions.sqlite"))
  }

  static var sessionsDirectory: URL {
    let dir = URL.applicationSupportDirectory
      .appendingPathComponent("DSH", isDirectory: true)
      .appendingPathComponent("sessions", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  static func persistedSessionLogURL(for sessionId: String) -> URL {
    let encoded = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
    return sessionsDirectory.appendingPathComponent("\(encoded).jsonl")
  }
}

/// Official Apple Siri / Shortcuts AppIntent forwarding voice/text prompts directly to
/// `iua-mcp --siri-listen` (no MITM required; survives iOS 27.3.1+ TLS pinning).
enum SiriBridgeClient {
  static let urlKey = "iua.macBridgeURL"
  static let lastTaskKey = "iua.macBridgeLastTaskID"
  static let tokenAccount = "iua.macBridgeToken"

  struct Endpoint: Sendable {
    let url: URL
    let token: String
  }

  struct BridgeResponse: Decodable, Sendable {
    let request_id: String?
    let status: String?
    let reply: String?
  }

  static func savedURLString() -> String {
    UserDefaults.standard.string(forKey: urlKey) ?? ""
  }

  static func saveURLString(_ raw: String) {
    UserDefaults.standard.set(raw.trimmingCharacters(in: .whitespacesAndNewlines), forKey: urlKey)
  }

  static func resolveEndpoint() -> Endpoint? {
    let raw = savedURLString().trimmingCharacters(in: .whitespacesAndNewlines)
    if !raw.isEmpty, let url = URL(string: raw), let scheme = url.scheme,
      scheme == "http" || scheme == "https"
    {
      return Endpoint(url: url, token: Credential.load(account: tokenAccount) ?? "")
    }
    #if DEBUG
      let debugFile = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("iua-siri-bridge.json")
      if let data = try? Data(contentsOf: debugFile),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
        let urlStr = obj["url"], let url = URL(string: urlStr)
      {
        return Endpoint(url: url, token: obj["token"] ?? "")
      }
    #endif
    return nil
  }

  static func baseURL(from endpointURL: URL) -> URL {
    var comps = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)
    comps?.path = ""
    comps?.query = nil
    return comps?.url ?? endpointURL
  }

  static func healthCheck() async throws -> String {
    guard let ep = resolveEndpoint() else {
      throw DeviceIssue("尚未配置电脑端桥接地址")
    }
    let url = baseURL(from: ep.url).appendingPathComponent("health")
    var req = URLRequest(url: url, timeoutInterval: 5)
    if !ep.token.isEmpty {
      req.setValue("Bearer \(ep.token)", forHTTPHeaderField: "Authorization")
    }
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse else { throw DeviceIssue("无响应") }
    guard http.statusCode == 200 else { throw DeviceIssue("HTTP \(http.statusCode)") }
    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let backend = obj["backend"] as? String
    {
      return "已连通（\(backend)）"
    }
    return "已连通"
  }

  static func submit(prompt: String) async throws -> BridgeResponse {
    guard let ep = resolveEndpoint() else {
      throw DeviceIssue("请先在 TapSeek 设置页配置「Siri 与电脑端 MCP 桥接」地址。")
    }
    var req = URLRequest(url: ep.url, timeoutInterval: 10)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !ep.token.isEmpty {
      req.setValue("Bearer \(ep.token)", forHTTPHeaderField: "Authorization")
    }
    req.httpBody = try JSONSerialization.data(withJSONObject: ["prompt": prompt])
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      throw DeviceIssue("电脑端桥接返回错误（HTTP \(code)）")
    }
    let decoded = try JSONDecoder().decode(BridgeResponse.self, from: data)
    if let rid = decoded.request_id, !rid.isEmpty {
      UserDefaults.standard.set(rid, forKey: lastTaskKey)
    }
    return decoded
  }

  static func pollLatestTask() async throws -> BridgeResponse {
    guard let ep = resolveEndpoint() else {
      throw DeviceIssue("请先在 TapSeek 设置页配置电脑端桥接地址。")
    }
    guard let taskID = UserDefaults.standard.string(forKey: lastTaskKey), !taskID.isEmpty else {
      throw DeviceIssue("当前没有正在进行的后台任务。")
    }
    let url = baseURL(from: ep.url)
      .appendingPathComponent("siri")
      .appendingPathComponent("status")
      .appendingPathComponent(taskID)
    var req = URLRequest(url: url, timeoutInterval: 8)
    if !ep.token.isEmpty {
      req.setValue("Bearer \(ep.token)", forHTTPHeaderField: "Authorization")
    }
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
      throw DeviceIssue("无法查询任务进度")
    }
    return try JSONDecoder().decode(BridgeResponse.self, from: data)
  }
}

enum SiriExecutionMode: String, CaseIterable, Identifiable, Sendable {
  case auto
  case local
  case mac

  var id: String { rawValue }

  var title: String {
    switch self {
    case .auto: "自动（电脑优先，离线走本机）"
    case .local: "本机脱机 Agent（免 Mac）"
    case .mac: "仅电脑端 Agent（Mac）"
    }
  }

  static let storageKey = "iua.siriExecutionMode"

  static var current: Self {
    Self(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .local
  }

  static func save(_ mode: Self) {
    UserDefaults.standard.set(mode.rawValue, forKey: storageKey)
  }
}

struct AskIUAIntent: AppIntent {
  static let title: LocalizedStringResource = "用 Agent 执行"
  static let description = IntentDescription(
    "通过原生 Siri 把指令发给本机脱机 Agent 或电脑端 Agent（Codex / Claude Code），并在 Siri 原轮返回结果。"
  )
  static var openAppWhenRun: Bool { false }
  static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

  @Parameter(
    title: "任务内容",
    requestValueDialog: IntentDialog("去做什么？")
  )
  var prompt: String

  static var parameterSummary: some ParameterSummary {
    Summary("用 Agent 去 \(\.$prompt)")
  }

  func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      let msg = "未收到指令内容。"
      return .result(value: msg, dialog: IntentDialog("\(msg)"))
    }
    let mode = SiriExecutionMode.current
    if mode == .local {
      let reply = await HarnessController.shared.runOneShotFromSiri(prompt: trimmed)
      return .result(value: reply, dialog: IntentDialog("\(reply)"))
    }
    if mode == .auto, SiriBridgeClient.resolveEndpoint() == nil {
      let reply = await HarnessController.shared.runOneShotFromSiri(prompt: trimmed)
      return .result(value: reply, dialog: IntentDialog("\(reply)"))
    }
    do {
      let res = try await SiriBridgeClient.submit(prompt: trimmed)
      let reply = (res.reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let finalReply = reply.isEmpty ? "已执行完成。" : reply
      return .result(value: finalReply, dialog: IntentDialog("\(finalReply)"))
    } catch {
      if mode == .auto {
        let reply = await HarnessController.shared.runOneShotFromSiri(prompt: trimmed)
        return .result(value: reply, dialog: IntentDialog("\(reply)"))
      }
      let msg = error.localizedDescription
      return .result(value: msg, dialog: IntentDialog("\(msg)"))
    }
  }
}

struct CheckIUATaskIntent: AppIntent {
  static let title: LocalizedStringResource = "查询 TapSeek 任务结果"
  static let description = IntentDescription("查询最近一次转交电脑后台执行的 TapSeek 任务状态与结果。")
  static var openAppWhenRun: Bool { false }
  static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

  static var parameterSummary: some ParameterSummary {
    Summary("查询 TapSeek 任务结果")
  }

  func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
    do {
      let res = try await SiriBridgeClient.pollLatestTask()
      if res.status == "completed", let reply = res.reply, !reply.isEmpty {
        return .result(value: reply, dialog: IntentDialog("\(reply)"))
      }
      let msg = "电脑端仍在处理中，请稍后再查。"
      return .result(value: msg, dialog: IntentDialog("\(msg)"))
    } catch {
      let msg = error.localizedDescription
      return .result(value: msg, dialog: IntentDialog("\(msg)"))
    }
  }
}

struct IUAShortcutsProvider: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: AskIUAIntent(),
      phrases: [
        "用 \(.applicationName)",
        "用 \(.applicationName) 去",
        "用 \(.applicationName) 帮忙",
        "让 \(.applicationName) 去",
        "让 \(.applicationName) 帮我",
        "找 \(.applicationName)",
      ],
      shortTitle: "用 Agent 执行",
      systemImageName: "sparkles"
    )
    AppShortcut(
      intent: CheckIUATaskIntent(),
      phrases: [
        "\(.applicationName) 完成了吗",
        "\(.applicationName) 干完了吗",
        "查一下 \(.applicationName) 进度",
      ],
      shortTitle: "查询进度",
      systemImageName: "clock.arrow.circlepath"
    )
  }
}

enum OnDevicePairingStore {
  static var storedURL: URL {
    URL.applicationSupportDirectory
      .appendingPathComponent("DSH", isDirectory: true)
      .appendingPathComponent("rp-pairing.plist")
  }

  static func resolvePath() -> String? {
    let fm = FileManager.default
    if fm.fileExists(atPath: storedURL.path) {
      return storedURL.path
    }
    #if DEBUG
      let tmpPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("iua-rp-pairing.plist")
      if fm.fileExists(atPath: tmpPath) {
        return tmpPath
      }
    #endif
    return nil
  }

  static let maxFileBytes = 64 * 1024

  static func isValidRemotePairingData(_ data: Data) -> Bool {
    guard !data.isEmpty, data.count <= maxFileBytes,
      let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { return false }
    let hasValidPublicKey = (obj["public_key"] as? Data)?.count == 32
    let hasValidPrivateKey = (obj["private_key"] as? Data)?.count == 32
    let hasValidIdentifier =
      ((obj["identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
    return hasValidPublicKey && hasValidPrivateKey && hasValidIdentifier
  }

  static func readValidatedPairingData(from sourceURL: URL) throws -> Data {
    guard sourceURL.isFileURL else {
      throw DeviceIssue("仅支持导入本地配对文件。")
    }
    let accessed = sourceURL.startAccessingSecurityScopedResource()
    defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

    let values = try sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true else {
      throw DeviceIssue("不支持导入目录、符号链接或非常规文件。")
    }
    if let size = values.fileSize, size > maxFileBytes {
      throw DeviceIssue("文件过大，不是有效的 RemotePairing 配对文件（正常约 500 字节）。")
    }

    let handle = try FileHandle(forReadingFrom: sourceURL)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
    guard !data.isEmpty else { throw DeviceIssue("文件内容为空") }
    guard data.count <= maxFileBytes else {
      throw DeviceIssue("文件过大，不是有效的 RemotePairing 配对文件（正常约 500 字节）。")
    }

    // Validate exact jkcoxson/idevice RpPairingFile schema:
    // public_key (32-byte Ed25519), private_key (32-byte Ed25519), identifier (non-empty String).
    guard let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
      !obj.isEmpty
    else {
      throw DeviceIssue("无效的配对文件：需要有效的 RemotePairing (.plist / .rppairing) 文件，请使用 idevice_pair → Remote pairing 生成。")
    }
    let isValidRpPairing = isValidRemotePairingData(data)
    let looksLikeLockdown =
      obj["HostID"] != nil || obj["SystemBUID"] != nil || obj["HostCertificate"] != nil
    if !isValidRpPairing {
      if looksLikeLockdown {
        throw DeviceIssue("这是旧版 Lockdown 配对文件（无法用于 CoreDevice 同机控屏）。请使用 idevice_pair → Remote pairing 导出 RemotePairing 文件（约 500 字节，含 public_key / private_key / identifier）。")
      }
      throw DeviceIssue("配对文件格式不匹配：缺少有效的 RemotePairing 字段（public_key / private_key / identifier）。请使用 idevice_pair → Remote pairing 重新导出。")
    }
    return data
  }

  static func persistValidatedData(_ data: Data) throws {
    guard isValidRemotePairingData(data) else {
      throw DeviceIssue("配对文件数据无效，已中止写入。")
    }
    let dir = storedURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try data.write(to: storedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    do {
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storedURL.path)
      var target = storedURL
      var resValues = URLResourceValues()
      resValues.isExcludedFromBackup = true
      try target.setResourceValues(resValues)
    } catch {
      try? FileManager.default.removeItem(at: storedURL)
      throw DeviceIssue("配对文件安全属性设置失败（\(error.localizedDescription)），已回滚保存。")
    }
  }

  static func importFile(from sourceURL: URL) throws {
    let data = try readValidatedPairingData(from: sourceURL)
    try persistValidatedData(data)
  }

  static func remove() {
    try? FileManager.default.removeItem(at: storedURL)
  }
}

struct DeviceIssue: LocalizedError {
  var errorDescription: String?
  init(_ reason: String) { errorDescription = reason }
}

@MainActor
final class DeviceTools {
  let store = EKEventStore()

  struct PermissionSummary: Equatable {
    let calendar: EKAuthorizationStatus
    let reminder: EKAuthorizationStatus

    static func current() -> Self {
      Self(
        calendar: EKEventStore.authorizationStatus(for: .event),
        reminder: EKEventStore.authorizationStatus(for: .reminder)
      )
    }

    static func label(for status: EKAuthorizationStatus) -> (text: String, color: Color) {
      switch status {
      case .fullAccess: return ("已授权", HarnessTheme.success)
      case .writeOnly: return ("仅写入", HarnessTheme.warning)
      case .notDetermined: return ("未询问", .secondary)
      case .denied, .restricted: return ("未授权", HarnessTheme.danger)
      @unknown default: return ("未知", .secondary)
      }
    }
  }

  /// Read-only EventKit query across all visible calendars (or one named calendar) for a date range.
  func listEvents(startDate: Date, endDate: Date, calendarName: String? = nil) async throws -> String {
    guard try await store.requestFullAccessToEvents() else {
      throw DeviceIssue("日历访问未授权，请在系统设置 → TapSeek 中允许访问「日历」。")
    }
    var calendars = store.calendars(for: .event)
    if let filter = calendarName?.trimmingCharacters(in: .whitespacesAndNewlines), !filter.isEmpty {
      let matched = calendars.filter { $0.title.localizedCaseInsensitiveContains(filter) }
      if matched.isEmpty {
        let names = calendars.map(\.title).joined(separator: "、")
        return "未找到包含「\(filter)」的日历。可用日历：\(names)"
      }
      calendars = matched
    }
    let predicate = store.predicateForEvents(withStart: startDate, end: endDate, calendars: calendars)
    let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
    let dayFmt = DateFormatter()
    dayFmt.locale = Locale(identifier: "zh_CN")
    dayFmt.dateFormat = "yyyy-MM-dd (EEE)"
    let hmFmt = DateFormatter()
    hmFmt.locale = Locale(identifier: "zh_CN")
    hmFmt.dateFormat = "HH:mm"

    let rangeHeader = "\(dayFmt.string(from: startDate)) 至 \(dayFmt.string(from: endDate.addingTimeInterval(-1)))"
    if events.isEmpty {
      return "区间 \(rangeHeader) 内共有 0 条日程。"
    }
    var lines: [String] = ["区间 \(rangeHeader) 内共有 \(events.count) 条日程："]
    for ev in events.prefix(120) {
      let dayStr = dayFmt.string(from: ev.startDate)
      let timeStr = ev.isAllDay ? "全天" : "\(hmFmt.string(from: ev.startDate))-\(hmFmt.string(from: ev.endDate))"
      let title = (ev.title ?? "（无标题）").trimmingCharacters(in: .whitespacesAndNewlines)
      let loc = (ev.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let cal = ev.calendar.title
      var row = "- \(dayStr) \(timeStr)｜\(title) [\(cal)]"
      if !loc.isEmpty { row += " @\(loc)" }
      if let notes = ev.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
        row += " — \(String(notes.prefix(60)).replacingOccurrences(of: "\n", with: " "))"
      }
      lines.append(row)
    }
    return lines.joined(separator: "\n")
  }

  func tomorrow() async throws -> Date {
    guard try await store.requestFullAccessToEvents() else {
      throw DeviceIssue("日历访问未授权。请直接选择时间。")
    }
    let matches = store.calendars(for: .event).filter { $0.title == Local.calendarScopeName }
    guard matches.count == 1, let calendar = matches.first else {
      throw DeviceIssue("请准备一个名为「\(Local.calendarScopeName)」的日历，或直接选择时间。")
    }
    let clock = Calendar.current
    let now = Date()
    guard let start = clock.date(byAdding: .day, value: 1, to: clock.startOfDay(for: now)),
      let end = clock.date(byAdding: .day, value: 1, to: start)
    else { throw CoreError.invalid }
    let predicate = store.predicateForEvents(withStart: start, end: end, calendars: [calendar])
    let courses = store.events(matching: predicate).map {
      CourseSchedule.Course($0.calendar.calendarIdentifier, $0.startDate, allDay: $0.isAllDay)
    }
    guard
      let course = CourseSchedule.firstCourse(
        courses, calendarID: calendar.calendarIdentifier, now: now, zone: .current, allowed: true)
    else {
      throw DeviceIssue("明天没有课程。请直接选择时间。")
    }
    return course.addingTimeInterval(-1800)
  }

  func prepare(_ ticket: Ticket) async throws -> Ticket {
    let journal = try Local.journal()
    let allowed = try await store.requestFullAccessToReminders()
    let lists =
      allowed
      ? store.calendars(for: .reminder).filter {
        $0.title == Local.reminderScopeName && $0.allowsContentModifications
      } : []
    if allowed && lists.count != 1 {
      throw DeviceIssue("请先在提醒事项中准备一个可写的「\(Local.reminderScopeName)」清单。")
    }
    let listID = lists.first?.calendarIdentifier ?? ""
    return try await journal.submit(ticket, writeAllowed: allowed) { [self] in
      try await self.save(ticket, listID: listID)
    }
  }

  private func save(_ t: Ticket, listID: String) throws -> String {
    guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess,
      let list = store.calendar(withIdentifier: listID), list.title == Local.reminderScopeName,
      list.allowsContentModifications, t.date > .now
    else { throw CoreError.invalid }
    let reminder = EKReminder(eventStore: store)
    reminder.calendar = list
    reminder.title = t.title
    let calendar = Calendar.current
    reminder.dueDateComponents = calendar.dateComponents(
      [.year, .month, .day, .hour, .minute, .timeZone], from: t.date)
    reminder.addAlarm(EKAlarm(absoluteDate: t.date))
    try Task.checkCancellation()
    try store.save(reminder, commit: true)
    let id = reminder.calendarItemIdentifier
    let verifier = EKEventStore()
    guard let read = verifier.calendarItem(withIdentifier: id) as? EKReminder,
      read.calendar.calendarIdentifier == listID, read.title == t.title,
      let parts = read.dueDateComponents, let date = calendar.date(from: parts),
      calendar.isDate(date, equalTo: t.date, toGranularity: .minute),
      read.alarms?.contains(where: {
        $0.absoluteDate.map { abs($0.timeIntervalSince(t.date)) < 1 } ?? false
      }) == true
    else { throw CoreError.store }
    return "\(Local.reminderScopeName) · 到期时间和闹钟已核对\n" + id
  }
}

enum Credential {
  private static func query(account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Bundle.main.bundleIdentifier ?? "IUA",
      kSecAttrAccount as String: account,
    ]
  }
  static func load(account: String = "api.deepseek.com") -> String? {
    try? read(account: account)
  }

  static func read(account: String) throws -> String? {
    var request = query(account: account)
    request[kSecReturnData as String] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = value as? Data,
      let key = String(data: data, encoding: .utf8)
    else { throw DeviceIssue("无法读取钥匙串。请解锁设备后重试。") }
    return key
  }
  static func update(_ key: String, account: String = "api.deepseek.com") throws {
    let q = query(account: account)
    if key.isEmpty {
      let status = SecItemDelete(q as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw DeviceIssue("密钥删除失败")
      }
      return
    }
    let attrs: [String: Any] = [
      kSecValueData as String: Data(key.utf8),
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
    if status == errSecItemNotFound {
      guard SecItemAdd(q.merging(attrs) { _, b in b } as CFDictionary, nil) == errSecSuccess
      else { throw DeviceIssue("密钥保存失败") }
    } else if status != errSecSuccess {
      throw DeviceIssue("密钥更新失败")
    }
  }
}

extension Ticket {
  var statusLabel: String {
    switch state {
    case .verified: "已核对"
    case .prepared: "待执行"
    case .draft: "草稿"
    case .reconcile, .dispatched: "待核对"
    case .stopped: "已停止"
    }
  }

  var statusColor: Color {
    switch state {
    case .verified: HarnessTheme.success
    case .prepared: HarnessTheme.accent
    case .draft: .secondary
    case .reconcile, .dispatched: HarnessTheme.warning
    case .stopped: HarnessTheme.danger
    }
  }
}

// MARK: - Full DeepSeek Harness Session Controller

struct LLMProviderProfile: Identifiable, Codable, Equatable {
  var id: String
  var name: String
  var baseURL: String
  var apiProtocol: LLMAPIProtocol
  var cachedModels: [String]
  var selectedModel: String
  var keyAccount: String

  init(
    id: String,
    name: String,
    baseURL: String,
    apiProtocol: LLMAPIProtocol = .openaiChat,
    cachedModels: [String],
    selectedModel: String,
    keyAccount: String
  ) {
    self.id = id
    self.name = name
    self.baseURL = baseURL
    self.apiProtocol = apiProtocol
    self.cachedModels = cachedModels
    self.selectedModel = selectedModel
    self.keyAccount = keyAccount
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, baseURL, apiProtocol, cachedModels, selectedModel, keyAccount
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    baseURL = try c.decode(String.self, forKey: .baseURL)
    apiProtocol = (try? c.decode(LLMAPIProtocol.self, forKey: .apiProtocol)) ?? .openaiChat
    cachedModels = (try? c.decode([String].self, forKey: .cachedModels)) ?? []
    selectedModel = (try? c.decode(String.self, forKey: .selectedModel)) ?? ""
    keyAccount = try c.decode(String.self, forKey: .keyAccount)
  }

  var isLocalHTTPEndpoint: Bool {
    guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
      let host = url.host
    else { return false }
    return LLMAPIProtocol.isAllowedLocalHTTPHost(host)
  }

  static let legacyKeyAccount = "deepseek.api.key"

  static func templates() -> [(name: String, baseURL: String, apiProtocol: LLMAPIProtocol)] {
    [
      ("DeepSeek 官方", "https://api.deepseek.com", .deepseekMessages),
      ("Anthropic", "https://api.anthropic.com", .anthropic),
      ("OpenAI (Chat)", "https://api.openai.com/v1", .openaiChat),
      ("OpenAI (Responses)", "https://api.openai.com/v1", .openaiResponses),
      ("Google Gemini", "https://generativelanguage.googleapis.com/v1beta", .googleGemini),
      ("OpenRouter", "https://openrouter.ai/api/v1", .openaiChat),
      ("SiliconFlow", "https://api.siliconflow.cn/v1", .openaiChat),
      ("本地网关 / Ollama", "http://127.0.0.1:11434/v1", .openaiChat),
      ("自定义", "", .openaiChat),
    ]
  }
}

struct PendingToolApproval: Identifiable, Equatable {
  let id: String
  let toolName: String
  let title: String
  let detail: String
}

@MainActor
@Observable
final class HarnessController {
  static let shared = HarnessController()

  private static let providersDefaultsKey = "dsh.providers.v1"
  private static let activeProviderDefaultsKey = "dsh.activeProviderID.v1"
  private static let defaultSystemPromptKey = "dsh.defaultSystemPrompt"
  private static let defaultSystemPromptVersionKey = "dsh.defaultSystemPromptVersion"

  static func loadAndMigrateDefaultSystemPrompt() -> String {
    let defaults = UserDefaults.standard
    if let saved = defaults.string(forKey: defaultSystemPromptKey) {
      if HarnessSessionRecord.isLegacyDefaultSystemPrompt(saved) {
        defaults.set(HarnessSessionRecord.defaultSystemPrompt, forKey: defaultSystemPromptKey)
        defaults.set(
          HarnessSessionRecord.defaultSystemPromptVersion,
          forKey: defaultSystemPromptVersionKey)
        return HarnessSessionRecord.defaultSystemPrompt
      }
      return saved
    }
    defaults.set(
      HarnessSessionRecord.defaultSystemPromptVersion,
      forKey: defaultSystemPromptVersionKey)
    return HarnessSessionRecord.defaultSystemPrompt
  }

  var engine: Engine?
  var runtimeLoading = false
  var runtimeError: String?
  var runtimeAddress: String = Local.address

  var providers: [LLMProviderProfile] = []
  var activeProviderID: String = ""
  var fetchingModels = false
  var modelsFetchMessage = ""
  var modelsFetchIsError = false

  var hasKey = Credential.load() != nil
  var apiBaseURL: String =
    UserDefaults.standard.string(forKey: "dsh.apiBaseURL") ?? "https://api.openai.com/v1"
  var activeProtocol: LLMAPIProtocol = .openaiChat
  var defaultModel: String =
    UserDefaults.standard.string(forKey: "dsh.defaultModel") ?? ""
  var defaultReasoningEffort: HarnessReasoningEffort = {
    if let raw = UserDefaults.standard.string(forKey: "dsh.defaultReasoningEffort"),
      let effort = HarnessReasoningEffort(rawValue: raw)
    {
      return effort
    }
    let legacy = UserDefaults.standard.object(forKey: "dsh.defaultThinking") as? Bool ?? true
    return legacy ? .high : .off
  }()
  var defaultThinking: Bool {
    get { defaultReasoningEffort.isEnabled }
    set { defaultReasoningEffort = newValue ? .high : .off }
  }
  var visionEnabled: Bool =
    UserDefaults.standard.object(forKey: "dsh.visionEnabled") as? Bool ?? true
  var defaultPermissionPreset: String = HarnessController.loadInitialPermissionPreset()
  var defaultSystemPrompt: String = HarnessSessionRecord.defaultSystemPrompt

  var sessions: [HarnessSessionRecord] = []
  var totalSessionCount: Int = 0
  var hasMoreSessions: Bool = false
  var sessionActionInFlight = false
  var activeSession: HarnessSessionRecord
  private var loadedUnpinnedLimit = 60
  var receipts: [Ticket] = []

  var isRunning = false
  var livePhaseText = ""
  var pendingApproval: PendingToolApproval?
  var activeTouchTrail: TouchTrailEvent?
  var runCoordinator: HarnessRunCoordinator
  var recoveredDraftText: String?
  var recoveredDraftImages: [Data] = []

  var runPhase: AgentRunPhase { runCoordinator.phase }
  var pendingMessages: [PendingUserMessage] { runCoordinator.pendingMessages }
  var isCancelling: Bool { runCoordinator.phase.isCancelling }
  var isAwaitingConfirmation: Bool { runCoordinator.phase.isAwaitingConfirmation }
  private let screen = ScreenConnection.shared
  let pipHUD = AgentPiPHUD.shared
  var pipEnabled = false
  var pairingFileReady: Bool = OnDevicePairingStore.resolvePath() != nil
  var pairingStatusNote = ""
  var projections = HarnessProjectionsSnapshot()
  var plugins: [HarnessPluginDescriptor] = []
  var activeApprovalPrompt: HarnessApprovalPrompt?
  var activeQuestionPrompt: HarnessUserQuestionPrompt?
  var commandNotice: String = ""
  var commandNoticeIsError = false
  /// On fresh installs, disable desktop-oriented multi-agent/team plugins by default to keep
  /// mobile tool schemas lean; users can re-enable any plugin in Settings -> Plugins.
  private static let defaultDisabledPluginIDs: Set<String> = ["subagent", "agent-team"]
  var disabledPluginIDs: Set<String> = {
    if let saved = UserDefaults.standard.stringArray(forKey: "dsh.disabledPlugins") {
      return Set(saved)
    }
    return HarnessController.defaultDisabledPluginIDs
  }()
  private var lastAXTreeLines: [String]?
  private var snapshotGeneration: Int?
  private var axSnapshotStale: Bool {
    get { snapshotGeneration != screen.generation }
    set { snapshotGeneration = newValue ? nil : screen.generation }
  }
  private var turnCompletionWaiters: [CheckedContinuation<String, Never>] = []

  func togglePiPHUD() {
    if pipEnabled || pipHUD.isActive {
      pipHUD.stop()
      pipEnabled = false
    } else {
      let monitor = AgentBridgeMonitor.shared
      if let plan = monitor.currentPlan {
        let total = plan.steps.count
        let shown = plan.status == "completed"
          ? total
          : (total > 0 ? min(max(plan.current_index + 1, 1), total) : 0)
        pipHUD.updateProgress(
          goal: plan.goal,
          stepNumber: shown,
          totalSteps: total,
          actionTitle: monitor.liveAction.isEmpty ? plan.goal : monitor.liveAction,
          thought: monitor.liveThought,
          status: plan.status
        )
      }
      pipHUD.start()
      pipEnabled = true
    }
  }

  @discardableResult
  func importPairingFile(from url: URL, sourceLabel: String? = nil) async -> Bool {
    do {
      let data = try await Task.detached(priority: .userInitiated) {
        try OnDevicePairingStore.readValidatedPairingData(from: url)
      }.value
      return await importPairingData(data, sourceLabel: sourceLabel)
    } catch {
      pairingStatusNote = "导入失败：\(error.localizedDescription)"
      Haptics.warning()
      return false
    }
  }

  @discardableResult
  func importPairingData(_ data: Data, sourceLabel: String? = nil) async -> Bool {
    do {
      try await Task.detached(priority: .userInitiated) {
        try OnDevicePairingStore.persistValidatedData(data)
      }.value
      await screen.disconnect(keepPeer: false)
      pairingFileReady = true
      if let sourceLabel, !sourceLabel.isEmpty {
        pairingStatusNote = "已从 \(sourceLabel) 导入并加密保存在本机沙箱"
      } else {
        pairingStatusNote = "配对文件已加密保存在本机沙箱"
      }
      Haptics.success()
      return true
    } catch {
      pairingStatusNote = "导入失败：\(error.localizedDescription)"
      Haptics.warning()
      return false
    }
  }

  func removePairingFile() async {
    OnDevicePairingStore.remove()
    await screen.disconnect(keepPeer: false)
    pairingFileReady = OnDevicePairingStore.resolvePath() != nil
    pairingStatusNote = pairingFileReady ? "已清除手动导入（仍存在调试临时文件）" : "已清除配对文件"
  }

  private var runtime: HarnessRuntimeSession?
  private var runtimeInstallTask: Task<Engine, Error>?
  private var modeGeneration: UInt64 = 0
  private var runtimeGeneration: UInt64 = 0
  private var pendingRuntimeRebuild = false
  private var cancelWatchdogTask: Task<Void, Never>?
  private var activeKeepAliveLease: String?

  @discardableResult
  private func acquireHarnessKeepAlive(title: String, subtitle: String) -> String {
    if let existing = activeKeepAliveLease {
      BackgroundKeepAlive.shared.updateStatus(title: title, subtitle: subtitle)
      return existing
    }
    let lease = "harness-run-\(UUID().uuidString.prefix(8))"
    activeKeepAliveLease = lease
    BackgroundKeepAlive.shared.acquire(reason: lease, title: title, subtitle: subtitle)
    return lease
  }

  private func takeHarnessKeepAliveLease() -> String? {
    let lease = activeKeepAliveLease
    activeKeepAliveLease = nil
    return lease
  }

  private func releaseHarnessKeepAliveNow() {
    if let lease = takeHarnessKeepAliveLease() {
      BackgroundKeepAlive.shared.release(reason: lease)
    }
  }
  private var pendingImagesByMessageId: [UUID: [HarnessAttachedImage]] = [:]
  private var pendingRawImagesByMessageId: [UUID: [Data]] = [:]
  private var activeApprovalGeneration: UInt64 = 0
  private var activeApprovalSessionId: String = ""
  private var activeQuestionGeneration: UInt64 = 0
  private var activeQuestionSessionId: String = ""
  private var localApprovalGeneration: UInt64 = 0
  private var localApprovalSessionId: String = ""
  private var screenControlReleaseTask: Task<Void, Never>?
  private var reasoningStartedAt: Date?
  private var toolStartTimes: [String: Date] = [:]
  private var activeRunToCallId: [String: String] = [:]
  private var approvalContinuation: CheckedContinuation<Bool, Never>?
  private var deletedSessionIDs: Set<String> = []
  private var booted = false

  private static func loadInitialPermissionPreset() -> String {
    if let saved = UserDefaults.standard.string(forKey: "dsh.defaultPermissionPreset"), !saved.isEmpty {
      return saved
    }
    if let legacy = HarnessToolPolicy(rawValue: UserDefaults.standard.string(forKey: "dsh.defaultToolPolicy") ?? "") {
      return dshPreset(for: legacy)
    }
    return "workspace-write"
  }

  static let defaultPermissionOptions: [HarnessPermissionOption] = [
    HarnessPermissionOption(id: "auto", name: "智能风控", description: "由 DSH 自动评估风险并在需要时请求确认"),
    HarnessPermissionOption(id: "workspace-write", name: "确认写入", description: "常规操作放行，高风险写入需确认"),
    HarnessPermissionOption(id: "danger-full-access", name: "全自动", description: "自动放行工具调用，不再弹窗确认"),
    HarnessPermissionOption(id: "read-only", name: "只读", description: "仅读取分析，禁止修改与执行"),
  ]

  var availablePermissionOptions: [HarnessPermissionOption] {
    projections.permissionOptions.isEmpty ? Self.defaultPermissionOptions : projections.permissionOptions
  }

  var activePermissionPreset: String {
    if runtime != nil, !projections.permissionCurrent.isEmpty {
      return projections.permissionCurrent
    }
    return activeSession.permissionPreset ?? Self.dshPreset(for: activeSession.toolPolicy)
  }

  init() {
    let loadedProviders = Self.loadInitialProviders()
    let savedActiveID = UserDefaults.standard.string(forKey: Self.activeProviderDefaultsKey)
    let resolvedActive =
      loadedProviders.first(where: { $0.id == savedActiveID }) ?? loadedProviders[0]

    let savedEffort: HarnessReasoningEffort = {
      if let raw = UserDefaults.standard.string(forKey: "dsh.defaultReasoningEffort"),
        let eff = HarnessReasoningEffort(rawValue: raw)
      {
        return eff
      }
      let legacy = UserDefaults.standard.object(forKey: "dsh.defaultThinking") as? Bool ?? true
      return legacy ? .high : .off
    }()
    let savedPreset = Self.loadInitialPermissionPreset()
    let savedPolicy = Self.toolPolicy(forDSHPreset: savedPreset)
    let savedPrompt = Self.loadAndMigrateDefaultSystemPrompt()

    self.providers = loadedProviders
    self.activeProviderID = resolvedActive.id
    self.apiBaseURL = resolvedActive.baseURL
    self.activeProtocol = resolvedActive.apiProtocol
    self.defaultModel = resolvedActive.selectedModel
    self.defaultSystemPrompt = savedPrompt

    let liveReady = Self.providerCanRunLiveStatic(resolvedActive)
    self.hasKey = liveReady

    let initialSession = HarnessSessionRecord(
      provider: resolvedActive.id,
      model: resolvedActive.selectedModel.isEmpty ? "auto" : resolvedActive.selectedModel,
      thinkingEnabled: savedEffort.isEnabled,
      reasoningEffort: savedEffort,
      toolPolicy: savedPolicy,
      permissionPreset: savedPreset,
      systemPrompt: savedPrompt
    )
    self.activeSession = initialSession
    self.runCoordinator = HarnessRunCoordinator(sessionId: initialSession.id)
    self.projections.permissionCurrent = savedPreset

    self.pipHUD.onActiveStateChanged = { [weak self] active in
      self?.pipEnabled = active
    }
  }

  private static func loadInitialProviders() -> [LLMProviderProfile] {
    if let data = UserDefaults.standard.data(forKey: providersDefaultsKey),
      let decoded = try? JSONDecoder().decode([LLMProviderProfile].self, from: data),
      !decoded.isEmpty
    {
      return decoded
    }
    let legacyBase =
      UserDefaults.standard.string(forKey: "dsh.apiBaseURL")?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let base = (legacyBase?.isEmpty == false) ? legacyBase! : "https://api.openai.com/v1"
    let legacyModel =
      UserDefaults.standard.string(forKey: "dsh.defaultModel")?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let hasLegacyKey = Credential.load() != nil
    let inferredName: String
    if base.lowercased().contains("deepseek") {
      inferredName = "DeepSeek"
    } else if base.lowercased().contains("openrouter") {
      inferredName = "OpenRouter"
    } else if base.lowercased().contains("openai") {
      inferredName = "OpenAI"
    } else {
      inferredName = "默认服务商"
    }
    let initialModel = hasLegacyKey ? legacyModel : ""
    return [
      LLMProviderProfile(
        id: "default",
        name: inferredName,
        baseURL: base,
        cachedModels: initialModel.isEmpty ? [] : [initialModel],
        selectedModel: initialModel,
        keyAccount: LLMProviderProfile.legacyKeyAccount
      )
    ]
  }

  var activeProvider: LLMProviderProfile {
    providers.first(where: { $0.id == activeProviderID })
      ?? providers.first
      ?? LLMProviderProfile(
        id: "default",
        name: "默认服务商",
        baseURL: "https://api.openai.com/v1",
        cachedModels: [],
        selectedModel: "",
        keyAccount: LLMProviderProfile.legacyKeyAccount
      )
  }

  private static func loadAPIKey(for provider: LLMProviderProfile) -> String {
    if let key = Credential.load(account: provider.keyAccount), !key.isEmpty {
      return key
    }
    if provider.keyAccount == LLMProviderProfile.legacyKeyAccount,
      let legacy = Credential.load(), !legacy.isEmpty
    {
      return legacy
    }
    return ""
  }

  private static func providerCanRunLiveStatic(_ provider: LLMProviderProfile) -> Bool {
    if !loadAPIKey(for: provider).isEmpty { return true }
    return provider.isLocalHTTPEndpoint && !provider.selectedModel.isEmpty
  }

  func providerHasKey(_ provider: LLMProviderProfile) -> Bool {
    !Self.loadAPIKey(for: provider).isEmpty
  }

  func providerCanRunLive(_ provider: LLMProviderProfile) -> Bool {
    Self.providerCanRunLiveStatic(provider)
  }

  func persistProviders() {
    if let data = try? JSONEncoder().encode(providers) {
      UserDefaults.standard.set(data, forKey: Self.providersDefaultsKey)
    }
    UserDefaults.standard.set(activeProviderID, forKey: Self.activeProviderDefaultsKey)
    let p = activeProvider
    apiBaseURL = p.baseURL
    activeProtocol = p.apiProtocol
    defaultModel = p.selectedModel
    UserDefaults.standard.set(apiBaseURL, forKey: "dsh.apiBaseURL")
    UserDefaults.standard.set(defaultModel, forKey: "dsh.defaultModel")
    refreshKeyStatus()
  }

  func selectProvider(id: String) {
    guard let target = providers.first(where: { $0.id == id }) else { return }
    activeProviderID = target.id
    let modelToUse = target.selectedModel.isEmpty ? (target.cachedModels.first ?? "") : target.selectedModel
    if !modelToUse.isEmpty {
      activeSession.model = modelToUse
    }
    persistProviders()
    activeSession.provider = target.id
    syncTransport()
    runtime?.selectModel(
      provider: target.id,
      model: activeSession.model,
      reasoningEffort: activeSession.reasoningEffort.rawValue
    )
    Task { await persistActiveSession() }
  }

  @discardableResult
  func saveProvider(
    id: String? = nil,
    name: String,
    baseURL: String,
    apiProtocol: LLMAPIProtocol = .openaiChat,
    apiKey: String?,
    selectedModel: String? = nil,
    makeActive: Bool = true
  ) -> LLMProviderProfile {
    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if let existingId = id, let idx = providers.firstIndex(where: { $0.id == existingId }) {
      providers[idx].name = cleanName.isEmpty ? providers[idx].name : cleanName
      providers[idx].baseURL = cleanBase
      providers[idx].apiProtocol = apiProtocol
      if let selectedModel {
        providers[idx].selectedModel = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      if let apiKey {
        let acct = providers[idx].keyAccount
        try? Credential.update(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: acct)
      }
      if makeActive { activeProviderID = providers[idx].id }
      persistProviders()
      if makeActive {
        selectProvider(id: providers[idx].id)
      }
      return providers[idx]
    } else {
      let newId = UUID().uuidString.lowercased()
      let acct = "provider.key.\(newId)"
      if let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        try? Credential.update(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: acct)
      }
      let initialModel = selectedModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let profile = LLMProviderProfile(
        id: newId,
        name: cleanName.isEmpty ? "自定义服务商" : cleanName,
        baseURL: cleanBase,
        apiProtocol: apiProtocol,
        cachedModels: initialModel.isEmpty ? [] : [initialModel],
        selectedModel: initialModel,
        keyAccount: acct
      )
      providers.append(profile)
      if makeActive { activeProviderID = profile.id }
      persistProviders()
      if makeActive {
        selectProvider(id: profile.id)
      }
      return profile
    }
  }

  func updateProviderKey(id: String, apiKey: String) throws {
    guard let p = providers.first(where: { $0.id == id }) else { return }
    let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    try Credential.update(trimmed, account: p.keyAccount)
    if p.keyAccount == LLMProviderProfile.legacyKeyAccount {
      try? Credential.update(trimmed)
    }
    refreshKeyStatus()
  }

  func deleteProvider(id: String) {
    guard providers.count > 1, let idx = providers.firstIndex(where: { $0.id == id }) else { return }
    let removed = providers.remove(at: idx)
    try? Credential.update("", account: removed.keyAccount)
    if activeProviderID == removed.id, let first = providers.first {
      activeProviderID = first.id
    }
    persistProviders()
    selectProvider(id: activeProviderID)
  }

  func selectModelID(_ modelID: String, forProviderID providerID: String? = nil) {
    let clean = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return }
    let targetID = providerID ?? activeProviderID
    if let idx = providers.firstIndex(where: { $0.id == targetID }) {
      providers[idx].selectedModel = clean
      if !providers[idx].cachedModels.contains(clean) {
        providers[idx].cachedModels.insert(clean, at: 0)
      }
    }
    persistProviders()
    if targetID == activeProviderID {
      updateSessionModel(
        model: clean,
        reasoningEffort: activeSession.reasoningEffort
      )
    }
  }

  func fetchModels(forProviderID providerID: String? = nil) async {
    let targetID = providerID ?? activeProviderID
    guard let idx = providers.firstIndex(where: { $0.id == targetID }) else { return }
    if engine == nil { await loadOrDownloadRuntime() }
    if runtime == nil { await attachRuntimeIfPossible() }
    guard let runtime else {
      modelsFetchMessage = "DSH 运行时尚未就绪，请稍后重试"
      modelsFetchIsError = true
      return
    }
    let provider = providers[idx]
    let key = Self.loadAPIKey(for: provider)
    fetchingModels = true
    modelsFetchMessage = ""
    modelsFetchIsError = false
    defer { fetchingModels = false }
    do {
      let list = try await runtime.discoverModels(
        apiProtocol: provider.apiProtocol,
        baseURL: provider.baseURL,
        apiKey: key
      )
      let ids = list.map(\.id)
      providers[idx].cachedModels = ids
      if providers[idx].selectedModel.isEmpty || (!ids.isEmpty && !ids.contains(providers[idx].selectedModel)) {
        if let first = ids.first {
          providers[idx].selectedModel = first
        }
      }
      persistProviders()
      if targetID == activeProviderID, !providers[idx].selectedModel.isEmpty {
        activeSession.model = providers[idx].selectedModel
        if providerCanRunLive(providers[idx]) {
          activeSession.provider = "deepseek"
        }
        syncTransport()
        runtime.selectModel(
          provider: resolvedRuntimeProviderID(),
          model: activeSession.model,
          reasoningEffort: activeSession.reasoningEffort.rawValue
        )
        Task { await persistActiveSession() }
      }
      modelsFetchMessage = ids.isEmpty ? "接口返回空模型列表，可手动输入模型名" : "已通过上游 DSH 拉取 \(ids.count) 个模型"
      modelsFetchIsError = ids.isEmpty
      Haptics.success()
    } catch {
      modelsFetchMessage = error.localizedDescription
      modelsFetchIsError = true
      Haptics.warning()
    }
  }

  private func resolvedRuntimeProviderID() -> String {
    activeProvider.id
  }

  private func buildProviderRuntimeConfigs() -> [HarnessProviderConfig] {
    providers.map { p in
      HarnessProviderConfig(
        id: p.id,
        name: p.name,
        baseURL: p.baseURL,
        apiProtocol: p.apiProtocol,
        apiKey: Self.loadAPIKey(for: p),
        models: p.cachedModels,
        selectedModel: p.selectedModel
      )
    }
  }

  static func shortModelDisplay(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != "auto" else { return "未选模型" }
    if let last = trimmed.split(separator: "/").last, !last.isEmpty {
      return String(last)
    }
    return trimmed
  }

  var activeModelDisplay: String {
    Self.shortModelDisplay(activeSession.model)
  }

  var runtimeSubtitle: String {
    if !hasKey {
      return "\(activeProvider.name) · 未配置密钥"
    }
    return "\(activeModelDisplay) · \(activeProvider.name)"
  }

  static var nativeToolSpecs: [HarnessToolSpec] {
    [
      HarnessToolSpec(
        name: "device_time",
        description: "查询当前本机日期、时间与时区",
        parameters: [:]
      ),
      HarnessToolSpec(
        name: "workspace_plan",
        description: "同步本会话的长程执行计划条，items 格式为 \"步骤名|pending|in_progress|done\"",
        parameters: [
          "items": AnySendable([
            "type": "array",
            "items": ["type": "string"],
            "description": "步骤列表",
            "required": true,
          ])
        ]
      ),
      HarnessToolSpec(
        name: "task_history",
        description: "读取本地 SQLite 任务账本中已核对的任务与回执",
        parameters: [:]
      ),
      HarnessToolSpec(
        name: "workspace_list",
        description: "列出本机沙箱工作区中的所有文件与大小。",
        parameters: [:]
      ),
      HarnessToolSpec(
        name: "workspace_read",
        description: "读取本机沙箱工作区中的文本文件内容。",
        parameters: [
          "path": AnySendable(["type": "string", "description": "工作区内的相对文件名，例如 notes.md", "required": true])
        ]
      ),
      HarnessToolSpec(
        name: "workspace_write",
        description: "在本机沙箱工作区创建或覆写文本文件（笔记、Markdown 报告、脚本等）。",
        parameters: [
          "path": AnySendable(["type": "string", "description": "工作区内的相对文件名，例如 report.md", "required": true]),
          "content": AnySendable(["type": "string", "description": "写入的完整 UTF-8 文本内容", "required": true]),
        ]
      ),
    ]
  }

  func bootIfNeeded() async {
    guard AppOperationMode.current == .embeddedAgent else { return }
    guard !booted else { return }
    booted = true
    let startModeGen = modeGeneration
    refreshKeyStatus()
    await reloadPersistence()
    guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else {
      booted = false
      return
    }
    await loadOrDownloadRuntime()
    guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else { return }
    if pairingFileReady && screen.isSupportedInThisBuild {
      Task { _ = try? await screen.connect() }
    }
  }

  /// Releases the embedded DeepSeek Harness JS runtime and settles all pending state
  /// when switching to standalone MCP Server mode.
  func suspendEmbeddedRuntime() async {
    modeGeneration &+= 1
    runtimeGeneration &+= 1
    pendingRuntimeRebuild = false
    runtimeInstallTask?.cancel()
    runtimeInstallTask = nil
    cancelWatchdogTask?.cancel()
    cancelWatchdogTask = nil
    clearAllConfirmations(notifyRuntime: false)

    if let existing = runtime {
      runtime = nil
      await existing.dispose()
    }
    engine = nil
    booted = false
    runtimeLoading = false

    // Reset coordinator, pending queue, waiters, and live background state so returning later is never stuck busy.
    runCoordinator = HarnessRunCoordinator(sessionId: activeSession.id)
    isRunning = false
    pendingImagesByMessageId.removeAll()
    pendingRawImagesByMessageId.removeAll()
    livePhaseText = ""

    let waiters = turnCompletionWaiters
    turnCompletionWaiters.removeAll()
    for w in waiters {
      w.resume(returning: "已切换至 MCP 服务模式，内置 Agent 已停止。")
    }

    AgentPiPHUD.shared.stop()
    let lease = takeHarnessKeepAliveLease()
    if AgentBridgeMonitor.shared.isLiveActivityRunning {
      AgentBridgeMonitor.shared.finishLocalRun(success: false, summary: "已切换至 MCP 服务模式") {
        if let lease { BackgroundKeepAlive.shared.release(reason: lease) }
      }
    } else if let lease {
      BackgroundKeepAlive.shared.release(reason: lease)
    }
  }

  func persistDefaults() {
    if let idx = providers.firstIndex(where: { $0.id == activeProviderID }) {
      providers[idx].baseURL = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
      providers[idx].apiProtocol = activeProtocol
      providers[idx].selectedModel = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
      if let data = try? JSONEncoder().encode(providers) {
        UserDefaults.standard.set(data, forKey: Self.providersDefaultsKey)
      }
    }
    UserDefaults.standard.set(apiBaseURL, forKey: "dsh.apiBaseURL")
    UserDefaults.standard.set(defaultModel, forKey: "dsh.defaultModel")
    UserDefaults.standard.set(defaultReasoningEffort.rawValue, forKey: "dsh.defaultReasoningEffort")
    UserDefaults.standard.set(defaultReasoningEffort.isEnabled, forKey: "dsh.defaultThinking")
    UserDefaults.standard.set(visionEnabled, forKey: "dsh.visionEnabled")
    UserDefaults.standard.set(defaultPermissionPreset, forKey: "dsh.defaultPermissionPreset")
    UserDefaults.standard.set(Self.toolPolicy(forDSHPreset: defaultPermissionPreset).rawValue, forKey: "dsh.defaultToolPolicy")
    UserDefaults.standard.set(defaultSystemPrompt, forKey: Self.defaultSystemPromptKey)
    UserDefaults.standard.set(
      HarnessSessionRecord.defaultSystemPromptVersion,
      forKey: Self.defaultSystemPromptVersionKey)
    refreshKeyStatus()
  }

  func refreshKeyStatus() {
    let p = activeProvider
    hasKey = providerCanRunLive(p)
    activeSession.provider = p.id
    syncTransport()
  }

  func reloadPersistence() async {
    if let journal = try? Local.journal(), let history = try? await journal.history() {
      receipts = history
    }
    if let store = try? Local.harnessStore(), var list = try? await store.list(limit: loadedUnpinnedLimit) {
      for idx in list.indices where HarnessSessionRecord.isLegacyDefaultSystemPrompt(list[idx].systemPrompt) {
        list[idx].systemPrompt = HarnessSessionRecord.defaultSystemPrompt
        try? await store.save(list[idx])
      }
      let filtered = list.filter { !deletedSessionIDs.contains($0.id) }
      sessions = filtered
      let total = (try? await store.count()) ?? filtered.count
      totalSessionCount = total
      hasMoreSessions = filtered.count < total
    }
    if HarnessSessionRecord.isLegacyDefaultSystemPrompt(activeSession.systemPrompt) {
      activeSession.systemPrompt = HarnessSessionRecord.defaultSystemPrompt
    }
  }

  func loadOrDownloadRuntime() async {
    guard AppOperationMode.current == .embeddedAgent else { return }
    let startModeGen = modeGeneration
    runtimeError = nil
    do {
      if let cached = try await Local.store.cached() {
        guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else { return }
        engine = cached
        await attachRuntimeIfPossible()
        return
      }
      guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else { return }
      if await installBundledRuntimeIfAvailable(startModeGen: startModeGen) {
        return
      }
      guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else { return }
      if Local.validateAddress(runtimeAddress).isUsable {
        await downloadRuntime(expectedModeGen: startModeGen)
      }
    } catch InstallError.corrupt {
      guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else { return }
      // Cached runtime belongs to an older app pin; prefer bundled runtime, else refresh from URL.
      if await installBundledRuntimeIfAvailable(startModeGen: startModeGen) {
        return
      }
      guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else { return }
      if Local.validateAddress(runtimeAddress).isUsable {
        await downloadRuntime(expectedModeGen: startModeGen)
      } else {
        runtimeError = InstallError.corrupt.localizedDescription
      }
    } catch {
      guard startModeGen == modeGeneration else { return }
      runtimeError = error.localizedDescription
    }
  }

  private func installBundledRuntimeIfAvailable(startModeGen: UInt64) async -> Bool {
    guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else {
      return true
    }
    guard let bundledURL = Local.bundledRuntimeURL else { return false }
    runtimeLoading = true
    runtimeError = nil
    defer {
      if startModeGen == modeGeneration {
        runtimeLoading = false
      }
    }
    runtimeInstallTask?.cancel()
    let task = Task<Engine, Error> {
      try await Local.store.installBundled(at: bundledURL)
    }
    runtimeInstallTask = task
    defer {
      if startModeGen == modeGeneration {
        runtimeInstallTask = nil
      }
    }
    do {
      let installed = try await task.value
      guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else {
        return true
      }
      engine = installed
      await attachRuntimeIfPossible()
      return true
    } catch is CancellationError {
      return true
    } catch {
      guard startModeGen == modeGeneration else { return true }
      runtimeError = error.localizedDescription
      return false
    }
  }

  func downloadRuntime(expectedModeGen: UInt64? = nil) async {
    guard AppOperationMode.current == .embeddedAgent else { return }
    let startModeGen = expectedModeGen ?? modeGeneration
    guard startModeGen == modeGeneration else { return }
    guard let url = URL(string: runtimeAddress.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      runtimeError = InstallError.address.localizedDescription
      return
    }
    runtimeLoading = true
    runtimeError = nil
    defer {
      if startModeGen == modeGeneration {
        runtimeLoading = false
      }
    }
    runtimeInstallTask?.cancel()
    let task = Task<Engine, Error> {
      try await Local.store.download(url)
    }
    runtimeInstallTask = task
    defer {
      if startModeGen == modeGeneration {
        runtimeInstallTask = nil
      }
    }
    do {
      let downloaded = try await task.value
      guard AppOperationMode.current == .embeddedAgent, startModeGen == modeGeneration else { return }
      engine = downloaded
      Haptics.success()
      await attachRuntimeIfPossible()
    } catch is CancellationError {
      return
    } catch {
      guard startModeGen == modeGeneration else { return }
      runtimeError = error.localizedDescription
      Haptics.warning()
    }
  }

  func attachRuntimeIfPossible(force: Bool = false) async {
    guard AppOperationMode.current == .embeddedAgent else { return }
    guard let engine else { return }
    if !force && runCoordinator.isRunning {
      pendingRuntimeRebuild = true
      showCommandNotice("配置已保存，将在当前任务结束后自动生效。", isError: false)
      return
    }
    pendingRuntimeRebuild = false
    cancelWatchdogTask?.cancel()
    cancelWatchdogTask = nil
    clearAllConfirmations(notifyRuntime: false)
    runtimeGeneration &+= 1
    let gen = runtimeGeneration
    if let existing = runtime {
      runtime = nil
      await existing.dispose()
    }
    guard gen == runtimeGeneration else { return }
    if HarnessSessionRecord.isLegacyDefaultSystemPrompt(activeSession.systemPrompt) {
      activeSession.systemPrompt = HarnessSessionRecord.defaultSystemPrompt
      Task { await persistActiveSession() }
    }
    let sessionCopy = activeSession
    let sid = sessionCopy.id
    let providerRoute = activeProvider.id
    let hub = DSHExtensionHub.shared
    var combinedTools: [HarnessToolSpec] = []
    if hub.iphoneDevicePluginEnabled {
      combinedTools.append(contentsOf: Self.nativeToolSpecs)
    }
    combinedTools.append(contentsOf: hub.mcpHarnessToolSpecs())
    let sessionAllowsWrite = sessionCopy.toolPolicy != .readOnly
    combinedTools.append(contentsOf: AppleDataSourceManager.shared.dshToolSpecs(allowWrite: sessionAllowsWrite))

    let config = HarnessSessionConfig(
      sessionId: sessionCopy.id,
      provider: providerRoute,
      model: sessionCopy.model,
      thinkingEnabled: sessionCopy.thinkingEnabled,
      reasoningEffort: sessionCopy.reasoningEffort.rawValue,
      systemPrompt: sessionCopy.systemPrompt,
      workspaceContext: buildWorkspaceContext(for: sessionCopy),
      tools: combinedTools,
      seedEventsJSON: sessionCopy.rawEventsJSON == "[]" ? nil : sessionCopy.rawEventsJSON,
      inheritedEventCount: sessionCopy.inheritedEventCount,
      isSeeded: sessionCopy.parentSessionId != nil,
      permissionPreset: sessionCopy.permissionPreset ?? Self.dshPreset(for: sessionCopy.toolPolicy),
      disabledPlugins: Array(disabledPluginIDs),
      workspaceRoot: DSHExtensionHub.workspaceDirectory.path,
      sessionStorageRoot: Local.sessionsDirectory.path,
      skills: hub.skillsPayload(),
      providers: buildProviderRuntimeConfigs(),
      enableIUARunner: hub.iphoneDevicePluginEnabled
    )
    do {
      let instance = try await HarnessRuntimeSession(
        engine: engine,
        config: config,
        toolExecutor: { [weak self] runId, name, argsJSON in
          guard let self else {
            return HarnessToolOutcome(output: "会话已释放", isError: true)
          }
          let isCurrent = await MainActor.run {
            !Task.isCancelled && self.runtimeGeneration == gen && self.activeSession.id == sid
          }
          guard isCurrent else {
            return HarnessToolOutcome(output: "会话已切换或已停止", isError: true)
          }
          return await self.executeTool(
            runId: runId,
            name: name,
            argumentsJSON: argsJSON,
            expectedSessionId: sid,
            expectedGeneration: gen
          )
        },
        onEvent: { [weak self] event in
          Task { @MainActor [weak self] in
            self?.handleLiveEvent(event, sessionId: sid, generation: gen)
          }
        }
      )
      guard gen == runtimeGeneration && sid == activeSession.id else {
        await instance.dispose()
        return
      }
      runtime = instance
      if !isRunning {
        releaseScreenControlIfNeeded()
      }
    } catch {
      if gen == runtimeGeneration {
        runtimeError = "无法启动 DSH 会话：\(error.localizedDescription)"
      }
    }
  }

  private func releaseScreenControlIfNeeded() {
    guard screen.state.isConnected, screenControlReleaseTask == nil else { return }
    screenControlReleaseTask = Task { @MainActor [weak self] in
      defer { self?.screenControlReleaseTask = nil }
      await self?.screen.releaseControlIfConnected()
    }
  }

  func loadMoreSessions() async {
    guard hasMoreSessions else { return }
    loadedUnpinnedLimit += 60
    await reloadPersistence()
  }

  func searchSessions(query: String) async -> [HarnessSessionRecord] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return sessions }
    guard let store = try? Local.harnessStore() else {
      return sessions.filter {
        $0.title.localizedCaseInsensitiveContains(q)
          || $0.lastMessagePreview.localizedCaseInsensitiveContains(q)
          || $0.turns.contains { $0.text.localizedCaseInsensitiveContains(q) }
      }
    }
    let hits = (try? await store.search(query: q, limit: 80)) ?? []
    return hits.filter { !deletedSessionIDs.contains($0.id) }
  }

  func startNewSession(persistCurrent: Bool = true) async {
    guard !sessionActionInFlight else { return }
    sessionActionInFlight = true
    defer { sessionActionInFlight = false }
    if isRunning { cancelRun() }
    releaseScreenControlIfNeeded()
    if persistCurrent {
      await persistActiveSession()
    }
    let fresh = HarnessSessionRecord(
      provider: activeProvider.id,
      model: defaultModel,
      thinkingEnabled: defaultReasoningEffort.isEnabled,
      reasoningEffort: defaultReasoningEffort,
      toolPolicy: Self.toolPolicy(forDSHPreset: defaultPermissionPreset),
      permissionPreset: defaultPermissionPreset,
      systemPrompt: defaultSystemPrompt
    )
    switchActiveSession(to: fresh)
    projections.permissionCurrent = defaultPermissionPreset
    await attachRuntimeIfPossible(force: true)
    Haptics.tap()
  }

  func openSession(_ record: HarnessSessionRecord) async {
    guard !sessionActionInFlight else { return }
    if record.id == activeSession.id { return }
    sessionActionInFlight = true
    defer { sessionActionInFlight = false }
    if isRunning { cancelRun() }
    releaseScreenControlIfNeeded()
    await persistActiveSession()
    switchActiveSession(to: record)
    projections.permissionCurrent = record.permissionPreset ?? Self.dshPreset(for: record.toolPolicy)
    await attachRuntimeIfPossible(force: true)
    Haptics.tap()
  }

  private func switchActiveSession(to next: HarnessSessionRecord) {
    KeyboardSender.clear()
    cancelWatchdogTask?.cancel()
    cancelWatchdogTask = nil
    pendingRuntimeRebuild = false
    clearAllConfirmations(notifyRuntime: false)
    if isRunning || AgentBridgeMonitor.shared.isLiveActivityRunning {
      AgentBridgeMonitor.shared.stopLiveActivity()
    }
    releaseHarnessKeepAliveNow()
    AgentPiPHUD.shared.stop()
    pendingImagesByMessageId.removeAll()
    pendingRawImagesByMessageId.removeAll()
    activeSession = next
    runCoordinator.resetForSession(next.id)
    isRunning = false
    livePhaseText = ""
    reasoningStartedAt = nil
    toolStartTimes.removeAll()
    activeRunToCallId.removeAll()
  }

  func deleteSession(_ id: String) async {
    guard !sessionActionInFlight else { return }
    sessionActionInFlight = true
    defer { sessionActionInFlight = false }
    deletedSessionIDs.insert(id)
    let wasInList = sessions.contains { $0.id == id }
    sessions.removeAll { $0.id == id }
    if wasInList {
      totalSessionCount = max(0, totalSessionCount - 1)
    }
    let deletingActive = activeSession.id == id
    if deletingActive {
      if isRunning { cancelRun() }
      releaseScreenControlIfNeeded()
      let fresh = HarnessSessionRecord(
        provider: activeProvider.id,
        model: defaultModel,
        thinkingEnabled: defaultReasoningEffort.isEnabled,
        reasoningEffort: defaultReasoningEffort,
        toolPolicy: Self.toolPolicy(forDSHPreset: defaultPermissionPreset),
        permissionPreset: defaultPermissionPreset,
        systemPrompt: defaultSystemPrompt
      )
      switchActiveSession(to: fresh)
      projections.permissionCurrent = defaultPermissionPreset
      await attachRuntimeIfPossible(force: true)
    }
    if let store = try? Local.harnessStore() {
      try? await store.delete(id: id)
      if let total = try? await store.count() {
        totalSessionCount = total
        hasMoreSessions = sessions.count < total
      }
    }
    try? FileManager.default.removeItem(at: Local.persistedSessionLogURL(for: id))
  }

  func deleteAllSessions() async {
    guard !sessionActionInFlight else { return }
    sessionActionInFlight = true
    defer { sessionActionInFlight = false }
    let ids = Set(sessions.map(\.id) + [activeSession.id])
    deletedSessionIDs.formUnion(ids)
    sessions.removeAll()
    totalSessionCount = 0
    hasMoreSessions = false
    if isRunning { cancelRun() }
    releaseScreenControlIfNeeded()
    let fresh = HarnessSessionRecord(
      provider: activeProvider.id,
      model: defaultModel,
      thinkingEnabled: defaultReasoningEffort.isEnabled,
      reasoningEffort: defaultReasoningEffort,
      toolPolicy: Self.toolPolicy(forDSHPreset: defaultPermissionPreset),
      permissionPreset: defaultPermissionPreset,
      systemPrompt: defaultSystemPrompt
    )
    switchActiveSession(to: fresh)
    projections.permissionCurrent = defaultPermissionPreset
    await attachRuntimeIfPossible(force: true)
    if let store = try? Local.harnessStore() {
      try? await store.deleteAll()
    }
    let dir = Local.sessionsDirectory
    if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
      for file in files where file.pathExtension == "jsonl" {
        try? FileManager.default.removeItem(at: file)
      }
    }
  }

  func renameSession(_ id: String, title: String) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if activeSession.id == id {
      activeSession.title = trimmed
      activeSession.titleLockedByUser = true
    }
    if let idx = sessions.firstIndex(where: { $0.id == id }) {
      sessions[idx].title = trimmed
      sessions[idx].titleLockedByUser = true
    }
    if let store = try? Local.harnessStore() {
      try? await store.rename(id: id, title: trimmed)
    }
  }

  func togglePinSession(_ id: String) async {
    let currentPinned: Bool = {
      if activeSession.id == id { return activeSession.isPinned }
      return sessions.first(where: { $0.id == id })?.isPinned ?? false
    }()
    let nextPinned = !currentPinned
    if activeSession.id == id {
      activeSession.isPinned = nextPinned
    }
    if let idx = sessions.firstIndex(where: { $0.id == id }) {
      sessions[idx].isPinned = nextPinned
      sessions.sort { lhs, rhs in
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        return lhs.updatedAt > rhs.updatedAt
      }
    }
    if let store = try? Local.harnessStore() {
      try? await store.setPinned(id: id, isPinned: nextPinned)
    }
    Haptics.tap()
  }

  func forkSession(atTurnId turnId: UUID? = nil) async {
    guard !isRunning else { return }
    releaseScreenControlIfNeeded()
    await persistActiveSession()
    let boundaryTurnIndex: Int
    if let turnId, let idx = activeSession.turns.firstIndex(where: { $0.id == turnId }) {
      boundaryTurnIndex = idx
    } else {
      boundaryTurnIndex = max(0, activeSession.turns.count - 1)
    }
    let prefixTurns =
      activeSession.turns.isEmpty ? [] : Array(activeSession.turns[...boundaryTurnIndex])
    let boundarySeq = prefixTurns.last(where: { $0.dshEndSeq != nil })?.dshEndSeq

    let seed: HarnessForkSeed
    if let runtime {
      seed = await runtime.forkSeed(boundarySeq: boundarySeq)
    } else {
      seed = HarnessForkSeed(seedEventsJSON: activeSession.rawEventsJSON, inheritedEventCount: 0)
    }

    let childTitle = activeSession.title.hasSuffix("（分支）")
      ? activeSession.title : "\(activeSession.title)（分支）"
    let child = HarnessSessionRecord(
      title: childTitle,
      provider: activeSession.provider,
      model: activeSession.model,
      thinkingEnabled: activeSession.thinkingEnabled,
      reasoningEffort: activeSession.reasoningEffort,
      toolPolicy: activeSession.toolPolicy,
      permissionPreset: activePermissionPreset,
      systemPrompt: activeSession.systemPrompt,
      parentSessionId: activeSession.id,
      forkedFromTitle: activeSession.title,
      inheritedEventCount: seed.inheritedEventCount,
      planItems: activeSession.planItems,
      turns: prefixTurns,
      rawEventsJSON: seed.seedEventsJSON
    )
    switchActiveSession(to: child)
    await persistActiveSession()
    await attachRuntimeIfPossible(force: true)
    Haptics.success()
  }

  func updateSessionModel(model: String, thinking: Bool) {
    let effort: HarnessReasoningEffort =
      thinking ? (activeSession.reasoningEffort.isEnabled ? activeSession.reasoningEffort : .high) : .off
    updateSessionModel(model: model, reasoningEffort: effort)
  }

  func updateSessionModel(
    model: String,
    reasoningEffort: HarnessReasoningEffort
  ) {
    activeSession.model = model
    activeSession.reasoningEffort = reasoningEffort
    activeSession.thinkingEnabled = reasoningEffort.isEnabled
    activeSession.provider = activeProvider.id
    let resolvedProvider = resolvedRuntimeProviderID()
    syncTransport()
    runtime?.selectModel(
      provider: resolvedProvider,
      model: model,
      reasoningEffort: reasoningEffort.rawValue
    )
    Task { await persistActiveSession() }
  }

  func editAndResend(turnId: UUID, newText: String) async {
    let clean = newText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, !isRunning else { return }
    guard let idx = activeSession.turns.firstIndex(where: { $0.id == turnId }) else { return }
    let priorAssistant = activeSession.turns[..<idx].last(where: { $0.role == .assistant && $0.dshEndSeq != nil })
    if let boundary = priorAssistant?.dshEndSeq, let runtime {
      let seed = await runtime.forkSeed(boundarySeq: boundary)
      activeSession.turns = Array(activeSession.turns[..<idx])
      activeSession.rawEventsJSON = seed.seedEventsJSON
      activeSession.inheritedEventCount = seed.inheritedEventCount
      try? FileManager.default.removeItem(at: Local.persistedSessionLogURL(for: activeSession.id))
      runCoordinator.resetForSession(activeSession.id)
      await attachRuntimeIfPossible(force: true)
    } else {
      activeSession.turns = Array(activeSession.turns[..<idx])
      activeSession.rawEventsJSON = "[]"
      activeSession.inheritedEventCount = 0
      try? FileManager.default.removeItem(at: Local.persistedSessionLogURL(for: activeSession.id))
      runCoordinator.resetForSession(activeSession.id)
      await attachRuntimeIfPossible(force: true)
    }
    await sendOrSteer(clean)
  }

  func updateSessionSystemPrompt(_ prompt: String) {
    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    activeSession.systemPrompt = trimmed.isEmpty ? HarnessSessionRecord.defaultSystemPrompt : trimmed
    Task {
      await persistActiveSession()
      if !isRunning {
        await attachRuntimeIfPossible()
      }
    }
  }

  @discardableResult
  func sendOrSteer(_ rawText: String, attachedImages: [Data] = []) async -> Bool {
    let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || !attachedImages.isEmpty else { return false }
    if engine == nil {
      await loadOrDownloadRuntime()
    }
    if runtime == nil {
      await attachRuntimeIfPossible()
    }

    // Route real upstream DSH slash commands (/plan, /goal, /compact, /permission, ...) directly to ctx.commands!
    if text.hasPrefix("/") && attachedImages.isEmpty {
      guard runtime != nil else {
        showCommandNotice("运行环境尚未就绪，暂无法执行命令。", isError: true)
        Haptics.warning()
        return false
      }
      await runSlashCommand(text)
      return true
    }

    // Compress attached images for native upstream ImageBlock + AttachmentStore pipeline
    var encodedImages: [HarnessAttachedImage] = []
    if !attachedImages.isEmpty {
      for imgData in attachedImages.prefix(4) {
        if let compressed = OnDeviceScreenProcessor.compressJPEG(
          imageData: imgData, region: nil, maxDim: 1280, quality: 0.78)
        {
          encodedImages.append(
            HarnessAttachedImage(
              base64: compressed.jpeg.base64EncodedString(),
              mediaType: "image/jpeg",
              width: compressed.width,
              height: compressed.height
            ))
        }
      }
    }
    let displayText: String = {
      if encodedImages.isEmpty { return text }
      let tag = "[附带 \(encodedImages.count) 张图片]"
      return text.isEmpty ? tag : "\(text)\n\n\(tag)"
    }()

    let result = runCoordinator.submitMessage(
      text: text,
      displayText: displayText,
      imageCount: encodedImages.count,
      hasKey: hasKey,
      runtimeReady: runtime != nil,
      thinkingEnabled: activeSession.thinkingEnabled,
      turns: &activeSession.turns
    )
    if result.accepted {
      if activeSession.turns.filter({ $0.role == .user }).count <= 1 && activeSession.title == "新对话" {
        activeSession.title = Self.deriveTitle(from: text.isEmpty ? "图片对话" : text)
      }
      if !encodedImages.isEmpty, let latestPending = runCoordinator.pendingMessages.last {
        pendingImagesByMessageId[latestPending.id] = encodedImages
        pendingRawImagesByMessageId[latestPending.id] = Array(attachedImages.prefix(4))
      }
      activeSession.updatedAt = .now
      isRunning = runCoordinator.isRunning
      Haptics.tap()
    }
    executeCoordinatorActions(
      result.actions,
      immediateImages: encodedImages,
      sessionId: activeSession.id,
      generation: runtimeGeneration
    )
    return result.accepted
  }

  func interruptAndSendPending() {
    let actions = runCoordinator.interruptAndSendPending(
      thinkingEnabled: activeSession.thinkingEnabled,
      turns: &activeSession.turns
    )
    isRunning = runCoordinator.isRunning
    livePhaseText = runCoordinator.phase.statusLabel
    executeCoordinatorActions(
      actions,
      sessionId: activeSession.id,
      generation: runtimeGeneration
    )
    Haptics.tap()
  }

  private func appendRecoveredDraft(text: String, images: [Data]) {
    if !images.isEmpty {
      recoveredDraftImages.append(contentsOf: images)
    }
    if !text.isEmpty {
      if let existing = recoveredDraftText, !existing.isEmpty {
        recoveredDraftText = existing + "\n" + text
      } else {
        recoveredDraftText = text
      }
    }
  }

  func revokePendingMessage(id: UUID) {
    if let removed = runCoordinator.revokePendingMessage(id: id) {
      pendingImagesByMessageId.removeValue(forKey: id)
      let rawImgs = pendingRawImagesByMessageId.removeValue(forKey: id) ?? []
      appendRecoveredDraft(text: removed.text, images: rawImgs)
      Haptics.tap()
    }
  }

  func consumeRecoveredDraft(maxImages: Int = 4) -> (text: String?, images: [Data], remainingImageCount: Int) {
    let draft = recoveredDraftText
    recoveredDraftText = nil
    let cap = max(0, maxImages)
    let taken = Array(recoveredDraftImages.prefix(cap))
    recoveredDraftImages.removeFirst(min(cap, recoveredDraftImages.count))
    return (draft, taken, recoveredDraftImages.count)
  }

  func togglePlanItemStatus(_ itemId: String) {
    guard let idx = activeSession.planItems.firstIndex(where: { $0.id == itemId }) else { return }
    let next: HarnessPlanItem.Status =
      switch activeSession.planItems[idx].status {
      case .pending: .inProgress
      case .inProgress: .done
      case .done: .pending
      }
    activeSession.planItems[idx].status = next
    runtime?.setWorkspaceContext(buildWorkspaceContext(for: activeSession))
    Haptics.tap()
    Task { await persistActiveSession() }
  }

  func retryLastTurn() async {
    guard !isRunning else { return }
    guard let lastUser = activeSession.turns.last(where: { $0.role == .user && !$0.isSteer }) else {
      return
    }
    let cleaned = lastUser.text.replacingOccurrences(
      of: #"\n*\[\s*附带\s+\d+\s+张图片\s*\]\s*$"#,
      with: "",
      options: .regularExpression
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return }
    await editAndResend(turnId: lastUser.id, newText: cleaned)
  }

  func runSlashCommand(_ line: String) async {
    if engine == nil { await loadOrDownloadRuntime() }
    if runtime == nil { await attachRuntimeIfPossible() }
    guard let runtime else { return }
    let res = await runtime.runCommand(line)
    if res.kind == "unmatched" {
      showCommandNotice("未找到命令：\(line.split(separator: " ").first.map(String.init) ?? line)", isError: true)
      return
    }
    let summary = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
    showCommandNotice(summary.isEmpty ? "已执行 \(line)" : summary, isError: res.kind == "error")
    projections = await runtime.projections()
    if res.kind == "success" { Haptics.success() } else { Haptics.warning() }
  }

  func togglePlanMode() async {
    let currentlyOn = projections.planMode.active || projections.planMode.pending
    await runSlashCommand(currentlyOn ? "/plan off" : "/plan")
  }

  func switchPermissionPreset(_ presetId: String) async {
    activeSession.permissionPreset = presetId
    activeSession.toolPolicy = Self.toolPolicy(forDSHPreset: presetId)
    projections.permissionCurrent = presetId
    if runtime == nil { await attachRuntimeIfPossible() }
    if let runtime {
      let ok = await runtime.setPermissionPreset(presetId)
      if ok {
        projections = await runtime.projections()
        runtime.setWorkspaceContext(buildWorkspaceContext(for: activeSession))
        await persistActiveSession()
        showCommandNotice("权限档位已切换至 \(Self.permissionLabel(for: presetId))", isError: false)
        Haptics.success()
      } else {
        showCommandNotice("切换权限档位失败：\(presetId)", isError: true)
        Haptics.warning()
      }
    } else {
      await persistActiveSession()
      showCommandNotice("权限档位已切换至 \(Self.permissionLabel(for: presetId))", isError: false)
      Haptics.success()
    }
  }

  func togglePlugin(id: String, enabled: Bool) async {
    if enabled {
      disabledPluginIDs.remove(id)
    } else {
      disabledPluginIDs.insert(id)
    }
    UserDefaults.standard.set(Array(disabledPluginIDs), forKey: "dsh.disabledPlugins")
    if let runtime {
      plugins = await runtime.setPluginEnabled(id: id, enabled: enabled)
      projections = await runtime.projections()
    }
  }

  func answerDSHApproval(allow: Bool) {
    guard let prompt = activeApprovalPrompt else { return }
    let validGen = activeApprovalGeneration == runtimeGeneration && activeApprovalSessionId == activeSession.id
    activeApprovalPrompt = nil
    AgentBridgeMonitor.shared.cancelAllLocalApprovals()
    guard validGen else { return }
    runCoordinator.handleConfirmationResolved(sessionId: activeSession.id)
    livePhaseText = runCoordinator.phase.statusLabel
    runtime?.resolveApproval(id: prompt.id, outcome: allow ? "allowed-once" : "rejected")
  }

  func submitDSHQuestionAnswer(_ answers: [[String: Any]]) {
    guard let prompt = activeQuestionPrompt else { return }
    let validGen = activeQuestionGeneration == runtimeGeneration && activeQuestionSessionId == activeSession.id
    activeQuestionPrompt = nil
    guard validGen else { return }
    runCoordinator.handleConfirmationResolved(sessionId: activeSession.id)
    livePhaseText = runCoordinator.phase.statusLabel
    let payload: [String: Any] = ["answers": answers]
    if let data = try? JSONSerialization.data(withJSONObject: payload),
      let json = String(data: data, encoding: .utf8)
    {
      runtime?.resolveQuestion(id: prompt.id, answersJSON: json, cancelled: false)
    }
  }

  func cancelDSHQuestion() {
    guard let prompt = activeQuestionPrompt else { return }
    let validGen = activeQuestionGeneration == runtimeGeneration && activeQuestionSessionId == activeSession.id
    activeQuestionPrompt = nil
    guard validGen else { return }
    runCoordinator.handleConfirmationResolved(sessionId: activeSession.id)
    livePhaseText = runCoordinator.phase.statusLabel
    runtime?.resolveQuestion(id: prompt.id, answersJSON: "{}", cancelled: true)
  }

  private func showCommandNotice(_ text: String, isError: Bool) {
    commandNotice = text
    commandNoticeIsError = isError
    let snapshot = text
    Task {
      try? await Task.sleep(for: .seconds(4))
      if commandNotice == snapshot {
        commandNotice = ""
      }
    }
  }

  static func dshPreset(for policy: HarnessToolPolicy) -> String {
    switch policy {
    case .readOnly: return "read-only"
    case .confirmWrites: return "workspace-write"
    case .auto: return "danger-full-access"
    }
  }

  static func toolPolicy(forDSHPreset presetId: String) -> HarnessToolPolicy {
    switch presetId {
    case "read-only": return .readOnly
    case "danger-full-access", "auto": return .auto
    default: return .confirmWrites
    }
  }

  static func permissionLabel(for id: String) -> String {
    switch id {
    case "read-only": return "只读"
    case "workspace-write": return "确认写入"
    case "auto": return "智能风控"
    case "danger-full-access": return "全自动"
    default: return id
    }
  }

  static func permissionDescription(for id: String) -> String {
    switch id {
    case "read-only": return "仅读取分析，禁止修改文件、写入提醒与控屏操作。"
    case "workspace-write": return "常规读取自动放行，由 DSH 权限组对写入与敏感操作进行审批。"
    case "auto": return "由 DSH 内置智能风控自动评估操作风险，高风险时再请求人工确认。"
    case "danger-full-access": return "由 DSH 自动放行全部工具调用，不再弹窗确认。"
    default: return "由 DSH 内置权限组统一审批管理工具调用。"
    }
  }

  private func pruneOrphanedPendingImages() {
    let liveIds = Set(runCoordinator.pendingMessages.map(\.id))
    pendingImagesByMessageId = pendingImagesByMessageId.filter { liveIds.contains($0.key) }
    pendingRawImagesByMessageId = pendingRawImagesByMessageId.filter { liveIds.contains($0.key) }
  }

  func cancelRun() {
    KeyboardSender.clear()
    let actions = runCoordinator.requestCancel(preservePendingForAfterCancel: false)
    isRunning = runCoordinator.isRunning
    clearAllConfirmations(notifyRuntime: true)
    AgentPiPHUD.shared.stop()
    livePhaseText = runCoordinator.phase.isActive ? runCoordinator.phase.statusLabel : ""
    releaseScreenControlIfNeeded()
    if actions.isEmpty {
      runtime?.cancel()
      let lease = takeHarnessKeepAliveLease()
      AgentBridgeMonitor.shared.finishLocalRun(success: false, summary: "已手动停止") {
        if let lease { BackgroundKeepAlive.shared.release(reason: lease) }
      }
    } else {
      AgentBridgeMonitor.shared.updateLocalPhase("正在停止…")
      executeCoordinatorActions(actions, sessionId: activeSession.id, generation: runtimeGeneration)
    }
    Haptics.warning()
  }

  private func clearAllConfirmations(notifyRuntime: Bool) {
    if let cont = approvalContinuation {
      approvalContinuation = nil
      pendingApproval = nil
      cont.resume(returning: false)
    } else {
      pendingApproval = nil
    }
    if let prompt = activeApprovalPrompt {
      activeApprovalPrompt = nil
      if notifyRuntime && activeApprovalGeneration == runtimeGeneration
        && activeApprovalSessionId == activeSession.id
      {
        runtime?.resolveApproval(id: prompt.id, outcome: "cancelled")
      }
    }
    if let prompt = activeQuestionPrompt {
      activeQuestionPrompt = nil
      if notifyRuntime && activeQuestionGeneration == runtimeGeneration
        && activeQuestionSessionId == activeSession.id
      {
        runtime?.resolveQuestion(id: prompt.id, answersJSON: "{}", cancelled: true)
      }
    }
    AgentBridgeMonitor.shared.cancelAllLocalApprovals()
  }

  private func startCancelWatchdog(expectedSessionId: String, expectedGeneration: UInt64) {
    cancelWatchdogTask?.cancel()
    cancelWatchdogTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(4))
      guard let self, !Task.isCancelled else { return }
      guard self.runtimeGeneration == expectedGeneration && self.activeSession.id == expectedSessionId else {
        return
      }
      let actions = self.runCoordinator.handleWatchdogTimeout(
        sessionId: expectedSessionId,
        turns: &self.activeSession.turns
      )
      guard !actions.isEmpty else { return }
      self.executeCoordinatorActions(
        actions,
        sessionId: expectedSessionId,
        generation: expectedGeneration
      )
    }
  }

  private func executeCoordinatorActions(
    _ actions: [HarnessCoordinatorAction],
    immediateImages: [HarnessAttachedImage] = [],
    sessionId: String,
    generation: UInt64
  ) {
    for action in actions {
      switch action {
      case .rejectSubmission(let reason):
        showCommandNotice(reason, isError: true)
        Haptics.warning()

      case .dispatchFollowup(let pendingIds, let text):
        var combinedImages = immediateImages
        for pid in pendingIds {
          if let stored = pendingImagesByMessageId.removeValue(forKey: pid) {
            combinedImages.append(contentsOf: stored)
          }
          pendingRawImagesByMessageId.removeValue(forKey: pid)
        }
        isRunning = runCoordinator.isRunning
        livePhaseText = runCoordinator.phase.statusLabel
        reasoningStartedAt = nil
        toolStartTimes.removeAll()
        activeRunToCallId.removeAll()
        runtime?.setWorkspaceContext(buildWorkspaceContext(for: activeSession))
        runtime?.followup(text, images: combinedImages)

      case .dispatchSteer(_, let text):
        isRunning = runCoordinator.isRunning
        livePhaseText = runCoordinator.phase.statusLabel
        runtime?.steer(text)

      case .cancelUpstreamRun(let startWatchdog):
        clearAllConfirmations(notifyRuntime: true)
        AgentPiPHUD.shared.stop()
        AgentBridgeMonitor.shared.updateLocalPhase("正在停止…")
        runtime?.cancel()
        releaseScreenControlIfNeeded()
        if startWatchdog {
          startCancelWatchdog(expectedSessionId: sessionId, expectedGeneration: generation)
        }

      case .cancelWatchdog:
        cancelWatchdogTask?.cancel()
        cancelWatchdogTask = nil

      case .isolateWedgedRuntime(let reason):
        cancelWatchdogTask?.cancel()
        cancelWatchdogTask = nil
        clearAllConfirmations(notifyRuntime: false)
        // Bump generation FIRST so all late events/callbacks from the wedged runtime are ignored.
        runtimeGeneration &+= 1
        let isolatedGen = runtimeGeneration
        let staleRuntime = runtime
        runtime = nil
        if let staleRuntime {
          Task { await staleRuntime.dispose() }
        }
        AgentPiPHUD.shared.stop()
        releaseScreenControlIfNeeded()
        AgentBridgeMonitor.shared.finishLocalRun(success: false, summary: reason) { [weak self] in
          guard self?.runCoordinator.isRunning != true else { return }
          BackgroundKeepAlive.shared.release(reason: "harness-run")
        }
        isRunning = false
        livePhaseText = ""
        showCommandNotice(reason, isError: true)
        let targetSessionId = activeSession.id
        Task { @MainActor [weak self] in
          guard let self,
            self.activeSession.id == targetSessionId,
            self.runtimeGeneration == isolatedGen
          else { return }
          await self.persistActiveSession()
          guard self.activeSession.id == targetSessionId,
            self.runtimeGeneration == isolatedGen
          else { return }
          await self.attachRuntimeIfPossible(force: true)
          let expectedReattachedGen = isolatedGen &+ 1
          guard self.activeSession.id == targetSessionId,
            self.runtimeGeneration == expectedReattachedGen,
            !self.runCoordinator.isRunning,
            self.runtime != nil
          else { return }
          let drainActions = self.runCoordinator.drainPendingAfterRuntimeReset(
            thinkingEnabled: self.activeSession.thinkingEnabled,
            turns: &self.activeSession.turns
          )
          if !drainActions.isEmpty {
            self.executeCoordinatorActions(
              drainActions,
              sessionId: targetSessionId,
              generation: self.runtimeGeneration
            )
          }
          self.pruneOrphanedPendingImages()
        }

      case .restoreDraft(let pendingIds, let text, let notice):
        var restoredImages: [Data] = []
        for pid in pendingIds {
          pendingImagesByMessageId.removeValue(forKey: pid)
          if let rawImgs = pendingRawImagesByMessageId.removeValue(forKey: pid) {
            restoredImages.append(contentsOf: rawImgs)
          }
        }
        appendRecoveredDraft(text: text, images: restoredImages)
        showCommandNotice(notice, isError: false)

      case .showNotice(let text, let isError):
        showCommandNotice(text, isError: isError)
      }
    }
  }

  /// Runs a prompt directly on the iPhone local Harness (called by Siri / Action Button when offline or in local mode).
  func runOneShotFromSiri(prompt: String, timeoutSeconds: Double = 9.0) async -> String {
    guard AppOperationMode.current == .embeddedAgent else {
      return "TapSeek 当前处于「MCP 服务」模式，内置 Agent 已关闭。如需本机 Siri 执行，请在设置中切回「内置 Agent」模式。"
    }
    await bootIfNeeded()
    if isRunning {
      return "本机 Agent 正在执行其他任务，请稍后再试。"
    }
    await sendOrSteer(prompt)
    guard isRunning else {
      let last = activeSession.turns.last(where: { $0.role == .assistant })?.text ?? ""
      return last.isEmpty ? (runtimeError ?? "本机 Agent 尚未就绪，请先打开 TapSeek 下载运行包。") : last
    }

    return await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
      self.turnCompletionWaiters.append(cont)
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
        guard let self, !self.turnCompletionWaiters.isEmpty else { return }
        let pending = self.turnCompletionWaiters
        self.turnCompletionWaiters.removeAll()
        for w in pending {
          w.resume(returning: "本机 Agent 已在后台继续执行，可通过灵动岛查看进度。")
        }
      }
    }
  }

  func resolvePendingApproval(_ approved: Bool) {
    if let cont = approvalContinuation {
      let validGen = localApprovalGeneration == runtimeGeneration && localApprovalSessionId == activeSession.id
      approvalContinuation = nil
      pendingApproval = nil
      Haptics.tap()
      if validGen {
        runCoordinator.handleConfirmationResolved(sessionId: activeSession.id)
        livePhaseText = runCoordinator.phase.statusLabel
      }
      cont.resume(returning: validGen ? approved : false)
    } else if let pending = AgentBridgeMonitor.shared.pendingApproval,
      pending.approval_id.hasPrefix("local_")
    {
      AgentBridgeMonitor.shared.deliverLocalApproval(approvalID: pending.approval_id, allow: approved)
    }
  }

  // MARK: - Live DSH Event Handling

  private func handleLiveEvent(_ event: HarnessLiveEvent, sessionId: String, generation: UInt64) {
    guard generation == runtimeGeneration && sessionId == activeSession.id else { return }

    switch event {
    case .ready(_, _, let eventCount):
      // If the app crashed mid-turn previously, upstream `ctx.agents.resume()` already
      // repaired `<id>.jsonl` with `interruptedTurnClosers`; clear any stale `.streaming` UI marker.
      if let lastIdx = activeSession.turns.indices.last,
        activeSession.turns[lastIdx].status == .streaming
      {
        activeSession.turns[lastIdx].status = .aborted
        if activeSession.turns[lastIdx].errorMessage == nil {
          activeSession.turns[lastIdx].errorMessage = "上次运行意外中断，已由 DSH 持久化日志自动修复并可继续对话。"
        }
      }
      if eventCount > 0 {
        Task {
          await finalizeActiveTurnSnapshot(expectedSessionId: sessionId, expectedGeneration: generation)
        }
      }
      if !isRunning {
        releaseScreenControlIfNeeded()
      }
    case .inboxSpliced(let target, let start, let inserted, let removedCount, let outcome, _):
      runCoordinator.handleInboxSpliced(
        sessionId: sessionId,
        target: target,
        start: start,
        inserted: inserted,
        removedCount: removedCount,
        outcome: outcome
      )
    case .userMessageCommitted(let id, let text, let sourceKind, let seq):
      runCoordinator.handleUserMessageCommitted(
        sessionId: sessionId,
        messageId: id,
        text: text,
        sourceKind: sourceKind,
        seq: seq,
        turns: &activeSession.turns
      )
      activeSession.updatedAt = .now
      livePhaseText = runCoordinator.phase.statusLabel
    case .statusChanged(let running):
      // Snapshot the just-completed assistant turn BEFORE `handleStatusChanged` can drain
      // locally queued followups and append a new empty streaming placeholder for the next turn!
      let completedTurnBeforeDrain = running
        ? nil
        : activeSession.turns.last(where: { $0.role == .assistant })

      let actions = runCoordinator.handleStatusChanged(
        sessionId: sessionId,
        running: running,
        thinkingEnabled: activeSession.thinkingEnabled,
        turns: &activeSession.turns
      )
      isRunning = runCoordinator.isRunning
      if running {
        let title = activeSession.title.isEmpty ? "TapSeek" : activeSession.title
        _ = acquireHarnessKeepAlive(title: title, subtitle: "正在规划步骤…")
      } else {
        clearAllConfirmations(notifyRuntime: false)
        livePhaseText = runCoordinator.phase.statusLabel
        releaseScreenControlIfNeeded()
        let finalText = completedTurnBeforeDrain?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ok = completedTurnBeforeDrain?.status == .completed
          || (completedTurnBeforeDrain?.status == .streaming && !finalText.isEmpty)
        if !runCoordinator.isRunning {
          let lease = takeHarnessKeepAliveLease()
          AgentBridgeMonitor.shared.finishLocalRun(success: ok, summary: finalText) {
            if let lease { BackgroundKeepAlive.shared.release(reason: lease) }
          }
        }
        let waiters = turnCompletionWaiters
        turnCompletionWaiters.removeAll()
        for w in waiters { w.resume(returning: finalText) }
        Task {
          await finalizeActiveTurnSnapshot(expectedSessionId: sessionId, expectedGeneration: generation)
        }
      }
      if !actions.isEmpty {
        executeCoordinatorActions(actions, sessionId: sessionId, generation: generation)
      }
      if !running {
        pruneOrphanedPendingImages()
        if !runCoordinator.isRunning && pendingRuntimeRebuild {
          pendingRuntimeRebuild = false
          Task { @MainActor [weak self] in
            guard let self, !self.runCoordinator.isRunning else { return }
            await self.attachRuntimeIfPossible(force: true)
          }
        }
      }
    case .turnStarted:
      runCoordinator.handleTurnStarted(
        sessionId: sessionId,
        thinkingEnabled: activeSession.thinkingEnabled
      )
      isRunning = runCoordinator.isRunning
      let title = activeSession.title.isEmpty ? "TapSeek" : activeSession.title
      let existingSteps = activeSession.planItems.map(\.title)
      let firstActive = activeSession.planItems.firstIndex(where: { $0.status == .inProgress })
        ?? activeSession.planItems.firstIndex(where: { $0.status == .pending }) ?? 0
      _ = acquireHarnessKeepAlive(title: title, subtitle: "正在分析任务…")
      AgentBridgeMonitor.shared.beginLocalRun(
        goal: title, existingSteps: existingSteps, existingIndex: firstActive)
    case .stepStarted(_, let step):
      runCoordinator.handleStepStarted(
        sessionId: sessionId,
        step: step,
        thinkingEnabled: activeSession.thinkingEnabled,
        turns: &activeSession.turns
      )
      if step > 1 {
        livePhaseText = activeSession.thinkingEnabled ? "思考第 \(step) 步…" : "继续生成…"
        AgentBridgeMonitor.shared.updateLocalPhase("正在思考第 \(step) 步…")
      }
    case .reasoningDelta(let delta):
      if reasoningStartedAt == nil {
        reasoningStartedAt = Date()
        if !AgentBridgeMonitor.shared.liveAction.contains("第") {
          AgentBridgeMonitor.shared.updateLocalPhase("深度思考中…")
        }
      }
      livePhaseText = "思考中…"
      var latestReasoning = ""
      if let idx = runCoordinator.handleReasoningDelta(
        sessionId: sessionId,
        delta: delta,
        turns: &activeSession.turns
      ) {
        let turn = activeSession.turns[idx]
        if case .reasoning(_, let segText, _) = turn.segments.last {
          latestReasoning = segText
        } else {
          latestReasoning = turn.reasoning
        }
        activeSession.updatedAt = .now
      }
      let thoughtSnippet = Self.extractLiveThoughtSnippet(from: latestReasoning)
      if !thoughtSnippet.isEmpty {
        AgentBridgeMonitor.shared.updateLocalThought(thoughtSnippet)
      }
    case .textDelta(let delta):
      var reasoningElapsed: Int?
      if let start = reasoningStartedAt {
        reasoningElapsed = max(100, Int(Date().timeIntervalSince(start) * 1000))
        reasoningStartedAt = nil
        AgentBridgeMonitor.shared.updateLocalPhase("整理回复中…")
      }
      livePhaseText = "输出中…"
      var latestText = ""
      if let idx = runCoordinator.handleTextDelta(
        sessionId: sessionId,
        delta: delta,
        reasoningElapsedMs: reasoningElapsed,
        turns: &activeSession.turns
      ) {
        let turn = activeSession.turns[idx]
        if case .text(_, let segText) = turn.segments.last {
          latestText = segText
        } else {
          latestText = turn.text
        }
        activeSession.updatedAt = .now
      }
      let textSnippet = Self.extractLiveThoughtSnippet(from: latestText)
      if !textSnippet.isEmpty {
        AgentBridgeMonitor.shared.updateLocalThought(textSnippet)
      }
    case .toolCallDeclared(let id, let name, let argsJSON):
      var reasoningElapsed: Int?
      if let start = reasoningStartedAt {
        reasoningElapsed = max(100, Int(Date().timeIntervalSince(start) * 1000))
        reasoningStartedAt = nil
      }
      let summary = Self.toolRunningSummary(name: name, argsJSON: argsJSON)
      livePhaseText = summary
      toolStartTimes[id] = Date()
      if name != "workspace_plan" {
        AgentBridgeMonitor.shared.recordLocalToolStarted(
          stepTitle: Self.toolChecklistStepTitle(name: name, argsJSON: argsJSON),
          liveSummary: summary
        )
      }
      _ = runCoordinator.handleToolDeclared(
        sessionId: sessionId,
        call: HarnessToolCall(
          id: id,
          name: name,
          argumentsJSON: argsJSON,
          status: .running,
          summary: summary
        ),
        reasoningElapsedMs: reasoningElapsed,
        turns: &activeSession.turns
      )
      activeSession.updatedAt = .now
    case .toolExecuting(let runId, let name, _):
      livePhaseText = "执行 \(name)…"
      if let idx = currentAssistantTurnIndex(),
        let call = activeSession.turns[idx].toolCalls.last(where: { $0.name == name && $0.status == .running })
      {
        activeRunToCallId[runId] = call.id
      }
    case .toolFinished(let callId, let name, let output, let isError):
      let elapsed = toolStartTimes.removeValue(forKey: callId).map {
        max(1, Int(Date().timeIntervalSince($0) * 1000))
      }
      var hasActiveTool = false
      updateCurrentAssistantTurn { turn in
        if let tIdx = turn.toolCalls.firstIndex(where: { $0.id == callId })
          ?? turn.toolCalls.lastIndex(where: { $0.name == name })
        {
          turn.toolCalls[tIdx].output = output
          turn.toolCalls[tIdx].durationMs = elapsed
          if isError {
            turn.toolCalls[tIdx].status = output.contains("拒绝") ? .denied : .failed
          } else {
            turn.toolCalls[tIdx].status = .succeeded
          }
          turn.toolCalls[tIdx].summary = Self.toolFinishedSummary(
            name: name, output: output, isError: isError)
        }
        hasActiveTool = turn.toolCalls.contains(where: {
          $0.status == .running || $0.status == .awaitingApproval
        })
      }
      runCoordinator.handleToolFinished(sessionId: sessionId, hasOtherActiveTools: hasActiveTool)
      if !hasActiveTool {
        livePhaseText = "思考下一步…"
      }
      if name != "workspace_plan" {
        AgentBridgeMonitor.shared.recordLocalToolFinished(succeeded: !isError)
      }
      Task { await persistActiveSession() }
    case .usage(let usage):
      updateCurrentAssistantTurn { turn in
        if var existing = turn.usage {
          existing.inputTokens += usage.inputTokens
          existing.outputTokens += usage.outputTokens
          existing.totalTokens = (existing.totalTokens ?? 0) + usage.effectiveTotal
          if let r = usage.reasoningTokens {
            existing.reasoningTokens = (existing.reasoningTokens ?? 0) + r
          }
          turn.usage = existing
        } else {
          turn.usage = usage
        }
      }
    case .turnEnded(_, let kind, let endSeq, let errMsg):
      var reasoningElapsed: Int?
      if let start = reasoningStartedAt {
        reasoningElapsed = max(100, Int(Date().timeIntervalSince(start) * 1000))
        reasoningStartedAt = nil
      }
      runCoordinator.handleTurnEnded(
        sessionId: sessionId,
        kind: kind,
        endSeq: endSeq,
        errorMessage: errMsg,
        reasoningElapsedMs: reasoningElapsed,
        turns: &activeSession.turns
      )
      activeSession.updatedAt = .now
      if kind == "completed" { Haptics.success() }
      releaseScreenControlIfNeeded()
      Task { await persistActiveSession() }
    case .projectionsUpdated(let snap):
      projections = snap
      if !snap.todos.isEmpty {
        activeSession.planItems = snap.todos
        if runCoordinator.isRunning {
          let firstActive = snap.todos.firstIndex(where: { $0.status == .inProgress })
            ?? snap.todos.firstIndex(where: { $0.status == .pending })
            ?? max(0, snap.todos.count - 1)
          // Keep Live Activity in "running" until `finishLocalRun` confirms the entire run completed.
          AgentBridgeMonitor.shared.publishLocalPlan(
            goal: activeSession.title.isEmpty ? "TapSeek" : activeSession.title,
            steps: snap.todos.map(\.title),
            currentIndex: firstActive,
            status: "running"
          )
        }
      }
    case .pluginsUpdated(let list):
      plugins = list
    case .approvalRequested(let prompt):
      activeApprovalPrompt = prompt
      activeApprovalGeneration = generation
      activeApprovalSessionId = sessionId
      runCoordinator.handleConfirmationRequested(sessionId: sessionId, kind: .toolApproval)
      livePhaseText = runCoordinator.phase.statusLabel
      if UIApplication.shared.applicationState != .active || AgentBridgeMonitor.shared.isLiveActivityRunning {
        Task { @MainActor [weak self] in
          let allow = await AgentBridgeMonitor.shared.requestLocalApproval(
            action: "审批 \(prompt.toolName)",
            detail: prompt.displayReason.isEmpty ? "允许 Agent 执行 \(prompt.toolName)？" : prompt.displayReason,
            risk: "high"
          )
          guard let self,
            self.runtimeGeneration == generation,
            self.activeSession.id == sessionId,
            self.activeApprovalPrompt?.id == prompt.id
          else { return }
          self.answerDSHApproval(allow: allow)
        }
      }
    case .userQuestionRequested(let prompt):
      activeQuestionPrompt = prompt
      activeQuestionGeneration = generation
      activeQuestionSessionId = sessionId
      runCoordinator.handleConfirmationRequested(
        sessionId: sessionId,
        kind: prompt.isPlanReview ? .planReview : .userQuestion
      )
      livePhaseText = runCoordinator.phase.statusLabel
    case .sessionTitleUpdated(let title):
      let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
      if !clean.isEmpty && !activeSession.titleLockedByUser {
        activeSession.title = clean
        AgentBridgeMonitor.shared.updateLocalGoalTitle(clean)
        Task { await persistActiveSession() }
      }
    case .error(let message):
      let actions = runCoordinator.handleError(
        sessionId: sessionId,
        message: message,
        turns: &activeSession.turns
      )
      activeSession.updatedAt = .now
      isRunning = runCoordinator.isRunning
      livePhaseText = runCoordinator.isRunning ? runCoordinator.phase.statusLabel : ""
      clearAllConfirmations(notifyRuntime: false)
      releaseScreenControlIfNeeded()
      if !runCoordinator.isRunning {
        let lease = takeHarnessKeepAliveLease()
        AgentBridgeMonitor.shared.finishLocalRun(success: false, summary: message) {
          if let lease { BackgroundKeepAlive.shared.release(reason: lease) }
        }
      }
      executeCoordinatorActions(actions, sessionId: sessionId, generation: generation)
      Haptics.warning()
    }
  }

  private func currentAssistantTurnIndex() -> Int? {
    activeSession.turns.lastIndex(where: { $0.role == .assistant })
  }

  private func updateCurrentAssistantTurn(_ mutate: (inout HarnessTurn) -> Void) {
    guard let idx = currentAssistantTurnIndex() else { return }
    var copy = activeSession.turns[idx]
    mutate(&copy)
    activeSession.turns[idx] = copy
    activeSession.updatedAt = .now
  }

  private func finalizeActiveTurnSnapshot(
    expectedSessionId: String,
    expectedGeneration: UInt64
  ) async {
    guard expectedGeneration == runtimeGeneration && expectedSessionId == activeSession.id else {
      return
    }
    if let runtime {
      let snapshot = await runtime.snapshotEventsJSON()
      guard expectedGeneration == runtimeGeneration && expectedSessionId == activeSession.id else {
        return
      }
      activeSession.rawEventsJSON = snapshot
    }
    await persistActiveSession()
    if let journal = try? Local.journal(), let history = try? await journal.history() {
      receipts = history
    }
  }

  private func persistActiveSession() async {
    guard !activeSession.turns.isEmpty, !deletedSessionIDs.contains(activeSession.id) else { return }
    activeSession.updatedAt = .now
    let snapshot = activeSession
    if let store = try? Local.harnessStore() {
      try? await store.save(snapshot)
      if let list = try? await store.list(limit: loadedUnpinnedLimit) {
        let filtered = list.filter { !deletedSessionIDs.contains($0.id) }
        sessions = filtered
        let total = (try? await store.count()) ?? filtered.count
        totalSessionCount = total
        hasMoreSessions = filtered.count < total
      }
    }
  }

  // MARK: - Native iOS Tool Execution

  private func isExecutionContextValid(
    sessionId: String?,
    generation: UInt64?
  ) -> Bool {
    guard !Task.isCancelled else { return false }
    if let generation, runtimeGeneration != generation { return false }
    if let sessionId, activeSession.id != sessionId { return false }
    if runCoordinator.phase.isCancelling { return false }
    return true
  }

  func executeTool(
    runId: String,
    name: String,
    argumentsJSON: String,
    overridePolicy: HarnessToolPolicy? = nil,
    expectedSessionId: String? = nil,
    expectedGeneration: UInt64? = nil
  ) async -> HarnessToolOutcome {
    let policy = overridePolicy ?? Self.toolPolicy(forDSHPreset: activePermissionPreset)
    let mutatingTools: Set<String> = [
      "reminders_create", "workspace_write",
      "screen_ax_activate", "screen_run_actions", "screen_tap", "screen_tap_batch",
      "screen_long_press", "screen_drag", "screen_scroll", "screen_type",
      "screen_press_key", "screen_home", "app_launch",
    ]
    if mutatingTools.contains(name)
      && !isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration)
    {
      return HarnessToolOutcome(output: "操作已取消或会话已切换。", isError: true)
    }
    switch name {
    case "device_time":
      let fmt = DateFormatter()
      fmt.locale = Locale(identifier: "zh_CN")
      fmt.dateFormat = "yyyy-MM-dd HH:mm (EEEE) zzz"
      return HarnessToolOutcome(output: fmt.string(from: .now))

    case "task_history":
      if let journal = try? Local.journal(), let items = try? await journal.history(), !items.isEmpty {
        receipts = items
        let lines = items.prefix(8).map { ticket in
          return "- [\(ticket.statusLabel)] \(ticket.title) — \(ticket.evidence.replacingOccurrences(of: "\n", with: " "))"
        }
        return HarnessToolOutcome(output: lines.joined(separator: "\n"))
      }
      return HarnessToolOutcome(output: "暂无任务收据记录。")

    case "workspace_plan":
      let args = Self.parseJSONDict(argumentsJSON)
      let rawItems = args["items"] as? [String] ?? []
      let parsed: [HarnessPlanItem] = rawItems.map { entry in
        let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
        let title = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? entry
        let statusRaw = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "pending"
        let status: HarnessPlanItem.Status =
          switch statusRaw {
          case "done": .done
          case "in_progress", "inProgress": .inProgress
          default: .pending
          }
        return HarnessPlanItem(title: title, status: status)
      }
      activeSession.planItems = parsed
      runtime?.setWorkspaceContext(buildWorkspaceContext(for: activeSession))
      let doneCount = parsed.filter { $0.status == .done }.count
      let firstActive = parsed.firstIndex(where: { $0.status == .inProgress })
        ?? parsed.firstIndex(where: { $0.status == .pending })
        ?? max(0, parsed.count - 1)
      let planStatus = runCoordinator.isRunning
        ? "running"
        : ((!parsed.isEmpty && doneCount == parsed.count) ? "completed" : "running")
      AgentBridgeMonitor.shared.publishLocalPlan(
        goal: activeSession.title.isEmpty ? "本机 Agent 任务" : activeSession.title,
        steps: parsed.map(\.title),
        currentIndex: firstActive,
        status: planStatus
      )
      return HarnessToolOutcome(output: "已同步 \(parsed.count) 项计划（已完成 \(doneCount) 项）")

    case "calendar_list":
      guard AppleDataSourceManager.shared.policy.isEnabled(.calendar) else {
        return HarnessToolOutcome(output: "日历数据源未开启，请在「设置 → 数据源与权限」中启用。", isError: true)
      }
      guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
        return HarnessToolOutcome(output: "操作已取消或会话已切换。", isError: true)
      }
      let args = Self.parseJSONDict(argumentsJSON)
      let cal = Calendar.current
      let df = DateFormatter()
      df.locale = Locale(identifier: "en_US_POSIX")
      df.dateFormat = "yyyy-MM-dd"
      let todayStart = cal.startOfDay(for: .now)
      let startDate: Date = {
        if let s = (args["start_date"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          let d = df.date(from: s)
        {
          return cal.startOfDay(for: d)
        }
        return todayStart
      }()
      let endDate: Date = {
        if let e = (args["end_date"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          let d = df.date(from: e),
          let nextDay = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: d))
        {
          return nextDay
        }
        return cal.date(byAdding: .day, value: 7, to: startDate) ?? startDate.addingTimeInterval(7 * 86400)
      }()
      let calName = args["calendar_name"] as? String
      do {
        let out = try await DeviceTools().listEvents(
          startDate: startDate, endDate: endDate, calendarName: calName)
        return HarnessToolOutcome(output: out)
      } catch {
        return HarnessToolOutcome(output: error.localizedDescription, isError: true)
      }

    case "reminders_create":
      guard AppleDataSourceManager.shared.policy.allowsWrite(.reminders) else {
        return HarnessToolOutcome(output: "提醒事项写入未开启，请在「设置 → 数据源与权限」中允许提醒事项读写。", isError: true)
      }
      let args = Self.parseJSONDict(argumentsJSON)
      let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "新提醒"
      let timeStr = (args["time"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "08:30"

      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前处于「只读」权限档位，已拦截提醒写入。", isError: true)
      }
      guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
        return HarnessToolOutcome(output: "操作已取消或会话已切换。", isError: true)
      }
      let targetDate = Self.tomorrowDate(fromHHMM: timeStr) ?? Date.now.addingTimeInterval(3600)
      do {
        let ticket = Ticket(title: title, date: targetDate, test: false)
        let saved = try await DeviceTools().prepare(ticket)
        if let journal = try? Local.journal(), let list = try? await journal.history() {
          receipts = list
        }
        if saved.state == .draft {
          return HarnessToolOutcome(output: "未获系统提醒权限，已保存为本机草稿（\(timeStr)）。")
        }
        return HarnessToolOutcome(output: "\(saved.statusLabel) · \(timeStr) · \(saved.evidence)")
      } catch {
        return HarnessToolOutcome(output: error.localizedDescription, isError: true)
      }

    case "workspace_list":
      let files = DSHExtensionHub.shared.listWorkspaceFiles()
      if files.isEmpty {
        return HarnessToolOutcome(output: "本机工作区当前为空。")
      }
      let lines = files.map { "\($0.name) (\($0.size) B)" }.joined(separator: "\n")
      return HarnessToolOutcome(output: "工作区文件（共 \(files.count) 项）：\n\(lines)")

    case "workspace_read":
      let args = Self.parseJSONDict(argumentsJSON)
      let rel = ((args["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard let url = Self.safeWorkspaceFileURL(relativePath: rel) else {
        return HarnessToolOutcome(output: "非法工作区路径：\(rel)", isError: true)
      }
      do {
        let text = try String(contentsOf: url, encoding: .utf8)
        return HarnessToolOutcome(output: text.isEmpty ? "（空文件）" : text)
      } catch {
        return HarnessToolOutcome(output: "读取失败：\(error.localizedDescription)", isError: true)
      }

    case "workspace_write":
      let args = Self.parseJSONDict(argumentsJSON)
      let rel = ((args["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let content = (args["content"] as? String) ?? ""
      guard let url = Self.safeWorkspaceFileURL(relativePath: rel) else {
        return HarnessToolOutcome(output: "非法工作区路径：\(rel)", isError: true)
      }
      do {
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return HarnessToolOutcome(output: "已写入 \(rel)（\(content.utf8.count) bytes）")
      } catch {
        return HarnessToolOutcome(output: "写入失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_ax_tree":
      let args = Self.parseJSONDict(argumentsJSON)
      let maxEl = Self.intArg(args, "max_elements", default: 60)
      let filter = args["filter"] as? String
      let diffOnly = (args["diff_only"] as? Bool) ?? false
      let showVis = (args["show_visuals"] as? Bool) ?? false
      let legacyFallback = (args["legacy_fallback"] as? Bool) ?? false
      do {
        let snap = try await screen.perform(retryRead: true) {
          try await $0.axTree(maxElements: maxEl, showVisuals: showVis, legacyFallback: legacyFallback)
        }
        let (formatted, nextLines) = AXTreeFormatter.format(
          snapshot: snap, previousLines: lastAXTreeLines, filter: filter, diffOnly: diffOnly)
        lastAXTreeLines = nextLines
        axSnapshotStale = snap.count == 0
        return HarnessToolOutcome(output: formatted)
      } catch {
        axSnapshotStale = true
        return HarnessToolOutcome(output: "读取原生无障碍树失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_ax_activate":
      let args = Self.parseJSONDict(argumentsJSON)
      let idx = args["index"] as? Int
      let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截无障碍控件点击。", isError: true)
      }
      if idx != nil && axSnapshotStale {
        return HarnessToolOutcome(
          output: "STALE_SNAPSHOT: 界面在上一操作后已变化，请先重新调用 iua.getAccessibilityTree() 读取最新无障碍树后再按编号 index 点击。",
          isError: true
        )
      }
      do {
        let res = try await screen.perform { try await $0.axActivate(index: idx, query: query) }
        axSnapshotStale = true
        let nameStr = res.activated?.label ?? res.focused?.label ?? query ?? "#\(idx ?? 0)"
        pipHUD.recordAction(title: "语义点击", detail: nameStr)
        return HarnessToolOutcome(output: "已定位并点击控件「\(nameStr)」")
      } catch {
        return HarnessToolOutcome(output: "无障碍点击失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_focus":
      let args = Self.parseJSONDict(argumentsJSON)
      let idx = args["index"] as? Int
      let query = args["query"] as? String
      let showVis = (args["show_visuals"] as? Bool) ?? true
      do {
        let res = try await screen.perform { try await $0.axFocus(index: idx, query: query, showVisuals: showVis) }
        let nameStr = res.focused?.label ?? query ?? "#\(idx ?? 0)"
        pipHUD.recordAction(title: "高亮聚焦", detail: nameStr)
        return HarnessToolOutcome(output: "已在屏幕上高亮聚焦控件「\(nameStr)」(visuals=\(res.visuals_on))")
      } catch {
        return HarnessToolOutcome(output: "控件聚焦失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_capture":
      let args = Self.parseJSONDict(argumentsJSON)
      let region = (args["region"] as? [Any])?.compactMap { ($0 as? Int) ?? (($0 as? Double).map(Int.init)) }
      do {
        let obs = try await screen.perform(retryRead: true) { try await self.captureAndObserve(backend: $0, region: region) }
        return HarnessToolOutcome(output: obs.text, images: obs.image.map { [$0] } ?? [])
      } catch {
        return HarnessToolOutcome(output: "截屏失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_run_actions":
      let args = Self.parseJSONDict(argumentsJSON)
      let actions = (args["actions"] as? [[String: Any]]) ?? []
      let observeAfter = ((args["observe_after"] as? String) ?? "none").lowercased()
      let filter = args["filter"] as? String
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截屏幕动作流水线。", isError: true)
      }
      guard !actions.isEmpty, actions.count <= 16 else {
        return HarnessToolOutcome(output: "actions 不能为空且最多 16 步。", isError: true)
      }
      do {
        return try await screen.perform { backend in
          var logs: [String] = []
          for (i, step) in actions.enumerated() {
            guard self.isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
              throw DeviceIssue("操作已取消或会话已切换")
            }
            let op = ((step["op"] as? String) ?? "").lowercased()
            let summary = try await executeSinglePipelineOp(
              op: op,
              step: step,
              backend: backend,
              expectedSessionId: expectedSessionId,
              expectedGeneration: expectedGeneration
            )
            axSnapshotStale = true
            logs.append("\(i + 1). \(op): \(summary)")
          }
          var output = "已顺序执行 \(actions.count) 步动作：\n" + logs.joined(separator: "\n")
          var attachedImages: [HarnessAttachedImage] = []
          if observeAfter == "ax_tree" {
            let snap = try await backend.axTree(maxElements: 60, showVisuals: false)
            let (formatted, nextLines) = AXTreeFormatter.format(
              snapshot: snap, previousLines: lastAXTreeLines, filter: filter, diffOnly: false)
            lastAXTreeLines = nextLines
            axSnapshotStale = snap.count == 0
            output += "\n\n" + formatted
          } else if observeAfter == "screenshot" {
            let obs = try await captureAndObserve(backend: backend, region: nil)
            output += "\n\n" + obs.text
            if let img = obs.image { attachedImages.append(img) }
          }
          return HarnessToolOutcome(output: output, images: attachedImages)
        }
      } catch {
        return HarnessToolOutcome(output: "动作流水线执行失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_tap":
      let args = Self.parseJSONDict(argumentsJSON)
      let nx = Self.doubleArg(args, "x", default: 500) / 1000.0
      let ny = Self.doubleArg(args, "y", default: 500) / 1000.0
      activeTouchTrail = TouchTrailEvent(from: CGPoint(x: nx, y: ny), to: nil)
      pipHUD.recordAction(
        title: "点击屏幕", detail: "(\(Int(nx * 1000)), \(Int(ny * 1000)))",
        from: CGPoint(x: nx, y: ny))
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截屏幕点击。", isError: true)
      }
      do {
        try await screen.perform { backend in
          try await backend.tap(x: Self.normToU16(nx), y: Self.normToU16(ny))
        }
        axSnapshotStale = true
        return HarnessToolOutcome(output: "已通过 HID 点击 (\(Int(nx * 1000)), \(Int(ny * 1000)))")
      } catch {
        return HarnessToolOutcome(output: "HID 点击失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_tap_batch":
      let args = Self.parseJSONDict(argumentsJSON)
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截批量点击。", isError: true)
      }
      let rawPoints = (args["points"] as? [[Any]]) ?? []
      let pts: [(x: UInt16, y: UInt16)] = rawPoints.compactMap { pair in
        guard pair.count >= 2 else { return nil }
        let x = (pair[0] as? Double) ?? Double((pair[0] as? Int) ?? 500)
        let y = (pair[1] as? Double) ?? Double((pair[1] as? Int) ?? 500)
        return (Self.normToU16(x / 1000.0), Self.normToU16(y / 1000.0))
      }
      guard !pts.isEmpty else {
        return HarnessToolOutcome(output: "points 不能为空。", isError: true)
      }
      do {
        let count = try await screen.perform { backend in
          try await backend.tapBatch(points: pts, holdMs: 24, gapMs: 40)
        }
        axSnapshotStale = true
        pipHUD.recordAction(title: "极速连点", detail: "完成 \(count) 次点击")
        return HarnessToolOutcome(output: "已极速连点 \(count) 次")
      } catch {
        return HarnessToolOutcome(output: "批量点击失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_long_press":
      let args = Self.parseJSONDict(argumentsJSON)
      let nx = Self.doubleArg(args, "x", default: 500) / 1000.0
      let ny = Self.doubleArg(args, "y", default: 500) / 1000.0
      let dur = UInt32(max(150, min(5000, Self.intArg(args, "duration_ms", default: 650))))
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截长按。", isError: true)
      }
      activeTouchTrail = TouchTrailEvent(from: CGPoint(x: nx, y: ny), to: nil)
      pipHUD.recordAction(title: "长按", detail: "\(dur)ms", from: CGPoint(x: nx, y: ny))
      do {
        try await screen.perform { backend in
          try await backend.longPress(x: Self.normToU16(nx), y: Self.normToU16(ny), durationMs: dur)
        }
        axSnapshotStale = true
        return HarnessToolOutcome(output: "已长按 (\(Int(nx * 1000)), \(Int(ny * 1000))) \(dur)ms")
      } catch {
        return HarnessToolOutcome(output: "长按失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_drag":
      let args = Self.parseJSONDict(argumentsJSON)
      let x1 = Self.doubleArg(args, "x1", default: 500) / 1000.0
      let y1 = Self.doubleArg(args, "y1", default: 700) / 1000.0
      let x2 = Self.doubleArg(args, "x2", default: 500) / 1000.0
      let y2 = Self.doubleArg(args, "y2", default: 300) / 1000.0
      activeTouchTrail = TouchTrailEvent(from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2))
      pipHUD.recordAction(
        title: "滑动轨迹",
        detail: "(\(Int(x1 * 1000)),\(Int(y1 * 1000))) → (\(Int(x2 * 1000)),\(Int(y2 * 1000)))",
        from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2))
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截屏幕滑动。", isError: true)
      }
      do {
        try await screen.perform { backend in
          try await backend.drag(
            x1: Self.normToU16(x1), y1: Self.normToU16(y1),
            x2: Self.normToU16(x2), y2: Self.normToU16(y2),
            steps: 12, delayMs: 12)
        }
        axSnapshotStale = true
        return HarnessToolOutcome(output: "已通过 HID 滑动完成")
      } catch {
        return HarnessToolOutcome(output: "HID 滑动失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_scroll":
      let args = Self.parseJSONDict(argumentsJSON)
      let dir = ((args["direction"] as? String) ?? "down").lowercased()
      let amount = max(0.1, min(0.9, Self.doubleArg(args, "amount", default: 0.45)))
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截页面滚动。", isError: true)
      }
      let (x1, y1, x2, y2) = Self.scrollNormCoords(direction: dir, amount: amount)
      activeTouchTrail = TouchTrailEvent(from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2))
      pipHUD.recordAction(title: "页面滚动", detail: "\(dir) (\(Int(amount * 100))%)",
        from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2))
      do {
        try await screen.perform { backend in
          try await backend.drag(
            x1: Self.normToU16(x1), y1: Self.normToU16(y1),
            x2: Self.normToU16(x2), y2: Self.normToU16(y2),
            steps: 10, delayMs: 12)
        }
        axSnapshotStale = true
        return HarnessToolOutcome(output: "已向 \(dir) 滚动（幅度 \(Int(amount * 100))%）")
      } catch {
        return HarnessToolOutcome(output: "滚动失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_text_input_mode":
      return HarnessToolOutcome(output: KeyboardSender.enabled ? "iuaKeyboard" : "standard")

    case "screen_type":
      let args = Self.parseJSONDict(argumentsJSON)
      let text = args["text"] as? String ?? ""
      let clearFirst = (args["clear"] as? Bool) ?? false
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截文本输入。", isError: true)
      }
      do {
        let message = try await screen.perform { backend in
          try await self.dispatchText(text, clearFirst: clearFirst, forcePaste: false,
            backend: backend, expectedSessionId: expectedSessionId, expectedGeneration: expectedGeneration)
        }
        return HarnessToolOutcome(output: message)
      } catch {
        return HarnessToolOutcome(output: "文本输入失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_press_key":
      let args = Self.parseJSONDict(argumentsJSON)
      let keyName = (args["key"] as? String) ?? ""
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截按键。", isError: true)
      }
      do {
        let message = try await screen.perform { backend in
          try await self.dispatchKey(
            keyName,
            backend: backend,
            expectedSessionId: expectedSessionId,
            expectedGeneration: expectedGeneration)
        }
        return HarnessToolOutcome(output: message)
      } catch {
        return HarnessToolOutcome(output: "按键失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_home":
      if policy == .readOnly {
        return HarnessToolOutcome(output: "当前为「仅只读」策略，已拦截返回主屏。", isError: true)
      }
      do {
        try await screen.perform { backend in
          try await backend.goHome()
        }
        axSnapshotStale = true
        pipHUD.recordAction(title: "返回主屏幕", detail: "底部上滑")
        return HarnessToolOutcome(output: "已返回主屏幕")
      } catch {
        return HarnessToolOutcome(output: "返回主屏失败：\(error.localizedDescription)", isError: true)
      }

    case "screen_wait":
      let args = Self.parseJSONDict(argumentsJSON)
      let secs = max(0.1, min(10.0, Self.doubleArg(args, "seconds", default: 1.0)))
      let observe = ((args["observe"] as? String) ?? "none").lowercased()
      try? await Task.sleep(for: .milliseconds(Int((secs * 1000.0).rounded())))
      if observe == "ax_tree" {
        do {
          let snap = try await screen.perform(retryRead: true) {
            try await $0.axTree(maxElements: 60, showVisuals: false)
          }
          let (formatted, nextLines) = AXTreeFormatter.format(
            snapshot: snap, previousLines: lastAXTreeLines, filter: nil, diffOnly: false)
          lastAXTreeLines = nextLines
          axSnapshotStale = snap.count == 0
          return HarnessToolOutcome(output: "等待 \(secs)s 完成。\n\n\(formatted)")
        } catch {
          return HarnessToolOutcome(output: "等待 \(secs)s 完成（观测失败：\(error.localizedDescription)）")
        }
      } else if observe == "screenshot" {
        do {
          let obs = try await screen.perform(retryRead: true) {
            try await captureAndObserve(backend: $0, region: nil)
          }
          return HarnessToolOutcome(
            output: "等待 \(secs)s 完成。\n\n\(obs.text)",
            images: obs.image.map { [$0] } ?? [])
        } catch {
          return HarnessToolOutcome(output: "等待 \(secs)s 完成（截屏失败：\(error.localizedDescription)）")
        }
      }
      return HarnessToolOutcome(output: "已等待 \(secs) 秒")

    case "app_launch":
      let args = Self.parseJSONDict(argumentsJSON)
      let rawTarget = (args["bundle_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if policy == .readOnly || rawTarget.isEmpty {
        return HarnessToolOutcome(output: "当前策略不允许启动外部 App 或 bundle_id 为空。", isError: true)
      }
      do {
        let resolvedBundleId = try await resolveAppBundleID(rawTarget)
        guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
          return HarnessToolOutcome(output: "操作已取消或会话已切换。", isError: true)
        }
        try await screen.perform { try await $0.launchApp(bundleID: resolvedBundleId) }
        axSnapshotStale = true
        pipHUD.recordAction(title: "启动 App", detail: resolvedBundleId)
        if resolvedBundleId != rawTarget {
          return HarnessToolOutcome(output: "已将「\(rawTarget)」解析为 \(resolvedBundleId) 并启动")
        }
        return HarnessToolOutcome(output: "已启动 \(resolvedBundleId)")
      } catch {
        return HarnessToolOutcome(output: "启动失败：\(error.localizedDescription)", isError: true)
      }

    case "app_list":
      let args = Self.parseJSONDict(argumentsJSON)
      let filter = ((args["filter"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      do {
        var apps = try await screen.perform(retryRead: true) { try await $0.listApps() }
        if !filter.isEmpty {
          apps = Self.filterInstalledApps(apps, query: filter)
        }
        let lines = apps.prefix(50).map { "\($0.name) -> \($0.bundle_id)" }
        return HarnessToolOutcome(
          output: "共匹配 \(apps.count) 个应用：\n" + (lines.isEmpty ? "（无匹配）" : lines.joined(separator: "\n")))
      } catch {
        return HarnessToolOutcome(output: "读取应用列表失败：\(error.localizedDescription)", isError: true)
      }

    default:
      if name.hasPrefix("apple_") {
        guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
          return HarnessToolOutcome(output: "操作已取消或会话已切换。", isError: true)
        }
        if policy == .readOnly && AppleDataSourceCatalog.isWriteTool(name) {
          return HarnessToolOutcome(output: "当前处于「只读」权限档位，已拦截写入操作。", isError: true)
        }
        let outcome = await AppleDataSourceManager.shared.executeDSHTool(
          name: name,
          argsJSON: argumentsJSON,
          executionGuard: { [weak self] in
            guard let self,
              AppOperationMode.current == .embeddedAgent,
              self.isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration)
            else {
              throw DeviceIssue("操作已取消、会话已切换或已退出内置 Agent 模式。")
            }
          }
        )
        guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
          return HarnessToolOutcome(output: "操作已取消或会话已切换。", isError: true)
        }
        return outcome
      }
      if let mcpOutcome = await DSHExtensionHub.shared.callMCPToolIfMatched(
        name: name, argumentsJSON: argumentsJSON)
      {
        return mcpOutcome
      }
      return HarnessToolOutcome(output: "未知工具：\(name)", isError: true)
    }
  }

  // MARK: - On-Device Screen & Approval Helpers

  private func captureAndObserve(
    backend: any ScreenAutomationBackend,
    region: [Int]?
  ) async throws -> (text: String, image: HarnessAttachedImage?) {
    let coordNote =
      "All tap/drag coordinates MUST be 0-1000 normalized (directly reuse @(x,y) from the accessibility tree; NEVER multiply by image pixel dimensions)."
    let frame = try await backend.screenshot()
    guard visionEnabled else {
      let disabledMeta: [String: Any] = [
        "coordinateSpace": "0-1000",
        "visionDisabled": true,
        "note": coordNote,
      ]
      let disabledJSON =
        (try? JSONSerialization.data(withJSONObject: disabledMeta)).flatMap { String(data: $0, encoding: .utf8) }
        ?? #"{"coordinateSpace":"0-1000","visionDisabled":true,"note":"All tap/drag coordinates MUST be 0-1000 normalized (directly reuse @(x,y) from the accessibility tree; NEVER multiply by image pixel dimensions)."}"#
      return (disabledJSON, nil)
    }
    guard
      let compressed = await Task.detached(operation: {
        OnDeviceScreenProcessor.compressJPEG(imageData: frame.png, region: region, maxDim: 1440, quality: 0.80)
      }).value
    else {
      throw DeviceIssue("截图压缩失败")
    }
    let outURL = DSHExtensionHub.workspaceDirectory.appendingPathComponent("last_screen.jpg")
    try? compressed.jpeg.write(to: outURL, options: .atomic)
    let attached = HarnessAttachedImage(
      base64: compressed.jpeg.base64EncodedString(),
      mediaType: "image/jpeg",
      width: compressed.width,
      height: compressed.height
    )
    var meta: [String: Any] = [
      "coordinateSpace": "0-1000",
      "bytes": compressed.jpeg.count,
      "note": coordNote,
    ]
    if let region, region.count == 4 {
      meta["region"] = region
    }
    let metaJSON =
      (try? JSONSerialization.data(withJSONObject: meta)).flatMap { String(data: $0, encoding: .utf8) }
      ?? #"{"coordinateSpace":"0-1000","bytes":\#(compressed.jpeg.count),"note":"All tap/drag coordinates MUST be 0-1000 normalized (directly reuse @(x,y) from the accessibility tree; NEVER multiply by image pixel dimensions)."}"#
    return (metaJSON, attached)
  }

  private enum AppAliasCatalog {
    /// Common Chinese/English display-name aliases mapped to canonical bundle IDs (priority order).
    static let aliasToBundleIDs: [String: [String]] = {
      let entries: [([String], [String])] = [
        (["微信", "wechat"], ["com.tencent.xin"]),
        (["微信输入法", "wetype"], ["com.tencent.wetype"]),
        (["支付宝", "alipay"], ["com.alipay.iphoneclient"]),
        (["设置", "系统设置", "settings"], ["com.apple.Preferences"]),
        (["计算器", "calculator"], ["com.apple.calculator"]),
        (["日历", "calendar"], ["com.apple.mobilecal"]),
        (["备忘录", "notes"], ["com.apple.mobilenotes"]),
        (["提醒事项", "reminders"], ["com.apple.reminders"]),
        (["信息", "短信", "messages"], ["com.apple.MobileSMS"]),
        (["电话", "phone"], ["com.apple.mobilephone"]),
        (["邮件", "mail"], ["com.apple.mobilemail"]),
        (["相机", "camera"], ["com.apple.camera"]),
        (["照片", "相册", "photos"], ["com.apple.mobileslideshow"]),
        (["时钟", "clock"], ["com.apple.mobiletimer"]),
        (["天气", "weather"], ["com.apple.weather"]),
        (["地图", "maps"], ["com.apple.Maps"]),
        (["safari", "浏览器"], ["com.apple.mobilesafari"]),
        (["飞书", "feishu"], ["com.bytedance.ee.lark", "com.larksuite.suite"]),
        (["lark"], ["com.larksuite.suite", "com.bytedance.ee.lark"]),
        (["钉钉", "dingtalk"], ["com.laiwang.DingTalk"]),
        (["qq"], ["com.tencent.mqq"]),
        (["抖音", "douyin"], ["com.ss.iphone.ugc.Aweme"]),
        (["小红书", "rednote", "xhs"], ["com.xingin.discover"]),
        (["淘宝", "taobao"], ["com.taobao.taobao4iphone"]),
        (["美团", "meituan"], ["com.meituan.imeituan"]),
        (["高德地图", "高德"], ["com.autonavi.amap"]),
        (["百度地图"], ["com.baidu.map"]),
        (["哔哩哔哩", "b站", "bilibili"], ["tv.danmaku.bilianime"]),
        (["知乎", "zhihu"], ["com.zhihu.ios"]),
        (["微博", "weibo"], ["com.sina.weibo"]),
        (["京东", "jd"], ["com.360buy.jdmobile"]),
        (["拼多多", "pdd"], ["com.xunmeng.pinduoduo"]),
        (["企业微信", "wecom"], ["com.tencent.ww"]),
        (["腾讯会议"], ["com.tencent.meeting"]),
        (["app store", "appstore", "应用商店"], ["com.apple.AppStore"]),
        (["文件", "files"], ["com.apple.DocumentsApp"]),
        (["快捷指令", "shortcuts"], ["com.apple.shortcuts"]),
        (["通讯录", "联系人", "contacts"], ["com.apple.MobileAddressBook"]),
        (["音乐", "apple music", "music"], ["com.apple.Music"]),
        (["健康", "health"], ["com.apple.Health"]),
        (["钱包", "wallet"], ["com.apple.Passbook"]),
      ]
      var map: [String: [String]] = [:]
      for (names, bundleIDs) in entries {
        for name in names {
          map[name.lowercased()] = bundleIDs
        }
      }
      return map
    }()

    static func exactBundleIDs(for lowerQuery: String) -> [String] {
      aliasToBundleIDs[lowerQuery] ?? []
    }

    static func matchingBundleIDs(forFilter lowerFilter: String) -> [String] {
      var ordered: [String] = []
      var seen = Set<String>()
      let appendUnique: ([String]) -> Void = { ids in
        for id in ids {
          let low = id.lowercased()
          if seen.insert(low).inserted {
            ordered.append(low)
          }
        }
      }
      if let exact = aliasToBundleIDs[lowerFilter] {
        appendUnique(exact)
      }
      let allowPartial =
        lowerFilter.count >= 2 || lowerFilter.unicodeScalars.contains(where: { !$0.isASCII })
      if allowPartial {
        for (alias, ids) in aliasToBundleIDs where alias != lowerFilter && alias.contains(lowerFilter) {
          appendUnique(ids)
        }
      }
      return ordered
    }
  }

  private static func filterInstalledApps(
    _ apps: [InstalledAppInfo],
    query lowerFilter: String
  ) -> [InstalledAppInfo] {
    let exactAliasIDs = Set(AppAliasCatalog.exactBundleIDs(for: lowerFilter).map { $0.lowercased() })
    let matchedAliasIDs = Set(AppAliasCatalog.matchingBundleIDs(forFilter: lowerFilter))

    let filtered = apps.filter { app in
      let nameLow = app.name.lowercased()
      let bidLow = app.bundle_id.lowercased()
      return nameLow.contains(lowerFilter)
        || bidLow.contains(lowerFilter)
        || matchedAliasIDs.contains(bidLow)
    }

    return filtered.sorted { lhs, rhs in
      func rank(_ app: InstalledAppInfo) -> (Int, Int, String) {
        let nameLow = app.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bidLow = app.bundle_id.lowercased()
        let bucket: Int
        if nameLow == lowerFilter || exactAliasIDs.contains(bidLow) {
          bucket = 0
        } else if nameLow.hasPrefix(lowerFilter) {
          bucket = 1
        } else if nameLow.contains(lowerFilter) {
          bucket = 2
        } else if matchedAliasIDs.contains(bidLow) {
          bucket = 3
        } else {
          bucket = 4
        }
        return (bucket, app.name.count, nameLow)
      }
      return rank(lhs) < rank(rhs)
    }
  }

  private func resolveAppBundleID(
    _ rawTarget: String,
    using backend: (any ScreenAutomationBackend)? = nil
  ) async throws -> String {
    let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw DeviceIssue("bundle_id 不能为空")
    }
    if trimmed.contains(".") {
      return trimmed
    }
    let apps: [InstalledAppInfo]
    if let backend {
      apps = try await backend.listApps()
    } else {
      apps = try await screen.perform(retryRead: true) { try await $0.listApps() }
    }
    let lower = trimmed.lowercased()

    // 1) Exact case-insensitive match against installed app display name first.
    let exact = apps.filter {
      $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower
    }
    if exact.count == 1 {
      return exact[0].bundle_id
    }
    if exact.count > 1 {
      let aliasIDs = AppAliasCatalog.exactBundleIDs(for: lower)
      for candidateID in aliasIDs {
        if let matched = exact.first(where: { $0.bundle_id.lowercased() == candidateID.lowercased() }) {
          return matched.bundle_id
        }
      }
      let candidates = exact.prefix(10).map { "\($0.name) -> \($0.bundle_id)" }.joined(separator: "\n")
      throw DeviceIssue("应用名「\(trimmed)」匹配到多个应用，请改用精确 bundle_id：\n\(candidates)")
    }

    // 2) Known Chinese/English alias lookup -> return immediately if canonical bundle ID is installed.
    let aliasBundleIDs = AppAliasCatalog.exactBundleIDs(for: lower)
    if !aliasBundleIDs.isEmpty {
      for candidateID in aliasBundleIDs {
        if let matched = apps.first(where: { $0.bundle_id.lowercased() == candidateID.lowercased() }) {
          return matched.bundle_id
        }
      }
      // Canonical app for this known alias is not installed; never let a partial substring
      // like "微信输入法" silently hijack "微信".
      let similar = Self.filterInstalledApps(apps, query: lower)
      let similarNote = similar.isEmpty
        ? ""
        : "\n相近已安装应用（如需启动请使用精确 bundle_id）：\n"
          + similar.prefix(8).map { "\($0.name) -> \($0.bundle_id)" }.joined(separator: "\n")
      throw DeviceIssue(
        "未找到已安装的「\(trimmed)」（预期 \(aliasBundleIDs.joined(separator: " / "))）。\(similarNote)"
      )
    }

    // 3) Substring fallback (preferring exact-prefix / shorter matches).
    let partial = apps.filter {
      $0.name.lowercased().contains(lower) || $0.bundle_id.lowercased().contains(lower)
    }.sorted { lhs, rhs in
      func rank(_ app: InstalledAppInfo) -> (Int, Int, String) {
        let nameLow = app.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bucket: Int
        if nameLow.hasPrefix(lower) {
          bucket = 0
        } else if nameLow.contains(lower) {
          bucket = 1
        } else {
          bucket = 2
        }
        return (bucket, app.name.count, nameLow)
      }
      return rank(lhs) < rank(rhs)
    }
    if partial.count == 1 {
      return partial[0].bundle_id
    }
    if partial.count > 1 {
      let prefixMatches = partial.filter {
        $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(lower)
      }
      if prefixMatches.count == 1 {
        return prefixMatches[0].bundle_id
      }
      let candidates = partial.prefix(10).map { "\($0.name) -> \($0.bundle_id)" }.joined(separator: "\n")
      throw DeviceIssue("应用名「\(trimmed)」存在 \(partial.count) 个候选匹配，请改用精确 bundle_id：\n\(candidates)")
    }
    let sample = apps.prefix(8).map { "\($0.name) -> \($0.bundle_id)" }.joined(separator: "\n")
    let suffix = sample.isEmpty ? "" : "\n部分已安装应用：\n\(sample)"
    throw DeviceIssue("未找到名为「\(trimmed)」的已安装应用，请先调用 iua.listApps() 查询精确 bundle_id。\(suffix)")
  }

  private func dispatchText(
    _ text: String, clearFirst: Bool, forcePaste: Bool, backend: any ScreenAutomationBackend,
    expectedSessionId: String?, expectedGeneration: UInt64?
  ) async throws -> String {
    guard !text.utf8.contains(0) else { throw DeviceIssue("文本包含空字符，未执行操作。") }
    let paste = forcePaste || !text.unicodeScalars.allSatisfy { $0.isASCII }
    if !paste && text.utf8.contains(where: { !((32...126).contains($0) || [9, 10, 13].contains($0)) }) {
      throw DeviceIssue("文本包含不支持的控制字符，未执行操作。")
    }
    func checkSession() throws {
      try Task.checkCancellation()
      guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
        throw DeviceIssue("操作已取消或会话已切换")
      }
    }
    try checkSession()
    axSnapshotStale = true
    if KeyboardSender.enabled && !text.isEmpty {
      return try await KeyboardInputCoordinator.inputText(
        text,
        clearFirst: clearFirst,
        backend: backend,
        validateContext: {
          try await MainActor.run {
            try Task.checkCancellation()
            guard self.isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
              throw DeviceIssue("操作已取消或会话已切换")
            }
          }
        }
      )
    }
    if clearFirst { try await backend.clearFocusedText() }
    guard !text.isEmpty else { return clearFirst ? "已确认输入框为空" : "文本为空，未输入" }
    try checkSession()
    if paste { try await backend.pasteText(text) } else { try await backend.typeText(text) }
    return "已发送\(paste ? "粘贴请求" : "HID 按键")（\(text.count) 字符）。提交前请核对输入框内容。"
  }

  private static func keyResult(_ name: String, usage: UInt64) -> String {
    usage == 0x28 ? "已发送回车。请检查页面是否已经提交，勿重复提交。" : "已发送按键 \(name)"
  }

  private func dispatchKey(
    _ keyName: String,
    backend: any ScreenAutomationBackend,
    expectedSessionId: String?,
    expectedGeneration: UInt64?
  ) async throws -> String {
    try Task.checkCancellation()
    guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
      throw DeviceIssue("操作已取消或会话已切换")
    }
    axSnapshotStale = true
    if keyName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "home" {
      try await backend.goHome()
      pipHUD.recordAction(title: "返回主屏幕", detail: "硬件 Home")
      return "已返回主屏幕"
    }
    guard let usage = HIDKeyMap.usage(for: keyName) else {
      throw DeviceIssue("不支持的按键名：\(keyName)")
    }
    if usage == 0x28 && KeyboardSender.enabled && KeyboardSender.isKeyboardAlive() {
      return try await KeyboardInputCoordinator.pressReturn(
        backend: backend,
        validateContext: {
          try await MainActor.run {
            try Task.checkCancellation()
            guard self.isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
              throw DeviceIssue("操作已取消或会话已切换")
            }
          }
        }
      )
    }
    try await backend.pressKey(usage: usage)
    return Self.keyResult(keyName, usage: usage)
  }

  private func executeSinglePipelineOp(
    op: String,
    step: [String: Any],
    backend: any ScreenAutomationBackend,
    expectedSessionId: String? = nil,
    expectedGeneration: UInt64? = nil
  ) async throws -> String {
    guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
      throw DeviceIssue("操作已取消或会话已切换")
    }
    switch op {
    case "launch":
      let rawBid = ((step["bundle_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawBid.isEmpty else { throw DeviceIssue("launch 缺少 bundle_id") }
      let bid = try await resolveAppBundleID(rawBid, using: backend)
      guard isExecutionContextValid(sessionId: expectedSessionId, generation: expectedGeneration) else {
        throw DeviceIssue("操作已取消或会话已切换")
      }
      try await backend.launchApp(bundleID: bid)
      pipHUD.recordAction(title: "启动 App", detail: bid)
      return "已启动 \(bid)"
    case "ax_activate", "click_element":
      let idx = step["index"] as? Int
      let query = (step["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      if idx != nil && axSnapshotStale {
        throw DeviceIssue("STALE_SNAPSHOT: 请重新读取无障碍树后再按编号点击。")
      }
      let res = try await backend.axActivate(index: idx, query: query)
      let nameStr = res.activated?.label ?? res.focused?.label ?? query ?? "#\(idx ?? 0)"
      pipHUD.recordAction(title: "语义点击", detail: nameStr)
      return "已定位并点击控件「\(nameStr)」"
    case "tap":
      let nx = Self.doubleArg(step, "x", default: 500) / 1000.0
      let ny = Self.doubleArg(step, "y", default: 500) / 1000.0
      activeTouchTrail = TouchTrailEvent(from: CGPoint(x: nx, y: ny), to: nil)
      pipHUD.recordAction(title: "点击", detail: "(\(Int(nx * 1000)),\(Int(ny * 1000)))", from: CGPoint(x: nx, y: ny))
      try await backend.tap(x: Self.normToU16(nx), y: Self.normToU16(ny))
      return "点击 (\(Int(nx * 1000)), \(Int(ny * 1000)))"
    case "long_press":
      let nx = Self.doubleArg(step, "x", default: 500) / 1000.0
      let ny = Self.doubleArg(step, "y", default: 500) / 1000.0
      let dur = UInt32(max(150, min(5000, Self.intArg(step, "duration_ms", default: 650))))
      try await backend.longPress(x: Self.normToU16(nx), y: Self.normToU16(ny), durationMs: dur)
      return "长按 (\(Int(nx * 1000)), \(Int(ny * 1000)))"
    case "drag":
      let x1 = Self.doubleArg(step, "x1", default: 500) / 1000.0
      let y1 = Self.doubleArg(step, "y1", default: 700) / 1000.0
      let x2 = Self.doubleArg(step, "x2", default: 500) / 1000.0
      let y2 = Self.doubleArg(step, "y2", default: 300) / 1000.0
      try await backend.drag(
        x1: Self.normToU16(x1), y1: Self.normToU16(y1),
        x2: Self.normToU16(x2), y2: Self.normToU16(y2),
        steps: 10, delayMs: 12)
      return "滑动完成"
    case "scroll":
      let dir = ((step["direction"] as? String) ?? "down").lowercased()
      let amount = max(0.1, min(0.9, Self.doubleArg(step, "amount", default: 0.45)))
      let (x1, y1, x2, y2) = Self.scrollNormCoords(direction: dir, amount: amount)
      try await backend.drag(
        x1: Self.normToU16(x1), y1: Self.normToU16(y1),
        x2: Self.normToU16(x2), y2: Self.normToU16(y2),
        steps: 10, delayMs: 12)
      return "向 \(dir) 滚动"
    case "type", "type_cn":
      let text = (step["text"] as? String) ?? ""
      let clearFirst = (step["clear"] as? Bool) ?? false
      return try await dispatchText(text, clearFirst: clearFirst, forcePaste: op == "type_cn",
        backend: backend, expectedSessionId: expectedSessionId, expectedGeneration: expectedGeneration)
    case "key":
      let keyName = (step["key"] as? String) ?? (step["name"] as? String) ?? ""
      return try await dispatchKey(
        keyName,
        backend: backend,
        expectedSessionId: expectedSessionId,
        expectedGeneration: expectedGeneration)
    case "home":
      try await backend.goHome()
      return "返回主屏"
    case "wait":
      let secs = max(0.05, min(10.0, Self.doubleArg(step, "seconds", default: 0.5)))
      try? await Task.sleep(for: .milliseconds(Int((secs * 1000.0).rounded())))
      return "等待 \(secs)s"
    case "focus":
      let idx = step["index"] as? Int
      let q = step["query"] as? String
      _ = try await backend.axFocus(index: idx, query: q, showVisuals: true)
      return "高亮聚焦 \(q ?? "#\(idx ?? 0)")"
    default:
      throw DeviceIssue("未知动作 op=\(op)")
    }
  }

  /// Coordinates foreground inline approval and background Dynamic Island / Notification Banner approval.
  private func requestHybridApproval(
    runId: String,
    toolName: String,
    title: String,
    detail: String,
    summaryText: String
  ) async -> Bool {
    let callId = activeRunToCallId[runId] ?? runId
    updateCurrentAssistantTurn { turn in
      if let tIdx = turn.toolCalls.firstIndex(where: { $0.id == callId })
        ?? turn.toolCalls.lastIndex(where: { $0.name == toolName })
      {
        turn.toolCalls[tIdx].status = .awaitingApproval
        turn.toolCalls[tIdx].summary = summaryText
      }
    }
    let gen = runtimeGeneration
    let sid = activeSession.id
    runCoordinator.handleConfirmationRequested(sessionId: sid, kind: .toolApproval)
    livePhaseText = runCoordinator.phase.statusLabel
    let inBackground = UIApplication.shared.applicationState != .active
    if inBackground || AgentBridgeMonitor.shared.isLiveActivityRunning {
      let allowed = await AgentBridgeMonitor.shared.requestLocalApproval(
        action: title, detail: detail, risk: "high")
      if runtimeGeneration == gen && activeSession.id == sid {
        runCoordinator.handleConfirmationResolved(sessionId: sid)
        livePhaseText = runCoordinator.phase.statusLabel
      }
      return runtimeGeneration == gen && activeSession.id == sid ? allowed : false
    }
    return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
      localApprovalGeneration = gen
      localApprovalSessionId = sid
      approvalContinuation = cont
      pendingApproval = PendingToolApproval(
        id: callId, toolName: toolName, title: title, detail: detail)
    }
  }

  private static func normToU16(_ v: Double) -> UInt16 {
    UInt16(max(0, min(65535, Int((max(0, min(1, v)) * 65535.0).rounded()))))
  }

  private static func doubleArg(_ dict: [String: Any], _ key: String, default fallback: Double) -> Double {
    if let d = dict[key] as? Double { return d }
    if let i = dict[key] as? Int { return Double(i) }
    return fallback
  }

  private static func intArg(_ dict: [String: Any], _ key: String, default fallback: Int) -> Int {
    if let i = dict[key] as? Int { return i }
    if let d = dict[key] as? Double { return Int(d.rounded()) }
    return fallback
  }

  private static func scrollNormCoords(direction: String, amount: Double) -> (Double, Double, Double, Double) {
    let half = amount / 2.0
    switch direction {
    case "up": return (0.5, max(0.08, 0.5 - half), 0.5, min(0.92, 0.5 + half))
    case "left": return (max(0.08, 0.5 - half), 0.5, min(0.92, 0.5 + half), 0.5)
    case "right": return (min(0.92, 0.5 + half), 0.5, max(0.08, 0.5 - half), 0.5)
    default: return (0.5, min(0.92, 0.5 + half), 0.5, max(0.08, 0.5 - half))
    }
  }

  // MARK: - Helpers

  private func syncTransport() {
    runtime?.configureProviders(buildProviderRuntimeConfigs())
  }

  private func buildWorkspaceContext(for session: HarnessSessionRecord) -> String {
    let preset = session.permissionPreset ?? Self.dshPreset(for: session.toolPolicy)
    var lines = [
      "当前 DSH 权限档位：\(Self.permissionLabel(for: preset))（\(Self.permissionDescription(for: preset))）",
    ]
    if KeyboardSender.enabled {
      lines.append(
        "文本输入模式：TapSeek Keyboard（聚焦输入框后直接调用 iua.typeText 即可，TapSeek 会自动切换至 TapSeek Keyboard 并完成输入，无需手动反复点击地球键；已确认目标页面/群聊且需要发送或提交时，可在同一脚本里紧接着调用 iua.pressKey(\"enter\") 并截屏验收；微信本地搜索等需看下拉联想的场景不要按回车）。"
      )
    }
    if !session.planItems.isEmpty {
      let planLines = session.planItems.map { item in
        let mark = item.status == .done ? "x" : (item.status == .inProgress ? "~" : " ")
        return "[\(mark)] \(item.title)"
      }
      lines.append("当前会话计划：\n" + planLines.joined(separator: "\n"))
    }
    return lines.joined(separator: "\n")
  }

  private static func safeWorkspaceFileURL(relativePath: String) -> URL? {
    let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
    let root = DSHExtensionHub.workspaceDirectory.standardizedFileURL
    let candidate = root.appendingPathComponent(trimmed).standardizedFileURL
    guard candidate.path.hasPrefix(root.path + "/") else { return nil }
    return candidate
  }

  private static func parseJSONDict(_ json: String) -> [String: Any] {
    guard let data = json.data(using: .utf8),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [:] }
    return dict
  }

  private static func tomorrowDate(fromHHMM: String) -> Date? {
    let parts = fromHHMM.split(separator: ":").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    let cal = Calendar.current
    guard let tomorrow = cal.date(byAdding: .day, value: 1, to: .now) else { return nil }
    return cal.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: tomorrow)
  }

  private static func deriveTitle(from prompt: String) -> String {
    let clean = prompt.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.count <= 18 { return clean }
    return String(clean.prefix(18)) + "…"
  }

  /// Extracts a clean, readable ~90-char tail snippet from streaming reasoning/text output
  /// for real-time Dynamic Island and PiP lyric-bar display, stripping markdown formatting noise.
  private static func extractLiveThoughtSnippet(from raw: String) -> String {
    let window = raw.count > 240 ? String(raw.suffix(240)) : raw
    var cleaned = window
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "```", with: "")
      .replacingOccurrences(of: "**", with: "")
      .replacingOccurrences(of: "__", with: "")
      .replacingOccurrences(of: "`", with: "")
    let lines = cleaned
      .components(separatedBy: .newlines)
      .map { line -> String in
        var s = line.trimmingCharacters(in: .whitespaces)
        while s.hasPrefix("#") || s.hasPrefix(">") || s.hasPrefix("*") || s.hasPrefix("-") {
          s.removeFirst()
          s = s.trimmingCharacters(in: .whitespaces)
        }
        return s
      }
      .filter { !$0.isEmpty }
    guard !lines.isEmpty else { return "" }
    cleaned = lines.suffix(2).joined(separator: " ")
    cleaned = cleaned.replacingOccurrences(of: "*", with: "")
    while cleaned.contains("  ") {
      cleaned = cleaned.replacingOccurrences(of: "  ", with: " ")
    }
    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    guard cleaned.count > 90 else { return cleaned }
    return String(cleaned.suffix(90)).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func toolRunningSummary(name: String, argsJSON: String) -> String {
    switch name {
    case "calendar_list": return "读取明日课表…"
    case "reminders_create":
      let args = parseJSONDict(argsJSON)
      let time = args["time"] as? String ?? ""
      return time.isEmpty ? "创建提醒…" : "创建提醒 \(time)…"
    case "device_time": return "读取本机时间…"
    case "workspace_plan": return "同步执行计划…"
    case "task_history": return "查询本地任务账本…"
    case "workspace_list": return "列出工作区文件…"
    case "workspace_read": return "读取工作区文件…"
    case "workspace_write": return "写入工作区文件…"
    case "web_search": return "DeepSeek Search 联网搜索…"
    case "web_fetch": return "读取网页正文…"
    case "screen_ax_tree": return "读取原生无障碍树…"
    case "screen_ax_activate":
      let args = parseJSONDict(argsJSON)
      if let q = args["query"] as? String, !q.isEmpty { return "语义点按「\(q)」…" }
      if let i = args["index"] as? Int { return "语义点按控件 #\(i)…" }
      return "语义点按无障碍控件…"
    case "screen_focus": return "高亮聚焦控件…"
    case "iua_run_code": return "运行屏幕操作脚本…"
    case "screen_capture": return "截取屏幕画面…"
    case "screen_run_actions": return "执行多步动作流水线…"
    case "screen_tap": return "执行屏幕点击…"
    case "screen_tap_batch": return "执行极速连点…"
    case "screen_long_press": return "执行屏幕长按…"
    case "screen_drag": return "执行屏幕滑动…"
    case "screen_scroll": return "执行页面滚动…"
    case "screen_type": return "执行文本输入…"
    case "screen_press_key": return "执行键盘按键…"
    case "screen_home": return "返回主屏幕…"
    case "screen_wait": return "等待页面稳定…"
    case "app_launch": return "启动目标 App…"
    case "app_list": return "读取已安装应用…"
    case "apple_calendar_list": return "查询日历日程…"
    case "apple_calendar_create": return "创建日历日程…"
    case "apple_calendar_delete": return "删除日历日程…"
    case "apple_reminders_list": return "查询提醒事项…"
    case "apple_reminders_create": return "创建提醒事项…"
    case "apple_reminders_complete": return "更新提醒状态…"
    case "apple_contacts_search": return "搜索通讯录…"
    case "apple_contacts_create": return "新建联系人…"
    case "apple_photos_list": return "检索相册列表…"
    case "apple_photos_read": return "读取相册图片…"
    case "apple_location_current": return "获取当前位置…"
    case "apple_motion_steps": return "查询运动步数…"
    case "apple_device_info": return "读取设备状态…"
    case "apple_notification_send": return "发送本地通知…"
    default: return "执行中…"
    }
  }

  private static func toolChecklistStepTitle(name: String, argsJSON: String) -> String {
    let args = parseJSONDict(argsJSON)
    switch name {
    case "app_launch":
      let bid = (args["bundle_id"] as? String) ?? ""
      switch bid {
      case "com.apple.mobilecal": return "打开系统日历"
      case "com.apple.calculator": return "打开计算器"
      case "com.apple.Preferences": return "打开系统设置"
      case "com.apple.mobilesafari": return "打开 Safari"
      case "com.apple.mobilenotes": return "打开备忘录"
      case "com.apple.reminders": return "打开提醒事项"
      case "com.tencent.xin": return "打开微信"
      default:
        let tail = bid.split(separator: ".").last.map(String.init) ?? bid
        return tail.isEmpty ? "启动目标应用" : "打开 \(tail)"
      }
    case "screen_ax_tree":
      if let f = args["filter"] as? String, !f.isEmpty { return "筛选无障碍控件「\(f)」" }
      return "读取页面无障碍树"
    case "screen_ax_activate":
      if let q = args["query"] as? String, !q.isEmpty { return "点按控件「\(q)」" }
      if let i = args["index"] as? Int { return "点按控件 #\(i)" }
      return "语义点按控件"
    case "iua_run_code": return "执行屏幕操作脚本"
    case "screen_capture": return "截取屏幕画面"
    case "screen_run_actions":
      let count = (args["actions"] as? [Any])?.count ?? 0
      return count > 0 ? "连续执行 \(count) 步操作" : "执行动作流水线"
    case "screen_tap", "screen_tap_batch": return "点击屏幕目标"
    case "screen_scroll", "screen_drag": return "滑动浏览页面"
    case "screen_type": return "输入文本内容"
    case "screen_home": return "返回主屏幕"
    case "web_search": return "联网检索资料"
    case "web_fetch": return "读取网页内容"
    case "calendar_list": return "查询课表日历"
    case "reminders_create": return "创建系统提醒"
    case "workspace_write": return "写入工作区文件"
    default: return toolRunningSummary(name: name, argsJSON: argsJSON).replacingOccurrences(of: "…", with: "")
    }
  }

  private static func toolFinishedSummary(name: String, output: String, isError: Bool) -> String {
    if isError {
      return String(output.prefix(44))
    }
    switch name {
    case "calendar_list": return "明日首节课 \(output)"
    case "reminders_create": return String(output.prefix(48))
    case "device_time": return output
    case "workspace_plan": return output
    case "task_history":
      let count = output.split(separator: "\n").count
      return output.contains("暂无") ? "暂无记录" : "已读取 \(count) 条收据"
    default: return String(output.prefix(44))
    }
  }
}
