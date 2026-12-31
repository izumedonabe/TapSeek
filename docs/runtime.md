# DSH 移植范围

## 下载的内容

本项目以 [官方 DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness/tree/a27af8b2726eccfcbdbffc1c79b5100248bb81bc) 为输入，在构建机生成单个 iOS 专用 JS 文件。没有直接把桌面 npm 包交给 iPhone。当前文件为 1,461,702 字节。安装器限制为 5 MiB，不接受重定向。App 固定版本与摘要。新包需要新的 App 校验值。用户不能在界面中自行放宽校验。

上游文件列表见 [inputs.txt](../Harness/inputs.txt)。上游的 agent-loop 调用模型、解析工具调用、分发工具并生成下一轮请求。tools/batch 将结果写回 Session。Swift 只负责执行允许的宿主操作。屏蔽桌面 shell、文件工具、插件安装和 MCP。完整桌面能力不包含在本版运行包内。

## 适配边界

- Node 参考环境和 iOS 构建均在构建时写入上游包版本，避免运行时读取 package.json。保留上游模型请求和工具调度代码。
- iOS 版按当前 JavaScriptCore 上下文的 Object 与 Array 构造器身份核对普通对象，修复 V8 和 JavaScriptCore 原生函数文本格式不同导致的误拒绝。
- [host.ts](../Harness/host.ts) 只为单个独立 JSContext 提供作用域栈。它不能替代完整 Node AsyncLocalStorage。每个活动会话独占独立 JSContext，工具串行执行（`maxParallelToolCalls: 1`）。禁止凭栈内身份授权。跨任务并发、插件、子 Agent 均未验证。
- [env.js](../Harness/env.js) 实现当前路径需要的取消、复制、回调、随机字节、`Promise.withResolvers` 和资源释放接口。仅支持当前用例。setImmediate 使用微任务，调度时序与 Node 可能有差异。
- 测试模型使用上游 MockAdapter。Node 与 Swift 各自提供工具。Swift 对测试日历做筛选，验证模型传入的提醒时间，写入内存并读回。取消在第一个工具内触发。比对内容包括 commit、动作、模型下一轮收到的工具结果、事件顺序和结束原因。
- 完整移动端 Harness 桥接（`globalThis.dshHarness` + [HarnessEngine.swift](../Sources/DSHBridge/HarnessEngine.swift)）：直接驱动上游 `AgentLoop`、`Session`、`SystemPrompt`、`ToolRuntime` 与 `buildForkSeed`，通过 `MobileHarnessAdapter` 将多轮消息（含 `reasoning_content`、`tool_calls`、工具结果与动态工作区上下文）交由 Swift 执行流式 SSE 请求（DeepSeek 官方及兼容接口，支持 `deepseek-reasoner` / `deepseek-chat` / `deepseek-flash` 与深度思考开关）或本地离线多步演示通道。支持流式思考与正文输出、多步工具编排（`calendar_list`、`reminders_create`、`device_time`、`workspace_plan`、`task_history`）、中途补充（`steer`）、停止取消（`cancel`）、动态切换模型（`model.select`）、任意轮次会话分支（`buildForkSeed`）及完整事件日志导出与查看。密钥始终留在 Swift 钥匙串，不进入 JavaScript。
- 保留原单次问答入口 `globalThis.ask`（`MobileTextAdapter`）与 `globalThis.runProbe` 以维持既有单测与上游 `reference.jsonl` 逐字节一致。
- SQLite 双账本持久化：[Core.swift](../Sources/AgentCore/Core.swift) 中的 `Journal` 维护提醒写入幂等账本；[HarnessStore.swift](../Sources/AgentCore/HarnessStore.swift) 持久化多会话历史、对话轮次、工具轨迹、执行计划与原始 DSH 事件日志（`rawEventsJSON`），重启或切换会话时通过 `ctx.sessionData.create(..., { seed })` 恢复完整 DSH 上下文。
