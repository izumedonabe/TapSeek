import AgentCore
import Foundation
@preconcurrency import JavaScriptCore

public struct HarnessToolSpec: Sendable {
  public let name: String
  public let description: String
  public let parameters: [String: AnySendable]

  public init(name: String, description: String, parameters: [String: AnySendable] = [:]) {
    self.name = name
    self.description = description
    self.parameters = parameters
  }

  func toDictionary() -> [String: Any] {
    [
      "name": name,
      "description": description,
      "parameters": parameters.mapValues { $0.rawValue },
    ]
  }
}

public struct AnySendable: @unchecked Sendable {
  public let rawValue: Any
  public init(_ rawValue: Any) { self.rawValue = rawValue }
}

public struct HarnessSessionConfig: Sendable {
  public let sessionId: String
  public let provider: String
  public let model: String
  public let thinkingEnabled: Bool
  public let reasoningEffort: String
  public let systemPrompt: String
  public let workspaceContext: String
  public let tools: [HarnessToolSpec]
  public let seedEventsJSON: String?
  public let inheritedEventCount: Int
  public let isSeeded: Bool
  public let permissionPreset: String?
  public let disabledPlugins: [String]
  public let workspaceRoot: String?
  public let sessionStorageRoot: String?
  public let skills: [[String: String]]
  public let providers: [HarnessProviderConfig]
  public let enableIUARunner: Bool

  public init(
    sessionId: String,
    provider: String,
    model: String,
    thinkingEnabled: Bool,
    reasoningEffort: String? = nil,
    systemPrompt: String,
    workspaceContext: String = "",
    tools: [HarnessToolSpec] = [],
    seedEventsJSON: String? = nil,
    inheritedEventCount: Int = 0,
    isSeeded: Bool = false,
    permissionPreset: String? = nil,
    disabledPlugins: [String] = [],
    workspaceRoot: String? = nil,
    sessionStorageRoot: String? = nil,
    skills: [[String: String]] = [],
    providers: [HarnessProviderConfig] = [],
    enableIUARunner: Bool = false
  ) {
    self.sessionId = sessionId
    self.provider = provider
    self.model = model
    let resolvedEffort = reasoningEffort ?? (thinkingEnabled ? "high" : "off")
    self.reasoningEffort = resolvedEffort
    self.thinkingEnabled = resolvedEffort != "off" && resolvedEffort != "none"
    self.systemPrompt = systemPrompt
    self.workspaceContext = workspaceContext
    self.tools = tools
    self.seedEventsJSON = seedEventsJSON
    self.inheritedEventCount = inheritedEventCount
    self.isSeeded = isSeeded
    self.permissionPreset = permissionPreset
    self.disabledPlugins = disabledPlugins
    self.workspaceRoot = workspaceRoot
    self.sessionStorageRoot = sessionStorageRoot
    self.skills = skills
    self.providers = providers
    self.enableIUARunner = enableIUARunner
  }
}

public struct HarnessCommandDescriptor: Codable, Sendable, Equatable, Identifiable {
  public let name: String
  public let description: String
  public let inputHint: String?
  public var id: String { name }

  public init(name: String, description: String, inputHint: String? = nil) {
    self.name = name
    self.description = description
    self.inputHint = inputHint
  }
}

public struct HarnessPluginDescriptor: Codable, Sendable, Equatable, Identifiable {
  public let id: String
  public let packageName: String
  public let category: String
  public let title: String
  public let description: String
  public var enabled: Bool

  public init(
    id: String, packageName: String, category: String,
    title: String, description: String, enabled: Bool
  ) {
    self.id = id
    self.packageName = packageName
    self.category = category
    self.title = title
    self.description = description
    self.enabled = enabled
  }
}

public struct HarnessPermissionOption: Sendable, Equatable, Identifiable {
  public let id: String
  public let name: String
  public let description: String

  public init(id: String, name: String, description: String) {
    self.id = id
    self.name = name
    self.description = description
  }
}

public struct HarnessPlanModeState: Sendable, Equatable {
  public let active: Bool
  public let pending: Bool

  public init(active: Bool = false, pending: Bool = false) {
    self.active = active
    self.pending = pending
  }
}

public struct HarnessGoalState: Sendable, Equatable {
  public let id: String
  public let objective: String
  public let phase: String
  public let roundsStarted: Int
  public let maxGoalRounds: Int

  public init(id: String, objective: String, phase: String, roundsStarted: Int, maxGoalRounds: Int) {
    self.id = id
    self.objective = objective
    self.phase = phase
    self.roundsStarted = roundsStarted
    self.maxGoalRounds = maxGoalRounds
  }
}

public struct HarnessContextPressure: Sendable, Equatable {
  public let usedTokens: Int
  public let maxTokens: Int

  public var ratio: Double {
    guard maxTokens > 0 else { return 0 }
    return min(1.0, Double(usedTokens) / Double(maxTokens))
  }

  public init(usedTokens: Int, maxTokens: Int) {
    self.usedTokens = usedTokens
    self.maxTokens = maxTokens
  }
}

public struct HarnessProjectionsSnapshot: Sendable, Equatable {
  public var todos: [HarnessPlanItem]
  public var planMode: HarnessPlanModeState
  public var goal: HarnessGoalState?
  public var permissionCurrent: String
  public var permissionOptions: [HarnessPermissionOption]
  public var contextPressure: HarnessContextPressure?
  public var commands: [HarnessCommandDescriptor]

  public init(
    todos: [HarnessPlanItem] = [],
    planMode: HarnessPlanModeState = HarnessPlanModeState(),
    goal: HarnessGoalState? = nil,
    permissionCurrent: String = "workspace-write",
    permissionOptions: [HarnessPermissionOption] = [],
    contextPressure: HarnessContextPressure? = nil,
    commands: [HarnessCommandDescriptor] = []
  ) {
    self.todos = todos
    self.planMode = planMode
    self.goal = goal
    self.permissionCurrent = permissionCurrent
    self.permissionOptions = permissionOptions
    self.contextPressure = contextPressure
    self.commands = commands
  }
}

