import AgentCore
import Foundation

/// Shared fail-closed coordinator for TapSeek Keyboard text injection across both the in-app
/// DeepSeek Harness agent (`AppServices`) and the pure MCP server (`PhoneMCPService`).
///
/// Protocol & Guardrails:
/// 1. Locks a transaction generation (`KeyboardSender.generation`) and re-validates both the caller
///    context and `KeyboardSender.enabled` before every gesture, `prepare()`, and `commit()`.
/// 2. Verifies target foreground App (`bundleID`, `pid`, `!isSelfApp`) before handshake and re-verifies
///    it after auto-switching, after optional `clearFirst`, and before `commit()`.
/// 3. Enforces a single monotonic 9-second deadline across all automatic switching steps (Strategy 1:
///    Globe value-matched 1-tap; Strategy 2: 1 long-press on Globe + 1 tap on unique verified
///    switcher menu item) with a dedicated cold-launch ack window after switching.
/// 4. Post-clear requires a fresh `.ready` ack whose `timestamp > clearCompletedAt` with the exact
///    same `documentID`; post-commit requires `.sent` matching both `requestID` and `documentID`.
/// 5. Never falls back to pasteboard/HID when TapSeek Keyboard mode is enabled, and never resends
///    if `.sent` confirmation times out.
enum KeyboardInputCoordinator {
  private static let fullAccessMissingMessage =
    "TapSeek Keyboard 尚未开启「允许完全访问」或未能写入本地回执。请前往系统「设置 → 通用 → 键盘 → 键盘 → TapSeek Keyboard」开启「允许完全访问」后重试（未改用粘贴）。"

  private struct TargetApp: Equatable, Sendable {
    let bundleID: String
    let pid: Int?
  }

  static func inputText(
    _ text: String,
    clearFirst: Bool,
    backend: any ScreenAutomationBackend,
    validateContext: @escaping @Sendable () async throws -> Void
  ) async throws -> String {
    let txGeneration = try await MainActor.run { () throws -> UInt64 in
      guard KeyboardSender.enabled else {
        throw DeviceIssue("TapSeek 键盘输入已关闭，已中止。")
      }
      guard KeyboardSender.isAvailable else {
        throw DeviceIssue("未取得 TapSeek 键盘共享容器，请检查 App Groups 签名（未改用粘贴）。")
      }
      return KeyboardSender.generation
    }

    let checkActive: @Sendable () async throws -> Void = {
      try await validateContext()
      try await MainActor.run {
        guard KeyboardSender.enabled, KeyboardSender.generation == txGeneration else {
          throw DeviceIssue("TapSeek 键盘输入已关闭或取消，已中止。")
        }
      }
    }

    try await checkActive()

    let (targetApp, didAutoSwitch) = try await ensureKeyboardAliveAndLockTarget(
      backend: backend,
      checkActive: checkActive
    )

    try await checkActive()
    try await verifyForegroundApp(targetApp, backend: backend, checkActive: checkActive)

    let request = try await MainActor.run { () throws -> KeyboardTransfer in
      try KeyboardSender.prepare(expectedGeneration: txGeneration, requireEnabled: true)
    }
    let cleanup: @Sendable () async -> Void = {
      await MainActor.run { KeyboardSender.clear(request) }
    }

    do {
      let readyAck = try await waitForAck(
        timeoutMs: 1600,
        requestID: request.id,
        checkActive: checkActive
      ) { ack in
        ack.phase == .ready && ack.requestID == request.id && ack.hasFullAccess && ack.isFreshAlive
      }
      guard let readyAck else {
        throw DeviceIssue("未收到 TapSeek 键盘就绪回执。请确认输入框仍处于聚焦状态且已开启「允许完全访问」（未改用粘贴）。")
      }
      let boundDocumentID = readyAck.documentID

      if clearFirst {
        try await checkActive()
        try await backend.clearFocusedText()
        let clearCompletedAt = Date()
        // Require a fresh `.ready` ack generated strictly AFTER `clearFocusedText()` completed
        // with the exact same `documentID` (rejects stale pre-clear heartbeats).
        let postClearReady = try await waitForAck(
          timeoutMs: 900,
          requestID: request.id,
          checkActive: checkActive
        ) { ack in
          ack.phase == .ready
            && ack.requestID == request.id
            && ack.documentID == boundDocumentID
            && ack.hasFullAccess
            && ack.timestamp > clearCompletedAt
        }
        guard postClearReady != nil else {
          throw DeviceIssue("清空输入框后未收到新的键盘就绪回执（焦点或键盘状态可能已变化），已停止输入以防误写（未改用粘贴）。")
        }
      }

      try await verifyForegroundApp(targetApp, backend: backend, checkActive: checkActive)
      try await checkActive()

      try await MainActor.run {
        try KeyboardSender.commit(
          text, for: request, expectedGeneration: txGeneration, requireEnabled: true)
      }

      let sentAck = try await waitForAck(
        timeoutMs: 2000,
        requestID: request.id,
        checkActive: checkActive
      ) { ack in
        ack.phase == .sent
          && ack.requestID == request.id
          && ack.documentID == boundDocumentID
          && ack.hasFullAccess
      }
      guard sentAck != nil else {
        await cleanup()
        throw DeviceIssue("键盘输入结果未确认。请先核对当前输入框内容，不要重复输入或粘贴。")
      }

      await cleanup()
      if didAutoSwitch {
        return "已自动切换至 TapSeek 键盘并输入 \(text.count) 个字符。若目标页面已确认且需要发送/搜索提交，可紧接着调用 pressKey(\"enter\") 或点击键盘上的发送/回车按钮；本地搜索联想等无需提交的场景请先查看界面。"
      }
      return "TapSeek 键盘已输入 \(text.count) 个字符。若目标页面已确认且需要发送/搜索提交，可紧接着调用 pressKey(\"enter\") 或点击键盘上的发送/回车按钮；本地搜索联想等无需提交的场景请先查看界面。"
    } catch {
      await cleanup()
      throw error
    }
  }

