import AVFoundation
import AgentCore
import BackgroundTasks
import CryptoKit
import Foundation
import Observation
import UIKit

/// Keeps IUA alive in the background while the on-device Agent drives other iOS apps
/// (Calculator, Safari, WeChat, Settings, etc.), preventing iOS 30-second suspension.
/// Uses `.playback` with `.mixWithOthers`, interruption auto-recovery, and sub-audible PCM
/// so it never interrupts music or Siri while remaining genuinely active in `mediaserverd`.
@MainActor
final class BackgroundKeepAlive {
  static let shared = BackgroundKeepAlive()

  private var reasons: Set<String> = []
  private var engine: AVAudioEngine?
  private var player: AVAudioPlayerNode?
  private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
  private var interruptionObserver: NSObjectProtocol?
  private var resetObserver: NSObjectProtocol?
  private var continuedTaskActive = false
  private var continuedProgressTimer: Timer?
  private var continuedTaskCompletion: ((Bool) -> Void)?
  private var continuedTitleUpdater: ((String, String) -> Void)?
  private(set) var isActive = false
  private(set) var isContinuedTaskRunning = false
  private(set) var lastError: String?

  private init() {}

  func acquire(reason: String, title: String = "TapSeek 运行中", subtitle: String = "正在后台持续执行任务…") {
    reasons.insert(reason)
    if !isActive {
      startSilentLoop()
    }
    beginBackgroundGuardIfNeeded()
    startContinuedProcessingIfAvailable(title: title, subtitle: subtitle)
  }

  func updateStatus(title: String, subtitle: String) {
    continuedTitleUpdater?(title, subtitle)
  }

  func release(reason: String) {
    reasons.remove(reason)
    if reasons.isEmpty {
      stopSilentLoop()
      endBackgroundGuard()
      finishContinuedProcessing(success: true)
    }
  }

  static let bgContinuedBannerKey = "iua.bgContinuedBannerEnabled"

  private func startContinuedProcessingIfAvailable(title: String, subtitle: String) {
    #if !targetEnvironment(simulator)
      // Default OFF so Apple's expanded BGContinuedProcessingTask card does not obscure
      // the target app's top navigation bar during screenshots or HID taps.
      // Layer 1 (sub-audible AVAudioEngine + beginBackgroundTask) keeps IUA alive indefinitely.
      guard UserDefaults.standard.bool(forKey: Self.bgContinuedBannerKey) else { return }
      if #available(iOS 26.0, *) {
        guard !continuedTaskActive,
          let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty
        else { return }
        let taskID = "\(bundleID).agent.\(UUID().uuidString.prefix(8))"
        continuedTaskActive = true
        Self.registerContinuedTask(taskID: taskID, owner: self)
        let req = BGContinuedProcessingTaskRequest(
          identifier: taskID,
          title: title,
          subtitle: subtitle
        )
        req.strategy = .queue
        do {
          try BGTaskScheduler.shared.submit(req)
        } catch {
          continuedTaskActive = false
        }
      }
    #endif
  }

  #if !targetEnvironment(simulator)
    private struct UncheckedSendableBox<T>: @unchecked Sendable {
      let value: T
    }

    /// Registered from a `nonisolated` context so Swift 6 never emits an implicit
    /// `MainActor` executor assertion on `BGTaskScheduler`'s callback or `expirationHandler` queues.
    @available(iOS 26.0, *)
    private nonisolated static func registerContinuedTask(
      taskID: String,
      owner: BackgroundKeepAlive
    ) {
      let registered = BGTaskScheduler.shared.register(
        forTaskWithIdentifier: taskID,
        using: .main
      ) { [weak owner] task in
        guard let contTask = task as? BGContinuedProcessingTask else {
          task.setTaskCompleted(success: true)
          return
        }
        let box = UncheckedSendableBox(value: contTask)
        contTask.progress.totalUnitCount = 100
        contTask.progress.completedUnitCount = 5
        contTask.expirationHandler = { [weak owner] in
          Task { @MainActor [weak owner] in
            owner?.handleContinuedTaskExpired(box.value)
          }
        }
        Task { @MainActor [weak owner] in
          guard let owner else {
            box.value.setTaskCompleted(success: true)
            return
          }
          owner.attachContinuedTask(box.value)
        }
      }
      if !registered {
        Task { @MainActor [weak owner] in
          owner?.continuedTaskActive = false
        }
      }
    }

    @available(iOS 26.0, *)
    private func attachContinuedTask(_ contTask: BGContinuedProcessingTask) {
      let box = UncheckedSendableBox(value: contTask)
      isContinuedTaskRunning = true
      continuedTitleUpdater = { t, sub in
        box.value.updateTitle(t, subtitle: sub)
      }
      continuedTaskCompletion = { ok in
        box.value.progress.completedUnitCount = 100
        box.value.setTaskCompleted(success: ok)
      }
      // Keep progress gently ticking so iOS 26/27 scheduler never flags the task as stalled.
      continuedProgressTimer?.invalidate()
      continuedProgressTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
        if box.value.progress.completedUnitCount < 95 {
          box.value.progress.completedUnitCount += 1
        }
      }
      if reasons.isEmpty {
        finishContinuedProcessing(success: true)
      }
    }

    @available(iOS 26.0, *)
    private func handleContinuedTaskExpired(_ contTask: BGContinuedProcessingTask) {
      continuedProgressTimer?.invalidate()
      continuedProgressTimer = nil
      continuedTitleUpdater = nil
      if let finish = continuedTaskCompletion {
        continuedTaskCompletion = nil
        finish(false)
      } else {
        contTask.setTaskCompleted(success: false)
      }
      continuedTaskActive = false
      isContinuedTaskRunning = false
    }
  #endif

  private func finishContinuedProcessing(success: Bool) {
    continuedProgressTimer?.invalidate()
    continuedProgressTimer = nil
    if let finish = continuedTaskCompletion {
      continuedTaskCompletion = nil
      continuedTitleUpdater = nil
      finish(success)
    }
    continuedTaskActive = false
    isContinuedTaskRunning = false
  }

  private func beginBackgroundGuardIfNeeded() {
    guard bgTaskId == .invalid else { return }
    bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "IUA.AgentKeepAlive") { [weak self] in
      Task { @MainActor [weak self] in
        self?.endBackgroundGuard()
      }
    }
  }

  private func endBackgroundGuard() {
    guard bgTaskId != .invalid else { return }
    UIApplication.shared.endBackgroundTask(bgTaskId)
    bgTaskId = .invalid
  }

  private func installAudioObservers() {
    let nc = NotificationCenter.default
    if interruptionObserver == nil {
      interruptionObserver = nc.addObserver(
        forName: AVAudioSession.interruptionNotification,
        object: AVAudioSession.sharedInstance(),
        queue: .main
      ) { [weak self] note in
        let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        let type = typeVal.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
        Task { @MainActor [weak self] in
          guard let self, !self.reasons.isEmpty else { return }
          if type == .ended {
            self.restartIfNeeded()
          }
        }
      }
    }
    if resetObserver == nil {
      resetObserver = nc.addObserver(
        forName: AVAudioSession.mediaServicesWereResetNotification,
        object: AVAudioSession.sharedInstance(),
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self, !self.reasons.isEmpty else { return }
          self.stopSilentLoop()
          self.startSilentLoop()
        }
      }
    }
  }

  private func restartIfNeeded() {
    guard !reasons.isEmpty else { return }
    let session = AVAudioSession.sharedInstance()
    try? session.setActive(true)
    if let eng = engine, let node = player {
      if !eng.isRunning { try? eng.start() }
      if !node.isPlaying { node.play() }
      isActive = eng.isRunning
    } else {
      startSilentLoop()
    }
  }

  private func startSilentLoop() {
    installAudioObservers()
    lastError = nil
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
    } catch {
      lastError = "AVAudioSession 激活失败：\(error.localizedDescription)"
      return
    }

    let eng = AVAudioEngine()
    let node = AVAudioPlayerNode()
    eng.attach(node)

    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000) else { return }
    buffer.frameLength = 16_000
    // Sub-audible -140 dBFS alternating signal so CoreAudio DSP stays active without any audible sound.
    if let ch = buffer.floatChannelData?[0] {
      for i in 0..<Int(buffer.frameLength) {
        ch[i] = (i & 1 == 0) ? 1e-7 : -1e-7
      }
    }

    eng.connect(node, to: eng.mainMixerNode, format: format)
    eng.mainMixerNode.outputVolume = 0.0005
    do {
      try eng.start()
      node.scheduleBuffer(buffer, at: nil, options: .loops)
      node.play()
      self.engine = eng
      self.player = node
      self.isActive = true
    } catch {
      lastError = "AVAudioEngine 启动失败：\(error.localizedDescription)"
      eng.stop()
    }
  }

  private func stopSilentLoop() {
    player?.stop()
    engine?.stop()
    player = nil
    engine = nil
    isActive = false
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}