public struct HarnessApprovalPrompt: Sendable, Equatable, Identifiable {
  public let id: String
  public let toolName: String
  public let callId: String
  public let reason: String
  public let displayReason: String

  public init(id: String, toolName: String, callId: String, reason: String, displayReason: String) {
    self.id = id
    self.toolName = toolName
    self.callId = callId
    self.reason = reason
    self.displayReason = displayReason
  }
}

public struct HarnessQuestionOption: Sendable, Equatable, Identifiable {
  public let label: String
  public let description: String?
  public var id: String { label }

  public init(label: String, description: String? = nil) {
    self.label = label
    self.description = description
  }
}

public struct HarnessQuestionItem: Sendable, Equatable, Identifiable {
  public let id: String
  public let question: String
  public let header: String?
  public let multiSelect: Bool
  public let detail: String?
  public let intentKind: String?
  public let approveLabel: String?
  public let options: [HarnessQuestionOption]

  public var isPlanReview: Bool { intentKind == "plan-review" }

  public init(
    id: String, question: String, header: String? = nil, multiSelect: Bool = false,
    detail: String? = nil, intentKind: String? = nil, approveLabel: String? = nil,
    options: [HarnessQuestionOption] = []
  ) {
    self.id = id
    self.question = question
    self.header = header
    self.multiSelect = multiSelect
    self.detail = detail
    self.intentKind = intentKind
    self.approveLabel = approveLabel
    self.options = options
  }
}

public struct HarnessUserQuestionPrompt: Sendable, Equatable, Identifiable {
  public let id: String
  public let questions: [HarnessQuestionItem]

  public var isPlanReview: Bool {
    questions.count == 1 && questions[0].isPlanReview
  }

  public init(id: String, questions: [HarnessQuestionItem]) {
    self.id = id
    self.questions = questions
  }
}

public struct HarnessCommandOutcome: Sendable, Equatable {
  public let kind: String // "success" | "error" | "unmatched"
  public let text: String

  public init(kind: String, text: String) {
    self.kind = kind
    self.text = text
  }
}

public struct HarnessForkSeed: Sendable {
  public let seedEventsJSON: String
  public let inheritedEventCount: Int

  public init(seedEventsJSON: String, inheritedEventCount: Int) {
    self.seedEventsJSON = seedEventsJSON
    self.inheritedEventCount = inheritedEventCount
  }
}

public enum HarnessLiveEvent: Sendable {
  case ready(sessionId: String, commit: String, eventCount: Int)
  case statusChanged(running: Bool)
  case inboxSpliced(
    target: String, start: Int, inserted: [HarnessInboxEntry], removedCount: Int, outcome: String?, seq: Int)
  case userMessageCommitted(id: String, text: String, sourceKind: String, seq: Int)
  case turnStarted(turn: Int)
  case stepStarted(turn: Int, step: Int)
  case reasoningDelta(String)
  case textDelta(String)
  case toolCallDeclared(id: String, name: String, argumentsJSON: String)
  case toolExecuting(toolRunId: String, name: String, argumentsJSON: String)
  case toolFinished(toolCallId: String, name: String, output: String, isError: Bool)
  case usage(HarnessTokenUsage)
  case turnEnded(turn: Int, kind: String, endSeq: Int, errorMessage: String?)
  case projectionsUpdated(HarnessProjectionsSnapshot)
  case pluginsUpdated([HarnessPluginDescriptor])
  case approvalRequested(HarnessApprovalPrompt)
  case userQuestionRequested(HarnessUserQuestionPrompt)
  case sessionTitleUpdated(String)
  case error(String)
}

public struct HarnessToolOutcome: Sendable {
  public let output: String
  public let isError: Bool
  public let images: [HarnessAttachedImage]

  public init(output: String, isError: Bool = false, images: [HarnessAttachedImage] = []) {
    self.output = output
    self.isError = isError
    self.images = images
  }
}

public typealias HarnessToolExecutor =
  @Sendable (_ toolRunId: String, _ name: String, _ argumentsJSON: String) async -> HarnessToolOutcome

// MARK: - Live DSH AgentLoop Session Host

public final class HarnessRuntimeSession: @unchecked Sendable {
  private let queue = DispatchQueue(label: "iua.dsh.harness.js", qos: .userInitiated)
  private var js: JSContext?
  private let toolExecutor: HarnessToolExecutor
  private let onEvent: @Sendable (HarnessLiveEvent) -> Void
  private var fetchBridge: NativeFetchBridge?
  private var activeToolTasks: [String: Task<Void, Never>] = [:]
  private var activeTimers: [Int: DispatchSourceTimer] = [:]
  private var callIdToToolName: [String: String] = [:]
  private let lock = NSLock()
  private var isDisposed = false

  public init(
    engine: Engine,
    config: HarnessSessionConfig,
    toolExecutor: @escaping HarnessToolExecutor,
    onEvent: @escaping @Sendable (HarnessLiveEvent) -> Void
  ) async throws {
    self.toolExecutor = toolExecutor
    self.onEvent = onEvent
    try await start(engine: engine, config: config)
  }

