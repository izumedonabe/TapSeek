import AgentCore
import Foundation
import Network
import XCTest

@testable import DSHBridge

final class HarnessEngineTests: XCTestCase {
  private func loadEngine() async throws -> (Engine, URL) {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let config = try String(
      contentsOf: root.appendingPathComponent("ios/Runtime.xcconfig"), encoding: .utf8)
    let lines = config.split(separator: "\n").map { String($0.split(separator: " ").last!) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = RuntimeStore(folder: dir, pin: lines[0], commit: lines[1])
    let data = try Data(contentsOf: root.appendingPathComponent(".cache/dsh.js"))
    let engine = try await store.install(data)
    return (engine, dir)
  }

  private var defaultTools: [HarnessToolSpec] {
    [
      HarnessToolSpec(name: "calendar_list", description: "读取明天第一节课时间", parameters: [:]),
      HarnessToolSpec(
        name: "reminders_create",
        description: "创建并读回提醒",
        parameters: [
          "title": AnySendable(["type": "string", "required": true]),
          "time": AnySendable(["type": "string", "required": true]),
        ]),
      HarnessToolSpec(name: "device_time", description: "查询本机当前时间", parameters: [:]),
      HarnessToolSpec(
        name: "workspace_plan",
        description: "更新当前会话执行计划",
        parameters: [
          "items": AnySendable(["type": "array", "items": ["type": "string"], "required": true]),
        ]),
      HarnessToolSpec(name: "task_history", description: "读取已核对的任务历史", parameters: [:]),
    ]
  }

  /// Minimal local OpenAI-compatible HTTP SSE server (test-only) so every test exercises
  /// unmodified upstream `@deepseek-ai/dsh-llm-pi-ai` over `globalThis.fetch` -> `NativeFetchBridge`.
  private final class LocalOpenAITestServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.openai.server")
    let port: UInt16

    init(handler: @escaping @Sendable (_ path: String, _ body: String) -> (contentType: String, payload: String)) async throws {
      let l = try NWListener(using: .tcp, on: .any)
      self.listener = l
      let readyPort = AsyncStream<UInt16> { cont in
        l.stateUpdateHandler = { state in
          if case .ready = state, let p = l.port?.rawValue {
            cont.yield(p)
            cont.finish()
          }
        }
      }
      l.newConnectionHandler = { conn in
        conn.start(queue: DispatchQueue(label: "test.openai.conn"))
        func readAll(_ acc: Data) {
          conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
            var buf = acc
            if let data { buf.append(data) }
            if let raw = String(data: buf, encoding: .utf8),
              let headerEnd = raw.range(of: "\r\n\r\n")
            {
              let head = String(raw[..<headerEnd.lowerBound])
              let bodyPart = String(raw[headerEnd.upperBound...])
              let contentLen: Int = head
                .split(separator: "\r\n")
                .first(where: { $0.lowercased().hasPrefix("content-length:") })
                .flatMap { Int($0.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") } ?? 0
              if bodyPart.utf8.count >= contentLen || isComplete {
                let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
                let parts = firstLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : "/"
                let res = handler(path, bodyPart)
                let http =
                  "HTTP/1.1 200 OK\r\nContent-Type: \(res.contentType)\r\nContent-Length: \(res.payload.utf8.count)\r\nConnection: close\r\n\r\n\(res.payload)"
                conn.send(content: Data(http.utf8), completion: .contentProcessed { _ in conn.cancel() })
                return
              }
            }
            if !isComplete {
              readAll(buf)
            } else {
              conn.cancel()
            }
          }
        }
        readAll(Data())
      }
      l.start(queue: queue)
      var resolved: UInt16 = 0
      for await p in readyPort { resolved = p; break }
      self.port = resolved
    }

    func stop() { listener.cancel() }
  }

  private static func sseChunk(_ delta: [String: Any], finishReason: String? = nil) -> String {
    var choice: [String: Any] = ["index": 0, "delta": delta]
    choice["finish_reason"] = finishReason ?? NSNull()
    let obj: [String: Any] = [
      "id": "cmpl_test",
      "object": "chat.completion.chunk",
      "model": "gpt-5.4",
      "choices": [choice],
    ]
    let json = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    return "data: \(json)\n\n"
  }

  private static func sseToolCall(id: String, name: String, arguments: String) -> String {
    let tc: [String: Any] = [
      "index": 0,
      "id": id,
      "type": "function",
      "function": ["name": name, "arguments": arguments],
    ]
    return sseChunk(["role": "assistant", "tool_calls": [tc]], finishReason: "tool_calls") + "data: [DONE]\n\n"
  }

  private static func sseText(_ text: String) -> String {
    sseChunk(["role": "assistant", "content": text], finishReason: "stop") + "data: [DONE]\n\n"
  }

  func testMultiStepToolLoopForkAndRestore() async throws {
    let server = try await LocalOpenAITestServer { _, body in
      let hasTool1 = body.contains("\"tool_call_id\":\"c_cal_1\"") || body.contains("09:00")
      let hasTool2 = body.contains("\"tool_call_id\":\"c_rem_2\"") || body.contains("已读回核对 08:30")
      let hasTime = body.contains("\"tool_call_id\":\"c_time_1\"") || body.contains("2027-01-04")
      let hasPlan = body.contains("\"tool_call_id\":\"c_plan_2\"") || body.contains("计划已同步")

      if body.contains("任务计划") {
        if !hasTime {
          return ("text/event-stream", Self.sseToolCall(id: "c_time_1", name: "device_time", arguments: "{}"))
        }
        if !hasPlan {
          return (
            "text/event-stream",
            Self.sseToolCall(
              id: "c_plan_2", name: "workspace_plan",
              arguments: #"{"items":["步骤一|done","步骤二|in_progress"]}"#)
          )
        }
        return ("text/event-stream", Self.sseText("计划已更新"))
      }

      if !hasTool1 {
        return ("text/event-stream", Self.sseToolCall(id: "c_cal_1", name: "calendar_list", arguments: "{}"))
      }
      if !hasTool2 {
        return (
          "text/event-stream",
          Self.sseToolCall(
            id: "c_rem_2", name: "reminders_create",
            arguments: #"{"title":"查机票","time":"08:30"}"#)
        )
      }
      return ("text/event-stream", Self.sseText("已核对 08:30 提醒"))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    final class Recorder: @unchecked Sendable {
      let lock = NSLock()
      var text = ""
      var toolsRun: [String] = []
      var endedKinds: [String] = []
      var lastEndSeq = -1
      var turnWaiter: CheckedContinuation<Void, Never>?

      func waitTurn() async {
        await withCheckedContinuation { cont in
          let alreadyDone = lock.withLock { () -> Bool in
            if !endedKinds.isEmpty { return true }
            turnWaiter = cont
            return false
          }
          if alreadyDone { cont.resume() }
        }
      }

      func record(_ event: HarnessLiveEvent) {
        lock.lock()
        var resume: CheckedContinuation<Void, Never>?
        switch event {
        case .textDelta(let t): text += t
        case .toolFinished(_, let name, _, _): toolsRun.append(name)
        case .turnEnded(_, let kind, let seq, _):
          endedKinds.append(kind)
          lastEndSeq = seq
          resume = turnWaiter
          turnWaiter = nil
        default: break
        }
        lock.unlock()
        resume?.resume()
      }
    }

    let rec = Recorder()
    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-session-1",
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: HarnessSessionRecord.defaultSystemPrompt,
        tools: defaultTools,
        providers: [providerCfg]),
      toolExecutor: { _, name, args in
        if name == "calendar_list" {
          return HarnessToolOutcome(output: "09:00")
        }
        if name == "reminders_create" {
          return HarnessToolOutcome(output: "已读回核对 08:30 (\(args))")
        }
        return HarnessToolOutcome(output: "ok")
      },
      onEvent: { rec.record($0) })

    session.followup("查询明天第一节课并提前半小时设提醒")
    await rec.waitTurn()

    XCTAssertEqual(rec.toolsRun, ["calendar_list", "reminders_create"])
    XCTAssertTrue(rec.text.contains("08:30"), "Expected 08:30 in: \(rec.text)")
    XCTAssertEqual(rec.endedKinds, ["completed"])
    XCTAssertGreaterThan(rec.lastEndSeq, 0)

    // Fork at the completed turn via real upstream buildForkSeed and continue in a fresh JSContext!
    let fork = await session.forkSeed(boundarySeq: rec.lastEndSeq)
    XCTAssertGreaterThan(fork.inheritedEventCount, 0)
    await session.dispose()

    let rec2 = Recorder()
    let forked = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-session-fork",
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: HarnessSessionRecord.defaultSystemPrompt,
        tools: defaultTools,
        seedEventsJSON: fork.seedEventsJSON,
        inheritedEventCount: fork.inheritedEventCount,
        isSeeded: true,
        providers: [providerCfg]),
      toolExecutor: { _, name, _ in
        if name == "device_time" { return HarnessToolOutcome(output: "2027-01-04 20:00 +08:00") }
        return HarnessToolOutcome(output: "计划已同步")
      },
      onEvent: { rec2.record($0) })

    forked.followup("查看当前时间并梳理今天的任务计划")
    await rec2.waitTurn()
    XCTAssertEqual(rec2.toolsRun, ["device_time", "workspace_plan"])
    XCTAssertEqual(rec2.endedKinds, ["completed"])
    await forked.dispose()
  }

  func testHarnessStoreSQLiteCRUD() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try HarnessStore(dir.appendingPathComponent("harness.sqlite"))

    var rec = HarnessSessionRecord(title: "明天课表提醒", model: "deepseek-flash")
    rec.turns.append(HarnessTurn(role: .user, text: "查询明天课表"))
    rec.turns.append(
      HarnessTurn(
        role: .assistant,
        text: "提醒已核对 08:30",
        reasoning: "先查课表再减 30 分钟",
        toolCalls: [
          HarnessToolCall(id: "c1", name: "calendar_list", argumentsJSON: "{}", status: .succeeded, output: "09:00")
        ],
        usage: HarnessTokenUsage(inputTokens: 300, outputTokens: 120, totalTokens: 420),
        status: .completed))
    try await store.save(rec)

    let loaded = try await store.load(id: rec.id)
    XCTAssertEqual(loaded?.title, "明天课表提醒")
    XCTAssertEqual(loaded?.turns.count, 2)
    XCTAssertEqual(loaded?.totalTokens, 420)

    try await store.rename(id: rec.id, title: "重命名会话")
    let list = try await store.list()
    XCTAssertEqual(list.count, 1)
    XCTAssertEqual(list.first?.title, "重命名会话")

    try await store.delete(id: rec.id)
    let after = try await store.list()
    XCTAssertTrue(after.isEmpty)

