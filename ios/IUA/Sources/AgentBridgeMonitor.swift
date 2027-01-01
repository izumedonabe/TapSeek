import ActivityKit
import Foundation
import Observation
import UIKit
import UserNotifications

struct AgentPlanSnapshot: Codable, Equatable, Sendable {
  let plan_id: String?
  let goal: String
  let steps: [String]
  let current_index: Int
  let status: String
}

struct AgentApprovalRequest: Codable, Equatable, Sendable, Identifiable {
  let approval_id: String
  let action: String
  let detail: String
  let risk: String
  let timeout_seconds: Double?

  var id: String { approval_id }
}

private struct AgentBridgeStatePayload: Codable, Sendable {
  let plan: AgentPlanSnapshot?
  let pending_approval: AgentApprovalRequest?
}

/// Handles background taps on the interactive iOS Notification Banner ("允许" / "拒绝")
/// without forcing IUA back into the foreground.
final class AgentApprovalNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
  static let shared = AgentApprovalNotificationDelegate()
  static let categoryID = "IUA_APPROVAL_CATEGORY"
  static let allowActionID = "IUA_ALLOW_ACTION"
  static let denyActionID = "IUA_DENY_ACTION"

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .sound, .list]
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse
  ) async {
    let userInfo = response.notification.request.content.userInfo
    guard let approvalID = userInfo["approval_id"] as? String, !approvalID.isEmpty else {
      return
    }
    let bridgeBase = (userInfo["bridge_base"] as? String) ?? ""
    if response.actionIdentifier == Self.allowActionID {
      if approvalID.hasPrefix("local_") || bridgeBase == "local://iua" {
        await MainActor.run {
          AgentBridgeMonitor.shared.deliverLocalApproval(approvalID: approvalID, allow: true)
        }
      } else {
        await AgentBridgeMonitor.sendApprovalDecision(
          approvalID: approvalID, allow: true, bridgeBaseOverride: bridgeBase)
      }
    } else if response.actionIdentifier == Self.denyActionID {
      if approvalID.hasPrefix("local_") || bridgeBase == "local://iua" {
        await MainActor.run {
          AgentBridgeMonitor.shared.deliverLocalApproval(approvalID: approvalID, allow: false)
        }
      } else {
        await AgentBridgeMonitor.sendApprovalDecision(
          approvalID: approvalID, allow: false, bridgeBaseOverride: bridgeBase)
      }
    }
  }
}

private struct SendableActivityHandle: @unchecked Sendable {
  let activity: Activity<AgentActivityAttributes>

  nonisolated func update(
    _ content: ActivityContent<AgentActivityAttributes.ContentState>,
    alertConfiguration: AlertConfiguration? = nil
  ) async {
    await activity.update(content, alertConfiguration: alertConfiguration)
  }

  nonisolated func end(
    _ content: ActivityContent<AgentActivityAttributes.ContentState>?,
    dismissalPolicy: ActivityUIDismissalPolicy
  ) async {
    await activity.end(content, dismissalPolicy: dismissalPolicy)
  }
}

@MainActor
@Observable
final class AgentBridgeMonitor {
  static let shared = AgentBridgeMonitor()

  var isConnected = false
  var isLiveActivityRunning = false
  var liveActivityStatusMessage = ""
  var currentPlan: AgentPlanSnapshot?
  var pendingApproval: AgentApprovalRequest?
  var liveAction = ""
  var liveThought = ""
  var runStartedAt: Date?
  var lastDecisionNote = ""
  var notificationsAuthorized = false

  private var sseTask: Task<Void, Never>?
  private var activeActivity: Activity<AgentActivityAttributes>?
  private var activityDrainTask: Task<Void, Never>?
  private var pendingActivitySnapshot: (
    handle: SendableActivityHandle,
    state: AgentActivityAttributes.ContentState,
    alert: AlertConfiguration?
  )?
  private var pendingControlOps: [@Sendable () async -> Void] = []
  private var cooldownSleepTask: Task<Void, Never>?
  private var lastRoutinePushAt: Date = .distantPast
  private var lastPushedState: AgentActivityAttributes.ContentState?
  private var autoDismissTask: Task<Void, Never>?
  private var finishBgTaskId: UIBackgroundTaskIdentifier = .invalid
  private var localRunEpoch: UInt64 = 0
  private var isLocalRunActive = false
  private var lastThoughtSyncAt: Date = .distantPast
  private var pendingThoughtSyncTask: Task<Void, Never>?
  private var lastNotifiedApprovalID: String?
  private var localApprovalContinuations: [String: CheckedContinuation<Bool, Never>] = [:]
  private var localObserver: NSObjectProtocol?
  private var hasExplicitPlan = false
  private var autoTraceSteps: [String] = []

