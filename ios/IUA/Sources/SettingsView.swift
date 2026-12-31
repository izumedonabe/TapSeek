import AgentCore
import DSHBridge
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Calm, Alma-inspired Hub-and-Spoke Settings sheet:
/// clean status overview at the root, complex provider/device/developer controls pushed to focused subpages.
struct SettingsSheetView: View {
  @Environment(\.dismiss) private var dismiss
  @AppStorage("appearance") private var appearanceRaw = AppearancePreference.system.rawValue
  @AppStorage("hapticsEnabled") private var hapticsEnabled = true
  @AppStorage(AgentPiPHUD.autoEnableDefaultsKey) private var pipSubtitleEnabled = false
  @AppStorage(AppIconPreference.storageKey) private var appIconRaw = AppIconPreference.standard.rawValue
  @AppStorage(AppOperationMode.storageKey) private var operationModeRaw = AppOperationMode.embeddedAgent.rawValue

  @Bindable var controller: HarnessController
  @State private var bridgeMonitor = AgentBridgeMonitor.shared
  @State private var coreDevice = ScreenConnection.shared
  @State private var dataSources = AppleDataSourceManager.shared
  @State private var mcpService = PhoneMCPService.shared
  @State private var siriMode: SiriExecutionMode = SiriExecutionMode.current
  @State private var draftMode: AppOperationMode = AppOperationMode.current
  @State private var pendingModeTarget: AppOperationMode?
  @State private var isSwitchingMode = false

  private var operationMode: AppOperationMode {
    AppOperationMode(rawValue: operationModeRaw) ?? .embeddedAgent
  }

  private func requestModeSwitch(to target: AppOperationMode) {
    guard target != operationMode, !isSwitchingMode else { return }
    let hasActiveWork =
      (operationMode == .embeddedAgent && (controller.isRunning || !controller.pendingMessages.isEmpty))
      || (operationMode == .mcpServerOnly && (mcpService.isRunning || mcpService.isStarting))
    if hasActiveWork {
      pendingModeTarget = target
      draftMode = operationMode
    } else {
      commitModeSwitch(to: target)
    }
  }

  private func commitModeSwitch(to target: AppOperationMode) {
    guard !isSwitchingMode else { return }
    isSwitchingMode = true
    pendingModeTarget = nil
    Haptics.tap()
    Task { @MainActor in
      defer { isSwitchingMode = false }
      switch target {
      case .mcpServerOnly:
        await controller.suspendEmbeddedRuntime()
      case .embeddedAgent:
        await mcpService.stop()
      }
      operationModeRaw = target.rawValue
      draftMode = target
      dismiss()
    }
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Picker("运行模式", selection: $draftMode) {
            ForEach(AppOperationMode.allCases) { mode in
              Text(mode.title).tag(mode)
            }
          }
          .pickerStyle(.segmented)
          .disabled(isSwitchingMode)
          .accessibilityIdentifier("settings.operationMode")
          .onChange(of: draftMode) { _, next in
            if next != operationMode {
              requestModeSwitch(to: next)
            }
          }
        } header: {
          Text("运行模式")
        } footer: {
          Text(operationMode.subtitle)
        }

        if operationMode == .embeddedAgent {
          Section("模型与智能体") {
          NavigationLink {
            ProviderSettingsView(controller: controller)
          } label: {
            SettingsHubRow(
              icon: "cpu",
              tint: HarnessTheme.accent,
              title: "模型与服务商",
              subtitle: controller.hasKey
                ? "\(controller.activeProvider.name) · \(controller.activeModelDisplay)"
                : "\(controller.activeProvider.name) · 未配置密钥",
              statusDot: controller.hasKey ? HarnessTheme.success : HarnessTheme.warning
            )
          }
          .accessibilityIdentifier("settings.providers")

          NavigationLink {
            AgentPreferencesSettingsView(controller: controller)
          } label: {
            SettingsHubRow(
              icon: "slider.horizontal.3",
              tint: Color(red: 0.44, green: 0.42, blue: 0.86),
              title: "默认偏好与提示词",
              subtitle: "思考·\(controller.defaultReasoningEffort.shortLabel) · \(HarnessController.permissionLabel(for: controller.defaultPermissionPreset))"
            )
          }
          .accessibilityIdentifier("settings.preferences")

          NavigationLink {
            DSHPluginManagerView(controller: controller)
          } label: {
            let active = controller.plugins.filter(\.enabled).count
            SettingsHubRow(
              icon: "puzzlepiece.extension",
              tint: Color(red: 0.18, green: 0.58, blue: 0.68),
              title: "插件、MCP 与 Skills",
              subtitle: controller.plugins.isEmpty
                ? "等待运行时加载"
                : "已启用 \(active) / \(controller.plugins.count) 个插件"
            )
          }
          .accessibilityIdentifier("settings.plugins")
          }
        }

        Section("本机能力与联动") {
          NavigationLink {
            OnDeviceControlSettingsView(controller: controller)
          } label: {
            SettingsHubRow(
              icon: "iphone.radiowaves.left.and.right",
              tint: HarnessTheme.success,
              title: "同机屏幕控制",
              subtitle: coreDevice.isSupportedInThisBuild
                ? "\(coreDevice.state.label) · 配对\(controller.pairingFileReady ? "已就绪" : "未导入")"
                : "当前构建未启用同机驱动",
              statusDot: coreDevice.state.isConnected ? HarnessTheme.success : nil
            )
          }
          .accessibilityIdentifier("settings.ondevice")

          NavigationLink {
            DataSourcesSettingsView()
          } label: {
            let enabledCount = dataSources.policy.enabledKinds.count
            SettingsHubRow(
              icon: "hand.raised.square.on.square",
              tint: Color(red: 0.20, green: 0.45, blue: 0.88),
              title: "数据源与权限",
              subtitle: enabledCount == 0
                ? "未启用（按需授权日历、相册、定位等）"
                : "已启用 \(enabledCount) / \(AppleDataSourceKind.allCases.count) 项 Apple 数据源",
              statusDot: enabledCount > 0 ? HarnessTheme.success : nil
            )
          }
          .accessibilityIdentifier("settings.dataSources")

          NavigationLink {
            LiveExperienceSettingsView()
          } label: {
            SettingsHubRow(
              icon: "sparkles.rectangle.stack",
              tint: Color(red: 0.86, green: 0.46, blue: 0.18),
              title: HostRuntime.supportsLiveActivities ? "灵动岛与悬浮体验" : "悬浮体验",
              subtitle: !HostRuntime.supportsLiveActivities
                ? (pipSubtitleEnabled ? "画中画字幕已开启" : "画中画字幕")
                : (bridgeMonitor.isLiveActivityRunning
                  ? "灵动岛运行中"
                  : (pipSubtitleEnabled ? "画中画字幕已开启" : "默认紧凑灵动岛"))
            )
          }
          .accessibilityIdentifier("settings.live")

          NavigationLink {
            SiriBridgeSettingsView(siriMode: $siriMode)
          } label: {
            SettingsHubRow(
              icon: "waveform",
              tint: Color(red: 0.24, green: 0.52, blue: 0.90),
              title: "Siri 与电脑端桥接",
              subtitle: siriMode.title
            )
          }
          .accessibilityIdentifier("settings.siri")
        }

