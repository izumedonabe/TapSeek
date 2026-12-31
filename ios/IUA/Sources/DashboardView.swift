import AgentCore
import DSHBridge
import PhotosUI
import SwiftUI
import UIKit

/// Primary DeepSeek Harness workspace inspired by Alma's calm, conversation-first minimalism
/// and native iOS 26/27 Liquid Glass floating chrome.
struct DashboardView: View {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage(AgentPiPHUD.autoEnableDefaultsKey) private var pipSubtitleEnabled = false
  @AppStorage(AppIconPreference.storageKey) private var appIconRaw = AppIconPreference.standard.rawValue
  @State private var controller = HarnessController.shared
  @State private var bridgeMonitor = AgentBridgeMonitor.shared
  @State private var composerText = ""
  @State private var selectedPhotoItems: [PhotosPickerItem] = []
  @State private var attachedImages: [Data] = []
  @State private var editingTurnId: UUID?
  @State private var showSessions = false
  @State private var showModeSheet = false
  @State private var showSettings = false
  @State private var lastDataSourceRevision = AppleDataSourceManager.shared.policyRevision
  @State private var scrollToBottomTick = 0
  @GestureState private var drawerDragOffset: CGFloat = 0
  @FocusState private var composerFocused: Bool

  private var trimmedComposer: String {
    composerText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func drawerProgress(for width: CGFloat) -> CGFloat {
    guard width > 0 else { return showSessions ? 1 : 0 }
    if showSessions {
      return min(1, max(0, 1 + min(0, drawerDragOffset) / width))
    } else {
      return min(1, max(0, max(0, drawerDragOffset) / width))
    }
  }

  private func openSessionsDrawer() {
    composerFocused = false
    withAnimation(reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.30, dampingFraction: 0.88)) {
      showSessions = true
    }
  }

