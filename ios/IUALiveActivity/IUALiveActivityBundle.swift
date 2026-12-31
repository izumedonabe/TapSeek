import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct IUALiveActivityBundle: WidgetBundle {
  var body: some Widget {
    AgentPlanLiveActivityWidget()
  }
}

struct AgentPlanLiveActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: AgentActivityAttributes.self) { context in
      AgentLockScreenView(state: context.state)
        .activityBackgroundTint(Color.black.opacity(0.88))
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 6) {
            Circle()
              .fill(statusColor(context.state))
              .frame(width: 7, height: 7)
            Text(context.state.goal.isEmpty ? "TapSeek" : context.state.goal)
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
          }
          .padding(.leading, 4)
        }
        DynamicIslandExpandedRegion(.trailing) {
          HStack(spacing: 6) {
            if context.state.isAwaitingApproval {
              Text("待审核")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.18), in: Capsule())
            } else {
              if context.state.status == "completed" {
                Label("已完成", systemImage: "checkmark.circle.fill")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(.green)
                  .padding(.horizontal, 7)
                  .padding(.vertical, 2)
                  .background(Color.green.opacity(0.18), in: Capsule())
              } else if context.state.status == "failed" {
                Text("已中止")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(.red)
                  .padding(.horizontal, 7)
                  .padding(.vertical, 2)
                  .background(Color.red.opacity(0.18), in: Capsule())
              } else if let start = context.state.startedAt, context.state.status == "running" {
                Text(start, style: .timer)
                  .font(.system(size: 11, weight: .medium, design: .monospaced))
                  .foregroundStyle(.white.opacity(0.55))
                  .monospacedDigit()
                  .frame(maxWidth: 42, alignment: .trailing)
              }
              if !context.state.steps.isEmpty {
                Text("\(context.state.displayStepNumber)/\(context.state.steps.count)")
                  .font(.system(size: 11, weight: .semibold, design: .monospaced))
                  .foregroundStyle(statusColor(context.state))
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(statusColor(context.state).opacity(0.16), in: Capsule())
              }
            }
          }
          .padding(.trailing, 4)
        }
        DynamicIslandExpandedRegion(.bottom) {
          AgentExpandedBody(state: context.state, maxVisibleSteps: 2)
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
        }
      } compactLeading: {
        HStack(spacing: 4) {
          Image(systemName: statusIcon(context.state))
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(statusColor(context.state))
          if !context.state.steps.isEmpty {
            Text("\(context.state.displayStepNumber)/\(context.state.steps.count)")
              .font(.system(size: 11, weight: .semibold, design: .monospaced))
              .foregroundStyle(.white)
          }
        }
      } compactTrailing: {
        Text(context.state.compactTrailingLabel)
          .font(.system(size: 11, weight: context.state.status == "completed" ? .semibold : .medium))
          .foregroundStyle(
            context.state.isAwaitingApproval
              ? .orange
              : (context.state.status == "completed"
                ? .green
                : (context.state.status == "failed" ? .red : .white.opacity(0.85)))
          )
          .lineLimit(1)
          .frame(maxWidth: 84, alignment: .trailing)
      } minimal: {
        if context.state.status == "running",
          !context.state.isAwaitingApproval,
          !context.state.steps.isEmpty
        {
          Text("\(context.state.displayStepNumber)/\(context.state.steps.count)")
            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .minimumScaleFactor(0.75)
            .lineLimit(1)
            .foregroundStyle(statusColor(context.state))
        } else {
          Image(systemName: statusIcon(context.state))
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(statusColor(context.state))
        }
      }
      .keylineTint(statusColor(context.state))
    }
  }

  private func statusIcon(_ state: AgentActivityAttributes.ContentState) -> String {
    if state.isAwaitingApproval { return "exclamationmark.shield.fill" }
    switch state.status {
    case "completed": return "checkmark.circle.fill"
    case "failed": return "xmark.circle.fill"
    case "running": return "circle.inset.filled"
    default: return "circle.dashed"
    }
  }

  private func statusColor(_ state: AgentActivityAttributes.ContentState) -> Color {
    if state.isAwaitingApproval { return .orange }
    switch state.status {
    case "completed": return .green
    case "failed": return .red
    case "running": return Color(red: 0.32, green: 0.72, blue: 1.0)
    default: return .secondary
    }
  }
}