  /// Sends a Return (`\n`) key through TapSeek Keyboard when it is already visible on screen,
  /// invoking the host field's software-keyboard Return action (e.g. WeChat "发送", Safari "搜索").
  static func pressReturn(
    backend: any ScreenAutomationBackend,
    validateContext: @escaping @Sendable () async throws -> Void
  ) async throws -> String {
    let txGeneration = try await MainActor.run { () throws -> UInt64 in
      guard KeyboardSender.enabled, KeyboardSender.isAvailable, KeyboardSender.isKeyboardAlive() else {
        throw DeviceIssue("TapSeek 键盘当前未处于活跃状态，无法发送软键盘回车。")
      }
      return KeyboardSender.generation
    }

    let checkActive: @Sendable () async throws -> Void = {
      try await validateContext()
      try await MainActor.run {
        guard KeyboardSender.enabled, KeyboardSender.generation == txGeneration else {
          throw DeviceIssue("TapSeek 键盘输入已关闭或取消，已中止。")
        }
      }
    }

    try await checkActive()
    let initialSnap = try await backend.axTree(
      maxElements: 20, showVisuals: false, legacyFallback: false)
    try await checkActive()
    let targetApp = try extractTargetApp(from: initialSnap)

    let request = try await MainActor.run { () throws -> KeyboardTransfer in
      try KeyboardSender.prepare(expectedGeneration: txGeneration, requireEnabled: true)
    }
    let cleanup: @Sendable () async -> Void = {
      await MainActor.run { KeyboardSender.clear(request) }
    }

    do {
      let readyAck = try await waitForAck(
        timeoutMs: 1400,
        requestID: request.id,
        checkActive: checkActive
      ) { ack in
        ack.phase == .ready && ack.requestID == request.id && ack.hasFullAccess && ack.isFreshAlive
      }
      guard let readyAck else {
        throw DeviceIssue("未收到 TapSeek 键盘就绪回执，未发送回车。")
      }
      let boundDocumentID = readyAck.documentID

      try await verifyForegroundApp(targetApp, backend: backend, checkActive: checkActive)
      try await checkActive()

      try await MainActor.run {
        try KeyboardSender.commit(
          "\n", for: request, expectedGeneration: txGeneration, requireEnabled: true)
      }

      let sentAck = try await waitForAck(
        timeoutMs: 2000,
        requestID: request.id,
        checkActive: checkActive
      ) { ack in
        ack.phase == .sent
          && ack.requestID == request.id
          && ack.documentID == boundDocumentID
          && ack.hasFullAccess
      }
      guard sentAck != nil else {
        await cleanup()
        throw DeviceIssue("TapSeek 键盘回车结果未确认。请先检查页面是否已经提交，勿重复提交。")
      }

      await cleanup()
      return "已通过 TapSeek 键盘发送回车。请检查页面是否已经提交，勿重复提交。"
    } catch {
      await cleanup()
      throw error
    }
  }

