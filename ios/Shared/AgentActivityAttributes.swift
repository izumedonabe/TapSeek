import ActivityKit
import AppIntents
import Foundation

/// Shared ActivityKit model used by both the main IUA app and the Dynamic Island Widget Extension.
public struct AgentActivityAttributes: ActivityAttributes {
  public struct ContentState: Codable, Hashable, Sendable {
    public var goal: String
    public var steps: [String]
    public var currentIndex: Int
    public var status: String // "idle" | "running" | "awaiting_approval" | "completed" | "failed"
    public var liveAction: String
    public var liveThought: String
    public var startedAt: Date?
    public var pendingApprovalID: String?
    public var pendingAction: String?
    public var pendingDetail: String?
    public var pendingRisk: String?
    public var bridgeBaseURL: String

    public init(
      goal: String,
      steps: [String],
      currentIndex: Int,
      status: String,
      liveAction: String = "",
      liveThought: String = "",
      startedAt: Date? = nil,
      pendingApprovalID: String? = nil,
      pendingAction: String? = nil,
      pendingDetail: String? = nil,
      pendingRisk: String? = nil,
      bridgeBaseURL: String = ""
    ) {
      self.goal = goal
      self.steps = steps
      self.currentIndex = currentIndex
      self.status = status
      self.liveAction = liveAction
      self.liveThought = liveThought
      self.startedAt = startedAt
      self.pendingApprovalID = pendingApprovalID
      self.pendingAction = pendingAction
      self.pendingDetail = pendingDetail
      self.pendingRisk = pendingRisk
      self.bridgeBaseURL = bridgeBaseURL
    }

    private enum CodingKeys: String, CodingKey {
      case goal, steps, currentIndex, status, liveAction, liveThought, startedAt,
        pendingApprovalID, pendingAction, pendingDetail, pendingRisk, bridgeBaseURL
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      goal = try c.decodeIfPresent(String.self, forKey: .goal) ?? ""
      steps = try c.decodeIfPresent([String].self, forKey: .steps) ?? []
      currentIndex = try c.decodeIfPresent(Int.self, forKey: .currentIndex) ?? 0
      status = try c.decodeIfPresent(String.self, forKey: .status) ?? "idle"
      liveAction = try c.decodeIfPresent(String.self, forKey: .liveAction) ?? ""
      liveThought = try c.decodeIfPresent(String.self, forKey: .liveThought) ?? ""
      startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
      pendingApprovalID = try c.decodeIfPresent(String.self, forKey: .pendingApprovalID)
      pendingAction = try c.decodeIfPresent(String.self, forKey: .pendingAction)
      pendingDetail = try c.decodeIfPresent(String.self, forKey: .pendingDetail)
      pendingRisk = try c.decodeIfPresent(String.self, forKey: .pendingRisk)
      bridgeBaseURL = try c.decodeIfPresent(String.self, forKey: .bridgeBaseURL) ?? ""
    }

    public var isAwaitingApproval: Bool {
      pendingApprovalID != nil && !(pendingApprovalID ?? "").isEmpty
    }

    public var displayStepNumber: Int {
      guard !steps.isEmpty else { return 0 }
      if status == "completed" { return steps.count }
      return min(max(currentIndex + 1, 1), steps.count)
    }

    public var progressFraction: Double {
      guard !steps.isEmpty else { return status == "completed" ? 1.0 : 0.0 }
      if status == "completed" { return 1.0 }
      let completed = min(max(currentIndex, 0), steps.count)
      return min(0.95, (Double(completed) + 0.35) / Double(steps.count))
    }

    public var currentStepTitle: String {
      guard !steps.isEmpty else { return liveAction.isEmpty ? goal : liveAction }
      if status == "completed" { return "全部完成" }
      let idx = min(max(currentIndex, 0), steps.count - 1)
      return steps[idx]
    }

    public var compactTrailingLabel: String {
      if isAwaitingApproval { return "待审核" }
      if status == "completed" { return "已完成" }
      if status == "failed" { return "已中止" }
      let candidate = !liveAction.isEmpty ? liveAction : currentStepTitle
      let cleaned = candidate
        .replacingOccurrences(of: "…", with: "")
        .replacingOccurrences(of: "正在", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if cleaned.isEmpty { return "执行中" }
      if cleaned.count <= 7 { return cleaned }
      return String(cleaned.prefix(7))
    }
  }

  public var sessionID: String

  public init(sessionID: String = "iua-agent-live") {
    self.sessionID = sessionID
  }
}

/// Interactive LiveActivityIntent invoked directly from Dynamic Island / Lock Screen Allow & Deny buttons.
@available(iOS 17.0, *)
public struct ApproveAgentActionIntent: LiveActivityIntent {
  public static let title: LocalizedStringResource = "审核 Agent 敏感操作"
  public static let description = IntentDescription("在灵动岛或锁屏界面直接允许或拒绝 Agent 的敏感操作。")

  @Parameter(title: "Approval ID")
  public var approvalID: String

  @Parameter(title: "Allow")
  public var allow: Bool

  @Parameter(title: "Bridge Base URL")
  public var bridgeBaseURL: String

  public init() {
    self.approvalID = ""
    self.allow = false
    self.bridgeBaseURL = ""
  }

  public init(approvalID: String, allow: Bool, bridgeBaseURL: String) {
    self.approvalID = approvalID
    self.allow = allow
    self.bridgeBaseURL = bridgeBaseURL
  }

  public func perform() async throws -> some IntentResult {
    let cleanID = approvalID.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanBase = bridgeBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanID.isEmpty && (cleanBase == "local://iua" || cleanID.hasPrefix("local_")) {
      // LiveActivityIntent executes inside the host app process, so local on-device approvals
      // resolve directly in-process with zero network roundtrip.
      NotificationCenter.default.post(
        name: Notification.Name("IUALocalApprovalDecision"),
        object: nil,
        userInfo: ["approval_id": cleanID, "allow": allow]
      )
    } else if !cleanID.isEmpty, let base = URL(string: cleanBase) {
      let url = base
        .appendingPathComponent("agent")
        .appendingPathComponent("approval")
        .appendingPathComponent(cleanID)
      var req = URLRequest(url: url, timeoutInterval: 8)
      req.httpMethod = "POST"
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      let decision = allow ? "allow" : "deny"
      req.httpBody = try? JSONSerialization.data(withJSONObject: ["decision": decision])
      _ = try? await URLSession.shared.data(for: req)
    }

    // Immediately update the active Live Activity so Dynamic Island reflects the tap without delay.
    for activity in Activity<AgentActivityAttributes>.activities {
      var next = activity.content.state
      if next.pendingApprovalID == cleanID || cleanID.isEmpty {
        next.pendingApprovalID = nil
        next.pendingAction = nil
        next.pendingDetail = nil
        next.pendingRisk = nil
        next.status = allow ? "running" : "failed"
        await activity.update(ActivityContent(state: next, staleDate: nil))
      }
    }
    return .result()
  }
}
