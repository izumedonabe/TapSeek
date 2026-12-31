import Foundation

/// High-level lifecycle phase for an Agent session run.
public enum AgentRunPhase: Equatable, Sendable {
  public enum ConfirmationKind: String, Equatable, Sendable {
    case toolApproval
    case userQuestion
    case planReview
  }

  case idle
  case thinking
  case streaming
  case executingTool(name: String)
  case awaitingConfirmation(ConfirmationKind)
  case cancelling
  case failed(message: String)

  public var isActive: Bool {
    switch self {
    case .idle, .failed:
      return false
    case .thinking, .streaming, .executingTool, .awaitingConfirmation, .cancelling:
      return true
    }
  }

  public var isCancelling: Bool {
    if case .cancelling = self { return true }
    return false
  }

  public var isAwaitingConfirmation: Bool {
    if case .awaitingConfirmation = self { return true }
    return false
  }

  public var statusLabel: String {
    switch self {
    case .idle: return ""
    case .thinking: return "思考中…"
    case .streaming: return "输出中…"
    case .executingTool(let name): return "执行 \(name)…"
    case .awaitingConfirmation(let kind):
      switch kind {
      case .toolApproval: return "等待工具审批…"
      case .userQuestion: return "等待你的回答…"
      case .planReview: return "等待审阅计划…"
      }
    case .cancelling: return "正在停止…"
    case .failed: return "执行出错"
    }
  }
}

/// A user message submitted while the agent is busy, awaiting confirmation, or cancelling.
public struct PendingUserMessage: Identifiable, Equatable, Sendable {
  public enum DispatchMode: String, Equatable, Sendable {
    /// Sent to upstream `agent.steer(...)`; awaiting `user/message` commit at next step boundary.
    case steer
    /// Held locally until current run reaches true idle (e.g. carries images or arrived while awaiting confirmation).
    case queuedFollowup
    /// Held locally while cancelling; will dispatch as a fresh turn once true idle arrives.
    case afterCancel
  }

  public let id: UUID
  public let text: String
  public let displayText: String
  public let imageCount: Int
  /// Original dispatch intent: `true` if sent via upstream `agent.steer(...)`.
  /// Preserved even if `mode` later transitions to `.afterCancel` so late `agent/inbox/spliced`
  /// and `user/message` events still reconcile by ID without duplicating.
  public let dispatchedAsSteer: Bool
  public var mode: DispatchMode
  public var dshMessageId: String?
  public let createdAt: Date

  public init(
    id: UUID = UUID(),
    text: String,
    displayText: String? = nil,
    imageCount: Int = 0,
    dispatchedAsSteer: Bool? = nil,
    mode: DispatchMode,
    dshMessageId: String? = nil,
    createdAt: Date = .now
  ) {
    self.id = id
    self.text = text
    self.displayText = displayText ?? text
    self.imageCount = imageCount
    self.dispatchedAsSteer = dispatchedAsSteer ?? (mode == .steer)
    self.mode = mode
    self.dshMessageId = dshMessageId
    self.createdAt = createdAt
  }

  public var statusBadge: String {
    switch mode {
    case .steer: return "将在当前步骤后插话"
    case .queuedFollowup: return "排队中 · 本轮结束后发送"
    case .afterCancel: return "停止当前轮后自动发送"
    }
  }
}

/// Upstream inbox entry observed via `agent/inbox/spliced`.
public struct HarnessInboxEntry: Equatable, Sendable {
  public let id: String
  public let text: String
  public let sourceKind: String

  public init(id: String, text: String, sourceKind: String) {
    self.id = id
    self.text = text
    self.sourceKind = sourceKind
  }
}

/// Side-effect directives returned by `HarnessRunCoordinator` for the host controller to execute.
public enum HarnessCoordinatorAction: Equatable, Sendable {
  case rejectSubmission(reason: String)
  case dispatchFollowup(pendingIds: [UUID], text: String)
  case dispatchSteer(pendingId: UUID, text: String)
  case cancelUpstreamRun(startWatchdog: Bool)
  case cancelWatchdog
  case isolateWedgedRuntime(reason: String)
  case restoreDraft(pendingIds: [UUID], text: String, notice: String)
  case showNotice(text: String, isError: Bool)
}

/// Pure-Swift, deterministic state machine coordinating conversation turns, mid-run steer/queuing,
/// cancellation settlement, confirmation states, and upstream `agent/inbox/spliced` + `user/message`
/// reconciliation by message ID and `(sessionId, seq)` deduplication.
public struct HarnessRunCoordinator: Sendable {
  public private(set) var sessionId: String
  public private(set) var phase: AgentRunPhase = .idle
  public private(set) var pendingMessages: [PendingUserMessage] = []
  public private(set) var lastErrorMessage: String?

