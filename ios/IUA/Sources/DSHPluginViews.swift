import AgentCore
import DSHBridge
import SwiftUI

// MARK: - Slash Command Popup (1:1 ui-input-trigger + ui-commands)

struct DSHSlashCommandMenu: View {
  @Environment(\.colorScheme) private var scheme
  let query: String
  let commands: [HarnessCommandDescriptor]
  let onSelect: (HarnessCommandDescriptor) -> Void

  private var filtered: [HarnessCommandDescriptor] {
    let clean = query.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let token = clean.split(separator: " ").first.map(String.init) ?? ""
    if token.isEmpty { return commands }
    return commands.filter {
      $0.name.lowercased().contains(token) || $0.description.lowercased().contains(token)
    }
  }

  var body: some View {
    if !filtered.isEmpty {
      VStack(alignment: .leading, spacing: 0) {
        HStack {
          Text("斜杠命令")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
          Spacer()
          Text("\(filtered.count) 项")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.top, 9)
        .padding(.bottom, 5)

        Divider().foregroundStyle(HarnessTheme.hairline(scheme))

        ScrollView {
          VStack(alignment: .leading, spacing: 0) {
            ForEach(filtered) { cmd in
              Button {
                Haptics.tap()
                onSelect(cmd)
              } label: {
                VStack(alignment: .leading, spacing: 2) {
                  HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("/\(cmd.name)")
                      .font(.subheadline.monospaced().weight(.semibold))
                      .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(cmd.description)
                      .font(.caption)
                      .foregroundStyle(.secondary)
                      .lineLimit(1)
                  }
                  if let hint = cmd.inputHint, !hint.isEmpty {
                    Text(hint)
                      .font(.caption2.monospaced())
                      .foregroundStyle(.tertiary)
                      .lineLimit(1)
                  }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              if cmd.id != filtered.last?.id {
                Divider().padding(.leading, 14).foregroundStyle(HarnessTheme.hairline(scheme))
              }
            }
          }
        }
        .frame(maxHeight: 200)
      }
      .nativeGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), interactive: false)
      .accessibilityIdentifier("dsh.slashMenu")
    }
  }
}

// MARK: - Goal Bar (1:1 ui-goal)

struct DSHGoalBar: View {
  @Environment(\.colorScheme) private var scheme
  let goal: HarnessGoalState
  let onTogglePause: () -> Void
  let onClear: () -> Void

  private var phaseColor: Color {
    switch goal.phase {
    case "active": HarnessTheme.accent
    case "complete": HarnessTheme.success
    case "blocked": HarnessTheme.danger
    default: HarnessTheme.warning
    }
  }

  private var phaseText: String {
    switch goal.phase {
    case "active": "推进中"
    case "paused": "已暂停"
    case "blocked": "已阻塞"
    case "complete": "已完成"
    default: goal.phase
    }
  }

  var body: some View {
    HStack(spacing: 10) {
      Circle()
        .fill(phaseColor)
        .frame(width: 7, height: 7)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text("Goal · \(phaseText)")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(phaseColor)
          Text("轮次 \(goal.roundsStarted)/\(goal.maxGoalRounds)")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
        }
        Text(goal.objective)
          .font(.caption)
          .foregroundStyle(.primary)
          .lineLimit(1)
      }

      Spacer(minLength: 4)

      if goal.phase == "active" || goal.phase == "paused" || goal.phase == "blocked" {
        Button(goal.phase == "active" ? "暂停" : "继续") {
          Haptics.tap()
          onTogglePause()
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
      }

      Button {
        Haptics.tap()
        onClear()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.tertiary)
          .padding(4)
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .nativeGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), interactive: false)
    .accessibilityIdentifier("dsh.goalBar")
  }
}

// MARK: - Official DSH Approval Card (1:1 ui-approval + auto-review)

struct DSHApprovalCard: View {
  @Environment(\.colorScheme) private var scheme
  let prompt: HarnessApprovalPrompt
  let onDecision: (Bool) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Circle()
          .fill(HarnessTheme.warning)
          .frame(width: 7, height: 7)
        Text("工具执行审批 · \(prompt.toolName)")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
        Spacer()
      }

      if !prompt.displayReason.isEmpty {
        Text(prompt.displayReason)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack(spacing: 10) {
        Button {
          Haptics.warning()
          onDecision(false)
        } label: {
          Text("拒绝")
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)

        Button {
          Haptics.success()
          onDecision(true)
        } label: {
          Text("允许本次")
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
      }
    }
    .padding(14)
    .nativeGlass(
      in: RoundedRectangle(cornerRadius: 22, style: .continuous),
      tint: HarnessTheme.warning.opacity(0.14),
      interactive: false
    )
    .accessibilityIdentifier("dsh.approvalCard")
  }
}

