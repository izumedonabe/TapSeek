import SwiftUI

@main
struct IUAApp: App {
  init() { KeyboardSender.clear() }

  @AppStorage("appearance") private var appearanceRaw = AppearancePreference.system.rawValue
  @AppStorage(AppOperationMode.storageKey) private var operationModeRaw = AppOperationMode.embeddedAgent.rawValue
  @State private var importAlertTitle = ""
  @State private var importAlertMessage = ""
  @State private var showImportAlert = false
  @State private var pendingPairingData: Data?
  @State private var pendingPairingName = ""
  @State private var showReplacePairingConfirm = false

  private var operationMode: AppOperationMode {
    AppOperationMode(rawValue: operationModeRaw) ?? .embeddedAgent
  }

  @ViewBuilder
  private var primaryWorkspace: some View {
    switch operationMode {
    case .embeddedAgent:
      DashboardView()
    case .mcpServerOnly:
      MCPServerDashboardView()
    }
  }

  private var preferredScheme: ColorScheme? {
    let args = ProcessInfo.processInfo.arguments
    if args.contains("--force-dark") { return .dark }
    if args.contains("--force-light") { return .light }
    return AppearancePreference(rawValue: appearanceRaw)?.colorScheme
  }

  var body: some Scene {
    WindowGroup {
      rootView
        .preferredColorScheme(preferredScheme)
        .task {
          #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--verify-keyboard") { return }
          #endif
          IUAShortcutsProvider.updateAppShortcutParameters()
          AgentBridgeMonitor.shared.configureOnLaunch()
        }
        .onOpenURL { url in
          guard url.isFileURL else { return }
          let fileName = url.lastPathComponent
          Task {
            do {
              let data = try await Task.detached(priority: .userInitiated) {
                try OnDevicePairingStore.readValidatedPairingData(from: url)
              }.value
              await MainActor.run {
                if HarnessController.shared.pairingFileReady {
                  pendingPairingData = data
                  pendingPairingName = fileName
                  showReplacePairingConfirm = true
                } else {
                  Task { @MainActor in
                    let ok = await HarnessController.shared.importPairingData(
                      data, sourceLabel: fileName
                    )
                    importAlertTitle = ok ? "配对文件已导入" : "配对文件导入失败"
                    importAlertMessage = HarnessController.shared.pairingStatusNote
                    showImportAlert = true
                  }
                }
              }
            } catch {
              await MainActor.run {
                Haptics.warning()
                importAlertTitle = "配对文件导入失败"
                importAlertMessage = error.localizedDescription
                showImportAlert = true
              }
            }
          }
        }
        .alert("替换现有配对文件？", isPresented: $showReplacePairingConfirm) {
          Button("替换", role: .destructive) {
            guard let data = pendingPairingData else { return }
            let name = pendingPairingName
            pendingPairingData = nil
            pendingPairingName = ""
            Task { @MainActor in
              let ok = await HarnessController.shared.importPairingData(data, sourceLabel: name)
              importAlertTitle = ok ? "配对文件已替换" : "配对文件导入失败"
              importAlertMessage = HarnessController.shared.pairingStatusNote
              showImportAlert = true
            }
          }
          Button("取消", role: .cancel) {
            pendingPairingData = nil
            pendingPairingName = ""
          }
        } message: {
          Text("当前已导入有效配对文件。是否使用「\(pendingPairingName)」覆盖？替换后会断开当前同机控制连接。")
        }
        .alert(importAlertTitle, isPresented: $showImportAlert) {
          Button("好", role: .cancel) {}
        } message: {
          Text(importAlertMessage)
        }
    }
  }

  @ViewBuilder
  private var rootView: some View {
    #if DEBUG
      if ProcessInfo.processInfo.arguments.contains("--verify-keyboard") {
        KeyboardCheckView()
      } else {
        normalView
      }
    #else
      normalView
    #endif
  }

  @ViewBuilder
  private var normalView: some View {
    #if DEBUG && targetEnvironment(simulator)
      if ProcessInfo.processInfo.arguments.contains("--iua-fixture") {
        AnimatedFixture()
      } else {
        primaryWorkspace
      }
    #elseif DEBUG
      if PiPVerifyView.isRequested {
        PiPVerifyView()
      } else if BackgroundKeepAliveVerifyView.requestedSeconds != nil {
        BackgroundKeepAliveVerifyView()
      } else if IUAE2EVerifyView.isRequested {
        IUAE2EVerifyView()
      } else if AXStressVerifyView.isRequested {
        AXStressVerifyView()
      } else if ProcessInfo.processInfo.arguments.contains("--check-vpn-loopback") {
        DeviceLoopbackRun()
      } else {
        #if IUA_WG_TEST
          if let mode = LocalPeerRun.mode {
            LocalPeerRun(mode: mode)
          } else {
            primaryWorkspace
          }
        #else
          primaryWorkspace
        #endif
      }
    #else
      primaryWorkspace
    #endif
  }
}