        Section("通用") {
          VStack(alignment: .leading, spacing: 8) {
            Text("界面外观")
              .font(.subheadline)
            Picker("界面外观", selection: $appearanceRaw) {
              ForEach(AppearancePreference.allCases) { item in
                Text(item.title).tag(item.rawValue)
              }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("settings.appearance")
          }
          .padding(.vertical, 2)

          Toggle("触感反馈", isOn: $hapticsEnabled)

          NavigationLink {
            AppIconSettingsView()
          } label: {
            let currentIcon = AppIconPreference(rawValue: appIconRaw) ?? .standard
            HStack(spacing: 12) {
              Image(currentIcon.previewAssetName)
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                  RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
              Text("应用图标")
                .font(.subheadline)
                .foregroundStyle(.primary)
              Spacer()
              Text(currentIcon.shortTitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
          }
          .accessibilityIdentifier("settings.appIcon")
        }

        Section("高级与开发者") {
          if operationMode == .embeddedAgent {
            NavigationLink {
              RuntimePackageSettingsView(controller: controller)
            } label: {
              let statusText: String = {
                if let engine = controller.engine {
                  return String(format: "已校验 · %.2f MB", Double(engine.bytes) / 1_048_576.0)
                }
                return controller.runtimeLoading ? "正在校验…" : "未安装"
              }()
              SettingsHubRow(
                icon: "shippingbox",
                tint: .secondary,
                title: "运行包与版本校验",
                subtitle: statusText,
                statusDot: controller.engine != nil ? HarnessTheme.success : HarnessTheme.warning
              )
            }
            .accessibilityIdentifier("settings.runtime")
          }

          NavigationLink {
            DeveloperDiagnosticsSettingsView()
          } label: {
            SettingsHubRow(
              icon: "wrench.and.screwdriver",
              tint: .secondary,
              title: "开发者诊断",
              subtitle: "本机网络回环与入口回执自检"
            )
          }
          .accessibilityIdentifier("settings.diagnostics")

          NavigationLink {
            AboutTapSeekSettingsView()
          } label: {
            SettingsHubRow(
              icon: "info.circle",
              tint: .secondary,
              title: "关于 TapSeek",
              subtitle: "v\(Local.appVersion) (\(Local.buildNumber))"
            )
          }
          .accessibilityIdentifier("settings.about")
        }
      }
      .listStyle(.insetGrouped)
      .navigationTitle("设置")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("完成") {
            Haptics.tap()
            dismiss()
          }
          .fontWeight(.semibold)
          .accessibilityIdentifier("settings.done")
        }
      }
      .onAppear {
        draftMode = operationMode
        siriMode = SiriExecutionMode.current
        controller.refreshKeyStatus()
      }
      .alert(
        "切换运行模式？",
        isPresented: Binding(
          get: { pendingModeTarget != nil },
          set: { if !$0 { pendingModeTarget = nil } }
        )
      ) {
        Button("停止并切换", role: .destructive) {
          if let target = pendingModeTarget {
            commitModeSwitch(to: target)
          }
        }
        Button("取消", role: .cancel) {
          pendingModeTarget = nil
          draftMode = operationMode
        }
      } message: {
        Text(
          operationMode == .embeddedAgent
            ? "当前有正在执行或排队中的 Agent 任务，切换至「MCP 服务」模式将中断并关闭内置运行时。"
            : "MCP 服务正在监听外部请求，切回「内置 Agent」模式将立即停止监听并断开活跃连接。"
        )
      }
    }
  }
}

// MARK: - Reusable Settings Hub Row

private struct SettingsHubRow: View {
  let icon: String
  let tint: Color
  let title: String
  let subtitle: String
  var statusDot: Color? = nil

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: icon)
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(tint)
        .frame(width: 30, height: 30)
        .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
        HStack(spacing: 5) {
          if let statusDot {
            Circle()
              .fill(statusDot)
              .frame(width: 6, height: 6)
          }
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
    }
    .padding(.vertical, 2)
  }
}

// MARK: - Subpage 1: Model & Providers

private struct ProviderSettingsView: View {
  @Bindable var controller: HarnessController
  @State private var keyEntry = ""
  @State private var keyMessage = ""
  @State private var showKeyEditor = false
  @State private var showAddProvider = false
  @State private var editingProvider: LLMProviderProfile?