  private static func extractTargetApp(from snapshot: AXTreeSnapshot) throws -> TargetApp {
    guard !snapshot.isSelfApp else {
      throw DeviceIssue("当前前台为 TapSeek 自身，请先切回目标 App 并聚焦输入框（未改用粘贴）。")
    }
    guard let bundle = snapshot.app_bundle_id?.trimmingCharacters(in: .whitespacesAndNewlines),
      !bundle.isEmpty
    else {
      throw DeviceIssue("未能确认当前前台 App，已停止键盘输入（未改用粘贴）。")
    }
    return TargetApp(bundleID: bundle, pid: snapshot.app_pid)
  }

  private static func verifyForegroundApp(
    _ expected: TargetApp,
    backend: any ScreenAutomationBackend,
    checkActive: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await checkActive()
    let snap = try await backend.axTree(maxElements: 20, showVisuals: false, legacyFallback: false)
    try await checkActive()
    let actual = try extractTargetApp(from: snap)
    guard actual.bundleID == expected.bundleID else {
      throw DeviceIssue("操作期间前台 App 已切换（\(expected.bundleID) → \(actual.bundleID)），已中止输入以防误写（未改用粘贴）。")
    }
    if let expPID = expected.pid, expPID > 0, let actPID = actual.pid, actPID > 0,
      actPID != expPID
    {
      throw DeviceIssue("操作期间前台进程已变化，已中止输入以防误写（未改用粘贴）。")
    }
  }