  private init() {
    refreshLiveActivityFlag()
    localObserver = NotificationCenter.default.addObserver(
      forName: Notification.Name("IUALocalApprovalDecision"),
      object: nil,
      queue: .main
    ) { [weak self] note in
      let id = (note.userInfo?["approval_id"] as? String) ?? ""
      let allow = (note.userInfo?["allow"] as? Bool) ?? false
      Task { @MainActor in
        self?.deliverLocalApproval(approvalID: id, allow: allow)
      }
    }
  }

  func configureOnLaunch() {
    registerNotificationCategory()
    reconcileActivities(endStale: true)
    startMonitoring()
  }

  func registerNotificationCategory() {
    let center = UNUserNotificationCenter.current()
    center.delegate = AgentApprovalNotificationDelegate.shared
    let allow = UNNotificationAction(
      identifier: AgentApprovalNotificationDelegate.allowActionID,
      title: "允许",
      options: []
    )
    let deny = UNNotificationAction(
      identifier: AgentApprovalNotificationDelegate.denyActionID,
      title: "拒绝",
      options: [.destructive]
    )
    let category = UNNotificationCategory(
      identifier: AgentApprovalNotificationDelegate.categoryID,
      actions: [allow, deny],
      intentIdentifiers: [],
      options: [.customDismissAction]
    )
    center.setNotificationCategories([category])
    Task {
      let settings = await center.notificationSettings()
      await MainActor.run {
        self.notificationsAuthorized = settings.authorizationStatus == .authorized
      }
    }
  }

  func requestNotificationPermissionIfNeeded() async {
    let center = UNUserNotificationCenter.current()
    let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    notificationsAuthorized = granted
  }

  private func requestNotificationPermissionIfNotDetermined() async {
    let center = UNUserNotificationCenter.current()
    let settings = await center.notificationSettings()
    if settings.authorizationStatus == .notDetermined {
      await requestNotificationPermissionIfNeeded()
    } else {
      notificationsAuthorized = settings.authorizationStatus == .authorized
    }
  }

  func currentBridgeBaseURLString() -> String {
    guard let ep = SiriBridgeClient.resolveEndpoint() else { return "" }
    return SiriBridgeClient.baseURL(from: ep.url).absoluteString
  }

  func refreshLiveActivityFlag() {
    reconcileActivities(endStale: false)
  }

  /// Ensures at most one `Activity<AgentActivityAttributes>` is active at any time.
  /// Preserves `activeActivity` even if ActivityKit's `.activities` list lags by a tick after `Activity.request`.
  /// When `endStale` is true (on launch), immediately ends any leftover idle/completed/failed activities.
  @discardableResult
  private func reconcileActivities(endStale: Bool = false) -> Activity<AgentActivityAttributes>? {
    guard HostRuntime.supportsLiveActivities else {
      activeActivity = nil
      isLiveActivityRunning = false
      return nil
    }
    var seenIDs: Set<String> = []
    var candidates: [Activity<AgentActivityAttributes>] = []

    if let current = activeActivity {
      seenIDs.insert(current.id)
      candidates.append(current)
    }
    for activity in Activity<AgentActivityAttributes>.activities where !seenIDs.contains(activity.id) {
      seenIDs.insert(activity.id)
      candidates.append(activity)
    }

    if candidates.isEmpty {
      activeActivity = nil
      isLiveActivityRunning = false
      return nil
    }

    var surviving: [Activity<AgentActivityAttributes>] = []
    var toEnd: [Activity<AgentActivityAttributes>] = []

    for activity in candidates {
      let st = activity.content.state.status
      let isStale = endStale && (st != "running" && st != "awaiting_approval")
      if isStale || activity.activityState == .ended || activity.activityState == .dismissed {
        toEnd.append(activity)
      } else {
        surviving.append(activity)
      }
    }

    let keeper: Activity<AgentActivityAttributes>?
    if let current = activeActivity, surviving.contains(where: { $0.id == current.id }) {
      keeper = current
    } else {
      keeper = surviving.first
    }

    if let keeper {
      for extra in surviving where extra.id != keeper.id {
        toEnd.append(extra)
      }
    }

    if !toEnd.isEmpty {
      let handles = toEnd.map(SendableActivityHandle.init)
      Task {
        for dead in handles {
          await dead.end(nil, dismissalPolicy: .immediate)
        }
      }
    }

    activeActivity = keeper
    isLiveActivityRunning = keeper != nil
    return keeper
  }