  /// Message IDs already rendered as a `.user` turn in `turns` (prevents duplicates on `user/message`).
  private var renderedMessageIds: Set<String> = []
  /// `(seq)` values of `user/message` events already processed in the current session.
  private var committedUserSeqs: Set<Int> = []
  /// Target queue recorded when upstream inserted a message ID (`"next-step"` or `"next-turn"`).
  private var inboxTargetByMessageId: [String: String] = [:]
  /// Mirrors upstream's live inbox queues by message ID so `outcome == "canceled"` settles accurately.
  private var upstreamNextStepQueue: [String] = []
  private var upstreamNextTurnQueue: [String] = []
  /// Optimistic local followup submissions awaiting their upstream `agent/inbox/spliced(next-turn)` ID.
  private var unboundOptimisticFollowups: [String] = []
  /// Set when `requestCancel(preservePendingForAfterCancel: false)` is called so canceled steers can be recovered cleanly.
  private var recoverCanceledSteersToDraft = false
  /// Captured canceled drafts (preserving IDs, original dispatch kind, and upstream message IDs
  /// so late steer commits only revoke original steers and never clobber same-text queued image drafts).
  private var canceledDraftsPendingRecovery: [
    (id: UUID, text: String, dispatchedAsSteer: Bool, dshMessageId: String?)
  ] = []

  public init(sessionId: String) {
    self.sessionId = sessionId
  }

  public var isRunning: Bool {
    phase.isActive
  }

  public var hasQueuedWork: Bool {
    !pendingMessages.isEmpty
  }

  /// Resets coordinator state when switching, creating, forking, or editing a session.
  public mutating func resetForSession(_ newSessionId: String) {
    sessionId = newSessionId
    phase = .idle
    pendingMessages.removeAll()
    lastErrorMessage = nil
    renderedMessageIds.removeAll()
    committedUserSeqs.removeAll()
    inboxTargetByMessageId.removeAll()
    upstreamNextStepQueue.removeAll()
    upstreamNextTurnQueue.removeAll()
    unboundOptimisticFollowups.removeAll()
    recoverCanceledSteersToDraft = false
    canceledDraftsPendingRecovery.removeAll()
  }

  // MARK: - User Submission & Queue Control

  public struct SubmitResult: Equatable, Sendable {
    public let accepted: Bool
    public let actions: [HarnessCoordinatorAction]
  }

  /// Handles user message submission across all phases (`idle`, `failed`, `running`, `awaitingConfirmation`, `cancelling`).
  public mutating func submitMessage(
    text: String,
    displayText: String,
    imageCount: Int,
    hasKey: Bool,
    runtimeReady: Bool,
    thinkingEnabled: Bool,
    turns: inout [HarnessTurn]
  ) -> SubmitResult {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty || imageCount > 0 else {
      return SubmitResult(accepted: false, actions: [])
    }
    guard runtimeReady else {
      return SubmitResult(
        accepted: false,
        actions: [.rejectSubmission(reason: "运行环境尚未就绪，请稍候或在设置中检查运行包。")]
      )
    }
    guard hasKey else {
      return SubmitResult(
        accepted: false,
        actions: [.rejectSubmission(reason: "请先在「设置」中配置当前服务商的 API 密钥。")]
      )
    }

    switch phase {
    case .idle, .failed:
      lastErrorMessage = nil
      turns.append(HarnessTurn(role: .user, isSteer: false, text: displayText))
      turns.append(HarnessTurn(role: .assistant, status: .streaming))
      unboundOptimisticFollowups.append(trimmed)
      phase = thinkingEnabled ? .thinking : .streaming
      let pendingId = UUID()
      return SubmitResult(
        accepted: true,
        actions: [.dispatchFollowup(pendingIds: [pendingId], text: trimmed)]
      )

    case .thinking, .streaming, .executingTool:
      // Upstream `dshHarness.steer` only accepts text (no attached images).
      if imageCount == 0 && !trimmed.isEmpty {
        let item = PendingUserMessage(
          text: trimmed,
          displayText: displayText,
          imageCount: 0,
          mode: .steer
        )
        pendingMessages.append(item)
        return SubmitResult(
          accepted: true,
          actions: [.dispatchSteer(pendingId: item.id, text: trimmed)]
        )
      } else {
        let item = PendingUserMessage(
          text: trimmed,
          displayText: displayText,
          imageCount: imageCount,
          mode: .queuedFollowup
        )
        pendingMessages.append(item)
        return SubmitResult(
          accepted: true,
          actions: [.showNotice(text: "附带图片的消息已排队，将在当前轮结束后自动发送。", isError: false)]
        )
      }

    case .awaitingConfirmation:
      // Upstream is blocked on approval/question; do NOT push into steer inbox silently.
      let item = PendingUserMessage(
        text: trimmed,
        displayText: displayText,
        imageCount: imageCount,
        mode: .queuedFollowup
      )
      pendingMessages.append(item)
      return SubmitResult(
        accepted: true,
        actions: [.showNotice(text: "当前正在等待确认，消息已排队（可先处理上方卡片，或点「中断并发送」）。", isError: false)]
      )

    case .cancelling:
      // Never send `steer()` while aborting (avoids upstream `wakingAfterAbort` race).
      let item = PendingUserMessage(
        text: trimmed,
        displayText: displayText,
        imageCount: imageCount,
        mode: .afterCancel
      )
      pendingMessages.append(item)
      return SubmitResult(accepted: true, actions: [])
    }
  }

