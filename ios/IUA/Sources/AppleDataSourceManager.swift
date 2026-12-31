import AgentCore
import Contacts
import CoreLocation
import CoreMotion
import DSHBridge
import EventKit
import Photos
import SwiftUI
import UIKit
import UserNotifications
import os

enum AppleDataSourceAuthState: Equatable {
  case notDetermined
  case authorized
  case limited
  case denied
  case unavailable

  var label: String {
    switch self {
    case .notDetermined: "未授权"
    case .authorized: "已授权"
    case .limited: "部分授权"
    case .denied: "已拒绝"
    case .unavailable: "设备不支持"
    }
  }

  var isUsable: Bool {
    self == .authorized || self == .limited
  }

  var tint: Color {
    switch self {
    case .authorized: HarnessTheme.success
    case .limited: HarnessTheme.accent
    case .denied: HarnessTheme.warning
    case .notDetermined, .unavailable: .secondary
    }
  }
}

@MainActor
@Observable
final class AppleDataSourceManager {
  static let shared = AppleDataSourceManager()

  private static let storageKey = "tapseek.appleDataSourcePolicy.v1"

  var policy: AppleDataSourcePolicy {
    didSet {
      persistPolicy()
    }
  }

  var authStates: [AppleDataSourceKind: AppleDataSourceAuthState] = [:]
  var policyRevision: Int = 0

  /// Thread-safe snapshot so PhoneMCPServer can query enabled tools synchronously from its network queue.
  private let lockedPolicy = OSAllocatedUnfairLock(initialState: AppleDataSourcePolicy())
  private let eventStore = EKEventStore()
  private let contactStore = CNContactStore()
  private let pedometer = CMPedometer()
  private var locationRequester: OneShotLocationRequester?

  private init() {
    let loaded: AppleDataSourcePolicy
    if let data = UserDefaults.standard.data(forKey: Self.storageKey),
      let decoded = try? JSONDecoder().decode(AppleDataSourcePolicy.self, from: data)
    {
      loaded = decoded
    } else {
      loaded = AppleDataSourcePolicy()
    }
    self.policy = loaded
    self.lockedPolicy.withLock { $0 = loaded }
    refreshAllAuthStates()
  }

  nonisolated func currentPolicySnapshot() -> AppleDataSourcePolicy {
    lockedPolicy.withLock { $0 }
  }

  private func persistPolicy() {
    let current = policy
    lockedPolicy.withLock { $0 = current }
    policyRevision &+= 1
    if let data = try? JSONEncoder().encode(current) {
      UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
  }

  func setEnabled(_ enabled: Bool, for kind: AppleDataSourceKind) {
    policy.setEnabled(enabled, for: kind)
    if enabled {
      Task {
        _ = await requestPermission(for: kind)
      }
    }
  }

  func setAccess(_ access: AppleDataSourceAccess, for kind: AppleDataSourceKind) {
    policy.setAccess(access, for: kind)
  }

  func refreshAllAuthStates() {
    for kind in AppleDataSourceKind.allCases {
      authStates[kind] = syncAuthState(for: kind)
    }
    Task {
      let settings = await UNUserNotificationCenter.current().notificationSettings()
      switch settings.authorizationStatus {
      case .authorized, .provisional, .ephemeral:
        authStates[.notifications] = .authorized
      case .denied:
        authStates[.notifications] = .denied
      case .notDetermined:
        authStates[.notifications] = .notDetermined
      @unknown default:
        authStates[.notifications] = .notDetermined
      }
    }
  }

  private func syncAuthState(for kind: AppleDataSourceKind) -> AppleDataSourceAuthState {
    switch kind {
    case .calendar:
      switch EKEventStore.authorizationStatus(for: .event) {
      case .fullAccess: return .authorized
      case .writeOnly: return .limited
      case .denied, .restricted: return .denied
      case .notDetermined: return .notDetermined
      @unknown default: return .notDetermined
      }
    case .reminders:
      switch EKEventStore.authorizationStatus(for: .reminder) {
      case .fullAccess: return .authorized
      case .writeOnly: return .limited
      case .denied, .restricted: return .denied
      case .notDetermined: return .notDetermined
      @unknown default: return .notDetermined
      }
    case .contacts:
      let status = CNContactStore.authorizationStatus(for: .contacts)
      if status == .authorized { return .authorized }
      if #available(iOS 18.0, *), status == .limited { return .limited }
      if status == .denied || status == .restricted { return .denied }
      return .notDetermined
    case .photos:
      switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
      case .authorized: return .authorized
      case .limited: return .limited
      case .denied, .restricted: return .denied
      case .notDetermined: return .notDetermined
      @unknown default: return .notDetermined
      }
    case .location:
      let status = CLLocationManager().authorizationStatus
      switch status {
      case .authorizedAlways, .authorizedWhenInUse: return .authorized
      case .denied, .restricted: return .denied
      case .notDetermined: return .notDetermined
      @unknown default: return .notDetermined
      }
    case .motion:
      guard CMPedometer.isStepCountingAvailable() else { return .unavailable }
      switch CMPedometer.authorizationStatus() {
      case .authorized: return .authorized
      case .denied, .restricted: return .denied
      case .notDetermined: return .notDetermined
      @unknown default: return .notDetermined
      }
    case .deviceStatus:
      return .authorized
    case .notifications:
      return authStates[.notifications] ?? .notDetermined
    }
  }

