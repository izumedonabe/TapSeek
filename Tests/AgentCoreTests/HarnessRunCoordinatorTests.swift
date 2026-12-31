import AgentCore
import Foundation
import XCTest

final class HarnessRunCoordinatorTests: XCTestCase {
  func testIdleSubmitAndInboxSplicedDedupsInitialUserMessage() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    let res = coord.submitMessage(
      text: "你好",
      displayText: "你好",
      imageCount: 0,
      hasKey: true,
      runtimeReady: true,
      thinkingEnabled: true,
      turns: &turns
    )
    XCTAssertTrue(res.accepted)
    XCTAssertEqual(coord.phase, .thinking)
    XCTAssertEqual(turns.count, 2)
    XCTAssertEqual(turns[0].role, .user)
    XCTAssertEqual(turns[1].role, .assistant)
    XCTAssertEqual(turns[1].status, .streaming)

    coord.handleInboxSpliced(
      sessionId: "s1",
      target: "next-turn",
      start: 0,
      inserted: [HarnessInboxEntry(id: "m1", text: "你好", sourceKind: "user")],
      removedCount: 0,
      outcome: nil
    )
    coord.handleUserMessageCommitted(
      sessionId: "s1",
      messageId: "m1",
      text: "你好",
      sourceKind: "user",
      seq: 3,
      turns: &turns
    )
    // Must not duplicate the optimistically rendered initial user bubble.
    XCTAssertEqual(turns.count, 2)
    XCTAssertEqual(turns.filter { $0.role == .user }.count, 1)