  /// Interrupts the current run and converts all pending messages into `.afterCancel`
  /// so they dispatch cleanly once true `statusChanged(running: false)` arrives.
  public mutating func interruptAndSendPending(
    thinkingEnabled: Bool = true,
    turns: inout [HarnessTurn]
  ) -> [HarnessCoordinatorAction] {
    guard !pendingMessages.isEmpty else { return [] }
    for idx in pendingMessages.indices {
      // Preserve both `dispatchedAsSteer` and `dshMessageId` so late `agent/inbox/spliced`
      // or `user/message` events still bind & reconcile by ID without duplicating on idle.
      pendingMessages[idx].mode = .afterCancel
    }
    recoverCanceledSteersToDraft = false
    canceledDraftsPendingRecovery.removeAll()
    if phase.isActive {
      let alreadyCancelling = phase.isCancelling
      phase = .cancelling
      if alreadyCancelling {
        return []
      }
      return [.cancelUpstreamRun(startWatchdog: true)]
    }
    return drainPendingBatch(thinkingEnabled: thinkingEnabled, turns: &turns)
  }

  /// Removes a locally queued message that has NOT yet been sent to upstream steer.
  /// Returns `true` if removed; `.steer` messages already in upstream inbox cannot be silently
  /// revoked without cancelling, so they return `false`.
  @discardableResult
  public mutating func revokePendingMessage(id: UUID) -> PendingUserMessage? {
    guard let idx = pendingMessages.firstIndex(where: { $0.id == id }) else { return nil }
    guard pendingMessages[idx].mode != .steer else { return nil }
    return pendingMessages.remove(at: idx)
  }

  /// User tapped Stop (regular cancel). Clears upstream inbox; settles uncommitted steers
  /// to draft recovery unless `preservePendingForAfterCancel` is requested.
  public mutating func requestCancel(preservePendingForAfterCancel: Bool = false) -> [HarnessCoordinatorAction] {
    guard phase.isActive else { return [] }
    let alreadyCancelling = phase.isCancelling
    phase = .cancelling

    if preservePendingForAfterCancel {
      for idx in pendingMessages.indices {
        pendingMessages[idx].mode = .afterCancel
      }
      recoverCanceledSteersToDraft = false
      canceledDraftsPendingRecovery.removeAll()
    } else {
      // Capture any uncommitted steer / queued messages (including image-only entries by ID,
      // original `dispatchedAsSteer`, and upstream `dshMessageId`) so late commits revoke only steers.
      for item in pendingMessages where !item.text.isEmpty || item.imageCount > 0 {
        if !canceledDraftsPendingRecovery.contains(where: { $0.id == item.id }) {
          canceledDraftsPendingRecovery.append((
            id: item.id,
            text: item.text,
            dispatchedAsSteer: item.dispatchedAsSteer,
            dshMessageId: item.dshMessageId
          ))
        }
      }
      if !canceledDraftsPendingRecovery.isEmpty {
        recoverCanceledSteersToDraft = true
      }
      pendingMessages.removeAll()
    }

    if alreadyCancelling {
      return []
    }
    return [.cancelUpstreamRun(startWatchdog: true)]
  }

  // MARK: - Upstream Event Reconciliation