#if DEBUG
/// Isolated fixture. No dashboard, agent, screen stream or clipboard.
private struct KeyboardCheckView: View {
  @Environment(\.scenePhase) private var phase
  @FocusState private var field: Int?
  @State private var stopped = false
  private let automatic = ProcessInfo.processInfo.arguments.contains("--auto-sample")
  @State private var first = ""
  @State private var second = ""
  @State private var request: KeyboardTransfer?
  @State private var note = "未发送"
  private let sample = "中文 Cafe\u{301} 👩🏽‍💻 Apple Intelligence"

  var body: some View {
    VStack(spacing: 10) {
      Text("TapSeek 键盘验证").font(.headline)
      TextField("输入框 A", text: $first).focused($field, equals: 1).accessibilityIdentifier("check.a")
      TextField("输入框 B", text: $second).focused($field, equals: 2).accessibilityIdentifier("check.b")
      if automatic {
        Text(note).multilineTextAlignment(.center)
        Button("停止并清理") { stop() }
      } else {
        HStack {
          Button("准备") {
            do {
              KeyboardSender.clear()
              request = try KeyboardSender.prepare()
              note = "准备中"
            } catch { note = "共享失败" }
          }.accessibilityIdentifier("check.prepare")
          Button("发送样本") {
            guard let request else { return }
            do {
              try KeyboardSender.commit(sample, for: request)
              note = "等待回读"
            } catch { note = "已拒绝" }
          }.accessibilityIdentifier("check.send")
          Button("清理") { clear() }.accessibilityIdentifier("check.clear")
        }.buttonStyle(.bordered)
        Text(first == sample && second.isEmpty ? "样本匹配" : note)
      }
      Spacer()
    }
    .padding().textFieldStyle(.roundedBorder).autocorrectionDisabled()
    .task {
      if automatic { await runSample() }
    }
    .onChange(of: phase) { _, value in
      if automatic && value == .background { stop() }
    }
    .onDisappear { stop() }
  }

  private func stop() {
    stopped = true
    field = nil
    clear()
  }

  /// Only the fixed sample is available in this mode. It never queries
  /// another app, uses HID, starts a session or writes to the pasteboard.
  private var active: Bool {
    UIApplication.shared.applicationState == .active && !stopped && !Task.isCancelled
  }

  private func report(_ status: String) {
    FileHandle.standardError.write(Data("IUA_KEYBOARD_CHECK \(status)\n".utf8))
  }

  private func runSample() async {
    report("starting")
    defer {
      if !stopped { stop() }
      report("finished clean=\(KeyboardTransfer.location.map { !FileManager.default.fileExists(atPath: $0.path) } == true)")
    }
    do {
      for _ in 0..<50 {
        if active || stopped { break }
        try await Task.sleep(for: .milliseconds(200))
      }
      guard active else { report("inactive"); return }
      try await Task.sleep(for: .milliseconds(500))
      guard active else { report("inactive"); return }
      note = "请长按地球键，选择 TapSeek Keyboard。验证完成后会自动清理。"
      field = 1
      report("waiting")
      try await Task.sleep(for: .seconds(1))
      for attempt in 0..<40 {
        guard active, field == 1, first.isEmpty, second.isEmpty else { break }
        if attempt % 5 == 0 { report("attempt=\(attempt + 1)") }
        let message = try KeyboardSender.prepare()
        try await Task.sleep(for: .seconds(1))
        guard active, field == 1, first.isEmpty, second.isEmpty else { break }
        try KeyboardSender.commit(sample, for: message)
        try await Task.sleep(for: .milliseconds(800))
        KeyboardSender.clear(message)
        if first.isEmpty && second.isEmpty { continue }
        guard first == sample, second.isEmpty, active else { break }
        report("matched=1")
        note = "输入匹配，正在检查焦点切换…"
        try await Task.sleep(for: .milliseconds(500))
        guard field == 1, active else { break }
        let stale = try KeyboardSender.prepare()
        try await Task.sleep(for: .milliseconds(650))
        guard field == 1, active else { break }
        field = 2
        try await Task.sleep(for: .milliseconds(850))
        guard field == 2, active else { break }
        try KeyboardSender.commit("B", for: stale)
        try await Task.sleep(for: .seconds(1))
        let passed = first == sample && second.isEmpty && field == 2 && active
        stop()
        let clean = note == "已清理"
        report("focus_safe=\(passed) clean=\(clean)")
        note = passed && clean ? "验证通过，已清理" : "验证未通过，请检查共享文件"
        return
      }
    } catch { report("interrupted") }
    stop()
    report("stopped")
    note = "已停止验证"
  }

  private func clear() {
    KeyboardSender.clear()
    request = nil
    first = ""
    second = ""
    note = KeyboardTransfer.location.map { !FileManager.default.fileExists(atPath: $0.path) } == true
      ? "已清理" : "清理失败"
  }
}
#endif