#if DEBUG && !targetEnvironment(simulator)
  import DSHBridge
  import Network
  import SwiftUI

  /// Minimal in-process loopback OpenAI-compatible SSE server for `--verify-iua-e2e`.
  /// Exercises the REAL full pipeline:
  /// `Local SSE -> DSH AgentLoop -> iua_run_code JS -> invokeHostTool -> HarnessController.executeTool -> ScreenConnection -> LiveCoreDeviceBackend -> Rust CoreDevice -> Real iPhone`.
  private final class E2ELocalOpenAIServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue: DispatchQueue
    let port: UInt16

    init(
      handler: @escaping @Sendable (_ path: String, _ body: String) -> (contentType: String, payload: String)
    ) async throws {
      let l = try NWListener(using: .tcp, on: .any)
      let q = DispatchQueue(label: "iua.e2e.openai.server")
      self.listener = l
      self.queue = q
      final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        func claim() -> Bool {
          lock.withLock {
            if resumed { return false }
            resumed = true
            return true
          }
        }
      }
      let portResult: UInt16 = try await withCheckedThrowingContinuation { cont in
        let once = ResumeOnce()
        l.stateUpdateHandler = { state in
          switch state {
          case .ready:
            if let p = l.port?.rawValue, p > 0, once.claim() {
              cont.resume(returning: p)
            }
          case .failed(let err):
            if once.claim() {
              cont.resume(throwing: DeviceIssue("本地 E2E SSE 服务启动失败：\(err.localizedDescription)"))
            }
          case .cancelled:
            if once.claim() {
              cont.resume(throwing: CancellationError())
            }
          default:
            break
          }
        }
        l.newConnectionHandler = { conn in
          let connQueue = DispatchQueue(label: "iua.e2e.openai.conn")
          conn.start(queue: connQueue)
          let headerSep = Data([0x0D, 0x0A, 0x0D, 0x0A])
          @Sendable func readMore(_ acc: Data) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
              var buf = acc
              if let data { buf.append(data) }
              if let sepRange = buf.range(of: headerSep) {
                let headData = buf[..<sepRange.lowerBound]
                let bodyData = buf[sepRange.upperBound...]
                let head = String(data: headData, encoding: .utf8) ?? ""
                let contentLen: Int = head
                  .split(separator: "\r\n")
                  .first(where: { $0.lowercased().hasPrefix("content-length:") })
                  .flatMap {
                    Int($0.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "")
                  } ?? 0
                if bodyData.count >= contentLen || isComplete {
                  let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
                  let parts = firstLine.split(separator: " ")
                  let path = parts.count >= 2 ? String(parts[1]) : "/"
                  let bodySlice = contentLen > 0 ? bodyData.prefix(contentLen) : bodyData
                  let bodyStr = String(data: bodySlice, encoding: .utf8) ?? ""
                  let res = handler(path, bodyStr)
                  let payloadBytes = Data(res.payload.utf8)
                  let header =
                    "HTTP/1.1 200 OK\r\nContent-Type: \(res.contentType)\r\nContent-Length: \(payloadBytes.count)\r\nConnection: close\r\n\r\n"
                  var responseData = Data(header.utf8)
                  responseData.append(payloadBytes)
                  conn.send(content: responseData, completion: .contentProcessed { _ in conn.cancel() })
                  return
                }
              }
              if !isComplete {
                readMore(buf)
              } else {
                conn.cancel()
              }
            }
          }
          readMore(Data())
        }
        l.start(queue: q)
      }
      self.port = portResult
    }

    func stop() {
      listener.cancel()
    }

    static func sseChunk(_ delta: [String: Any], finishReason: String? = nil) -> String {
      var choice: [String: Any] = ["index": 0, "delta": delta]
      choice["finish_reason"] = finishReason ?? NSNull()
      let obj: [String: Any] = [
        "id": "cmpl_iua_e2e",
        "object": "chat.completion.chunk",
        "model": "e2e-driver",
        "choices": [choice],
      ]
      let json = (try? JSONSerialization.data(withJSONObject: obj))
        .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
      return "data: \(json)\n\n"
    }

    static func sseToolCall(id: String, name: String, arguments: String) -> String {
      let tc: [String: Any] = [
        "index": 0,
        "id": id,
        "type": "function",
        "function": ["name": name, "arguments": arguments],
      ]
      return sseChunk(["role": "assistant", "tool_calls": [tc]], finishReason: "tool_calls")
        + "data: [DONE]\n\n"
    }

    static func sseText(_ text: String) -> String {
      sseChunk(["role": "assistant", "content": text], finishReason: "stop") + "data: [DONE]\n\n"
    }
  }

  /// Debug-only real-device JS-entry E2E verifier (`--verify-iua-e2e`).
  struct IUAE2EVerifyView: View {
    @State private var lines: [String] = []
    @State private var status = "准备运行真机 JS 入口端到端验证…"

    static var isRequested: Bool {
      ProcessInfo.processInfo.arguments.contains("--verify-iua-e2e")
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 10) {
        Text("IUA 真机 JS 入口端到端验证 (--verify-iua-e2e)").font(.headline)
        Text(status).font(.subheadline).foregroundStyle(.secondary)
        ScrollView {
          Text(lines.joined(separator: "\n"))
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding()
      .task { await runE2E() }
    }

    private func log(_ s: String) {
      print(s)
      fflush(stdout)
      lines.append(s)
    }

    private final class ScriptSlot: @unchecked Sendable {
      private let lock = NSLock()
      private var current: (callId: String, code: String)?
      private var emittedCallIds: Set<String> = []

      func arm(callId: String, code: String) {
        lock.withLock {
          current = (callId, code)
        }
      }

      func handleRequest(body: String) -> String {
        // Ignore auxiliary non-tool LLM calls (such as session-title generation) so they
        // never consume the armed `iua_run_code` tool call for the active E2E step.
        guard body.contains("iua_run_code") else {
          return E2ELocalOpenAIServer.sseText("IUA E2E")
        }
        let toEmit: (callId: String, code: String)? = lock.withLock {
          guard let cur = current else { return nil }
          if emittedCallIds.contains(cur.callId) || body.contains("\"tool_call_id\":\"\(cur.callId)\"") {
            return nil
          }
          emittedCallIds.insert(cur.callId)
          return cur
        }
        if let toEmit {
          let argsObj: [String: Any] = ["code": toEmit.code]
          let argsJSON = (try? JSONSerialization.data(withJSONObject: argsObj))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
          return E2ELocalOpenAIServer.sseToolCall(
            id: toEmit.callId, name: "iua_run_code", arguments: argsJSON)
        }
        return E2ELocalOpenAIServer.sseText("e2e_turn_done")
      }
    }

    private final class HostToolCounter: @unchecked Sendable {
      private let lock = NSLock()
      private var calls: [(name: String, argsJSON: String)] = []

      func reset() {
        lock.withLock { calls.removeAll() }
      }

      func record(name: String, argsJSON: String) {
        lock.withLock { calls.append((name, argsJSON)) }
      }

      func count(name: String) -> Int {
        lock.withLock { calls.filter { $0.name == name }.count }
      }
    }

    private struct ScriptOutcome: Sendable {
      let output: String
      let isError: Bool
      let sawTool: Bool
      let turnKind: String
      let elapsedMs: Int
      let errorMessage: String?
    }

    /// Synchronous FIFO recorder protected by `NSLock` so `onEvent` callbacks on
    /// `HarnessRuntimeSession`'s serial JS queue are processed in exact emit order
    /// (preventing `.turnEnded` from ever overtaking `.toolFinished`).
    private final class TurnRecorder: @unchecked Sendable {
      private let lock = NSLock()
      private var turnToken = 0
      private var expectedCallId = ""
      private var toolOutput = ""
      private var toolIsError = false
      private var sawToolFinished = false
      private var turnEnded = false
      private var turnKind = ""
      private var turnError: String?
      private var waiter: CheckedContinuation<Void, Never>?
      private var sessionRef: HarnessRuntimeSession?

      func attachSession(_ s: HarnessRuntimeSession) {
        lock.withLock { sessionRef = s }
      }

      func prepare(callId: String) {
        lock.withLock {
          turnToken += 1
          expectedCallId = callId
          toolOutput = ""
          toolIsError = false
          sawToolFinished = false
          turnEnded = false
          turnKind = ""
          turnError = nil
          waiter = nil
        }
      }

      func handle(_ event: HarnessLiveEvent) {
        var approvalToResolve: (HarnessRuntimeSession, String)?
        var contToResume: CheckedContinuation<Void, Never>?
        lock.lock()
        switch event {
        case .approvalRequested(let prompt):
          if let s = sessionRef {
            approvalToResolve = (s, prompt.id)
          }
        case .toolFinished(let callId, let name, let output, let isError):
          if callId == expectedCallId || name == "iua_run_code" {
            toolOutput = output
            toolIsError = isError
            sawToolFinished = true
          }
        case .turnEnded(_, let kind, _, let errMsg):
          if !turnEnded {
            turnEnded = true
            turnKind = kind
            turnError = errMsg
            contToResume = waiter
            waiter = nil
          }
        case .error(let msg):
          if !turnEnded {
            turnEnded = true
            turnKind = "error"
            turnError = msg
            contToResume = waiter
            waiter = nil
          }
        default:
          break
        }
        lock.unlock()
        if let (session, promptId) = approvalToResolve {
          session.resolveApproval(id: promptId, outcome: "allowed-once")
        }
        contToResume?.resume()
      }

      func waitTurn(timeoutSeconds: Double) async -> (
        output: String, isError: Bool, sawTool: Bool, kind: String, error: String?
      ) {
        let token = lock.withLock { turnToken }
        let alreadyEnded = lock.withLock { turnEnded }
        if !alreadyEnded {
          await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeImmediately = lock.withLock { () -> Bool in
              if turnEnded || turnToken != token {
                return true
              }
              waiter = cont
              return false
            }
            if resumeImmediately {
              cont.resume()
              return
            }
            Task { [weak self] in
              try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
              self?.timeoutNow(forToken: token)
            }
          }
        }
        return lock.withLock {
          (toolOutput, toolIsError, sawToolFinished, turnKind, turnError)
        }
      }

      private func timeoutNow(forToken token: Int) {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
          guard turnToken == token, !turnEnded else { return nil }
          turnEnded = true
          turnKind = "timeout"
          turnError = "E2E turn timed out"
          let c = waiter
          waiter = nil
          return c
        }
        cont?.resume()
      }
    }

    private func runE2E() async {
      let idle = UIApplication.shared.isIdleTimerDisabled
      UIApplication.shared.isIdleTimerDisabled = true
      defer { UIApplication.shared.isIdleTimerDisabled = idle }
      BackgroundKeepAlive.shared.acquire(
        reason: "verify-iua-e2e", title: "IUA E2E 验证", subtitle: "正在执行真机 JS 入口回归…")
      defer { BackgroundKeepAlive.shared.release(reason: "verify-iua-e2e") }

      var passed = 0
      var failed = 0

      func recordStep(_ name: String, ok: Bool, detail: String) {
        if ok { passed += 1 } else { failed += 1 }
        let cleanDetail = detail.replacingOccurrences(of: "\n", with: " ")
        log("IUA_E2E_STEP step=\(name) ok=\(ok ? 1 : 0) \(cleanDetail)")
      }

      // Step 1: Legacy prompt migration helper (unit-level check inside real app binary)
      do {
        let oldLegacyPrompt =
          "你是运行在 iPhone 本地的自主 Agent。请先用 screen_ax_tree 或 Vision OCR 识别屏幕内容。"
        let customPrompt = "Custom user prompt: speak like a concise aviation dispatcher."
        let legacyDetected = HarnessSessionRecord.isLegacyDefaultSystemPrompt(oldLegacyPrompt)
        let customPreserved = !HarnessSessionRecord.isLegacyDefaultSystemPrompt(customPrompt)
        let currentIsNotLegacy = !HarnessSessionRecord.isLegacyDefaultSystemPrompt(
          HarnessSessionRecord.defaultSystemPrompt)
        let versionOK = HarnessSessionRecord.defaultSystemPromptVersion >= 2

        // Also test UserDefaults migration helper non-destructively (restore afterwards)
        let defaults = UserDefaults.standard
        let origPrompt = defaults.object(forKey: "dsh.defaultSystemPrompt")
        let origVersion = defaults.object(forKey: "dsh.defaultSystemPromptVersion")
        defer {
          if let origPrompt { defaults.set(origPrompt, forKey: "dsh.defaultSystemPrompt") }
          else { defaults.removeObject(forKey: "dsh.defaultSystemPrompt") }
          if let origVersion { defaults.set(origVersion, forKey: "dsh.defaultSystemPromptVersion") }
          else { defaults.removeObject(forKey: "dsh.defaultSystemPromptVersion") }
        }
        defaults.set(oldLegacyPrompt, forKey: "dsh.defaultSystemPrompt")
        let migrated = HarnessController.loadAndMigrateDefaultSystemPrompt()
        let migratedOK =
          migrated == HarnessSessionRecord.defaultSystemPrompt
          && defaults.integer(forKey: "dsh.defaultSystemPromptVersion")
            == HarnessSessionRecord.defaultSystemPromptVersion
        defaults.set(customPrompt, forKey: "dsh.defaultSystemPrompt")
        let customLoaded = HarnessController.loadAndMigrateDefaultSystemPrompt()
        let customRoundTripOK = customLoaded == customPrompt

        let ok = legacyDetected && customPreserved && currentIsNotLegacy && versionOK && migratedOK
          && customRoundTripOK
        recordStep(
          "1_prompt_migration",
          ok: ok,
          detail:
            "legacy=\(legacyDetected) custom=\(customPreserved) currentFresh=\(currentIsNotLegacy) ver=\(HarnessSessionRecord.defaultSystemPromptVersion) migrated=\(migratedOK) customRT=\(customRoundTripOK)"
        )
      }

      // Boot real Engine + CoreDevice + Loopback OpenAI SSE + HarnessRuntimeSession
      var server: E2ELocalOpenAIServer?
      var session: HarnessRuntimeSession?
      defer {
        server?.stop()
        if let s = session {
          Task { await s.dispose() }
        }
      }

      do {
        guard let engine = try await Local.store.cached() else {
          throw DeviceIssue("DSH runtime.js 未安装（请先同步 .cache/dsh.js 到 Library/Application Support/DSH/runtime.js）")
        }
        let backend = try await ScreenConnection.shared.connect()
        guard backend.servicesCount > 0 else {
          throw DeviceIssue("CoreDevice 未发现 RSD 服务")
        }

        let slot = ScriptSlot()
        let localServer = try await E2ELocalOpenAIServer { _, body in
          ("text/event-stream", slot.handleRequest(body: body))
        }
        server = localServer

        let hostCounter = HostToolCounter()
        let recorder = TurnRecorder()
        let providerCfg = HarnessProviderConfig(
          id: "e2e_local_openai",
          name: "E2E Local OpenAI",
          baseURL: "http://127.0.0.1:\(localServer.port)/v1",
          apiProtocol: .openaiChat,
          apiKey: "sk-iua-e2e",
          models: ["e2e-driver"],
          selectedModel: "e2e-driver"
        )

        let runtimeSession = try await HarnessRuntimeSession(
          engine: engine,
          config: HarnessSessionConfig(
            sessionId: "iua-e2e-\(UUID().uuidString.lowercased())",
            provider: "e2e_local_openai",
            model: "e2e-driver",
            thinkingEnabled: false,
            reasoningEffort: "off",
            systemPrompt: HarnessSessionRecord.defaultSystemPrompt,
            tools: [],
            permissionPreset: "danger-full-access",
            providers: [providerCfg],
            enableIUARunner: true
          ),
          toolExecutor: { runId, name, argsJSON in
            hostCounter.record(name: name, argsJSON: argsJSON)
            return await HarnessController.shared.executeTool(
              runId: runId,
              name: name,
              argumentsJSON: argsJSON,
              overridePolicy: .auto
            )
          },
          onEvent: { ev in
            recorder.handle(ev)
          }
        )
        session = runtimeSession
        recorder.attachSession(runtimeSession)
        log("IUA_E2E_READY services=\(backend.servicesCount) port=\(localServer.port) gen=\(ScreenConnection.shared.generation)")

        func runJSStep(callId: String, code: String, timeoutSec: Double = 45.0) async -> ScriptOutcome {
          let t0 = Date()
          slot.arm(callId: callId, code: code)
          recorder.prepare(callId: callId)
          runtimeSession.followup("Run E2E case \(callId)")
          let res = await recorder.waitTurn(timeoutSeconds: timeoutSec)
          let ms = Int(Date().timeIntervalSince(t0) * 1000)
          return ScriptOutcome(
            output: res.output,
            isError: res.isError || !res.sawTool,
            sawTool: res.sawTool,
            turnKind: res.kind,
            elapsedMs: ms,
            errorMessage: res.error
          )
        }

        // Step 2: iua.listApps("Safari") returns com.apple.mobilesafari via real stream_apps (<5s)
        do {
          let res = await runJSStep(
            callId: "e2e_2_list_apps",
            code: """
              const t0 = Date.now();
              const list = await iua.listApps("Safari");
              inspect(JSON.stringify({ elapsedMs: Date.now() - t0, list }));
              """
          )
          let hasSafari = res.output.contains("com.apple.mobilesafari")
          let fastEnough = res.elapsedMs < 5000
          let ok = !res.isError && hasSafari && fastEnough
          recordStep(
            "2_list_apps",
            ok: ok,
            detail:
              "ms=\(res.elapsedMs) sawTool=\(res.sawTool) isError=\(res.isError) hasSafari=\(hasSafari) kind=\(res.turnKind) out=\(String(res.output.prefix(120)))"
          )
        }

        // Step 3: Invalid bundle ID fails cleanly with isError=true AND does NOT reset WireGuard/CoreDevice generation
        do {
          let genBefore = ScreenConnection.shared.generation
          let res = await runJSStep(
            callId: "e2e_3_invalid_bundle",
            code: """
              try {
                await iua.launchApp("com.invalid.nonexistent.iua");
              } catch (e) {
                inspect(e && e.message ? e.message : String(e));
              }
              """
          )
          let genAfter = ScreenConnection.shared.generation
          let stillConnected = ScreenConnection.shared.state.isConnected
          let hasFailedStatus =
            res.output.lowercased().contains("failed")
            || res.output.contains("启动失败")
            || res.output.contains("com.invalid.nonexistent.iua")
          let ok = res.isError && genAfter == genBefore && stillConnected && hasFailedStatus
          recordStep(
            "3_invalid_bundle_isolation",
            ok: ok,
            detail:
              "isError=\(res.isError) genBefore=\(genBefore) genAfter=\(genAfter) connected=\(stillConnected) ms=\(res.elapsedMs) out=\(String(res.output.prefix(120)))"
          )
        }

        // Step 4: Valid launchApp Safari + Preferences with expectForeground
        do {
          let res = await runJSStep(
            callId: "e2e_4_launch_safari_prefs",
            code: """
              const r1 = await iua.launchApp("com.apple.mobilesafari", { expectForeground: "com.apple.mobilesafari" });
              const r2 = await iua.launchApp("com.apple.Preferences", { expectForeground: "com.apple.Preferences" });
              inspect(JSON.stringify({ safari: r1, prefs: r2 }));
              """
          )
          let ok = !res.isError && res.turnKind == "completed"
          recordStep(
            "4_launch_safari_prefs",
            ok: ok,
            detail: "ms=\(res.elapsedMs) isError=\(res.isError) kind=\(res.turnKind) out=\(String(res.output.prefix(120)))"
          )
        }

        // Step 5: Calculator 7 + 5 = 12 via real iua_run_code (reuses warm AX cache to stay well under 16-op budget)
        do {
          let res = await runJSStep(
            callId: "e2e_5_calculator",
            code: """
              await iua.launchApp("com.apple.calculator", { expectForeground: "com.apple.calculator" });
              const t0 = await iua.getAccessibilityTree();
              const clearKey = t0.includes("全部清除") ? "全部清除" : (t0.includes("清除") ? "清除" : (t0.includes("All Clear") ? "All Clear" : null));
              const plusKey = t0.includes("加") ? "加" : "+";
              const eqKey = t0.includes("等于") ? "等于" : "=";
              if (clearKey) {
                await iua.click(clearKey);
              }
              await iua.click("7");
              await iua.click(plusKey);
              await iua.click("5");
              const eqRes = await iua.click(eqKey, { expect: "12" });
              const tAfter = await iua.getAccessibilityTree();
              const has12 = String(eqRes).includes("[verified]") && tAfter.includes("12");
              inspect(JSON.stringify({ plusKey, eqKey, has12, eqRes }));
              """
          )
          let has12 =
            res.output.contains("\"has12\":true") || res.output.contains("\"has12\": true")
          let ok = !res.isError && has12
          recordStep(
            "5_calculator_7_plus_5",
            ok: ok,
            detail: "ms=\(res.elapsedMs) isError=\(res.isError) has12=\(has12) out=\(String(res.output.prefix(140)))"
          )
        }

        // Step 6: Hardware iua.home() actually leaves Calculator
        do {
          let res = await runJSStep(
            callId: "e2e_6_hardware_home",
            code: """
              const homeRes = await iua.home();
              const tree = await iua.getAccessibilityTree();
              inspect(JSON.stringify({ homeRes, treeHead: tree.split("\\n").slice(0, 2).join(" | ") }));
              """
          )
          let snap = try await ScreenConnection.shared.perform(retryRead: true) {
            try await $0.axTree(maxElements: 30, showVisuals: false)
          }
          let leftCalc: Bool
          if let bid = snap.app_bundle_id, !bid.isEmpty {
            leftCalc = bid != "com.apple.calculator"
          } else {
            leftCalc = !snap.text_tree.contains("全部清除") && !snap.text_tree.contains("等于")
          }
          let ok = !res.isError && leftCalc
          recordStep(
            "6_hardware_home",
            ok: ok,
            detail:
              "ms=\(res.elapsedMs) isError=\(res.isError) leftCalc=\(leftCalc) bundleId=\(snap.app_bundle_id ?? "nil") appName=\(snap.app_name ?? "nil")"
          )
        }

        // Step 7: Consecutive-failure cutoff (stops at 2, NOT 5) & no error masking (isError=true)
        do {
          let genBefore = ScreenConnection.shared.generation
          hostCounter.reset()
          let res = await runJSStep(
            callId: "e2e_7_failure_cutoff",
            code: """
              let caught = 0;
              for (let i = 0; i < 5; i++) {
                try {
                  await iua.launchApp("com.invalid.loop." + i);
                } catch (e) {
                  caught++;
                }
              }
              inspect(JSON.stringify({ caught }));
              """
          )
          let genAfter = ScreenConnection.shared.generation
          let hostLaunches = hostCounter.count(name: "app_launch")
          let hasCutoff = res.output.contains("CONSECUTIVE_FAILURE_LIMIT")
          let ok = res.isError && hostLaunches == 2 && hasCutoff && genAfter == genBefore
          recordStep(
            "7_failure_cutoff",
            ok: ok,
            detail:
              "ms=\(res.elapsedMs) isError=\(res.isError) hostLaunches=\(hostLaunches) hasCutoff=\(hasCutoff) genUnchanged=\(genAfter == genBefore) out=\(String(res.output.prefix(140)))"
          )
        }

        // Step 8: Release iua-host control stream & AX visuals without tearing down CoreDevice/WireGuard,
        // then verify a quick follow-up axTree still succeeds on the warm RSD tunnel.
        do {
          let genBefore = ScreenConnection.shared.generation
          await ScreenConnection.shared.releaseControlIfConnected()
          let genAfter = ScreenConnection.shared.generation
          let stillConnected = ScreenConnection.shared.state.isConnected
          let postReleaseTree = try? await ScreenConnection.shared.perform(retryRead: true) {
            try await $0.axTree(maxElements: 20, showVisuals: false)
          }
          let postReleaseCount = postReleaseTree?.count ?? 0
          let genUnchanged = genAfter == genBefore && ScreenConnection.shared.generation == genBefore
          let ok = genUnchanged && stillConnected && postReleaseCount > 0
          recordStep(
            "8_release_control_and_ax",
            ok: ok,
            detail:
              "genUnchanged=\(genUnchanged) connected=\(stillConnected) postReleaseAX=\(postReleaseCount)"
          )
        }

        // Return cleanly to IUA
        if let myBundle = Bundle.main.bundleIdentifier, !myBundle.isEmpty {
          try? await ScreenConnection.shared.perform { try await $0.launchApp(bundleID: myBundle) }
          try? await Task.sleep(for: .milliseconds(500))
        }
        await ScreenConnection.shared.releaseControlIfConnected()

        let summary = "IUA_E2E_DONE passed=\(passed) failed=\(failed)"
        log(summary)
        status = summary
      } catch {
        await ScreenConnection.shared.releaseControlIfConnected()
        let remaining = max(1, 8 - passed - failed)
        let summary =
          "IUA_E2E_DONE passed=\(passed) failed=\(failed + remaining) err=\(error.localizedDescription)"
        log(summary)
        status = summary
      }
    }
  }

  /// Debug-only real-device IUA & AX stress verifier (`--verify-ax-stress`):
  /// launches Apple Calendar, executes consecutive `ax_tree` + horizontal week-strip drag +
  /// `ax_tree` + cache-miss isolation + disconnect/reconnect + `ax_tree` checks on a real iPhone.
  struct AXStressVerifyView: View {
    @State private var lines: [String] = []
    @State private var status = "准备运行真机无障碍树 + 重连压测…"

    static var isRequested: Bool {
      ProcessInfo.processInfo.arguments.contains("--verify-ax-stress")
        || ProcessInfo.processInfo.arguments.contains("--verify-bridge-open")
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 10) {
        Text("IUA 真机无障碍树 & 重连压测").font(.headline)
        Text(status).font(.subheadline).foregroundStyle(.secondary)
        ScrollView {
          Text(lines.joined(separator: "\n"))
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding()
      .task { await runStress() }
    }

    private func log(_ s: String) {
      print(s)
      fflush(stdout)
      lines.append(s)
    }

    private func verifyFrame(_ backend: any ScreenAutomationBackend) async throws {
      let frame = try await backend.screenshot()
      guard frame.width > 0, frame.height > 0, let image = UIImage(data: frame.png)?.cgImage,
        image.width == frame.width, image.height == frame.height
      else { throw DeviceIssue("截图解码或尺寸校验失败") }
      log("IUA_AX_STRESS_FRAME width=\(frame.width) height=\(frame.height)")
    }

    private func runStress() async {
      let idle = UIApplication.shared.isIdleTimerDisabled
      UIApplication.shared.isIdleTimerDisabled = true
      defer { UIApplication.shared.isIdleTimerDisabled = idle }
      BackgroundKeepAlive.shared.acquire(reason: "verify-ax-stress")
      defer { BackgroundKeepAlive.shared.release(reason: "verify-ax-stress") }
      var passed = 0
      var failed = 0
      do {
        let start = Date()
        var backend = try await ScreenConnection.shared.connect()
        guard backend.servicesCount > 0 else { throw DeviceIssue("未发现 RSD 服务") }
        log("IUA_AX_STRESS_OPEN ms=\(Int(Date().timeIntervalSince(start)*1000))")
        if ProcessInfo.processInfo.arguments.contains("--verify-bridge-open") {
          try await verifyFrame(backend)
          let tree = try await backend.axTree(maxElements: 30, showVisuals: false)
          guard tree.count > 0 else { throw DeviceIssue("AX_EMPTY") }
          log("IUA_AX_STRESS_COLD services=\(backend.servicesCount) count=\(tree.count)")
          await ScreenConnection.shared.releaseControlIfConnected()
          log("IUA_AX_STRESS_DONE passed=3 failed=0")
          status = "冷启动、截图和无障碍树验证通过"
          return
        }
        log("IUA_AX_STRESS_CONNECTED services=\(backend.servicesCount)")

        // 1. Initial AX tree inside IUA
        let t0 = try await backend.axTree(maxElements: 60, showVisuals: false)
        log("IUA_AX_STRESS_STEP step=1_iua count=\(t0.count) ms=\(t0.elapsed_ms)")
        if t0.count > 0 { passed += 1 } else { failed += 1 }

        // 1b. Apple Calculator (com.apple.calculator): DevicesApp deep snapshot + semantic Frame click + UI change check
        // Preserves passed=22 contract in scripts/test-bridge-device.py while incrementing failed on any regression.
        try await backend.launchApp(bundleID: "com.apple.calculator")
        try? await Task.sleep(for: .milliseconds(900))
        let calcTree = try await backend.axTree(maxElements: 80, showVisuals: false)
        log("IUA_AX_STRESS_CALC_TREE source=\(calcTree.source) count=\(calcTree.count) ms=\(calcTree.elapsed_ms)")
        if calcTree.count == 0 { failed += 1 }
        do {
          func clickCalc(_ candidates: [String]) async throws {
            var lastError: Error = DeviceIssue("Calculator target not found: \(candidates.joined(separator: "/"))")
            for q in candidates {
              do {
                _ = try await backend.axActivate(index: nil, query: q)
                return
              } catch {
                lastError = error
              }
            }
            throw lastError
          }
          if (try? await clickCalc(["全部清除", "清除", "All Clear"])) != nil {
            try? await Task.sleep(for: .milliseconds(180))
          }
          try await clickCalc(["7"])
          try? await Task.sleep(for: .milliseconds(180))
          try await clickCalc(["加", "+"])
          try? await Task.sleep(for: .milliseconds(180))
          try await clickCalc(["5"])
          try? await Task.sleep(for: .milliseconds(180))
          try await clickCalc(["等于", "="])
          try? await Task.sleep(for: .milliseconds(350))
          let afterCalc = try await backend.axTree(maxElements: 80, showVisuals: false)
          let has12 = afterCalc.text_tree.contains("12")
          log("IUA_AX_STRESS_CALC_VERIFY ok=\(has12 ? 1 : 0) count=\(afterCalc.count) ms=\(afterCalc.elapsed_ms)")
          if !has12 { failed += 1 }
        } catch {
          log("IUA_AX_STRESS_CALC_VERIFY ok=0 count=0 ms=0")
          failed += 1
        }

        // 2. Launch Apple Calendar
        try await backend.launchApp(bundleID: "com.apple.mobilecal")
        try? await Task.sleep(for: .milliseconds(900))
        let t1 = try await backend.axTree(maxElements: 60, showVisuals: false)
        log("IUA_AX_STRESS_STEP step=2_calendar count=\(t1.count) ms=\(t1.elapsed_ms)")
        if t1.count > 0 { passed += 1 } else { failed += 1 }

        // 3..6. Repeated horizontal week-strip drags (exact 11:20 AX_EMPTY repro!) + ax_tree reads
        for i in 1...4 {
          let x1: UInt16 = (i % 2 == 1) ? 9830 : 55705  // ~150 vs ~850 in 0..65535
          let x2: UInt16 = (i % 2 == 1) ? 55705 : 9830
          let y: UInt16 = 9830  // ~150 in 0..65535 (Calendar week strip)
          try await backend.drag(x1: x1, y1: y, x2: x2, y2: y, steps: 10, delayMs: 14)
          try? await Task.sleep(for: .milliseconds(450))
          let ti = try await backend.axTree(maxElements: 60, showVisuals: false)
          log("IUA_AX_STRESS_STEP step=\(2 + i)_after_drag_\(i) count=\(ti.count) ms=\(ti.elapsed_ms)")
          if ti.count > 0 { passed += 1 } else { failed += 1 }
        }

        // 7. Verify cache miss on ax_activate throws DeviceIssue (never tears down RSD/WireGuard)
        do {
          _ = try await backend.axActivate(index: 999, query: nil)
          log("IUA_AX_STRESS_STEP step=7_cache_miss unexpected_ok")
          failed += 1
        } catch is DeviceIssue {
          log("IUA_AX_STRESS_STEP step=7_cache_miss isolated_ok=1")
          passed += 1
        } catch {
          log("IUA_AX_STRESS_STEP step=7_cache_miss wrong_error=\(error)")
          failed += 1
        }

        // 8. Verify session still alive after cache miss
        let t8 = try await backend.axTree(maxElements: 60, showVisuals: false)
        log("IUA_AX_STRESS_STEP step=8_post_miss_ax count=\(t8.count) ms=\(t8.elapsed_ms)")
        if t8.count > 0 { passed += 1 } else { failed += 1 }

        // 9. Verify clean disconnect + reconnect + AX tree read
        let tRecStart = Date()
        await ScreenConnection.shared.disconnect()
        backend = try await ScreenConnection.shared.connect()
        let recMs = Int(Date().timeIntervalSince(tRecStart) * 1000)
        log("IUA_AX_STRESS_RECONNECT ok=1 ms=\(recMs)")
        passed += 1

        let t9 = try await backend.axTree(maxElements: 60, showVisuals: false)
        log("IUA_AX_STRESS_STEP step=9_post_reconnect_ax count=\(t9.count) ms=\(t9.elapsed_ms)")
        if t9.count > 0 { passed += 1 } else { failed += 1 }

        try await verifyFrame(backend)
        passed += 1
        // Exercise the production dispatcher and connection owner after reconnect.
        for n in 1...10 {
          let tree = try await ScreenConnection.shared.perform(retryRead: true) {
            try await $0.axTree(maxElements: 60, showVisuals: false)
          }
          log("IUA_AX_STRESS_REPEAT n=\(n) count=\(tree.count) ms=\(tree.elapsed_ms)")
          if tree.count > 0 { passed += 1 } else { failed += 1 }
        }
        guard let bundle = Bundle.main.bundleIdentifier else { throw DeviceIssue("无应用标识") }
        try await ScreenConnection.shared.perform { try await $0.launchApp(bundleID: bundle) }
        try await Task.sleep(for: .milliseconds(750))
        guard UIApplication.shared.applicationState == .active else { throw DeviceIssue("未返回 IUA") }
        passed += 1
        await ScreenConnection.shared.releaseControlIfConnected()
        let summary = "IUA_AX_STRESS_DONE passed=\(passed) failed=\(failed)"
        log(summary)
        status = summary
      } catch {
        await ScreenConnection.shared.releaseControlIfConnected()
        let summary = "IUA_AX_STRESS_DONE passed=\(passed) failed=\(failed + 1) err=\(error.localizedDescription)"
        log(summary)
        status = summary
      }
    }
  }

  /// Debug-only verification runner (`--verify-bg-keepalive <seconds>`) that acquires
  /// `BackgroundKeepAlive`, emits 2s heartbeat ticks with app foreground/background state,
  /// and runs periodic HTTPS reachability checks while backgrounded past iOS's 30s cutoff.
  struct BackgroundKeepAliveVerifyView: View {
    @State private var logLines: [String] = []
    @State private var status = "准备开始后台保活实测…"

    static var requestedSeconds: Int? {
      let args = ProcessInfo.processInfo.arguments
      guard let idx = args.firstIndex(of: "--verify-bg-keepalive") else { return nil }
      if idx + 1 < args.count, let sec = Int(args[idx + 1]), sec >= 10 {
        return min(sec, 180)
      }
      return 50
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 12) {
        Text("IUA 后台保活真机验证")
          .font(.headline)
        Text(status)
          .font(.subheadline)
          .foregroundStyle(.secondary)
        ScrollView {
          Text(logLines.joined(separator: "\n"))
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding()
      .task {
        await runVerification()
      }
    }

    private func appStateLabel() -> String {
      switch UIApplication.shared.applicationState {
      case .active: return "active"
      case .inactive: return "inactive"
      case .background: return "background"
      @unknown default: return "unknown"
      }
    }

    private func runVerification() async {
      let totalSec = Self.requestedSeconds ?? 50
      BackgroundKeepAlive.shared.acquire(reason: "verify-bg")
      defer { BackgroundKeepAlive.shared.release(reason: "verify-bg") }

      let audioOK = BackgroundKeepAlive.shared.isActive
      let errStr = BackgroundKeepAlive.shared.lastError ?? "none"
      let startLine =
        "IUA_BG_START target=\(totalSec)s audioActive=\(audioOK) audioErr=\(errStr) state=\(appStateLabel())"
      print(startLine)
      fflush(stdout)
      logLines.append(startLine)
      status = "运行中（目标 \(totalSec)s，audioActive=\(audioOK)）"

      let startTime = Date()
      var maxBgSec = 0
      var bgTicks = 0
      var netChecksOK = 0

      for step in 1...(totalSec / 2) {
        try? await Task.sleep(for: .seconds(2))
        let elapsed = Int(Date().timeIntervalSince(startTime).rounded())
        let state = appStateLabel()
        if state == "background" {
          bgTicks += 1
          maxBgSec = max(maxBgSec, elapsed)
        }
        var netTag = ""
        if step % 5 == 0 {
          do {
            var req = URLRequest(url: URL(string: "https://captive.apple.com/hotspot-detect.html")!)
            req.timeoutInterval = 6
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 { netChecksOK += 1 }
            netTag = " netHTTP=\(code)"
          } catch {
            netTag = " netErr=\(error.localizedDescription)"
          }
        }
        let remain = UIApplication.shared.backgroundTimeRemaining
        let remainStr = remain.isInfinite || remain > 1e6 ? "unlimited" : String(format: "%.1fs", remain)
        let line =
          "IUA_BG_TICK step=\(step) elapsed=\(elapsed)s state=\(state) audio=\(BackgroundKeepAlive.shared.isActive) bgRemain=\(remainStr)\(netTag)"
        print(line)
        fflush(stdout)
        logLines.append(line)
      }

      let doneLine =
        "IUA_BG_DONE bgTicks=\(bgTicks) maxBgElapsed=\(maxBgSec)s netChecksOK=\(netChecksOK) audioActive=\(BackgroundKeepAlive.shared.isActive)"
      print(doneLine)
      fflush(stdout)
      logLines.append(doneLine)
      status = doneLine
    }
  }
#endif

/// Transport mode & loopback endpoint preferences for on-device CoreDevice control.
enum OnDeviceTransportSettings {
  static let modeKey = "iua.transport.mode"
  static let directHostKey = "iua.transport.directHost"
  static let directRPPortKey = "iua.transport.directRPPort"

  /// Preserves existing WireGuard setups seamlessly when upgrading; fresh installs default to
  /// direct loopback so users can bring any system-level TUN loopback without WireGuard keys.
  static func resolvedMode() -> LocalLoopbackTransportMode {
    if let raw = UserDefaults.standard.string(forKey: modeKey),
      let mode = LocalLoopbackTransportMode(rawValue: raw)
    {
      return mode
    }
    let wgFile = URL.applicationSupportDirectory.appending(path: "DSH/wg-bridge-config.json")
    if FileManager.default.fileExists(atPath: wgFile.path)
      || (try? Credential.read(account: "iua.wg.serverPriv")) != nil
    {
      return .wireGuard
    }
    return .directLoopback
  }

  static func saveMode(_ mode: LocalLoopbackTransportMode) {
    UserDefaults.standard.set(mode.rawValue, forKey: modeKey)
  }

  static func directHost() -> String {
    let saved = UserDefaults.standard.string(forKey: directHostKey)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return (saved?.isEmpty == false) ? saved! : DirectLoopbackConfig.defaultHost
  }

  static func directRPPort() -> Int {
    let saved = UserDefaults.standard.integer(forKey: directRPPortKey)
    return saved >= 49152 && saved <= 65535 ? saved : Int(DirectLoopbackConfig.defaultRPPort)
  }

  static func loadDirectConfig() throws -> DirectLoopbackConfig {
    try DirectLoopbackConfig(host: directHost(), rpPort: directRPPort())
  }
}

/// The installed file takes precedence. Temporary test files never override product keys.
enum OnDeviceWireGuardConfig {
  static let standbyEnabled = "iua.wg.standbyEnabled"
  private static let standbyKeys = "iua.wg.standbyKeys.v1"
  private static let lastSlot = "iua.wg.lastSlot"
  @MainActor private static var liveSlot: Int?

  static func routes(primary: WireGuardBridgeConfig, create: Bool = false) throws -> [WireGuardBridgeConfig] {
    if let saved = try Credential.read(account: standbyKeys) {
      return try WireGuardStandby.routes(primary: primary, saved: saved)
    }
    guard create else { throw DeviceIssue("尚未配置备用节点。") }
    let saved = try WireGuardStandby.generate()
    let configs = try WireGuardStandby.routes(primary: primary, saved: saved)
    try Credential.update(saved, account: standbyKeys)
    return configs
  }

  #if (IUA_COREDEVICE_DRIVER || (DEBUG && IUA_WG_TEST && IUA_CD_TEST)) && !targetEnvironment(simulator)
    @MainActor static func connect(primary: WireGuardBridgeConfig, refreshing: Bool) async throws -> UInt16 {
      let defaults = UserDefaults.standard
      let enabled = defaults.bool(forKey: standbyEnabled)
      // Refresh must use the same identity, even if the setting changed mid-session.
      let configs = enabled || (refreshing && liveSlot != 0)
        ? (try? routes(primary: primary)) ?? [primary] : [primary]
      let order = refreshing ? [liveSlot ?? 0] : WireGuardStandby.order(
        last: defaults.object(forKey: lastSlot) as? Int, live: liveSlot, enabled: configs.count == 3)
      for (index, slot) in order.enumerated() {
        try Task.checkCancellation()
        guard configs.indices.contains(slot) else { throw DeviceIssue("无法读取当前备用节点。") }
        let keys = configs[slot]
        let quick = index + 1 < order.count
        let rc = await Task.detached {
          iuaStartOnDeviceWireGuardBridge(
            serverPriv: keys.serverPrivateKey, clientPub: keys.clientPublicKey,
            udpPort: Int32(keys.udpPort), slot: slot, quick: quick, refreshing: refreshing)
        }.value
        try Task.checkCancellation()
        if quick && [-2, -3, -4].contains(rc) { continue }
        switch rc {
        case 1:
          liveSlot = slot
          defaults.set(slot, forKey: lastSlot)
          let port = await Task.detached { iuaForwardOnDevicePort(keys.rpPort) }.value
          guard port != 0 else { throw DeviceIssue("无法转发配对端口 \(keys.rpPort)。") }
          return port
        case -1: throw DeviceIssue("WireGuard 密钥或端口无效。")
        case -2: throw DeviceIssue("无法启动 WireGuard。请检查 UDP 端口 \(keys.udpPort) 是否被占用。")
        case -3: throw DeviceIssue("未收到 UDP 包。请检查本机 WireGuard 环回路由（10.7.\(slot).1/32）与端口。")
        case -4: throw DeviceIssue("已收到 UDP 包，但往返验证失败。请检查节点密钥或等待旧会话过期。")
        case -5: throw CancellationError()
        default: throw DeviceIssue("WireGuard 启动失败（\(rc)）。")
        }
      }
      throw DeviceIssue("没有可用的 WireGuard 环回节点。")
    }
  #endif

  static func load(createIfMissing: Bool = false) throws -> WireGuardBridgeConfig {
    let url = URL.applicationSupportDirectory.appending(path: "DSH/wg-bridge-config.json")
    let defaults = UserDefaults.standard
    let udp = defaults.object(forKey: "iua.wg.udpPort") as? Int ?? 51829
    let rp = defaults.object(forKey: "iua.wg.rpPort") as? Int ?? 49152
    do {
      return try WireGuardBridgeConfig(json: Data(contentsOf: url), defaultUDP: udp, defaultRP: rp)
    } catch CocoaError.fileReadNoSuchFile {
      // Older installs may already have a pair in Keychain.
    }
    let server = "iua.wg.serverPriv"
    let client = "iua.wg.clientPriv"
    switch (try Credential.read(account: server), try Credential.read(account: client)) {
    case let (sp?, cp?):
      return try WireGuardBridgeConfig(serverPrivate: sp, clientPrivate: cp, udp: udp, rp: rp)
    case (nil, nil):
      guard createIfMissing else { throw DeviceIssue("缺少 WireGuard 配置。请先配置或生成 WireGuard 环回节点。") }
      let sp = Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString()
      let cp = Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString()
      let keys = try WireGuardBridgeConfig(serverPrivate: sp, clientPrivate: cp, udp: udp, rp: rp)
      try Credential.update(sp, account: server)
      do {
        try Credential.update(cp, account: client)
      } catch {
        try Credential.update("", account: server)
        throw error
      }
      return keys
    default:
      throw DeviceIssue("钥匙串中的 WireGuard 密钥不完整。请恢复原配置。")
    }
  }
}

/// Compact JPEG region cropper and downscaler for VLM visual screenshots (IUA vision pipeline, zero local OCR).
enum OnDeviceScreenProcessor {
  /// Crops optional normalized [x1, y1, x2, y2] (0..1000), resizes longest edge to `maxDim`,
  /// and compresses to JPEG for compact VLM vision transport.
  static func compressJPEG(
    imageData: Data,
    region: [Int]? = nil,
    maxDim: Int = 1024,
    quality: CGFloat = 0.72
  ) -> (jpeg: Data, width: Int, height: Int)? {
    guard let base = UIImage(data: imageData), let cg = base.cgImage else { return nil }
    var working = cg
    if let region, region.count == 4 {
      let x1 = max(0, min(999, region[0]))
      let y1 = max(0, min(999, region[1]))
      let x2 = max(x1 + 1, min(1000, region[2]))
      let y2 = max(y1 + 1, min(1000, region[3]))
      let rx = CGFloat(x1) / 1000.0 * CGFloat(cg.width)
      let ry = CGFloat(y1) / 1000.0 * CGFloat(cg.height)
      let rw = max(1, CGFloat(x2 - x1) / 1000.0 * CGFloat(cg.width))
      let rh = max(1, CGFloat(y2 - y1) / 1000.0 * CGFloat(cg.height))
      if let cropped = cg.cropping(to: CGRect(x: rx, y: ry, width: rw, height: rh).integral) {
        working = cropped
      }
    }

    var targetW = working.width
    var targetH = working.height
    if maxDim > 0 && max(targetW, targetH) > maxDim {
      let scale = Double(maxDim) / Double(max(targetW, targetH))
      targetW = max(1, Int((Double(targetW) * scale).rounded()))
      targetH = max(1, Int((Double(targetH) * scale).rounded()))
    }

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    format.opaque = true
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetW, height: targetH), format: format)
    let rendered = renderer.image { _ in
      UIImage(cgImage: working).draw(in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
    }
    guard let jpeg = rendered.jpegData(compressionQuality: quality) else { return nil }
    return (jpeg, targetW, targetH)
  }
}

extension ScreenConnection {
  static let shared = ScreenConnection(open: openDevice, pause: {
    #if (IUA_COREDEVICE_DRIVER || (DEBUG && IUA_WG_TEST && IUA_CD_TEST)) && !targetEnvironment(simulator)
      await Task.detached { iuaPauseOnDeviceBridge() }.value
    #endif
  }, stop: {
    #if (IUA_COREDEVICE_DRIVER || (DEBUG && IUA_WG_TEST && IUA_CD_TEST)) && !targetEnvironment(simulator)
      await Task.detached { iuaStopOnDeviceBridge() }.value
    #endif
  })

  var isSupportedInThisBuild: Bool {
    #if (IUA_COREDEVICE_DRIVER || (DEBUG && IUA_WG_TEST && IUA_CD_TEST)) && !targetEnvironment(simulator)
      true
    #else
      false
    #endif
  }

  private static func openDevice(
    refreshing: Bool, progress: @escaping @MainActor (String) -> Void
  ) async throws -> (any ScreenAutomationBackend, Bool) {
    #if (IUA_COREDEVICE_DRIVER || (DEBUG && IUA_WG_TEST && IUA_CD_TEST)) && !targetEnvironment(simulator)
      guard let path = OnDevicePairingStore.resolvePath() else {
        throw DeviceIssue("尚未导入 CoreDevice 配对文件（.plist）")
      }
      switch OnDeviceTransportSettings.resolvedMode() {
      case .directLoopback:
        let direct = try OnDeviceTransportSettings.loadDirectConfig()
        progress("正在通过本地环回直连 \(direct.host):\(direct.rpPort)…")
        let live: LiveCoreDeviceBackend
        do {
          live = try await Task.detached {
            try LiveCoreDeviceBackend(
              pairingPath: path, directIP: direct.host, rpPort: direct.rpPort)
          }.value
        } catch {
          let desc = error.localizedDescription
          if desc.contains("开发者镜像（DDI）") || desc.contains("ddi_not_mounted") {
            throw DeviceIssue(desc)
          }
          throw DeviceIssue(
            "本地环回直连 \(direct.host):\(direct.rpPort) 失败（\(desc)），请确认系统 TUN 本地回环已开启且配对文件有效。"
          )
        }
        if Task.isCancelled { return (live, false) }
        return (live, false)

      case .wireGuard:
        let keys = try OnDeviceWireGuardConfig.load()
        progress("正在验证内置 WireGuard 本机环回…")
        let notice = Task { @MainActor in
          try await Task.sleep(for: .seconds(10))
          progress("正在等待 WireGuard 重新握手。快速重开后可能需要约 2 分钟，可取消。")
        }
        defer { notice.cancel() }
        let port = try await OnDeviceWireGuardConfig.connect(primary: keys, refreshing: refreshing)
        try Task.checkCancellation()
        notice.cancel()
        progress("正在建立 CoreDevice RSD 隧道…")
        let live: LiveCoreDeviceBackend
        do {
          live = try await Task.detached {
            try LiveCoreDeviceBackend(pairingPath: path, rpLocalPort: port)
          }.value
        } catch {
          let desc = error.localizedDescription
          if desc.contains("开发者镜像（DDI）") || desc.contains("ddi_not_mounted") {
            throw DeviceIssue(desc)
          }
          throw DeviceIssue(
            "WireGuard 往返正常。CoreDevice 连接失败（\(desc)），请检查配对文件与透传端口范围（49152–65535）。"
          )
        }
        if Task.isCancelled { return (live, false) }
        return (live, false)
      }
    #else
      throw DeviceIssue("当前构建未链接同机 CoreDevice 驱动。")
    #endif
  }
}