  /// Ensures TapSeek Keyboard is alive within a bounded 9-second monotonic deadline and locks
  /// the foreground target App identity.
  private static func ensureKeyboardAliveAndLockTarget(
    backend: any ScreenAutomationBackend,
    checkActive: @escaping @Sendable () async throws -> Void
  ) async throws -> (target: TargetApp, didAutoSwitch: Bool) {
    let switchDeadline = ContinuousClock.now.advanced(by: .seconds(9))

    // Fast path: keyboard already alive -> 0 switch gestures, still verify target app identity.
    if try await pollAlive(until: min(switchDeadline, ContinuousClock.now.advanced(by: .milliseconds(320))), checkActive: checkActive) != nil {
      try await checkActive()
      let snap = try await backend.axTree(maxElements: 20, showVisuals: false, legacyFallback: false)
      let target = try extractTargetApp(from: snap)
      return (target, false)
    }

    try enforceDeadline(switchDeadline)
    try await checkActive()
    let initialSnap = try await backend.axTree(
      maxElements: 180, showVisuals: false, legacyFallback: false)
    try await checkActive()
    try enforceDeadline(switchDeadline)

    let target = try extractTargetApp(from: initialSnap)
    let plan = KeyboardSwitcherResolver.resolveGlobePlan(from: initialSnap)

    switch plan {
    case .unavailable(let reason):
      throw DeviceIssue("\(reason)（未改用粘贴）")

    case .tapDirectly(let point, _):
      // Strategy 1: Globe value already targets TapSeek Keyboard -> single tap.
      try enforceDeadline(switchDeadline)
      try await checkActive()
      try await backend.tap(x: point.u16X, y: point.u16Y)
      let tapPollEnd = min(switchDeadline, ContinuousClock.now.advanced(by: .milliseconds(1600)))
      if try await pollAlive(until: tapPollEnd, checkActive: checkActive) != nil {
        return (target, true)
      }
      // Re-inspect post-tap snapshot within remaining budget.
      try enforceDeadline(switchDeadline)
      try await checkActive()
      let postTapSnap = try await backend.axTree(
        maxElements: 180, showVisuals: false, legacyFallback: false)
      try await checkActive()
      let postTarget = try extractTargetApp(from: postTapSnap)
      guard postTarget.bundleID == target.bundleID else {
        throw DeviceIssue("切换键盘期间前台 App 发生变化，已中止（未改用粘贴）。")
      }
      let postRemote = KeyboardSwitcherResolver.isRemoteCustomKeyboardVisible(in: postTapSnap)
      let postSystem = KeyboardSwitcherResolver.isSystemKeyboardVisible(in: postTapSnap)
      // If a custom keyboard extension (`RemoteViewBridge`) is already visibly mounted, give it a
      // brief cold-launch grace poll before concluding it did not become alive.
      if postRemote && !postSystem {
        let graceEnd = min(switchDeadline, ContinuousClock.now.advanced(by: .milliseconds(1200)))
        if try await pollAlive(until: graceEnd, checkActive: checkActive) != nil {
          return (target, true)
        }
      }
      let postPlan = KeyboardSwitcherResolver.resolveGlobePlan(from: postTapSnap)
      switch postPlan {
      case .tapDirectly(let retryPoint, _), .longPressForMenu(let retryPoint, _):
        // Strategy 1 did not yield a TapSeek alive ack (e.g. tap landed on English/Pinyin system
        // keyboard or another third-party keyboard). Try Strategy 2 at most once if budget allows.
        guard ContinuousClock.now.advanced(by: .milliseconds(2500)) < switchDeadline else {
          throw await diagnoseSwitchFailure(snapshot: postTapSnap)
        }
        try await switchViaLongPressMenu(
          globePoint: retryPoint,
          target: target,
          deadline: switchDeadline,
          backend: backend,
          checkActive: checkActive
        )
        return (target, true)
      case .unavailable:
        if postRemote && !postSystem {
          throw await diagnoseSwitchFailure(snapshot: postTapSnap)
        }
        throw DeviceIssue("点击切换键盘后键盘已收起或未能定位地球键，请确认目标输入框仍处于聚焦状态后重试（未改用粘贴）。")
      }

    case .longPressForMenu(let point, _):
      // Strategy 2: Single long-press on Globe -> unique verified switcher menu row tap.
      try await switchViaLongPressMenu(
        globePoint: point,
        target: target,
        deadline: switchDeadline,
        backend: backend,
        checkActive: checkActive
      )
      return (target, true)
    }
  }

  private static func enforceDeadline(_ deadline: ContinuousClock.Instant) throws {
    guard ContinuousClock.now < deadline else {
      throw DeviceIssue("自动切换键盘超时（超过 9 秒预算），已停止（未改用粘贴）。")
    }
  }