  func startLiveActivity() {
    guard HostRuntime.supportsLiveActivities else {
      liveActivityStatusMessage = "当前安装包未包含灵动岛扩展（请安装完整版并保留扩展）"
      isLiveActivityRunning = false
      return
    }
    let auth = ActivityAuthorizationInfo()
    guard auth.areActivitiesEnabled else {
      liveActivityStatusMessage = "请在系统设置 → TapSeek 中允许「实时活动」"
      isLiveActivityRunning = false
      return
    }
    autoDismissTask?.cancel()
    autoDismissTask = nil
    Task {
      await requestNotificationPermissionIfNeeded()
      for existing in Activity<AgentActivityAttributes>.activities {
        await existing.end(nil, dismissalPolicy: .immediate)
      }
      activeActivity = nil
      let state = buildActivityState()
      do {
        let created = try Activity.request(
          attributes: AgentActivityAttributes(sessionID: UUID().uuidString),
          content: ActivityContent(state: state, staleDate: nil),
          pushType: nil
        )
        activeActivity = created
        isLiveActivityRunning = true
        liveActivityStatusMessage = "灵动岛已启动（后台实时同步 Plan 与审核）"
      } catch {
        activeActivity = nil
        isLiveActivityRunning = false
        liveActivityStatusMessage = "灵动岛启动失败：\(error.localizedDescription)"
      }
    }
  }

  /// Idempotently ensures a single Dynamic Island Live Activity is active without spawning duplicates.
  func ensureLiveActivityStarted() {
    guard HostRuntime.supportsLiveActivities else { return }
    let auth = ActivityAuthorizationInfo()
    guard auth.areActivitiesEnabled else { return }
    reconcileActivities(endStale: false)
    if activeActivity != nil {
      isLiveActivityRunning = true
      syncLiveActivity(alertTitle: nil, alertBody: nil)
      return
    }
    let state = buildActivityState()
    do {
      let created = try Activity.request(
        attributes: AgentActivityAttributes(sessionID: UUID().uuidString),
        content: ActivityContent(state: state, staleDate: nil),
        pushType: nil
      )
      activeActivity = created
      isLiveActivityRunning = true
    } catch {
      activeActivity = nil
      isLiveActivityRunning = false
    }
  }

  func stopLiveActivity() {
    localRunEpoch &+= 1
    isLocalRunActive = false
    autoDismissTask?.cancel()
    autoDismissTask = nil
    endFinishBackgroundTask()
    pendingThoughtSyncTask?.cancel()
    pendingThoughtSyncTask = nil
    pendingActivitySnapshot = nil
    lastPushedState = nil
    lastRoutinePushAt = .distantPast
    let targetHandle = activeActivity.map(SendableActivityHandle.init)
    let extras = HostRuntime.supportsLiveActivities
      ? Activity<AgentActivityAttributes>.activities
        .filter { $0.id != activeActivity?.id }
        .map(SendableActivityHandle.init)
      : []
    activeActivity = nil
    isLiveActivityRunning = false
    if currentPlan?.plan_id == "local-harness" {
      currentPlan = nil
    }
    liveActivityStatusMessage = "灵动岛已关闭"
    enqueueControlOp {
      if let targetHandle {
        await targetHandle.end(nil, dismissalPolicy: .immediate)
      }
      for existing in extras {
        await existing.end(nil, dismissalPolicy: .immediate)
      }
    }
  }