  /// Reconciles upstream `agent/inbox/spliced` (`next-step` / `next-turn` insertions, claims, and cancellations).
  public mutating func handleInboxSpliced(
    sessionId eventSessionId: String,
    target: String,
    start: Int,
    inserted: [HarnessInboxEntry],
    removedCount: Int,
    outcome: String?
  ) {
    guard eventSessionId == sessionId else { return }

    // 1. Update local mirror of upstream inbox queues so `removedCount` maps to exact message IDs.
    var queue = (target == "next-step") ? upstreamNextStepQueue : upstreamNextTurnQueue
    let safeStart = max(0, min(start, queue.count))
    let safeRemoved = max(0, min(removedCount, queue.count - safeStart))
    let removedIds = Array(queue[safeStart..<(safeStart + safeRemoved)])
    let insertedIds = inserted.map(\.id)
    queue.replaceSubrange(safeStart..<(safeStart + safeRemoved), with: insertedIds)
    if target == "next-step" {
      upstreamNextStepQueue = queue
    } else {
      upstreamNextTurnQueue = queue
    }

    // 2. Bind inserted user message IDs to either optimistic followups or pending steers.
    for entry in inserted {
      inboxTargetByMessageId[entry.id] = target
      guard entry.sourceKind == "user" else { continue }
      if target == "next-turn" {
        if let optIdx = unboundOptimisticFollowups.firstIndex(of: entry.text) {
          unboundOptimisticFollowups.remove(at: optIdx)
          renderedMessageIds.insert(entry.id)
        } else if !unboundOptimisticFollowups.isEmpty {
          unboundOptimisticFollowups.removeFirst()
          renderedMessageIds.insert(entry.id)
        }
      } else if target == "next-step" {
        // Match by original `dispatchedAsSteer` (NOT current `mode`) so items promoted to
        // `.afterCancel` or canceled before `inbox/spliced` arrives still bind their upstream ID,
        // while queued non-steer items (e.g. same-text image drafts) are never misbound.
        if let pIdx = pendingMessages.firstIndex(where: {
          $0.dispatchedAsSteer && $0.dshMessageId == nil && $0.text == entry.text
        }) ?? pendingMessages.firstIndex(where: { $0.dispatchedAsSteer && $0.dshMessageId == nil }) {
          pendingMessages[pIdx].dshMessageId = entry.id
        } else if let cIdx = canceledDraftsPendingRecovery.firstIndex(where: {
          $0.dispatchedAsSteer && $0.dshMessageId == nil && $0.text == entry.text
        }) {
          canceledDraftsPendingRecovery[cIdx].dshMessageId = entry.id
        }
      }
    }

    // 3. If upstream explicitly canceled removed inbox items, settle any still-pending `.steer` items by ID.
    // Items promoted to `.afterCancel` are intentionally kept so they dispatch cleanly after true idle.
    if outcome == "canceled" && !removedIds.isEmpty {
      let removedSet = Set(removedIds)
      var settledItems: [(id: UUID, text: String, dispatchedAsSteer: Bool, dshMessageId: String?)] = []
      pendingMessages.removeAll { item in
        if item.mode == .steer, let mid = item.dshMessageId, removedSet.contains(mid) {
          if !item.text.isEmpty || item.imageCount > 0 {
            settledItems.append((
              id: item.id,
              text: item.text,
              dispatchedAsSteer: item.dispatchedAsSteer,
              dshMessageId: item.dshMessageId
            ))
          }
          return true
        }
        return false
      }
      if recoverCanceledSteersToDraft && !settledItems.isEmpty {
        for s in settledItems where !canceledDraftsPendingRecovery.contains(where: { $0.id == s.id }) {
          canceledDraftsPendingRecovery.append(s)
        }
      }
    }
  }