  private func start(engine: Engine, config: HarnessSessionConfig) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      queue.async { [weak self] in
        guard let self else {
          cont.resume(throwing: ChatError.bridge)
          return
        }
        do {
          let ctx = try makeContext()
          var bootException: String?
          ctx.exceptionHandler = { [weak self] _, ex in
            let msg = ex?.toString() ?? "JS 异常"
            bootException = msg
            self?.onEvent(.error(msg))
          }

          let emitBlock: @convention(block) (String) -> Void = { [weak self] json in
            self?.handleRawHostEvent(json)
          }
          let startToolBlock: @convention(block) (String, String, String) -> Void = {
            [weak self] runId, name, argsJSON in
            self?.handleStartTool(runId: runId, name: name, argumentsJSON: argsJSON)
          }
          let abortToolBlock: @convention(block) (String) -> Void = { [weak self] runId in
            self?.handleAbortTool(runId)
          }

          let setTimerBlock: @convention(block) (Int, Double, Bool) -> Void = {
            [weak self] id, delayMs, repeats in
            self?.scheduleTimer(id: id, delayMs: delayMs, repeats: repeats)
          }
          let clearTimerBlock: @convention(block) (Int) -> Void = { [weak self] id in
            self?.cancelTimer(id: id)
          }

          let bridge = NativeFetchBridge(
            callbacks: .init(
              onHead: { [weak self] id, status, finalURL, headersJSON, redirected in
                self?.queue.async { [weak self] in
                  guard let self, !self.isDisposed, let js = self.js else { return }
                  js.setObject(id, forKeyedSubscript: "__fhId" as NSString)
                  js.setObject(status, forKeyedSubscript: "__fhSt" as NSString)
                  js.setObject(finalURL, forKeyedSubscript: "__fhUrl" as NSString)
                  js.setObject(headersJSON, forKeyedSubscript: "__fhHdr" as NSString)
                  js.setObject(redirected, forKeyedSubscript: "__fhRedir" as NSString)
                  js.evaluateScript("globalThis.__dshFetchHead(__fhId, __fhSt, __fhUrl, __fhHdr, __fhRedir)")
                }
              },
              onChunk: { [weak self] id, b64 in
                self?.queue.async { [weak self] in
                  guard let self, !self.isDisposed, let js = self.js else { return }
                  js.setObject(id, forKeyedSubscript: "__fcId" as NSString)
                  js.setObject(b64, forKeyedSubscript: "__fcB64" as NSString)
                  js.evaluateScript("globalThis.__dshFetchChunk(__fcId, __fcB64)")
                }
              },
              onEnd: { [weak self] id, errMsg in
                self?.queue.async { [weak self] in
                  guard let self, !self.isDisposed, let js = self.js else { return }
                  js.setObject(id, forKeyedSubscript: "__feId" as NSString)
                  js.setObject(errMsg ?? "", forKeyedSubscript: "__feErr" as NSString)
                  js.evaluateScript("globalThis.__dshFetchEnd(__feId, __feErr || undefined)")
                }
              }
            )
          )
          self.fetchBridge = bridge

          let fetchStartBlock: @convention(block) (String, String) -> Void = { [weak bridge] id, reqJSON in
            bridge?.start(id: id, requestJSON: reqJSON)
          }
          let fetchAbortBlock: @convention(block) (String) -> Void = { [weak bridge] id in
            bridge?.abort(id: id)
          }
          let sha256Block: @convention(block) (String) -> String = { b64 in
            NativeFetchBridge.sha256Hex(base64Input: b64)
          }
          let allowedFsRoots = [config.workspaceRoot, config.sessionStorageRoot]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
          let fsOpBlock: @convention(block) (String, String) -> String = { op, payloadJSON in
            Self.handleHostFsOp(op: op, payloadJSON: payloadJSON, allowedRoots: allowedFsRoots)
          }

          ctx.setObject(emitBlock, forKeyedSubscript: "hostHarnessEvent" as NSString)
          ctx.setObject(startToolBlock, forKeyedSubscript: "hostHarnessStartTool" as NSString)
          ctx.setObject(abortToolBlock, forKeyedSubscript: "hostHarnessAbortTool" as NSString)
          ctx.setObject(setTimerBlock, forKeyedSubscript: "hostSetTimer" as NSString)
          ctx.setObject(clearTimerBlock, forKeyedSubscript: "hostClearTimer" as NSString)
          ctx.setObject(fetchStartBlock, forKeyedSubscript: "hostFetchStart" as NSString)
          ctx.setObject(fetchAbortBlock, forKeyedSubscript: "hostFetchAbort" as NSString)
          ctx.setObject(sha256Block, forKeyedSubscript: "hostSha256Hex" as NSString)
          ctx.setObject(fsOpBlock, forKeyedSubscript: "hostFsOp" as NSString)

          ctx.evaluateScript(engine.script)
          if let bootException {
            cont.resume(throwing: NSError(domain: "DSHBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: bootException]))
            return
          }

          var cfg: [String: Any] = [
            "sessionId": config.sessionId,
            "provider": config.provider,
            "model": config.model,
            "systemPrompt": config.systemPrompt,
            "workspaceContext": config.workspaceContext,
            "tools": config.tools.map { $0.toDictionary() },
            "disabledPlugins": config.disabledPlugins,
            "skills": config.skills,
            "enableIUARunner": config.enableIUARunner,
          ]
          if !config.providers.isEmpty,
            let pData = try? JSONEncoder().encode(config.providers),
            let pArr = try? JSONSerialization.jsonObject(with: pData)
          {
            cfg["providers"] = pArr
          }
          if let root = config.workspaceRoot, !root.isEmpty {
            cfg["workspaceRoot"] = root
          }
          if let storageRoot = config.sessionStorageRoot, !storageRoot.isEmpty {
            cfg["sessionStorageRoot"] = storageRoot
          }
          if let preset = config.permissionPreset, !preset.isEmpty {
            cfg["permissionPreset"] = preset
          }
          cfg["reasoningEffort"] = config.reasoningEffort
          if let seedStr = config.seedEventsJSON,
            let seedData = seedStr.data(using: .utf8),
            let seedArr = try? JSONSerialization.jsonObject(with: seedData) as? [Any],
            !seedArr.isEmpty
          {
            cfg["seedEvents"] = seedArr
            cfg["inheritedEventCount"] = config.inheritedEventCount
            cfg["isSeeded"] = config.isSeeded
          }

          let cfgData = try JSONSerialization.data(withJSONObject: cfg)
          let cfgString = String(data: cfgData, encoding: .utf8) ?? "{}"

          var resumed = false
          let finishBoot: @convention(block) (String, String) -> Void = { _, err in
            guard !resumed else { return }
            resumed = true
            if !err.isEmpty {
              cont.resume(throwing: NSError(domain: "DSHBridge", code: 2, userInfo: [NSLocalizedDescriptionKey: err]))
            } else {
              cont.resume()
            }
          }
          ctx.setObject(cfgString, forKeyedSubscript: "__bootConfig" as NSString)
          ctx.setObject(finishBoot, forKeyedSubscript: "__finishBoot" as NSString)
          ctx.evaluateScript(
            """
            dshHarness.create(__bootConfig)
              .then(r => __finishBoot(String(r || ''), ''), e => __finishBoot('', String(e && e.message || e)))
            """)
          self.js = ctx
        } catch {
          cont.resume(throwing: error)
        }
      }
    }
  }

