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
/// 3. Enforces a single monotonic 5-second deadline across all automatic switching steps (Strategy 1:
///    Globe value-matched 1-tap; Strategy 2: 1 long-press on Globe + 1 tap on unique verified
///    switcher menu item).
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
        return "已自动切换至 TapSeek 键盘并发送 \(text.count) 个字符。提交前请核对输入框内容。"
      }
      return "TapSeek 键盘已发送 \(text.count) 个字符。提交前请核对输入框内容。"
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

  /// Ensures TapSeek Keyboard is alive within a strict 5-second monotonic deadline and locks
  /// the foreground target App identity.
  private static func ensureKeyboardAliveAndLockTarget(
    backend: any ScreenAutomationBackend,
    checkActive: @escaping @Sendable () async throws -> Void
  ) async throws -> (target: TargetApp, didAutoSwitch: Bool) {
    let switchDeadline = ContinuousClock.now.advanced(by: .seconds(5))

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
      maxElements: 120, showVisuals: false, legacyFallback: false)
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
        maxElements: 120, showVisuals: false, legacyFallback: false)
      try await checkActive()
      let postTarget = try extractTargetApp(from: postTapSnap)
      guard postTarget.bundleID == target.bundleID else {
        throw DeviceIssue("切换键盘期间前台 App 发生变化，已中止（未改用粘贴）。")
      }
      let postPlan = KeyboardSwitcherResolver.resolveGlobePlan(from: postTapSnap)
      switch postPlan {
      case .longPressForMenu:
        throw DeviceIssue(fullAccessMissingMessage)
      case .tapDirectly(let retryPoint, _):
        // Tap did not switch keyboards; try Strategy 2 once only if >= 1.5s remains in budget.
        guard ContinuousClock.now.advanced(by: .milliseconds(1500)) < switchDeadline else {
          throw DeviceIssue("自动切换键盘超时（超过 5 秒预算），已停止（未改用粘贴）。")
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
        throw DeviceIssue(fullAccessMissingMessage)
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
      throw DeviceIssue("自动切换键盘超时（超过 5 秒预算），已停止（未改用粘贴）。")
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
      maxElements: 120, showVisuals: false, legacyFallback: false)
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
      let menuPollEnd = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(2000)))
      if try await pollAlive(until: menuPollEnd, checkActive: checkActive) != nil {
        return
      }
      throw DeviceIssue(fullAccessMissingMessage)
    }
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