  private static func switchViaLongPressMenu(
    globePoint: KeyboardSwitcherResolver.NormalizedPoint,
    target: TargetApp,
    deadline: ContinuousClock.Instant,
    backend: any ScreenAutomationBackend,
    checkActive: @escaping @Sendable () async throws -> Void
  ) async throws {
    try enforceDeadline(deadline)
    try await checkActive()
    try await backend.longPress(x: globePoint.u16X, y: globePoint.u16Y, durationMs: 650)
    try await Task.sleep(for: .milliseconds(450))
    try enforceDeadline(deadline)
    try await checkActive()

    let menuSnap = try await backend.axTree(
      maxElements: 180, showVisuals: false, legacyFallback: false)
    try enforceDeadline(deadline)
    try await checkActive()

    switch KeyboardSwitcherResolver.resolveMenuItem(
      from: menuSnap, expectedBundleID: target.bundleID, expectedPID: target.pid
    ) {
    case .unavailable(let reason):
      throw DeviceIssue("\(reason)（未改用粘贴）")
    case .tapMenuItem(let menuPoint, _):
      try enforceDeadline(deadline)
      try await checkActive()
      try await backend.tap(x: menuPoint.u16X, y: menuPoint.u16Y)
      // Give cold-booting IUAKeyboard.appex a generous 3.0s window after tapping the menu item.
      let menuPollEnd = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(3000)))
      if try await pollAlive(until: menuPollEnd, checkActive: checkActive) != nil {
        return
      }
      let postMenuSnap = try? await backend.axTree(
        maxElements: 120, showVisuals: false, legacyFallback: false)
      if KeyboardAck.read()?.isFreshAlive == true {
        return
      }
      throw await diagnoseSwitchFailure(snapshot: postMenuSnap)
    }
  }

  private static func diagnoseSwitchFailure(snapshot: AXTreeSnapshot?) async -> DeviceIssue {
    if let ack = KeyboardAck.read() {
      let age = -ack.timestamp.timeIntervalSinceNow
      if !ack.hasFullAccess && age >= -1.0 && age <= 3.0 {
        return DeviceIssue(fullAccessMissingMessage)
      }
    }
    let previouslyVerified = await MainActor.run { KeyboardTransfer.isFullAccessVerified() }
    if let snapshot {
      let isRemote = KeyboardSwitcherResolver.isRemoteCustomKeyboardVisible(in: snapshot)
      let isSystem = KeyboardSwitcherResolver.isSystemKeyboardVisible(in: snapshot)
      if isSystem && !isRemote {
        return DeviceIssue(
          "尝试切换至 TapSeek Keyboard 后当前仍停留在系统键盘（若刚覆盖重装 App，iOS 首次拉起自定义键盘可能回退到系统键盘）。请重试一次，或在任意输入框手动切换一次 TapSeek Keyboard 后再试（未改用粘贴）。"
        )
      }
      if isRemote {
        if previouslyVerified {
          return DeviceIssue(
            "已切出自定义键盘界面，但未在 3 秒内收到 TapSeek Keyboard 本地回执（可能刚重装 App 首次冷启动较慢，或系统重置了「允许完全访问」/ 共享容器权限）。请重试一次；若仍失败请前往系统「设置 → 通用 → 键盘 → 键盘 → TapSeek Keyboard」重新确认「允许完全访问」（未改用粘贴）。"
          )
        }
        return DeviceIssue(fullAccessMissingMessage)
      }
      return DeviceIssue(
        "切换至 TapSeek Keyboard 后未收到就绪回执（键盘可能已收起或焦点已变化），请确认输入框仍处于聚焦状态后重试（未改用粘贴）。"
      )
    }
    if previouslyVerified {
      return DeviceIssue(
        "未能确认 TapSeek Keyboard 就绪回执（可能是扩展冷启动超时或未能成功切出键盘）。请重试一次；若仍失败请检查系统「设置 → 通用 → 键盘 → 键盘 → TapSeek Keyboard」的「允许完全访问」（未改用粘贴）。"
      )
    }
    return DeviceIssue(fullAccessMissingMessage)
  }

  private static func pollAlive(
    until deadline: ContinuousClock.Instant,
    checkActive: @escaping @Sendable () async throws -> Void
  ) async throws -> KeyboardAck? {
    while true {
      try await checkActive()
      if let ack = KeyboardAck.read() {
        let age = -ack.timestamp.timeIntervalSinceNow
        if !ack.hasFullAccess && age >= -1.0 && age <= 3.0 {
          throw DeviceIssue(fullAccessMissingMessage)
        }
        if ack.isFreshAlive {
          return ack
        }
      }
      if ContinuousClock.now >= deadline { return nil }
      try await Task.sleep(for: .milliseconds(80))
    }
  }

  private static func waitForAck(
    timeoutMs: Int,
    requestID: UUID,
    checkActive: @escaping @Sendable () async throws -> Void,
    predicate: (KeyboardAck) -> Bool
  ) async throws -> KeyboardAck? {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))
    while true {
      try await checkActive()
      let stillPending = await MainActor.run {
        KeyboardSender.pending?.id == requestID && (KeyboardSender.pending?.isCurrent ?? false)
      }
      guard stillPending else { return nil }
      if let ack = KeyboardAck.read() {
        let age = -ack.timestamp.timeIntervalSinceNow
        if !ack.hasFullAccess && age >= -1.0 && age <= 3.0 {
          throw DeviceIssue(fullAccessMissingMessage)
        }
        if predicate(ack) {
          return ack
        }
      }
      if ContinuousClock.now >= deadline { return nil }
      try await Task.sleep(for: .milliseconds(80))
    }
  }
}