    _ = coord.handleTextDelta(sessionId: "s1", delta: "收到！", reasoningElapsedMs: nil, turns: &turns)
    coord.handleTurnEnded(
      sessionId: "s1", kind: "completed", endSeq: 5, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)
    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: true, turns: &turns)

    XCTAssertEqual(coord.phase, .idle)
    XCTAssertEqual(idleActions, [.cancelWatchdog])
    XCTAssertEqual(turns[1].status, .completed)
    XCTAssertEqual(turns[1].text, "收到！")
  }

  func testMidRunSteerSplitsTimelineAndRendersReplyBelowSteer() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "第一步", displayText: "第一步", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-turn", start: 0,
      inserted: [HarnessInboxEntry(id: "m1", text: "第一步", sourceKind: "user")],
      removedCount: 0, outcome: nil)
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "m1", text: "第一步", sourceKind: "user", seq: 2, turns: &turns)
    _ = coord.handleTextDelta(sessionId: "s1", delta: "正在查第一步…", reasoningElapsedMs: nil, turns: &turns)

    // User sends steer mid-run!
    let steerRes = coord.submitMessage(
      text: "改成第二步", displayText: "改成第二步", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(steerRes.accepted)
    XCTAssertEqual(coord.pendingMessages.count, 1)
    XCTAssertEqual(coord.pendingMessages[0].mode, .steer)
    // Timeline must NOT prematurely pollute bottom before upstream commits it.
    XCTAssertEqual(turns.count, 2)

    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0,
      inserted: [HarnessInboxEntry(id: "m2", text: "改成第二步", sourceKind: "user")],
      removedCount: 0, outcome: nil)
    XCTAssertEqual(coord.pendingMessages[0].dshMessageId, "m2")

    // Upstream starts Step 2, claims & commits m2, then streams Step 2 reply.
    coord.handleStepStarted(sessionId: "s1", step: 2, thinkingEnabled: false, turns: &turns)
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "m2", text: "改成第二步", sourceKind: "user", seq: 8, turns: &turns)

    XCTAssertTrue(coord.pendingMessages.isEmpty)
    XCTAssertEqual(turns.count, 3)
    XCTAssertEqual(turns[1].status, .completed)
    XCTAssertEqual(turns[1].text, "正在查第一步…")
    XCTAssertEqual(turns[2].role, .user)
    XCTAssertTrue(turns[2].isSteer)
    XCTAssertEqual(turns[2].text, "改成第二步")

    // Reply streams into a brand new Assistant bubble BELOW the steer message!
    _ = coord.handleTextDelta(sessionId: "s1", delta: "好的，已改为第二步。", reasoningElapsedMs: nil, turns: &turns)
    coord.handleTurnEnded(
      sessionId: "s1", kind: "completed", endSeq: 12, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)
    _ = coord.handleStatusChanged(sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)

    XCTAssertEqual(turns.count, 4)
    XCTAssertEqual(turns[3].role, .assistant)
    XCTAssertEqual(turns[3].status, .completed)
    XCTAssertEqual(turns[3].text, "好的，已改为第二步。")
  }

  func testRapidFireMultipleSteersProduceZeroEmptyAssistants() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "初始", displayText: "初始", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-turn", start: 0,
      inserted: [HarnessInboxEntry(id: "m0", text: "初始", sourceKind: "user")],
      removedCount: 0, outcome: nil)
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "m0", text: "初始", sourceKind: "user", seq: 1, turns: &turns)
    _ = coord.handleTextDelta(sessionId: "s1", delta: "第一段", reasoningElapsedMs: nil, turns: &turns)

    for i in 1...3 {
      let msg = "补充 \(i)"
      let r = coord.submitMessage(
        text: msg, displayText: msg, imageCount: 0,
        hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
      XCTAssertTrue(r.accepted)
      coord.handleInboxSpliced(
        sessionId: "s1", target: "next-step", start: i - 1,
        inserted: [HarnessInboxEntry(id: "ms\(i)", text: msg, sourceKind: "user")],
        removedCount: 0, outcome: nil)
    }
    XCTAssertEqual(coord.pendingMessages.count, 3)

    // Upstream commits all 3 back-to-back in Step 2.
    coord.handleStepStarted(sessionId: "s1", step: 2, thinkingEnabled: false, turns: &turns)
    for i in 1...3 {
      coord.handleUserMessageCommitted(
        sessionId: "s1", messageId: "ms\(i)", text: "补充 \(i)", sourceKind: "user", seq: 10 + i, turns: &turns)
    }
    _ = coord.handleTextDelta(sessionId: "s1", delta: "三条补充都已收到", reasoningElapsedMs: nil, turns: &turns)
    coord.handleTurnEnded(
      sessionId: "s1", kind: "completed", endSeq: 20, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)
    _ = coord.handleStatusChanged(sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)

    // Exact expected sequence: User(初始), Assistant(第一段), User(补充1), User(补充2), User(补充3), Assistant(三条补充都已收到)
    XCTAssertEqual(turns.map(\.role), [.user, .assistant, .user, .user, .user, .assistant])
    XCTAssertTrue(turns.filter { $0.role == .assistant }.allSatisfy { !$0.text.isEmpty })
    XCTAssertEqual(turns.last?.text, "三条补充都已收到")
  }

  func testUpstreamClaimOrderSteerBeforeFollowupMatchesByIdWithoutDuplication() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    // Rapid send M1 (followup) then M2 (steer) before Step 1 opens.
    _ = coord.submitMessage(
      text: "主任务", displayText: "主任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.submitMessage(
      text: "紧跟插话", displayText: "紧跟插话", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)

    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-turn", start: 0,
      inserted: [HarnessInboxEntry(id: "id-followup", text: "主任务", sourceKind: "user")],
      removedCount: 0, outcome: nil)
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0,
      inserted: [HarnessInboxEntry(id: "id-steer", text: "紧跟插话", sourceKind: "user")],
      removedCount: 0, outcome: nil)

    // Upstream `inbox.claim('next-turn')` emits `next-step` (steer) BEFORE `next-turn` (followup)!
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "id-steer", text: "紧跟插话", sourceKind: "user", seq: 4, turns: &turns)
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "id-followup", text: "主任务", sourceKind: "user", seq: 5, turns: &turns)

    _ = coord.handleTextDelta(sessionId: "s1", delta: "一起处理完毕", reasoningElapsedMs: nil, turns: &turns)
    coord.handleTurnEnded(
      sessionId: "s1", kind: "completed", endSeq: 6, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)

    // Zero duplicate M1, zero empty Assistant between M1 and M2!
    XCTAssertEqual(turns.map(\.role), [.user, .user, .assistant])
    XCTAssertEqual(turns[0].text, "主任务")
    XCTAssertEqual(turns[1].text, "紧跟插话")
    XCTAssertTrue(turns[1].isSteer)
    XCTAssertEqual(turns[2].text, "一起处理完毕")
  }

  func testMidRunImageMessageQueuesAndDispatchesOnlyOnTrueIdle() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "先跑一轮", displayText: "先跑一轮", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    let imgRes = coord.submitMessage(
      text: "看图", displayText: "看图\n\n[附带 1 张图片]", imageCount: 1,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)

    XCTAssertTrue(imgRes.accepted)
    XCTAssertEqual(coord.pendingMessages.count, 1)
    XCTAssertEqual(coord.pendingMessages[0].mode, .queuedFollowup)
    // Must NOT call steer for image-bearing messages.
    XCTAssertFalse(imgRes.actions.contains {
      if case .dispatchSteer = $0 { return true }
      return false
    })

    // turnEnded alone must NOT drain local queue yet.
    coord.handleTurnEnded(
      sessionId: "s1", kind: "completed", endSeq: 4, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)
    XCTAssertEqual(coord.pendingMessages.count, 1)

    // True idle drains local queue and dispatches followup!
    let actions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(coord.pendingMessages.isEmpty)
    XCTAssertTrue(coord.isRunning)
    XCTAssertTrue(actions.contains {
      if case .dispatchFollowup(_, let text) = $0 { return text == "看图" }
      return false
    })
  }

  func testAwaitingConfirmationQueuesAndInterruptAndSendWorks() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "写提醒", displayText: "写提醒", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    coord.handleConfirmationRequested(sessionId: "s1", kind: .toolApproval)
    XCTAssertEqual(coord.phase, .awaitingConfirmation(.toolApproval))

    // Sending during confirmation queues locally instead of deadlocking in steer inbox.
    let qRes = coord.submitMessage(
      text: "算了改查天气", displayText: "算了改查天气", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(qRes.accepted)
    XCTAssertEqual(coord.pendingMessages.first?.mode, .queuedFollowup)

    // User taps "Interrupt and Send".
    let intActions = coord.interruptAndSendPending(thinkingEnabled: false, turns: &turns)
    XCTAssertEqual(coord.phase, .cancelling)
    XCTAssertEqual(coord.pendingMessages.first?.mode, .afterCancel)
    XCTAssertEqual(intActions, [.cancelUpstreamRun(startWatchdog: true)])

    // Upstream finishes aborting -> true idle drains `.afterCancel` cleanly!
    coord.handleTurnEnded(
      sessionId: "s1", kind: "aborted", endSeq: 5, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)
    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(coord.pendingMessages.isEmpty)
    XCTAssertEqual(coord.phase, .streaming)
    XCTAssertTrue(idleActions.contains {
      if case .dispatchFollowup(_, let text) = $0 { return text == "算了改查天气" }
      return false
    })
  }

  func testInFlightSteerClaimedBeforeInterruptCancelDoesNotDuplicate() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "第一轮", displayText: "第一轮", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.submitMessage(
      text: "中途插话", displayText: "中途插话", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0,
      inserted: [HarnessInboxEntry(id: "m-steer", text: "中途插话", sourceKind: "user")],
      removedCount: 0, outcome: nil)

    // User taps Interrupt & Send right as upstream already claimed m-steer.
    _ = coord.interruptAndSendPending(thinkingEnabled: false, turns: &turns)
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "m-steer", text: "中途插话", sourceKind: "user", seq: 9, turns: &turns)
    XCTAssertTrue(coord.pendingMessages.isEmpty)

    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    // Must NOT dispatch a duplicate followup!
    XCTAssertFalse(idleActions.contains {
      if case .dispatchFollowup = $0 { return true }
      return false
    })
  }

  func testRegularCancelSettlesUncommittedSteersToDraftRecovery() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "长任务", displayText: "长任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.submitMessage(
      text: "别忘了顺便发邮件", displayText: "别忘了顺便发邮件", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0,
      inserted: [HarnessInboxEntry(id: "m-steer", text: "别忘了顺便发邮件", sourceKind: "user")],
      removedCount: 0, outcome: nil)

    let cancelActions = coord.requestCancel()
    XCTAssertEqual(coord.phase, .cancelling)
    XCTAssertEqual(cancelActions, [.cancelUpstreamRun(startWatchdog: true)])

    // Upstream clears inbox with outcome=canceled, then ends aborted + idle.
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0, inserted: [], removedCount: 1, outcome: "canceled")
    coord.handleTurnEnded(
      sessionId: "s1", kind: "aborted", endSeq: 7, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)
    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)

    XCTAssertEqual(coord.phase, .idle)
    XCTAssertTrue(idleActions.contains {
      if case .restoreDraft(_, let text, _) = $0 { return text == "别忘了顺便发邮件" }
      return false
    })
  }

  func testInterruptBeforeInboxSplicedStillBindsLateIdAndPreventsDuplicateSend() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "第一轮", displayText: "第一轮", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    // User sends steer, then IMMEDIATELY taps "Interrupt and Send" BEFORE `agent/inbox/spliced` arrives!
    _ = coord.submitMessage(
      text: "极速插话", displayText: "极速插话", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(coord.pendingMessages[0].dispatchedAsSteer)

    _ = coord.interruptAndSendPending(thinkingEnabled: false, turns: &turns)
    XCTAssertEqual(coord.pendingMessages[0].mode, .afterCancel)
    XCTAssertTrue(coord.pendingMessages[0].dispatchedAsSteer)

    // Late `agent/inbox/spliced` arrives after `.afterCancel` transition -> must STILL bind ID!
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0,
      inserted: [HarnessInboxEntry(id: "late-steer-id", text: "极速插话", sourceKind: "user")],
      removedCount: 0, outcome: nil)
    XCTAssertEqual(coord.pendingMessages[0].dshMessageId, "late-steer-id")

    // Upstream happened to claim & commit it before cancel took effect -> must reconcile by ID!
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "late-steer-id", text: "极速插话", sourceKind: "user", seq: 6, turns: &turns)
    XCTAssertTrue(coord.pendingMessages.isEmpty)

    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    // Must NOT send a duplicate followup on idle!
    XCTAssertFalse(idleActions.contains {
      if case .dispatchFollowup = $0 { return true }
      return false
    })
  }

  func testErrorKeepsPhaseBusyAndPreservesUncommittedSteerAndWatchdogUntilIdle() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "执行任务", displayText: "执行任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.submitMessage(
      text: "未提交的插话", displayText: "未提交的插话", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    let imgPendingRes = coord.submitMessage(
      text: "", displayText: "[附带 1 张图片]", imageCount: 1,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(imgPendingRes.accepted)
    let imgPendingId = coord.pendingMessages.last!.id

    // `agent/error` fires while upstream is still tearing down -> MUST stay busy & NOT cancel watchdog!
    let errActions = coord.handleError(sessionId: "s1", message: "Upstream 502", turns: &turns)
    XCTAssertTrue(errActions.isEmpty)
    XCTAssertTrue(coord.isRunning, "Coordinator must stay busy between agent/error and true status:idle")

    coord.handleTurnEnded(
      sessionId: "s1", kind: "error", endSeq: 5, errorMessage: "Upstream 502", reasoningElapsedMs: nil, turns: &turns)
    XCTAssertEqual(turns.filter { $0.role == .assistant }.count, 1)

    // True idle arrives -> settles to `.failed`, cancels watchdog, and recovers BOTH steer text & image ID!
    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    XCTAssertEqual(coord.phase, .failed(message: "Upstream 502"))
    XCTAssertTrue(idleActions.contains(.cancelWatchdog))
    let restored = idleActions.compactMap { action -> ([UUID], String)? in
      if case .restoreDraft(let ids, let text, _) = action { return (ids, text) }
      return nil
    }.first
    XCTAssertNotNil(restored)
    XCTAssertEqual(restored?.1, "未提交的插话")
    XCTAssertTrue(restored?.0.contains(imgPendingId) == true, "Image-only pending ID must be restored too")
  }

  func testCancelWithSteerThenNewAfterCancelPreservesEarlierDraftToo() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "旧任务", displayText: "旧任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.submitMessage(
      text: "早先的插话", displayText: "早先的插话", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.requestCancel(preservePendingForAfterCancel: false)

    // While cancelling, user submits a brand-new message for after cancel.
    _ = coord.submitMessage(
      text: "全新指令", displayText: "全新指令", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)

    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    // Must BOTH restore the canceled earlier steer to draft AND dispatch the new afterCancel turn!
    XCTAssertTrue(idleActions.contains {
      if case .restoreDraft(_, let text, _) = $0 { return text == "早先的插话" }
      return false
    })
    XCTAssertTrue(idleActions.contains {
      if case .dispatchFollowup(_, let text) = $0 { return text == "全新指令" }
      return false
    })
  }

  func testMessageDuringCancellingBuffersAndDispatchesOnlyOnTrueIdle() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "旧任务", displayText: "旧任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.requestCancel()
    XCTAssertEqual(coord.phase, .cancelling)

    // Message sent while cancelling must buffer in `.afterCancel`, NOT call `steer`.
    let res = coord.submitMessage(
      text: "新任务", displayText: "新任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(res.accepted)
    XCTAssertTrue(res.actions.isEmpty)
    XCTAssertEqual(coord.pendingMessages.first?.mode, .afterCancel)

    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(idleActions.contains {
      if case .dispatchFollowup(_, let text) = $0 { return text == "新任务" }
      return false
    })
  }

  func testCancelWatchdogTimeoutIsolatesWedgedRuntimeAndDrainsAfterReset() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "卡死任务", displayText: "卡死任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.requestCancel()
    _ = coord.submitMessage(
      text: "重启后执行", displayText: "重启后执行", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)

    let wdActions = coord.handleWatchdogTimeout(sessionId: "s1", turns: &turns)
    XCTAssertEqual(coord.phase, .idle)
    XCTAssertEqual(turns.last?.status, .aborted)
    XCTAssertTrue(wdActions.contains {
      if case .isolateWedgedRuntime = $0 { return true }
      return false
    })
    // Must NOT dispatch queued work until the fresh runtime has attached!
    XCTAssertFalse(wdActions.contains {
      if case .dispatchFollowup = $0 { return true }
      return false
    })
    XCTAssertEqual(coord.pendingMessages.count, 1)

    let drainActions = coord.drainPendingAfterRuntimeReset(thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(coord.pendingMessages.isEmpty)
    XCTAssertTrue(drainActions.contains {
      if case .dispatchFollowup(_, let text) = $0 { return text == "重启后执行" }
      return false
    })
  }

  func testErrorRecoveryAndRejectionPreserveUserInputAndIgnoreStaleSessionEvents() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    // Rejection when missing API key must not mutate turns.
    let rejected = coord.submitMessage(
      text: "未配密钥", displayText: "未配密钥", imageCount: 0,
      hasKey: false, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    XCTAssertFalse(rejected.accepted)
    XCTAssertTrue(turns.isEmpty)
    XCTAssertTrue(rejected.actions.contains {
      if case .rejectSubmission = $0 { return true }
      return false
    })

    // Start real turn, queue a followup, then fail with error.
    _ = coord.submitMessage(
      text: "会失败的请求", displayText: "会失败的请求", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.submitMessage(
      text: "带图排队", displayText: "带图排队", imageCount: 1,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)

    _ = coord.handleError(sessionId: "s1", message: "HTTP 500", turns: &turns)
    // Upstream always emits `turn/end(kind: "error")` right after `agent/error`;
    // must update the existing error assistant turn in place without duplicating it!
    coord.handleTurnEnded(
      sessionId: "s1", kind: "error", endSeq: 7, errorMessage: "HTTP 500", reasoningElapsedMs: nil, turns: &turns)
    XCTAssertEqual(turns.filter { $0.role == .assistant }.count, 1)
    XCTAssertEqual(turns.last?.dshEndSeq, 7)

    let idleAfterErr = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    XCTAssertEqual(coord.phase, .failed(message: "HTTP 500"))
    // Queued followup is returned to draft rather than auto-firing into an error storm.
    XCTAssertTrue(idleAfterErr.contains {
      if case .restoreDraft(_, let text, _) = $0 { return text == "带图排队" }
      return false
    })

    // Cross-session stale event is completely ignored.
    _ = coord.handleTextDelta(sessionId: "stale-session", delta: "不应出现", reasoningElapsedMs: nil, turns: &turns)
    XCTAssertFalse(turns.contains { $0.text.contains("不应出现") })

    // User can immediately submit a fresh turn from `.failed` phase.
    let retryRes = coord.submitMessage(
      text: "重试一次", displayText: "重试一次", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    XCTAssertTrue(retryRes.accepted)
    XCTAssertEqual(coord.phase, .streaming)
  }

  func testLateCommitAfterRegularCancelRevokesDraftRecoveryAndErrorClearsStaleUpstreamInbox() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    // Case A: User sends steer, then taps regular Cancel, but upstream ALREADY committed the steer before aborting.
    _ = coord.submitMessage(
      text: "初始任务", displayText: "初始任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.submitMessage(
      text: "差点被取消的插话", displayText: "差点被取消的插话", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.requestCancel(preservePendingForAfterCancel: false)

    // Late inbox/spliced + user/message commit arrives -> MUST revoke draft recovery!
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0,
      inserted: [HarnessInboxEntry(id: "late-commit-id", text: "差点被取消的插话", sourceKind: "user")],
      removedCount: 0, outcome: nil)
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "late-commit-id", text: "差点被取消的插话", sourceKind: "user", seq: 4, turns: &turns)

    let idleAfterCancel = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    XCTAssertFalse(
      idleAfterCancel.contains {
        if case .restoreDraft = $0 { return true }
        return false
      },
      "Already-committed steer must NOT be restored to draft after cancel"
    )

    // Case B: Turn fails with error while a steer is STILL sitting inside upstream's next-step inbox.
    _ = coord.submitMessage(
      text: "会失败的任务", displayText: "会失败的任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.submitMessage(
      text: "留在上游队列的插话", displayText: "留在上游队列的插话", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0,
      inserted: [HarnessInboxEntry(id: "stale-err-steer", text: "留在上游队列的插话", sourceKind: "user")],
      removedCount: 0, outcome: nil)
    _ = coord.handleError(sessionId: "s1", message: "HTTP 503", turns: &turns)
    coord.handleTurnEnded(
      sessionId: "s1", kind: "error", endSeq: 9, errorMessage: "HTTP 503", reasoningElapsedMs: nil, turns: &turns)

    let idleAfterErr = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    // Must clear upstream inbox AND recover draft so stale steer won't replay on next turn!
    XCTAssertTrue(idleAfterErr.contains(.cancelUpstreamRun(startWatchdog: false)))
    XCTAssertTrue(idleAfterErr.contains {
      if case .restoreDraft(_, let text, _) = $0 { return text == "留在上游队列的插话" }
      return false
    })
  }

  func testLateSteerCommitDoesNotRevokeSameTextQueuedImageDraftAfterCancel() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "初始任务", displayText: "初始任务", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    // First queue an image-bearing message with text "看看这个" (NOT dispatched as steer).
    _ = coord.submitMessage(
      text: "看看这个", displayText: "看看这个\n\n[附带 1 张图片]", imageCount: 1,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    let imgPendingId = coord.pendingMessages[0].id
    XCTAssertFalse(coord.pendingMessages[0].dispatchedAsSteer)

    // Then send a plain-text steer with the exact same text "看看这个".
    _ = coord.submitMessage(
      text: "看看这个", displayText: "看看这个", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    let steerPendingId = coord.pendingMessages[1].id
    XCTAssertTrue(coord.pendingMessages[1].dispatchedAsSteer)

    _ = coord.requestCancel(preservePendingForAfterCancel: false)

    // Late inbox/spliced + commit for the text-only steer arrives -> must revoke ONLY the steer,
    // preserving the image-bearing draft ID for restoration on idle!
    coord.handleInboxSpliced(
      sessionId: "s1", target: "next-step", start: 0,
      inserted: [HarnessInboxEntry(id: "late-text-steer", text: "看看这个", sourceKind: "user")],
      removedCount: 0, outcome: nil)
    coord.handleUserMessageCommitted(
      sessionId: "s1", messageId: "late-text-steer", text: "看看这个", sourceKind: "user", seq: 7, turns: &turns)

    let idleActions = coord.handleStatusChanged(
      sessionId: "s1", running: false, thinkingEnabled: false, turns: &turns)
    let restored = idleActions.compactMap { action -> ([UUID], String)? in
      if case .restoreDraft(let ids, let text, _) = action { return (ids, text) }
      return nil
    }.first
    XCTAssertNotNil(restored)
    XCTAssertEqual(restored?.0, [imgPendingId])
    XCTAssertFalse(restored?.0.contains(steerPendingId) == true)
    XCTAssertEqual(restored?.1, "看看这个")
  }

  func testAutonomousGoalTurnCreatesFreshAssistantWithoutOverwritingPreviousTurn() {
    var coord = HarnessRunCoordinator(sessionId: "s1")
    var turns: [HarnessTurn] = []

    _ = coord.submitMessage(
      text: "开始目标", displayText: "开始目标", imageCount: 0,
      hasKey: true, runtimeReady: true, thinkingEnabled: false, turns: &turns)
    _ = coord.handleTextDelta(sessionId: "s1", delta: "第1轮结果", reasoningElapsedMs: nil, turns: &turns)
    coord.handleTurnEnded(
      sessionId: "s1", kind: "completed", endSeq: 4, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)

    // Autonomous Goal Turn 2 begins without a new user message.
    coord.handleTurnStarted(sessionId: "s1", thinkingEnabled: false)
    _ = coord.handleTextDelta(sessionId: "s1", delta: "第2轮推进", reasoningElapsedMs: nil, turns: &turns)
    coord.handleTurnEnded(
      sessionId: "s1", kind: "completed", endSeq: 8, errorMessage: nil, reasoningElapsedMs: nil, turns: &turns)

    XCTAssertEqual(turns.map(\.role), [.user, .assistant, .assistant])
    XCTAssertEqual(turns[1].text, "第1轮结果")
    XCTAssertEqual(turns[2].text, "第2轮推进")
  }
}