  /// Reconciles upstream `session_event: user/message` by exact `messageId` and `(sessionId, seq)`.
  /// Guarantees:
  /// - Zero duplicate bubbles for already-rendered initial `followup` turns.
  /// - Steer messages finalize any non-empty streaming assistant turn, drop empty placeholder turns,
  ///   and append the user bubble WITHOUT creating an empty Assistant bubble between consecutive steers.
  public mutating func handleUserMessageCommitted(
    sessionId eventSessionId: String,
    messageId: String,
    text: String,
    sourceKind: String,
    seq: Int,
    turns: inout [HarnessTurn]
  ) {
    guard eventSessionId == sessionId else { return }
    guard sourceKind == "user" else { return }
    guard committedUserSeqs.insert(seq).inserted else { return }

    // Already rendered optimistically when the idle followup was submitted.
    if !messageId.isEmpty && renderedMessageIds.contains(messageId) {
      return
    }

    // If an original steer was already captured for draft recovery during `requestCancel`,
    // revoke its draft recovery so it is NEVER restored to the composer after being committed,
    // while leaving any same-text queued non-steer draft (e.g. with attached images) untouched!
    if !messageId.isEmpty,
      let cIdx = canceledDraftsPendingRecovery.firstIndex(where: {
        $0.dispatchedAsSteer && $0.dshMessageId == messageId
      })
    {
      canceledDraftsPendingRecovery.remove(at: cIdx)
    } else if let cIdx = canceledDraftsPendingRecovery.firstIndex(where: {
      $0.dispatchedAsSteer && $0.dshMessageId == nil && $0.text == text
    }) {
      canceledDraftsPendingRecovery.remove(at: cIdx)
    }

    // Match against pending steer queue by exact message ID first (NEVER rely on turn-count FIFO).
    // Check `dispatchedAsSteer` (not current `mode`) so a steer promoted to `.afterCancel` before
    // `inbox/spliced` is still reconciled and never duplicated after idle.
    var matchedPending: PendingUserMessage?
    if !messageId.isEmpty,
      let idx = pendingMessages.firstIndex(where: { $0.dshMessageId == messageId })
    {
      matchedPending = pendingMessages.remove(at: idx)
    } else if let idx = pendingMessages.firstIndex(where: {
      $0.dispatchedAsSteer && $0.dshMessageId == nil && $0.text == text
    }) {
      matchedPending = pendingMessages.remove(at: idx)
    }

    // If no messageId was received via `inbox/spliced` (e.g. synthetic or direct test),
    // check whether this matches an unbound optimistic initial followup to avoid duplication.
    if matchedPending == nil && !unboundOptimisticFollowups.isEmpty {
      if let optIdx = unboundOptimisticFollowups.firstIndex(of: text) {
        unboundOptimisticFollowups.remove(at: optIdx)
        if !messageId.isEmpty { renderedMessageIds.insert(messageId) }
        return
      }
    }

    let target = inboxTargetByMessageId[messageId]
    let isSteer = (matchedPending?.mode == .steer) || (target == "next-step")
    let display = matchedPending?.displayText ?? text

    // Before appending this committed user message:
    // - If the trailing turn is a streaming assistant with content, finalize it cleanly.
    // - If the trailing turn is an EMPTY streaming assistant placeholder, remove it so we
    //   never leave an empty Assistant bubble above a newly committed user message.
    if let lastIdx = turns.indices.last, turns[lastIdx].role == .assistant {
      if turns[lastIdx].status == .streaming {
        if Self.hasRenderableContent(turns[lastIdx]) {
          turns[lastIdx].status = .completed
        } else {
          turns.remove(at: lastIdx)
        }
      }
    }

    turns.append(HarnessTurn(role: .user, isSteer: isSteer, text: display))
    if !messageId.isEmpty {
      renderedMessageIds.insert(messageId)
    }
    // Note: Do NOT eagerly append an empty Assistant bubble here!
    // If multiple steers are claimed in one step, they will appear back-to-back cleanly,
    // and the fresh Assistant(streaming) bubble will be created lazily on first content/tool/error.
  }

  /// Handles upstream `turn/start`. Does NOT create empty assistant bubbles before user messages
  /// finish committing; sets active phase.
  public mutating func handleTurnStarted(
    sessionId eventSessionId: String,
    thinkingEnabled: Bool
  ) {
    guard eventSessionId == sessionId else { return }
    if !phase.isCancelling {
      phase = thinkingEnabled ? .thinking : .streaming
    }
    lastErrorMessage = nil
  }

  /// Handles upstream `step/start`.
  public mutating func handleStepStarted(
    sessionId eventSessionId: String,
    step: Int,
    thinkingEnabled: Bool,
    turns: inout [HarnessTurn]
  ) {
    guard eventSessionId == sessionId else { return }
    if !phase.isCancelling && !phase.isAwaitingConfirmation {
      phase = thinkingEnabled ? .thinking : .streaming
    }
    if let idx = trailingStreamingAssistantIndex(in: turns) {
      turns[idx].stepCount = max(turns[idx].stepCount, step)
    }
  }

  /// Ensures a streaming assistant turn exists at the tail of `turns` (lazy creation after user/steer turns).
  @discardableResult
  public mutating func ensureTrailingStreamingAssistantTurn(in turns: inout [HarnessTurn]) -> Int {
    if let lastIdx = turns.indices.last,
      turns[lastIdx].role == .assistant,
      turns[lastIdx].status == .streaming
    {
      return lastIdx
    }
    turns.append(HarnessTurn(role: .assistant, status: .streaming))
    return turns.count - 1
  }