private struct AgentProgressBar: View {
  let fraction: Double
  let color: Color

  var body: some View {
    GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule()
          .fill(Color.white.opacity(0.12))
        Capsule()
          .fill(color)
          .frame(width: max(6, geo.size.width * min(max(fraction, 0), 1)))
      }
    }
    .frame(height: 3)
  }
}

private struct AgentExpandedBody: View {
  let state: AgentActivityAttributes.ContentState
  let maxVisibleSteps: Int

  private var accentColor: Color {
    if state.isAwaitingApproval { return .orange }
    switch state.status {
    case "completed": return .green
    case "failed": return .red
    default: return Color(red: 0.32, green: 0.72, blue: 1.0)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      if !state.steps.isEmpty {
        AgentProgressBar(fraction: state.progressFraction, color: accentColor)
      }

      if let approvalID = state.pendingApprovalID, !approvalID.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            Text(state.pendingAction ?? "敏感操作待确认")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
            if let detail = state.pendingDetail, !detail.isEmpty {
              Text(detail)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.78))
                .lineLimit(2)
                .privacySensitive()
            }
          }
          HStack(spacing: 8) {
            Button(
              intent: ApproveAgentActionIntent(
                approvalID: approvalID,
                allow: false,
                bridgeBaseURL: state.bridgeBaseURL
              )
            ) {
              Label("拒绝", systemImage: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .tint(.red)

            Button(
              intent: ApproveAgentActionIntent(
                approvalID: approvalID,
                allow: true,
                bridgeBaseURL: state.bridgeBaseURL
              )
            ) {
              Label("允许", systemImage: "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
          }
        }
      } else if state.steps.isEmpty {
        HStack(spacing: 6) {
          Image(
            systemName: state.status == "completed"
              ? "checkmark.circle.fill"
              : (state.status == "failed"
                ? "xmark.circle.fill"
                : (state.status == "running" ? "circle.inset.filled" : "circle.dashed"))
          )
          .font(.system(size: 11))
          .foregroundStyle(accentColor)
          Text(
            state.liveAction.isEmpty
              ? (state.status == "completed" ? "任务已完成" : "正在规划执行步骤…")
              : state.liveAction
          )
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.white.opacity(0.85))
          .lineLimit(1)
          Spacer(minLength: 0)
        }
      } else {
        let stepLimit = state.liveThought.isEmpty ? maxVisibleSteps : max(1, maxVisibleSteps)
        VStack(alignment: .leading, spacing: 4) {
          ForEach(visibleStepIndices(state, maxCount: stepLimit), id: \.self) { idx in
            let isCurrent = idx == state.currentIndex && state.status == "running"
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 7) {
                stepGlyph(index: idx, state: state, accent: accentColor)
                Text(state.steps[idx])
                  .font(.footnote.weight(isCurrent ? .semibold : .regular))
                  .foregroundStyle(stepTextColor(index: idx, state: state))
                  .lineLimit(1)
                  .privacySensitive()
                Spacer(minLength: 0)
              }
              if isCurrent,
                !state.liveAction.isEmpty,
                state.liveAction != state.steps[idx]
              {
                Text(state.liveAction)
                  .font(.caption2)
                  .foregroundStyle(accentColor.opacity(0.92))
                  .lineLimit(1)
                  .padding(.leading, 18)
                  .privacySensitive()
              }
            }
          }
        }
      }

      if !state.liveThought.isEmpty && !state.isAwaitingApproval {
        HStack(alignment: .top, spacing: 5) {
          Image(systemName: "sparkles")
            .font(.caption2.weight(.medium))
            .foregroundStyle(accentColor.opacity(0.88))
            .padding(.top, 1.5)
          Text(state.liveThought)
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.74))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .privacySensitive()
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
    }
    .padding(.top, 2)
  }
}