  func startMonitoring() {
    sseTask?.cancel()
    sseTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        guard let ep = SiriBridgeClient.resolveEndpoint() else {
          self.isConnected = false
          try? await Task.sleep(for: .seconds(3))
          continue
        }
        let base = SiriBridgeClient.baseURL(from: ep.url)
        let url = base.appendingPathComponent("agent").appendingPathComponent("events")
        var req = URLRequest(url: url, timeoutInterval: 3600)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !ep.token.isEmpty {
          req.setValue("Bearer \(ep.token)", forHTTPHeaderField: "Authorization")
        }
        do {
          let (bytes, response) = try await URLSession.shared.bytes(for: req)
          guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            self.isConnected = false
            try? await Task.sleep(for: .seconds(3))
            continue
          }
          self.isConnected = true
          var currentEvent = "message"
          for try await line in bytes.lines {
            if Task.isCancelled { break }
            if line.hasPrefix("event:") {
              currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
              let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
              self.handleSSEPayload(event: currentEvent, jsonString: jsonStr)
            }
          }
        } catch {
          self.isConnected = false
        }
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }

  func stopMonitoring() {
    sseTask?.cancel()
    sseTask = nil
    isConnected = false
  }

  private func handleSSEPayload(event: String, jsonString: String) {
    // Isolate local Harness runs from remote bridge SSE updates so remote idle/state never clobbers local progress.
    guard !isLocalRunActive else { return }
    guard let data = jsonString.data(using: .utf8),
      let decoded = try? JSONDecoder().decode(AgentBridgeStatePayload.self, from: data)
    else { return }

    let prevApprovalID = pendingApproval?.approval_id
    currentPlan = decoded.plan
    pendingApproval = decoded.pending_approval

    if let approval = decoded.pending_approval {
      let isNew = approval.approval_id != prevApprovalID && approval.approval_id != lastNotifiedApprovalID
      if isNew {
        lastNotifiedApprovalID = approval.approval_id
        postApprovalNotification(approval)
      }
      syncLiveActivity(alertTitle: approval.action, alertBody: approval.detail)
    } else {
      if prevApprovalID != nil {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["iua-approval"])
      }
      syncLiveActivity(alertTitle: nil, alertBody: nil)
    }

    syncPiPHUD()
  }

  private func buildActivityState() -> AgentActivityAttributes.ContentState {
    let isLocal = pendingApproval?.approval_id.hasPrefix("local_") == true
    let base = isLocal ? "local://iua" : currentBridgeBaseURLString()
    let goal = currentPlan?.goal ?? "TapSeek"
    let steps = currentPlan?.steps ?? []
    let idx = currentPlan?.current_index ?? 0
    let status: String
    if pendingApproval != nil {
      status = "awaiting_approval"
    } else if let plan = currentPlan {
      status = plan.status
    } else {
      status = "idle"
    }
    return AgentActivityAttributes.ContentState(
      goal: goal,
      steps: steps,
      currentIndex: idx,
      status: status,
      liveAction: liveAction,
      liveThought: liveThought,
      startedAt: runStartedAt,
      pendingApprovalID: pendingApproval?.approval_id,
      pendingAction: pendingApproval?.action,
      pendingDetail: pendingApproval?.detail,
      pendingRisk: pendingApproval?.risk,
      bridgeBaseURL: base
    )
  }

  /// Single-writer coalescing activity dispatcher:
  /// - Control ops (approvals, final state update, `end()`) run immediately in strict FIFO order.
  /// - Routine state updates (phase / tool / plan) deduplicate against `lastPushedState` and enforce
  ///   a global background cooldown (~1.5s) so ActivityKit / `chronod` never throttles or freezes.
  private func startActivityDrainIfNeeded() {
    guard activityDrainTask == nil else { return }
    activityDrainTask = Task { @MainActor [weak self] in
      while let self {
        if !self.pendingControlOps.isEmpty {
          let op = self.pendingControlOps.removeFirst()
          await op()
          continue
        }
        if self.pendingActivitySnapshot != nil {
          let inBackground = UIApplication.shared.applicationState != .active
          let minSpacing: TimeInterval = inBackground ? 1.5 : 0.4
          let elapsed = Date().timeIntervalSince(self.lastRoutinePushAt)
          if elapsed < minSpacing {
            let waitMs = max(50, Int(((minSpacing - elapsed) * 1000.0).rounded()))
            let sleeper = Task<Void, Never> { _ = try? await Task.sleep(for: .milliseconds(waitMs)) }
            self.cooldownSleepTask = sleeper
            await sleeper.value
            self.cooldownSleepTask = nil
            continue
          }
          guard let latest = self.pendingActivitySnapshot else { continue }
          self.pendingActivitySnapshot = nil
          if latest.alert == nil, latest.state == self.lastPushedState {
            continue
          }
          self.lastPushedState = latest.state
          self.lastRoutinePushAt = Date()
          await latest.handle.update(
            ActivityContent(state: latest.state, staleDate: nil),
            alertConfiguration: latest.alert
          )
          continue
        }
        self.activityDrainTask = nil
        return
      }
    }
  }

  private func enqueueControlOp(_ op: @escaping @Sendable () async -> Void) {
    pendingControlOps.append(op)
    cooldownSleepTask?.cancel()
    startActivityDrainIfNeeded()
  }

  private func runControlOp(_ op: @escaping @Sendable () async -> Void) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      pendingControlOps.append {
        await op()
        cont.resume()
      }
      cooldownSleepTask?.cancel()
      startActivityDrainIfNeeded()
    }
  }

  private func endFinishBackgroundTask() {
    if finishBgTaskId != .invalid {
      let id = finishBgTaskId
      finishBgTaskId = .invalid
      UIApplication.shared.endBackgroundTask(id)
    }
  }

  private func syncLiveActivity(
    alertTitle: String?,
    alertBody: String?,
    customAlertTitle: String? = nil,
    onCompleted: (@MainActor @Sendable () -> Void)? = nil
  ) {
    guard let target = reconcileActivities(endStale: false) else {
      onCompleted?()
      return
    }
    let handle = SendableActivityHandle(activity: target)
    let nextState = buildActivityState()
    let alertCfg: AlertConfiguration?
    if let customAlertTitle {
      alertCfg = AlertConfiguration(
        title: LocalizedStringResource(stringLiteral: customAlertTitle),
        body: LocalizedStringResource(stringLiteral: alertBody ?? ""),
        sound: .default
      )
    } else if let alertTitle {
      alertCfg = AlertConfiguration(
        title: LocalizedStringResource(stringLiteral: "待审核：\(alertTitle)"),
        body: LocalizedStringResource(stringLiteral: alertBody ?? "请确认是否允许 Agent 执行此操作"),
        sound: .default
      )
    } else {
      alertCfg = nil
    }
    if alertCfg != nil || onCompleted != nil {
      pendingActivitySnapshot = nil
      lastPushedState = nil
      lastRoutinePushAt = .distantPast
      enqueueControlOp {
        await handle.update(
          ActivityContent(state: nextState, staleDate: nil),
          alertConfiguration: alertCfg
        )
        if let onCompleted {
          await MainActor.run { onCompleted() }
        }
      }
    } else {
      pendingActivitySnapshot = (handle: handle, state: nextState, alert: nil)
      startActivityDrainIfNeeded()
    }
  }

  private func syncPiPHUD() {
    if let approval = pendingApproval {
      AgentPiPHUD.shared.updateProgress(
        goal: currentPlan?.goal ?? "TapSeek",
        actionTitle: "待审核：\(approval.action)",
        thought: "",
        detail: approval.detail,
        status: "awaiting_approval"
      )
    } else if let plan = currentPlan {
      let total = plan.steps.count
      let shown = plan.status == "completed"
        ? total
        : (total > 0 ? min(max(plan.current_index + 1, 1), total) : 0)
      let stepTitle = plan.status == "completed"
        ? "全部步骤已完成"
        : (plan.steps.indices.contains(plan.current_index) ? plan.steps[plan.current_index] : plan.goal)
      let headline = !liveAction.isEmpty ? liveAction : stepTitle
      AgentPiPHUD.shared.updateProgress(
        goal: plan.goal,
        stepNumber: shown,
        totalSteps: total,
        actionTitle: headline,
        thought: liveThought,
        detail: stepTitle,
        status: plan.status
      )
    }
  }

  private func postApprovalNotification(_ approval: AgentApprovalRequest) {
    let content = UNMutableNotificationContent()
    content.title = "敏感操作审核：\(approval.action)"
    content.body = approval.detail
    content.sound = .default
    content.categoryIdentifier = AgentApprovalNotificationDelegate.categoryID
    content.interruptionLevel = .timeSensitive
    let isLocal = approval.approval_id.hasPrefix("local_")
    content.userInfo = [
      "approval_id": approval.approval_id,
      "bridge_base": isLocal ? "local://iua" : currentBridgeBaseURLString(),
    ]
    let request = UNNotificationRequest(identifier: "iua-approval", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request)
  }

  /// Publishes on-device Harness plan progress directly to Dynamic Island & PiP HUD (zero Mac needed).
  func publishLocalPlan(goal: String, steps: [String], currentIndex: Int, status: String) {
    // Never let a trailing projection overwrite a finished/completed run back to "running".
    if !isLocalRunActive && status == "running" {
      return
    }
    if status == "running" {
      autoDismissTask?.cancel()
      autoDismissTask = nil
      endFinishBackgroundTask()
    }
    if !steps.isEmpty {
      hasExplicitPlan = true
    }
    currentPlan = AgentPlanSnapshot(
      plan_id: "local-harness",
      goal: goal,
      steps: steps,
      current_index: currentIndex,
      status: status
    )
    ensureLiveActivityStarted()
    syncPiPHUD()
    if !steps.isEmpty {
      let shown = status == "completed" ? steps.count : min(max(currentIndex + 1, 1), steps.count)
      let cur = steps.indices.contains(currentIndex) ? steps[currentIndex] : goal
      BackgroundKeepAlive.shared.updateStatus(
        title: "\(goal) (\(shown)/\(steps.count))",
        subtitle: cur
      )
    }
  }

  /// Starts a live `/goal`-style step checklist on Dynamic Island and optional Retina PiP HUD.
  func beginLocalRun(goal: String, existingSteps: [String] = [], existingIndex: Int = 0) {
    localRunEpoch &+= 1
    isLocalRunActive = true
    autoDismissTask?.cancel()
    autoDismissTask = nil
    endFinishBackgroundTask()
    pendingThoughtSyncTask?.cancel()
    pendingThoughtSyncTask = nil
    // Also update `lastPushedState` cleanly when starting/ending runs.
    lastPushedState = nil
    lastRoutinePushAt = .distantPast
    runStartedAt = Date()
    liveAction = "分析指令并规划步骤…"
    liveThought = ""
    if !existingSteps.isEmpty {
      hasExplicitPlan = true
      autoTraceSteps = []
      currentPlan = AgentPlanSnapshot(
        plan_id: "local-harness",
        goal: goal,
        steps: existingSteps,
        current_index: existingIndex,
        status: "running"
      )
    } else {
      hasExplicitPlan = false
      autoTraceSteps = ["理解任务与制定步骤"]
      currentPlan = AgentPlanSnapshot(
        plan_id: "local-harness",
        goal: goal,
        steps: autoTraceSteps,
        current_index: 0,
        status: "running"
      )
    }
    ensureLiveActivityStarted()
    Task { @MainActor [weak self] in
      await self?.requestNotificationPermissionIfNotDetermined()
    }
    let pipAutoEnabled = UserDefaults.standard.bool(forKey: AgentPiPHUD.autoEnableDefaultsKey)
    if pipAutoEnabled {
      let total = currentPlan?.steps.count ?? 0
      let shown = total > 0 ? min(max((currentPlan?.current_index ?? 0) + 1, 1), total) : 0
      AgentPiPHUD.shared.startForRun(goal: goal, step: shown, total: total, detail: liveAction)
    }
    BackgroundKeepAlive.shared.updateStatus(title: goal, subtitle: liveAction)
  }

  func updateLocalGoalTitle(_ title: String) {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, let plan = currentPlan else { return }
    currentPlan = AgentPlanSnapshot(
      plan_id: plan.plan_id,
      goal: clean,
      steps: plan.steps,
      current_index: plan.current_index,
      status: plan.status
    )
    syncLiveActivity(alertTitle: nil, alertBody: nil)
    syncPiPHUD()
  }

  func updateLocalPhase(_ phase: String) {
    guard isLocalRunActive else { return }
    let clean = phase.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, clean != liveAction else { return }
    liveAction = clean
    syncLiveActivity(alertTitle: nil, alertBody: nil)
    syncPiPHUD()
    if let plan = currentPlan {
      BackgroundKeepAlive.shared.updateStatus(title: plan.goal, subtitle: clean)
    }
  }

  /// Streams the latest readable Agent thinking/output snippet to PiP immediately.
  /// In background, only caches `liveThought` in memory (bundled into the next milestone push)
  /// instead of firing standalone `Activity.update` calls, preserving `chronod` update budget.
  func updateLocalThought(_ rawSnippet: String) {
    guard isLocalRunActive else { return }
    let clean = Self.cleanThoughtSnippet(rawSnippet)
    guard !clean.isEmpty, clean != liveThought else { return }
    liveThought = clean
    AgentPiPHUD.shared.updateProgress(thought: clean)

    guard UIApplication.shared.applicationState == .active else { return }
    let epoch = localRunEpoch
    let minInterval: TimeInterval = 2.0
    let elapsed = Date().timeIntervalSince(lastThoughtSyncAt)
    if elapsed >= minInterval {
      pendingThoughtSyncTask?.cancel()
      pendingThoughtSyncTask = nil
      lastThoughtSyncAt = Date()
      syncLiveActivity(alertTitle: nil, alertBody: nil)
    } else if pendingThoughtSyncTask == nil {
      let waitMs = max(100, Int(((minInterval - elapsed) * 1000.0).rounded()))
      pendingThoughtSyncTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(waitMs))
        guard !Task.isCancelled, let self, self.isLocalRunActive, self.localRunEpoch == epoch else {
          return
        }
        self.pendingThoughtSyncTask = nil
        self.lastThoughtSyncAt = Date()
        self.syncLiveActivity(alertTitle: nil, alertBody: nil)
      }
    }
  }

  private static func cleanThoughtSnippet(_ raw: String) -> String {
    let cleaned = raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
      .suffix(2)
      .joined(separator: " ")
      .replacingOccurrences(of: "**", with: "")
      .replacingOccurrences(of: "`", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard cleaned.count > 96 else { return cleaned }
    return "…" + String(cleaned.suffix(95))
  }

  func recordLocalToolStarted(stepTitle: String, liveSummary: String) {
    guard isLocalRunActive else { return }
    autoDismissTask?.cancel()
    autoDismissTask = nil
    liveAction = liveSummary
    if !hasExplicitPlan {
      if autoTraceSteps.count == 1 && autoTraceSteps[0] == "理解任务与制定步骤" {
        autoTraceSteps = [stepTitle]
      } else if autoTraceSteps.last != stepTitle {
        autoTraceSteps.append(stepTitle)
        if autoTraceSteps.count > 12 {
          autoTraceSteps.removeFirst(autoTraceSteps.count - 12)
        }
      }
      let goal = currentPlan?.goal ?? "TapSeek"
      currentPlan = AgentPlanSnapshot(
        plan_id: "local-harness",
        goal: goal,
        steps: autoTraceSteps,
        current_index: max(0, autoTraceSteps.count - 1),
        status: "running"
      )
    }
    ensureLiveActivityStarted()
    syncPiPHUD()
    if let plan = currentPlan {
      let total = max(plan.steps.count, 1)
      let shown = min(plan.current_index + 1, total)
      BackgroundKeepAlive.shared.updateStatus(
        title: "\(plan.goal) (\(shown)/\(total))",
        subtitle: liveSummary
      )
    }
  }

  func recordLocalToolFinished(succeeded: Bool) {
    guard isLocalRunActive else { return }
    liveAction = succeeded ? "整理结果并规划下一步…" : "调整方案重试…"
    // Update PiP immediately; skip redundant Live Activity push in background because the next
    // step/tool milestone fires immediately after and saves ActivityKit background budget.
    if UIApplication.shared.applicationState == .active || !succeeded {
      syncLiveActivity(alertTitle: nil, alertBody: nil)
    }
    syncPiPHUD()
  }

  private func postFallbackCompletionNotification(success: Bool) {
    guard notificationsAuthorized else { return }
    let content = UNMutableNotificationContent()
    content.title = success ? "TapSeek 任务已完成" : "TapSeek 已停止执行"
    content.body = success ? "任务已完成，点击查看结果。" : "任务已停止，点击查看状态。"
    content.sound = .default
    let request = UNNotificationRequest(identifier: "iua-run-complete", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request)
  }

  /// Finalizes a local Harness run with terminal priority:
  /// 1. Drops any queued non-urgent thought updates immediately.
  /// 2. Awaits `activity.update(finalState, alert)` so Dynamic Island flips to green "已完成" immediately.
  /// 3. Holds display briefly (~4s in background, ~2.5s in foreground; skipped if background time is low).
  /// 4. Awaits `activity.end(finalState, dismissalPolicy: .immediate)` BEFORE invoking `onActivityUpdated`
  ///    so per-run `BackgroundKeepAlive` lease stays alive until the Dynamic Island has cleanly exited.
  func finishLocalRun(
    success: Bool,
    summary: String = "",
    onActivityUpdated: (@MainActor @Sendable () -> Void)? = nil
  ) {
    let finishEpoch = localRunEpoch
    isLocalRunActive = false
    pendingThoughtSyncTask?.cancel()
    pendingThoughtSyncTask = nil
    pendingActivitySnapshot = nil
    lastPushedState = nil
    lastRoutinePushAt = .distantPast
    autoDismissTask?.cancel()
    autoDismissTask = nil
    endFinishBackgroundTask()
    AgentPiPHUD.shared.stop()

    let cleanSummary = Self.cleanThoughtSnippet(summary)
    liveThought = cleanSummary.isEmpty ? (success ? "已全部完成，点击返回查看结果。" : "") : cleanSummary
    liveAction = success ? "任务已完成" : "已停止执行"

    if let plan = currentPlan {
      let finalSteps: [String]
      if !hasExplicitPlan && !autoTraceSteps.isEmpty {
        finalSteps = autoTraceSteps
      } else {
        finalSteps = plan.steps
      }
      currentPlan = AgentPlanSnapshot(
        plan_id: plan.plan_id,
        goal: plan.goal,
        steps: finalSteps,
        current_index: success ? finalSteps.count : plan.current_index,
        status: success ? "completed" : "failed"
      )
    } else {
      currentPlan = AgentPlanSnapshot(
        plan_id: "local-harness",
        goal: "TapSeek",
        steps: autoTraceSteps,
        current_index: success ? autoTraceSteps.count : 0,
        status: success ? "completed" : "failed"
      )
    }

    let inBackground = UIApplication.shared.applicationState != .active
    let finalState = buildActivityState()
    guard let target = reconcileActivities(endStale: false) else {
      if inBackground {
        postFallbackCompletionNotification(success: success)
      }
      if currentPlan?.plan_id == "local-harness" {
        currentPlan = nil
      }
      onActivityUpdated?()
      return
    }

    let targetID = target.id
    let targetHandle = SendableActivityHandle(activity: target)
    // Privacy-safe completion alert: never put raw chat/group/message text on Lock Screen or Banner.
    let alertCfg: AlertConfiguration? = inBackground
      ? AlertConfiguration(
        title: LocalizedStringResource(stringLiteral: success ? "TapSeek 任务已完成" : "TapSeek 已停止执行"),
        body: LocalizedStringResource(stringLiteral: success ? "任务已完成，点击查看结果。" : "任务已停止，点击查看状态。"),
        sound: .default
      )
      : nil
    let displaySeconds: Double = inBackground ? (success ? 4.0 : 3.0) : (success ? 2.5 : 2.0)

    var skipWaitDueToExpiration = false
    finishBgTaskId = UIApplication.shared.beginBackgroundTask(withName: "iua-live-activity-finish") {
      [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.localRunEpoch == finishEpoch else { return }
        skipWaitDueToExpiration = true
        self.autoDismissTask?.cancel()
      }
    }

    autoDismissTask = Task { @MainActor [weak self] in
      guard let self else {
        onActivityUpdated?()
        return
      }
      // 1. Push terminal state + Dynamic Island expansion alert and wait for ActivityKit delivery.
      await self.runControlOp {
        await targetHandle.update(
          ActivityContent(state: finalState, staleDate: nil),
          alertConfiguration: alertCfg
        )
      }

      guard self.localRunEpoch == finishEpoch else {
        self.endFinishBackgroundTask()
        onActivityUpdated?()
        return
      }

      // 2. Keep green "已完成" visible briefly when background time permits; skip if expiring.
      let bgRemaining = UIApplication.shared.backgroundTimeRemaining
      let canSleep = !skipWaitDueToExpiration
        && (!inBackground || bgRemaining == .greatestFiniteMagnitude || bgRemaining > displaySeconds + 2.0)
      if canSleep {
        try? await Task.sleep(for: .seconds(displaySeconds))
      }

      guard self.localRunEpoch == finishEpoch else {
        self.endFinishBackgroundTask()
        onActivityUpdated?()
        return
      }

      // 3. End Activity immediately and AWAIT completion before releasing BackgroundKeepAlive lease.
      let extras = HostRuntime.supportsLiveActivities
        ? Activity<AgentActivityAttributes>.activities
          .filter { $0.id != targetID }
          .map(SendableActivityHandle.init)
        : []
      if self.activeActivity?.id == targetID {
        self.activeActivity = nil
      }
      self.isLiveActivityRunning = self.activeActivity != nil
      if self.currentPlan?.plan_id == "local-harness" {
        self.currentPlan = nil
      }

      await self.runControlOp {
        let finalContent = ActivityContent(state: finalState, staleDate: nil)
        await targetHandle.end(finalContent, dismissalPolicy: .immediate)
        for extra in extras {
          await extra.end(finalContent, dismissalPolicy: .immediate)
        }
      }

      if self.localRunEpoch == finishEpoch {
        self.autoDismissTask = nil
      }
      self.endFinishBackgroundTask()
      onActivityUpdated?()
    }
  }

  /// Requests explicit approval for an on-device Harness action across Dynamic Island,
  /// interactive Notification Banner (works in background!), and in-app banner.
  func requestLocalApproval(
    action: String,
    detail: String,
    risk: String = "high"
  ) async -> Bool {
    await requestNotificationPermissionIfNeeded()
    let id = "local_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
    let req = AgentApprovalRequest(
      approval_id: id,
      action: action,
      detail: detail,
      risk: risk,
      timeout_seconds: 120
    )
    pendingApproval = req
    postApprovalNotification(req)
    syncLiveActivity(alertTitle: action, alertBody: detail)
    syncPiPHUD()

    return await withCheckedContinuation { cont in
      localApprovalContinuations[id] = cont
    }
  }

  func deliverLocalApproval(approvalID: String, allow: Bool) {
    let key = approvalID.isEmpty ? (localApprovalContinuations.keys.first ?? "") : approvalID
    if pendingApproval?.approval_id == key || approvalID.isEmpty {
      pendingApproval = nil
    }
    lastDecisionNote = allow ? "本机审核：已允许" : "本机审核：已拒绝"
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["iua-approval"])
    syncLiveActivity(alertTitle: nil, alertBody: nil)
    syncPiPHUD()
    if let cont = localApprovalContinuations.removeValue(forKey: key) {
      cont.resume(returning: allow)
    }
  }

  func cancelAllLocalApprovals() {
    let pending = localApprovalContinuations
    localApprovalContinuations.removeAll()
    if pendingApproval?.approval_id.hasPrefix("local_") == true {
      pendingApproval = nil
    }
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["iua-approval"])
    syncLiveActivity(alertTitle: nil, alertBody: nil)
    for (_, cont) in pending {
      cont.resume(returning: false)
    }
  }

  func respondToApproval(approvalID: String, allow: Bool) {
    if approvalID.hasPrefix("local_") {
      deliverLocalApproval(approvalID: approvalID, allow: allow)
      return
    }
    pendingApproval = nil
    lastDecisionNote = allow ? "已允许执行" : "已拒绝操作"
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["iua-approval"])
    syncLiveActivity(alertTitle: nil, alertBody: nil)
    Task {
      await Self.sendApprovalDecision(approvalID: approvalID, allow: allow, bridgeBaseOverride: "")
    }
  }

  static func sendApprovalDecision(
    approvalID: String,
    allow: Bool,
    bridgeBaseOverride: String
  ) async {
    let baseURL: URL?
    if !bridgeBaseOverride.isEmpty, let u = URL(string: bridgeBaseOverride) {
      baseURL = u
    } else if let ep = SiriBridgeClient.resolveEndpoint() {
      baseURL = SiriBridgeClient.baseURL(from: ep.url)
    } else {
      baseURL = nil
    }
    guard let baseURL else { return }
    let url = baseURL
      .appendingPathComponent("agent")
      .appendingPathComponent("approval")
      .appendingPathComponent(approvalID)
    var req = URLRequest(url: url, timeoutInterval: 8)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let ep = SiriBridgeClient.resolveEndpoint(), !ep.token.isEmpty {
      req.setValue("Bearer \(ep.token)", forHTTPHeaderField: "Authorization")
    }
    let decision = allow ? "allow" : "deny"
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["decision": decision])
    _ = try? await URLSession.shared.data(for: req)
  }
}