  public mutating func handleReasoningDelta(
    sessionId eventSessionId: String,
    delta: String,
    turns: inout [HarnessTurn]
  ) -> Int? {
    guard eventSessionId == sessionId else { return nil }
    if !phase.isCancelling {
      phase = .thinking
    }
    let idx = ensureTrailingStreamingAssistantTurn(in: &turns)
    turns[idx].appendReasoningDelta(delta)
    return idx
  }

  public mutating func handleTextDelta(
    sessionId eventSessionId: String,
    delta: String,
    reasoningElapsedMs: Int?,
    turns: inout [HarnessTurn]
  ) -> Int? {
    guard eventSessionId == sessionId else { return nil }
    if !phase.isCancelling {
      phase = .streaming
    }
    let idx = ensureTrailingStreamingAssistantTurn(in: &turns)
    if let elapsed = reasoningElapsedMs {
      turns[idx].finishReasoning(durationMs: elapsed)
    }
    turns[idx].appendTextDelta(delta)
    return idx
  }

  public mutating func handleToolDeclared(
    sessionId eventSessionId: String,
    call: HarnessToolCall,
    reasoningElapsedMs: Int?,
    turns: inout [HarnessTurn]
  ) -> Int? {
    guard eventSessionId == sessionId else { return nil }
    if !phase.isCancelling && !phase.isAwaitingConfirmation {
      phase = .executingTool(name: call.name)
    }
    let idx = ensureTrailingStreamingAssistantTurn(in: &turns)
    if let elapsed = reasoningElapsedMs {
      turns[idx].finishReasoning(durationMs: elapsed)
    }
    turns[idx].recordToolCall(call)
    return idx
  }

  public mutating func handleToolFinished(
    sessionId eventSessionId: String,
    hasOtherActiveTools: Bool
  ) {
    guard eventSessionId == sessionId else { return }
    if !hasOtherActiveTools && !phase.isCancelling && !phase.isAwaitingConfirmation {
      phase = .thinking
    }
  }

  public mutating func handleConfirmationRequested(
    sessionId eventSessionId: String,
    kind: AgentRunPhase.ConfirmationKind
  ) {
    guard eventSessionId == sessionId else { return }
    if !phase.isCancelling {
      phase = .awaitingConfirmation(kind)
    }
  }

  public mutating func handleConfirmationResolved(sessionId eventSessionId: String) {
    guard eventSessionId == sessionId else { return }
    if phase.isAwaitingConfirmation {
      phase = .thinking
    }
  }

  public mutating func handleTurnEnded(
    sessionId eventSessionId: String,
    kind: String,
    endSeq: Int,
    errorMessage: String?,
    reasoningElapsedMs: Int?,
    turns: inout [HarnessTurn]
  ) {
    guard eventSessionId == sessionId else { return }
    let idx: Int
    if let existing = trailingStreamingAssistantIndex(in: turns) {
      idx = existing
    } else if let lastIdx = turns.indices.last,
      turns[lastIdx].role == .assistant,
      (kind == "error" && turns[lastIdx].status == .error)
        || (kind == "aborted" && turns[lastIdx].status == .aborted)
        || ((kind == "completed" || kind == "max-tokens") && turns[lastIdx].status == .completed)
    {
      // Reconcile `turn/end` onto an already-settled trailing assistant turn (e.g. after `agent/error`
      // fired immediately before `turn/end`) without creating a duplicate Assistant bubble.
      idx = lastIdx
    } else if kind == "aborted" || kind == "error" || (kind != "completed" && kind != "max-tokens") {
      // Ensure aborted/error turns after a user bubble still show explicit status.
      turns.append(HarnessTurn(role: .assistant, status: .streaming))
      idx = turns.count - 1
    } else if let lastAssistant = turns.lastIndex(where: { $0.role == .assistant }) {
      idx = lastAssistant
    } else {
      return
    }

    if let elapsed = reasoningElapsedMs {
      turns[idx].finishReasoning(durationMs: elapsed)
    }
    turns[idx].dshEndSeq = endSeq
    switch kind {
    case "completed", "max-tokens":
      turns[idx].status = .completed
    case "aborted":
      turns[idx].status = .aborted
    default:
      let msg = errorMessage ?? "本轮执行未完成"
      turns[idx].status = .error
      turns[idx].errorMessage = msg
      lastErrorMessage = msg
    }
  }

