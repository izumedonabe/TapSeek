import AgentCore
import DSHBridge
import SwiftUI
import UIKit

// MARK: - Conversation Turn Row

struct HarnessTurnRow: View {
  @Environment(\.colorScheme) private var scheme
  let turn: HarnessTurn
  var isLastAssistant: Bool = false
  let isRunning: Bool
  let livePhaseText: String
  let pendingApproval: PendingToolApproval?
  let onApproveTool: (Bool) -> Void
  let onFork: () -> Void
  var onRetry: (() -> Void)? = nil
  var onEditUser: (() -> Void)? = nil

  @State private var copied = false

  private enum TimelineBlock: Identifiable {
    case reasoning(id: String, text: String, durationMs: Int?, isActiveStreaming: Bool)
    case text(id: String, text: String)
    case toolGroup(id: String, calls: [HarnessToolCall])

    var id: String {
      switch self {
      case .reasoning(let id, _, _, _): id
      case .text(let id, _): id
      case .toolGroup(let id, _): id
      }
    }
  }

  private var timelineBlocks: [TimelineBlock] {
    let segments = turn.displaySegments
    let lastIndex = segments.indices.last
    let callsById = Dictionary(
      turn.toolCalls.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    var blocks: [TimelineBlock] = []
    var pendingTools: [HarnessToolCall] = []

    func flushTools() {
      guard let first = pendingTools.first else { return }
      blocks.append(.toolGroup(id: "tg-\(first.id)", calls: pendingTools))
      pendingTools.removeAll(keepingCapacity: true)
    }

    for (idx, segment) in segments.enumerated() {
      switch segment {
      case .reasoning(let id, let segText, let durationMs):
        flushTools()
        let isActive = turn.status == .streaming && idx == lastIndex
        if !segText.isEmpty || isActive {
          blocks.append(.reasoning(id: id, text: segText, durationMs: durationMs, isActiveStreaming: isActive))
        }
      case .text(let id, let segText):
        flushTools()
        if !segText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          blocks.append(.text(id: id, text: segText))
        }
      case .toolCall(let callId):
        if let call = callsById[callId] {
          pendingTools.append(call)
        }
      }
    }
    flushTools()
    return blocks
  }

  private func shouldShowLivePhaseSpinner(for blocks: [TimelineBlock]) -> Bool {
    guard turn.status == .streaming && !livePhaseText.isEmpty else { return false }
    guard let tail = blocks.last else { return true }
    switch tail {
    case .toolGroup(_, let calls):
      return !calls.contains(where: { $0.status == .running || $0.status == .awaitingApproval })
    case .reasoning(_, _, _, let isActiveStreaming):
      return !isActiveStreaming
    case .text:
      return true
    }
  }

  var body: some View {
    if turn.role == .user {
      userBubble
    } else {
      assistantTurn
    }
  }

  private var userBubble: some View {
    VStack(alignment: .trailing, spacing: 4) {
      if turn.isSteer {
        Text("中途补充")
          .font(.caption2.weight(.medium))
          .foregroundStyle(.secondary)
          .padding(.trailing, 4)
      }
      HStack {
        Spacer(minLength: 48)
        Text(turn.text)
          .font(.body)
          .lineSpacing(3)
          .foregroundStyle(.primary)
          .textSelection(.enabled)
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          .background(
            HarnessTheme.userBubble(scheme),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
          )
          .contextMenu {
            Button("复制") {
              UIPasteboard.general.string = turn.text
              Haptics.success()
            }
            if !isRunning, !turn.isSteer, let onEditUser {
              Button("编辑并重发") {
                Haptics.tap()
                onEditUser()
              }
            }
          }
      }
    }
  }