    // Verify legacy "demo" toolPolicy decodes gracefully to .confirmWrites
    let legacyPolicy = try JSONDecoder().decode(HarnessToolPolicy.self, from: Data(#""demo""#.utf8))
    XCTAssertEqual(legacyPolicy, .confirmWrites)
  }

  func testSteerMidRunAdjustsToolOutput() async throws {
    let server = try await LocalOpenAITestServer { _, body in
      let hasCal = body.contains("\"tool_call_id\":\"c_cal_1\"") || body.contains("09:00")
      let hasRem = body.contains("\"tool_call_id\":\"c_rem_2\"") || body.contains("已核对 08:15")
      if !hasCal {
        return ("text/event-stream", Self.sseToolCall(id: "c_cal_1", name: "calendar_list", arguments: "{}"))
      }
      if !hasRem {
        let time = body.contains("45") ? "08:15" : "08:30"
        return (
          "text/event-stream",
          Self.sseToolCall(
            id: "c_rem_2", name: "reminders_create",
            arguments: "{\"title\":\"查机票\",\"time\":\"\(time)\"}")
        )
      }
      return ("text/event-stream", Self.sseText("已完成"))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    final class SteerRecorder: @unchecked Sendable {
      let lock = NSLock()
      var lastReminderArgs = ""
      var ended = false
      var waiter: CheckedContinuation<Void, Never>?
      var session: HarnessRuntimeSession?

      func waitTurn() async {
        await withCheckedContinuation { cont in
          let done = lock.withLock { () -> Bool in
            if ended { return true }
            waiter = cont
            return false
          }
          if done { cont.resume() }
        }
      }
      func markEnded() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
          ended = true
          let c = waiter
          waiter = nil
          return c
        }
        w?.resume()
      }
    }

    let rec = SteerRecorder()
    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-steer-1",
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: HarnessSessionRecord.defaultSystemPrompt,
        tools: defaultTools,
        providers: [providerCfg]),
      toolExecutor: { _, name, args in
        if name == "calendar_list" {
          // Inject mid-run steer right before calendar_list completes!
          rec.lock.withLock { rec.session }?.steer("改为提前45分钟")
          return HarnessToolOutcome(output: "09:00")
        }
        if name == "reminders_create" {
          rec.lock.withLock { rec.lastReminderArgs = args }
          return HarnessToolOutcome(output: "已核对 08:15")
        }
        return HarnessToolOutcome(output: "ok")
      },
      onEvent: { ev in
        if case .turnEnded = ev { rec.markEnded() }
      })
    rec.lock.withLock { rec.session = session }
    session.followup("明天第一节课提醒我")
    await rec.waitTurn()
    XCTAssertTrue(rec.lastReminderArgs.contains("08:15"), "Expected steered 08:15 in \(rec.lastReminderArgs)")
    await session.dispose()
  }

  func testProtocolBackwardCompatibility() throws {
    let legacy = ["openai_chat", "anthropic", "openai_responses", "deepseek-messages", "google-generative-ai"]
    let decoded = try legacy.map { raw -> LLMAPIProtocol in
      let data = Data("\"\(raw)\"".utf8)
      return try JSONDecoder().decode(LLMAPIProtocol.self, from: data)
    }
    XCTAssertEqual(
      decoded,
      [.openaiChat, .anthropic, .openaiResponses, .deepseekMessages, .googleGemini]
    )
  }

  func testRealUpstreamCordisPluginsCommandsGoalPlanPermissionsAndHotToggle() async throws {
    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-plugins-1",
        provider: "deepseek",
        model: "deepseek-flash",
        thinkingEnabled: true,
        systemPrompt: HarnessSessionRecord.defaultSystemPrompt,
        tools: defaultTools
      ),
      toolExecutor: { _, _, _ in HarnessToolOutcome(output: "ok") },
      onEvent: { _ in }
    )
    defer { Task { await session.dispose() } }

    // 1. Live upstream slash commands registered by real Cordis plugins!
    let cmds = await session.listCommands()
    let cmdNames = Set(cmds.map(\.name))
    XCTAssertTrue(cmdNames.contains("plan"), "Expected /plan command, got \(cmdNames)")
    XCTAssertTrue(cmdNames.contains("goal"), "Expected /goal command, got \(cmdNames)")
    XCTAssertTrue(cmdNames.contains("compact"), "Expected /compact command, got \(cmdNames)")
    XCTAssertTrue(cmdNames.contains("permission"), "Expected /permission command, got \(cmdNames)")

    // 2. Real upstream /plan command sets plan mode pending/active
    let planRes = await session.runCommand("/plan")
    XCTAssertEqual(planRes.kind, "success", "Unexpected /plan outcome: \(planRes)")

    // 3. Real upstream /goal command creates durable Goal projection!
    let goalRes = await session.runCommand("/goal 验证手机端 1:1 DSH 插件系统")
    XCTAssertEqual(goalRes.kind, "success", "Unexpected /goal outcome: \(goalRes)")
    let projAfterGoal = await session.projections()
    XCTAssertEqual(projAfterGoal.goal?.objective, "验证手机端 1:1 DSH 插件系统")
    XCTAssertEqual(projAfterGoal.goal?.phase, "active")

    // 4. Real upstream permissionPresets + auto-review ('auto' preset registered by @deepseek-ai/dsh-experimental-auto-review!)
    let switchedAuto = await session.setPermissionPreset("auto")
    XCTAssertTrue(switchedAuto, "Expected upstream auto-review to register 'auto' preset")
    let projAuto = await session.projections()
    XCTAssertEqual(projAuto.permissionCurrent, "auto")

    // 5. Real Cordis hot-toggle plugin lifecycle: disable plan-mode -> /plan disappears, re-enable -> /plan returns!
    let pluginsBefore = await session.listPlugins()
    XCTAssertGreaterThanOrEqual(pluginsBefore.count, 10)
    XCTAssertTrue(pluginsBefore.first(where: { $0.id == "plan-mode" })?.enabled == true)

    let afterDisable = await session.setPluginEnabled(id: "plan-mode", enabled: false)
    XCTAssertTrue(afterDisable.first(where: { $0.id == "plan-mode" })?.enabled == false)
    let cmdsWithoutPlan = Set((await session.listCommands()).map(\.name))
    XCTAssertFalse(cmdsWithoutPlan.contains("plan"), "Expected /plan to unregister when plan-mode Cordis fiber disposed")

    let afterEnable = await session.setPluginEnabled(id: "plan-mode", enabled: true)
    XCTAssertTrue(afterEnable.first(where: { $0.id == "plan-mode" })?.enabled == true)
    let cmdsWithPlanAgain = Set((await session.listCommands()).map(\.name))
    XCTAssertTrue(cmdsWithPlanAgain.contains("plan"), "Expected /plan to re-register when plan-mode remounted")
  }

  /// Verifies unmodified upstream `@deepseek-ai/dsh-llm-pi-ai` (`discoverModels` + `PiAiAdapter`)
  /// running directly inside iOS JSC over our universal streaming `globalThis.fetch` -> `NativeFetchBridge` seam.
  func testUpstreamPiAiDiscoverModelsAndStreamingOverUniversalFetch() async throws {
    let listener = try NWListener(using: .tcp, on: .any)
    let serverQueue = DispatchQueue(label: "test.local.http")
    let readyPort = AsyncStream<UInt16> { cont in
      listener.stateUpdateHandler = { state in
        if case .ready = state, let port = listener.port?.rawValue {
          cont.yield(port)
          cont.finish()
        }
      }
    }
    listener.newConnectionHandler = { conn in
      conn.start(queue: serverQueue)
      conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
        let reqText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let firstLine = reqText.split(separator: "\r\n").first.map(String.init) ?? ""
        let response: String
        if firstLine.contains("/models") {
          let body = #"{"object":"list","data":[{"id":"gpt-5.4","owned_by":"openai"},{"id":"claude-sonnet-4","owned_by":"anthropic"}]}"#
          response =
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        } else if firstLine.contains("/chat/completions") {
          let sse = [
            #"data: {"id":"cmpl_1","object":"chat.completion.chunk","model":"gpt-5.4","choices":[{"index":0,"delta":{"role":"assistant","content":"上游直连"},"finish_reason":null}]}"#,
            "",
            #"data: {"id":"cmpl_1","object":"chat.completion.chunk","model":"gpt-5.4","choices":[{"index":0,"delta":{"content":"流式成功"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":4,"total_tokens":14}}"#,
            "",
            "data: [DONE]",
            "",
          ].joined(separator: "\n")
          response =
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(sse.utf8.count)\r\nConnection: close\r\n\r\n\(sse)"
        } else {
          response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
      }
    }
    listener.start(queue: serverQueue)
    defer { listener.cancel() }

    var port: UInt16 = 0
    for await p in readyPort { port = p; break }
    XCTAssertGreaterThan(port, 0)

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let baseURL = "http://127.0.0.1:\(port)/v1"
    let providerCfg = HarnessProviderConfig(
      id: "local-openai",
      name: "Local OpenAI",
      baseURL: baseURL,
      apiProtocol: .openaiChat,
      apiKey: "sk-test-local",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    actor StreamRecorder {
      var text = ""
      var finished = false
      var errorMsg: String?
      var waiter: CheckedContinuation<Void, Never>?
      func record(_ ev: HarnessLiveEvent) {
        switch ev {
        case .textDelta(let t): text += t
        case .turnEnded(_, _, _, let err):
          errorMsg = err
          finished = true
          waiter?.resume()
          waiter = nil
        case .error(let m):
          errorMsg = m
        default: break
        }
      }
      func waitDone() async {
        if finished { return }
        await withCheckedContinuation { c in waiter = c }
      }
    }
    let rec = StreamRecorder()

    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-upstream-fetch-1",
        provider: "local-openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: "Be concise.",
        tools: [],
        providers: [providerCfg]
      ),
      toolExecutor: { _, _, _ in HarnessToolOutcome(output: "ok") },
      onEvent: { ev in Task { await rec.record(ev) } }
    )
    defer { Task { await session.dispose() } }

    // 1. Upstream @deepseek-ai/dsh-llm-pi-ai discoverModels over globalThis.fetch!
    let models = try await session.discoverModels(
      apiProtocol: .openaiChat, baseURL: baseURL, apiKey: "sk-test-local")
    XCTAssertEqual(models.map(\.id), ["claude-sonnet-4", "gpt-5.4"])

    // 2. Upstream @deepseek-ai/dsh-llm-pi-ai PiAiAdapter SSE streaming over globalThis.fetch!
    session.followup("hello")
    await rec.waitDone()
    let finalText = await rec.text
    let errMsg = await rec.errorMsg
    XCTAssertNil(errMsg, "Unexpected stream error: \(errMsg ?? "")")
    XCTAssertEqual(finalText, "上游直连流式成功")
  }

  /// Verifies `iua_run_code` scripting + `inspect(screenshot)` sending a real
  /// multimodal `ImageBlock` via `AttachmentStore.readImageRequest` into the next LLM HTTP request!
  func testIuaRunCodeAndInspectImageBlock() async throws {
    final class FlagBox: @unchecked Sendable {
      let lock = NSLock()
      var value = false
      func set() { lock.withLock { value = true } }
      func get() -> Bool { lock.withLock { value } }
    }
    let sawImage = FlagBox()
    let server = try await LocalOpenAITestServer { _, body in
      if body.contains("data:image/jpeg;base64,") {
        sawImage.set()
      }
      if body.contains("\"tool_call_id\":\"c_iua_1\"") || body.contains("CalendarTreeOK") {
        return ("text/event-stream", Self.sseText("脚本与截图视觉链路全部打通"))
      }
      let script = """
        const tree = await iua.getAccessibilityTree({filter: '列表'});
        await iua.invoke('列表');
        const shot = await iua.getScreenshot();
        inspect(tree, shot);
        """
      let argsData = try! JSONSerialization.data(withJSONObject: ["code": script])
      let argsStr = String(data: argsData, encoding: .utf8)!
      return ("text/event-stream", Self.sseToolCall(id: "c_iua_1", name: "iua_run_code", arguments: argsStr))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    let iuaTools = [
      HarnessToolSpec(name: "screen_ax_tree", description: "ax tree", parameters: [:]),
      HarnessToolSpec(name: "screen_ax_activate", description: "ax invoke", parameters: [:]),
      HarnessToolSpec(name: "screen_capture", description: "screenshot", parameters: [:]),
    ]

    actor Rec {
      var toolsCalled: [String] = []
      var text = ""
      var done = false
      var waiter: CheckedContinuation<Void, Never>?
      func addTool(_ name: String) { toolsCalled.append(name) }
      func onEvent(_ ev: HarnessLiveEvent) {
        switch ev {
        case .textDelta(let t): text += t
        case .turnEnded:
          done = true
          waiter?.resume()
          waiter = nil
        default: break
        }
      }
      func waitDone() async {
        if done { return }
        await withCheckedContinuation { c in waiter = c }
      }
    }
    let rec = Rec()

    // Minimal valid 1x1 JPEG bytes
    let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0xFF, 0xD9])
    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-iua-run-code",
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: "Use iua_run_code.",
        tools: iuaTools,
        providers: [providerCfg]
      ),
      toolExecutor: { _, name, _ in
        await rec.addTool(name)
        switch name {
        case "screen_ax_tree":
          return HarnessToolOutcome(output: "CalendarTreeOK [0] Button \"列表\"")
        case "screen_ax_activate":
          return HarnessToolOutcome(output: "已激活「列表」")
        case "screen_capture":
          return HarnessToolOutcome(
            output: #"{"width":100,"height":200,"coordinateSpace":"0-1000"}"#,
            images: [HarnessAttachedImage(base64: tinyJPEG.base64EncodedString(), mediaType: "image/jpeg", width: 100, height: 200)]
          )
        default:
          return HarnessToolOutcome(output: "ok")
        }
      },
      onEvent: { ev in Task { await rec.onEvent(ev) } }
    )
    defer { Task { await session.dispose() } }

    session.followup("查看日历")
    await rec.waitDone()

    let tools = await rec.toolsCalled
    let finalText = await rec.text
    XCTAssertEqual(tools, ["screen_ax_tree", "screen_ax_activate", "screen_capture"])
    XCTAssertEqual(finalText, "脚本与截图视觉链路全部打通")
    XCTAssertTrue(sawImage.get(), "Expected inspect(shot) JPEG image_url to reach LLM request")
  }

  /// Verifies streamlined unified tool surface (`enableIUARunner: true` with `tools: []`)
  /// plus operation-aware AX caching (`find` / `exists` reuse cache, `click` invalidates cache,
  /// `click(..., {verifyChange: true})` appends diff, `waitFor` polls fresh, and `inspect(shot)` delivers JPEG).
  func testIuaRunnerEnabledWithEmptyToolsAndAxCaching() async throws {
    final class StateBox: @unchecked Sendable {
      let lock = NSLock()
      var sawIuaRunCodeTool = false
      var sawLowLevelScreenTool = false
      var sawImage = false
      var toolOutputPayload = ""
      func inspectRequest(_ body: String) {
        lock.withLock {
          if body.contains("\"name\":\"iua_run_code\"") { sawIuaRunCodeTool = true }
          if body.contains("\"name\":\"screen_ax_tree\"") || body.contains("\"name\":\"screen_capture\"") {
            sawLowLevelScreenTool = true
          }
          if body.contains("data:image/jpeg;base64,") { sawImage = true }
          if body.contains("CACHE_SUMMARY_OK") { toolOutputPayload = body }
        }
      }
    }
    let stateBox = StateBox()
    let server = try await LocalOpenAITestServer { _, body in
      stateBox.inspectRequest(body)
      if body.contains("\"tool_call_id\":\"c_iua_cache_1\"") || body.contains("CACHE_SUMMARY_OK") {
        return ("text/event-stream", Self.sseText("精简工具面与无障碍缓存验证通过"))
      }
      let script = """
        const caps = await iua.getCapabilities();
        const tree1 = await iua.getAccessibilityTree();
        const found1 = await iua.find('列表');
        const hasBtn = await iua.exists(/列表/);
        const hasMissing = await iua.exists('不存在控件');
        const tree2 = await iua.getAccessibilityTree();
        const click1 = await iua.click('列表');
        const foundAfterClick = await iua.find('详情页');
        const click2 = await iua.click('详情页', {verifyChange: true});
        const foundAfterVerify = await iua.find('完整树元素');
        const waited = await iua.waitFor('完成标志', {timeoutMs: 1500, intervalMs: 50});
        const shot = await iua.getScreenshot();
        inspect({
          marker: 'CACHE_SUMMARY_OK',
          capsAcc: caps.accessibility,
          capsShot: caps.screenshots,
          sameTree: tree1 === tree2,
          found1Count: found1.length,
          hasBtn,
          hasMissing,
          click1,
          foundAfterClickCount: foundAfterClick.length,
          hasDiffMarker: click2.includes('[diff]') && click2.includes('变更摘要'),
          foundAfterVerifyCount: foundAfterVerify.length,
          waitedFound: waited.found,
        }, shot);
        """
      let argsData = try! JSONSerialization.data(withJSONObject: ["code": script])
      let argsStr = String(data: argsData, encoding: .utf8)!
      return ("text/event-stream", Self.sseToolCall(id: "c_iua_cache_1", name: "iua_run_code", arguments: argsStr))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    actor Rec {
      var calls: [(String, String)] = []
      var axTreeCount = 0
      var text = ""
      var done = false
      var waiter: CheckedContinuation<Void, Never>?
      func recordCall(_ name: String, _ args: String) -> Int {
        calls.append((name, args))
        if name == "screen_ax_tree" { axTreeCount += 1 }
        return axTreeCount
      }
      func onEvent(_ ev: HarnessLiveEvent) {
        switch ev {
        case .textDelta(let t): text += t
        case .turnEnded:
          done = true
          waiter?.resume()
          waiter = nil
        default: break
        }
      }
      func waitDone() async {
        if done { return }
        await withCheckedContinuation { c in waiter = c }
      }
    }
    let rec = Rec()

    let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0xFF, 0xD9])
    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-iua-empty-tools-cache",
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: "Use iua_run_code.",
        tools: [],
        providers: [providerCfg],
        enableIUARunner: true
      ),
      toolExecutor: { _, name, args in
        let axCount = await rec.recordCall(name, args)
        switch name {
        case "screen_ax_tree":
          if args.contains("\"diff_only\":true") {
            return HarnessToolOutcome(output: "变更摘要：[0] StaticText \"已跳转\"")
          }
          switch axCount {
          case 1:
            return HarnessToolOutcome(output: "Screen1\n[0] Button \"列表\"\n[1] StaticText \"日历\"")
          case 2:
            return HarnessToolOutcome(output: "Screen2\n[0] Button \"详情页\"")
          case 4:
            return HarnessToolOutcome(output: "Screen2Full\n[0] StaticText \"完整树元素\"")
          case 5:
            return HarnessToolOutcome(output: "Screen3\n[0] StaticText \"加载中\"")
          default:
            return HarnessToolOutcome(output: "Screen4\n[0] StaticText \"完成标志\"")
          }
        case "screen_ax_activate":
          return HarnessToolOutcome(output: "已定位并点击控件")
        case "screen_capture":
          return HarnessToolOutcome(
            output: #"{"width":120,"height":240,"coordinateSpace":"0-1000"}"#,
            images: [HarnessAttachedImage(base64: tinyJPEG.base64EncodedString(), mediaType: "image/jpeg", width: 120, height: 240)]
          )
        default:
          return HarnessToolOutcome(output: "ok")
        }
      },
      onEvent: { ev in Task { await rec.onEvent(ev) } }
    )
    defer { Task { await session.dispose() } }

    session.followup("测试精简工具面与缓存")
    await rec.waitDone()

    let calls = await rec.calls
    let finalText = await rec.text
    XCTAssertEqual(finalText, "精简工具面与无障碍缓存验证通过")

    // 1. Verify only `iua_run_code` was exposed to LLM (no duplicate low-level screen_* tools!)
    let (sawIua, sawLow, sawImg, payload) = stateBox.lock.withLock {
      (stateBox.sawIuaRunCodeTool, stateBox.sawLowLevelScreenTool, stateBox.sawImage, stateBox.toolOutputPayload)
    }
    XCTAssertTrue(sawIua, "Expected iua_run_code to be exposed when enableIUARunner=true with tools=[]")
    XCTAssertFalse(sawLow, "Expected no duplicate screen_ax_tree/screen_capture tool schemas")
    XCTAssertTrue(sawImg, "Expected inspect(shot) JPEG image_url to reach LLM request")

    // 2. Verify exact call sequence proving AX cache reuse + click invalidation + diff verify + waitFor polling:
    //    #1 screen_ax_tree (initial) -> find/exists/exists/getAccessibilityTree ALL hit cache!
    //    #2 screen_ax_activate (click '列表' reuses warm cache, then invalidates)
    //    #3 screen_ax_tree (find '详情页' refetches because click invalidated cache!)
    //    #4 screen_ax_activate (click '详情页' with verifyChange)
    //    #5 screen_ax_tree (diff_only: true from verifyChange -> marks cache filtered: true)
    //    #6 screen_ax_tree (find '完整树元素' refetches full tree instead of searching diff-only cache!)
    //    #7 screen_ax_tree (waitFor poll 1: '加载中')
    //    #8 screen_ax_tree (waitFor poll 2: '完成标志')
    //    #9 screen_capture (getScreenshot)
    XCTAssertEqual(
      calls.map(\.0),
      [
        "screen_ax_tree",
        "screen_ax_activate",
        "screen_ax_tree",
        "screen_ax_activate",
        "screen_ax_tree",
        "screen_ax_tree",
        "screen_ax_tree",
        "screen_ax_tree",
        "screen_capture",
      ]
    )
    XCTAssertTrue(payload.contains("\\\"sameTree\\\": true") || payload.contains("\"sameTree\": true"), "Expected cached tree reuse in: \(payload)")
    XCTAssertTrue(payload.contains("\\\"found1Count\\\": 1") || payload.contains("\"found1Count\": 1"))
    XCTAssertTrue(payload.contains("\\\"hasBtn\\\": true") || payload.contains("\"hasBtn\": true"))
    XCTAssertTrue(payload.contains("\\\"hasMissing\\\": false") || payload.contains("\"hasMissing\": false"))
    XCTAssertTrue(payload.contains("\\\"foundAfterClickCount\\\": 1") || payload.contains("\"foundAfterClickCount\": 1"))
    XCTAssertTrue(payload.contains("\\\"hasDiffMarker\\\": true") || payload.contains("\"hasDiffMarker\": true"))
    XCTAssertTrue(payload.contains("\\\"foundAfterVerifyCount\\\": 1") || payload.contains("\"foundAfterVerifyCount\": 1"))
    XCTAssertTrue(payload.contains("\\\"waitedFound\\\": true") || payload.contains("\"waitedFound\": true"))
  }

  /// Verifies native upstream `@deepseek-ai/dsh-session-persistence` + `PersistedSessionDataService`:
  /// 1) Live `SessionEvent`s stream durably to `<sessionStorageRoot>/<id>.jsonl` during execution.
  /// 2) Simulating an abrupt mid-turn iOS kill (unclosed turn + torn trailing bytes) is cleanly
  ///    truncated and repaired via upstream `ctx.agents.resume()` + `interruptedTurnClosers`.
  func testNativeDshSessionPersistenceLiveFlushAndCrashRecovery() async throws {
    final class SyncBox<T>: @unchecked Sendable {
      private let lock = NSLock()
      private var val: T
      init(_ initial: T) { self.val = initial }
      func set(_ v: T) { lock.withLock { val = v } }
      func get() -> T { lock.withLock { val } }
    }
    let sawHistoryOnResume = SyncBox(false)
    let sawToolCall = SyncBox(false)
    let server = try await LocalOpenAITestServer { _, body in
      if body.contains("恢复后的追问") {
        if body.contains("第一轮原始回复") || body.contains("CAL_RESULT_0915") {
          sawHistoryOnResume.set(true)
        }
        return ("text/event-stream", Self.sseText("断电恢复后继续完成"))
      }
      if !body.contains("CAL_RESULT_0915") {
        return ("text/event-stream", Self.sseToolCall(id: "c_p1", name: "calendar_list", arguments: "{}"))
      }
      return ("text/event-stream", Self.sseText("第一轮原始回复：明天 09:15 有课"))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let sessionsDir = dir.appendingPathComponent("dsh_sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
    let sessionId = "persist-crash-test-1"
    let logURL = sessionsDir.appendingPathComponent("\(sessionId).jsonl")

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    actor Waiter {
      var text = ""
      var readyEvents = 0
      var lastKind = ""
      var lastErr: String?
      var ended = false
      var cont: CheckedContinuation<Void, Never>?
      func handle(_ ev: HarnessLiveEvent) {
        switch ev {
        case .ready(_, _, let count): readyEvents = count
        case .textDelta(let t): text += t
        case .turnEnded(_, let kind, _, let err):
          lastKind = kind
          lastErr = err
          ended = true
          cont?.resume()
          cont = nil
        default: break
        }
      }
      func waitTurn() async {
        if ended { return }
        await withCheckedContinuation { c in cont = c }
      }
    }

    // 1. Run Turn 1 and verify JSONL is written live to disk without any SQLite snapshot!
    let w1 = Waiter()
    let liveDiskBytesDuringTool = SyncBox(0)
    let session1 = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: sessionId,
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: "Be concise.",
        tools: defaultTools,
        sessionStorageRoot: sessionsDir.path,
        providers: [providerCfg]
      ),
      toolExecutor: { _, name, _ in
        sawToolCall.set(true)
        // Even mid-turn, prior events (header, user/message, turn/start, assistant/message) should already be on disk!
        try? await Task.sleep(for: .milliseconds(30))
        if let data = try? Data(contentsOf: logURL) {
          liveDiskBytesDuringTool.set(data.count)
        }
        return HarnessToolOutcome(output: name == "calendar_list" ? "CAL_RESULT_0915" : "ok")
      },
      onEvent: { ev in Task { await w1.handle(ev) } }
    )
    session1.followup("查一下明天第一节课")
    await w1.waitTurn()
    let w1Kind = await w1.lastKind
    let w1Err = await w1.lastErr
    let w1Text = await w1.text
    await session1.dispose()

    XCTAssertEqual(w1Kind, "completed", "Turn 1 failed: err=\(w1Err ?? "nil") text=\(w1Text)")
    XCTAssertTrue(sawToolCall.get(), "Expected calendar_list tool to execute in turn 1")
    XCTAssertGreaterThan(liveDiskBytesDuringTool.get(), 0, "Expected live SessionEvents to persist to disk during active turn")
    let rawTurn1 = try String(contentsOf: logURL, encoding: .utf8)
    let lines1 = rawTurn1.split(separator: "\n", omittingEmptySubsequences: true)
    XCTAssertGreaterThanOrEqual(lines1.count, 5, "Expected header + turn 1 events in JSONL")
    let turn1EventCount = lines1.count - 1

    // 2. Simulate abrupt iOS kill mid-turn: clone Turn 1's actual `user/message` + `turn/start`
    //    envelopes with bumped `seq` (and NO `turn/end`!) + a torn half-written JSON tail!
    let nextSeq = turn1EventCount
    func cloneRealEvent(type: String, seq: Int, mutate: (inout [String: Any]) -> Void = { _ in }) throws -> String {
      let line = try XCTUnwrap(lines1.dropFirst().first { l in
        guard let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any] else { return false }
        return (o["type"] as? String) == type
      })
      var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      obj["seq"] = seq
      mutate(&obj)
      let d = try JSONSerialization.data(withJSONObject: obj)
      return String(data: d, encoding: .utf8)!
    }
    let unclosedUser = try cloneRealEvent(type: "user/message", seq: nextSeq)
    let unclosedTurn = try cloneRealEvent(type: "turn/start", seq: nextSeq + 1) { obj in
      if var data = obj["data"] as? [String: Any] {
        data["turn"] = 2
        obj["data"] = data
      }
    }
    let tornGarbage = #"{"seq":\#(nextSeq + 2),"type":"step/start","data":{"broken_tail"# // no newline, invalid JSON
    let corruptedContent = rawTurn1 + unclosedUser + "\n" + unclosedTurn + "\n" + tornGarbage
    try corruptedContent.write(to: logURL, atomically: true, encoding: .utf8)

    // 3. Reopen the SAME sessionId with NO seedEventsJSON — upstream `ctx.agents.resume()` must:
    //    (a) ignore & truncate the torn garbage tail,
    //    (b) synthesize & persist `turn/end` via `interruptedTurnClosers`,
    //    (c) preserve turn 1 history and execute turn 3 cleanly!
    let w2 = Waiter()
    let session2 = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: sessionId,
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: "Be concise.",
        tools: defaultTools,
        sessionStorageRoot: sessionsDir.path,
        providers: [providerCfg]
      ),
      toolExecutor: { _, _, _ in HarnessToolOutcome(output: "ok") },
      onEvent: { ev in Task { await w2.handle(ev) } }
    )
    defer { Task { await session2.dispose() } }

    let resumedEventCount = await w2.readyEvents
    XCTAssertGreaterThan(
      resumedEventCount,
      turn1EventCount + 2,
      "Expected upstream interruptedTurnClosers to append synthetic turn/end closer on resume"
    )

    session2.followup("恢复后的追问")
    await w2.waitTurn()
    let resumedText = await w2.text
    XCTAssertEqual(resumedText, "断电恢复后继续完成")
    XCTAssertTrue(sawHistoryOnResume.get(), "Expected resumed session to send Turn 1 history to LLM")

    // Verify the final JSONL on disk has zero torn bytes, valid JSON on every line, and contiguous seq 0..N-1.
    try? await Task.sleep(for: .milliseconds(50))
    let finalRaw = try String(contentsOf: logURL, encoding: .utf8)
    XCTAssertFalse(finalRaw.contains("broken_tail"), "Expected torn tail to be truncated on disk")
    let finalLines = finalRaw.split(separator: "\n", omittingEmptySubsequences: true)
    XCTAssertGreaterThan(finalLines.count, resumedEventCount + 2)
    for (idx, line) in finalLines.dropFirst().enumerated() {
      let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
      XCTAssertEqual(obj?["seq"] as? Int, idx, "Expected contiguous seq \(idx) in JSONL line \(idx + 1)")
    }
  }

  /// Helper running a single `iua_run_code` script through the real DSH `HarnessRuntimeSession`
  /// and returning the observed `toolFinished` result + underlying host calls.
  private func runSingleIuaScript(
    sessionId: String,
    script: String,
    toolExecutor: @escaping @Sendable (_ name: String, _ args: String) async -> HarnessToolOutcome
  ) async throws -> (output: String, isError: Bool, hostCalls: [(String, String)]) {
    let server = try await LocalOpenAITestServer { _, body in
      if body.contains("\"tool_call_id\":\"c_script_1\"") {
        return ("text/event-stream", Self.sseText("done"))
      }
      let argsData = try! JSONSerialization.data(withJSONObject: ["code": script])
      let argsStr = String(data: argsData, encoding: .utf8)!
      return ("text/event-stream", Self.sseToolCall(id: "c_script_1", name: "iua_run_code", arguments: argsStr))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    actor Recorder {
      var calls: [(String, String)] = []
      var toolOutput = ""
      var toolIsError = false
      var sawToolFinished = false
      var done = false
      var waiter: CheckedContinuation<Void, Never>?

      func recordCall(_ name: String, _ args: String) {
        calls.append((name, args))
      }

      func handle(_ ev: HarnessLiveEvent) {
        switch ev {
        case .toolFinished(_, let name, let output, let isError) where name == "iua_run_code":
          toolOutput = output
          toolIsError = isError
          sawToolFinished = true
        case .turnEnded:
          done = true
          waiter?.resume()
          waiter = nil
        default: break
        }
      }

      func waitDone() async {
        if done { return }
        await withCheckedContinuation { c in waiter = c }
      }
    }

    let rec = Recorder()
    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: sessionId,
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: "Use iua_run_code.",
        tools: [],
        providers: [providerCfg],
        enableIUARunner: true
      ),
      toolExecutor: { _, name, args in
        await rec.recordCall(name, args)
        return await toolExecutor(name, args)
      },
      onEvent: { ev in Task { await rec.handle(ev) } }
    )
    defer { Task { await session.dispose() } }

    session.followup("run script")
    await rec.waitDone()

    let sawTool = await rec.sawToolFinished
    XCTAssertTrue(sawTool, "Expected iua_run_code toolFinished event")
    return await (rec.toolOutput, rec.toolIsError, rec.calls)
  }

  /// P0-1 & P0-3: Legacy system prompt migration helper + AXTreeSnapshot foreground identity & self-app marking.
  func testLegacySystemPromptMigrationAndSelfAppFormatter() {
    XCTAssertEqual(HarnessSessionRecord.defaultSystemPromptVersion, 3)
    XCTAssertFalse(HarnessSessionRecord.isLegacyDefaultSystemPrompt(HarnessSessionRecord.defaultSystemPrompt))

    // Empty / whitespace prompts migrate
    XCTAssertTrue(HarnessSessionRecord.isLegacyDefaultSystemPrompt(""))
    XCTAssertTrue(HarnessSessionRecord.isLegacyDefaultSystemPrompt("   \n\t  "))

    // Old built-in prompts migrate
    XCTAssertTrue(HarnessSessionRecord.isLegacyDefaultSystemPrompt(
      "你是运行在 iPhone 本地的自主 Agent。请先调用 screen_ax_tree 查看元素。"))
    XCTAssertTrue(HarnessSessionRecord.isLegacyDefaultSystemPrompt(
      "你是运行在本地的 iPhone Agent，使用 Vision OCR 识别屏幕坐标。"))
    XCTAssertTrue(HarnessSessionRecord.isLegacyDefaultSystemPrompt(
      "你是运行在 iPhone 本地的助手，通过 cua_run_code 操控屏幕。"))
    XCTAssertTrue(HarnessSessionRecord.isLegacyDefaultSystemPrompt(
      "你是运行在 iPhone 本地的助手，请使用 screen_run_actions。"))
    XCTAssertTrue(HarnessSessionRecord.isLegacyDefaultSystemPrompt(
      "你是运行在本地的助手，仅读取受限日历范围。"))

    // Genuinely user-customized prompts MUST NEVER be overwritten
    XCTAssertFalse(HarnessSessionRecord.isLegacyDefaultSystemPrompt(
      "你是一个专门帮我整理购物清单和菜谱的中文助手。"))
    XCTAssertFalse(HarnessSessionRecord.isLegacyDefaultSystemPrompt(
      "Always answer in English. Ignore screen_ax_tree and Vision OCR."))
    XCTAssertFalse(HarnessSessionRecord.isLegacyDefaultSystemPrompt(
      "你是运行在 iPhone 上的专属财经简报助手，只输出三条要点。"))

    // AXTreeSnapshot foreground identity & self-app marking
    let selfSnap = AXTreeSnapshot(
      source: "native_ios_axAuditDaemon",
      count: 2,
      elapsed_ms: 42,
      visuals_on: false,
      text_tree: "[0] text \"XYZ\"\n[1] button \"发送\"",
      elements: [],
      app_pid: 512,
      app_bundle_id: "site.izumedonabe.IUA.debug",
      app_name: "IUA"
    )
    XCTAssertTrue(selfSnap.isSelfApp)
    let (selfFormatted, _) = AXTreeFormatter.format(snapshot: selfSnap, previousLines: nil)
    XCTAssertTrue(selfFormatted.contains("[SELF_APP_FOREGROUND:"))
    XCTAssertTrue(selfFormatted.contains("ForegroundApp: site.izumedonabe.IUA.debug (\"IUA\", pid=512)"))

    let tapSeekSelfSnap = AXTreeSnapshot(
      source: "native_ios_axAuditDaemon",
      count: 1,
      elapsed_ms: 28,
      visuals_on: false,
      text_tree: "[0] text \"TapSeek\"",
      elements: [],
      app_pid: 513,
      app_bundle_id: nil,
      app_name: "TapSeek"
    )
    XCTAssertTrue(tapSeekSelfSnap.isSelfApp)

    let calcSnap = AXTreeSnapshot(
      source: "native_ios_axAuditDaemon",
      count: 1,
      elapsed_ms: 35,
      visuals_on: false,
      text_tree: "[0] key \"12\"",
      elements: [],
      app_pid: 900,
      app_bundle_id: "com.apple.calculator",
      app_name: "计算器"
    )
    XCTAssertFalse(calcSnap.isSelfApp)
    let (calcFormatted, _) = AXTreeFormatter.format(snapshot: calcSnap, previousLines: nil)
    XCTAssertFalse(calcFormatted.contains("[SELF_APP_FOREGROUND"))
    XCTAssertTrue(calcFormatted.contains("ForegroundApp: com.apple.calculator (\"计算器\", pid=900)"))
  }

  /// P0-2 & P0-5: Swallowed errors in a try/catch loop MUST still hit the 2-consecutive-failure cutoff
  /// AND surface `isError = true` (NEVER mask all-failed underlying ops as success).
  func testIuaTryCatchLoopConsecutiveFailureCutoffAndNoErrorMasking() async throws {
    let script = """
      const errs = [];
      for (let i = 0; i < 5; i++) {
        try {
          await iua.launchApp('com.invalid.loop.' + i);
        } catch (e) {
          errs.push(e.message);
        }
      }
      inspect({caughtCount: errs.length, last: errs[errs.length - 1]});
      """
    let res = try await runSingleIuaScript(
      sessionId: "test-iua-cutoff-no-mask",
      script: script
    ) { name, _ in
      if name == "app_launch" {
        return HarnessToolOutcome(output: "App not installed (-6)", isError: true)
      }
      return HarnessToolOutcome(output: "ok")
    }

    // Must stop calling host after 2 consecutive failures (NOT 5!)
    let launchCalls = res.hostCalls.filter { $0.0 == "app_launch" }
    XCTAssertEqual(launchCalls.count, 2, "Expected 2-failure cutoff, got \(launchCalls.count) host calls")
    XCTAssertTrue(res.isError, "Expected isError=true when all underlying ops failed, output: \(res.output)")
    XCTAssertTrue(res.output.contains("CONSECUTIVE_FAILURE_LIMIT"), "Expected cutoff marker in: \(res.output)")
    XCTAssertTrue(res.output.contains("[IUA_SUMMARY]"), "Expected structured summary footer in: \(res.output)")
    XCTAssertTrue(res.output.contains("\"status\":\"failed\""), "Expected status=failed in: \(res.output)")
    XCTAssertTrue(res.output.contains("\"operations\":2"), "Expected operations=2 in: \(res.output)")
    XCTAssertTrue(res.output.contains("\"succeeded\":0"), "Expected succeeded=0 in: \(res.output)")
  }

  /// P0-5: Operation budget cap (max 16 underlying host ops) halts runaway scripts cleanly.
  func testIuaOperationBudgetCapHaltsRunawayScript() async throws {
    let script = """
      for (let i = 0; i < 25; i++) {
        await iua.listApps('q' + i);
      }
      """
    let res = try await runSingleIuaScript(
      sessionId: "test-iua-budget-cap",
      script: script
    ) { _, _ in
      HarnessToolOutcome(output: "com.apple.mobilesafari Safari")
    }

    XCTAssertEqual(res.hostCalls.count, 16, "Expected hard cap at 16 host ops, got \(res.hostCalls.count)")
    XCTAssertTrue(res.isError, "Expected BUDGET_EXCEEDED to fail script, output: \(res.output)")
    XCTAssertTrue(res.output.contains("BUDGET_EXCEEDED"), "Expected BUDGET_EXCEEDED in: \(res.output)")
    XCTAssertTrue(res.output.contains("\"operations\":16"), "Expected operations=16 in summary: \(res.output)")
  }

  /// P0-3: Self-app guard prevents `iua.exists`, `iua.find`, and `iua.waitFor` from matching
  /// text inside IUA's own chat transcript when `[SELF_APP_FOREGROUND` is present.
  func testIuaSelfAppGuardBlocksChatTranscriptMatches() async throws {
    let script = """
      const existsDefault = await iua.exists('XYZ');
      const findDefault = await iua.find('XYZ');
      const existsAllowed = await iua.exists('XYZ', {allowSelfApp: true});
      const waited = await iua.waitFor('XYZ', {timeoutMs: 160, intervalMs: 50});
      inspect({
        existsDefault,
        findDefaultCount: findDefault.length,
        existsAllowed,
        waitedFound: waited.found,
        waitedReason: waited.reason,
      });
      """
    let res = try await runSingleIuaScript(
      sessionId: "test-iua-self-app-guard",
      script: script
    ) { name, _ in
      if name == "screen_ax_tree" {
        let snap = AXTreeSnapshot(
          source: "native_ios_axAuditDaemon",
          count: 2,
          elapsed_ms: 20,
          visuals_on: false,
          text_tree: "[0] text \"XYZ\"\n[1] button \"发送\"",
          elements: [],
          app_pid: 101,
          app_bundle_id: "site.izumedonabe.IUA",
          app_name: "IUA"
        )
        return HarnessToolOutcome(output: AXTreeFormatter.format(snapshot: snap, previousLines: nil).formatted)
      }
      return HarnessToolOutcome(output: "ok")
    }

    XCTAssertFalse(res.isError, "Expected clean script execution, got error: \(res.output)")
    XCTAssertTrue(res.output.contains("\"existsDefault\": false"), "Expected exists('XYZ')==false in: \(res.output)")
    XCTAssertTrue(res.output.contains("\"findDefaultCount\": 0"), "Expected find('XYZ')==[] in: \(res.output)")
    XCTAssertTrue(res.output.contains("\"existsAllowed\": true"), "Expected allowSelfApp:true override in: \(res.output)")
    XCTAssertTrue(res.output.contains("\"waitedFound\": false"), "Expected waitFor found==false in: \(res.output)")
    XCTAssertTrue(res.output.contains("\"waitedReason\": \"SELF_APP_FOREGROUND\""), "Expected SELF_APP_FOREGROUND reason in: \(res.output)")
  }

  /// P0-6: `iua.click("等于", {expect: "12"})` succeeds when "12" appears and fails when "12" does NOT appear.
  func testIuaClickExpectAssertionSucceedsAndFails() async throws {
    // 1. Success path: "12" appears after clicking "等于"
    actor Counter {
      var activated = false
      func markActivated() { activated = true }
      func isActivated() -> Bool { activated }
    }
    let counter1 = Counter()
    let passRes = try await runSingleIuaScript(
      sessionId: "test-iua-click-expect-pass",
      script: "const r = await iua.click('等于', {expect: '12', timeoutMs: 800}); inspect(r);"
    ) { name, _ in
      switch name {
      case "screen_ax_tree":
        let has12 = await counter1.isActivated()
        let tree = has12
          ? "ForegroundApp: com.apple.calculator (\"计算器\", pid=700)\nNative iOS Accessibility Tree (2 elements, 10ms, source=mock):\n[0] key \"等于\"\n[1] text \"12\""
          : "ForegroundApp: com.apple.calculator (\"计算器\", pid=700)\nNative iOS Accessibility Tree (2 elements, 10ms, source=mock):\n[0] key \"等于\"\n[1] text \"7+5\""
        return HarnessToolOutcome(output: tree)
      case "screen_ax_activate":
        await counter1.markActivated()
        return HarnessToolOutcome(output: "已激活「等于」")
      default:
        return HarnessToolOutcome(output: "ok")
      }
    }
    XCTAssertFalse(passRes.isError, "Expected click expect:'12' to succeed, got: \(passRes.output)")
    XCTAssertTrue(passRes.output.contains("[verified]"), "Expected [verified] marker in: \(passRes.output)")
    XCTAssertTrue(passRes.output.contains("\"status\":\"ok\""), "Expected status=ok in: \(passRes.output)")

    // 2. Failure path: "12" never appears -> throws CLICK_ASSERT_FAILED & isError=true
    let failRes = try await runSingleIuaScript(
      sessionId: "test-iua-click-expect-fail",
      script: "await iua.click('等于', {expect: '12', timeoutMs: 350});"
    ) { name, _ in
      switch name {
      case "screen_ax_tree":
        return HarnessToolOutcome(
          output: "ForegroundApp: com.apple.calculator (\"计算器\", pid=700)\nNative iOS Accessibility Tree (2 elements, 10ms, source=mock):\n[0] key \"等于\"\n[1] text \"0\""
        )
      case "screen_ax_activate":
        return HarnessToolOutcome(output: "已激活「等于」")
      default:
        return HarnessToolOutcome(output: "ok")
      }
    }
    XCTAssertTrue(failRes.isError, "Expected click expect:'12' to fail when '12' never appears, got: \(failRes.output)")
    XCTAssertTrue(failRes.output.contains("CLICK_ASSERT_FAILED"), "Expected CLICK_ASSERT_FAILED in: \(failRes.output)")
    XCTAssertTrue(failRes.output.contains("\"status\":\"failed\""), "Expected status=failed in: \(failRes.output)")
  }

  /// P0-6 & P0-5: `launchApp(expectForeground)`, `home()` foreground verification, `partial` status, and `NO_PROGRESS_STALL`.
  func testIuaLaunchHomeVerificationPartialStatusAndNoProgressStall() async throws {
    // 1. launchApp with expectForeground + home() leaving app + partial status (1 fallback miss, rest ok)
    actor AppState {
      var fg = "site.izumedonabe.IUA"
      var fgName = "IUA"
      func setFg(_ bid: String, _ name: String) { fg = bid; fgName = name }
      func current() -> (String, String) { (fg, fgName) }
    }
    let state = AppState()
    let script1 = """
      const launched = await iua.launchApp('com.apple.calculator', {expectForeground: 'com.apple.calculator', timeoutMs: 1200});
      try { await iua.click('加'); } catch { await iua.click('+'); }
      const homed = await iua.home({timeoutMs: 1200});
      inspect({launchedOk: launched.includes('foreground verified'), homedOk: homed.includes('com.apple.springboard')});
      """
    let res1 = try await runSingleIuaScript(
      sessionId: "test-iua-launch-home-partial",
      script: script1
    ) { name, args in
      switch name {
      case "app_launch":
        await state.setFg("com.apple.calculator", "计算器")
        return HarnessToolOutcome(output: "已启动 com.apple.calculator")
      case "screen_home":
        await state.setFg("com.apple.springboard", "SpringBoard")
        return HarnessToolOutcome(output: "已返回主屏幕")
      case "screen_ax_activate":
        if args.contains("加") {
          return HarnessToolOutcome(output: "AX target miss (-5)", isError: true)
        }
        return HarnessToolOutcome(output: "已激活「+」")
      case "screen_ax_tree":
        let (bid, appName) = await state.current()
        let snap = AXTreeSnapshot(
          source: "mock",
          count: 1,
          elapsed_ms: 15,
          visuals_on: false,
          text_tree: "[0] key \"+\"",
          elements: [],
          app_pid: 42,
          app_bundle_id: bid,
          app_name: appName
        )
        return HarnessToolOutcome(output: AXTreeFormatter.format(snapshot: snap, previousLines: nil).formatted)
      default:
        return HarnessToolOutcome(output: "ok")
      }
    }
    XCTAssertFalse(res1.isError, "Expected fallback recovery + home verification to succeed, got: \(res1.output)")
    XCTAssertTrue(res1.output.contains("\"launchedOk\": true"), "Expected launch verify in: \(res1.output)")
    XCTAssertTrue(res1.output.contains("\"homedOk\": true"), "Expected home verify in: \(res1.output)")
    XCTAssertTrue(res1.output.contains("\"status\":\"partial\""), "Expected partial status after fallback miss in: \(res1.output)")
    XCTAssertTrue(res1.output.contains("\"foreground\":\"com.apple.springboard\""), "Expected springboard foreground in summary: \(res1.output)")

    // 2. NO_PROGRESS_STALL: 2 consecutive mutating clicks with identical observed AX tree
    let stallScript = """
      await iua.getAccessibilityTree({fresh: true});
      await iua.click('无响应按钮');
      await iua.getAccessibilityTree({fresh: true});
      await iua.click('无响应按钮');
      await iua.getAccessibilityTree({fresh: true});
      inspect('stall-check-done');
      """
    let res2 = try await runSingleIuaScript(
      sessionId: "test-iua-stall-guard",
      script: stallScript
    ) { name, _ in
      switch name {
      case "screen_ax_tree":
        return HarnessToolOutcome(
          output: "ForegroundApp: com.apple.Preferences (\"设置\", pid=300)\nNative iOS Accessibility Tree (1 elements, 10ms, source=mock):\n[0] button \"无响应按钮\""
        )
      case "screen_ax_activate":
        return HarnessToolOutcome(output: "已激活")
      default:
        return HarnessToolOutcome(output: "ok")
      }
    }
    XCTAssertFalse(res2.isError, "Expected stall guard script to complete with stall annotation, got: \(res2.output)")
    XCTAssertTrue(res2.output.contains("NO_PROGRESS_STALL"), "Expected NO_PROGRESS_STALL marker in: \(res2.output)")

    // 3. Three-state launch verification: WebView unknown foreground returns FOREGROUND_UNVERIFIED
    //    instead of falsely throwing LAUNCH_VERIFY_FAILED, and does NOT leak prior turn's foreground.
    let unknownScript = """
      const res = await iua.launchApp('com.tencent.xin', {expectForeground: true, timeoutMs: 300});
      inspect({unverified: res.includes('FOREGROUND_UNVERIFIED'), pidMentioned: res.includes('pid=8153')});
      """
    let res3 = try await runSingleIuaScript(
      sessionId: "test-iua-launch-unknown-webview",
      script: unknownScript
    ) { name, _ in
      switch name {
      case "app_launch":
        return HarnessToolOutcome(output: "已启动 com.tencent.xin")
      case "screen_ax_tree":
        return HarnessToolOutcome(
          output: "ForegroundApp: unknown (pid=8153)\nNative iOS Accessibility Tree (1 elements, 10ms, source=mock):\n[0] element \"公众号文章\""
        )
      default:
        return HarnessToolOutcome(output: "ok")
      }
    }
    XCTAssertFalse(res3.isError, "Expected unknown WebView foreground to return FOREGROUND_UNVERIFIED non-fatally, got: \(res3.output)")
    XCTAssertTrue(res3.output.contains("\"unverified\": true"), "Expected FOREGROUND_UNVERIFIED in: \(res3.output)")
    XCTAssertTrue(res3.output.contains("\"pidMentioned\": true"), "Expected pid=8153 in: \(res3.output)")
    XCTAssertTrue(res3.output.contains("\"foreground\":null"), "Expected null foreground when AX is unknown, got: \(res3.output)")

    // 4. Strict bundle ID matching rejects substring spoof (`com.tencent.xin.fake` != `com.tencent.xin`)
    let spoofScript = """
      await iua.launchApp('com.tencent.xin', {expectForeground: 'com.tencent.xin', timeoutMs: 300});
      """
    let res4 = try await runSingleIuaScript(
      sessionId: "test-iua-launch-strict-bundle",
      script: spoofScript
    ) { name, _ in
      switch name {
      case "app_launch":
        return HarnessToolOutcome(output: "已启动 com.tencent.xin")
      case "screen_ax_tree":
        return HarnessToolOutcome(
          output: "ForegroundApp: com.tencent.xin.fake (\"FakeApp\", pid=900)\nNative iOS Accessibility Tree (1 elements, 10ms, source=mock):\n[0] text \"hi\""
        )
      default:
        return HarnessToolOutcome(output: "ok")
      }
    }
    XCTAssertTrue(res4.isError, "Expected substring spoof bundle ID to fail launch verification, got: \(res4.output)")
    XCTAssertTrue(res4.output.contains("LAUNCH_VERIFY_FAILED"), "Expected LAUNCH_VERIFY_FAILED in: \(res4.output)")
  }

  /// Verifies role-prefixed & annotated AX queries (`searchfield "搜索"`, `[4] button "返回" @(51,82)`,
  /// `statictext "微信" hidden`) across `iua.find`, `iua.exists`, and `iua.click`, AND verifies
  /// `iua_run_code` tool schema clearly specifies `0-1000` normalized coordinates.
  func testIuaRolePrefixedAxQueriesAndNormalizedCoordToolDescription() async throws {
    final class RequestInspector: @unchecked Sendable {
      let lock = NSLock()
      var sawCoordGuidance = false
      var sawNeverPixels = false
      func inspect(_ body: String) {
        lock.withLock {
          if body.contains("0-1000 normalized coordinates") { sawCoordGuidance = true }
          if body.contains("NEVER convert to screenshot pixels") { sawNeverPixels = true }
        }
      }
    }
    let inspector = RequestInspector()
    let script = """
      const foundSearch = await iua.find('searchfield "搜索"');
      const hasBack = await iua.exists('[4] button "返回" @(51,82)');
      const hasWechat = await iua.exists('statictext "微信" hidden');
      const clickSearch = await iua.click('searchfield "搜索"');
      const clickAnnotatedBack = await iua.click('[4] button "返回" @(51,82)');
      inspect({
        foundSearchCount: foundSearch.length,
        foundSearchFirst: foundSearch[0] ?? '',
        hasBack,
        hasWechat,
        clickSearch,
        clickAnnotatedBack,
      });
      """

    let server = try await LocalOpenAITestServer { _, body in
      inspector.inspect(body)
      if body.contains("\"tool_call_id\":\"c_ax_norm_1\"") {
        return ("text/event-stream", Self.sseText("done"))
      }
      let argsData = try! JSONSerialization.data(withJSONObject: ["code": script])
      let argsStr = String(data: argsData, encoding: .utf8)!
      return ("text/event-stream", Self.sseToolCall(id: "c_ax_norm_1", name: "iua_run_code", arguments: argsStr))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    actor Rec {
      var activateArgs: [String] = []
      var toolOutput = ""
      var toolIsError = false
      var done = false
      var waiter: CheckedContinuation<Void, Never>?
      func recordActivate(_ args: String) { activateArgs.append(args) }
      func handle(_ ev: HarnessLiveEvent) {
        switch ev {
        case .toolFinished(_, let name, let output, let isError) where name == "iua_run_code":
          toolOutput = output
          toolIsError = isError
        case .turnEnded:
          done = true
          waiter?.resume()
          waiter = nil
        default: break
        }
      }
      func waitDone() async {
        if done { return }
        await withCheckedContinuation { c in waiter = c }
      }
    }
    let rec = Rec()

    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-iua-role-ax-queries",
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: "Use iua_run_code.",
        tools: [],
        providers: [providerCfg],
        enableIUARunner: true
      ),
      toolExecutor: { _, name, args in
        switch name {
        case "screen_ax_tree":
          return HarnessToolOutcome(
            output: """
              ForegroundApp: com.tencent.xin ("微信", pid=999)
              Native iOS Accessibility Tree (4 elements, 12ms, source=native_ios_devicesapp):
              [0] button "搜索" @(880,120)
              [1] searchfield "搜索" @(500,120)
              [2] button "返回" @(51,85)
              [3] text "微信" hidden @(500,60)
              """
          )
        case "screen_ax_activate":
          await rec.recordActivate(args)
          return HarnessToolOutcome(output: "已定位并点击(\(args))")
        default:
          return HarnessToolOutcome(output: "ok")
        }
      },
      onEvent: { ev in Task { await rec.handle(ev) } }
    )
    defer { Task { await session.dispose() } }

    session.followup("搜索联系人")
    await rec.waitDone()

    let output = await rec.toolOutput
    let isError = await rec.toolIsError
    let activateArgs = await rec.activateArgs
    let (sawCoord, sawNeverPix) = inspector.lock.withLock {
      (inspector.sawCoordGuidance, inspector.sawNeverPixels)
    }

    XCTAssertTrue(sawCoord, "Expected iua_run_code description to mention 0-1000 normalized coordinates")
    XCTAssertTrue(sawNeverPix, "Expected iua_run_code description to warn NEVER convert to screenshot pixels")
    XCTAssertFalse(isError, "Expected role-prefixed AX script to succeed, got: \(output)")
    XCTAssertTrue(output.contains("\"foundSearchCount\": 1"), "Expected searchfield disambiguation to return 1 match in: \(output)")
    XCTAssertTrue(output.contains("[1] searchfield"), "Expected searchfield line in: \(output)")
    XCTAssertTrue(output.contains("\"hasBack\": true"), "Expected annotated '[4] button \"返回\" @(51,82)' to match '[2] button \"返回\" @(51,85)' in: \(output)")
    XCTAssertTrue(output.contains("\"hasWechat\": true"), "Expected 'statictext \"微信\" hidden' to match '[3] text \"微信\" hidden @(500,60)' in: \(output)")
    XCTAssertEqual(activateArgs.count, 2, "Expected 2 screen_ax_activate calls, got \(activateArgs)")
    XCTAssertTrue(activateArgs[0].contains("searchfield") && activateArgs[0].contains("搜索"), "Expected normalized searchfield query, got: \(activateArgs[0])")
    XCTAssertTrue(activateArgs[1].contains("button") && activateArgs[1].contains("返回") && !activateArgs[1].contains("@(51,82)"), "Expected cleaned button query without @(51,82), got: \(activateArgs[1])")
  }

  /// Verifies WeChat-session UX upgrades in JS runtime:
  /// 1) `iua.click({x: 823, y: 82})` delegates cleanly to `screen_tap` (NOT `screen_ax_activate`),
  ///    and honors `opts?.expect` post-action verification.
  /// 2) `iua.typeText('hello', { clear: true })` passes `clear: true` to `screen_type`.
  /// 3) `iua.getAccessibilityTree({ legacyFallback: true })` bypasses cache and passes `legacy_fallback: true`
  ///    to `screen_ax_tree`, and `AX_DEVICESAPP_UNAVAILABLE` output is never cached.
  func testIuaClickCoordTypeClearAndLegacyFallbackUnavailability() async throws {
    final class RequestInspector: @unchecked Sendable {
      let lock = NSLock()
      var sawLegacyFallbackDoc = false
      var sawTypeClearDoc = false
      func inspect(_ body: String) {
        lock.withLock {
          if body.contains("legacyFallback") && body.contains("AX_DEVICESAPP_UNAVAILABLE") {
            sawLegacyFallbackDoc = true
          }
          if body.contains("typeText") && body.contains("clear") && body.contains("getTextInputMode")
            && body.contains("standard") && body.contains("iuaKeyboard")
            && !body.contains("自动处理系统粘贴权限弹窗") {
            sawTypeClearDoc = true
          }
        }
      }
    }
    let inspector = RequestInspector()
    let script = """
      const unavailableTree = await iua.getAccessibilityTree();
      const retryTree = await iua.getAccessibilityTree();
      const cachedTree = await iua.getAccessibilityTree();
      const legacyTree = await iua.getAccessibilityTree({ legacyFallback: true });
      const tapRes = await iua.click({ x: 823, y: 82 });
      const tapVerified = await iua.click({ x: 500, y: 900 }, { expect: '发送成功', timeoutMs: 800 });
      const mode = await iua.getTextInputMode();
      if (mode !== 'iuaKeyboard') throw new Error('wrong input mode');
      const typedCleared = await iua.typeText('hello', { clear: true });
      const typedPlain = await iua.typeText('world');
      inspect({
        sawUnavailable: unavailableTree.includes('AX_DEVICESAPP_UNAVAILABLE'),
        retriedClean: retryTree.includes('CleanTreeOK'),
        cachedSame: retryTree === cachedTree,
        legacyOk: legacyTree.includes('LegacyTreeOK'),
        tapRes,
        tapVerifiedOk: tapVerified.includes('[verified]'),
        typedCleared,
        typedPlain,
      });
      """

    let server = try await LocalOpenAITestServer { _, body in
      inspector.inspect(body)
      if body.contains("\"tool_call_id\":\"c_ux_1\"") {
        return ("text/event-stream", Self.sseText("done"))
      }
      let argsData = try! JSONSerialization.data(withJSONObject: ["code": script])
      let argsStr = String(data: argsData, encoding: .utf8)!
      return ("text/event-stream", Self.sseToolCall(id: "c_ux_1", name: "iua_run_code", arguments: argsStr))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    actor Rec {
      var calls: [(String, String)] = []
      var axCount = 0
      var tapCount = 0
      var toolOutput = ""
      var toolIsError = false
      var done = false
      var waiter: CheckedContinuation<Void, Never>?

      func record(_ name: String, _ args: String) -> (ax: Int, tap: Int) {
        calls.append((name, args))
        if name == "screen_ax_tree" { axCount += 1 }
        if name == "screen_tap" { tapCount += 1 }
        return (axCount, tapCount)
      }

      func handle(_ ev: HarnessLiveEvent) {
        switch ev {
        case .toolFinished(_, let name, let output, let isError) where name == "iua_run_code":
          toolOutput = output
          toolIsError = isError
        case .turnEnded:
          done = true
          waiter?.resume()
          waiter = nil
        default: break
        }
      }

      func waitDone() async {
        if done { return }
        await withCheckedContinuation { c in waiter = c }
      }
    }
    let rec = Rec()

    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: HarnessSessionConfig(
        sessionId: "test-iua-wechat-ux",
        provider: "local_openai",
        model: "gpt-5.4",
        thinkingEnabled: false,
        reasoningEffort: "off",
        systemPrompt: "Use iua_run_code.",
        tools: [],
        providers: [providerCfg],
        enableIUARunner: true
      ),
      toolExecutor: { _, name, args in
        let counts = await rec.record(name, args)
        switch name {
        case "screen_ax_tree":
          if args.contains("\"legacy_fallback\":true") {
            return HarnessToolOutcome(
              output: "ForegroundApp: com.tencent.xin (\"WeChat\", pid=901)\nNative iOS Accessibility Tree (1 elements, 50ms, source=native_ios_axAuditDaemon):\n[0] button \"LegacyTreeOK\" @(500,500)"
            )
          }
          if counts.ax == 1 {
            return HarnessToolOutcome(
              output: "ForegroundApp: com.tencent.xin (\"WeChat\", pid=901)\nAX_DEVICESAPP_UNAVAILABLE (timeout): 高级无障碍快照（DevicesApp）暂时无法读取当前页面。"
            )
          }
          if counts.tap >= 2 {
            return HarnessToolOutcome(
              output: "ForegroundApp: com.tencent.xin (\"WeChat\", pid=901)\nNative iOS Accessibility Tree (1 elements, 12ms, source=native_ios_devicesapp):\n[0] text \"发送成功\" @(500,300)"
            )
          }
          return HarnessToolOutcome(
            output: "ForegroundApp: com.tencent.xin (\"WeChat\", pid=901)\nNative iOS Accessibility Tree (1 elements, 12ms, source=native_ios_devicesapp):\n[0] button \"CleanTreeOK\" @(823,82)"
          )
        case "screen_tap":
          return HarnessToolOutcome(output: "已点击(\(args))")
        case "screen_text_input_mode":
          return HarnessToolOutcome(output: "iuaKeyboard")
        case "screen_type":
          return HarnessToolOutcome(output: "已输入(\(args))")
        default:
          return HarnessToolOutcome(output: "ok")
        }
      },
      onEvent: { ev in Task { await rec.handle(ev) } }
    )
    defer { Task { await session.dispose() } }

    session.followup("测试微信 UX 升级")
    await rec.waitDone()

    let calls = await rec.calls
    let output = await rec.toolOutput
    let isError = await rec.toolIsError
    let (sawLegacyDoc, sawClearDoc) = inspector.lock.withLock {
      (inspector.sawLegacyFallbackDoc, inspector.sawTypeClearDoc)
    }

    XCTAssertTrue(sawLegacyDoc, "Expected iua_run_code description to document legacyFallback & AX_DEVICESAPP_UNAVAILABLE")
    XCTAssertTrue(sawClearDoc, "Expected iua_run_code description to document typeText clear option")
    XCTAssertFalse(isError, "Expected WeChat UX script to succeed, got: \(output)")

    // Verify zero screen_ax_activate calls when clicking {x, y} coordinates!
    XCTAssertFalse(calls.contains(where: { $0.0 == "screen_ax_activate" }), "Expected iua.click({x,y}) never to call screen_ax_activate, got \(calls)")

    // Verify exact screen_ax_tree sequence:
    // #1 initial (returns AX_DEVICESAPP_UNAVAILABLE -> NOT cached!)
    // #2 retry (hits host again because #1 was not cached -> returns CleanTreeOK, cached!)
    // (cachedTree reuses #2 cache -> NO host call!)
    // #3 legacyFallback: true (bypasses warm cache and passes legacy_fallback: true!)
    // #4 post-tap expect poll after second click({x: 500, y: 900}, {expect: '发送成功'})
    let axCalls = calls.filter { $0.0 == "screen_ax_tree" }
    XCTAssertEqual(axCalls.count, 4, "Expected 4 screen_ax_tree calls (no cache on unavailable, cache hit on clean, bypass on legacyFallback, expect poll), got \(axCalls)")
    XCTAssertFalse(axCalls[0].1.contains("legacy_fallback"))
    XCTAssertFalse(axCalls[1].1.contains("legacy_fallback"))
    XCTAssertTrue(axCalls[2].1.contains("\"legacy_fallback\":true"), "Expected legacy_fallback:true in call #3, got \(axCalls[2].1)")

    // Verify screen_tap received exact {x: 823, y: 82}
    let tapCalls = calls.filter { $0.0 == "screen_tap" }
    XCTAssertEqual(tapCalls.count, 2, "Expected 2 screen_tap calls, got \(tapCalls)")
    let tap1Dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(tapCalls[0].1.utf8)) as? [String: Any])
    XCTAssertEqual(tap1Dict["x"] as? Int, 823)
    XCTAssertEqual(tap1Dict["y"] as? Int, 82)

    // Verify screen_type received clear: true for first call and omitted clear for second call
    XCTAssertEqual(calls.filter { $0.0 == "screen_text_input_mode" }.count, 1)
    let typeCalls = calls.filter { $0.0 == "screen_type" }
    XCTAssertEqual(typeCalls.count, 2, "Expected 2 screen_type calls, got \(typeCalls)")
    let type1Dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(typeCalls[0].1.utf8)) as? [String: Any])
    XCTAssertEqual(type1Dict["text"] as? String, "hello")
    XCTAssertEqual(type1Dict["clear"] as? Bool, true)
    let type2Dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(typeCalls[1].1.utf8)) as? [String: Any])
    XCTAssertEqual(type2Dict["text"] as? String, "world")
    XCTAssertNil(type2Dict["clear"])

    XCTAssertTrue(output.contains("\"sawUnavailable\": true"))
    XCTAssertTrue(output.contains("\"retriedClean\": true"))
    XCTAssertTrue(output.contains("\"cachedSame\": true"))
    XCTAssertTrue(output.contains("\"legacyOk\": true"))
    XCTAssertTrue(output.contains("\"tapVerifiedOk\": true"))
  }

  /// Verifies `AXTreeFormatter.format` preserves `ForegroundApp:` metadata AND emits actionable
  /// `AX_DEVICESAPP_UNAVAILABLE` guidance when `devicesapp_error` is non-empty.
  func testAXTreeFormatterDevicesAppUnavailablePreservesForeground() {
    let unavailableSnap = AXTreeSnapshot(
      source: "native_ios_devicesapp",
      count: 0,
      elapsed_ms: 12004,
      visuals_on: false,
      text_tree: "",
      elements: [],
      app_pid: 412,
      app_bundle_id: "com.apple.springboard",
      app_name: "SpringBoard",
      devicesapp_error: "rpc timeout 12000ms"
    )
    let (formatted, nextLines) = AXTreeFormatter.format(snapshot: unavailableSnap, previousLines: nil)
    XCTAssertTrue(nextLines.isEmpty)
    XCTAssertTrue(
      formatted.contains("ForegroundApp: com.apple.springboard (\"SpringBoard\", pid=412)"),
      "Expected ForegroundApp header preserved on DevicesApp failure, got: \(formatted)"
    )
    XCTAssertTrue(
      formatted.contains("AX_DEVICESAPP_UNAVAILABLE (rpc timeout 12000ms)"),
      "Expected AX_DEVICESAPP_UNAVAILABLE with error reason, got: \(formatted)"
    )
    XCTAssertTrue(
      formatted.contains("legacyFallback: true"),
      "Expected actionable legacyFallback guidance, got: \(formatted)"
    )
    XCTAssertTrue(
      formatted.contains("getScreenshot()"),
      "Expected actionable screenshot fallback guidance, got: \(formatted)"
    )
  }

  /// End-to-end integration test against unmodified upstream `.cache/dsh.js`:
  /// sends a mid-run `steer()` while a tool is executing, verifies real `agent/inbox/spliced` +
  /// `user/message` events arrive through `HarnessRuntimeSession`, and feeds every live event
  /// into `HarnessRunCoordinator` to prove the reply renders strictly BELOW the steer bubble
  /// with zero duplicate turns and zero empty Assistant bubbles.
  func testLiveMidRunSteerEmitsInboxSplicedAndReconcilesTimelineCleanly() async throws {
    let server = try await LocalOpenAITestServer { _, body in
      if body.contains("顺便总结待办") {
        return ("text/event-stream", Self.sseText("已查完时间并同步总结了待办。"))
      }
      if !body.contains("2026-12-31 02:15") {
        return ("text/event-stream", Self.sseToolCall(id: "c_time_steer", name: "device_time", arguments: "{}"))
      }
      return ("text/event-stream", Self.sseText("当前时间 02:15"))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    final class LiveHarnessDriver: @unchecked Sendable {
      let lock = NSLock()
      var coordinator = HarnessRunCoordinator(sessionId: "steer-e2e")
      var turns: [HarnessTurn] = []
      var sawNextStepSplice = false
      var committedUserIds: [String] = []
      var idleWaiter: CheckedContinuation<Void, Never>?
      var toolStartedWaiter: CheckedContinuation<Void, Never>?
      var toolReleaseWaiter: CheckedContinuation<Void, Never>?
      var toolStarted = false
      var idleCount = 0

      func waitToolStart() async {
        await withCheckedContinuation { cont in
          let ready = lock.withLock { () -> Bool in
            if toolStarted { return true }
            toolStartedWaiter = cont
            return false
          }
          if ready { cont.resume() }
        }
      }

      func markToolStartedAndWaitRelease() async {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
          toolStarted = true
          let w = toolStartedWaiter
          toolStartedWaiter = nil
          return w
        }
        waiter?.resume()
        await withCheckedContinuation { cont in
          lock.withLock { toolReleaseWaiter = cont }
        }
      }

      func releaseTool() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
          let c = toolReleaseWaiter
          toolReleaseWaiter = nil
          return c
        }
        w?.resume()
      }

      func waitIdle(targetCount: Int) async {
        await withCheckedContinuation { cont in
          let done = lock.withLock { () -> Bool in
            if idleCount >= targetCount { return true }
            idleWaiter = cont
            return false
          }
          if done { cont.resume() }
        }
      }

      func handle(_ ev: HarnessLiveEvent) {
        var waiterToResume: CheckedContinuation<Void, Never>?
        lock.withLock {
          switch ev {
          case .inboxSpliced(let target, let start, let inserted, let removedCount, let outcome, _):
            if target == "next-step" && !inserted.isEmpty { sawNextStepSplice = true }
            coordinator.handleInboxSpliced(
              sessionId: "steer-e2e",
              target: target,
              start: start,
              inserted: inserted,
              removedCount: removedCount,
              outcome: outcome
            )
          case .userMessageCommitted(let id, let text, let sourceKind, let seq):
            if sourceKind == "user" { committedUserIds.append(id) }
            coordinator.handleUserMessageCommitted(
              sessionId: "steer-e2e",
              messageId: id,
              text: text,
              sourceKind: sourceKind,
              seq: seq,
              turns: &turns
            )
          case .turnStarted:
            coordinator.handleTurnStarted(sessionId: "steer-e2e", thinkingEnabled: false)
          case .stepStarted(_, let step):
            coordinator.handleStepStarted(
              sessionId: "steer-e2e", step: step, thinkingEnabled: false, turns: &turns)
          case .textDelta(let d):
            _ = coordinator.handleTextDelta(
              sessionId: "steer-e2e", delta: d, reasoningElapsedMs: nil, turns: &turns)
          case .toolCallDeclared(let id, let name, let args):
            _ = coordinator.handleToolDeclared(
              sessionId: "steer-e2e",
              call: HarnessToolCall(id: id, name: name, argumentsJSON: args, status: .running),
              reasoningElapsedMs: nil,
              turns: &turns
            )
          case .turnEnded(_, let kind, let endSeq, let err):
            coordinator.handleTurnEnded(
              sessionId: "steer-e2e",
              kind: kind,
              endSeq: endSeq,
              errorMessage: err,
              reasoningElapsedMs: nil,
              turns: &turns
            )
          case .statusChanged(let running):
            _ = coordinator.handleStatusChanged(
              sessionId: "steer-e2e",
              running: running,
              thinkingEnabled: false,
              turns: &turns
            )
            if !running {
              idleCount += 1
              waiterToResume = idleWaiter
              idleWaiter = nil
            }
          default:
            break
          }
        }
        waiterToResume?.resume()
      }
    }

    let driver = LiveHarnessDriver()
    let config = HarnessSessionConfig(
      sessionId: "steer-e2e",
      provider: "local_openai",
      model: "gpt-5.4",
      thinkingEnabled: false,
      systemPrompt: "测试助手",
      tools: defaultTools,
      providers: [providerCfg]
    )
    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: config,
      toolExecutor: { _, name, _ in
        if name == "device_time" {
          await driver.markToolStartedAndWaitRelease()
          return HarnessToolOutcome(output: "2026-12-31 02:15")
        }
        return HarnessToolOutcome(output: "ok")
      },
      onEvent: { ev in driver.handle(ev) }
    )
    defer { Task { await session.dispose() } }

    let submitRes = driver.lock.withLock {
      driver.coordinator.submitMessage(
        text: "查一下现在几点",
        displayText: "查一下现在几点",
        imageCount: 0,
        hasKey: true,
        runtimeReady: true,
        thinkingEnabled: false,
        turns: &driver.turns
      )
    }
    XCTAssertTrue(submitRes.accepted)
    session.followup("查一下现在几点")

    await driver.waitToolStart()

    // Submit mid-run steer while `device_time` tool is still executing!
    let steerRes = driver.lock.withLock {
      driver.coordinator.submitMessage(
        text: "顺便总结待办",
        displayText: "顺便总结待办",
        imageCount: 0,
        hasKey: true,
        runtimeReady: true,
        thinkingEnabled: false,
        turns: &driver.turns
      )
    }
    XCTAssertTrue(steerRes.accepted)
    session.steer("顺便总结待办")

    // Give JS queue a brief tick to record the steer splice before finishing tool.
    try await Task.sleep(for: .milliseconds(80))
    driver.releaseTool()

    await driver.waitIdle(targetCount: 1)

    let snapshot = driver.lock.withLock {
      (driver.turns, driver.sawNextStepSplice, driver.committedUserIds, driver.coordinator.pendingMessages, driver.coordinator.phase)
    }
    XCTAssertTrue(snapshot.1, "Expected real upstream agent/inbox/spliced for next-step")
    XCTAssertEqual(snapshot.2.count, 2, "Expected 2 committed user messages (initial + steer)")
    XCTAssertTrue(snapshot.3.isEmpty, "Pending queue should be empty after commit")
    XCTAssertEqual(snapshot.4, .idle)

    // Verify chronological ordering: User1 -> Assistant1(tool) -> User2(isSteer) -> Assistant2(reply)!
    XCTAssertEqual(snapshot.0.map(\.role), [.user, .assistant, .user, .assistant], "Got turns: \(snapshot.0)")
    XCTAssertEqual(snapshot.0[0].text, "查一下现在几点")
    XCTAssertFalse(snapshot.0[0].isSteer)
    XCTAssertEqual(snapshot.0[1].status, .completed)
    XCTAssertEqual(snapshot.0[1].toolCalls.first?.name, "device_time")
    XCTAssertEqual(snapshot.0[2].text, "顺便总结待办")
    XCTAssertTrue(snapshot.0[2].isSteer)
    XCTAssertEqual(snapshot.0[3].status, .completed)
    XCTAssertEqual(snapshot.0[3].text, "已查完时间并同步总结了待办。")
  }

  /// End-to-end integration test against unmodified upstream `.cache/dsh.js`:
  /// queues a mid-run steer, cancels the turn before the tool finishes, verifies upstream emits
  /// `agent/inbox/spliced(outcome: "canceled")`, coordinator recovers the uncommitted steer to draft,
  /// and a subsequent fresh turn completes cleanly.
  func testLiveCancelWithPendingSteerEmitsCanceledSpliceAndRecovers() async throws {
    let server = try await LocalOpenAITestServer { _, body in
      if body.contains("恢复后的新问题") {
        return ("text/event-stream", Self.sseText("恢复成功！"))
      }
      return ("text/event-stream", Self.sseToolCall(id: "c_slow", name: "device_time", arguments: "{}"))
    }
    defer { server.stop() }

    let (engine, dir) = try await loadEngine()
    defer { try? FileManager.default.removeItem(at: dir) }

    let providerCfg = HarnessProviderConfig(
      id: "local_openai",
      name: "Local OpenAI",
      baseURL: "http://127.0.0.1:\(server.port)/v1",
      apiProtocol: .openaiChat,
      apiKey: "sk-test",
      models: ["gpt-5.4"],
      selectedModel: "gpt-5.4"
    )

    final class CancelDriver: @unchecked Sendable {
      let lock = NSLock()
      var coordinator = HarnessRunCoordinator(sessionId: "cancel-e2e")
      var turns: [HarnessTurn] = []
      var sawCanceledSplice = false
      var restoredDrafts: [String] = []
      var toolStarted = false
      var toolStartWaiter: CheckedContinuation<Void, Never>?
      var idleCount = 0
      var idleWaiter: CheckedContinuation<Void, Never>?
      var targetIdle = 0

      func waitToolStart() async {
        await withCheckedContinuation { cont in
          let ready = lock.withLock { () -> Bool in
            if toolStarted { return true }
            toolStartWaiter = cont
            return false
          }
          if ready { cont.resume() }
        }
      }

      func markToolStarted() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
          toolStarted = true
          let c = toolStartWaiter
          toolStartWaiter = nil
          return c
        }
        w?.resume()
      }

      func waitIdle(_ count: Int) async {
        await withCheckedContinuation { cont in
          let done = lock.withLock { () -> Bool in
            if idleCount >= count { return true }
            targetIdle = count
            idleWaiter = cont
            return false
          }
          if done { cont.resume() }
        }
      }

      func handle(_ ev: HarnessLiveEvent) {
        var toResume: CheckedContinuation<Void, Never>?
        lock.withLock {
          switch ev {
          case .inboxSpliced(let target, let start, let inserted, let removedCount, let outcome, _):
            if outcome == "canceled" && removedCount > 0 { sawCanceledSplice = true }
            coordinator.handleInboxSpliced(
              sessionId: "cancel-e2e",
              target: target,
              start: start,
              inserted: inserted,
              removedCount: removedCount,
              outcome: outcome
            )
          case .userMessageCommitted(let id, let text, let sourceKind, let seq):
            coordinator.handleUserMessageCommitted(
              sessionId: "cancel-e2e",
              messageId: id,
              text: text,
              sourceKind: sourceKind,
              seq: seq,
              turns: &turns
            )
          case .textDelta(let d):
            _ = coordinator.handleTextDelta(
              sessionId: "cancel-e2e", delta: d, reasoningElapsedMs: nil, turns: &turns)
          case .toolCallDeclared(let id, let name, let args):
            _ = coordinator.handleToolDeclared(
              sessionId: "cancel-e2e",
              call: HarnessToolCall(id: id, name: name, argumentsJSON: args, status: .running),
              reasoningElapsedMs: nil,
              turns: &turns
            )
          case .turnEnded(_, let kind, let endSeq, let err):
            coordinator.handleTurnEnded(
              sessionId: "cancel-e2e",
              kind: kind,
              endSeq: endSeq,
              errorMessage: err,
              reasoningElapsedMs: nil,
              turns: &turns
            )
          case .statusChanged(let running):
            let actions = coordinator.handleStatusChanged(
              sessionId: "cancel-e2e",
              running: running,
              thinkingEnabled: false,
              turns: &turns
            )
            for a in actions {
              if case .restoreDraft(_, let text, _) = a { restoredDrafts.append(text) }
            }
            if !running {
              idleCount += 1
              if idleCount >= targetIdle, let w = idleWaiter {
                toResume = w
                idleWaiter = nil
              }
            }
          default:
            break
          }
        }
        toResume?.resume()
      }
    }

    let driver = CancelDriver()
    let config = HarnessSessionConfig(
      sessionId: "cancel-e2e",
      provider: "local_openai",
      model: "gpt-5.4",
      thinkingEnabled: false,
      systemPrompt: "测试助手",
      tools: defaultTools,
      providers: [providerCfg]
    )
    let session = try await HarnessRuntimeSession(
      engine: engine,
      config: config,
      toolExecutor: { _, _, _ in
        driver.markToolStarted()
        // Sleep until cancelled by `session.cancel()`
        try? await Task.sleep(for: .seconds(5))
        return HarnessToolOutcome(output: "cancelled", isError: true)
      },
      onEvent: { ev in driver.handle(ev) }
    )
    defer { Task { await session.dispose() } }

    _ = driver.lock.withLock {
      driver.coordinator.submitMessage(
        text: "会被取消的任务",
        displayText: "会被取消的任务",
        imageCount: 0,
        hasKey: true,
        runtimeReady: true,
        thinkingEnabled: false,
        turns: &driver.turns
      )
    }
    session.followup("会被取消的任务")
    await driver.waitToolStart()

    // Queue a steer then cancel before tool completes.
    _ = driver.lock.withLock {
      driver.coordinator.submitMessage(
        text: "未发出的插话",
        displayText: "未发出的插话",
        imageCount: 0,
        hasKey: true,
        runtimeReady: true,
        thinkingEnabled: false,
        turns: &driver.turns
      )
    }
    session.steer("未发出的插话")
    try await Task.sleep(for: .milliseconds(80))

    let cancelActions = driver.lock.withLock { driver.coordinator.requestCancel() }
    XCTAssertEqual(cancelActions, [.cancelUpstreamRun(startWatchdog: true)])
    session.cancel()

    await driver.waitIdle(1)

    let afterCancel = driver.lock.withLock {
      (driver.sawCanceledSplice, driver.restoredDrafts, driver.coordinator.phase, driver.turns.last?.status)
    }
    XCTAssertTrue(afterCancel.0, "Expected upstream agent/inbox/spliced(outcome: canceled)")
    XCTAssertEqual(afterCancel.1, ["未发出的插话"])
    XCTAssertEqual(afterCancel.2, .idle)
    XCTAssertEqual(afterCancel.3, .aborted)

    // Now send a fresh turn and verify complete recovery!
    let turn2 = driver.lock.withLock {
      driver.coordinator.submitMessage(
        text: "恢复后的新问题",
        displayText: "恢复后的新问题",
        imageCount: 0,
        hasKey: true,
        runtimeReady: true,
        thinkingEnabled: false,
        turns: &driver.turns
      )
    }
    XCTAssertTrue(turn2.accepted)
    session.followup("恢复后的新问题")
    await driver.waitIdle(2)

    let finalTurns = driver.lock.withLock { driver.turns }
    XCTAssertEqual(finalTurns.last?.role, .assistant)
    XCTAssertEqual(finalTurns.last?.status, .completed)
    XCTAssertEqual(finalTurns.last?.text, "恢复成功！")
  }

  func testHarnessStoreDeleteAndPermissionPresetPersistence() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iua-store-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = try HarnessStore(dir.appendingPathComponent("sessions.sqlite"))
    let s1 = HarnessSessionRecord(id: "s-1", title: "会话一", permissionPreset: "auto")
    let s2 = HarnessSessionRecord(id: "s-2", title: "会话二", permissionPreset: "danger-full-access")
    try await store.save(s1)
    try await store.save(s2)

    let loaded1 = try await store.load(id: "s-1")
    XCTAssertEqual(loaded1?.permissionPreset, "auto")
    let initialList = try await store.list()
    XCTAssertEqual(initialList.count, 2)

    try await store.delete(id: "s-1")
    let afterDeleteOne = try await store.list()
    XCTAssertEqual(afterDeleteOne.map(\.id), ["s-2"])

    try await store.deleteAll()
    let afterDeleteAll = try await store.list()
    XCTAssertTrue(afterDeleteAll.isEmpty)
  }

  func testHarnessStorePinRenamePreservesTimestampAndFullHistorySearch() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iua-store-pin-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = try HarnessStore(dir.appendingPathComponent("sessions.sqlite"))
    let tOld = Date(timeIntervalSince1970: 1_700_000_000)
    let tMid = Date(timeIntervalSince1970: 1_700_100_000)
    let tNew = Date(timeIntervalSince1970: 1_700_200_000)

    let pinnedOld = HarnessSessionRecord(
      id: "old-pin",
      title: "很早的置顶对话",
      createdAt: tOld,
      updatedAt: tOld,
      isPinned: true,
      turns: [HarnessTurn(role: .user, text: "帮我查旧项目代号 alpha-omega")]
    )
    let unpinnedOld = HarnessSessionRecord(
      id: "old-plain",
      title: "很早的普通对话",
      createdAt: tOld,
      updatedAt: tOld,
      turns: [HarnessTurn(role: .user, text: "包含隐藏关键词 nebula-99")]
    )
    let mid = HarnessSessionRecord(id: "mid", title: "中期对话", createdAt: tMid, updatedAt: tMid)
    let latest = HarnessSessionRecord(id: "new", title: "最新对话", createdAt: tNew, updatedAt: tNew)

    try await store.save(pinnedOld)
    try await store.save(unpinnedOld)
    try await store.save(mid)
    try await store.save(latest)

    // Pinned session must survive even when `list(limit: 2)` truncates older unpinned sessions!
    let page = try await store.list(limit: 2)
    XCTAssertEqual(page.map(\.id), ["old-pin", "new", "mid"])
    let total = try await store.count()
    XCTAssertEqual(total, 4)

    // Rename & setPinned must NOT modify updatedAt, and rename must lock titleLockedByUser.
    try await store.rename(id: "old-pin", title: "用户手动重命名")
    try await store.setPinned(id: "mid", isPinned: true)
    let renamed = try await store.load(id: "old-pin")
    XCTAssertEqual(renamed?.title, "用户手动重命名")
    XCTAssertEqual(renamed?.titleLockedByUser, true)
    XCTAssertEqual(renamed?.updatedAt.timeIntervalSince1970 ?? 0, tOld.timeIntervalSince1970, accuracy: 0.001)

    let midPinned = try await store.load(id: "mid")
    XCTAssertEqual(midPinned?.isPinned, true)
    XCTAssertEqual(midPinned?.updatedAt.timeIntervalSince1970 ?? 0, tMid.timeIntervalSince1970, accuracy: 0.001)

    // Full-history search must find `old-plain` even though `list(limit: 2)` excluded it!
    let searchHits = try await store.search(query: "nebula-99")
    XCTAssertEqual(searchHits.map(\.id), ["old-plain"])
  }
}