  /// Handles upstream `agent/status` (`running` / `idle`).
  /// Local queued messages (`queuedFollowup` / `afterCancel`) are drained ONLY when true `idle` arrives!
  public mutating func handleStatusChanged(
    sessionId eventSessionId: String,
    running: Bool,
    thinkingEnabled: Bool,
    turns: inout [HarnessTurn]
  ) -> [HarnessCoordinatorAction] {
    guard eventSessionId == sessionId else { return [] }

    if running {
      if !phase.isCancelling && !phase.isAwaitingConfirmation {
        if case .idle = phase {
          phase = thinkingEnabled ? .thinking : .streaming
        } else if case .failed = phase {
          phase = thinkingEnabled ? .thinking : .streaming
        }
      }
      return []
    }

    // True idle reached!
    var actions: [HarnessCoordinatorAction] = [.cancelWatchdog]

    // Clean up any leftover streaming bubble (defensive).
    if let idx = trailingStreamingAssistantIndex(in: turns) {
      if phase.isCancelling {
        turns[idx].status = .aborted
      } else if Self.hasRenderableContent(turns[idx]) {
        turns[idx].status = .completed
      } else {
        turns.remove(at: idx)
      }
    }

    let lastAssistantErrored =
      lastErrorMessage != nil && turns.last(where: { $0.role == .assistant })?.status == .error

    // Settle any uncommitted `.steer` messages that never got committed before idle.
    let uncommittedSteers = pendingMessages.filter { $0.mode == .steer }
    pendingMessages.removeAll { $0.mode == .steer }
    if recoverCanceledSteersToDraft || lastAssistantErrored {
      for s in uncommittedSteers where !s.text.isEmpty || s.imageCount > 0 {
        if !canceledDraftsPendingRecovery.contains(where: { $0.id == s.id }) {
          canceledDraftsPendingRecovery.append((
            id: s.id,
            text: s.text,
            dispatchedAsSteer: s.dispatchedAsSteer,
            dshMessageId: s.dshMessageId
          ))
        }
      }
    }
    // If an error left stale steer/followup entries inside upstream's inbox, clear upstream inbox
    // before restoring drafts so the next user turn never silently replays stale messages.
    let hasStaleUpstreamInbox = !upstreamNextStepQueue.isEmpty || !upstreamNextTurnQueue.isEmpty
    if lastAssistantErrored && hasStaleUpstreamInbox {
      actions.append(.cancelUpstreamRun(startWatchdog: false))
      upstreamNextStepQueue.removeAll()
      upstreamNextTurnQueue.removeAll()
    }
    let draftsToRestore = canceledDraftsPendingRecovery
    canceledDraftsPendingRecovery.removeAll()
    recoverCanceledSteersToDraft = false

    // Drain locally queued followups / after-cancel messages ONLY now that upstream is truly idle!
    // If the turn failed with an error, do not auto-fire non-afterCancel queued items into another error;
    // return ALL uncommitted items (including steers & image attachments) cleanly to draft.
    if !pendingMessages.isEmpty {
      if lastAssistantErrored && !pendingMessages.contains(where: { $0.mode == .afterCancel }) {
        var combinedDrafts = draftsToRestore
        for item in pendingMessages where !item.text.isEmpty || item.imageCount > 0 {
          if !combinedDrafts.contains(where: { $0.id == item.id }) {
            combinedDrafts.append((
              id: item.id,
              text: item.text,
              dispatchedAsSteer: item.dispatchedAsSteer,
              dshMessageId: item.dshMessageId
            ))
          }
        }
        pendingMessages.removeAll()
        phase = .failed(message: lastErrorMessage ?? "本轮执行出错")
        if !combinedDrafts.isEmpty {
          actions.append(
            .restoreDraft(
              pendingIds: combinedDrafts.map(\.id),
              text: combinedDrafts.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n"),
              notice: "上一轮执行出错，未发出的消息已退回输入框。"
            )
          )
        }
        return actions
      }
      // If user canceled with earlier drafts AND also queued a new `.afterCancel` message,
      // preserve those canceled drafts too before dispatching the new turn.
      if !draftsToRestore.isEmpty {
        actions.append(
          .restoreDraft(
            pendingIds: draftsToRestore.map(\.id),
            text: draftsToRestore.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n"),
            notice: "已停止上一轮，早先未发出的补充消息已退回输入框。"
          )
        )
      }
      actions.append(contentsOf: drainPendingBatch(thinkingEnabled: thinkingEnabled, turns: &turns))
      return actions
    }

    if lastAssistantErrored, let err = lastErrorMessage {
      phase = .failed(message: err)
    } else {
      phase = .idle
    }

    if !draftsToRestore.isEmpty {
      actions.append(
        .restoreDraft(
          pendingIds: draftsToRestore.map(\.id),
          text: draftsToRestore.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n"),
          notice: lastAssistantErrored
            ? "上一轮执行出错，未发出的消息已退回输入框。"
            : "已停止运行，未发出的补充消息已退回输入框。"
        )
      )
    }

    return actions
  }