  private func closeSessionsDrawer() {
    withAnimation(reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.28, dampingFraction: 0.90)) {
      showSessions = false
    }
  }

  var body: some View {
    GeometryReader { geo in
      let drawerWidth = min(geo.size.width * 0.82, 324)
      let progress = drawerProgress(for: drawerWidth)

      ZStack(alignment: .leading) {
        mainNavigationStack
          .offset(x: progress * drawerWidth)
          .allowsHitTesting(!showSessions)
          .accessibilityHidden(showSessions)

        if progress > 0.005 {
          Button {
            Haptics.tap()
            closeSessionsDrawer()
          } label: {
            Color.black.opacity(0.24 * progress)
              .ignoresSafeArea()
          }
          .buttonStyle(.plain)
          .offset(x: progress * drawerWidth)
          .accessibilityLabel("关闭会话列表")
          .accessibilityIdentifier("sessions.close")
        }

        if showSessions || progress > 0.005 {
          SessionsSidebarView(
            controller: controller,
            onDismiss: { closeSessionsDrawer() },
            onOpenSettings: {
              closeSessionsDrawer()
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                showSettings = true
              }
            }
          )
          .frame(width: drawerWidth)
          .background(HarnessTheme.canvasBackground(scheme).ignoresSafeArea())
          .shadow(color: .black.opacity(0.16 * progress), radius: 22, x: 4, y: 0)
          .offset(x: (progress - 1) * drawerWidth)
        }
      }
      .coordinateSpace(name: "dashboard.drawer")
      .simultaneousGesture(
        DragGesture(minimumDistance: 20, coordinateSpace: .named("dashboard.drawer"))
          .updating($drawerDragOffset) { value, state, _ in
            guard !showSettings && !showModeSheet else { return }
            let dx = value.translation.width
            let dy = value.translation.height
            // Horizontal directional lock: never hijack vertical scrolling.
            guard abs(dx) > abs(dy) * 1.6, abs(dx) > 12 else { return }
            if showSessions {
              // When open, only start closing drag from the right edge/scrim so row swipeActions stay conflict-free.
              if dx < 0, value.startLocation.x >= drawerWidth - 28 { state = dx }
            } else {
              if dx > 0 { state = dx }
            }
          }
          .onEnded { value in
            guard !showSettings && !showModeSheet else { return }
            let dx = value.translation.width
            let dy = value.translation.height
            let predictedDx = value.predictedEndTranslation.width
            guard abs(dx) > abs(dy) * 1.6 else { return }

            if showSessions {
              guard value.startLocation.x >= drawerWidth - 28 else { return }
              if dx < -drawerWidth * 0.24 || predictedDx < -drawerWidth * 0.45 {
                Haptics.tap()
                closeSessionsDrawer()
              }
            } else {
              // Rightward drag pulls out the left sidebar; fast leftward swipe also opens as shortcut.
              let pullRight = dx > drawerWidth * 0.24 || predictedDx > drawerWidth * 0.45
              let quickLeftSwipe = dx < -72 && abs(dx) > abs(dy) * 2.0 && abs(dy) < 55
              if pullRight || quickLeftSwipe {
                Haptics.tap()
                openSessionsDrawer()
              }
            }
          }
      )
    }
  }

  private var mainNavigationStack: some View {
    NavigationStack {
      ZStack {
        HarnessTheme.canvasBackground(scheme)
          .ignoresSafeArea()

        conversationArea

        TouchTrailOverlay(event: controller.activeTouchTrail)
          .ignoresSafeArea()
      }
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button {
            Haptics.tap()
            openSessionsDrawer()
          } label: {
            Image(systemName: "sidebar.left")
              .font(.body.weight(.medium))
          }
          .accessibilityLabel("会话列表")
          .accessibilityIdentifier("sessions.open")
        }

        ToolbarItem(placement: .principal) {
          Button {
            Haptics.tap()
            composerFocused = false
            showModeSheet = true
          } label: {
            if controller.activeSession.turns.isEmpty {
              HStack(spacing: 4) {
                Text(controller.runtimeSubtitle)
                  .font(.subheadline.weight(.medium))
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                Image(systemName: "chevron.down")
                  .font(.system(size: 10, weight: .semibold))
                  .foregroundStyle(.tertiary)
              }
              .padding(.horizontal, 6)
              .padding(.vertical, 4)
            } else {
              VStack(spacing: 1) {
                HStack(spacing: 4) {
                  Text(controller.activeSession.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                  Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                }
                Text(controller.runtimeSubtitle)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
              }
              .frame(maxWidth: 185)
            }
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("harness.mode")
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
          if controller.pipHUD.isSupported && (pipSubtitleEnabled || controller.pipEnabled) {
            Button {
              Haptics.tap()
              controller.togglePiPHUD()
            } label: {
              Image(systemName: controller.pipEnabled ? "pip.fill" : "pip")
                .font(.body.weight(.medium))
                .foregroundStyle(controller.pipEnabled ? HarnessTheme.accent : .primary)
            }
            .accessibilityLabel(controller.pipEnabled ? "关闭实时字幕浮窗" : "开启实时字幕浮窗")
            .accessibilityIdentifier("hud.pip.toggle")
          }

          Button {
            composerFocused = false
            Task { await controller.startNewSession() }
          } label: {
            Image(systemName: "square.and.pencil")
              .font(.body.weight(.medium))
          }
          .disabled(controller.activeSession.turns.isEmpty && !controller.isRunning)
          .accessibilityLabel("新建对话")
          .accessibilityIdentifier("session.new")

          Button {
            Haptics.tap()
            composerFocused = false
            showSettings = true
          } label: {
            Image(systemName: "gearshape")
              .font(.body.weight(.medium))
          }
          .accessibilityLabel("设置")
          .accessibilityIdentifier("settings.open")
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        bottomDock
      }
      .sheet(isPresented: $showModeSheet) {
        HarnessModeSheet(controller: controller)
          .presentationDetents([.fraction(0.78), .large])
          .presentationDragIndicator(.visible)
      }
      .sheet(isPresented: $showSettings, onDismiss: {
        controller.refreshKeyStatus()
        let curRev = AppleDataSourceManager.shared.policyRevision
        let dataSourcesChanged = curRev != lastDataSourceRevision
        lastDataSourceRevision = curRev
        Task {
          await controller.reloadPersistence()
          if dataSourcesChanged {
            await controller.attachRuntimeIfPossible()
          }
        }
      }) {
        SettingsSheetView(controller: controller)
      }
      .task {
        appIconRaw = AppIconPreference.current.rawValue
        await controller.bootIfNeeded()
      }
    }
  }

  // MARK: - Conversation Canvas

  private struct ScrollSignature: Equatable {
    let turnCount: Int
    let isRunning: Bool
    let planCount: Int
    let lastTextCount: Int
    let lastToolCount: Int
    let lastSegmentCount: Int
    let pendingCount: Int
    let tick: Int
  }

  private var scrollSignature: ScrollSignature {
    let last = controller.activeSession.turns.last
    return ScrollSignature(
      turnCount: controller.activeSession.turns.count,
      isRunning: controller.isRunning,
      planCount: controller.activeSession.planItems.count,
      lastTextCount: controller.isRunning ? (last?.text.count ?? 0) : 0,
      lastToolCount: last?.toolCalls.count ?? 0,
      lastSegmentCount: last?.segments.count ?? 0,
      pendingCount: controller.pendingMessages.count,
      tick: scrollToBottomTick
    )
  }

  private var shouldShowLiveBridgeBanner: Bool {
    if bridgeMonitor.pendingApproval != nil { return true }
    if let plan = bridgeMonitor.currentPlan, plan.plan_id != "local-harness" { return true }
    return false
  }

  @ViewBuilder
  private var conversationArea: some View {
    if controller.activeSession.turns.isEmpty {
      ScrollView {
        VStack(spacing: 16) {
          if shouldShowLiveBridgeBanner {
            liveBridgeBanner
          }
          emptyWorkspace
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 22)
        .padding(.top, 52)
        .padding(.bottom, 24)
      }
      .scrollDismissesKeyboard(.interactively)
      .softScrollEdges()
    } else {
      activeConversationScrollView
    }
  }

  private var activeConversationScrollView: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 22) {
          if shouldShowLiveBridgeBanner {
            liveBridgeBanner
          }
          if let parentTitle = controller.activeSession.forkedFromTitle {
            forkBanner(parentTitle: parentTitle, inherited: controller.activeSession.inheritedEventCount)
          }

          // Subtle runtime readiness & token summary (keeps `runtime.installed` accessible in non-empty sessions).
          if controller.engine != nil {
            sessionMetaStrip
          }

          ForEach(controller.activeSession.turns) { turn in
            let isLastAssistant =
              turn.id == controller.activeSession.turns.last(where: { $0.role == .assistant })?.id
            HarnessTurnRow(
              turn: turn,
              isLastAssistant: isLastAssistant,
              isRunning: controller.isRunning,
              livePhaseText: controller.livePhaseText,
              pendingApproval: controller.pendingApproval,
              onApproveTool: { controller.resolvePendingApproval($0) },
              onFork: { Task { await controller.forkSession(atTurnId: turn.id) } },
              onRetry: { Task { await controller.retryLastTurn() } },
              onEditUser: {
                editingTurnId = turn.id
                composerText = turn.text
                composerFocused = true
              }
            )
            .id(turn.id)
          }

          if controller.isRunning && controller.activeSession.turns.last?.role == .user {
            HStack(spacing: 8) {
              ProgressView().controlSize(.mini)
              Text(controller.livePhaseText.isEmpty ? controller.runPhase.statusLabel : controller.livePhaseText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
            .accessibilityIdentifier("conversation.livePhase")
          }

          Color.clear
            .frame(height: 28)
            .id("bottom-anchor")
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 18)
      }
      .scrollDismissesKeyboard(.interactively)
      .softScrollEdges()
      .onChange(of: scrollSignature) { _, _ in
        withAnimation(.easeOut(duration: 0.2)) {
          proxy.scrollTo("bottom-anchor", anchor: .bottom)
        }
      }
      .onChange(of: composerFocused) { _, focused in
        guard focused else { return }
        Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(120))
          withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
          }
        }
      }
    }
  }

  private var activeBrandIcon: AppIconPreference {
    AppIconPreference(rawValue: appIconRaw) ?? .standard
  }

  private var emptyWorkspace: some View {
    VStack(alignment: .leading, spacing: 26) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 12) {
          Image(activeBrandIcon.previewAssetName)
            .resizable()
            .scaledToFit()
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(HarnessTheme.hairline(scheme), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(scheme == .dark ? 0.28 : 0.08), radius: 6, y: 2)
            .accessibilityHidden(true)

          Text("TapSeek")
            .font(.largeTitle.weight(.semibold))
            .tracking(-0.6)
            .foregroundStyle(.primary)
        }

        runtimeStatusLine
      }
      .padding(.top, 28)

      if !controller.hasKey {
        VStack(alignment: .leading, spacing: 10) {
          Text("开始使用")
            .font(.caption.weight(.medium))
            .foregroundStyle(.tertiary)

          Button {
            Haptics.tap()
            composerFocused = false
            showSettings = true
          } label: {
            HStack(spacing: 12) {
              Image(systemName: "key.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HarnessTheme.accent)
                .frame(width: 34, height: 34)
                .background(HarnessTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
              VStack(alignment: .leading, spacing: 2) {
                Text("配置模型服务商与 API 密钥")
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(.primary)
                Text("支持 DeepSeek、Anthropic、OpenAI、Gemini 与本地接口")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer(minLength: 6)
              Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(
              HarnessTheme.elevatedSurface(scheme),
              in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("setup.provider")
        }
      }

      let recentSessions = controller.sessions.filter { $0.userTurnCount > 0 }
      if !recentSessions.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("最近会话")
              .font(.caption.weight(.medium))
              .foregroundStyle(.tertiary)
            Spacer()
            Button("全部") {
              Haptics.tap()
              openSessionsDrawer()
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
          }

          ForEach(recentSessions.prefix(5)) { item in
            Button {
              Task { await controller.openSession(item) }
            } label: {
              HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(item.title)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                Spacer()
                Text("\(item.userTurnCount) 轮")
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.tertiary)
              }
              .padding(.vertical, 8)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
              Button {
                Task { await controller.togglePinSession(item.id) }
              } label: {
                Label(item.isPinned ? "取消置顶" : "置顶会话", systemImage: item.isPinned ? "pin.slash" : "pin")
              }
              Button("删除会话", role: .destructive) {
                Haptics.tap()
                Task { await controller.deleteSession(item.id) }
              }
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private var runtimeStatusLine: some View {
    if controller.engine != nil {
      HStack(spacing: 7) {
        Circle()
          .fill(controller.hasKey ? HarnessTheme.success : HarnessTheme.warning)
          .frame(width: 6, height: 6)
        Text(controller.hasKey ? "已就绪" : "请先配置 API 密钥")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("runtime.installed")
      }
    } else if controller.runtimeLoading {
      HStack(spacing: 8) {
        ProgressView().controlSize(.mini)
        Text("正在下载并校验 DeepSeek Harness 运行包…")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    } else {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 7) {
          Circle()
            .fill(HarnessTheme.warning)
            .frame(width: 6, height: 6)
          Text(controller.runtimeError ?? "运行包未安装，请在设置中配置地址或立即重试。")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        HStack(spacing: 14) {
          if Local.validateAddress(controller.runtimeAddress).isUsable {
            Button("下载运行包") {
              Task { await controller.downloadRuntime() }
            }
            .font(.footnote.weight(.medium))
          }
          Button("打开设置") {
            showSettings = true
          }
          .font(.footnote.weight(.medium))
          .foregroundStyle(.secondary)
        }
      }
    }
  }

  private var sessionMetaStrip: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(sessionStatusDotColor)
        .frame(width: 5, height: 5)
      Text(sessionStatusText)
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .accessibilityIdentifier("runtime.installed")
      Spacer()
      if controller.activeSession.totalTokens > 0 {
        Text("\(controller.activeSession.totalTokens) tok")
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.tertiary)
      }
    }
  }

  private var sessionStatusDotColor: Color {
    switch controller.runPhase {
    case .idle: HarnessTheme.success
    case .thinking, .streaming, .executingTool: HarnessTheme.accent
    case .awaitingConfirmation, .cancelling: HarnessTheme.warning
    case .failed: HarnessTheme.danger
    }
  }

  private var sessionStatusText: String {
    switch controller.runPhase {
    case .idle:
      return "已就绪 · \(HarnessController.permissionLabel(for: controller.activePermissionPreset))"
    case .failed:
      return "执行出错 · \(HarnessController.permissionLabel(for: controller.activePermissionPreset))"
    case .thinking, .streaming, .executingTool, .awaitingConfirmation, .cancelling:
      return controller.livePhaseText.isEmpty ? controller.runPhase.statusLabel : controller.livePhaseText
    }
  }

  private var liveBridgeBanner: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let plan = bridgeMonitor.currentPlan {
        HStack {
          Image(systemName: bridgeMonitor.pendingApproval != nil ? "exclamationmark.shield.fill" : "sparkles")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(bridgeMonitor.pendingApproval != nil ? .orange : .blue)
          Text(plan.goal)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
          Spacer()
          if !plan.steps.isEmpty {
            let stepNum = plan.status == "completed" ? plan.steps.count : min(plan.current_index + 1, plan.steps.count)
            Text("\(stepNum)/\(plan.steps.count)")
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
        VStack(alignment: .leading, spacing: 5) {
          ForEach(Array(plan.steps.enumerated()), id: \.offset) { idx, title in
            HStack(spacing: 8) {
              Image(
                systemName: (plan.status == "completed" || idx < plan.current_index)
                  ? "checkmark.circle.fill"
                  : (idx == plan.current_index ? "circle.inset.filled" : "circle")
              )
              .font(.caption)
              .foregroundStyle(
                (plan.status == "completed" || idx < plan.current_index)
                  ? .green
                  : (idx == plan.current_index ? .blue : .secondary.opacity(0.5))
              )
              Text(title)
                .font(.footnote)
                .foregroundStyle(idx == plan.current_index && plan.status == "running" ? .primary : .secondary)
              Spacer(minLength: 0)
            }
          }
        }
      }

      if let approval = bridgeMonitor.pendingApproval {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          Text("敏感操作待审核：\(approval.action)")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.orange)
          Text(approval.detail)
            .font(.footnote)
            .foregroundStyle(.secondary)
          HStack(spacing: 10) {
            Button(role: .destructive) {
              Haptics.tap()
              bridgeMonitor.respondToApproval(approvalID: approval.approval_id, allow: false)
            } label: {
              Label("拒绝", systemImage: "xmark")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button {
              Haptics.success()
              bridgeMonitor.respondToApproval(approvalID: approval.approval_id, allow: true)
            } label: {
              Label("允许", systemImage: "checkmark")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
          }
          .padding(.top, 2)
        }
      }
    }
    .padding(14)
    .background(
      HarnessTheme.elevatedSurface(scheme),
      in: RoundedRectangle(cornerRadius: 18, style: .continuous)
    )
  }

  private func forkBanner(parentTitle: String, inherited: Int) -> some View {
    HStack(spacing: 6) {
      Text("分支自「\(parentTitle)」")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
      if inherited > 0 {
        Text("· 继承 \(inherited) 条事件")
          .font(.caption)
          .foregroundStyle(.tertiary)
      }
    }
    .padding(.vertical, 2)
  }

  // MARK: - Floating Liquid Glass Bottom Dock

  private var hasActiveInteractiveCard: Bool {
    controller.activeApprovalPrompt != nil || controller.activeQuestionPrompt != nil
  }

  private var bottomDock: some View {
    VStack(spacing: 8) {
      if !controller.commandNotice.isEmpty {
        HStack(spacing: 7) {
          Circle()
            .fill(controller.commandNoticeIsError ? HarnessTheme.danger : HarnessTheme.success)
            .frame(width: 6, height: 6)
          Text(controller.commandNotice)
            .font(.caption)
            .foregroundStyle(.primary)
            .lineLimit(3)
          Spacer(minLength: 4)
          Button {
            controller.commandNotice = ""
          } label: {
            Image(systemName: "xmark")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.secondary)
              .frame(minWidth: 44, minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("关闭提示")
          .padding(.vertical, -10)
          .padding(.trailing, -10)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .nativeGlass(in: Capsule(), interactive: false)
        .padding(.horizontal, 14)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      if let approvalPrompt = controller.activeApprovalPrompt {
        DSHApprovalCard(prompt: approvalPrompt) { allow in
          controller.answerDSHApproval(allow: allow)
        }
        .padding(.horizontal, 14)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      if let questionPrompt = controller.activeQuestionPrompt {
        DSHUserQuestionCard(
          prompt: questionPrompt,
          onSubmit: { controller.submitDSHQuestionAnswer($0) },
          onCancel: { controller.cancelDSHQuestion() }
        )
        .padding(.horizontal, 14)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      if !hasActiveInteractiveCard && composerText.hasPrefix("/") && !controller.projections.commands.isEmpty {
        DSHSlashCommandMenu(
          query: composerText,
          commands: controller.projections.commands
        ) { cmd in
          if let hint = cmd.inputHint, !hint.isEmpty {
            composerText = "/\(cmd.name) "
          } else {
            composerText = ""
            composerFocused = false
            Task { await controller.runSlashCommand("/\(cmd.name)") }
          }
        }
        .padding(.horizontal, 14)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      if !hasActiveInteractiveCard, let goal = controller.projections.goal {
        DSHGoalBar(
          goal: goal,
          onTogglePause: {
            Task { await controller.runSlashCommand(goal.phase == "active" ? "/goal pause" : "/goal resume") }
          },
          onClear: {
            Task { await controller.runSlashCommand("/goal clear") }
          }
        )
        .padding(.horizontal, 14)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      if !hasActiveInteractiveCard && !controller.activeSession.planItems.isEmpty && !composerText.hasPrefix("/") {
        WorkspacePlanBar(
          items: controller.activeSession.planItems,
          onToggleItem: { controller.togglePlanItemStatus($0) },
          onToggleExpand: { scrollToBottomTick += 1 }
        )
        .padding(.horizontal, 14)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      if !controller.pendingMessages.isEmpty {
        pendingQueueStrip
          .padding(.horizontal, 14)
          .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      LiquidGlassGroup(spacing: 8) {
        VStack(alignment: .leading, spacing: 8) {
          if editingTurnId != nil {
            HStack(spacing: 6) {
              Text("正在编辑历史消息并重发")
                .font(.caption2.weight(.medium))
                .foregroundStyle(HarnessTheme.accent)
              Spacer()
              Button("取消") {
                editingTurnId = nil
                composerText = ""
              }
              .font(.caption2)
              .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
          }

          if !attachedImages.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 8) {
                ForEach(Array(attachedImages.enumerated()), id: \.offset) { idx, imgData in
                  ZStack(alignment: .topTrailing) {
                    if let uiImg = UIImage(data: imgData) {
                      Image(uiImage: uiImg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    Button {
                      attachedImages.remove(at: idx)
                    } label: {
                      Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.white, Color.black.opacity(0.65))
                        .frame(width: 44, height: 44, alignment: .topTrailing)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("移除第 \(idx + 1) 张图片")
                    .offset(x: 6, y: -6)
                  }
                }
              }
              .padding(.horizontal, 4)
              .padding(.top, 2)
            }
          }

          TextField(
            composerPlaceholder,
            text: $composerText,
            axis: .vertical
          )
          .lineLimit(1...5)
          .font(.body)
          .focused($composerFocused)
          .accessibilityIdentifier("composer.input")
          .submitLabel(.send)
          .onSubmit { submitComposer() }
          .padding(.horizontal, 4)
          .padding(.top, 2)

          HStack(spacing: 7) {
            PhotosPicker(
              selection: $selectedPhotoItems,
              maxSelectionCount: 4,
              matching: .images
            ) {
              Image(systemName: "photo.badge.plus")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(attachedImages.isEmpty ? Color.secondary : HarnessTheme.accent)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                  attachedImages.isEmpty
                    ? HarnessTheme.hairline(scheme).opacity(0.6)
                    : HarnessTheme.accent.opacity(scheme == .dark ? 0.22 : 0.12),
                  in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("添加图片")
            .onChange(of: selectedPhotoItems) { _, items in
              Task { @MainActor in
                var loaded: [Data] = []
                for item in items {
                  if let d = try? await item.loadTransferable(type: Data.self) {
                    loaded.append(d)
                  }
                }
                if !loaded.isEmpty {
                  attachedImages.append(contentsOf: loaded)
                  if attachedImages.count > 4 {
                    attachedImages = Array(attachedImages.prefix(4))
                  }
                }
                selectedPhotoItems = []
              }
            }

            Menu {
              Section("推理强度（Reasoning Effort）") {
                ForEach(HarnessReasoningEffort.allCases) { effort in
                  Button {
                    Haptics.tap()
                    controller.updateSessionModel(
                      model: controller.activeSession.model,
                      reasoningEffort: effort
                    )
                  } label: {
                    if effort == controller.activeSession.reasoningEffort {
                      Label(effort.title, systemImage: "checkmark")
                    } else {
                      Text(effort.title)
                    }
                  }
                }
              }
            } label: {
              let eff = controller.activeSession.reasoningEffort
              HStack(spacing: 3) {
                Text(eff.isEnabled ? "思考·\(eff.shortLabel)" : "思考·关")
                Image(systemName: "chevron.up.chevron.down")
                  .font(.system(size: 8, weight: .semibold))
              }
              .font(.caption.weight(.medium))
              .foregroundStyle(eff.isEnabled ? HarnessTheme.accent : Color.secondary)
              .padding(.horizontal, 9)
              .padding(.vertical, 6)
              .background(
                eff.isEnabled
                  ? HarnessTheme.accent.opacity(scheme == .dark ? 0.22 : 0.12)
                  : HarnessTheme.hairline(scheme).opacity(0.6),
                in: Capsule()
              )
            }
            .accessibilityIdentifier("composer.thinking")

            composerOptionButton(
              label: "Plan",
              active: controller.projections.planMode.active || controller.projections.planMode.pending
            ) {
              Haptics.tap()
              Task { await controller.togglePlanMode() }
            }
            .accessibilityIdentifier("composer.plan")

            Menu {
              Section("DSH 权限档位") {
                ForEach(controller.availablePermissionOptions) { opt in
                  Button {
                    Haptics.tap()
                    Task { await controller.switchPermissionPreset(opt.id) }
                  } label: {
                    if opt.id == controller.activePermissionPreset {
                      Label(HarnessController.permissionLabel(for: opt.id), systemImage: "checkmark")
                    } else {
                      Text(HarnessController.permissionLabel(for: opt.id))
                    }
                  }
                }
              }
            } label: {
              HStack(spacing: 3) {
                Text(HarnessController.permissionLabel(for: controller.activePermissionPreset))
                Image(systemName: "chevron.up.chevron.down")
                  .font(.system(size: 8, weight: .semibold))
              }
              .font(.caption.weight(.medium))
              .foregroundStyle(Color.secondary)
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .background(HarnessTheme.hairline(scheme).opacity(0.6), in: Capsule())
            }
            .tint(.secondary)
            .accessibilityIdentifier("composer.policy")

            Spacer(minLength: 4)

            if controller.isRunning {
              let hasDraft = !trimmedComposer.isEmpty || !attachedImages.isEmpty
              if hasDraft {
                Button {
                  submitComposer()
                } label: {
                  Text(runningSubmitLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("composer.steer")
              }

              Button {
                controller.cancelRun()
              } label: {
                Group {
                  if controller.isCancelling {
                    ProgressView()
                      .controlSize(.mini)
                  } else {
                    Image(systemName: "stop.fill")
                      .font(.system(size: 11, weight: .bold))
                      .foregroundStyle(Color.primary)
                  }
                }
                .frame(width: 34, height: 34)
                .background(HarnessTheme.hairline(scheme).opacity(1.2), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
              }
              .buttonStyle(.plain)
              .padding(-5)
              .disabled(controller.isCancelling)
              .accessibilityLabel(controller.isCancelling ? "正在停止" : "停止")
              .accessibilityIdentifier("composer.stop")
            } else {
              let canSend = (!trimmedComposer.isEmpty || !attachedImages.isEmpty) && controller.engine != nil
              Button {
                submitComposer()
              } label: {
                Image(systemName: "arrow.up")
                  .font(.system(size: 14, weight: .semibold))
                  .foregroundStyle(
                    canSend
                      ? (scheme == .dark ? Color.black : Color.white)
                      : Color.secondary.opacity(0.6)
                  )
                  .frame(width: 34, height: 34)
                  .background(
                    canSend
                      ? Color.primary
                      : HarnessTheme.hairline(scheme).opacity(0.85),
                    in: Circle()
                  )
                  .frame(width: 44, height: 44)
                  .contentShape(Circle())
              }
              .buttonStyle(.plain)
              .padding(-5)
              .disabled(!canSend)
              .accessibilityLabel("发送")
              .accessibilityIdentifier("composer.send")
            }
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .nativeGlass(
          in: RoundedRectangle(cornerRadius: 24, style: .continuous),
          interactive: false
        )
      }
      .padding(.horizontal, 12)
      .padding(.bottom, 8)
    }
    .animation(.spring(response: 0.30, dampingFraction: 0.86), value: composerText.hasPrefix("/"))
    .animation(.spring(response: 0.30, dampingFraction: 0.86), value: controller.projections.goal != nil)
    .animation(.spring(response: 0.30, dampingFraction: 0.86), value: controller.activeApprovalPrompt?.id)
    .animation(.spring(response: 0.30, dampingFraction: 0.86), value: controller.activeQuestionPrompt?.id)
    .animation(.spring(response: 0.28, dampingFraction: 0.88), value: controller.commandNotice.isEmpty)
    .animation(.spring(response: 0.26, dampingFraction: 0.88), value: controller.pendingMessages.count)
    .animation(.spring(response: 0.26, dampingFraction: 0.88), value: controller.isRunning)
    .onChange(of: controller.recoveredDraftText) { _, newDraft in
      guard newDraft != nil || !controller.recoveredDraftImages.isEmpty else { return }
      restoreRecoveredDraft()
    }
    .onChange(of: controller.recoveredDraftImages.count) { _, count in
      guard count > 0 else { return }
      restoreRecoveredDraft()
    }
    .onChange(of: attachedImages.count) { _, count in
      if count < 4 && !controller.recoveredDraftImages.isEmpty {
        restoreRecoveredDraft()
      }
    }
  }

  private func restoreRecoveredDraft() {
    let slots = max(0, 4 - attachedImages.count)
    let recovered = controller.consumeRecoveredDraft(maxImages: slots)
    if let draft = recovered.text, !draft.isEmpty {
      if trimmedComposer.isEmpty {
        composerText = draft
      } else {
        composerText += "\n" + draft
      }
    }
    if !recovered.images.isEmpty {
      attachedImages.append(contentsOf: recovered.images)
    }
    if recovered.remainingImageCount > 0 {
      controller.commandNotice = "还有 \(recovered.remainingImageCount) 张待恢复图片，发送当前消息后将自动补齐。"
      controller.commandNoticeIsError = false
    }
  }

  private var composerPlaceholder: String {
    switch controller.runPhase {
    case .cancelling:
      return "正在停止，输入将在停止后发送…"
    case .awaitingConfirmation:
      return "请先处理上方确认，或输入排队…"
    case .thinking, .streaming, .executingTool:
      return "运行中，输入以插话或排队…"
    case .idle, .failed:
      return "输入指令…"
    }
  }

  private var runningSubmitLabel: String {
    if controller.isCancelling || controller.isAwaitingConfirmation || !attachedImages.isEmpty {
      return "排队"
    }
    return "插话"
  }

  private var pendingQueueStrip: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Circle()
          .fill(controller.isCancelling ? HarnessTheme.warning : HarnessTheme.accent)
          .frame(width: 6, height: 6)
        Text(
          controller.pendingMessages.count == 1
            ? (controller.pendingMessages[0].statusBadge)
            : "已排队 \(controller.pendingMessages.count) 条消息"
        )
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        Spacer()
        if controller.isRunning && !controller.isCancelling {
          Button("中断并立即发送") {
            controller.interruptAndSendPending()
          }
          .font(.caption2.weight(.semibold))
          .foregroundStyle(HarnessTheme.accent)
          .buttonStyle(.plain)
          .accessibilityIdentifier("composer.interruptAndSend")
        }
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(controller.pendingMessages) { item in
            HStack(spacing: 8) {
              Text(item.displayText)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
              Spacer(minLength: 4)
              if item.mode != .steer {
                Button {
                  controller.revokePendingMessage(id: item.id)
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 32, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("撤回排队消息：\(item.displayText)")
              }
            }
          }
        }
      }
      .frame(maxHeight: 92)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .nativeGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: false)
    .accessibilityIdentifier("composer.pendingQueue")
  }

  private func composerOptionButton(label: String, active: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(label)
        .font(.caption.weight(.medium))
        .foregroundStyle(active ? HarnessTheme.accent : .secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
          active
            ? HarnessTheme.accent.opacity(scheme == .dark ? 0.22 : 0.12)
            : HarnessTheme.hairline(scheme).opacity(0.6),
          in: Capsule()
        )
        .contentShape(Capsule())
        .animation(.easeOut(duration: 0.16), value: active)
    }
    .buttonStyle(.plain)
  }

  private func submitComposer() {
    let text = trimmedComposer
    let imgs = attachedImages
    guard !text.isEmpty || !imgs.isEmpty else { return }
    let editId = editingTurnId
    composerText = ""
    attachedImages = []
    editingTurnId = nil
    composerFocused = false
    if let editId {
      Task { await controller.editAndResend(turnId: editId, newText: text) }
    } else {
      Task {
        let accepted = await controller.sendOrSteer(text, attachedImages: imgs)
        if !accepted {
          // Never silently drop user input when submission is rejected (missing key / runtime not ready).
          if composerText.isEmpty { composerText = text }
          if attachedImages.isEmpty { attachedImages = imgs }
        }
      }
    }
  }
}