  func requestPermission(for kind: AppleDataSourceKind) async -> AppleDataSourceAuthState {
    switch kind {
    case .calendar:
      _ = try? await eventStore.requestFullAccessToEvents()
    case .reminders:
      _ = try? await eventStore.requestFullAccessToReminders()
    case .contacts:
      _ = try? await contactStore.requestAccess(for: .contacts)
    case .photos:
      _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    case .location:
      let req = OneShotLocationRequester()
      self.locationRequester = req
      _ = await req.requestAuthorizationOnly()
      self.locationRequester = nil
    case .motion:
      if CMPedometer.isStepCountingAvailable() {
        let now = Date()
        let start = Calendar.current.startOfDay(for: now)
        _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
          pedometer.queryPedometerData(from: start, to: now) { _, err in
            cont.resume(returning: err == nil)
          }
        }
      }
    case .deviceStatus:
      break
    case .notifications:
      _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }
    refreshAllAuthStates()
    return authStates[kind] ?? syncAuthState(for: kind)
  }

  // MARK: - DSH Tool Specs Bridge

  func dshToolSpecs(allowWrite: Bool = true) -> [HarnessToolSpec] {
    AppleDataSourceCatalog.mcpTools(for: policy)
      .filter { allowWrite || !AppleDataSourceCatalog.isWriteTool($0.name) }
      .map { def in
        let rawProps = (def.inputSchema["properties"]?.rawValue as? [String: Any]) ?? [:]
        let sendableProps = rawProps.mapValues { AnySendable($0) }
        return HarnessToolSpec(
          name: def.name,
          description: def.description,
          parameters: sendableProps
        )
      }
  }

  func executeDSHTool(
    name: String,
    argsJSON: String,
    executionGuard: (@MainActor () throws -> Void)? = nil
  ) async -> HarnessToolOutcome {
    let rawArgs = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
    let boxed = rawArgs.mapValues { PhoneMCPBox($0) }
    let res = await executeMCPTool(name: name, arguments: boxed, executionGuard: executionGuard)
    var texts: [String] = []
    var images: [HarnessAttachedImage] = []
    for block in res.content {
      switch block {
      case .text(let t):
        texts.append(t)
      case .image(let b64, let mime):
        images.append(HarnessAttachedImage(base64: b64, mediaType: mime))
      }
    }
    return HarnessToolOutcome(
      output: texts.isEmpty ? (res.isError ? "执行失败" : "完成") : texts.joined(separator: "\n"),
      isError: res.isError,
      images: images
    )
  }

  // MARK: - MCP & Shared Tool Dispatcher

  private var activeExecutionGuard: (@MainActor () throws -> Void)?

  func executeMCPTool(
    name: String,
    arguments: [String: PhoneMCPBox],
    executionGuard: (@MainActor () throws -> Void)? = nil
  ) async -> PhoneMCPToolCallResult {
    let current = policy
    guard AppleDataSourceCatalog.isToolAllowed(name, policy: current) else {
      return .text(
        "数据源工具 \(name) 未开启或未授予写入权限。请在 TapSeek「设置 → 数据源与权限」中启用。",
        isError: true
      )
    }
    let prevGuard = activeExecutionGuard
    activeExecutionGuard = executionGuard
    defer { activeExecutionGuard = prevGuard }
    let args = arguments.mapValues(\.rawValue)
    do {
      try Task.checkCancellation()
      try executionGuard?()
      switch name {
      case "apple_calendar_list":
        return try await runCalendarList(args)
      case "apple_calendar_create":
        return try await runCalendarCreate(args)
      case "apple_calendar_delete":
        return try await runCalendarDelete(args)
      case "apple_reminders_list":
        return try await runRemindersList(args)
      case "apple_reminders_create":
        return try await runRemindersCreate(args)
      case "apple_reminders_complete":
        return try await runRemindersComplete(args)
      case "apple_contacts_search":
        return try await runContactsSearch(args)
      case "apple_contacts_create":
        return try await runContactsCreate(args)
      case "apple_photos_list":
        return try await runPhotosList(args)
      case "apple_photos_read":
        return try await runPhotosRead(args)
      case "apple_location_current":
        return try await runLocationCurrent()
      case "apple_motion_steps":
        return try await runMotionSteps(args)
      case "apple_device_info":
        return try runDeviceInfo()
      case "apple_notification_send":
        return try await runNotificationSend(args)
      default:
        return .text("未知数据源工具：\(name)", isError: true)
      }
    } catch {
      return .text("Error: \(error.localizedDescription)", isError: true)
    }
  }

  // MARK: - Calendar (EventKit)

  private func ensureCalendarAccess() async throws {
    let status = EKEventStore.authorizationStatus(for: .event)
    if status == .notDetermined {
      let granted = try await eventStore.requestFullAccessToEvents()
      refreshAllAuthStates()
      guard granted else { throw DeviceIssue("未授予日历权限，请在系统设置 → TapSeek 中开启。") }
    } else if status != .fullAccess {
      throw DeviceIssue("日历权限未开启，请在系统设置 → TapSeek 中允许「完全访问日历」。")
    }
  }

  private func verifyPolicyStillAllows(_ name: String) throws {
    try Task.checkCancellation()
    try activeExecutionGuard?()
    guard AppleDataSourceCatalog.isToolAllowed(name, policy: policy) else {
      throw DeviceIssue("数据源工具 \(name) 已被关闭或未授予写入权限。")
    }
  }

  private func runCalendarList(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensureCalendarAccess()
    try verifyPolicyStillAllows("apple_calendar_list")
    let cal = Calendar.current
    let dayFmt = DateFormatter()
    dayFmt.dateFormat = "yyyy-MM-dd"
    dayFmt.timeZone = .current

    let todayStart = cal.startOfDay(for: Date())
    let startDate: Date = {
      if let s = args["start_date"] as? String, let d = dayFmt.date(from: s) {
        return cal.startOfDay(for: d)
      }
      return todayStart
    }()
    let endDate: Date = {
      if let e = args["end_date"] as? String, let d = dayFmt.date(from: e) {
        return cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: d)) ?? d
      }
      return cal.date(byAdding: .day, value: 7, to: startDate) ?? startDate.addingTimeInterval(7 * 86400)
    }()

    let filterName = ((args["calendar_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let calendars: [EKCalendar]? = filterName.isEmpty
      ? nil
      : eventStore.calendars(for: .event).filter {
        $0.title.localizedCaseInsensitiveContains(filterName)
      }

    let pred = eventStore.predicateForEvents(withStart: startDate, end: endDate, calendars: calendars)
    let events = eventStore.events(matching: pred).sorted { $0.startDate < $1.startDate }
    let iso = ISO8601DateFormatter()
    iso.timeZone = .current

    let rows: [[String: Any]] = events.prefix(120).map { ev in
      var row: [String: Any] = [
        "event_id": ev.eventIdentifier ?? "",
        "title": ev.title ?? "",
        "calendar": ev.calendar?.title ?? "",
        "all_day": ev.isAllDay,
        "start": iso.string(from: ev.startDate),
        "end": iso.string(from: ev.endDate),
      ]
      if let loc = ev.location, !loc.isEmpty { row["location"] = loc }
      if let notes = ev.notes, !notes.isEmpty { row["notes"] = String(notes.prefix(300)) }
      return row
    }
    return try jsonTextResult(["count": rows.count, "events": rows])
  }

  private func runCalendarCreate(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensureCalendarAccess()
    try verifyPolicyStillAllows("apple_calendar_create")
    let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { throw DeviceIssue("缺少日程标题 title。") }
    let startRaw = (args["start_iso"] as? String) ?? ""
    guard let start = Self.parseISO8601(startRaw) else {
      throw DeviceIssue("start_iso 格式无效，请使用 ISO-8601（例如 2026-12-31T14:00:00+08:00）。")
    }
    let end: Date = {
      if let endRaw = args["end_iso"] as? String, let parsed = Self.parseISO8601(endRaw), parsed > start {
        return parsed
      }
      return start.addingTimeInterval(3600)
    }()

    let event = EKEvent(eventStore: eventStore)
    event.title = title
    event.startDate = start
    event.endDate = end
    event.isAllDay = (args["all_day"] as? Bool) ?? false
    if let loc = args["location"] as? String, !loc.isEmpty { event.location = loc }
    if let notes = args["notes"] as? String, !notes.isEmpty { event.notes = notes }

    if let calName = (args["calendar_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !calName.isEmpty
    {
      guard let matched = eventStore.calendars(for: .event).first(where: {
        $0.allowsContentModifications && $0.title.localizedCaseInsensitiveContains(calName)
      }) else {
        throw DeviceIssue("未找到可写入的目标日历「\(calName)」，已中止以避免误写入默认日历。")
      }
      event.calendar = matched
    } else {
      event.calendar = eventStore.defaultCalendarForNewEvents
    }
    guard event.calendar != nil else { throw DeviceIssue("没有可写入的目标日历。") }
    try eventStore.save(event, span: .thisEvent, commit: true)
    return try jsonTextResult([
      "created": true,
      "event_id": event.eventIdentifier ?? "",
      "title": event.title ?? title,
      "calendar": event.calendar.title,
    ])
  }

  private func runCalendarDelete(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensureCalendarAccess()
    try verifyPolicyStillAllows("apple_calendar_delete")
    let eventID = ((args["event_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !eventID.isEmpty else { throw DeviceIssue("缺少 event_id。") }
    guard let event = eventStore.event(withIdentifier: eventID) else {
      throw DeviceIssue("未找到对应日程（event_id=\(eventID)）。")
    }
    let title = event.title ?? ""
    try eventStore.remove(event, span: .thisEvent, commit: true)
    return try jsonTextResult(["deleted": true, "event_id": eventID, "title": title])
  }

  // MARK: - Reminders (EventKit)

  private func ensureRemindersAccess() async throws {
    let status = EKEventStore.authorizationStatus(for: .reminder)
    if status == .notDetermined {
      let granted = try await eventStore.requestFullAccessToReminders()
      refreshAllAuthStates()
      guard granted else { throw DeviceIssue("未授予提醒事项权限，请在系统设置 → TapSeek 中开启。") }
    } else if status != .fullAccess {
      throw DeviceIssue("提醒事项权限未开启，请在系统设置 → TapSeek 中允许访问。")
    }
  }

  private func runRemindersList(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensureRemindersAccess()
    try verifyPolicyStillAllows("apple_reminders_list")
    let includeCompleted = (args["include_completed"] as? Bool) ?? false
    let limit = max(1, min(150, Self.intArg(args, "limit", default: 50)))
    let listName = ((args["list_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    let calendars: [EKCalendar]? = listName.isEmpty
      ? nil
      : eventStore.calendars(for: .reminder).filter {
        $0.title.localizedCaseInsensitiveContains(listName)
      }

    let predicate = includeCompleted
      ? eventStore.predicateForReminders(in: calendars)
      : eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)

    let store = eventStore
    let jsonText: String = await withCheckedContinuation { cont in
      store.fetchReminders(matching: predicate) { reminders in
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        let cal = Calendar.current
        let rows: [[String: Any]] = (reminders ?? []).prefix(limit).map { r in
          var row: [String: Any] = [
            "reminder_id": r.calendarItemIdentifier,
            "title": r.title ?? "",
            "list": r.calendar?.title ?? "",
            "completed": r.isCompleted,
            "priority": r.priority,
          ]
          if let comps = r.dueDateComponents, let due = cal.date(from: comps) {
            row["due"] = iso.string(from: due)
          }
          if let notes = r.notes, !notes.isEmpty { row["notes"] = String(notes.prefix(300)) }
          return row
        }
        let payload: [String: Any] = ["count": rows.count, "reminders": rows]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        cont.resume(returning: String(decoding: data, as: UTF8.self))
      }
    }
    return .text(jsonText)
  }

  private func runRemindersCreate(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensureRemindersAccess()
    try verifyPolicyStillAllows("apple_reminders_create")
    let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { throw DeviceIssue("缺少提醒标题 title。") }

    let reminder = EKReminder(eventStore: eventStore)
    reminder.title = title
    if let notes = args["notes"] as? String, !notes.isEmpty { reminder.notes = notes }
    if let prio = args["priority"] as? NSNumber { reminder.priority = prio.intValue }
    if let dueRaw = args["due_iso"] as? String, !dueRaw.isEmpty {
      guard let due = Self.parseISO8601(dueRaw) else {
        throw DeviceIssue("due_iso 格式无效，请使用 ISO-8601。")
      }
      reminder.dueDateComponents = Calendar.current.dateComponents(
        [.year, .month, .day, .hour, .minute, .second], from: due
      )
      reminder.addAlarm(EKAlarm(absoluteDate: due))
    }

    if let listName = (args["list_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !listName.isEmpty
    {
      guard let matched = eventStore.calendars(for: .reminder).first(where: {
        $0.allowsContentModifications && $0.title.localizedCaseInsensitiveContains(listName)
      }) else {
        throw DeviceIssue("未找到可写入的提醒清单「\(listName)」，已中止以避免误写入默认清单。")
      }
      reminder.calendar = matched
    } else {
      reminder.calendar = eventStore.defaultCalendarForNewReminders()
    }
    guard reminder.calendar != nil else { throw DeviceIssue("没有可写入的提醒清单。") }
    try eventStore.save(reminder, commit: true)
    return try jsonTextResult([
      "created": true,
      "reminder_id": reminder.calendarItemIdentifier,
      "title": reminder.title ?? title,
      "list": reminder.calendar.title,
    ])
  }

  private func runRemindersComplete(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensureRemindersAccess()
    try verifyPolicyStillAllows("apple_reminders_complete")
    let remID = ((args["reminder_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !remID.isEmpty else { throw DeviceIssue("缺少 reminder_id。") }
    let completed = (args["completed"] as? Bool) ?? true
    guard let item = eventStore.calendarItem(withIdentifier: remID) as? EKReminder else {
      throw DeviceIssue("未找到提醒事项（reminder_id=\(remID)）。")
    }
    item.isCompleted = completed
    try eventStore.save(item, commit: true)
    return try jsonTextResult([
      "updated": true,
      "reminder_id": remID,
      "title": item.title ?? "",
      "completed": item.isCompleted,
    ])
  }

  // MARK: - Contacts

  private func ensureContactsAccess() async throws {
    let status = CNContactStore.authorizationStatus(for: .contacts)
    let isAllowed: Bool = {
      if status == .authorized { return true }
      if #available(iOS 18.0, *), status == .limited { return true }
      return false
    }()
    if status == .notDetermined {
      let granted = try await contactStore.requestAccess(for: .contacts)
      refreshAllAuthStates()
      guard granted else { throw DeviceIssue("未授予通讯录权限，请在系统设置 → TapSeek 中开启。") }
    } else if !isAllowed {
      throw DeviceIssue("通讯录权限未开启，请在系统设置 → TapSeek 中允许访问。")
    }
  }

  private func runContactsSearch(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensureContactsAccess()
    try verifyPolicyStillAllows("apple_contacts_search")
    let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { throw DeviceIssue("缺少搜索词 query。") }
    let limit = max(1, min(50, Self.intArg(args, "limit", default: 20)))
    let lower = query.lowercased()

    // Execute synchronous Contacts enumeration off MainActor so large address books never stall UI.
    let jsonText = try await Task.detached(priority: .userInitiated) {
      let store = CNContactStore()
      let keys: [CNKeyDescriptor] = [
        CNContactIdentifierKey as CNKeyDescriptor,
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactPhoneNumbersKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
        CNContactBirthdayKey as CNKeyDescriptor,
      ]
      let request = CNContactFetchRequest(keysToFetch: keys)
      var results: [[String: Any]] = []
      try store.enumerateContacts(with: request) { contact, stop in
        let fullName = "\(contact.familyName)\(contact.givenName) \(contact.givenName) \(contact.familyName)"
          .trimmingCharacters(in: .whitespaces)
        let phones = contact.phoneNumbers.map { $0.value.stringValue }
        let emails = contact.emailAddresses.map { String($0.value) }
        let org = contact.organizationName

        let matched =
          fullName.lowercased().contains(lower)
          || org.lowercased().contains(lower)
          || phones.contains(where: { $0.lowercased().contains(lower) })
          || emails.contains(where: { $0.lowercased().contains(lower) })
        guard matched else { return }

        var row: [String: Any] = [
          "id": contact.identifier,
          "name": [contact.familyName, contact.givenName].filter { !$0.isEmpty }.joined(separator: " "),
          "phones": phones,
          "emails": emails,
        ]
        if !org.isEmpty { row["organization"] = org }
        if let b = contact.birthday, let m = b.month, let d = b.day {
          row["birthday"] = b.year.map { "\($0)-\(m)-\(d)" } ?? "\(m)-\(d)"
        }
        results.append(row)
        if results.count >= limit {
          stop.pointee = true
        }
      }
      let payload: [String: Any] = ["count": results.count, "contacts": results]
      let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
      return String(decoding: data, as: UTF8.self)
    }.value
    return .text(jsonText)
  }

  private func runContactsCreate(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensureContactsAccess()
    try verifyPolicyStillAllows("apple_contacts_create")
    let given = ((args["given_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let family = ((args["family_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !given.isEmpty || !family.isEmpty else { throw DeviceIssue("至少需要提供 given_name 或 family_name。") }

    let contact = CNMutableContact()
    contact.givenName = given
    contact.familyName = family
    if let org = args["organization"] as? String, !org.isEmpty { contact.organizationName = org }
    if let phone = args["phone"] as? String, !phone.isEmpty {
      contact.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))]
    }
    if let email = args["email"] as? String, !email.isEmpty {
      contact.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: email as NSString)]
    }
    if let note = args["note"] as? String, !note.isEmpty { contact.note = note }

    let saveRequest = CNSaveRequest()
    saveRequest.add(contact, toContainerWithIdentifier: nil)
    try contactStore.execute(saveRequest)
    return try jsonTextResult([
      "created": true,
      "name": [family, given].filter { !$0.isEmpty }.joined(separator: " "),
    ])
  }

  // MARK: - Photos (PhotoKit, Read-Only)

  private func ensurePhotosAccess() async throws {
    let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    if status == .notDetermined {
      let next = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
      refreshAllAuthStates()
      guard next == .authorized || next == .limited else {
        throw DeviceIssue("未授予相册权限，请在系统设置 → TapSeek 中开启。")
      }
    } else if status != .authorized && status != .limited {
      throw DeviceIssue("相册权限未开启，请在系统设置 → TapSeek 中允许访问。")
    }
  }

  private func runPhotosList(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensurePhotosAccess()
    try verifyPolicyStillAllows("apple_photos_list")
    let filter = ((args["filter"] as? String) ?? "all").lowercased()
    let limit = max(1, min(50, Self.intArg(args, "limit", default: 15)))

    let options = PHFetchOptions()
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    options.fetchLimit = limit
    switch filter {
    case "screenshots":
      options.predicate = NSPredicate(
        format: "(mediaSubtype & %d) != 0",
        PHAssetMediaSubtype.photoScreenshot.rawValue
      )
    case "favorites":
      options.predicate = NSPredicate(format: "isFavorite == YES")
    default:
      break
    }

    let fetch = PHAsset.fetchAssets(with: .image, options: options)
    let iso = ISO8601DateFormatter()
    iso.timeZone = .current
    var items: [[String: Any]] = []
    fetch.enumerateObjects { asset, _, _ in
      var row: [String: Any] = [
        "asset_id": asset.localIdentifier,
        "width": asset.pixelWidth,
        "height": asset.pixelHeight,
        "is_screenshot": asset.mediaSubtypes.contains(.photoScreenshot),
        "is_favorite": asset.isFavorite,
      ]
      if let date = asset.creationDate { row["created_at"] = iso.string(from: date) }
      items.append(row)
    }
    return try jsonTextResult(["count": items.count, "photos": items])
  }

  private func runPhotosRead(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    try await ensurePhotosAccess()
    try verifyPolicyStillAllows("apple_photos_read")
    let assetID = ((args["asset_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !assetID.isEmpty else { throw DeviceIssue("缺少 asset_id。") }
    let maxDim = max(256, min(2048, Self.intArg(args, "max_dim", default: 1024)))
    let quality = max(30, min(95, Self.intArg(args, "quality", default: 75)))

    let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
    guard let asset = fetch.firstObject else {
      throw DeviceIssue("未找到照片（asset_id=\(assetID)）。")
    }

    let reqOpts = PHImageRequestOptions()
    reqOpts.deliveryMode = .highQualityFormat
    reqOpts.isNetworkAccessAllowed = true
    reqOpts.resizeMode = .fast

    let targetSize = CGSize(width: maxDim, height: maxDim)
    let imageData: Data = try await withCheckedThrowingContinuation { cont in
      let done = OSAllocatedUnfairLock(initialState: false)
      PHImageManager.default().requestImage(
        for: asset,
        targetSize: targetSize,
        contentMode: .aspectFit,
        options: reqOpts
      ) { image, info in
        let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
        if isDegraded { return }
        let shouldResume = done.withLock { flag -> Bool in
          guard !flag else { return false }
          flag = true
          return true
        }
        guard shouldResume else { return }
        if let image, let jpeg = image.jpegData(compressionQuality: CGFloat(quality) / 100.0) {
          cont.resume(returning: jpeg)
        } else {
          cont.resume(throwing: DeviceIssue("无法读取照片图像数据（可能尚未从 iCloud 下载）。"))
        }
      }
    }

    return PhoneMCPToolCallResult(content: [
      .image(base64: imageData.base64EncodedString(), mimeType: "image/jpeg"),
      .text("Photo \(asset.pixelWidth)x\(asset.pixelHeight) -> JPEG (\(imageData.count) bytes)"),
    ])
  }

  // MARK: - Location (CoreLocation, One-Shot)

  private func runLocationCurrent() async throws -> PhoneMCPToolCallResult {
    let req = OneShotLocationRequester()
    self.locationRequester = req
    defer { self.locationRequester = nil }

    let loc = try await req.fetchOneShotLocation()
    refreshAllAuthStates()
    try verifyPolicyStillAllows("apple_location_current")

    var payload: [String: Any] = [
      "latitude": loc.coordinate.latitude,
      "longitude": loc.coordinate.longitude,
      "horizontal_accuracy_m": loc.horizontalAccuracy,
      "timestamp": ISO8601DateFormatter().string(from: loc.timestamp),
    ]

    if let placemark = try? await CLGeocoder().reverseGeocodeLocation(loc).first {
      if let country = placemark.country { payload["country"] = country }
      if let admin = placemark.administrativeArea { payload["region"] = admin }
      if let city = placemark.locality { payload["city"] = city }
      if let sub = placemark.subLocality { payload["district"] = sub }
      if let thoroughfare = placemark.thoroughfare { payload["street"] = thoroughfare }
      if let name = placemark.name { payload["place_name"] = name }
    }
    return try jsonTextResult(payload)
  }

  // MARK: - Motion Steps (CoreMotion CMPedometer)

  private func runMotionSteps(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    guard CMPedometer.isStepCountingAvailable() else {
      throw DeviceIssue("当前设备不支持步数统计（模拟器或无运动协处理器）。")
    }
    let days = max(1, min(7, Self.intArg(args, "days", default: 1)))
    let cal = Calendar.current
    let now = Date()
    let todayStart = cal.startOfDay(for: now)
    let start = cal.date(byAdding: .day, value: -(days - 1), to: todayStart) ?? todayStart

    struct StepsSnapshot: Sendable {
      let steps: Int
      let startDate: Date
      let endDate: Date
      let distanceMeters: Int?
      let floorsAscended: Int?
      let floorsDescended: Int?
    }

    let snapshot: StepsSnapshot = try await withCheckedThrowingContinuation { cont in
      pedometer.queryPedometerData(from: start, to: now) { pedData, error in
        if let error {
          cont.resume(throwing: error)
        } else if let pedData {
          cont.resume(returning: StepsSnapshot(
            steps: pedData.numberOfSteps.intValue,
            startDate: pedData.startDate,
            endDate: pedData.endDate,
            distanceMeters: pedData.distance.map { Int($0.doubleValue.rounded()) },
            floorsAscended: pedData.floorsAscended?.intValue,
            floorsDescended: pedData.floorsDescended?.intValue
          ))
        } else {
          cont.resume(throwing: DeviceIssue("未获取到步数数据。"))
        }
      }
    }
    refreshAllAuthStates()

    var payload: [String: Any] = [
      "days": days,
      "steps": snapshot.steps,
      "from": ISO8601DateFormatter().string(from: snapshot.startDate),
      "to": ISO8601DateFormatter().string(from: snapshot.endDate),
    ]
    if let dist = snapshot.distanceMeters { payload["distance_meters"] = dist }
    if let up = snapshot.floorsAscended { payload["floors_ascended"] = up }
    if let down = snapshot.floorsDescended { payload["floors_descended"] = down }
    return try jsonTextResult(payload)
  }

  // MARK: - Device Status (Zero Prompt)

  private func runDeviceInfo() throws -> PhoneMCPToolCallResult {
    let dev = UIDevice.current
    let prevMonitoring = dev.isBatteryMonitoringEnabled
    dev.isBatteryMonitoringEnabled = true
    defer { dev.isBatteryMonitoringEnabled = prevMonitoring }

    let batteryState: String = switch dev.batteryState {
    case .charging: "charging"
    case .full: "full"
    case .unplugged: "unplugged"
    default: "unknown"
    }

    var freeGB: Double?
    var totalGB: Double?
    if let vals = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey,
      .volumeTotalCapacityKey,
    ]) {
      if let avail = vals.volumeAvailableCapacityForImportantUsage {
        freeGB = (Double(avail) / 1_073_741_824.0 * 10).rounded() / 10
      }
      if let total = vals.volumeTotalCapacity {
        totalGB = (Double(total) / 1_073_741_824.0 * 10).rounded() / 10
      }
    }

    var payload: [String: Any] = [
      "device_name": dev.name,
      "model": dev.model,
      "system_name": dev.systemName,
      "system_version": dev.systemVersion,
      "battery_percent": dev.batteryLevel >= 0 ? Int((dev.batteryLevel * 100).rounded()) : -1,
      "battery_state": batteryState,
      "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled,
      "timezone": TimeZone.current.identifier,
      "locale": Locale.current.identifier,
    ]
    if let freeGB { payload["available_storage_gb"] = freeGB }
    if let totalGB { payload["total_storage_gb"] = totalGB }
    return try jsonTextResult(payload)
  }

  // MARK: - Local Notifications

  private func runNotificationSend(_ args: [String: Any]) async throws -> PhoneMCPToolCallResult {
    let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let body = ((args["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty && !body.isEmpty else {
      throw DeviceIssue("缺少通知标题 title 或正文 body。")
    }
    let delay = max(1, min(86400, Self.intArg(args, "delay_seconds", default: 1)))

    let center = UNUserNotificationCenter.current()
    let settings = await center.notificationSettings()
    if settings.authorizationStatus == .notDetermined {
      let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
      refreshAllAuthStates()
      guard granted else { throw DeviceIssue("未授予本地通知权限，请在系统设置 → TapSeek 中开启。") }
    } else if settings.authorizationStatus == .denied {
      throw DeviceIssue("通知权限已被拒绝，请在系统设置 → TapSeek 中开启。")
    }
    try verifyPolicyStillAllows("apple_notification_send")

    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default

    let id = "tapseek.notify.\(UUID().uuidString)"
    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(delay), repeats: false)
    let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    try await center.add(request)
    return try jsonTextResult([
      "scheduled": true,
      "notification_id": id,
      "delay_seconds": delay,
    ])
  }

  // MARK: - Helpers

  private func jsonTextResult(_ object: [String: Any]) throws -> PhoneMCPToolCallResult {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return .text(String(decoding: data, as: UTF8.self))
  }

  private static func intArg(_ dict: [String: Any], _ key: String, default fallback: Int) -> Int {
    if let n = dict[key] as? NSNumber { return n.intValue }
    return fallback
  }

  private static func parseISO8601(_ raw: String) -> Date? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let f1 = ISO8601DateFormatter()
    f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f1.date(from: trimmed) { return d }
    let f2 = ISO8601DateFormatter()
    f2.formatOptions = [.withInternetDateTime]
    if let d = f2.date(from: trimmed) { return d }
    let f3 = DateFormatter()
    f3.dateFormat = "yyyy-MM-dd HH:mm"
    f3.timeZone = .current
    return f3.date(from: trimmed)
  }
}

// MARK: - One-Shot CoreLocation Delegate

@MainActor
private final class OneShotLocationRequester: NSObject, CLLocationManagerDelegate {
  private let manager = CLLocationManager()
  private var authCont: CheckedContinuation<CLAuthorizationStatus, Never>?
  private var locCont: CheckedContinuation<CLLocation, Error>?
  private var timeoutTask: Task<Void, Never>?

  override init() {
    super.init()
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
  }

  func requestAuthorizationOnly() async -> CLAuthorizationStatus {
    let cur = manager.authorizationStatus
    if cur != .notDetermined { return cur }
    return await withCheckedContinuation { cont in
      self.authCont = cont
      manager.requestWhenInUseAuthorization()
      timeoutTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(15))
        if let pending = self?.authCont {
          self?.authCont = nil
          pending.resume(returning: self?.manager.authorizationStatus ?? .notDetermined)
        }
      }
    }
  }

  func fetchOneShotLocation() async throws -> CLLocation {
    var status = manager.authorizationStatus
    if status == .notDetermined {
      status = await requestAuthorizationOnly()
    }
    guard status == .authorizedWhenInUse || status == .authorizedAlways else {
      throw DeviceIssue("定位权限未开启，请在系统设置 → TapSeek 中允许「使用 App 期间」定位。")
    }

    return try await withCheckedThrowingContinuation { cont in
      self.locCont = cont
      manager.requestLocation()
      timeoutTask?.cancel()
      timeoutTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(10))
        if let pending = self?.locCont {
          self?.locCont = nil
          self?.manager.stopUpdatingLocation()
          pending.resume(throwing: DeviceIssue("定位超时，请确认已开启定位服务。"))
        }
      }
    }
  }

  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    let status = manager.authorizationStatus
    Task { @MainActor [weak self] in
      guard let self, status != .notDetermined, let pending = self.authCont else { return }
      self.authCont = nil
      self.timeoutTask?.cancel()
      pending.resume(returning: status)
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    guard let latest = locations.last else { return }
    Task { @MainActor [weak self] in
      guard let self, let pending = self.locCont else { return }
      self.locCont = nil
      self.timeoutTask?.cancel()
      pending.resume(returning: latest)
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    Task { @MainActor [weak self] in
      guard let self, let pending = self.locCont else { return }
      self.locCont = nil
      self.timeoutTask?.cancel()
      pending.resume(throwing: error)
    }
  }
}

// MARK: - Settings Subpage: Data Sources & Permissions (Apple HIG Native Layout)

struct DataSourcesSettingsView: View {
  @State private var manager = AppleDataSourceManager.shared

  var body: some View {
    List {
      Section {
        Text("默认全部关闭。已启用的数据源会同步提供给「内置 Agent」与「MCP 服务」，关闭后立即停止访问。不包含剪贴板。")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }

      ForEach(AppleDataSourceKind.allCases) { kind in
        let cfg = manager.policy.config(for: kind)
        let auth = manager.authStates[kind] ?? .notDetermined

        Section {
          Toggle(
            isOn: Binding(
              get: { manager.policy.isEnabled(kind) },
              set: { newValue in
                Haptics.tap()
                manager.setEnabled(newValue, for: kind)
              }
            )
          ) {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(kind.title)
                  .font(.body)
                Text(kind.subtitle)
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: kind.systemImage)
                .foregroundStyle(cfg.enabled ? HarnessTheme.accent : .secondary)
            }
          }
          .disabled(auth == .unavailable)
          .accessibilityIdentifier("datasources.toggle.\(kind.rawValue)")

          if cfg.enabled && kind.supportsWriteToggle {
            Picker(
              "访问级别",
              selection: Binding(
                get: { manager.policy.config(for: kind).access },
                set: { newAccess in
                  Haptics.tap()
                  manager.setAccess(newAccess, for: kind)
                }
              )
            ) {
              ForEach(AppleDataSourceAccess.allCases) { level in
                Text(level.title).tag(level)
              }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("datasources.access.\(kind.rawValue)")
          }

          if cfg.enabled && auth == .notDetermined {
            Button("请求系统授权") {
              Haptics.tap()
              Task { _ = await manager.requestPermission(for: kind) }
            }
            .font(.subheadline)
          } else if cfg.enabled && auth == .denied {
            Button("前往系统设置开启权限") {
              if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
              }
            }
            .font(.subheadline)
            .foregroundStyle(HarnessTheme.warning)
          }
        } footer: {
          if auth == .denied {
            Text("系统权限：已拒绝。请在 iOS「设置 → TapSeek」中重新允许访问。")
          } else if auth == .unavailable {
            Text("当前设备不支持此项能力。")
          } else {
            Text("系统权限：\(auth.label)")
          }
        }
      }
    }
    .listStyle(.insetGrouped)
    .navigationTitle("数据源与权限")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      manager.refreshAllAuthStates()
    }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
      manager.refreshAllAuthStates()
    }
  }
}