  public mutating func handleError(
    sessionId eventSessionId: String,
    message: String,
    turns: inout [HarnessTurn]
  ) -> [HarnessCoordinatorAction] {
    guard eventSessionId == sessionId else { return [] }
    let idx = ensureTrailingStreamingAssistantTurn(in: &turns)
    turns[idx].status = .error
    turns[idx].errorMessage = message
    lastErrorMessage = message
    // Keep active phase (and keep cancel watchdog armed if cancelling!) until upstream emits true
    // `statusChanged(running: false)`, so no concurrent submission races teardown.
    // Only flip directly to `.failed` when already idle (e.g. an out-of-turn JS exception).
    if !phase.isActive {
      phase = .failed(message: message)
    }
    return []
  }

  /// Called when the cancel watchdog fires while still stuck in `.cancelling`.
  /// NEVER blindly flips to `.idle` on the wedged runtime: instructs the host to bump
  /// `runtimeGeneration`, dispose the wedged runtime, and reattach a fresh runtime!
  public mutating func handleWatchdogTimeout(
    sessionId eventSessionId: String,
    turns: inout [HarnessTurn]
  ) -> [HarnessCoordinatorAction] {
    guard eventSessionId == sessionId, phase.isCancelling else { return [] }

    if let idx = trailingStreamingAssistantIndex(in: turns) {
      turns[idx].status = .aborted
      if turns[idx].errorMessage == nil {
        turns[idx].errorMessage = "停止超时，已重置底层运行会话。"
      }
    } else {
      turns.append(
        HarnessTurn(
          role: .assistant,
          status: .aborted,
          errorMessage: "停止超时，已重置底层运行会话。"
        )
      )
    }

    // Clear upstream queue mirrors since old runtime is being isolated & disposed.
    upstreamNextStepQueue.removeAll()
    upstreamNextTurnQueue.removeAll()
    unboundOptimisticFollowups.removeAll()
    pendingMessages.removeAll { $0.mode == .steer }
    phase = .idle

    var actions: [HarnessCoordinatorAction] = [
      .isolateWedgedRuntime(reason: "停止响应超时，已隔离旧会话并重新就绪。")
    ]

    let draftsToRestore = canceledDraftsPendingRecovery
    canceledDraftsPendingRecovery.removeAll()
    recoverCanceledSteersToDraft = false
    if !draftsToRestore.isEmpty {
      actions.append(
        .restoreDraft(
          pendingIds: draftsToRestore.map(\.id),
          text: draftsToRestore.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n"),
          notice: "已强制停止，未发出的补充消息已退回输入框。"
        )
      )
    }
    return actions
  }

  /// Drains any `.afterCancel` / `.queuedFollowup` batch after a fresh runtime finishes attaching
  /// following watchdog isolation.
  public mutating func drainPendingAfterRuntimeReset(
    thinkingEnabled: Bool,
    turns: inout [HarnessTurn]
  ) -> [HarnessCoordinatorAction] {
    guard !phase.isActive, !pendingMessages.isEmpty else { return [] }
    return drainPendingBatch(thinkingEnabled: thinkingEnabled, turns: &turns)
  }

  private mutating func drainPendingBatch(
    thinkingEnabled: Bool,
    turns: inout [HarnessTurn]
  ) -> [HarnessCoordinatorAction] {
    let batch = pendingMessages
    pendingMessages.removeAll()
    let mergedText = batch.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
    let mergedDisplay = batch.map(\.displayText).filter { !$0.isEmpty }.joined(separator: "\n\n")
    turns.append(HarnessTurn(role: .user, isSteer: false, text: mergedDisplay))
    turns.append(HarnessTurn(role: .assistant, status: .streaming))
    unboundOptimisticFollowups.append(mergedText)
    phase = thinkingEnabled ? .thinking : .streaming
    lastErrorMessage = nil
    return [.dispatchFollowup(pendingIds: batch.map(\.id), text: mergedText)]
  }

  // MARK: - Helpers

  private func trailingStreamingAssistantIndex(in turns: [HarnessTurn]) -> Int? {
    guard let lastIdx = turns.indices.last,
      turns[lastIdx].role == .assistant,
      turns[lastIdx].status == .streaming
    else { return nil }
    return lastIdx
  }

  private static func hasRenderableContent(_ turn: HarnessTurn) -> Bool {
    !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !turn.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !turn.toolCalls.isEmpty
      || !turn.segments.isEmpty
  }
}