  var body: some View {
    Form {
      Section {
        ForEach(controller.providers) { p in
          Button {
            Haptics.tap()
            controller.selectProvider(id: p.id)
            showKeyEditor = false
            keyEntry = ""
            keyMessage = ""
          } label: {
            HStack(spacing: 10) {
              VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                  Text(p.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                  Text(p.apiProtocol.shortName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                  if controller.providerHasKey(p) {
                    Text("已配置")
                      .font(.caption2)
                      .foregroundStyle(HarnessTheme.success)
                  } else if p.isLocalHTTPEndpoint {
                    Text("本地")
                      .font(.caption2)
                      .foregroundStyle(HarnessTheme.accent)
                  }
                }
                Text(p.baseURL.isEmpty ? "未填接口地址" : p.baseURL)
                  .font(.caption.monospaced())
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
              }
              Spacer()
              if p.id == controller.activeProviderID {
                Image(systemName: "checkmark")
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(HarnessTheme.accent)
              }
            }
            .contentShape(Rectangle())
          }
          .tint(.primary)
          .contextMenu {
            Button("编辑服务商") { editingProvider = p }
            if controller.providers.count > 1 {
              Button("删除服务商", role: .destructive) { controller.deleteProvider(id: p.id) }
            }
          }
          .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if controller.providers.count > 1 {
              Button("删除", role: .destructive) { controller.deleteProvider(id: p.id) }
            }
            Button("编辑") { editingProvider = p }
              .tint(.blue)
          }
        }

        Button {
          Haptics.tap()
          showAddProvider = true
        } label: {
          Label("添加模型服务商", systemImage: "plus.circle")
        }
      } header: {
        Text("服务商列表")
      } footer: {
        Text("支持 DeepSeek、Anthropic、OpenAI（Chat / Responses）、Google Gemini 及兼容本地网关。")
      }

      Section {
        Picker("接口协议", selection: $controller.activeProtocol) {
          ForEach(LLMAPIProtocol.allCases) { proto in
            Text(proto.shortName).tag(proto)
          }
        }
        .onChange(of: controller.activeProtocol) { _, _ in controller.persistDefaults() }

        VStack(alignment: .leading, spacing: 4) {
          Text("接口基地址")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField(
            controller.activeProtocol.defaultBaseURLPlaceholder,
            text: $controller.apiBaseURL
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
          .font(.callout.monospaced())
          .onChange(of: controller.apiBaseURL) { _, _ in controller.persistDefaults() }
        }

        HStack {
          Text("API 密钥")
          Spacer()
          Text(controller.providerHasKey(controller.activeProvider) ? "已保存在钥匙串" : "未配置")
            .foregroundStyle(
              controller.providerHasKey(controller.activeProvider) ? HarnessTheme.success : .secondary
            )
        }

        Button(
          showKeyEditor
            ? "收起密钥输入"
            : (controller.providerHasKey(controller.activeProvider) ? "更换或删除密钥" : "配置 API Key")
        ) {
          Haptics.tap()
          withAnimation { showKeyEditor.toggle() }
        }

        if showKeyEditor {
          SecureField("sk-...", text: $keyEntry)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())

          HStack {
            Button("保存并拉取模型") {
              saveKey(keyEntry.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            .disabled(keyEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Spacer()

            if controller.providerHasKey(controller.activeProvider) {
              Button("删除密钥", role: .destructive) { saveKey("") }
            }
          }
        }

        if !keyMessage.isEmpty {
          Text(keyMessage)
            .font(.caption)
            .foregroundStyle(HarnessTheme.success)
        }

        NavigationLink {
          ProviderModelPickerView(controller: controller)
        } label: {
          HStack {
            Text("当前模型")
            Spacer()
            Text(
              controller.activeProvider.selectedModel.isEmpty
                ? "去选择"
                : controller.activeProvider.selectedModel
            )
            .font(.subheadline.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
          }
        }

        Button {
          Haptics.tap()
          Task { await controller.fetchModels() }
        } label: {
          HStack {
            Text(controller.fetchingModels ? "正在拉取模型列表…" : "刷新模型列表（/v1/models）")
            Spacer()
            if controller.fetchingModels {
              ProgressView().controlSize(.small)
            } else if !controller.activeProvider.cachedModels.isEmpty {
              Text("\(controller.activeProvider.cachedModels.count) 个")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }
        }
        .disabled(
          controller.fetchingModels
            || controller.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )

        if !controller.modelsFetchMessage.isEmpty {
          Text(controller.modelsFetchMessage)
            .font(.caption)
            .foregroundStyle(controller.modelsFetchIsError ? HarnessTheme.warning : HarnessTheme.success)
        }
      } header: {
        Text("当前服务商 · \(controller.activeProvider.name)")
      } footer: {
        Text("密钥按服务商独立保存在本机解锁时可读的钥匙串中，绝不上传至第三方。")
      }
    }
    .navigationTitle("模型与服务商")
    .navigationBarTitleDisplayMode(.inline)
    .onDisappear { keyEntry = "" }
    .sheet(isPresented: $showAddProvider) {
      ProviderEditorSheet(controller: controller, existing: nil)
    }
    .sheet(item: $editingProvider) { target in
      ProviderEditorSheet(controller: controller, existing: target)
    }
  }

  private func saveKey(_ value: String) {
    do {
      try controller.updateProviderKey(id: controller.activeProviderID, apiKey: value)
      keyEntry = ""
      keyMessage = value.isEmpty ? "已从钥匙串删除密钥。" : "密钥已保存，正在拉取模型列表…"
      withAnimation { showKeyEditor = false }
      Haptics.success()
      if !value.isEmpty {
        Task {
          await controller.fetchModels()
          if !controller.modelsFetchIsError {
            keyMessage = ""
          }
        }
      }
    } catch {
      keyMessage = error.localizedDescription
      Haptics.warning()
    }
  }
}

// MARK: - Subpage 2: Agent Preferences & Permissions

private struct AgentPreferencesSettingsView: View {
  @Bindable var controller: HarnessController
  @State private var permissions = DeviceTools.PermissionSummary.current()

  var body: some View {
    Form {
      Section {
        Picker("默认推理强度", selection: $controller.defaultReasoningEffort) {
          ForEach(HarnessReasoningEffort.allCases) { eff in
            Text(eff.title).tag(eff)
          }
        }
        .onChange(of: controller.defaultReasoningEffort) { _, _ in controller.persistDefaults() }

        Toggle("视觉图片直传（多模态）", isOn: $controller.visionEnabled)
          .onChange(of: controller.visionEnabled) { _, _ in controller.persistDefaults() }

        NavigationLink("默认系统提示词") {
          SystemPromptEditorView(
            text: $controller.defaultSystemPrompt,
            onSave: { controller.persistDefaults() }
          )
        }
      } header: {
        Text("新会话默认设置")
      } footer: {
        Text("新建对话时自动应用上述默认配置，可在单次会话顶部面板中单独覆盖。")
      }

      Section {
        Picker("默认权限档位", selection: $controller.defaultPermissionPreset) {
          ForEach(HarnessController.defaultPermissionOptions) { opt in
            Text(HarnessController.permissionLabel(for: opt.id)).tag(opt.id)
          }
        }
        .onChange(of: controller.defaultPermissionPreset) { _, _ in controller.persistDefaults() }

        HStack {
          Text("日历权限")
          Spacer()
          let cal = DeviceTools.PermissionSummary.label(for: permissions.calendar)
          Text(cal.text)
            .font(.subheadline)
            .foregroundStyle(cal.color)
        }

        HStack {
          Text("提醒事项权限")
          Spacer()
          let rem = DeviceTools.PermissionSummary.label(for: permissions.reminder)
          Text(rem.text)
            .font(.subheadline)
            .foregroundStyle(rem.color)
        }

        Button("刷新系统权限状态") {
          Haptics.tap()
          permissions = DeviceTools.PermissionSummary.current()
        }
      } header: {
        Text("DSH 权限组与系统授权")
      } footer: {
        Text(HarnessController.permissionDescription(for: controller.defaultPermissionPreset))
      }
    }
    .navigationTitle("默认偏好与提示词")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      permissions = DeviceTools.PermissionSummary.current()
    }
  }
}

// MARK: - Subpage 3: On-Device Screen Control

private struct OnDeviceControlSettingsView: View {
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage(KeyboardTransfer.preference) private var useKeyboard = false
  @Bindable var controller: HarnessController
  @State private var coreDevice = ScreenConnection.shared
  @State private var showPairingImporter = false
  @State private var showKeyboardEnableGuard = false
  @State private var systemKeyboardEnabled: Bool? = KeyboardTransfer.systemKeyboardStatus()
  @State private var keyboardFullAccessState: KeyboardTransfer.FullAccessState = KeyboardTransfer.fullAccessState()
  @State private var keyboardVerifyProbe = ""
  @FocusState private var isKeyboardProbeFocused: Bool
  @State private var wgNote = ""
  @State private var transportMode: LocalLoopbackTransportMode = OnDeviceTransportSettings.resolvedMode()
  @State private var directHost: String = OnDeviceTransportSettings.directHost()
  @State private var directRPPortText: String = String(OnDeviceTransportSettings.directRPPort())
  #if (IUA_COREDEVICE_DRIVER || (DEBUG && IUA_WG_TEST && IUA_CD_TEST)) && !targetEnvironment(simulator)
    @AppStorage(OnDeviceWireGuardConfig.standbyEnabled) private var standbyEnabled = false
  #endif

  private var directValidationError: String? {
    guard let port = Int(directRPPortText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      return DirectLoopbackConfig.Issue.invalidPort.localizedDescription
    }
    do {
      _ = try DirectLoopbackConfig(host: directHost, rpPort: port)
      return nil
    } catch {
      return error.localizedDescription
    }
  }

  private var keyboardToggleBinding: Binding<Bool> {
    Binding(
      get: { useKeyboard },
      set: { next in
        if !next {
          useKeyboard = false
          KeyboardSender.clear()
          Haptics.tap()
          return
        }
        let status = KeyboardTransfer.systemKeyboardStatus()
        let fullAccessState = KeyboardTransfer.fullAccessState()
        systemKeyboardEnabled = status
        keyboardFullAccessState = fullAccessState
        if status == true && fullAccessState.isVerified {
          useKeyboard = true
          Haptics.success()
        } else {
          showKeyboardEnableGuard = true
          Haptics.warning()
        }
      }
    )
  }

  private var connectionButtonTitle: String {
    switch coreDevice.state {
    case .connecting: "取消连接"
    case .connected, .disconnecting: "断开同机控制"
    default: "连接同机 CoreDevice"
    }
  }

  var body: some View {
    Form {
      Section {
        HStack {
          Text("连接状态")
          Spacer()
          Text(coreDevice.state.label)
            .font(.subheadline)
            .foregroundStyle(coreDevice.state.isConnected ? HarnessTheme.success : .secondary)
        }

        if coreDevice.controlReleaseUnconfirmed {
          Label("上次停止控屏时未收到确认。请检查系统屏幕共享状态。", systemImage: "exclamationmark.triangle")
            .foregroundStyle(HarnessTheme.warning)
          Button("我已检查") { coreDevice.acknowledgeControlWarning() }
        }

        if coreDevice.isSupportedInThisBuild {
          Button(connectionButtonTitle) {
            Haptics.tap()
            Task {
              switch coreDevice.state {
              case .connected, .connecting: await coreDevice.disconnect()
              case .disconnected, .failed:
                do {
                  try await coreDevice.connect()
                  Haptics.success()
                } catch { Haptics.warning() }
              case .disconnecting: break
              }
            }
          }
          .disabled(coreDevice.state == .disconnecting)
        } else {
          Text("当前构建未链接同机驱动，仅支持纯对话与本机工具。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      } header: {
        Text("CoreDevice 通道")
      }

      if KeyboardTransfer.bundled {
        let appGroupReady = KeyboardTransfer.location != nil
        Section {
          Toggle("通过 TapSeek 键盘输入", isOn: keyboardToggleBinding)
            .disabled(!appGroupReady)

          HStack {
            Text("键盘状态")
            Spacer()
            if !appGroupReady {
              Text("缺少 App Group 权限")
                .font(.footnote)
                .foregroundStyle(HarnessTheme.warning)
            } else if systemKeyboardEnabled == true {
              Text("已添加到系统键盘")
                .font(.footnote)
                .foregroundStyle(HarnessTheme.success)
            } else if systemKeyboardEnabled == false {
              Text("尚未添加到系统键盘")
                .font(.footnote)
                .foregroundStyle(HarnessTheme.warning)
            } else {
              Text("请确认已手动添加")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }

          if appGroupReady {
            HStack {
              Text("允许完全访问")
              Spacer()
              switch keyboardFullAccessState {
              case .liveVerified:
                Text("当前已验证")
                  .font(.footnote)
                  .foregroundStyle(HarnessTheme.success)
              case .previouslyVerified:
                Text("曾已验证（可切出键盘复验）")
                  .font(.footnote)
                  .foregroundStyle(HarnessTheme.success)
              case .unverified:
                Text("待开启 / 待验证")
                  .font(.footnote)
                  .foregroundStyle(HarnessTheme.warning)
              }
            }
          }

          if appGroupReady && useKeyboard && systemKeyboardEnabled == false {
            Label(
              "未在系统键盘中检测到 TapSeek Keyboard，继续开启会导致输入中止，请先添加或暂时关闭此开关。",
              systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(HarnessTheme.warning)
          } else if appGroupReady && useKeyboard && !keyboardFullAccessState.isVerified {
            Label(
              "尚未收到 TapSeek Keyboard 的完全访问回执。请在系统设置中为 TapSeek Keyboard 开启「允许完全访问」，并在下方验证框切出一次该键盘确认连通。",
              systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(HarnessTheme.warning)
          }

          if appGroupReady {
            TextField("点此唤起并切到 TapSeek 键盘验证连通性…", text: $keyboardVerifyProbe)
              .focused($isKeyboardProbeFocused)
              .font(.footnote)
              .submitLabel(.done)
              .onSubmit { isKeyboardProbeFocused = false }
              .task(id: isKeyboardProbeFocused) {
                guard isKeyboardProbeFocused else { return }
                while !Task.isCancelled && isKeyboardProbeFocused {
                  let nextState = KeyboardTransfer.fullAccessState()
                  if nextState != keyboardFullAccessState {
                    if nextState == .liveVerified && keyboardFullAccessState != .liveVerified {
                      Haptics.success()
                    }
                    keyboardFullAccessState = nextState
                    systemKeyboardEnabled = KeyboardTransfer.systemKeyboardStatus()
                  }
                  try? await Task.sleep(for: .milliseconds(250))
                }
              }

            Button {
              Haptics.tap()
              if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
              }
            } label: {
              Label("前往系统设置配置键盘与完全访问", systemImage: "keyboard")
            }
          }
        } header: {
          Text("文本输入")
        } footer: {
          if !appGroupReady {
            Text("检测到键盘扩展存在，但当前签名缺少共享 App Group 权限，无法启用。若使用 SideStore 安装完整版，请在弹窗中选择「Register App ID for Each Extension」。")
          } else {
            Text("开启后，Agent 在聚焦输入框并调用输入时会自动切换至 TapSeek Keyboard 完成输入，不再使用剪贴板粘贴。\n首次配置步骤：前往系统「设置 → 通用 → 键盘 → 键盘 → 添加新键盘 → TapSeek Keyboard」，随后点进 TapSeek Keyboard 开启「允许完全访问」（仅用于本机 App Group 共享容器同步单次文本与回执，不联网、不读取剪贴板、不记录历史输入）。")
          }
        }
      }

      Section {
        HStack {
          Text("配对文件")
          Spacer()
          Text(controller.pairingFileReady ? "已就绪" : "未导入")
            .foregroundStyle(controller.pairingFileReady ? HarnessTheme.success : .secondary)
        }

        HStack {
          Button(controller.pairingFileReady ? "更换配对文件 (.plist / .rppairing)" : "导入配对文件 (.plist / .rppairing)") {
            Haptics.tap()
            showPairingImporter = true
          }
          Spacer()
          if controller.pairingFileReady {
            Button("清除", role: .destructive) {
              Haptics.tap()
              Task { await controller.removePairingFile() }
            }
          }
        }

        if !controller.pairingStatusNote.isEmpty {
          Text(controller.pairingStatusNote)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      } header: {
        Text("RemotePairing 凭据")
      } footer: {
        Text("配对文件加密保存在本机沙箱（0600 权限，不参与 iCloud 备份）。也可在「文件」App 或隔空投送中直接点「分享 → TapSeek」一键导入；若已安装 SideStore，可在文件选择器中直接复用其 Documents 内的 PairingFile_RemoteRP.plist。")
      }

      Section {
        Picker("环回模式", selection: $transportMode) {
          ForEach(LocalLoopbackTransportMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .onChange(of: transportMode) { _, next in
          OnDeviceTransportSettings.saveMode(next)
          switch coreDevice.state {
          case .connected, .connecting:
            Task { await coreDevice.disconnect() }
          default:
            break
          }
        }

        if transportMode == .directLoopback {
          HStack {
            Text("回环地址")
            Spacer()
            TextField(DirectLoopbackConfig.defaultHost, text: $directHost)
              .keyboardType(.numbersAndPunctuation)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .multilineTextAlignment(.trailing)
              .font(.subheadline.monospaced())
              .onChange(of: directHost) { _, value in
                UserDefaults.standard.set(
                  value.trimmingCharacters(in: .whitespacesAndNewlines),
                  forKey: OnDeviceTransportSettings.directHostKey
                )
              }
          }

          HStack {
            Text("配对端口")
            Spacer()
            TextField(String(DirectLoopbackConfig.defaultRPPort), text: $directRPPortText)
              .keyboardType(.numberPad)
              .multilineTextAlignment(.trailing)
              .font(.subheadline.monospacedDigit())
              .onChange(of: directRPPortText) { _, value in
                if let port = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)),
                  port >= 49152 && port <= 65535
                {
                  UserDefaults.standard.set(port, forKey: OnDeviceTransportSettings.directRPPortKey)
                }
              }
          }

          if let err = directValidationError {
            Text(err)
              .font(.caption)
              .foregroundStyle(HarnessTheme.warning)
          }
        }
      } header: {
        Text("本地环回传输")
      } footer: {
        Text(transportMode.summary)
      }

      if coreDevice.isSupportedInThisBuild && transportMode == .wireGuard {
        Section {
          DisclosureGroup("WireGuard 节点配置") {
            Button("复制标准 WireGuard 节点（含私钥）") {
              do {
                let conf = try OnDeviceWireGuardConfig.load(createIfMissing: true).standardConfig()
                UIPasteboard.general.setItems(
                  [[UTType.plainText.identifier: conf]],
                  options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                wgNote = "已复制标准 WireGuard 节点配置（60 秒内有效）。请勿分享私钥。"
              } catch { wgNote = error.localizedDescription }
            }

            #if (IUA_COREDEVICE_DRIVER || (DEBUG && IUA_WG_TEST && IUA_CD_TEST)) && !targetEnvironment(simulator)
              DisclosureGroup("强杀后快速重连（备用节点）") {
                Text("先确认 10.7.1.1 和 10.7.2.1 未被占用，再导入备用节点。")
                  .font(.caption)
                  .foregroundStyle(.secondary)
                Button("复制两个备用 WireGuard 节点（含私钥）") {
                  do {
                    let configs = try OnDeviceWireGuardConfig.routes(
                      primary: OnDeviceWireGuardConfig.load(), create: true)
                    let nodes = try (1...2)
                      .map { try configs[$0].standardConfig(slot: $0) }
                      .joined(separator: "\n\n")
                    UIPasteboard.general.setItems(
                      [[UTType.plainText.identifier: nodes]],
                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                    wgNote = "已复制两个备用 WireGuard 节点配置（60 秒内有效）。请勿分享私钥。"
                  } catch { wgNote = error.localizedDescription }
                }
                Toggle("下次启动允许使用备用节点", isOn: $standbyEnabled)
              }
            #endif

            Text(wgNote.isEmpty ? "提供标准 WireGuard [Interface]/[Peer] 节点配置；已有配置时无需重复添加。" : wgNote)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        } header: {
          Text("内置 WireGuard 环回")
        }
      }
    }
    .navigationTitle("同机屏幕控制")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      systemKeyboardEnabled = KeyboardTransfer.systemKeyboardStatus()
      keyboardFullAccessState = KeyboardTransfer.fullAccessState()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        systemKeyboardEnabled = KeyboardTransfer.systemKeyboardStatus()
        keyboardFullAccessState = KeyboardTransfer.fullAccessState()
      }
    }
    .alert(
      systemKeyboardEnabled == false
        ? "尚未添加 TapSeek 键盘"
        : (!keyboardFullAccessState.isVerified ? "请确认已开启「允许完全访问」" : "请确认已添加 TapSeek 键盘"),
      isPresented: $showKeyboardEnableGuard
    ) {
      Button("前往系统设置") {
        if let url = URL(string: UIApplication.openSettingsURLString) {
          UIApplication.shared.open(url)
        }
      }
      Button(systemKeyboardEnabled == false ? "仍要开启" : "我已配置，确认开启") {
        useKeyboard = true
        Haptics.tap()
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text(
        systemKeyboardEnabled == false
          ? "未在系统键盘列表中检测到 TapSeek Keyboard。未添加或未开启「允许完全访问」会导致跨 App 输入中止。\n\n请先前往：系统「设置 → 通用 → 键盘 → 键盘 → 添加新键盘 → TapSeek Keyboard」，再点进 TapSeek Keyboard 开启「允许完全访问」（仅用于本机共享容器回执，不联网、不读剪贴板）。"
          : "尚未检测到 TapSeek Keyboard 的完全访问回执。请确认已在系统「设置 → 通用 → 键盘 → 键盘 → TapSeek Keyboard」中开启「允许完全访问」（仅用于本机共享容器回执，不联网、不读剪贴板），也可在设置页下方验证框切出一次键盘立即确认。"
      )
    }
    .fileImporter(
      isPresented: $showPairingImporter,
      allowedContentTypes: [.propertyList, .data],
      allowsMultipleSelection: false
    ) { result in
      if case .success(let urls) = result, let url = urls.first {
        Task { await controller.importPairingFile(from: url) }
      }
    }
  }
}

// MARK: - Subpage 4: Live Activity & PiP Experience

private struct LiveExperienceSettingsView: View {
  @AppStorage(AgentPiPHUD.autoEnableDefaultsKey) private var pipSubtitleEnabled = false
  @AppStorage("iua.bgContinuedBannerEnabled") private var bgContinuedBannerEnabled = false
  @State private var bridgeMonitor = AgentBridgeMonitor.shared

  var body: some View {
    Form {
      if HostRuntime.supportsLiveActivities {
        Section {
          HStack {
            Text("实时事件通道")
            Spacer()
            Text(bridgeMonitor.isConnected ? "已连接 SSE" : "待连接")
              .font(.footnote)
              .foregroundStyle(bridgeMonitor.isConnected ? HarnessTheme.success : .secondary)
          }

          HStack {
            Text("灵动岛常驻监控")
            Spacer()
            Button(bridgeMonitor.isLiveActivityRunning ? "关闭灵动岛" : "启动灵动岛") {
              Haptics.tap()
              if bridgeMonitor.isLiveActivityRunning {
                bridgeMonitor.stopLiveActivity()
              } else {
                bridgeMonitor.startLiveActivity()
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }

          if !bridgeMonitor.liveActivityStatusMessage.isEmpty {
            Text(bridgeMonitor.liveActivityStatusMessage)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        } header: {
          Text("灵动岛进度与审批")
        } footer: {
          Text("默认使用紧凑灵动岛展示步进进度（不遮挡其他 App 画面），长按可展开查看步骤与审批。")
        }
      } else {
        Section {
          Label(
            "当前安装包未包含灵动岛扩展。如需灵动岛，请安装 TapSeek-Full.ipa 并在 SideStore 保留扩展。",
            systemImage: "info.circle"
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
      }

      Section {
        Toggle("实时思考字幕浮窗（画中画）", isOn: $pipSubtitleEnabled)
          .onChange(of: pipSubtitleEnabled) { _, enabled in
            Haptics.tap()
            if !enabled {
              AgentPiPHUD.shared.stop()
            }
          }

        Toggle("系统后台进度横幅（iOS 26+）", isOn: $bgContinuedBannerEnabled)
      } header: {
        Text("可选浮窗与系统横幅")
      } footer: {
        Text("两项均默认关闭。画中画会拦截覆盖区域内的触控；系统后台横幅可能遮挡目标 App 顶部导航栏，仅建议按需开启。")
      }
    }
    .navigationTitle("灵动岛与悬浮体验")
    .navigationBarTitleDisplayMode(.inline)
  }
}

// MARK: - Subpage 5: Siri & Mac Bridge

private struct SiriBridgeSettingsView: View {
  @Binding var siriMode: SiriExecutionMode
  @State private var siriBridgeURL = SiriBridgeClient.savedURLString()
  @State private var siriBridgeToken = ""
  @State private var siriBridgeStatus = ""
  @State private var testingBridge = false

  var body: some View {
    Form {
      Section {
        Picker("Siri 执行引擎", selection: $siriMode) {
          ForEach(SiriExecutionMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .onChange(of: siriMode) { _, val in
          SiriExecutionMode.save(val)
        }
      } header: {
        Text("语音触发策略")
      } footer: {
        Text("直接对 Siri 说「用 Agent」「让 Agent 帮我」或绑定操作按钮，即可触发执行并原轮播报结果。")
      }

      Section {
        DisclosureGroup("电脑端 iua-mcp 桥接（可选）") {
          VStack(alignment: .leading, spacing: 4) {
            Text("电脑端 iua-mcp 地址")
              .font(.caption)
              .foregroundStyle(.secondary)
            TextField("http://192.0.2.10:9288/siri", text: $siriBridgeURL)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .keyboardType(.URL)
              .font(.callout.monospaced())
              .onChange(of: siriBridgeURL) { _, val in
                SiriBridgeClient.saveURLString(val)
              }
          }

          SecureField("桥接口令（非本机环回监听必填 Bearer Token）", text: $siriBridgeToken)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())

          HStack {
            Button(testingBridge ? "测试中…" : "保存并测试连通") {
              Haptics.tap()
              SiriBridgeClient.saveURLString(siriBridgeURL)
              let tok = siriBridgeToken.trimmingCharacters(in: .whitespacesAndNewlines)
              if !tok.isEmpty {
                try? Credential.update(tok, account: SiriBridgeClient.tokenAccount)
                siriBridgeToken = ""
              }
              testingBridge = true
              siriBridgeStatus = ""
              Task {
                defer { testingBridge = false }
                do {
                  siriBridgeStatus = try await SiriBridgeClient.healthCheck()
                } catch {
                  siriBridgeStatus = error.localizedDescription
                }
              }
            }
            .disabled(testingBridge)

            Spacer()

            if !siriBridgeStatus.isEmpty {
              Text(siriBridgeStatus)
                .font(.caption)
                .foregroundStyle(siriBridgeStatus.hasPrefix("已连通") ? HarnessTheme.success : HarnessTheme.warning)
            }
          }
        }
      } header: {
        Text("进阶配置")
      } footer: {
        Text("默认优先在本机脱机执行；仅在需要将语音指令转发至 Mac 端 Codex / Claude Code 时配置。")
      }
    }
    .navigationTitle("Siri 与电脑端桥接")
    .navigationBarTitleDisplayMode(.inline)
  }
}

// MARK: - Subpage 6: Runtime Package & Integrity Pin

private struct RuntimePackageSettingsView: View {
  @Bindable var controller: HarnessController
  @State private var copiedField: String?

  private var addressStatus: Local.URLValidation {
    Local.validateAddress(controller.runtimeAddress)
  }

  var body: some View {
    Form {
      Section {
        HStack {
          Text("运行包状态")
          Spacer()
          if let engine = controller.engine {
            let mb = Double(engine.bytes) / 1_048_576.0
            Text(String(format: "已校验 · %.2f MB", mb))
              .foregroundStyle(HarnessTheme.success)
          } else {
            Text("未安装")
              .foregroundStyle(HarnessTheme.warning)
          }
        }

        HStack {
          Text("地址检查")
          Spacer()
          Text(addressStatus.label)
            .foregroundStyle(addressStatus.color)
        }

        TextField("https://…/dsh.js", text: $controller.runtimeAddress, axis: .vertical)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
          .font(.callout.monospaced())

        HStack {
          Button(controller.runtimeLoading ? "正在验证…" : "下载并验证") {
            Haptics.tap()
            Task { await controller.downloadRuntime() }
          }
          .disabled(controller.runtimeLoading || !addressStatus.isUsable)

          Spacer()

          if !Local.address.isEmpty && controller.runtimeAddress != Local.address {
            Button("恢复默认") {
              Haptics.tap()
              controller.runtimeAddress = Local.address
            }
            .font(.callout)
          }
        }
      } header: {
        Text("DeepSeek Harness 运行包")
      } footer: {
        #if DEBUG
          Text("Release 仅接受 HTTPS；Debug 额外允许局域网 .local 与 127.0.0.1。")
        #else
          Text("仅接受 HTTPS 地址，不支持嵌入账号或密码。")
        #endif
      }

      Section("固定校验指纹") {
        copyableRow(title: "上游提交", value: Local.commit, field: "commit")
        copyableRow(title: "SHA-256 校验值", value: Local.pin, field: "pin")
      }
    }
    .navigationTitle("运行包与校验")
    .navigationBarTitleDisplayMode(.inline)
  }

  private func copyableRow(title: String, value: String, field: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(title)
          .font(.subheadline)
        Spacer()
        Button(copiedField == field ? "已复制" : "复制") {
          UIPasteboard.general.string = value
          Haptics.success()
          withAnimation { copiedField = field }
          Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedField == field {
              withAnimation { copiedField = nil }
            }
          }
        }
        .font(.caption.weight(.medium))
        .buttonStyle(.borderless)
        .foregroundStyle(copiedField == field ? HarnessTheme.success : HarnessTheme.accent)
      }
      Text(value)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
    }
    .padding(.vertical, 2)
  }
}

// MARK: - Subpage 7: Developer Diagnostics (Isolated Debug/Test Tools)

private struct DeveloperDiagnosticsSettingsView: View {
  @State private var coreDevice = ScreenConnection.shared
  @State private var syntheticReceipt = ""

  var body: some View {
    Form {
      #if DEBUG
        LoopbackSection()

        Section {
          Button("生成本机合成回执") {
            Haptics.tap()
            syntheticReceipt = Intake.echo(id: UUID(), text: "测试").spokenText
          }
          .accessibilityIdentifier("diagnostics.syntheticEcho")

          if !syntheticReceipt.isEmpty {
            Text(syntheticReceipt)
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
        } header: {
          Text("入口格式自检（仅 Debug）")
        } footer: {
          Text("仅验证本机响应格式（Intake.echo），结果仅在此处显示，不会污染主会话流。")
        }
      #else
        Section {
          Text("当前为 Release 构建，调试与回环工具已自动隐藏。")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      #endif
    }
    .navigationTitle("开发者诊断")
    .navigationBarTitleDisplayMode(.inline)
  }
}

// MARK: - Subpage 8: App Icon (Standard + Easter Egg) & About

private struct AppIconSettingsView: View {
  @Environment(\.colorScheme) private var scheme
  @AppStorage(AppIconPreference.storageKey) private var appIconRaw = AppIconPreference.standard.rawValue
  @State private var switching = false
  @State private var errorMessage: String?

  private var selected: AppIconPreference {
    AppIconPreference(rawValue: appIconRaw) ?? .standard
  }

  var body: some View {
    List {
      Section {
        ForEach(AppIconPreference.allCases) { option in
          Button {
            select(option)
          } label: {
            HStack(spacing: 14) {
              Image(option.previewAssetName)
                .resizable()
                .scaledToFit()
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                  RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(HarnessTheme.hairline(scheme), lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(scheme == .dark ? 0.30 : 0.08), radius: 5, y: 2)

              VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                  Text(option.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                  if option == .maid {
                    Text("彩蛋")
                      .font(.caption2.weight(.medium))
                      .foregroundStyle(HarnessTheme.accent)
                      .padding(.horizontal, 6)
                      .padding(.vertical, 2)
                      .background(HarnessTheme.accent.opacity(0.12), in: Capsule())
                  }
                }
                Text(option.subtitle)
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }

              Spacer()

              if selected == option {
                Image(systemName: "checkmark.circle.fill")
                  .font(.title3)
                  .foregroundStyle(HarnessTheme.accent)
              }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(switching)
          .accessibilityAddTraits(selected == option ? .isSelected : [])
          .accessibilityIdentifier("settings.appIcon.\(option.rawValue)")
        }
      } footer: {
        Text("切换后将同步更新主屏幕桌面图标与应用内标识。")
      }

      if let errorMessage {
        Section {
          Text(errorMessage)
            .font(.caption)
            .foregroundStyle(HarnessTheme.warning)
        }
      }
    }
    .navigationTitle("应用图标")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      appIconRaw = AppIconPreference.current.rawValue
    }
  }

  private func select(_ option: AppIconPreference) {
    guard !switching else { return }
    switching = true
    errorMessage = nil
    Haptics.tap()
    Task { @MainActor in
      defer { switching = false }
      do {
        try await AppIconPreference.apply(option)
        appIconRaw = option.rawValue
        Haptics.success()
      } catch {
        errorMessage = "切换图标失败：\(error.localizedDescription)"
        Haptics.warning()
      }
    }
  }
}

private struct AboutTapSeekSettingsView: View {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage(AppIconPreference.storageKey) private var appIconRaw = AppIconPreference.standard.rawValue
  @State private var liveActivitiesAuthorized = HostRuntime.liveActivitiesAuthorized
  @State private var systemKeyboardEnabled: Bool? = KeyboardTransfer.systemKeyboardStatus()
  @State private var keyboardFullAccessState: KeyboardTransfer.FullAccessState = KeyboardTransfer.fullAccessState()

  private var activeIcon: AppIconPreference {
    AppIconPreference(rawValue: appIconRaw) ?? .standard
  }

  private var buildVariantLabel: String {
    let hasLiveActivity = HostRuntime.liveActivityExtensionBundled
    let hasKeyboard = KeyboardTransfer.bundled
    #if DEBUG
      return "Debug"
    #elseif IUA_COREDEVICE_DRIVER
      if hasLiveActivity && hasKeyboard {
        return "Release · 完整版"
      } else if hasLiveActivity || hasKeyboard {
        return "Release · 自定义扩展"
      }
      return "Release · 精简版"
    #else
      return "Release · 无驱动"
    #endif
  }

  private var liveActivityStatus: (text: String, color: Color, needsSettings: Bool) {
    if !HostRuntime.supportsLiveActivities {
      return ("未包含扩展", .secondary, false)
    }
    if liveActivitiesAuthorized {
      return ("已就绪", HarnessTheme.success, false)
    }
    return ("系统未开启实时活动", HarnessTheme.warning, true)
  }

  private var keyboardStatus: (text: String, color: Color, needsSettings: Bool) {
    if !KeyboardTransfer.bundled {
      return ("未包含扩展", .secondary, false)
    }
    if KeyboardTransfer.location == nil {
      return ("缺少 App Group 权限", HarnessTheme.warning, false)
    }
    if systemKeyboardEnabled == true {
      switch keyboardFullAccessState {
      case .liveVerified:
        return ("已就绪（当前已验证）", HarnessTheme.success, false)
      case .previouslyVerified:
        return ("已添加（曾验证完全访问）", HarnessTheme.success, false)
      case .unverified:
        return ("已添加（待验证完全访问）", HarnessTheme.warning, true)
      }
    }
    if systemKeyboardEnabled == false {
      return ("未添加到系统键盘", HarnessTheme.warning, true)
    }
    switch keyboardFullAccessState {
    case .liveVerified:
      return ("已就绪（当前已验证）", HarnessTheme.success, false)
    case .previouslyVerified:
      return ("曾验证完全访问（可复验）", HarnessTheme.success, false)
    case .unverified:
      return ("扩展已装（请添加并开启完全访问）", .secondary, true)
    }
  }

  private func refreshExtensionStatuses() {
    appIconRaw = AppIconPreference.current.rawValue
    liveActivitiesAuthorized = HostRuntime.liveActivitiesAuthorized
    systemKeyboardEnabled = KeyboardTransfer.systemKeyboardStatus()
    keyboardFullAccessState = KeyboardTransfer.fullAccessState()
  }

  private var dshVersionLabel: String {
    let ver = Local.runtimeVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    let shortCommit = String(Local.commit.prefix(8))
    switch (ver.isEmpty, shortCommit.isEmpty) {
    case (false, false): return "v\(ver) · \(shortCommit)"
    case (false, true): return "v\(ver)"
    case (true, false): return shortCommit
    case (true, true): return "未知"
    }
  }

  private struct CreditItem: Identifiable {
    let id: String
    let name: String
    let detail: String
    let url: URL?
  }

  private static let credits: [CreditItem] = [
    CreditItem(
      id: "dsh",
      name: "DeepSeek Harness",
      detail: "核心 Agent 运行时、工具调用循环与插件生态",
      url: URL(string: "https://github.com/deepseek-ai/deepseek-harness")
    ),
    CreditItem(
      id: "idevice",
      name: "jkcoxson/idevice (MIT)",
      detail: "Rust CoreDevice / RemotePairing / RSD 协议实现",
      url: URL(string: "https://github.com/jkcoxson/idevice")
    ),
    CreditItem(
      id: "wireguard-go",
      name: "wireguard-go (MIT)",
      detail: "进程内用户态本地 WireGuard 环回网络栈",
      url: URL(string: "https://git.zx2c4.com/wireguard-go")
    ),
    CreditItem(
      id: "gvisor",
      name: "gVisor netstack (Apache-2.0)",
      detail: "wireguard-go 内嵌用户态 TCP/IP 协议栈",
      url: URL(string: "https://github.com/google/gvisor")
    ),
    CreditItem(
      id: "dsh-deps",
      name: "Cordis · Cosmokit · Schemastery · zod",
      detail: "DSH 运行时插件容器与 Schema 校验基础组件",
      url: nil
    ),
  ]

  var body: some View {
    Form {
      Section {
        VStack(spacing: 10) {
          Image(activeIcon.previewAssetName)
            .resizable()
            .scaledToFit()
            .frame(width: 76, height: 76)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
              RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(HarnessTheme.hairline(scheme), lineWidth: 0.6)
            )
            .shadow(color: .black.opacity(scheme == .dark ? 0.30 : 0.10), radius: 8, y: 3)

          Text("TapSeek")
            .font(.title2.weight(.semibold))
            .tracking(-0.3)

          Text("你说任务，它来操作手机。")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
      }

      Section("版本与运行时") {
        HStack {
          Text("应用版本")
          Spacer()
          Text("v\(Local.appVersion) (\(Local.buildNumber))")
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }

        HStack {
          Text("DeepSeek Harness")
          Spacer()
          Text(dshVersionLabel)
            .font(.subheadline.monospaced())
            .foregroundStyle(.secondary)
        }

        if !Local.pin.isEmpty {
          HStack {
            Text("运行包校验")
            Spacer()
            Text("\(String(Local.pin.prefix(12)))…\(Local.bundledRuntimeURL != nil ? " · 内置" : "")")
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
          }
        }

        HStack {
          Text("构建形态")
          Spacer()
          Text(buildVariantLabel)
            .foregroundStyle(.secondary)
        }
      }

      Section {
        let la = liveActivityStatus
        HStack {
          Label("灵动岛实时活动", systemImage: "sparkles.rectangle.stack")
            .foregroundStyle(.primary)
          Spacer()
          Text(la.text)
            .font(.footnote)
            .foregroundStyle(la.color)
        }

        let kb = keyboardStatus
        HStack {
          Label("TapSeek 安全键盘", systemImage: "keyboard")
            .foregroundStyle(.primary)
          Spacer()
          Text(kb.text)
            .font(.footnote)
            .foregroundStyle(kb.color)
        }

        if la.needsSettings || kb.needsSettings {
          Button {
            Haptics.tap()
            if let url = URL(string: UIApplication.openSettingsURLString) {
              UIApplication.shared.open(url)
            }
          } label: {
            Label("前往系统设置开启权限或添加键盘", systemImage: "gearshape")
          }
        }
      } header: {
        Text("扩展与特性检测")
      } footer: {
        Text("安装完整版时若在 SideStore 移除了扩展或选用了 Use Main Profile，此处会提示缺失状态。返回本页时自动刷新检测。")
      }

      Section("项目地址") {
        if let repoURL = URL(string: "https://github.com/izumedonabe/TapSeek") {
          Link(destination: repoURL) {
            HStack {
              Label("GitHub 仓库", systemImage: "chevron.left.forwardslash.chevron.right")
                .foregroundStyle(.primary)
              Spacer()
              Text("izumedonabe/TapSeek")
                .font(.footnote)
                .foregroundStyle(.secondary)
              Image(systemName: "arrow.up.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            }
          }
        }

        if let releaseURL = URL(string: "https://github.com/izumedonabe/TapSeek/releases") {
          Link(destination: releaseURL) {
            HStack {
              Label("版本发布与更新", systemImage: "shippingbox")
                .foregroundStyle(.primary)
              Spacer()
              Text("Releases")
                .font(.footnote)
                .foregroundStyle(.secondary)
              Image(systemName: "arrow.up.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            }
          }
        }
      }

      Section {
        ForEach(Self.credits) { item in
          if let url = item.url {
            Link(destination: url) {
              HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                  Text(item.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                  Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                  .font(.caption2.weight(.semibold))
                  .foregroundStyle(.tertiary)
              }
              .padding(.vertical, 2)
            }
          } else {
            VStack(alignment: .leading, spacing: 3) {
              Text(item.name)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
              Text(item.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
          }
        }
      } header: {
        Text("开源致谢")
      } footer: {
        Text("感谢上述开源项目让移动端本地 Agent 与免 Mac 同机控屏成为可能。")
      }
    }
    .navigationTitle("关于 TapSeek")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      refreshExtensionStatuses()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        refreshExtensionStatuses()
      }
    }
  }
}

// MARK: - Provider Editor & System Prompt Sheets

private struct ProviderEditorSheet: View {
  @Environment(\.dismiss) private var dismiss
  let controller: HarnessController
  let existing: LLMProviderProfile?

  @State private var name = ""
  @State private var baseURL = ""
  @State private var apiProtocol: LLMAPIProtocol = .openaiChat
  @State private var apiKey = ""
  @State private var customModel = ""

  var body: some View {
    NavigationStack {
      Form {
        if existing == nil {
          Section("快速预设") {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 8) {
                ForEach(LLMProviderProfile.templates(), id: \.name) { item in
                  Button(item.name) {
                    Haptics.tap()
                    name = item.name == "自定义" ? "" : item.name
                    baseURL = item.baseURL
                    apiProtocol = item.apiProtocol
                  }
                  .font(.caption.weight(.medium))
                  .padding(.horizontal, 12)
                  .padding(.vertical, 6)
                  .background(.quaternary, in: Capsule())
                  .foregroundStyle(.primary)
                }
              }
              .padding(.vertical, 2)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
          }
        }

        Section("服务商配置") {
          Picker("协议类型", selection: $apiProtocol) {
            ForEach(LLMAPIProtocol.allCases) { proto in
              Text(proto.displayName).tag(proto)
            }
          }
          TextField("名称（如 Anthropic / OpenAI / 中转）", text: $name)
            .autocorrectionDisabled()
          TextField(
            "Base URL（如 \(apiProtocol.defaultBaseURLPlaceholder)）",
            text: $baseURL
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
          .font(.callout.monospaced())
          SecureField(
            existing == nil
              ? (apiProtocol == .anthropic ? "x-api-key（sk-ant-...）" : "API Key（本地网关可留空）")
              : "留空则保持原密钥不变",
            text: $apiKey
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .font(.callout.monospaced())
          TextField("可选：手动指定默认模型 ID", text: $customModel)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())
        }
      }
      .navigationTitle(existing == nil ? "添加模型服务商" : "编辑服务商")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("保存并拉取") {
            let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let saved = controller.saveProvider(
              id: existing?.id,
              name: name,
              baseURL: baseURL,
              apiProtocol: apiProtocol,
              apiKey: existing == nil ? trimmedKey : (trimmedKey.isEmpty ? nil : trimmedKey),
              selectedModel: customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? existing?.selectedModel
                : customModel,
              makeActive: true
            )
            Haptics.success()
            dismiss()
            Task { await controller.fetchModels(forProviderID: saved.id) }
          }
          .fontWeight(.semibold)
          .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .onAppear {
        if let existing {
          name = existing.name
          baseURL = existing.baseURL
          apiProtocol = existing.apiProtocol
          customModel = existing.selectedModel
        }
      }
    }
  }
}

private struct SystemPromptEditorView: View {
  @Binding var text: String
  let onSave: () -> Void

  var body: some View {
    Form {
      Section {
        TextEditor(text: $text)
          .frame(minHeight: 200)
          .font(.body)
          .onChange(of: text) { _, _ in onSave() }
      } header: {
        Text("全局默认系统提示词")
      } footer: {
        Text("新建会话时将作为基础指令注入。")
      }

      Section {
        Button("恢复默认提示词") {
          text = HarnessSessionRecord.defaultSystemPrompt
          onSave()
          Haptics.tap()
        }
      }
    }
    .navigationTitle("系统提示词")
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct LoopbackSection: View {
  @State private var checking = false
  @State private var report: String?

  var body: some View {
    Section {
      Button {
        Haptics.tap()
        checking = true
        report = nil
        Task {
          defer { checking = false }
          let host = OnDeviceTransportSettings.directHost()
          let summary = await LoopbackCheck.run(host: host).summary
          withAnimation(.easeOut(duration: 0.2)) {
            report = summary
          }
          Haptics.success()
        }
      } label: {
        HStack {
          Text(checking ? "正在检查本机回环…" : "检查本机回环")
            .foregroundStyle(.primary)
          Spacer()
          if checking {
            ProgressView().controlSize(.small)
          }
        }
      }
      .disabled(checking)
      .accessibilityIdentifier("loopback.run")

      if let report {
        Text(report)
          .font(.subheadline)
          .foregroundStyle(report.contains("通过") ? HarnessTheme.success : HarnessTheme.warning)
          .accessibilityIdentifier("loopback.result")
      }
    } header: {
      Text("TCP 回环诊断")
    } footer: {
      #if targetEnvironment(simulator)
        Text("仅测试模拟器内的 127.0.0.1；真机支持本地环回直连与内置 WireGuard 环回两种通道。")
      #else
        Text("检查当前系统 TUN 是否能将目标回环地址反射回本机；不验证配对文件或 CoreDevice。")
      #endif
    }
  }
}