// MARK: - Interactive User Questions & Plan Review Card (1:1 ui-user-questions + ui-plan)

struct DSHUserQuestionCard: View {
  @Environment(\.colorScheme) private var scheme
  let prompt: HarnessUserQuestionPrompt
  let onSubmit: ([[String: Any]]) -> Void
  let onCancel: () -> Void

  @State private var selections: [String: Set<String>] = [:]
  @State private var customInputs: [String: String] = [:]

  var body: some View {
    if prompt.isPlanReview, let q = prompt.questions.first {
      planReviewCard(q)
    } else {
      questionsCard
    }
  }

  private func planReviewCard(_ q: HarnessQuestionItem) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("计划审阅 · Plan Mode")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
        Spacer()
        Button("取消") {
          Haptics.tap()
          onCancel()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
      }

      if let detail = q.detail, !detail.isEmpty {
        ScrollView {
          MarkdownContentView(text: detail)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
        .padding(10)
        .background(HarnessTheme.canvasBackground(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      }

      TextField("可选：补充修改意见…", text: Binding(
        get: { customInputs[q.id] ?? "" },
        set: { customInputs[q.id] = $0 }
      ))
      .font(.footnote)
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(HarnessTheme.canvasBackground(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

      HStack(spacing: 10) {
        let rejectLabel = q.options.first(where: { $0.label != (q.approveLabel ?? "Approve") })?.label ?? "Keep planning"
        let approveLabel = q.approveLabel ?? q.options.first?.label ?? "Approve"

        Button {
          Haptics.tap()
          let feedback = (customInputs[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          var item: [String: Any] = ["id": q.id, "selected": [rejectLabel]]
          if !feedback.isEmpty { item["custom"] = feedback }
          onSubmit([item])
        } label: {
          Text("继续规划")
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)

        Button {
          Haptics.success()
          onSubmit([["id": q.id, "selected": [approveLabel]]])
        } label: {
          Text("批准并执行")
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
      }
    }
    .padding(14)
    .nativeGlass(
      in: RoundedRectangle(cornerRadius: 22, style: .continuous),
      tint: HarnessTheme.accent.opacity(0.08),
      interactive: false
    )
    .accessibilityIdentifier("dsh.planReviewCard")
  }

  private var questionsCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("需要你的确认")
          .font(.subheadline.weight(.semibold))
        Spacer()
        Button("跳过") {
          Haptics.tap()
          onCancel()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          ForEach(prompt.questions) { q in
            VStack(alignment: .leading, spacing: 6) {
              if let header = q.header, !header.isEmpty {
                Text(header)
                  .font(.caption2.weight(.semibold))
                  .foregroundStyle(.secondary)
              }
              Text(q.question)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)

              ForEach(q.options) { opt in
                let isSelected = selections[q.id]?.contains(opt.label) == true
                Button {
                  Haptics.tap()
                  var set = selections[q.id] ?? []
                  if q.multiSelect {
                    if set.contains(opt.label) { set.remove(opt.label) } else { set.insert(opt.label) }
                  } else {
                    set = [opt.label]
                  }
                  selections[q.id] = set
                } label: {
                  HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isSelected ? (q.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle") : (q.multiSelect ? "square" : "circle"))
                      .font(.subheadline)
                      .foregroundStyle(isSelected ? HarnessTheme.accent : .secondary)
                      .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                      Text(opt.label)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                      if let desc = opt.description, !desc.isEmpty {
                        Text(desc)
                          .font(.caption2)
                          .foregroundStyle(.secondary)
                      }
                    }
                    Spacer(minLength: 0)
                  }
                  .padding(.horizontal, 10)
                  .padding(.vertical, 7)
                  .background(
                    isSelected ? HarnessTheme.accent.opacity(0.10) : HarnessTheme.canvasBackground(scheme),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                  )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
              }

              TextField("其他自定义补充（可选）", text: Binding(
                get: { customInputs[q.id] ?? "" },
                set: { customInputs[q.id] = $0 }
              ))
              .font(.caption)
              .padding(.horizontal, 10)
              .padding(.vertical, 7)
              .background(HarnessTheme.canvasBackground(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
          }
        }
      }
      .frame(maxHeight: 240)

      Button {
        Haptics.success()
        let payload: [[String: Any]] = prompt.questions.map { q in
          let sel = Array(selections[q.id] ?? [])
          let custom = (customInputs[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          var item: [String: Any] = ["id": q.id, "selected": sel]
          if !custom.isEmpty { item["custom"] = custom }
          return item
        }
        onSubmit(payload)
      } label: {
        Text("提交回答")
          .font(.subheadline.weight(.semibold))
          .frame(maxWidth: .infinity)
          .padding(.vertical, 4)
      }
      .buttonStyle(.borderedProminent)
    }
    .padding(14)
    .nativeGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: false)
    .accessibilityIdentifier("dsh.questionCard")
  }
}

// MARK: - Official Cordis Plugin Manager (1:1 ui-plugin-manager)

struct DSHPluginManagerView: View {
  @Bindable var controller: HarnessController
  @State private var hub = DSHExtensionHub.shared
  @State private var showAddMCP = false
  @State private var showAddSkill = false

  private let categoryOrder: [(id: String, title: String)] = [
    ("planning", "规划与目标"),
    ("interaction", "交互与风控"),
    ("tools", "工具与扩展"),
    ("compaction", "上下文与压缩"),
    ("multi-agent", "多智能体与团队"),
    ("guard", "运行时守卫"),
    ("context", "环境上下文"),
  ]

  var body: some View {
    Form {
      Section {
        HStack {
          Text("已加载官方插件包")
          Spacer()
          let enabled = controller.plugins.filter(\.enabled).count
          Text("\(enabled) / \(controller.plugins.count)")
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        VStack(alignment: .leading, spacing: 4) {
          Text("当前可用斜杠命令")
            .font(.subheadline)
          let cmdStr = controller.projections.commands.map { "/\($0.name)" }.joined(separator: "  ")
          Text(cmdStr.isEmpty ? "无" : cmdStr)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        .padding(.vertical, 2)
        if let cp = controller.projections.contextPressure {
          HStack {
            Text("上下文占用")
            Spacer()
            Text("\(cp.usedTokens) / \(cp.maxTokens) (\(Int(cp.ratio * 100))%)")
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
      } header: {
        Text("Cordis 运行时总览")
      } footer: {
        Text("以下均为未修改的上游 DeepSeek Harness 原生 Cordis 插件，支持实时热挂载与卸载。")
      }

      Section {
        Toggle(
          isOn: Binding(
            get: { hub.iphoneDevicePluginEnabled },
            set: { val in
              Haptics.tap()
              hub.setIPhoneDevicePluginEnabled(val)
              Task { await controller.attachRuntimeIfPossible() }
            }
          )
        ) {
          VStack(alignment: .leading, spacing: 3) {
            Text("iPhone 本机操控插件 (CoreDevice + EventKit)")
              .font(.subheadline.weight(.medium))
            Text("通过统一的 iua_run_code 工具挂载 DevicesApp 深层无障碍树、精确坐标 HID 触控与多模态截屏，并附带本机日历/提醒。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .padding(.vertical, 2)
        }
      } header: {
        Text("TapSeek 本机设备插件")
      }

      Section {
        ForEach(hub.mcpServers) { srv in
          HStack {
            VStack(alignment: .leading, spacing: 3) {
              Text(srv.name)
                .font(.subheadline.weight(.medium))
              Text(srv.url)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
              Text(srv.lastStatus)
                .font(.caption)
                .foregroundStyle(srv.lastStatus.hasPrefix("已连接") ? HarnessTheme.success : .secondary)
            }
            Spacer()
            Toggle(
              "",
              isOn: Binding(
                get: { srv.enabled },
                set: { val in
                  Task {
                    await hub.toggleMCPServer(id: srv.id, enabled: val)
                    await controller.attachRuntimeIfPossible()
                  }
                }
              )
            )
            .labelsHidden()
          }
          .swipeActions(edge: .trailing) {
            Button("删除", role: .destructive) {
              hub.removeMCPServer(id: srv.id)
              Task { await controller.attachRuntimeIfPossible() }
            }
          }
        }

        HStack {
          Button("添加 HTTP/SSE MCP 服务器") {
            Haptics.tap()
            showAddMCP = true
          }
          Spacer()
          if !hub.mcpServers.isEmpty {
            Button("刷新工具") {
              Haptics.tap()
              Task {
                await hub.refreshAllMCPServers()
                await controller.attachRuntimeIfPossible()
              }
            }
            .font(.footnote)
          }
        }
      } header: {
        Text("外部 MCP 服务器（Streamable HTTP）")
      } footer: {
        Text("连接任意支持 Streamable HTTP / JSON-RPC 的 MCP 服务，其工具会自动注册到本机 DeepSeek Harness 中。")
      }

      Section {
        ForEach(hub.skills) { sk in
          VStack(alignment: .leading, spacing: 3) {
            Text(sk.name)
              .font(.subheadline.monospaced().weight(.medium))
            Text(sk.description)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .swipeActions(edge: .trailing) {
            Button("删除", role: .destructive) {
              hub.deleteSkill(name: sk.name)
              Task { await controller.attachRuntimeIfPossible() }
            }
          }
        }
        Button("新建本机 Skill") {
          Haptics.tap()
          showAddSkill = true
        }
      } header: {
        Text("本机 Skills（@deepseek-ai/dsh-skill）")
      }

      ForEach(categoryOrder, id: \.id) { cat in
        let items = controller.plugins.filter { $0.category == cat.id }
        if !items.isEmpty {
          Section(cat.title) {
            ForEach(items) { plugin in
              Toggle(
                isOn: Binding(
                  get: { plugin.enabled },
                  set: { newValue in
                    Haptics.tap()
                    Task { await controller.togglePlugin(id: plugin.id, enabled: newValue) }
                  }
                )
              ) {
                VStack(alignment: .leading, spacing: 3) {
                  Text(plugin.title)
                    .font(.subheadline.weight(.medium))
                  Text(plugin.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                  Text(plugin.packageName)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 2)
              }
            }
          }
        }
      }
    }
    .navigationTitle("DSH 插件与 MCP 管理")
    .navigationBarTitleDisplayMode(.inline)
    .sheet(isPresented: $showAddMCP) {
      AddMCPServerSheet { name, url, token in
        Task {
          await hub.addMCPServer(name: name, url: url, bearerToken: token)
          await controller.attachRuntimeIfPossible()
        }
      }
    }
    .sheet(isPresented: $showAddSkill) {
      AddMobileSkillSheet { name, desc, content in
        hub.saveSkill(name: name, description: desc, content: content)
        Task { await controller.attachRuntimeIfPossible() }
      }
    }
  }
}

private struct AddMCPServerSheet: View {
  @Environment(\.dismiss) private var dismiss
  let onSave: (String, String, String) -> Void
  @State private var name = ""
  @State private var url = ""
  @State private var token = ""

  var body: some View {
    NavigationStack {
      Form {
        TextField("名称（例如 iua-mac）", text: $name)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        TextField("HTTP/SSE 地址（https://…/mcp）", text: $url)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
          .font(.callout.monospaced())
        SecureField("可选：Bearer Token", text: $token)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
      }
      .navigationTitle("添加 MCP 服务器")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("添加") {
            onSave(name, url, token)
            dismiss()
          }
          .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || url.trimmingCharacters(in: .whitespaces).isEmpty)
        }
      }
    }
  }
}

private struct AddMobileSkillSheet: View {
  @Environment(\.dismiss) private var dismiss
  let onSave: (String, String, String) -> Void
  @State private var name = ""
  @State private var description = ""
  @State private var content = ""

  var body: some View {
    NavigationStack {
      Form {
        TextField("技能名（kebab-case，例如 daily-brief）", text: $name)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .font(.callout.monospaced())
        TextField("简短描述", text: $description)
        Section("技能正文（Markdown）") {
          TextEditor(text: $content)
            .frame(minHeight: 180)
            .font(.callout)
        }
      }
      .navigationTitle("新建 Skill")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("保存") {
            onSave(name, description, content)
            dismiss()
          }
          .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || content.trimmingCharacters(in: .whitespaces).isEmpty)
        }
      }
    }
  }
}

// MARK: - Right Workspace & Context Drawer (1:1 ui-sidebar-right + ui-sidebar-files + ui-session-status)

struct DSHWorkspaceDrawerView: View {
  @Environment(\.dismiss) private var dismiss
  @Bindable var controller: HarnessController
  var embeddedInNavigation: Bool = false
  @State private var hub = DSHExtensionHub.shared
  @State private var files: [DSHExtensionHub.WorkspaceFileItem] = []

  var body: some View {
    if embeddedInNavigation {
      workspaceList
    } else {
      NavigationStack {
        workspaceList
          .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
              Button("完成") { dismiss() }
                .fontWeight(.semibold)
            }
          }
      }
    }
  }

  private var workspaceList: some View {
    List {
        Section("上下文与会话状态") {
          HStack {
            Text("Plan 模式")
            Spacer()
            Text((controller.projections.planMode.active || controller.projections.planMode.pending) ? "已开启" : "关闭")
              .foregroundStyle((controller.projections.planMode.active || controller.projections.planMode.pending) ? HarnessTheme.accent : .secondary)
          }
          HStack {
            Text("权限档位")
            Spacer()
            Text(HarnessController.permissionLabel(for: controller.activePermissionPreset))
              .foregroundStyle(.secondary)
          }
          if let cp = controller.projections.contextPressure {
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text("上下文窗口")
                Spacer()
                Text("\(cp.usedTokens) / \(cp.maxTokens) (\(Int(cp.ratio * 100))%)")
                  .font(.caption.monospacedDigit())
                  .foregroundStyle(.secondary)
              }
              ProgressView(value: cp.ratio)
                .tint(cp.ratio > 0.8 ? HarnessTheme.warning : HarnessTheme.accent)
            }
          }
          Button("手动压缩上下文（/compact）") {
            Haptics.tap()
            dismiss()
            Task { await controller.runSlashCommand("/compact") }
          }
        }

        if let goal = controller.projections.goal {
          Section("当前 Goal") {
            VStack(alignment: .leading, spacing: 4) {
              Text(goal.objective)
                .font(.subheadline.weight(.medium))
              Text("阶段：\(goal.phase) · 轮次 \(goal.roundsStarted)/\(goal.maxGoalRounds)")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }

        if !controller.activeSession.planItems.isEmpty {
          Section("任务清单（todo_write）") {
            ForEach(controller.activeSession.planItems) { item in
              HStack(spacing: 8) {
                Image(systemName: item.status == .done ? "checkmark.circle.fill" : (item.status == .inProgress ? "circle.inset.filled" : "circle"))
                  .foregroundStyle(item.status == .done ? HarnessTheme.success : (item.status == .inProgress ? HarnessTheme.accent : .secondary))
                Text(item.title)
                  .font(.subheadline)
              }
            }
          }
        }

        Section("本机工作区文件") {
          if files.isEmpty {
            Text("暂无工作区文件")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            ForEach(files) { file in
              NavigationLink {
                WorkspaceFilePreviewView(file: file)
              } label: {
                HStack {
                  Text(file.name)
                    .font(.subheadline.monospaced())
                  Spacer()
                  Text("\(file.size) B")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                }
              }
            }
          }
        }

        Section("已挂载插件与 MCP") {
          NavigationLink {
            DSHPluginManagerView(controller: controller)
          } label: {
            HStack {
              Text("插件、MCP 与 Skills")
                .lineLimit(1)
              Spacer()
              let active = controller.plugins.filter(\.enabled).count
              Text("\(active) 插件 · \(hub.discoveredMCPTools.count) MCP")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
      }
      .navigationTitle("工作区")
      .navigationBarTitleDisplayMode(.inline)
      .onAppear {
        files = hub.listWorkspaceFiles()
      }
  }
}

private struct WorkspaceFilePreviewView: View {
  let file: DSHExtensionHub.WorkspaceFileItem
  @State private var content = ""

  var body: some View {
    ScrollView {
      Text(content.isEmpty ? "（空文件或二进制文件）" : content)
        .font(.caption.monospaced())
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
    .navigationTitle(file.name)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("复制") {
          UIPasteboard.general.string = content
          Haptics.success()
        }
        .disabled(content.isEmpty)
      }
    }
    .onAppear {
      content = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
    }
  }
}