private struct AgentLockScreenView: View {
  @Environment(\.isLuminanceReduced) private var isLuminanceReduced
  let state: AgentActivityAttributes.ContentState

  private var accentColor: Color {
    if state.isAwaitingApproval { return .orange }
    switch state.status {
    case "completed": return .green
    case "failed": return .red
    default: return Color(red: 0.32, green: 0.72, blue: 1.0)
    }
  }

  /// Privacy-safe summary shown on the Lock Screen so raw user prompts, approval payloads,
  /// and reasoning snippets are never exposed when the device is locked (Apple HIG).
  private var lockScreenSummaryText: String {
    if state.isAwaitingApproval {
      return "有一项敏感操作等待审核，解锁后可查看详情并确认。"
    }
    switch state.status {
    case "completed":
      return "任务已完成，打开 TapSeek 查看结果。"
    case "failed":
      return "任务已停止，打开 TapSeek 查看状态。"
    default:
      if !state.steps.isEmpty {
        return "正在执行第 \(state.displayStepNumber) / \(state.steps.count) 步…"
      }
      return "Agent 正在后台处理任务…"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Circle()
          .fill(accentColor)
          .frame(width: 8, height: 8)
        Text("TapSeek")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
        Spacer()
        if state.isAwaitingApproval {
          Text("待审核")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.orange.opacity(0.18), in: Capsule())
        } else {
          HStack(spacing: 6) {
            if state.status == "completed" {
              Label("已完成", systemImage: "checkmark.circle.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.18), in: Capsule())
            } else if state.status == "failed" {
              Text("已中止")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.red.opacity(0.18), in: Capsule())
            } else if let start = state.startedAt, state.status == "running" && !isLuminanceReduced {
              Text(start, style: .timer)
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.62))
            }
            if !state.steps.isEmpty {
              Text("\(state.displayStepNumber)/\(state.steps.count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(accentColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(accentColor.opacity(0.16), in: Capsule())
            }
          }
        }
      }

      if !state.steps.isEmpty {
        AgentProgressBar(fraction: state.progressFraction, color: accentColor)
      }

      Text(lockScreenSummaryText)
        .font(.footnote)
        .foregroundStyle(.white.opacity(0.82))
        .lineLimit(2)
    }
    .padding(14)
  }
}

private func visibleStepIndices(_ state: AgentActivityAttributes.ContentState, maxCount: Int) -> [Int] {
  let total = state.steps.count
  guard total > 0 else { return [] }
  if total <= maxCount { return Array(0..<total) }
  let start = max(0, min(state.currentIndex - 1, total - maxCount))
  return Array(start..<min(start + maxCount, total))
}

@ViewBuilder
private func stepGlyph(index: Int, state: AgentActivityAttributes.ContentState, accent: Color) -> some View {
  if state.status == "completed" || index < state.currentIndex {
    Image(systemName: "checkmark.circle.fill")
      .font(.system(size: 11))
      .foregroundStyle(.green)
  } else if index == state.currentIndex {
    Image(systemName: state.status == "failed" ? "xmark.circle.fill" : "circle.inset.filled")
      .font(.system(size: 11))
      .foregroundStyle(state.status == "failed" ? .red : accent)
  } else {
    Image(systemName: "circle")
      .font(.system(size: 11))
      .foregroundStyle(.white.opacity(0.3))
  }
}

private func stepTextColor(index: Int, state: AgentActivityAttributes.ContentState) -> Color {
  if state.status == "completed" || index < state.currentIndex {
    return .white.opacity(0.55)
  }
  if index == state.currentIndex {
    return .white
  }
  return .white.opacity(0.42)
}