  public func followup(_ text: String, images: [HarnessAttachedImage] = []) {
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      js.setObject(text, forKeyedSubscript: "__inText" as NSString)
      if !images.isEmpty,
        let data = try? JSONEncoder().encode(images),
        let str = String(data: data, encoding: .utf8)
      {
        js.setObject(str, forKeyedSubscript: "__inImgs" as NSString)
        js.evaluateScript("dshHarness.followup(__inText, __inImgs)")
      } else {
        js.evaluateScript("dshHarness.followup(__inText)")
      }
    }
  }

  public func configureProviders(_ providers: [HarnessProviderConfig]) {
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js,
        let data = try? JSONEncoder().encode(providers),
        let str = String(data: data, encoding: .utf8)
      else { return }
      js.setObject(str, forKeyedSubscript: "__provJson" as NSString)
      js.evaluateScript("dshHarness.configureProviders(__provJson)")
    }
  }

  /// Discovers available models using unmodified upstream `@deepseek-ai/dsh-llm-deepseek` / `@deepseek-ai/dsh-llm-pi-ai` over `globalThis.fetch`.
  public func discoverModels(
    apiProtocol: LLMAPIProtocol,
    baseURL: String,
    apiKey: String
  ) async throws -> [RemoteModelInfo] {
    try await withCheckedThrowingContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js else {
          cont.resume(throwing: ChatError.bridge)
          return
        }
        let payload: [String: Any] = [
          "apiProtocol": apiProtocol.rawValue,
          "baseURL": baseURL,
          "apiKey": apiKey,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
          let reqStr = String(data: data, encoding: .utf8)
        else {
          cont.resume(throwing: ChatError.invalid)
          return
        }
        var resumed = false
        let done: @convention(block) (String, String) -> Void = { resStr, errStr in
          guard !resumed else { return }
          resumed = true
          if !errStr.isEmpty {
            cont.resume(
              throwing: NSError(
                domain: "DSHModelDiscovery", code: 1,
                userInfo: [NSLocalizedDescriptionKey: errStr]))
            return
          }
          if let d = resStr.data(using: .utf8),
            let decoded = try? JSONDecoder().decode([RemoteModelInfo].self, from: d)
          {
            let sorted = decoded.sorted {
              $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending
            }
            cont.resume(returning: sorted)
          } else {
            cont.resume(returning: [])
          }
        }
        js.setObject(reqStr, forKeyedSubscript: "__dmReq" as NSString)
        js.setObject(done, forKeyedSubscript: "__dmDone" as NSString)
        js.evaluateScript(
          "dshHarness.discoverModels(__dmReq).then(r => __dmDone(String(r || '[]'), ''), e => __dmDone('', String(e && e.message || e)))"
        )
      }
    }
  }

  public func steer(_ text: String) {
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      js.setObject(text, forKeyedSubscript: "__inText" as NSString)
      js.evaluateScript("dshHarness.steer(__inText)")
    }
  }

  public func cancel() {
    lock.lock()
    let toolTasks = activeToolTasks.values
    lock.unlock()
    for t in toolTasks { t.cancel() }
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      js.evaluateScript("dshHarness.cancel()")
    }
  }

  public func selectModel(provider: String, model: String, thinkingEnabled: Bool) {
    selectModel(provider: provider, model: model, reasoningEffort: thinkingEnabled ? "high" : "off")
  }

  public func selectModel(provider: String, model: String, reasoningEffort: String) {
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      js.setObject(provider, forKeyedSubscript: "__mProv" as NSString)
      js.setObject(model, forKeyedSubscript: "__mModel" as NSString)
      js.setObject(reasoningEffort, forKeyedSubscript: "__mEffort" as NSString)
      js.evaluateScript("dshHarness.selectModel(__mProv, __mModel, __mEffort || undefined)")
    }
  }

  public func setWorkspaceContext(_ text: String) {
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      js.setObject(text, forKeyedSubscript: "__wsCtx" as NSString)
      js.evaluateScript("dshHarness.setWorkspaceContext(__wsCtx)")
    }
  }

  public func listCommands() async -> [HarnessCommandDescriptor] {
    await withCheckedContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js,
          let raw = js.evaluateScript("dshHarness.listCommands()")?.toString(),
          let data = raw.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
          cont.resume(returning: [])
          return
        }
        cont.resume(returning: Self.parseCommands(arr))
      }
    }
  }

  public func runCommand(_ line: String) async -> HarnessCommandOutcome {
    await withCheckedContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js else {
          cont.resume(returning: HarnessCommandOutcome(kind: "error", text: "会话未就绪"))
          return
        }
        var done = false
        let finish: @convention(block) (String) -> Void = { raw in
          guard !done else { return }
          done = true
          if let data = raw.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let kind = obj["kind"] as? String
          {
            cont.resume(returning: HarnessCommandOutcome(kind: kind, text: (obj["text"] as? String) ?? ""))
          } else {
            cont.resume(returning: HarnessCommandOutcome(kind: "error", text: raw))
          }
        }
        js.setObject(line, forKeyedSubscript: "__cmdLine" as NSString)
        js.setObject(finish, forKeyedSubscript: "__cmdFinish" as NSString)
        js.evaluateScript(
          """
          dshHarness.runCommand(__cmdLine)
            .then(r => __cmdFinish(String(r || '{}')), e => __cmdFinish(JSON.stringify({kind:'error',text:String(e && e.message || e)})))
          """)
      }
    }
  }

  public func setPermissionPreset(_ presetName: String) async -> Bool {
    await withCheckedContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js else {
          cont.resume(returning: false)
          return
        }
        js.setObject(presetName, forKeyedSubscript: "__permPreset" as NSString)
        guard let raw = js.evaluateScript("dshHarness.setPermissionPreset(__permPreset)")?.toString(),
          let data = raw.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let ok = obj["ok"] as? Bool
        else {
          cont.resume(returning: false)
          return
        }
        cont.resume(returning: ok)
      }
    }
  }

  public func listPlugins() async -> [HarnessPluginDescriptor] {
    await withCheckedContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js,
          let raw = js.evaluateScript("dshHarness.listPlugins()")?.toString(),
          let data = raw.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
          cont.resume(returning: [])
          return
        }
        cont.resume(returning: Self.parsePlugins(arr))
      }
    }
  }

  public func setPluginEnabled(id: String, enabled: Bool) async -> [HarnessPluginDescriptor] {
    await withCheckedContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js else {
          cont.resume(returning: [])
          return
        }
        var done = false
        let finish: @convention(block) (String) -> Void = { raw in
          guard !done else { return }
          done = true
          if let data = raw.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let arr = obj["plugins"] as? [[String: Any]]
          {
            cont.resume(returning: Self.parsePlugins(arr))
          } else {
            cont.resume(returning: [])
          }
        }
        js.setObject(id, forKeyedSubscript: "__plugId" as NSString)
        js.setObject(enabled, forKeyedSubscript: "__plugEn" as NSString)
        js.setObject(finish, forKeyedSubscript: "__plugFinish" as NSString)
        js.evaluateScript(
          """
          dshHarness.setPluginEnabled(__plugId, __plugEn)
            .then(r => __plugFinish(String(r || '{}')), _ => __plugFinish('{}'))
          """)
      }
    }
  }

  public func resolveApproval(id: String, outcome: String) {
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      js.setObject(id, forKeyedSubscript: "__apId" as NSString)
      js.setObject(outcome, forKeyedSubscript: "__apOut" as NSString)
      js.evaluateScript("dshHarness.resolveApproval(__apId, __apOut)")
    }
  }

  public func resolveQuestion(id: String, answersJSON: String, cancelled: Bool = false) {
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      js.setObject(id, forKeyedSubscript: "__qId" as NSString)
      js.setObject(answersJSON, forKeyedSubscript: "__qAns" as NSString)
      js.setObject(cancelled, forKeyedSubscript: "__qCancel" as NSString)
      js.evaluateScript("dshHarness.resolveQuestion(__qId, __qAns, __qCancel)")
    }
  }

  public func projections() async -> HarnessProjectionsSnapshot {
    await withCheckedContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js,
          let raw = js.evaluateScript("dshHarness.projections()")?.toString(),
          let data = raw.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
          cont.resume(returning: HarnessProjectionsSnapshot())
          return
        }
        cont.resume(returning: Self.parseProjections(obj))
      }
    }
  }

  public func snapshotEventsJSON() async -> String {
    await withCheckedContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js,
          let snap = js.evaluateScript("dshHarness.snapshot()")?.toString(),
          let data = snap.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let events = obj["events"],
          let evData = try? JSONSerialization.data(withJSONObject: events),
          let evStr = String(data: evData, encoding: .utf8)
        else {
          cont.resume(returning: "[]")
          return
        }
        cont.resume(returning: evStr)
      }
    }
  }

  public func forkSeed(boundarySeq: Int? = nil) async -> HarnessForkSeed {
    await withCheckedContinuation { cont in
      queue.async { [weak self] in
        guard let self, !self.isDisposed, let js = self.js else {
          cont.resume(returning: HarnessForkSeed(seedEventsJSON: "[]", inheritedEventCount: 0))
          return
        }
        let arg = boundarySeq.map(String.init) ?? "undefined"
        guard let raw = js.evaluateScript("dshHarness.forkSeed(\(arg))")?.toString(),
          let data = raw.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let seed = obj["seedEvents"],
          let seedData = try? JSONSerialization.data(withJSONObject: seed),
          let seedJSON = String(data: seedData, encoding: .utf8)
        else {
          cont.resume(returning: HarnessForkSeed(seedEventsJSON: "[]", inheritedEventCount: 0))
          return
        }
        let count = obj["inheritedEventCount"] as? Int ?? 0
        cont.resume(returning: HarnessForkSeed(seedEventsJSON: seedJSON, inheritedEventCount: count))
      }
    }
  }

  public func dispose() async {
    cancel()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      queue.async { [weak self] in
        guard let self else { cont.resume(); return }
        self.isDisposed = true
        self.fetchBridge?.invalidate()
        self.fetchBridge = nil
        for (_, t) in self.activeTimers { t.cancel() }
        self.activeTimers.removeAll()
        self.js?.evaluateScript("dshHarness.dispose()")
        self.js = nil
        cont.resume()
      }
    }
  }

  private func scheduleTimer(id: Int, delayMs: Double, repeats: Bool) {
    guard !isDisposed else { return }
    activeTimers[id]?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    let ms = max(1, Int(delayMs.rounded()))
    if repeats {
      timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms))
    } else {
      timer.schedule(deadline: .now() + .milliseconds(ms))
    }
    timer.setEventHandler { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      if !repeats {
        self.activeTimers.removeValue(forKey: id)?.cancel()
      }
      js.evaluateScript("globalThis.__dshFireTimer && globalThis.__dshFireTimer(\(id))")
    }
    activeTimers[id] = timer
    timer.resume()
  }

  private func cancelTimer(id: Int) {
    activeTimers.removeValue(forKey: id)?.cancel()
  }

  /// Sandboxed FileManager platform seam backing `node:fs` / `node:fs/promises` and native DSH `SessionPersistence`.
  private static func handleHostFsOp(op: String, payloadJSON: String, allowedRoots: [String]) -> String {
    func encode(_ dict: [String: Any]) -> String {
      guard let d = try? JSONSerialization.data(withJSONObject: dict),
        let s = String(data: d, encoding: .utf8)
      else { return "{}" }
      return s
    }
    guard !allowedRoots.isEmpty,
      let data = payloadJSON.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return encode(["error": "Invalid fs payload", "code": "EINVAL"]) }

    let rootURLs = allowedRoots.map { URL(fileURLWithPath: $0).standardizedFileURL }
    func checkPath(_ raw: String?) -> URL? {
      guard let raw, !raw.isEmpty else { return nil }
      let u = URL(fileURLWithPath: raw).standardizedFileURL
      for rootURL in rootURLs {
        if u.path == rootURL.path || u.path.hasPrefix(rootURL.path + "/") {
          return u
        }
      }
      return nil
    }

    let fm = FileManager.default
    switch op {
    case "stat":
      guard let url = checkPath(obj["path"] as? String) else { return encode(["exists": false]) }
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return encode(["exists": false]) }
      let attrs = try? fm.attributesOfItem(atPath: url.path)
      let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
      let mtime = ((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000
      return encode(["exists": true, "isDirectory": isDir.boolValue, "size": size, "mtimeMs": mtime])

    case "mkdir":
      guard let url = checkPath(obj["path"] as? String) else {
        return encode(["error": "Path outside sandbox", "code": "EACCES"])
      }
      let recursive = (obj["recursive"] as? Bool) ?? true
      do {
        try fm.createDirectory(at: url, withIntermediateDirectories: recursive)
        return encode(["ok": true])
      } catch {
        return encode(["error": error.localizedDescription, "code": "EIO"])
      }

    case "read":
      guard let url = checkPath(obj["path"] as? String) else {
        return encode(["error": "ENOENT", "code": "ENOENT"])
      }
      do {
        let bytes = try Data(contentsOf: url)
        return encode(["base64": bytes.base64EncodedString()])
      } catch {
        return encode(["error": error.localizedDescription, "code": "ENOENT"])
      }

    case "write":
      guard let url = checkPath(obj["path"] as? String),
        let b64 = obj["base64"] as? String,
        let bytes = Data(base64Encoded: b64)
      else {
        return encode(["error": "Invalid write request", "code": "EINVAL"])
      }
      do {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url, options: .atomic)
        return encode(["ok": true, "size": bytes.count])
      } catch {
        return encode(["error": error.localizedDescription, "code": "EIO"])
      }

    case "append":
      guard let url = checkPath(obj["path"] as? String),
        let b64 = obj["base64"] as? String,
        let bytes = Data(base64Encoded: b64)
      else {
        return encode(["error": "Invalid append request", "code": "EINVAL"])
      }
      do {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
          try bytes.write(to: url, options: .atomic)
          return encode(["ok": true, "size": bytes.count])
        }
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: bytes)
        try fh.synchronize()
        let endOffset = (try? fh.offset()) ?? 0
        return encode(["ok": true, "size": Int(endOffset)])
      } catch {
        return encode(["error": error.localizedDescription, "code": "EIO"])
      }

    case "truncate":
      guard let url = checkPath(obj["path"] as? String),
        let size = obj["size"] as? Int, size >= 0
      else {
        return encode(["error": "Invalid truncate request", "code": "EINVAL"])
      }
      do {
        guard fm.fileExists(atPath: url.path) else {
          return encode(["error": "ENOENT", "code": "ENOENT"])
        }
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.truncate(atOffset: UInt64(size))
        try fh.synchronize()
        return encode(["ok": true, "size": size])
      } catch {
        return encode(["error": error.localizedDescription, "code": "EIO"])
      }

    case "readdir":
      guard let url = checkPath(obj["path"] as? String) else {
        return encode(["entries": []])
      }
      let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
      let entries: [[String: Any]] = items.map { item in
        let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        return ["name": item.lastPathComponent, "isDirectory": isDir]
      }
      return encode(["entries": entries])

    case "rename":
      guard let src = checkPath(obj["src"] as? String), let dst = checkPath(obj["dst"] as? String) else {
        return encode(["error": "Path outside workspace", "code": "EACCES"])
      }
      do {
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        try fm.moveItem(at: src, to: dst)
        return encode(["ok": true])
      } catch {
        return encode(["error": error.localizedDescription, "code": "EIO"])
      }

    case "rm":
      guard let url = checkPath(obj["path"] as? String) else {
        return encode(["error": "Path outside workspace", "code": "EACCES"])
      }
      if !fm.fileExists(atPath: url.path) {
        return (obj["force"] as? Bool) == true ? encode(["ok": true]) : encode(["error": "ENOENT", "code": "ENOENT"])
      }
      do {
        try fm.removeItem(at: url)
        return encode(["ok": true])
      } catch {
        return encode(["error": error.localizedDescription, "code": "EIO"])
      }

    default:
      return encode(["error": "Unsupported fs op: \(op)", "code": "ENOSYS"])
    }
  }

  // MARK: - Internal Bridges

  private func handleStartTool(runId: String, name: String, argumentsJSON: String) {
    onEvent(.toolExecuting(toolRunId: runId, name: name, argumentsJSON: argumentsJSON))
    let executor = self.toolExecutor
    let task = Task { [weak self] in
      let outcome = await executor(runId, name, argumentsJSON)
      self?.resolveTool(runId: runId, output: outcome.output, isError: outcome.isError, images: outcome.images)
      self?.lock.withLock {
        _ = self?.activeToolTasks.removeValue(forKey: runId)
      }
    }
    lock.lock()
    activeToolTasks[runId] = task
    lock.unlock()
  }

  private func handleAbortTool(_ runId: String) {
    lock.lock()
    let task = activeToolTasks.removeValue(forKey: runId)
    lock.unlock()
    task?.cancel()
  }

  private func resolveTool(
    runId: String,
    output: String,
    isError: Bool,
    images: [HarnessAttachedImage] = []
  ) {
    queue.async { [weak self] in
      guard let self, !self.isDisposed, let js = self.js else { return }
      js.setObject(runId, forKeyedSubscript: "__tId" as NSString)
      js.setObject(output, forKeyedSubscript: "__tOut" as NSString)
      js.setObject(isError, forKeyedSubscript: "__tErr" as NSString)
      if !images.isEmpty,
        let data = try? JSONEncoder().encode(images),
        let str = String(data: data, encoding: .utf8)
      {
        js.setObject(str, forKeyedSubscript: "__tImgs" as NSString)
        js.evaluateScript("dshHarness.resolveTool(__tId, __tOut, __tErr, __tImgs)")
      } else {
        js.evaluateScript("dshHarness.resolveTool(__tId, __tOut, __tErr)")
      }
    }
  }

  private func handleRawHostEvent(_ json: String) {
    guard let data = json.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let type = obj["type"] as? String
    else { return }

    switch type {
    case "ready":
      onEvent(
        .ready(
          sessionId: obj["sessionId"] as? String ?? "",
          commit: obj["commit"] as? String ?? "",
          eventCount: obj["eventCount"] as? Int ?? 0))
      if let projObj = obj["projections"] as? [String: Any] {
        onEvent(.projectionsUpdated(Self.parseProjections(projObj)))
      }
      if let plugArr = obj["plugins"] as? [[String: Any]] {
        onEvent(.pluginsUpdated(Self.parsePlugins(plugArr)))
      }
    case "session_title":
      if let title = obj["title"] as? String, !title.isEmpty {
        onEvent(.sessionTitleUpdated(title))
      }
    case "projections":
      if let projObj = obj["projections"] as? [String: Any] {
        onEvent(.projectionsUpdated(Self.parseProjections(projObj)))
      }
    case "plugins_changed":
      if let plugArr = obj["plugins"] as? [[String: Any]] {
        onEvent(.pluginsUpdated(Self.parsePlugins(plugArr)))
      }
    case "approval_request":
      let prompt = HarnessApprovalPrompt(
        id: obj["id"] as? String ?? "",
        toolName: obj["toolName"] as? String ?? "",
        callId: obj["callId"] as? String ?? "",
        reason: obj["reason"] as? String ?? "",
        displayReason: obj["displayReason"] as? String ?? (obj["reason"] as? String ?? "")
      )
      onEvent(.approvalRequested(prompt))
    case "user_question":
      let qid = obj["id"] as? String ?? ""
      let rawQs = obj["questions"] as? [[String: Any]] ?? []
      let items: [HarnessQuestionItem] = rawQs.map { q in
        let rawOpts = q["options"] as? [[String: Any]] ?? []
        let opts = rawOpts.compactMap { o -> HarnessQuestionOption? in
          guard let lbl = o["label"] as? String else { return nil }
          return HarnessQuestionOption(label: lbl, description: o["description"] as? String)
        }
        let intent = q["intent"] as? [String: Any]
        return HarnessQuestionItem(
          id: q["id"] as? String ?? UUID().uuidString,
          question: q["question"] as? String ?? "",
          header: q["header"] as? String,
          multiSelect: (q["multiSelect"] as? Bool) ?? false,
          detail: q["detail"] as? String,
          intentKind: intent?["kind"] as? String,
          approveLabel: intent?["approve"] as? String,
          options: opts
        )
      }
      onEvent(.userQuestionRequested(HarnessUserQuestionPrompt(id: qid, questions: items)))
    case "status":
      let running = (obj["status"] as? String) == "running"
      onEvent(.statusChanged(running: running))
    case "error":
      let msg = obj["message"] as? String ?? "Agent 执行出错"
      onEvent(.error(msg))
    case "stream":
      guard let frame = obj["frame"] as? [String: Any],
        (frame["type"] as? String) == "chunk",
        let chunk = frame["chunk"] as? [String: Any],
        let chunkType = chunk["type"] as? String
      else { return }
      switch chunkType {
      case "reasoning-delta":
        if let text = chunk["text"] as? String, !text.isEmpty {
          onEvent(.reasoningDelta(text))
        }
      case "text-delta":
        if let text = chunk["text"] as? String, !text.isEmpty {
          onEvent(.textDelta(text))
        }
      case "block-end":
        if let block = chunk["block"] as? [String: Any],
          (block["type"] as? String) == "tool-call",
          let id = block["id"] as? String,
          let name = block["name"] as? String
        {
          let args = block["arguments"] as? String ?? "{}"
          callIdToToolName[id] = name
          onEvent(.toolCallDeclared(id: id, name: name, argumentsJSON: args))
        }
      case "usage":
        if let u = chunk["usage"] as? [String: Any] {
          onEvent(
            .usage(
              HarnessTokenUsage(
                inputTokens: u["inputTokens"] as? Int ?? 0,
                outputTokens: u["outputTokens"] as? Int ?? 0,
                totalTokens: u["totalTokens"] as? Int,
                cacheReadTokens: u["cacheReadTokens"] as? Int,
                reasoningTokens: u["reasoningTokens"] as? Int)))
        }
      default:
        break
      }
    case "session_event":
      guard let ev = obj["event"] as? [String: Any],
        let evType = ev["type"] as? String,
        let evData = ev["data"] as? [String: Any]
      else { return }
      let seq = ev["seq"] as? Int ?? 0
      switch evType {
      case "agent/inbox/spliced":
        let target = evData["target"] as? String ?? "next-turn"
        let start = evData["start"] as? Int ?? 0
        let removedCount = evData["removedCount"] as? Int ?? 0
        let outcome = evData["outcome"] as? String
        let rawInserted = evData["inserted"] as? [[String: Any]] ?? []
        let inserted: [HarnessInboxEntry] = rawInserted.compactMap { msg in
          guard let id = msg["id"] as? String, !id.isEmpty else { return nil }
          let sourceKind = (msg["source"] as? [String: Any])?["kind"] as? String ?? ""
          let text = Self.extractMessageText(from: msg["content"] as? [[String: Any]])
          return HarnessInboxEntry(id: id, text: text, sourceKind: sourceKind)
        }
        onEvent(
          .inboxSpliced(
            target: target,
            start: start,
            inserted: inserted,
            removedCount: removedCount,
            outcome: outcome,
            seq: seq
          ))
      case "user/message":
        let msgId = evData["id"] as? String ?? ""
        let sourceKind = (evData["source"] as? [String: Any])?["kind"] as? String ?? ""
        let text = Self.extractMessageText(from: evData["content"] as? [[String: Any]])
        onEvent(.userMessageCommitted(id: msgId, text: text, sourceKind: sourceKind, seq: seq))
      case "turn/start":
        onEvent(.turnStarted(turn: evData["turn"] as? Int ?? 1))
      case "step/start":
        onEvent(.stepStarted(turn: evData["turn"] as? Int ?? 1, step: evData["step"] as? Int ?? 1))
      case "tool/result":
        if let msg = evData["message"] as? [String: Any] {
          let callId = msg["toolCallId"] as? String ?? ""
          let toolName =
            (msg["toolName"] as? String)
            ?? (evData["toolName"] as? String)
            ?? callIdToToolName[callId]
            ?? ""
          let isError = msg["isError"] as? Bool ?? false
          let content = (msg["content"] as? [[String: Any]] ?? [])
            .compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
          onEvent(.toolFinished(toolCallId: callId, name: toolName, output: content, isError: isError))
        }
      case "turn/end":
        let turn = evData["turn"] as? Int ?? 1
        let reason = evData["reason"] as? [String: Any]
        let kind = reason?["kind"] as? String ?? "completed"
        let errMsg = (reason?["error"] as? [String: Any])?["message"] as? String
        onEvent(.turnEnded(turn: turn, kind: kind, endSeq: seq, errorMessage: errMsg))
      default:
        break
      }
    default:
      break
    }
  }

  private static func extractMessageText(from blocks: [[String: Any]]?) -> String {
    guard let blocks else { return "" }
    return blocks
      .compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
      .joined(separator: "\n")
  }

  private static func parseCommands(_ arr: [[String: Any]]) -> [HarnessCommandDescriptor] {
    arr.compactMap { c in
      guard let name = c["name"] as? String else { return nil }
      let desc = c["description"] as? String ?? ""
      let hint = (c["input"] as? [String: Any])?["hint"] as? String
      return HarnessCommandDescriptor(name: name, description: desc, inputHint: hint)
    }
  }

  private static func parsePlugins(_ arr: [[String: Any]]) -> [HarnessPluginDescriptor] {
    arr.compactMap { p in
      guard let id = p["id"] as? String else { return nil }
      return HarnessPluginDescriptor(
        id: id,
        packageName: p["packageName"] as? String ?? id,
        category: p["category"] as? String ?? "core",
        title: p["title"] as? String ?? id,
        description: p["description"] as? String ?? "",
        enabled: (p["enabled"] as? Bool) ?? false
      )
    }
  }

  private static func parseProjections(_ obj: [String: Any]) -> HarnessProjectionsSnapshot {
    var snap = HarnessProjectionsSnapshot()
    if let rawTodos = obj["todos"] as? [[String: Any]] {
      snap.todos = rawTodos.compactMap { t in
        guard let content = t["content"] as? String else { return nil }
        let stRaw = t["status"] as? String ?? "pending"
        let status: HarnessPlanItem.Status =
          switch stRaw {
          case "completed", "done": .done
          case "in_progress", "inProgress": .inProgress
          default: .pending
          }
        return HarnessPlanItem(title: content, status: status)
      }
    }
    if let planObj = obj["plan"] as? [String: Any] {
      snap.planMode = HarnessPlanModeState(
        active: (planObj["active"] as? Bool) ?? false,
        pending: (planObj["pending"] as? Bool) ?? false
      )
    }
    if let goalWrap = obj["goal"] as? [String: Any],
      let g = goalWrap["goal"] as? [String: Any],
      let gid = g["id"] as? String,
      let objective = g["objective"] as? String
    {
      snap.goal = HarnessGoalState(
        id: gid,
        objective: objective,
        phase: (g["phase"] as? String) ?? "active",
        roundsStarted: (goalWrap["roundsStarted"] as? Int) ?? 0,
        maxGoalRounds: (g["maxGoalRounds"] as? Int) ?? 10
      )
    }
    if let current = obj["permissionCurrent"] as? String, !current.isEmpty {
      snap.permissionCurrent = current
    } else if let permObj = obj["permissions"] as? [String: Any],
      let cur = permObj["currentValue"] as? String
    {
      snap.permissionCurrent = cur
    }
    if let cat = obj["permissionCatalog"] as? [String: Any],
      let opts = cat["options"] as? [[String: Any]]
    {
      snap.permissionOptions = opts.compactMap { o in
        guard let id = (o["id"] as? String) ?? (o["value"] as? String) ?? (o["name"] as? String) else {
          return nil
        }
        let label = (o["label"] as? String) ?? (o["name"] as? String) ?? id
        let desc = (o["description"] as? String) ?? ""
        return HarnessPermissionOption(id: id, name: label, description: desc)
      }
    }
    if let cp = obj["contextPressure"] as? [String: Any],
      let used = (cp["promptTokens"] as? Int) ?? (cp["usedTokens"] as? Int),
      let maxT = (cp["contextWindow"] as? Int) ?? (cp["maxTokens"] as? Int),
      maxT > 0
    {
      snap.contextPressure = HarnessContextPressure(usedTokens: used, maxTokens: maxT)
    }
    if let cmds = obj["commands"] as? [[String: Any]] {
      snap.commands = parseCommands(cmds)
    }
    return snap
  }
}