  private var assistantTurn: some View {
    let blocks = timelineBlocks
    return VStack(alignment: .leading, spacing: 12) {
      ForEach(blocks) { block in
        switch block {
        case .reasoning(_, let segText, let durationMs, let isActiveStreaming):
          ThinkingSegmentView(
            text: segText,
            durationMs: durationMs,
            isActiveStreaming: isActiveStreaming
          )
        case .text(_, let segText):
          MarkdownContentView(text: segText)
        case .toolGroup(_, let calls):
          VStack(alignment: .leading, spacing: 6) {
            ForEach(calls) { call in
              ToolCallTimelineRow(
                call: call,
                isPendingApproval: pendingApproval?.id == call.id,
                onApprove: onApproveTool
              )
            }
          }
        }
      }

      if shouldShowLivePhaseSpinner(for: blocks) {
        HStack(spacing: 8) {
          ProgressView().controlSize(.mini)
          Text(livePhaseText)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
      }

      if turn.status == .aborted {
        HStack(spacing: 8) {
          Image(systemName: "stop.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(turn.errorMessage ?? "已手动停止本轮生成。")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer(minLength: 4)
          if isLastAssistant, !isRunning, let onRetry {
            Button("重新生成") {
              Haptics.tap()
              onRetry()
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(HarnessTheme.accent)
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
          HarnessTheme.elevatedSurface(scheme),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
      } else if let error = turn.errorMessage, !error.isEmpty {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(HarnessTheme.danger)
            .padding(.top, 1)
          Text(error)
            .font(.caption)
            .foregroundStyle(HarnessTheme.danger)
            .frame(maxWidth: .infinity, alignment: .leading)
          if isLastAssistant, !isRunning, let onRetry {
            Button("重试") {
              Haptics.tap()
              onRetry()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(HarnessTheme.danger)
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
          HarnessTheme.danger.opacity(0.08),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
      }

      if turn.status != .streaming {
        turnFooter
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var turnFooter: some View {
    HStack(spacing: 14) {
      if let usage = turn.usage {
        Text(
          turn.stepCount > 1
            ? "\(usage.formattedShort) · \(turn.stepCount) 步"
            : usage.formattedShort
        )
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.tertiary)
      }

      Spacer()

      if !turn.text.isEmpty {
        Button(copied ? "已复制" : "复制") {
          UIPasteboard.general.string = turn.text
          Haptics.success()
          withAnimation { copied = true }
          Task {
            try? await Task.sleep(for: .seconds(1.4))
            withAnimation { copied = false }
          }
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(copied ? HarnessTheme.success : .secondary)
        .buttonStyle(.plain)
      }

      if isLastAssistant, !isRunning, turn.status == .completed, let onRetry {
        Button("重试") {
          onRetry()
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
      }

      if turn.dshEndSeq != nil && !isRunning {
        Button("分支") {
          onFork()
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .accessibilityIdentifier("turn.fork")
      }
    }
    .padding(.top, 2)
  }
}

// MARK: - Thinking Segment View

private struct ThinkingSegmentView: View {
  @Environment(\.colorScheme) private var scheme
  let text: String
  let durationMs: Int?
  let isActiveStreaming: Bool

  @State private var expanded = false

  private var isExpanded: Bool {
    expanded || isActiveStreaming
  }

  private var label: String {
    if isActiveStreaming { return "正在思考…" }
    if let ms = durationMs {
      return String(format: "思考过程 · %.1fs", Double(ms) / 1000.0)
    }
    return "思考过程"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        Haptics.tap()
        withAnimation(.easeOut(duration: 0.18)) {
          expanded.toggle()
        }
      } label: {
        HStack(spacing: 5) {
          if isActiveStreaming {
            ProgressView()
              .controlSize(.mini)
              .scaleEffect(0.85)
          }
          Text(label)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if isExpanded && !text.isEmpty {
        HStack(alignment: .top, spacing: 10) {
          Rectangle()
            .fill(HarnessTheme.hairline(scheme).opacity(1.8))
            .frame(width: 2)
            .padding(.vertical, 2)

          Text(text)
            .font(.footnote)
            .lineSpacing(3)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 2)
      }
    }
  }
}

// MARK: - Tool Call Timeline Row

struct ToolCallTimelineRow: View {
  @Environment(\.colorScheme) private var scheme
  let call: HarnessToolCall
  let isPendingApproval: Bool
  let onApprove: (Bool) -> Void

  @State private var expanded = false
  @State private var copiedOutput = false

  private var dotColor: Color {
    switch call.status {
    case .running: .secondary
    case .awaitingApproval: HarnessTheme.warning
    case .succeeded: HarnessTheme.success
    case .failed, .denied: HarnessTheme.danger
    }
  }

  private var parsedToolLabel: (badge: String?, name: String) {
    if call.name.hasPrefix("mcp_") {
      let rest = call.name.dropFirst(4)
      if let sep = rest.firstIndex(of: "_") {
        let server = String(rest[..<sep])
        let tool = String(rest[rest.index(after: sep)...])
        return ("MCP · \(server)", tool)
      }
      return ("MCP", String(rest))
    }
    return (nil, call.name)
  }

  private var formattedArguments: String {
    guard let data = call.argumentsJSON.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data),
      let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
      let str = String(data: pretty, encoding: .utf8)
    else { return call.argumentsJSON }
    return str
  }

  var body: some View {
    let label = parsedToolLabel
    VStack(alignment: .leading, spacing: 8) {
      Button {
        Haptics.tap()
        withAnimation(.easeOut(duration: 0.16)) {
          expanded.toggle()
        }
      } label: {
        HStack(spacing: 7) {
          if call.status == .running {
            ProgressView()
              .controlSize(.mini)
              .frame(width: 12, height: 12)
          } else if call.status == .succeeded {
            Image(systemName: "checkmark.circle.fill")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(HarnessTheme.success)
          } else if call.status == .failed || call.status == .denied {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(HarnessTheme.danger)
          } else {
            Image(systemName: "exclamationmark.circle.fill")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(dotColor)
          }

          if let badge = label.badge {
            Text(badge)
              .font(.caption2.weight(.medium))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(HarnessTheme.hairline(scheme), in: Capsule())
          }

          Text(label.name)
            .font(.caption.monospaced().weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if !call.summary.isEmpty {
            Text(call.summary)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }

          Spacer(minLength: 6)

          if let ms = call.durationMs {
            Text("\(ms)ms")
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.tertiary)
          }

          Image(systemName: (expanded || isPendingApproval) ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if expanded || isPendingApproval {
        VStack(alignment: .leading, spacing: 8) {
          if call.argumentsJSON != "{}" && !call.argumentsJSON.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
              Text("参数")
                .font(.caption2)
                .foregroundStyle(.tertiary)
              Text(formattedArguments)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(HarnessTheme.canvasBackground(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
          }

          if !call.output.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
              HStack {
                Text("返回")
                  .font(.caption2)
                  .foregroundStyle(.tertiary)
                Spacer()
                Button(copiedOutput ? "已复制" : "复制") {
                  UIPasteboard.general.string = call.output
                  Haptics.success()
                  copiedOutput = true
                  Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    copiedOutput = false
                  }
                }
                .font(.caption2)
                .foregroundStyle(copiedOutput ? HarnessTheme.success : .secondary)
                .buttonStyle(.plain)
              }
              ScrollView {
                Text(call.output)
                  .font(.caption2.monospaced())
                  .foregroundStyle(call.status == .failed || call.status == .denied ? HarnessTheme.danger : .primary)
                  .textSelection(.enabled)
                  .frame(maxWidth: .infinity, alignment: .leading)
              }
              .frame(maxHeight: call.output.count > 400 ? 180 : nil)
              .padding(8)
              .background(HarnessTheme.canvasBackground(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
          }

          if isPendingApproval {
            HStack(spacing: 10) {
              Button("拒绝", role: .destructive) {
                onApprove(false)
              }
              .font(.caption.weight(.medium))
              .buttonStyle(.bordered)

              Button("批准执行") {
                onApprove(true)
              }
              .font(.caption.weight(.semibold))
              .buttonStyle(.borderedProminent)
            }
            .padding(.top, 2)
          }
        }
        .padding(.leading, 18)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .background(
      HarnessTheme.elevatedSurface(scheme),
      in: RoundedRectangle(cornerRadius: 14, style: .continuous)
    )
    .overlay {
      if isPendingApproval {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(HarnessTheme.warning.opacity(0.45), lineWidth: 1)
      }
    }
  }
}

// MARK: - Collapsible Workspace Plan Bar

struct WorkspacePlanBar: View {
  @Environment(\.colorScheme) private var scheme
  let items: [HarnessPlanItem]
  var onToggleItem: ((String) -> Void)? = nil
  var onToggleExpand: (() -> Void)? = nil
  @State private var expanded = false

  private var doneCount: Int {
    items.filter { $0.status == .done }.count
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Button {
        Haptics.tap()
        withAnimation(.easeOut(duration: 0.18)) {
          expanded.toggle()
        }
        onToggleExpand?()
      } label: {
        HStack(spacing: 8) {
          Text("执行计划")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
          Text("\(doneCount)/\(items.count)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
          if !expanded, let current = items.first(where: { $0.status == .inProgress }) ?? items.first(where: { $0.status == .pending }) {
            Text("· \(current.title)")
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer()
          Image(systemName: expanded ? "chevron.down" : "chevron.up")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if expanded {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(items) { item in
            Button {
              onToggleItem?(item.id)
            } label: {
              HStack(spacing: 8) {
                Circle()
                  .fill(statusColor(item.status))
                  .frame(width: 6, height: 6)
                Text(item.title)
                  .font(.caption)
                  .foregroundStyle(item.status == .done ? .secondary : .primary)
                  .strikethrough(item.status == .done)
                Spacer()
                Text(statusText(item.status))
                  .font(.caption2)
                  .foregroundStyle(.tertiary)
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .nativeGlass(
      in: RoundedRectangle(cornerRadius: 18, style: .continuous),
      interactive: false
    )
  }

  private func statusColor(_ status: HarnessPlanItem.Status) -> Color {
    switch status {
    case .done: HarnessTheme.success
    case .inProgress: HarnessTheme.accent
    case .pending: .secondary.opacity(0.45)
    }
  }

  private func statusText(_ status: HarnessPlanItem.Status) -> String {
    switch status {
    case .done: "已完成"
    case .inProgress: "进行中"
    case .pending: "待开始"
    }
  }
}

// MARK: - Claude / ChatGPT iOS-Style Left Slide-Over Sessions Sidebar

struct SessionsSidebarView: View {
  @Environment(\.colorScheme) private var scheme
  let controller: HarnessController
  let onDismiss: () -> Void
  let onOpenSettings: () -> Void

  @State private var searchText = ""
  @State private var searchResults: [HarnessSessionRecord] = []
  @State private var isSearchingDB = false
  @State private var renamingSession: HarnessSessionRecord?
  @State private var renameDraft = ""
  @State private var showClearAllConfirm = false
  @FocusState private var searchFocused: Bool

  private enum SessionBucket: String, Identifiable {
    case pinned = "已置顶"
    case today = "今天"
    case yesterday = "昨天"
    case last7Days = "最近 7 天"
    case last30Days = "最近 30 天"
    case older = "更早"

    var id: String { rawValue }
  }

  private struct SessionSectionGroup: Identifiable {
    let bucket: SessionBucket
    let items: [HarnessSessionRecord]
    var id: String { bucket.id }
  }

  private var trimmedQuery: String {
    searchText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var isSearching: Bool {
    !trimmedQuery.isEmpty
  }

  private var displayedGroups: [SessionSectionGroup] {
    let source = controller.sessions.filter { $0.userTurnCount > 0 || $0.id == controller.activeSession.id }
    let cal = Calendar.current
    let now = Date()
    let startOfToday = cal.startOfDay(for: now)
    let sevenDaysAgo = cal.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday
    let thirtyDaysAgo = cal.date(byAdding: .day, value: -30, to: startOfToday) ?? startOfToday

    var pinned: [HarnessSessionRecord] = []
    var today: [HarnessSessionRecord] = []
    var yesterday: [HarnessSessionRecord] = []
    var week: [HarnessSessionRecord] = []
    var month: [HarnessSessionRecord] = []
    var older: [HarnessSessionRecord] = []

    for item in source {
      if item.isPinned {
        pinned.append(item)
      } else if cal.isDateInToday(item.updatedAt) {
        today.append(item)
      } else if cal.isDateInYesterday(item.updatedAt) {
        yesterday.append(item)
      } else if item.updatedAt >= sevenDaysAgo {
        week.append(item)
      } else if item.updatedAt >= thirtyDaysAgo {
        month.append(item)
      } else {
        older.append(item)
      }
    }

    let ordered: [(SessionBucket, [HarnessSessionRecord])] = [
      (.pinned, pinned),
      (.today, today),
      (.yesterday, yesterday),
      (.last7Days, week),
      (.last30Days, month),
      (.older, older),
    ]
    return ordered.compactMap { bucket, items in
      items.isEmpty ? nil : SessionSectionGroup(bucket: bucket, items: items)
    }
  }

  private var trueTotalCount: Int {
    max(controller.totalSessionCount, controller.sessions.count)
  }

  var body: some View {
    List {
      if isSearching {
        Text("搜索结果（\(searchResults.count)）")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .padding(.top, 4)
          .padding(.bottom, 2)
          .padding(.horizontal, 12)
          .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)

        if isSearchingDB {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在搜索全部历史会话…")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)
        } else if searchResults.isEmpty {
          Text("未找到匹配「\(trimmedQuery)」的会话")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.vertical, 12)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } else {
          ForEach(searchResults) { item in
            sessionRow(item, showSnippet: true)
          }
        }
      } else if displayedGroups.isEmpty {
        VStack(spacing: 6) {
          Text("暂无历史会话")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
          Text("发出第一条指令后，会话会自动保存在这里")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
      } else {
        ForEach(displayedGroups) { group in
          // Render section label as a non-sticky row so it scrolls smoothly into `.softScrollEdges()`
          // instead of floating transparently over blurred rows underneath the Liquid Glass search bar.
          HStack(spacing: 4) {
            if group.bucket == .pinned {
              Image(systemName: "pin.fill")
                .font(.system(size: 9, weight: .semibold))
            }
            Text(group.bucket.rawValue)
          }
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .padding(.top, group.id == displayedGroups.first?.id ? 4 : 14)
          .padding(.bottom, 2)
          .padding(.horizontal, 12)
          .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)

          ForEach(group.items) { item in
            sessionRow(item, showSnippet: false)
          }
        }

        if controller.hasMoreSessions {
          Button {
            Haptics.tap()
            Task { await controller.loadMoreSessions() }
          } label: {
            HStack {
              Spacer()
              Text("加载更多历史会话（共 \(trueTotalCount) 条）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
              Spacer()
            }
            .padding(.vertical, 8)
          }
          .buttonStyle(.plain)
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)
        }
      }
    }
    .listStyle(.plain)
    .environment(\.defaultMinListRowHeight, 36)
    .scrollContentBackground(.hidden)
    .scrollDismissesKeyboard(.interactively)
    .softScrollEdges()
    .safeAreaInset(edge: .top, spacing: 0) {
      // Native iOS 26/27 Floating Liquid Glass Search + New Chat Chrome
      LiquidGlassGroup(spacing: 8) {
        HStack(spacing: 8) {
          HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
              .font(.subheadline.weight(.medium))
              .foregroundStyle(.secondary)
            TextField("搜索对话", text: $searchText)
              .font(.subheadline)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .focused($searchFocused)
              .submitLabel(.search)
            if !searchText.isEmpty {
              Button {
                Haptics.tap()
                searchText = ""
                searchResults = []
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.subheadline)
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
              .accessibilityLabel("清除搜索")
            }
          }
          .padding(.horizontal, 13)
          .frame(height: 40)
          .nativeGlass(in: Capsule(), interactive: true)

          Button {
            guard !controller.sessionActionInFlight else { return }
            Haptics.tap()
            searchFocused = false
            Task {
              await controller.startNewSession()
              onDismiss()
            }
          } label: {
            Image(systemName: "square.and.pencil")
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.primary)
              .frame(width: 40, height: 40)
              .contentShape(Circle())
          }
          .buttonStyle(.plain)
          .nativeGlass(in: Circle(), interactive: true)
          .disabled(controller.sessionActionInFlight)
          .accessibilityLabel("新建对话")
          .accessibilityIdentifier("drawer.newSession")
        }
      }
      .padding(.horizontal, 12)
      .padding(.top, 12)
      .padding(.bottom, 8)
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      // Native iOS 26/27 Floating Liquid Glass Footer Pill + Controls
      LiquidGlassGroup(spacing: 8) {
        HStack(spacing: 8) {
          Button {
            Haptics.tap()
            searchFocused = false
            onOpenSettings()
          } label: {
            HStack(spacing: 9) {
              Circle()
                .fill(controller.hasKey ? HarnessTheme.success : HarnessTheme.warning)
                .frame(width: 8, height: 8)
              VStack(alignment: .leading, spacing: 1) {
                Text(controller.activeProvider.name)
                  .font(.footnote.weight(.semibold))
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                Text(controller.activeModelDisplay)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
              }
              Spacer(minLength: 4)
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .contentShape(Capsule())
          }
          .buttonStyle(.plain)
          .nativeGlass(in: Capsule(), interactive: true)

          if trueTotalCount > 0 {
            Menu {
              Button {
                Haptics.tap()
                searchFocused = false
                onOpenSettings()
              } label: {
                Label("打开设置", systemImage: "gearshape")
              }

              Divider()

              Button(role: .destructive) {
                Haptics.tap()
                showClearAllConfirm = true
              } label: {
                Label("清空全部会话（含置顶）", systemImage: "trash")
              }
            } label: {
              Image(systemName: "ellipsis")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
            }
            .nativeGlass(in: Circle(), interactive: true)
            .accessibilityLabel("更多会话操作")
          }

          Button {
            Haptics.tap()
            searchFocused = false
            onOpenSettings()
          } label: {
            Image(systemName: "gearshape")
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.primary)
              .frame(width: 44, height: 44)
              .contentShape(Circle())
          }
          .buttonStyle(.plain)
          .nativeGlass(in: Circle(), interactive: true)
          .accessibilityLabel("设置")
        }
      }
      .padding(.horizontal, 12)
      .padding(.top, 8)
      .padding(.bottom, 12)
    }
    .task(id: searchText) {
      let q = trimmedQuery
      guard !q.isEmpty else {
        searchResults = []
        isSearchingDB = false
        return
      }
      isSearchingDB = true
      try? await Task.sleep(for: .milliseconds(160))
      guard !Task.isCancelled else { return }
      let hits = await controller.searchSessions(query: q)
      guard !Task.isCancelled else { return }
      searchResults = hits
      isSearchingDB = false
    }
    .alert("重命名会话", isPresented: Binding(
      get: { renamingSession != nil },
      set: { if !$0 { renamingSession = nil } }
    )) {
      TextField("输入新标题", text: $renameDraft)
      Button("保存") {
        guard let target = renamingSession else { return }
        let title = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingSession = nil
        guard !title.isEmpty else { return }
        Haptics.success()
        Task {
          await controller.renameSession(target.id, title: title)
          if isSearching {
            searchResults = await controller.searchSessions(query: trimmedQuery)
          }
        }
      }
      Button("取消", role: .cancel) {
        renamingSession = nil
      }
    } message: {
      Text("手动重命名后不会被自动标题覆盖，且不会改变原排序时间。")
    }
    .confirmationDialog(
      "确定清空全部会话？",
      isPresented: $showClearAllConfirm,
      titleVisibility: .visible
    ) {
      Button("清空全部 \(trueTotalCount) 条（含置顶）", role: .destructive) {
        Haptics.warning()
        searchText = ""
        searchResults = []
        Task { await controller.deleteAllSessions() }
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("将永久删除全部 \(trueTotalCount) 条已保存的对话记录（包含已置顶会话），且无法撤销。")
    }
  }

  private func sessionRow(_ item: HarnessSessionRecord, showSnippet: Bool) -> some View {
    let isActive = item.id == controller.activeSession.id
    return Button {
      guard !controller.sessionActionInFlight else { return }
      searchFocused = false
      if isActive {
        onDismiss()
      } else {
        Task {
          await controller.openSession(item)
          onDismiss()
        }
      }
    } label: {
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(item.title)
            .font(.subheadline.weight(isActive ? .semibold : .regular))
            .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.88))
            .lineLimit(1)
          Spacer(minLength: 4)
          if item.forkedFromTitle != nil {
            Image(systemName: "arrow.triangle.branch")
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.tertiary)
          }
          if item.isPinned && isSearching {
            Image(systemName: "pin.fill")
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.tertiary)
          }
        }
        if showSnippet {
          let snippet = matchedSnippet(for: item, query: trimmedQuery)
          if !snippet.isEmpty {
            Text(snippet)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        isActive ? Color.primary.opacity(scheme == .dark ? 0.14 : 0.08) : Color.clear,
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(controller.sessionActionInFlight)
    .accessibilityAddTraits(isActive ? .isSelected : [])
    .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 1, trailing: 10))
    .listRowBackground(Color.clear)
    .listRowSeparator(.hidden)
    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
      Button(role: .destructive) {
        deleteSessionById(item.id)
      } label: {
        Label("删除", systemImage: "trash")
      }

      Button {
        togglePinById(item.id)
      } label: {
        Label(item.isPinned ? "取消置顶" : "置顶", systemImage: item.isPinned ? "pin.slash" : "pin")
      }
      .tint(.orange)
    }
    .contextMenu {
      Button {
        togglePinById(item.id)
      } label: {
        Label(item.isPinned ? "取消置顶" : "置顶会话", systemImage: item.isPinned ? "pin.slash" : "pin")
      }

      Button {
        Haptics.tap()
        renameDraft = item.title
        renamingSession = item
      } label: {
        Label("重命名", systemImage: "pencil")
      }

      Divider()

      Button(role: .destructive) {
        deleteSessionById(item.id)
      } label: {
        Label("删除会话", systemImage: "trash")
      }
    }
  }

  private func matchedSnippet(for item: HarnessSessionRecord, query: String) -> String {
    if let turn = item.turns.first(where: { $0.text.localizedCaseInsensitiveContains(query) }) {
      return turn.text.replacingOccurrences(of: "\n", with: " ")
    }
    return item.lastMessagePreview
  }

  private func deleteSessionById(_ id: String) {
    guard !controller.sessionActionInFlight else { return }
    Haptics.tap()
    searchResults.removeAll { $0.id == id }
    Task { await controller.deleteSession(id) }
  }

  private func togglePinById(_ id: String) {
    Task {
      await controller.togglePinSession(id)
      if isSearching {
        searchResults = await controller.searchSessions(query: trimmedQuery)
      }
    }
  }
}

// MARK: - Model & Harness Mode Sheet

struct HarnessModeSheet: View {
  @Environment(\.dismiss) private var dismiss
  let controller: HarnessController

  @State private var promptDraft: String = ""
  @State private var showPromptEditor = false

  var body: some View {
    NavigationStack {
      Form {
        Section {
          if controller.providers.count > 1 {
            Picker(
              "服务商",
              selection: Binding(
                get: { controller.activeProviderID },
                set: { controller.selectProvider(id: $0) }
              )
            ) {
              ForEach(controller.providers) { p in
                Text(p.name).tag(p.id)
              }
            }
          } else {
            HStack {
              Text("服务商")
              Spacer()
              Text(controller.activeProvider.name)
                .foregroundStyle(.secondary)
            }
          }

          NavigationLink {
            ProviderModelPickerView(controller: controller)
          } label: {
            HStack {
              Text("当前模型")
              Spacer()
              Text(
                controller.activeProvider.selectedModel.isEmpty
                  ? "去选择或拉取"
                  : HarnessController.shortModelDisplay(controller.activeSession.model)
              )
              .font(.subheadline.monospaced())
              .foregroundStyle(.secondary)
              .lineLimit(1)
            }
          }
          .accessibilityIdentifier("mode.models")

          Picker(
            "推理强度",
            selection: Binding(
              get: { controller.activeSession.reasoningEffort },
              set: {
                controller.updateSessionModel(
                  model: controller.activeSession.model,
                  reasoningEffort: $0
                )
              }
            )
          ) {
            ForEach(HarnessReasoningEffort.allCases) { eff in
              Text(eff.title).tag(eff)
            }
          }
        } header: {
          Text("模型与服务商")
        } footer: {
          Text(
            controller.hasKey
              ? "已连接 \(controller.activeProvider.name)（\(controller.activeProvider.apiProtocol.shortName) 协议），支持从 /v1/models 动态拉取并切换任意模型。"
              : "尚未配置当前服务商的 API 密钥，请前往「设置」添加密钥或切换本地模型服务。"
          )
        }

        Section {
          Picker(
            "权限档位",
            selection: Binding(
              get: { controller.activePermissionPreset },
              set: { preset in Task { await controller.switchPermissionPreset(preset) } }
            )
          ) {
            ForEach(controller.availablePermissionOptions) { opt in
              Text(HarnessController.permissionLabel(for: opt.id)).tag(opt.id)
            }
          }
        } header: {
          Text("DSH 权限档位")
        } footer: {
          Text(HarnessController.permissionDescription(for: controller.activePermissionPreset))
        }

        Section("工作区与插件") {
          NavigationLink {
            DSHPluginManagerView(controller: controller)
          } label: {
            HStack {
              Text("DSH 插件与 MCP 管理")
              Spacer()
              let active = controller.plugins.filter(\.enabled).count
              Text(controller.plugins.isEmpty ? "待启动" : "\(active) / \(controller.plugins.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }
          .accessibilityIdentifier("mode.plugins")

          NavigationLink {
            DSHWorkspaceDrawerView(controller: controller, embeddedInNavigation: true)
          } label: {
            HStack {
              Text("本机工作区文件")
              Spacer()
              let count = DSHExtensionHub.shared.listWorkspaceFiles().count
              Text(count == 0 ? "空" : "\(count) 个")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }
          .accessibilityIdentifier("mode.workspace")

          if let cp = controller.projections.contextPressure {
            HStack {
              Text("上下文窗口")
              Spacer()
              Text("\(cp.usedTokens) / \(cp.maxTokens) (\(Int(cp.ratio * 100))%)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }

          Button("压缩上下文（/compact）") {
            Haptics.tap()
            dismiss()
            Task { await controller.runSlashCommand("/compact") }
          }
        }

        Section("当前会话与 DSH 日志") {
          HStack {
            Text("对话轮次")
              .foregroundStyle(.secondary)
            Spacer()
            Text("\(controller.activeSession.userTurnCount) 轮")
              .monospacedDigit()
          }
          HStack {
            Text("累计 Token")
              .foregroundStyle(.secondary)
            Spacer()
            Text("\(controller.activeSession.totalTokens)")
              .monospacedDigit()
          }
          NavigationLink {
            DSHEventLogView(rawEventsJSON: controller.activeSession.rawEventsJSON)
          } label: {
            HStack {
              Text("DSH 会话事件日志")
              Spacer()
              Text("\(DSHEventLogView.eventCount(controller.activeSession.rawEventsJSON)) 条")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }
          .accessibilityIdentifier("mode.events")
          if !controller.activeSession.turns.isEmpty && !controller.isRunning {
            Button("从当前节点创建分支（Fork）") {
              Task {
                await controller.forkSession()
                dismiss()
              }
            }
          }
          Button(showPromptEditor ? "收起系统提示词" : "编辑本会话系统提示词") {
            promptDraft = controller.activeSession.systemPrompt
            withAnimation { showPromptEditor.toggle() }
          }
          if showPromptEditor {
            TextEditor(text: $promptDraft)
              .frame(minHeight: 88)
              .font(.footnote)
            Button("应用系统提示词") {
              controller.updateSessionSystemPrompt(promptDraft)
              withAnimation { showPromptEditor = false }
              Haptics.success()
            }
            .fontWeight(.medium)
          }
        }
      }
      .navigationTitle("会话配置")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("完成") {
            Haptics.tap()
            dismiss()
          }
          .fontWeight(.semibold)
          .accessibilityIdentifier("mode.done")
        }
      }
    }
  }
}

// MARK: - Authentic DSH Event-Sourced Log Inspector

struct DSHEventLogView: View {
  let rawEventsJSON: String
  @State private var expandedId: Int?

  struct Entry: Identifiable {
    let id: Int
    let seq: Int
    let type: String
    let detail: String
    let prettyJSON: String
  }

  static func eventCount(_ json: String) -> Int {
    guard let data = json.data(using: .utf8),
      let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else { return 0 }
    return list.count
  }

  private var entries: [Entry] {
    guard let data = rawEventsJSON.data(using: .utf8),
      let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else { return [] }
    return list.enumerated().map { idx, ev in
      let seq = ev["seq"] as? Int ?? idx
      let type = ev["type"] as? String ?? "unknown"
      let d = ev["data"] as? [String: Any] ?? [:]
      let detail: String
      switch type {
      case "turn/start":
        detail = "turn \(d["turn"] ?? 0)"
      case "step/start", "step/end":
        detail = "t\(d["turn"] ?? 0)·s\(d["step"] ?? 0)"
      case "turn/end":
        let kind = (d["reason"] as? [String: Any])?["kind"] as? String ?? ""
        detail = "t\(d["turn"] ?? 0) · \(kind)"
      case "request/header":
        let cfg = (d["header"] as? [String: Any])?["config"] as? [String: Any]
        let model = cfg?["model"] as? String ?? ""
        let shortModel = HarnessController.shortModelDisplay(model)
        let reason = d["reason"] as? String ?? ""
        detail = "\(shortModel) · \(reason)"
      case "tool/result":
        let msg = d["message"] as? [String: Any]
        let cid = msg?["toolCallId"] as? String ?? ""
        let isErr = msg?["isError"] as? Bool ?? false
        detail = "\(cid) · \(isErr ? "err" : "ok")"
      case "assistant/message":
        let blocks = (d["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        let types = blocks.compactMap { $0["type"] as? String }.joined(separator: ", ")
        detail = types.isEmpty ? "message" : types
      case "model/selection":
        detail = "\(d["provider"] ?? "")/\(d["model"] ?? "")"
      default:
        detail = ""
      }
      let pretty: String = {
        guard let prettyData = try? JSONSerialization.data(
          withJSONObject: ev, options: [.prettyPrinted, .sortedKeys]),
          let str = String(data: prettyData, encoding: .utf8)
        else { return "" }
        return str.count > 1200 ? String(str.prefix(1200)) + "\n…" : str
      }()
      return Entry(id: idx, seq: seq, type: type, detail: detail, prettyJSON: pretty)
    }
  }

  var body: some View {
    List {
      if entries.isEmpty {
        Text("当前会话尚未写入 DSH 事件。")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      } else {
        ForEach(entries) { item in
          VStack(alignment: .leading, spacing: 8) {
            Button {
              Haptics.tap()
              withAnimation(.easeOut(duration: 0.16)) {
                expandedId = (expandedId == item.id) ? nil : item.id
              }
            } label: {
              HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("#\(item.seq)")
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.tertiary)
                  .frame(width: 26, alignment: .trailing)
                Text(item.type)
                  .font(.caption.monospaced())
                  .foregroundStyle(Color.primary)
                  .lineLimit(1)
                Spacer(minLength: 6)
                if !item.detail.isEmpty {
                  Text(item.detail)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                }
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expandedId == item.id && !item.prettyJSON.isEmpty {
              Text(item.prettyJSON)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.leading, 34)
            }
          }
          .padding(.vertical, 1)
        }
      }
    }
    .listStyle(.insetGrouped)
    .navigationTitle("DSH 事件日志")
    .navigationBarTitleDisplayMode(.inline)
  }
}

// MARK: - Searchable /v1/models Picker + Custom Model Entry

struct ProviderModelPickerView: View {
  @Environment(\.dismiss) private var dismiss
  let controller: HarnessController

  @State private var searchText = ""
  @State private var customModelID = ""

  private var filteredModels: [String] {
    let models = controller.activeProvider.cachedModels
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if q.isEmpty { return models }
    return models.filter { $0.lowercased().contains(q) }
  }

  var body: some View {
    List {
      Section {
        HStack(spacing: 8) {
          TextField("手动输入模型 ID（如 gpt-5.4 / claude-sonnet-4）", text: $customModelID)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.subheadline.monospaced())
            .submitLabel(.done)
            .onSubmit { applyCustomModel() }

          Button("使用") {
            applyCustomModel()
          }
          .font(.subheadline.weight(.medium))
          .disabled(customModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      } header: {
        Text("自定义模型")
      } footer: {
        Text("如果服务商未开放 /v1/models，或你想直接指定某个最新模型 ID，可直接在此填入。")
      }

      Section {
        if controller.fetchingModels && controller.activeProvider.cachedModels.isEmpty {
          HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("正在从 /v1/models 拉取列表…")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
        } else if filteredModels.isEmpty {
          VStack(alignment: .leading, spacing: 8) {
            Text(
              controller.activeProvider.cachedModels.isEmpty
                ? "尚未拉取模型列表"
                : "没有匹配「\(searchText)」的模型"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)

            if controller.activeProvider.cachedModels.isEmpty {
              Button("立即拉取 /v1/models") {
                Haptics.tap()
                Task { await controller.fetchModels() }
              }
            }
          }
          .padding(.vertical, 4)
        } else {
          ForEach(filteredModels, id: \.self) { modelID in
            Button {
              Haptics.tap()
              controller.selectModelID(modelID)
              dismiss()
            } label: {
              HStack(spacing: 10) {
                Text(modelID)
                  .font(.subheadline.monospaced())
                  .foregroundStyle(.primary)
                  .lineLimit(2)
                Spacer()
                if controller.activeProvider.selectedModel == modelID
                  || controller.activeSession.model == modelID
                {
                  Image(systemName: "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(HarnessTheme.accent)
                }
              }
              .contentShape(Rectangle())
            }
            .tint(.primary)
          }
        }
      } header: {
        HStack {
          Text("\(controller.activeProvider.name) 模型列表")
          Spacer()
          if !controller.activeProvider.cachedModels.isEmpty {
            Text("\(filteredModels.count) / \(controller.activeProvider.cachedModels.count)")
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
      } footer: {
        if !controller.modelsFetchMessage.isEmpty {
          Text(controller.modelsFetchMessage)
            .foregroundStyle(controller.modelsFetchIsError ? HarnessTheme.warning : .secondary)
        }
      }
    }
    .listStyle(.insetGrouped)
    .navigationTitle("选择模型")
    .navigationBarTitleDisplayMode(.inline)
    .searchable(text: $searchText, prompt: "搜索模型 ID…")
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          Haptics.tap()
          Task { await controller.fetchModels() }
        } label: {
          if controller.fetchingModels {
            ProgressView().controlSize(.small)
          } else {
            Image(systemName: "arrow.clockwise")
          }
        }
        .disabled(controller.fetchingModels)
      }
    }
    .task {
      if controller.activeProvider.cachedModels.isEmpty
        && controller.providerCanRunLive(controller.activeProvider)
      {
        await controller.fetchModels()
      }
    }
  }

  private func applyCustomModel() {
    let trimmed = customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    Haptics.success()
    controller.selectModelID(trimmed)
    customModelID = ""
    dismiss()
  }
}
