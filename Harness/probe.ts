import { Context } from '@deepseek-ai/cordis'
import AgentLoop from '@deepseek-ai/dsh-agent-loop'
import AgentRegistry from '@deepseek-ai/dsh-agent'
import LlmRuntime, {createUserMessage} from '@deepseek-ai/dsh-llm'
import SessionStore from '@deepseek-ai/dsh-session-store'
import PersistedSessionDataService from '@deepseek-ai/dsh-session-data-persisted'
import SessionProjectionRegistry from '@deepseek-ai/dsh-session-projection'
import SystemPrompt from '@deepseek-ai/dsh-system-prompt'
import ToolRuntime from '@deepseek-ai/dsh-tools'
import * as NativeToolRegistry from '@deepseek-ai/dsh-tool-registry-native'
import {defineContentToolFixture} from '@deepseek-ai/dsh-tool-testkit'
import {MockAdapter,toolCallResponse,textResponse} from 'upstream-mock'

// Fixed responses replace only the model. The real DSH agent owns dispatch and history.
async function run(scenario:string) {
  const ctx = new Context()
  const adapter = new MockAdapter([
    toolCallResponse('c1','calendar_list',{}),
    toolCallResponse('c2','reminders_create',{time:'08:30'}),
    textResponse(scenario === 'denied' ? 'draft' : 'verified')
  ])
  for (const plugin of [LlmRuntime,SessionStore,PersistedSessionDataService,SessionProjectionRegistry])
    await ctx.plugin(plugin)
  await ctx.plugin(SystemPrompt,{personaPrefix:''})
  for(const plugin of [ToolRuntime, NativeToolRegistry, AgentRegistry]) await ctx.plugin(plugin)
  await ctx.plugin(AgentLoop,{maxParallelToolCalls:1})
  ctx.llm.registerAdapter(['mock'],adapter)
  const actions:string[]=[]
  for(const name of ['calendar_list','reminders_create']) {
    ctx.tools.register(defineContentToolFixture({
      name, description:name, parameters:name==='calendar_list'?{}:{time:{type:'string',required:true}},
      async execute(args) {
        actions.push(name)
        const result = globalThis.hostTool(name,JSON.stringify(args))
        if (scenario==='cancel' && name==='calendar_list') agent.cancel({kind:'user'})
        if (!result) throw Error('Denied')
        return [{type:'text',text:result}]
      }
    }))
  }
  const handle = await ctx.agents.create({sessionId:'probe',agentOptions:{provider:'mock',model:'mock'}})
  const agent=handle.agent
  const idle = new Promise<void>(resolve=>{
    const stop=ctx.on('agent/status',({agent:a,status})=>{
      if(a===agent && status==='idle'){stop();resolve()}
    })
  })
  agent.followup(createUserMessage({content:[{type:'text',text:'明天第一节课前半小时提醒我查机票'}],source:{kind:'user'}}))
  await idle
  const events=agent.session.snapshotEvents()
  const feedback = adapter.requests.slice(1).map(r=>{
    const m=r.messages.filter(m=>m.role==='tool').at(-1)
    return [m?.toolCallId,m?.isError?'error':m?.content[0]?.text]
  })
  const end=events.filter(e=>e.type==='turn/end').at(-1)?.data.reason
  const result={commit:UPSTREAM,scenario,actions,feedback,end,events:events.map(e=>e.type)}
  await handle.dispose()
  return result
}
globalThis.runProbe=run

import {LlmAdapter} from '@deepseek-ai/dsh-llm'

// The only external message allowed for this mode is the user's current question.
// The native client holds the credential, endpoint and transport.
class MobileTextAdapter extends LlmAdapter {
  async resolveModel(provider:string,model:string) {return {provider,id:model,name:model}}
  async *stream(request) {
    const user=request.messages.filter(m=>m.role==='user').at(-1)
    const text=await new Promise<string>(resolve=>{
      globalThis.pendingQuestion=user?.content.filter(b=>b.type==='text').map(b=>b.text).join('')
      globalThis.finishText=resolve
    })
    yield {type:'block-start',index:0,blockType:'text'}
    yield {type:'text-delta',index:0,text}
    yield {type:'block-end',index:0,block:{type:'text',text}}
    yield {type:'finish',reason:{kind:'stop'}}
  }
}

globalThis.ask = async function(question:string) {
  const ctx=new Context()
  for (const plugin of [LlmRuntime,SessionStore,PersistedSessionDataService,SessionProjectionRegistry])
    await ctx.plugin(plugin)
  await ctx.plugin(SystemPrompt,{personaPrefix:''})
  for(const plugin of [ToolRuntime,NativeToolRegistry,AgentRegistry]) await ctx.plugin(plugin)
  await ctx.plugin(AgentLoop,{maxParallelToolCalls:1})
  ctx.llm.registerAdapter(['deepseek'],new MobileTextAdapter())
  const handle=await ctx.agents.create({sessionId:'mobile',agentOptions:{provider:'deepseek',model:'deepseek-flash'}})
  const agent=handle.agent
  try {
    const idle = new Promise<void>(resolve=>{
      const stop=ctx.on('agent/status',({agent:a,status})=>{
        if(a===agent && status==='idle'){stop();resolve()}
      })
    })
    agent.followup(createUserMessage({content:[{type:'text',text:question}],source:{kind:'user'}}))
    await idle
    const events=agent.session.snapshotEvents()
    const end=events.filter(e=>e.type==='turn/end').at(-1)
    if(end?.data.reason.kind!=='completed')throw Error('DSH turn failed')
    return events.filter(e=>e.type==='assistant/message').at(-1)?.data.message.content
      .filter(b=>b.type==='text').map(b=>b.text).join('')
  } finally {await handle.dispose()}
}

import {buildForkSeed, SessionId, SessionLogOffset, SessionSeq} from '@deepseek-ai/dsh-session'
import type {SessionEvent, SessionHeader} from '@deepseek-ai/dsh-session'
import {
  SessionPersistence,
  SessionPersistenceRevision,
  SessionAlreadyExistsError,
  SessionAlreadyOwnedError,
  SessionHandleClosedError,
  SessionPersistenceCorruptionError,
  SessionPersistenceNotFoundError,
  SessionReadOnlyError,
  assertContiguous,
  assertStoredId,
  assertVersion,
  checkForkSource,
  materializeAppendBatch,
  materializeCreateHeader,
  validateStoredEvents,
  type SessionAccess,
  type SessionDeletionReservation,
  type SessionHandle,
  type SessionHandleAppendOptions,
  type SessionHandleFlushOptions,
  type SessionHandleReadOptions,
  type SessionHandleReadResult,
  type SessionPersistenceCapabilities,
  type SessionPersistenceCreateOptions,
  type SessionPersistenceListOptions,
  type SessionPersistenceOpenOptions,
  type SessionPersistenceReserveDeletionOptions,
  type SessionPersistenceSnapshot,
  type SessionPersistenceStatOptions,
} from '@deepseek-ai/dsh-session-persistence'
import {defineTool} from '@deepseek-ai/dsh-tools'

// ── Real Unmodified Upstream DeepSeek Harness Cordis Plugins (1:1 Alignment) ──
import CommandRuntime from '@deepseek-ai/dsh-commands'
import ApprovalService from '@deepseek-ai/dsh-user-approval'
import PermissionPresetService from '@deepseek-ai/dsh-permission-presets'
import UserQuestionService from '@deepseek-ai/dsh-user-questions'
import * as ToolAskUser from '@deepseek-ai/dsh-tool-ask-user'
import PlanModeController from '@deepseek-ai/dsh-plan-mode'
import * as ToolTodo from '@deepseek-ai/dsh-tool-todo'
import GoalService from '@deepseek-ai/dsh-goal'
import * as GoalRoundDriver from '@deepseek-ai/dsh-goal-round-driver'
import * as CommandGoal from '@deepseek-ai/dsh-command-goal'
import * as ToolGoal from '@deepseek-ai/dsh-tool-goal'
import TokenMeter from '@deepseek-ai/dsh-token-meter'
import AuxiliaryModel from '@deepseek-ai/dsh-auxiliary-model'
import * as LlmRetry from '@deepseek-ai/dsh-llm-retry'
import BasicCompactionEngine from '@deepseek-ai/dsh-compaction-basic'
import * as CommandCompact from '@deepseek-ai/dsh-command-compact'
import ToolResultPruner from '@deepseek-ai/dsh-compaction-tool-result-pruner'
import * as ImageOffload from '@deepseek-ai/dsh-compaction-image-offload'
import * as RepeatToolReminder from '@deepseek-ai/dsh-repeat-tool-reminder'
import * as TimeoutPolicy from '@deepseek-ai/dsh-tool-call-timeout-policy'
import * as TimeContext from '@deepseek-ai/dsh-time-context'
import * as ProgressUpdates from '@deepseek-ai/dsh-progress-updates'
import * as LatestReminder from '@deepseek-ai/dsh-latest-reminder'
import * as SessionStats from '@deepseek-ai/dsh-session-stats'
import * as SessionTurnOutline from '@deepseek-ai/dsh-session-turn-outline'
import SessionTitleService from '@deepseek-ai/dsh-session-title'
import * as SessionTitleFirstPromptLlm from '@deepseek-ai/dsh-session-title-first-prompt-llm'
import * as MessageQuotes from '@deepseek-ai/dsh-message-quotes'
import WorkingDirectoryService from '@deepseek-ai/dsh-working-directory'
import SandboxPolicyService from '@deepseek-ai/dsh-sandbox-policy'
import * as AutoReview from '@deepseek-ai/dsh-experimental-auto-review'
import SubagentRuntime from '@deepseek-ai/dsh-subagent'
import * as SubagentSpawnInProcess from '@deepseek-ai/dsh-subagent-spawn-in-process'
import * as SubagentForkInProcess from '@deepseek-ai/dsh-subagent-fork-in-process'
import * as ToolSubagent from '@deepseek-ai/dsh-tool-subagent'
import * as ToolSubagentControl from '@deepseek-ai/dsh-tool-subagent-control'
import TeamService from '@deepseek-ai/dsh-agent-team'
import * as ToolAgentTeam from '@deepseek-ai/dsh-tool-agent-team'
import WebRuntime from '@deepseek-ai/dsh-web'
import * as WebFetchHttp from '@deepseek-ai/dsh-web-fetch-http'
import {
  DeepSeekSearchApiProvider,
  DeepSeekFetchApiProvider,
  DEEPSEEK_WEB_API_BASE_URL,
  DEEPSEEK_DEFAULT_COUNT,
  DEEPSEEK_SEARCH_REQUESTS_PER_SECOND,
} from '@deepseek-ai/dsh-web-deepseek-api'
import * as ToolWeb from '@deepseek-ai/dsh-tool-web'
import {
  DeepSeekAdapter,
  resolveAdapterOptions,
  requestModelListing,
} from '@deepseek-ai/dsh-llm-deepseek'
import {
  PiAiAdapter,
  supportedProtocols,
} from '@deepseek-ai/dsh-llm-pi-ai'
import { resolveProfiles } from 'dsh-pi-ai-config'
import { discoverModels as piAiDiscoverModels } from 'dsh-pi-ai-discovery'
import { AttachmentId } from '@deepseek-ai/dsh-attachment'
import SkillService from '@deepseek-ai/dsh-skill'
import * as ToolSkill from '@deepseek-ai/dsh-tool-skill'
import * as ToolPresent from '@deepseek-ai/dsh-tool-present'
import ActionCardsService from '@deepseek-ai/dsh-action-cards'

const PLAN_MODE_SECTION = `You are in plan mode. Stay in plan mode until the user approves your plan through exit_plan_mode or switches the session mode. Imperative language to implement changes means plan the implementation, not execute it. A user's conversational agreement approves nothing and does not end plan mode; fold the confirmed decision into the plan and submit it through exit_plan_mode.

Explore first using non-mutating reads. Use ask_user_question only for user-owned choices or material ambiguity. When ready, call exit_plan_mode with the complete plan markdown starting with a # title.`

interface PluginCatalogEntry {
  readonly id: string
  readonly packageName: string
  readonly category: 'interaction' | 'planning' | 'compaction' | 'multi-agent' | 'guard' | 'context' | 'tools'
  readonly title: string
  readonly description: string
  readonly defaultEnabled: boolean
  readonly mount: (ctx: Context) => any[]
}

const OPTIONAL_PLUGINS: readonly PluginCatalogEntry[] = [
  {
    id: 'plan-mode',
    packageName: '@deepseek-ai/dsh-plan-mode',
    category: 'planning',
    title: 'Plan Mode 规划模式',
    description: '提供 /plan 命令与 exit_plan_mode 计划审阅批准流',
    defaultEnabled: true,
    mount: ctx => [ctx.plugin(PlanModeController, {section: PLAN_MODE_SECTION})],
  },
  {
    id: 'tool-todo',
    packageName: '@deepseek-ai/dsh-tool-todo',
    category: 'planning',
    title: 'Todo 任务清单',
    description: '提供 todo_write 工具并实时同步会话任务进度',
    defaultEnabled: true,
    mount: ctx => [ctx.plugin(ToolTodo, {allowParallelInProgress: true})],
  },
  {
    id: 'tool-ask-user',
    packageName: '@deepseek-ai/dsh-tool-ask-user',
    category: 'interaction',
    title: '交互式提问 (Ask User)',
    description: '允许 Agent 弹出单选/多选/自定义问答卡片确认偏好',
    defaultEnabled: true,
    mount: ctx => [ctx.plugin(ToolAskUser, {mode: 'legacy'})],
  },
  {
    id: 'goal',
    packageName: '@deepseek-ai/dsh-goal',
    category: 'planning',
    title: 'Goal 长程目标循环',
    description: '提供 /goal 命令、update_goal 工具与自动多轮推进驱动',
    defaultEnabled: true,
    mount: ctx => [
      ctx.plugin(CommandGoal),
      ctx.plugin(ToolGoal),
    ],
  },
  {
    id: 'compaction',
    packageName: '@deepseek-ai/dsh-compaction-basic',
    category: 'compaction',
    title: '上下文压缩 (/compact)',
    description: '自动与手动压缩超长会话上下文，含工具输出裁剪与图片卸载',
    defaultEnabled: true,
    mount: ctx => [
      ctx.plugin(BasicCompactionEngine),
      ctx.plugin(CommandCompact),
      ctx.plugin(ToolResultPruner, {thresholdChars: 8192, headChars: 4096, tailChars: 1024}),
      ctx.plugin(ImageOffload),
    ],
  },
  {
    id: 'auto-review',
    packageName: '@deepseek-ai/dsh-experimental-auto-review',
    category: 'interaction',
    title: 'Auto Review 智能风控',
    description: '在 Auto 权限档位下由模型自动评估每次工具调用风险，高风险转人工确认',
    defaultEnabled: true,
    mount: ctx => [ctx.plugin(AutoReview)],
  },
  {
    id: 'subagent',
    packageName: '@deepseek-ai/dsh-subagent',
    category: 'multi-agent',
    title: 'Subagent 子智能体',
    description: '支持进程内派生 (subagent) 与分叉 (subagent_fork) 并行协作',
    defaultEnabled: true,
    mount: ctx => [
      ctx.plugin(ToolSubagentControl, {interrupt: false}),
      ctx.plugin(ToolSubagent, {provider: 'spawn', toolName: 'subagent'}),
      ctx.plugin(ToolSubagent, {provider: 'fork', toolName: 'subagent_fork'}),
    ],
  },
  {
    id: 'agent-team',
    packageName: '@deepseek-ai/dsh-agent-team',
    category: 'multi-agent',
    title: 'Agent Team 多智能体协作',
    description: '支持团队共享任务板与多 Agent 协同分工',
    defaultEnabled: true,
    mount: ctx => [ctx.plugin(ToolAgentTeam)],
  },
  {
    id: 'guards',
    packageName: '@deepseek-ai/dsh-repeat-tool-reminder',
    category: 'guard',
    title: '防死循环与超时守卫',
    description: '检测重复工具调用死循环并强制工具超时保护',
    defaultEnabled: true,
    mount: ctx => [
      ctx.plugin(RepeatToolReminder, {
        thresholds: [3, 5, 8],
        exclude: ['todo_write', 'team_task_update', 'update_goal'],
        restartCountAfter: ['wait_agent', 'job_output', 'ask_user_question'],
        argumentsPreviewChars: 500,
      }),
      ctx.plugin(TimeoutPolicy),
    ],
  },
  {
    id: 'context-enrichment',
    packageName: '@deepseek-ai/dsh-time-context',
    category: 'context',
    title: '时间与进度上下文',
    description: '注入实时时钟、长程进度更新与最新提示上下文',
    defaultEnabled: true,
    mount: ctx => [
      ctx.plugin(TimeContext),
      ctx.plugin(ProgressUpdates),
      ctx.plugin(LatestReminder),
    ],
  },
  {
    id: 'tool-web',
    packageName: '@deepseek-ai/dsh-tool-web',
    category: 'tools',
    title: 'Web 搜索与网页读取 (web_search / web_fetch)',
    description: '调用 DeepSeek Search API 联网搜索，并通过 iOS 原生 URLSession 抓取网页转 Markdown',
    defaultEnabled: true,
    mount: ctx => [ctx.plugin(ToolWeb, {search: true, fetch: true})],
  },
  {
    id: 'tool-skill',
    packageName: '@deepseek-ai/dsh-tool-skill',
    category: 'tools',
    title: 'Skills 技能加载器',
    description: '管理与按需加载 SKILL.md 技能说明书',
    defaultEnabled: true,
    mount: ctx => [ctx.plugin(ToolSkill, {})],
  },
  {
    id: 'tool-present',
    packageName: '@deepseek-ai/dsh-tool-present',
    category: 'tools',
    title: 'Deliverables 交付物预览',
    description: '允许 Agent 通过 present 工具向用户交付工作区文件卡片',
    defaultEnabled: true,
    mount: ctx => [ctx.plugin(ToolPresent, {maxFiles: 8})],
  },
]

// Full long-horizon mobile DeepSeek Harness bridge over real AgentLoop, Session, SystemPrompt, ToolRuntime & Cordis plugins.
interface ProviderRuntimeConfig {
  id: string
  name: string
  baseURL: string
  apiProtocol: string // 'deepseek-messages' | 'anthropic-messages' | 'openai-completions' | 'openai-responses' | 'google-generative-ai'
  apiKey: string
  models: string[]
  selectedModel: string
}

interface StoredImage {
  ref: any
  data: Uint8Array
}

interface ActiveHarness {
  ctx: Context
  handle: {agent: any; dispose(): Promise<void>}
  workspaceContext: string
  tools: Map<string, {resolve: (val: {text: string; images: any[]}) => void; reject: (err: Error) => void}>
  approvals: Map<string, {resolve: (outcome: string) => void}>
  questions: Map<string, {resolve: (answer: any) => void; reject: (err: Error) => void}>
  pluginForks: Map<string, any[]>
  skillDisposers: (() => void)[]
  providers: Map<string, ProviderRuntimeConfig>
  piAiRegistration: any
  piAiAdapter: any
  images: Map<string, StoredImage>
  seq: number
}

function storeAttachedImages(state: ActiveHarness, imagesJson?: string): any[] {
  if (!imagesJson) return []
  const refs: any[] = []
  try {
    const imgs = JSON.parse(imagesJson)
    if (Array.isArray(imgs)) {
      for (const img of imgs) {
        if (!img?.base64) continue
        const bytes: Uint8Array = (globalThis as any).__decodeBase64Bytes(String(img.base64))
        const id = AttachmentId(`img_${++state.seq}_${Date.now()}`)
        const ref = {
          attachmentId: id,
          mediaType: img.mediaType || 'image/jpeg',
          bytes: bytes.byteLength,
          width: Number(img.width || 1024),
          height: Number(img.height || 1024),
        }
        state.images.set(String(id), {ref, data: bytes})
        refs.push(ref)
      }
    }
  } catch {}
  return refs
}

function emitHarnessEvent(payload: unknown) {
  if (typeof globalThis.hostHarnessEvent === 'function') {
    globalThis.hostHarnessEvent(JSON.stringify(payload))
  }
}

function collectProjections(state: ActiveHarness): Record<string, unknown> {
  const {ctx, handle} = state
  const session = handle?.agent?.session
  if (!session) return {}
  const reg: any = ctx.get('sessionProjections')
  const out: Record<string, unknown> = {}
  if (reg && typeof reg.getProjections === 'function') {
    try {
      const snap = reg.getProjections(session)
      if (snap && snap.values && typeof snap.values === 'object') {
        Object.assign(out, snap.values)
      }
    } catch {}
  }
  const presets: any = ctx.get('permissionPresets')
  if (presets) {
    try {
      out.permissionCurrent = presets.current(session)
      out.permissionCatalog = presets.catalog()
    } catch {}
  }
  const commands: any = ctx.get('commands')
  if (commands && handle?.agent) {
    try {
      out.commands = commands.list(handle.agent)
    } catch {}
  }
  return out
}

function serializePlugins(state: ActiveHarness) {
  return OPTIONAL_PLUGINS.map(p => ({
    id: p.id,
    packageName: p.packageName,
    category: p.category,
    title: p.title,
    description: p.description,
    enabled: state.pluginForks.has(p.id),
  }))
}

const _b64Table = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
function encodeBytesBase64(bytes: Uint8Array): string {
  let out = ''
  for (let i = 0; i < bytes.length; i += 3) {
    const a = bytes[i]!
    const b = i + 1 < bytes.length ? bytes[i + 1]! : 0
    const c = i + 2 < bytes.length ? bytes[i + 2]! : 0
    const triple = (a << 16) | (b << 8) | c
    out += _b64Table[(triple >> 18) & 63]! + _b64Table[(triple >> 12) & 63]!
    out += i + 1 < bytes.length ? _b64Table[(triple >> 6) & 63]! : '='
    out += i + 2 < bytes.length ? _b64Table[triple & 63]! : '='
  }
  return out
}

function decodeBytesBase64(b64: string): Uint8Array {
  if (typeof (globalThis as any).__decodeBase64Bytes === 'function') {
    return (globalThis as any).__decodeBase64Bytes(b64)
  }
  const clean = b64.replace(/[^A-Za-z0-9+/=]/g, '')
  const out: number[] = []
  for (let i = 0; i < clean.length; i += 4) {
    const c0 = _b64Table.indexOf(clean[i] ?? '=')
    const c1 = _b64Table.indexOf(clean[i + 1] ?? '=')
    const c2 = clean[i + 2] === '=' ? -1 : _b64Table.indexOf(clean[i + 2] ?? '=')
    const c3 = clean[i + 3] === '=' ? -1 : _b64Table.indexOf(clean[i + 3] ?? '=')
    if (c0 < 0 || c1 < 0) break
    out.push((c0 << 2) | (c1 >> 4))
    if (c2 >= 0) out.push(((c1 & 15) << 4) | (c2 >> 2))
    if (c3 >= 0) out.push(((c2 & 3) << 6) | c3)
  }
  return new Uint8Array(out)
}

interface ParsedMobileJsonlLog {
  header: SessionHeader
  inheritedEventCount: SessionLogOffset
  events: SessionEvent[]
  tornTruncateTo: number | undefined
  sizeBytes: number
}

/**
 * Thin iOS platform backend implementing upstream `@deepseek-ai/dsh-session-persistence`
 * over Swift `FileManager` (`hostFsOp`). Plugs directly into unmodified upstream
 * `PersistedSessionDataService` so live `session/event`s append durably to
 * `<sessionStorageRoot>/<id>.jsonl` and `ctx.agents.resume(...)` performs native
 * torn-tail truncation + `interruptedTurnClosers` crash recovery automatically.
 */
class MobileJsonlSessionPersistence extends SessionPersistence {
  private readonly root: string
  private readonly hostFs: (op: string, payload: Record<string, unknown>) => any
  private readonly writers = new Map<SessionId, MobileJsonlSessionHandle | null>()
  private readonly pending = new Map<SessionId, {header: SessionHeader; inheritedEventCount: SessionLogOffset; revision: SessionPersistenceRevision}>()
  private readonly openHandles = new Set<MobileJsonlSessionHandle>()
  private readonly encoder = new TextEncoder()
  private readonly decoder = new TextDecoder('utf-8')
  private revCounter = 0

  constructor(
    ctx: Context,
    config: {root: string; hostFs: (op: string, payload: Record<string, unknown>) => any},
  ) {
    super(ctx, {kind: 'mobile-jsonl', root: config.root})
    this.root = config.root.replace(/\/+$/, '')
    this.hostFs = config.hostFs
    this.hostFs('mkdir', {path: this.root, recursive: true})

    // Exact upstream live-event routing & teardown contract:
    // every committed SessionEvent appends durably to disk immediately as it happens.
    ctx.effect(() => {
      const offEvent = ctx.on('session/event', (session: any, event: SessionEvent) => {
        const writer = this.writers.get(session.id)
        if (!writer) return
        void writer.enqueueLive(event).catch((err: unknown) => {
          ctx.logger.warn(`mobile-jsonl: live persist failed for "${session.id}": ${String(err)}`)
        })
      }, {global: true} as any)
      const offFlush = ctx.on('session/flush', (session: any) => {
        const writer = this.writers.get(session.id)
        if (!writer) return undefined
        return writer.flush()
      }, {global: true} as any)
      const offDisposed = ctx.on('session/disposed', (session: any) => {
        const writer = this.writers.get(session.id)
        if (!writer) return
        void writer.close().catch((err: unknown) => {
          ctx.logger.warn(`mobile-jsonl: close failed for "${session.id}": ${String(err)}`)
        })
      }, {global: true} as any)
      return async () => {
        offEvent()
        offFlush()
        offDisposed()
        for (const h of [...this.openHandles]) {
          try { await h.close() } catch {}
        }
      }
    }, 'mobile-jsonl.liveRouting')
  }

  logPath(id: SessionId): string {
    return `${this.root}/${encodeURIComponent(String(id))}.jsonl`
  }

  private encodeTextB64(text: string): string {
    return encodeBytesBase64(this.encoder.encode(text))
  }

  readFileLog(id: SessionId): ParsedMobileJsonlLog {
    const path = this.logPath(id)
    const st = this.hostFs('stat', {path})
    if (!st || st.exists !== true || st.isDirectory) {
      throw new SessionPersistenceNotFoundError(id)
    }
    const raw = this.hostFs('read', {path})
    if (!raw || typeof raw.base64 !== 'string') {
      throw new SessionPersistenceNotFoundError(id)
    }
    const bytes = decodeBytesBase64(raw.base64)
    const location = {kind: 'jsonl', path}

    // Scan newline boundaries in raw UTF-8 byte offsets so torn tails truncate cleanly.
    const lineSpans: {start: number; end: number; complete: boolean}[] = []
    let lineStart = 0
    for (let i = 0; i < bytes.length; i++) {
      if (bytes[i] === 0x0a) {
        lineSpans.push({start: lineStart, end: i, complete: true})
        lineStart = i + 1
      }
    }
    if (lineStart < bytes.length) {
      lineSpans.push({start: lineStart, end: bytes.length, complete: false})
    }
    if (lineSpans.length === 0) {
      throw new SessionPersistenceCorruptionError(`stored session "${id}" is empty`, {})
    }

    const firstSpan = lineSpans[0]!
    if (!firstSpan.complete) {
      throw new SessionPersistenceCorruptionError(`stored session "${id}" has a torn header line`, {})
    }
    let headerRecord: any
    try {
      headerRecord = JSON.parse(this.decoder.decode(bytes.subarray(firstSpan.start, firstSpan.end)))
    } catch (error) {
      throw new SessionPersistenceCorruptionError(`stored session "${id}" has corrupt header JSON`, {cause: error})
    }
    if (!headerRecord || headerRecord.type !== 'header' || !headerRecord.header) {
      throw new SessionPersistenceCorruptionError(`stored session "${id}" missing header envelope`, {})
    }
    const header = materializeCreateHeader(headerRecord.header as SessionHeader)
    assertStoredId(id, header)
    assertVersion(header, location)
    const inheritedEventCount = SessionLogOffset(Number(headerRecord.inheritedEventCount ?? 0))

    const events: SessionEvent[] = []
    let lastValidEnd = firstSpan.end + 1 // byte right after header '\n'
    let tornTruncateTo: number | undefined

    for (let i = 1; i < lineSpans.length; i++) {
      const span = lineSpans[i]!
      const isLast = i === lineSpans.length - 1
      const lineStr = this.decoder.decode(bytes.subarray(span.start, span.end)).trim()
      if (!lineStr) {
        if (span.complete) lastValidEnd = span.end + 1
        continue
      }
      if (!span.complete) {
        // Crash mid-line without trailing newline: treat as torn tail!
        tornTruncateTo = lastValidEnd
        break
      }
      try {
        const parsed = JSON.parse(lineStr) as SessionEvent
        events.push(parsed)
        lastValidEnd = span.end + 1
      } catch (error) {
        if (isLast) {
          tornTruncateTo = lastValidEnd
          break
        }
        throw new SessionPersistenceCorruptionError(
          `stored session "${id}" has corrupt event JSON at line ${i + 1}`,
          {cause: error},
        )
      }
    }

    validateStoredEvents(header, events, location)
    assertContiguous(id, events, 0)
    return {header, inheritedEventCount, events, tornTruncateTo, sizeBytes: bytes.byteLength}
  }

  writeFullFile(id: SessionId, header: SessionHeader, inheritedEventCount: SessionLogOffset, events: readonly SessionEvent[]): void {
    const path = this.logPath(id)
    let text = JSON.stringify({type: 'header', header, inheritedEventCount}) + '\n'
    for (const ev of events) {
      text += JSON.stringify(ev) + '\n'
    }
    const res = this.hostFs('write', {path, base64: this.encodeTextB64(text)})
    if (!res || res.error) {
      throw new Error(`mobile-jsonl write failed for "${id}": ${String(res?.error ?? 'unknown')}`)
    }
    this.pending.delete(id)
    this.notifyFlushed(id)
  }

  appendEventsToFile(id: SessionId, events: readonly SessionEvent[]): void {
    if (events.length === 0) return
    const path = this.logPath(id)
    let text = ''
    for (const ev of events) {
      text += JSON.stringify(ev) + '\n'
    }
    const res = this.hostFs('append', {path, base64: this.encodeTextB64(text)})
    if (!res || res.error) {
      throw new Error(`mobile-jsonl append failed for "${id}": ${String(res?.error ?? 'unknown')}`)
    }
    this.pending.delete(id)
    this.notifyFlushed(id)
  }

  truncateFile(id: SessionId, size: number): void {
    const path = this.logPath(id)
    const res = this.hostFs('truncate', {path, size})
    if (!res || res.error) {
      throw new Error(`mobile-jsonl truncate failed for "${id}": ${String(res?.error ?? 'unknown')}`)
    }
  }

  releaseHandle(handle: MobileJsonlSessionHandle, materialized: boolean): void {
    this.openHandles.delete(handle)
    if (handle.access !== 'write') return
    if (this.writers.get(handle.id) === handle) this.writers.delete(handle.id)
    if (!materialized) this.pending.delete(handle.id)
  }

  override async create(header: SessionHeader, options?: SessionPersistenceCreateOptions): Promise<SessionHandle> {
    options?.signal?.throwIfAborted()
    const materializedHeader = materializeCreateHeader(header)
    const id = materializedHeader.id
    if (this.writers.has(id) || this.pending.has(id)) {
      throw new SessionAlreadyExistsError(id)
    }
    const existing = this.hostFs('stat', {path: this.logPath(id)})
    if (existing && existing.exists === true) {
      throw new SessionAlreadyExistsError(id)
    }
    const inherited = SessionLogOffset(options?.inheritedEventCount ?? 0)
    if (options?.parentSource) {
      const mismatch = checkForkSource(id, materializedHeader, inherited, options.parentSource)
      if (mismatch) throw new Error(mismatch)
      const parentWriter = this.writers.get(options.parentSource.sessionId)
      if (parentWriter) await parentWriter.flush()
      const parentLog = this.readFileLog(options.parentSource.sessionId)
      if (parentLog.events.length < options.parentSource.endSeq) {
        throw new Error(`parent session "${options.parentSource.sessionId}" has fewer than ${options.parentSource.endSeq} events`)
      }
      const combined = [
        ...parentLog.events.slice(0, options.parentSource.endSeq),
        ...materializeAppendBatch(options.parentSource.continuation),
      ]
      this.writeFullFile(id, materializedHeader, inherited, combined)
      const handle = new MobileJsonlSessionHandle(this, id, materializedHeader, inherited, 'write', combined.length, true, undefined)
      this.writers.set(id, handle)
      this.openHandles.add(handle)
      return handle
    }

    this.pending.set(id, {
      header: materializedHeader,
      inheritedEventCount: inherited,
      revision: SessionPersistenceRevision(`pending:${++this.revCounter}`),
    })
    const handle = new MobileJsonlSessionHandle(this, id, materializedHeader, inherited, 'write', 0, false, undefined)
    this.writers.set(id, handle)
    this.openHandles.add(handle)
    return handle
  }

  override async open(id: SessionId, access: SessionAccess, options?: SessionPersistenceOpenOptions): Promise<SessionHandle> {
    options?.signal?.throwIfAborted()
    if (access === 'write' && this.writers.has(id)) {
      throw new SessionAlreadyOwnedError(id)
    }
    const pend = this.pending.get(id)
    if (pend) {
      const handle = new MobileJsonlSessionHandle(this, id, pend.header, pend.inheritedEventCount, access, 0, false, undefined)
      if (access === 'write') this.writers.set(id, handle)
      this.openHandles.add(handle)
      return handle
    }
    const parsed = this.readFileLog(id)
    const handle = new MobileJsonlSessionHandle(
      this,
      id,
      parsed.header,
      parsed.inheritedEventCount,
      access,
      parsed.events.length,
      true,
      parsed.tornTruncateTo,
    )
    if (access === 'write') this.writers.set(id, handle)
    this.openHandles.add(handle)
    return handle
  }

  override async flush(): Promise<void> {
    const errors: unknown[] = []
    for (const writer of [...this.writers.values()]) {
      if (!writer) continue
      try {
        await writer.flush()
      } catch (err) {
        if (!(err instanceof SessionHandleClosedError)) errors.push(err)
      }
    }
    if (errors.length > 0) throw new AggregateError(errors, 'mobile-jsonl flush failed')
  }

  override async stat(id: SessionId, options?: SessionPersistenceStatOptions): Promise<SessionPersistenceSnapshot | undefined> {
    options?.signal?.throwIfAborted()
    const pend = this.pending.get(id)
    if (pend) {
      return {
        header: pend.header,
        formatStatus: 'current',
        revision: pend.revision,
        eventCount: 0,
      }
    }
    const path = this.logPath(id)
    const st = this.hostFs('stat', {path})
    if (!st || st.exists !== true || st.isDirectory) return undefined
    try {
      const raw = this.hostFs('read', {path})
      if (!raw || typeof raw.base64 !== 'string') return undefined
      const bytes = decodeBytesBase64(raw.base64)
      const nl = bytes.indexOf(0x0a)
      if (nl <= 0) return undefined
      const headerRecord = JSON.parse(this.decoder.decode(bytes.subarray(0, nl)))
      if (!headerRecord || headerRecord.type !== 'header' || !headerRecord.header) return undefined
      const header = materializeCreateHeader(headerRecord.header as SessionHeader)
      assertStoredId(id, header)
      return {
        header,
        formatStatus: 'current',
        revision: SessionPersistenceRevision(`${st.size}:${st.mtimeMs}`),
        sizeBytes: Number(st.size ?? bytes.byteLength),
        location: {kind: 'jsonl', path},
      }
    } catch {
      return undefined
    }
  }

  override async list(options?: SessionPersistenceListOptions): Promise<readonly SessionPersistenceSnapshot[]> {
    options?.signal?.throwIfAborted()
    const results = new Map<SessionId, SessionPersistenceSnapshot>()
    for (const [id, pend] of this.pending.entries()) {
      results.set(id, {
        header: pend.header,
        formatStatus: 'current',
        revision: pend.revision,
        eventCount: 0,
      })
    }
    const dir = this.hostFs('readdir', {path: this.root})
    const entries = Array.isArray(dir?.entries) ? dir.entries : []
    for (const entry of entries) {
      if (entry?.isDirectory || typeof entry?.name !== 'string' || !entry.name.endsWith('.jsonl')) continue
      try {
        const id = SessionId(decodeURIComponent(entry.name.slice(0, -'.jsonl'.length)))
        if (results.has(id)) continue
        const snap = await this.stat(id, options)
        if (snap) results.set(id, snap)
      } catch {}
    }
    return [...results.values()]
  }

  override capabilities(): SessionPersistenceCapabilities {
    return {delete: true}
  }

  override async reserveDeletion(
    id: SessionId,
    options?: SessionPersistenceReserveDeletionOptions,
  ): Promise<SessionDeletionReservation> {
    options?.signal?.throwIfAborted()
    if (this.writers.has(id)) throw new SessionAlreadyOwnedError(id)
    this.writers.set(id, null)
    let active = true
    const release = async () => {
      if (!active) return
      active = false
      if (this.writers.get(id) === null) this.writers.delete(id)
    }
    return {
      delete: async () => {
        if (!active) throw new Error(`deletion reservation for "${id}" is no longer active`)
        this.hostFs('rm', {path: this.logPath(id), force: true})
        this.pending.delete(id)
        this.notifyFlushed(id)
        await release()
      },
      release,
      [Symbol.asyncDispose]: release,
    }
  }
}

class MobileJsonlSessionHandle implements SessionHandle {
  private chain: Promise<void> = Promise.resolve()
  private closed = false

  constructor(
    private readonly store: MobileJsonlSessionPersistence,
    readonly id: SessionId,
    readonly header: SessionHeader,
    readonly inheritedEventCount: SessionLogOffset,
    readonly access: SessionAccess,
    private cursor: number,
    private materialized: boolean,
    private tornTruncateTo: number | undefined,
  ) {}

  private assertOpen(op: string): void {
    if (this.closed) throw new SessionHandleClosedError(this.id, op)
  }

  private enqueue(op: () => Promise<void>): Promise<void> {
    const next = this.chain.then(op)
    this.chain = next.catch(() => {})
    return next
  }

  async read(offset = 0, length = Number.MAX_SAFE_INTEGER, options?: SessionHandleReadOptions): Promise<SessionHandleReadResult> {
    this.assertOpen('read')
    options?.signal?.throwIfAborted()
    await this.chain
    if (!this.materialized) {
      return {eventState: 'detached', events: []}
    }
    const parsed = this.store.readFileLog(this.id)
    return {
      eventState: 'detached',
      events: parsed.events.slice(offset, offset + length),
    }
  }

  async append(events: readonly SessionEvent[], options?: SessionHandleAppendOptions): Promise<void> {
    this.assertOpen('append')
    if (this.access !== 'write') throw new SessionReadOnlyError(this.id, 'append')
    const batch = materializeAppendBatch(events)
    return this.enqueue(async () => {
      this.assertOpen('append')
      options?.signal?.throwIfAborted()
      this.persistBatch(batch)
    })
  }

  enqueueLive(event: SessionEvent): Promise<void> {
    if (this.closed || this.access !== 'write') return Promise.resolve()
    const batch = materializeAppendBatch([event])
    return this.enqueue(async () => {
      if (this.closed) return
      // Guard against duplicate seq if a seed flush already stored this seq.
      if (event.seq < this.cursor) return
      this.persistBatch(batch)
    })
  }

  private persistBatch(batch: readonly SessionEvent[]): void {
    if (batch.length === 0) return
    assertContiguous(this.id, batch, this.cursor)
    if (this.tornTruncateTo !== undefined) {
      this.store.truncateFile(this.id, this.tornTruncateTo)
      this.tornTruncateTo = undefined
    }
    if (!this.materialized) {
      this.store.writeFullFile(this.id, this.header, this.inheritedEventCount, batch)
      this.materialized = true
    } else {
      this.store.appendEventsToFile(this.id, batch)
    }
    this.cursor += batch.length
  }

  flush(options?: SessionHandleFlushOptions): Promise<void> {
    this.assertOpen('flush')
    if (this.access !== 'write') throw new SessionReadOnlyError(this.id, 'flush')
    return this.enqueue(async () => {
      this.assertOpen('flush')
      options?.signal?.throwIfAborted()
      if (!this.materialized) {
        this.store.writeFullFile(this.id, this.header, this.inheritedEventCount, [])
        this.materialized = true
      }
    })
  }

  async close(): Promise<void> {
    if (this.closed) return
    await this.chain
    this.closed = true
    this.store.releaseHandle(this, this.materialized)
  }

  [Symbol.asyncDispose](): Promise<void> {
    return this.close()
  }
}

globalThis.dshHarness = {
  async create(configJson: string) {
    if (globalThis.__dshActive) {
      try { await globalThis.__dshActive.handle.dispose() } catch {}
      globalThis.__dshActive = undefined
    }
    const config = JSON.parse(configJson)
    const disabledSet = new Set<string>(Array.isArray(config.disabledPlugins) ? config.disabledPlugins : [])
    const ctx = new Context()

    // Provide iOS sandbox filesystem & shell seams backed by Swift FileManager when bound.
    const hasRealWorkspaceRoot = typeof config.workspaceRoot === 'string' && config.workspaceRoot.startsWith('/')
    const workspaceRoot = hasRealWorkspaceRoot ? config.workspaceRoot : '/workspace'
    const hostFs = (op: string, payload: Record<string, unknown>) => {
      if (typeof (globalThis as any).hostFsOp !== 'function') return null
      try {
        const raw = (globalThis as any).hostFsOp(op, JSON.stringify(payload))
        return raw ? JSON.parse(raw) : null
      } catch {
        return null
      }
    }
    const resolveMobilePath = (p: string, cwd?: string) => {
      const base = cwd && cwd.startsWith('/') ? cwd : workspaceRoot
      if (!p) return base
      return p.startsWith('/') ? p : `${base.replace(/\/+$/, '')}/${p.replace(/^\/+/, '')}`
    }
    ctx.provide('fs', {
      processPath(target: any) { return typeof target === 'string' ? target : (target?.path ?? String(target)) },
      async resolve(p: string, opts?: any) {
        const full = resolveMobilePath(p, opts?.cwd)
        return {path: full, key: full}
      },
      async realpath(p: string) { return resolveMobilePath(p) },
      async stat(target: any) {
        const full = typeof target === 'string' ? resolveMobilePath(target) : (target?.path ?? workspaceRoot)
        if (!hasRealWorkspaceRoot && (full === '/workspace' || full.startsWith('/workspace/'))) {
          return {type: 'directory', isDirectory: () => true, isFile: () => false, size: 0, mtimeMs: Date.now(), path: full}
        }
        const r = hostFs('stat', {path: full})
        if (r && r.exists === false) return undefined
        if (r && r.exists === true) {
          return {
            type: r.isDirectory ? 'directory' : 'file',
            isDirectory: () => Boolean(r.isDirectory),
            isFile: () => !r.isDirectory,
            size: Number(r.size ?? 0),
            mtimeMs: Number(r.mtimeMs ?? Date.now()),
            path: full,
          }
        }
        return {type: 'directory', isDirectory: () => true, isFile: () => false, size: 0, mtimeMs: Date.now(), path: full}
      },
      async lstat(p: string, opts?: any) {
        const full = resolveMobilePath(p, opts?.cwd)
        if (!hasRealWorkspaceRoot && (full === '/workspace' || full.startsWith('/workspace/'))) {
          return {type: 'directory', isDirectory: () => true, isFile: () => false, size: 0, mtimeMs: Date.now(), path: full}
        }
        const r = hostFs('stat', {path: full})
        if (!r || r.exists === false) return undefined
        return {
          type: r.isDirectory ? 'directory' : 'file',
          isDirectory: () => Boolean(r.isDirectory),
          isFile: () => !r.isDirectory,
          size: Number(r.size ?? 0),
          mtimeMs: Number(r.mtimeMs ?? Date.now()),
          path: full,
        }
      },
    } as any)
    // Mount native upstream SessionPersistence seam BEFORE PersistedSessionDataService
    // so live SessionEvents stream to `<sessionStorageRoot>/<id>.jsonl` and crashes auto-recover!
    const sessionStorageRoot = typeof config.sessionStorageRoot === 'string' && config.sessionStorageRoot.startsWith('/')
      ? config.sessionStorageRoot
      : undefined
    let persistence: MobileJsonlSessionPersistence | undefined
    if (sessionStorageRoot && typeof (globalThis as any).hostFsOp === 'function') {
      await ctx.plugin(MobileJsonlSessionPersistence, {root: sessionStorageRoot, hostFs})
      persistence = ctx.get('sessionPersistence') as MobileJsonlSessionPersistence | undefined
    }
    for (const plugin of [
      LlmRuntime,
      SessionStore,
      PersistedSessionDataService,
      SessionProjectionRegistry,
    ]) {
      await ctx.plugin(plugin)
    }
    await ctx.plugin(WorkingDirectoryService, {defaultDirectory: workspaceRoot})
    await ctx.plugin(SystemPrompt, {personaPrefix: config.systemPrompt ?? ''})
    await ctx.plugin(SandboxPolicyService, {mode: 'workspace-write', workspaceRoot})
    ctx.provide('shell', {
      get sandboxMode() { return 'workspace-write' },
    } as any)
    for (const plugin of [
      ToolRuntime,
      NativeToolRegistry,
      AgentRegistry,
      TokenMeter,
      AuxiliaryModel,
      LlmRetry,
      CommandRuntime,
      ApprovalService,
      UserQuestionService,
      GoalService,
      GoalRoundDriver,
      SessionStats,
      SessionTurnOutline,
      MessageQuotes,
      SubagentRuntime,
      SkillService,
      ActionCardsService,
    ]) {
      await ctx.plugin(plugin)
    }
    await ctx.plugin(WebRuntime, {fetchProvider: 'local-http', searchProvider: 'deepseek-search-api'})
    await ctx.plugin(WebFetchHttp)
    await ctx.plugin(SessionTitleService, {fallbackMaxWords: 5, fallbackMaxBytes: 40, maxTitleBytes: 80})
    try {
      await ctx.plugin(SessionTitleFirstPromptLlm, {
        targetWords: 5,
        targetCjkCharacters: 12,
        maxInputBytes: 2048,
        maxOutputTokens: 64,
        timeoutMs: 12000,
      })
    } catch {}
    await ctx.plugin(TeamService, {maxTasks: 256})
    await ctx.plugin(SubagentSpawnInProcess, {providerName: 'spawn'})
    await ctx.plugin(SubagentForkInProcess, {providerName: 'fork'})
    await ctx.plugin(PermissionPresetService, {
      presets: {
        'read-only': {sandbox: 'read-only', approval: 'ask', name: '只读', description: '仅读取分析，禁止修改与执行'},
        'workspace-write': {sandbox: 'workspace-write', approval: 'ask', name: '确认写入', description: '常规操作放行，高风险写入需确认'},
        'danger-full-access': {sandbox: 'danger-full-access', approval: 'never', name: '全自动', description: '自动放行工具调用，不再弹窗确认'},
      },
    })
    await ctx.plugin(AgentLoop, {maxParallelToolCalls: 2})

    const state: ActiveHarness = {
      ctx,
      handle: null as any,
      workspaceContext: config.workspaceContext ?? '',
      tools: new Map(),
      approvals: new Map(),
      questions: new Map(),
      pluginForks: new Map(),
      skillDisposers: [],
      providers: new Map(),
      piAiRegistration: null,
      piAiAdapter: null,
      images: new Map(),
      seq: 0,
    }

    // Minimal in-memory AttachmentStore seam so upstream DeepSeekAdapter & PiAiAdapter
    // handle user-attached images AND tool screenshots natively (exact upstream AttachmentStore contract).
    const attachmentStore: any = {
      async readImageRequest(ref: any) {
        const stored = state.images.get(String(ref?.attachmentId ?? ''))
        if (!stored) return undefined
        return {
          variantId: String(stored.ref.attachmentId),
          attachment: stored.ref,
          data: stored.data,
          mediaType: stored.ref.mediaType,
          bytes: stored.data.byteLength,
          width: stored.ref.width,
          height: stored.ref.height,
          depth: 'uchar',
          space: 'srgb',
          hasAlpha: stored.ref.mediaType === 'image/png',
        }
      },
      async readImage(ref: any) {
        const stored = state.images.get(String(ref?.attachmentId ?? ''))
        if (!stored) return undefined
        return {
          attachment: stored.ref,
          data: stored.data,
          mediaType: stored.ref.mediaType,
          bytes: stored.data.byteLength,
          width: stored.ref.width,
          height: stored.ref.height,
        }
      },
      imageHostPath() { return undefined },
    }
    ctx.provide('attachments', attachmentStore)

    // Register REAL unmodified upstream DeepSeek Search & Fetch API providers (over globalThis.fetch!)
    const resolveDeepSeekWebCreds = () => {
      for (const p of state.providers.values()) {
        if ((p.apiProtocol === 'deepseek-messages' || p.baseURL.toLowerCase().includes('deepseek')) && p.apiKey) {
          let base = p.baseURL.trim().replace(/\/+$/, '')
          for (const s of ['/chat/completions', '/messages', '/responses', '/v1', '/tools/search', '/v1/tools/search']) {
            if (base.endsWith(s)) base = base.slice(0, -s.length).replace(/\/+$/, '')
          }
          const toolsBase = base ? `${base}/v1/tools` : DEEPSEEK_WEB_API_BASE_URL
          return { toolsBase, apiKey: p.apiKey }
        }
      }
      return undefined
    }
    const makeDeepSeekWebAuth = (capabilityPath: '/search' | '/fetch') => {
      const creds = resolveDeepSeekWebCreds()
      const sources: any[] = creds ? [{
        kind: 'api-key',
        configured: async () => Boolean(creds.apiKey),
        resolve: async () => ({
          kind: 'api-key',
          endpoint: `${creds.toolsBase}${capabilityPath}`,
          headers: { Authorization: `Bearer ${creds.apiKey}` },
        }),
      }] : []
      return {
        sources,
        missingCredentialMessage: '未配置 DeepSeek API Key，请在「设置 → 模型服务商」添加 DeepSeek 服务商以启用官方 Search API。',
      }
    }
    const webSvc: any = ctx.get('web')
    if (webSvc && typeof webSvc.registerSearchProvider === 'function') {
      webSvc.registerSearchProvider(new DeepSeekSearchApiProvider(() => ({
        auth: makeDeepSeekWebAuth('/search'),
        guidance: {
          subject: 'Search',
          plugin: 'web-deepseek-api',
          custom: false,
          baseURLField: 'searchBaseURL',
          apiKeyEnvField: 'searchApiKeyEnv',
        },
        count: DEEPSEEK_DEFAULT_COUNT,
        requestsPerSecond: DEEPSEEK_SEARCH_REQUESTS_PER_SECOND,
      })))
    }
    if (webSvc && typeof webSvc.registerFetchProvider === 'function') {
      webSvc.registerFetchProvider(new DeepSeekFetchApiProvider(() => ({
        auth: makeDeepSeekWebAuth('/fetch'),
        guidance: {
          subject: 'Fetch',
          plugin: 'web-deepseek-api',
          custom: false,
          baseURLField: 'fetchBaseURL',
          apiKeyEnvField: 'fetchApiKeyEnv',
        },
      })))
    }

    // Register any user-provided mobile Skills on real upstream ctx.skills
    const registerSkillList = (list: any[]) => {
      for (const d of state.skillDisposers) { try { d() } catch {} }
      state.skillDisposers = []
      const skillSvc: any = ctx.get('skills')
      if (!skillSvc || typeof skillSvc.register !== 'function') return
      for (const item of list) {
        if (!item?.name || !item?.content) continue
        try {
          const dispose = skillSvc.register({
            name: String(item.name),
            description: String(item.description ?? item.name),
            source: 'runtime',
            content: String(item.content),
          })
          if (typeof dispose === 'function') state.skillDisposers.push(dispose)
        } catch {}
      }
    }
    if (Array.isArray(config.skills)) registerSkillList(config.skills)

    // Mount toggleable official upstream plugins via real Cordis ForkScopes
    for (const entry of OPTIONAL_PLUGINS) {
      if (entry.defaultEnabled && !disabledSet.has(entry.id)) {
        try {
          const forks = entry.mount(ctx)
          for (const f of forks) {
            if (f) await f
          }
          state.pluginForks.set(entry.id, forks)
        } catch (err: any) {
          emitHarnessEvent({type: 'plugin_error', id: entry.id, message: String(err?.message ?? err)})
        }
      }
    }
    // Wait one microtask tick for Cordis deferred inject listeners (e.g. AutoReview.registerAuto) to settle.
    await Promise.resolve()
    await Promise.resolve()

    ctx.systemPrompt.context({
      name: 'mobile-workspace',
      order: 100,
      text: () => state.workspaceContext,
    })

    // Wire REAL unmodified upstream DeepSeekAdapter + PiAiAdapter for all live providers!
    const applyProvidersToAdapters = (list: ProviderRuntimeConfig[]) => {
      state.providers.clear()
      const piRoutes: string[] = []

      for (const p of list) {
        if (!p?.id) continue
        state.providers.set(p.id, p)
        if (p.apiProtocol === 'deepseek-messages') {
          const routeId = p.id
          const adapter = new DeepSeekAdapter({
            providerName: p.name || 'DeepSeek',
            options: () => {
              const cur = state.providers.get(routeId) ?? p
              const extraModels = (cur.models || [])
                .filter(Boolean)
                .map(id => ({ id, inputModalities: ['text', 'image'] as const }))
              const modelSet = new Set(extraModels.map(m => m.id))
              if (cur.selectedModel && !modelSet.has(cur.selectedModel)) {
                extraModels.unshift({ id: cur.selectedModel, inputModalities: ['text', 'image'] as const })
              }
              return resolveAdapterOptions({
                baseURL: cur.baseURL || undefined,
                models: extraModels.length > 0 ? extraModels as any : undefined,
              })
            },
            resolveAuth: async () => {
              const cur = state.providers.get(routeId) ?? p
              return cur.apiKey ? { headers: { Authorization: `Bearer ${cur.apiKey}` } } : undefined
            },
            resolveAttachments: () => attachmentStore,
          })
          ctx.llm.registerAdapter([routeId], adapter)
        } else {
          piRoutes.push(p.id)
        }
      }

      if (!state.piAiAdapter) {
        const emptyCredStore: any = {
          get: async () => undefined,
          set: async () => {},
          delete: async () => {},
          list: async () => [],
        }
        state.piAiAdapter = new PiAiAdapter({
          profiles: () => resolveProfiles(
            Object.fromEntries(
              [...state.providers.values()]
                .filter(p => p.apiProtocol !== 'deepseek-messages')
                .map(p => {
                  const routeModels = [...new Set([...(p.models || []), p.selectedModel].filter(Boolean))]
                  const modelEntries = (routeModels.length > 0 ? routeModels : ['default']).map(id => ({
                    id,
                    name: id,
                    input: ['text', 'image'] as const,
                    reasoningEfforts: {
                      off: null,
                      low: 'low',
                      medium: 'medium',
                      high: 'high',
                      xhigh: 'xhigh',
                      max: 'max',
                    },
                  }))
                  const cleanBase = (p.baseURL || '').trim().replace(/\/+$/, '')
                  const api = supportedProtocols().includes(p.apiProtocol) ? p.apiProtocol : 'openai-completions'
                  const safeEnvName = `IUA_KEY_${p.id.replace(/[^A-Za-z0-9_]/g, '_')}`
                  return [p.id, {
                    displayName: p.name || p.id,
                    api,
                    ...(cleanBase ? { baseURL: cleanBase } : {}),
                    ...(p.apiKey ? { apiKeyEnv: safeEnvName } : {}),
                    models: modelEntries,
                  }]
                }),
            ),
            'deferred',
          ),
          resolveApiKey: async (routeId: string) => {
            const cur = state.providers.get(routeId)
            return cur?.apiKey || undefined
          },
          auth: {
            credentials: emptyCredStore,
            authContext: { env: {} },
          },
          resolveAttachments: () => attachmentStore,
        })
      }
      if (state.piAiRegistration) {
        state.piAiRegistration.replace(piRoutes)
      } else if (piRoutes.length > 0) {
        state.piAiRegistration = ctx.llm.registerAdapter(piRoutes, state.piAiAdapter)
      }
    }
    ;(state as any).applyProviders = applyProvidersToAdapters
    if (Array.isArray(config.providers)) {
      applyProvidersToAdapters(config.providers)
    }

    // Bridge upstream Cordis `approval/request` waterfall -> Native iOS UI & Dynamic Island!
    ctx.on('approval/request' as any, async (req: any) => {
      const id = `appr_${++state.seq}`
      return await new Promise<string>((resolve) => {
        const onAbort = () => {
          state.approvals.delete(id)
          resolve('cancelled')
        }
        if (req.signal?.aborted) { resolve('cancelled'); return }
        req.signal?.addEventListener('abort', onAbort, {once: true})
        state.approvals.set(id, {
          resolve: (outcome: string) => {
            req.signal?.removeEventListener('abort', onAbort)
            state.approvals.delete(id)
            resolve(outcome)
          },
        })
        emitHarnessEvent({
          type: 'approval_request',
          id,
          toolName: req.toolName ?? '',
          callId: req.callId ?? '',
          reason: req.reason ?? '',
          displayReason: req.displayReason ?? req.reason ?? '',
        })
      })
    }, {global: true} as any)

    // Bridge upstream Cordis `user-questions/request` waterfall -> Native iOS UI (Ask User + Exit Plan Mode)!
    ctx.on('user-questions/request' as any, async (req: any) => {
      const id = `q_${++state.seq}`
      return await new Promise<any>((resolve, reject) => {
        const onAbort = () => {
          state.questions.delete(id)
          reject(new Error('提问已取消'))
        }
        if (req.signal?.aborted) { reject(new Error('提问已取消')); return }
        req.signal?.addEventListener('abort', onAbort, {once: true})
        state.questions.set(id, {
          resolve: (ans: any) => {
            req.signal?.removeEventListener('abort', onAbort)
            state.questions.delete(id)
            resolve(ans)
          },
          reject: (err: Error) => {
            req.signal?.removeEventListener('abort', onAbort)
            state.questions.delete(id)
            reject(err)
          },
        })
        emitHarnessEvent({
          type: 'user_question',
          id,
          questions: req.questions ?? [],
        })
      })
    }, {global: true} as any)

    const sanitizeSchemaNode = (node: any): any => {
      if (!node || typeof node !== 'object' || Array.isArray(node)) return node
      const out: any = {...node}
      if (out.type === 'object') {
        if (typeof out.additionalProperties !== 'boolean') out.additionalProperties = true
        if (!out.properties || typeof out.properties !== 'object') out.properties = {}
      }
      if (out.properties && typeof out.properties === 'object') {
        const nextProps: Record<string, any> = {}
        for (const [k, v] of Object.entries(out.properties)) nextProps[k] = sanitizeSchemaNode(v)
        out.properties = nextProps
      }
      if (out.items && typeof out.items === 'object') {
        out.items = sanitizeSchemaNode(out.items)
      }
      return out
    }
    const sanitizeParameters = (params: any): Record<string, any> => {
      if (!params || typeof params !== 'object') return {}
      const out: Record<string, any> = {}
      for (const [k, v] of Object.entries(params)) out[k] = sanitizeSchemaNode(v)
      return out
    }

    // Helper to invoke a host-provided native iOS tool and receive both text and native ImageBlock refs.
    const invokeHostTool = (name: string, args: any, signal?: AbortSignal) => {
      const toolRunId = `tool_${++state.seq}`
      return new Promise<{text: string; images: any[]}>((resolve, reject) => {
        const onAbort = () => {
          state.tools.delete(toolRunId)
          if (typeof globalThis.hostHarnessAbortTool === 'function') {
            globalThis.hostHarnessAbortTool(toolRunId)
          }
          reject(new Error('工具执行已取消'))
        }
        if (signal?.aborted) { onAbort(); return }
        signal?.addEventListener('abort', onAbort)
        state.tools.set(toolRunId, {
          resolve: (val: {text: string; images: any[]}) => {
            signal?.removeEventListener('abort', onAbort)
            state.tools.delete(toolRunId)
            resolve(val)
          },
          reject: (err: Error) => {
            signal?.removeEventListener('abort', onAbort)
            state.tools.delete(toolRunId)
            reject(err)
          },
        })
        if (typeof globalThis.hostHarnessStartTool !== 'function') {
          reject(new Error('hostHarnessStartTool not bound'))
          return
        }
        globalThis.hostHarnessStartTool(toolRunId, name, JSON.stringify(args ?? {}))
      })
    }

    const hostToolNames = new Set<string>()
    // Register host-provided native iOS tools (EventKit, CoreDevice, MCP bridges, etc.)
    for (const spec of config.tools ?? []) {
      hostToolNames.add(spec.name)
      try {
        ctx.tools.register(defineTool({
          name: spec.name,
          description: spec.description,
          parameters: sanitizeParameters(spec.parameters),
        output: {
          schema: {type: 'object', additionalProperties: true},
          render: (_args: any, value: any) => {
            const blocks: any[] = [{type: 'text', text: String(value?.text ?? '')}]
            if (Array.isArray(value?.images)) {
              for (const ref of value.images) {
                blocks.push({type: 'image', attachment: ref})
              }
            }
            return blocks
          },
        },
        async execute(args: any, runCtx: any) {
          return await invokeHostTool(spec.name, args, runCtx?.signal)
        },
        }))
      } catch (err: any) {
        emitHarnessEvent({type: 'tool_register_error', name: spec.name, message: String(err?.message ?? err)})
      }
    }

    // Persistent JS IUA runner:
    // lets the model batch observe -> decide -> act -> inspect(...) in ONE LLM turn!
    const iuaEnabled =
      config.enableIUARunner === true ||
      hostToolNames.has('screen_ax_tree') ||
      hostToolNames.has('screen_capture')
    if (iuaEnabled) {
      const iuaVars: Record<string, any> = Object.create(null)
      const AX_CACHE_TTL_MS = 2500
      const DEFAULT_SCRIPT_TIMEOUT_MS = 30_000
      const MAX_HOST_OPS = 16
      const MAX_CONSECUTIVE_OP_FAILURES = 2
      const MAX_CONSECUTIVE_NO_CHANGE = 2

      let axCache: {text: string; fetchedAtMs: number; filtered?: boolean} | null = null
      let sessionLastForegroundBundleId: string | null = null
      const invalidateAxCache = () => { axCache = null }
      const isAxCacheWarm = (allowFiltered = false) =>
        axCache !== null &&
        (Date.now() - axCache.fetchedAtMs) < AX_CACHE_TTL_MS &&
        (allowFiltered || !axCache.filtered)

      const isMetadataLine = (line: string): boolean => {
        const trimmed = line.trim()
        return (
          trimmed.startsWith('[SELF_APP_FOREGROUND') ||
          trimmed.startsWith('ForegroundApp:') ||
          trimmed.startsWith('Native iOS Accessibility Tree (') ||
          trimmed.startsWith('AX_EMPTY:') ||
          trimmed.startsWith('AX_DEVICESAPP_UNAVAILABLE')
        )
      }

      const parseAxMeta = (treeText: string): {
        isSelfApp: boolean
        hasForegroundHeader: boolean
        foregroundBundleId: string | null
        foregroundAppName: string | null
        foregroundPid: number | null
      } => {
        const text = String(treeText ?? '')
        let isSelfApp = text.includes('[SELF_APP_FOREGROUND')
        let hasForegroundHeader = false
        let foregroundBundleId: string | null = null
        let foregroundAppName: string | null = null
        let foregroundPid: number | null = null
        const fgMatch = text.match(/ForegroundApp:\s*([^\s(]+)(?:\s*\("([^"]*)"(?:,\s*pid=(\d+))?\)|\s*\(pid=(\d+)\))?/)
        if (fgMatch) {
          hasForegroundHeader = true
          const bid = fgMatch[1]?.trim()
          if (bid && bid.toLowerCase() !== 'unknown') foregroundBundleId = bid
          if (fgMatch[2]) foregroundAppName = fgMatch[2]
          const pidRaw = fgMatch[3] ?? fgMatch[4]
          if (pidRaw) foregroundPid = Number(pidRaw)
        }
        if (!isSelfApp && foregroundBundleId) {
          const lower = foregroundBundleId.toLowerCase()
          if (lower.startsWith('site.izumedonabe.iua') || lower === 'com.iua.app') {
            isSelfApp = true
          }
        }
        return {isSelfApp, hasForegroundHeader, foregroundBundleId, foregroundAppName, foregroundPid}
      }

      const computeAxSignature = (treeText: string): string => {
        const meta = parseAxMeta(treeText)
        const elemLines = String(treeText ?? '')
          .split(/\r?\n/)
          .filter(l => l.trim().length > 0 && !isMetadataLine(l))
          .map(l => l.replace(/^\[\d+\]\s*/, '').trim())
        return `${meta.foregroundBundleId ?? ''}|${elemLines.join('\n')}`
      }

      const AX_ROLES = new Set([
        'button', 'searchfield', 'textfield', 'securetextfield', 'statictext', 'text',
        'cell', 'link', 'image', 'heading', 'switch', 'tab', 'element', 'key',
        'checkbox', 'slider', 'stepper', 'picker', 'menuitem', 'navigationbar',
        'toolbar', 'textview', 'textarea', 'listitem', 'scrollview', 'webarea',
        'dialog', 'alert', 'sheet',
      ])

      const axRoleMatches = (elemRole: string, queryRole: string): boolean => {
        const er = elemRole.toLowerCase()
        const qr = queryRole.toLowerCase()
        if (er === qr) return true
        if ((er === 'text' && qr === 'statictext') || (er === 'statictext' && qr === 'text')) return true
        return false
      }

      const unwrapAxQuotes = (s: string): string => {
        if (s.length >= 2) {
          if (s.startsWith('"') && s.endsWith('"')) return s.slice(1, -1).replace(/\\"/g, '"')
          if (s.startsWith("'") && s.endsWith("'")) return s.slice(1, -1)
          if (s.startsWith('「') && s.endsWith('」')) return s.slice(1, -1)
        }
        return s
      }

      const parseAxQuery = (raw: string): {role: string | null; text: string; indexOnly: number | null} => {
        let s = String(raw ?? '').trim()
        if (!s) return {role: null, text: '', indexOnly: null}

        const idxMatch = s.match(/^\[(\d+)\]\s*(.*)$/)
        if (idxMatch) {
          const idx = Number(idxMatch[1])
          const rest = (idxMatch[2] ?? '').trim()
          if (!rest) return {role: null, text: '', indexOnly: idx}
          s = rest
        }

        while (s.length > 0) {
          let next = s.replace(/\s+@\(\s*-?\d+\s*,\s*-?\d+\s*\)\s*$/, '').trim()
          if (next !== s) { s = next; continue }
          next = s.replace(/\s+hidden$/i, '').trim()
          if (next !== s) { s = next; continue }
          next = s.replace(/\s+actions=\[[^\]]*\]$/i, '').trim()
          if (next !== s) { s = next; continue }
          next = s.replace(/\s+(?:id|val)=(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')$/i, '').trim()
          if (next !== s && next.length > 0) { s = next; continue }
          break
        }

        let role: string | null = null
        const roleMatch = s.match(/^([A-Za-z]+)\s+(.+)$/)
        if (roleMatch) {
          const candRole = roleMatch[1]!.toLowerCase()
          const rest = roleMatch[2]!.trim()
          if (AX_ROLES.has(candRole) && rest.length > 0) {
            role = candRole
            s = rest
          }
        }

        const text = unwrapAxQuotes(s.trim())
        return {role, text, indexOnly: null}
      }

      const parseAxLine = (line: string): {index: number | null; role: string | null; label: string; raw: string} => {
        let rest = line.trim()
        let index: number | null = null
        const idxMatch = rest.match(/^\[(\d+)\]\s*(.*)$/)
        if (idxMatch) {
          index = Number(idxMatch[1])
          rest = (idxMatch[2] ?? '').trim()
        }
        let role: string | null = null
        const roleMatch = rest.match(/^([A-Za-z]+)\s+(.+)$/)
        if (roleMatch && AX_ROLES.has(roleMatch[1]!.toLowerCase())) {
          role = roleMatch[1]!.toLowerCase()
          rest = roleMatch[2]!.trim()
        }
        let label = rest
        const quoted = rest.match(/^"((?:\\.|[^"\\])*)"/)
        if (quoted) {
          label = quoted[1]!.replace(/\\"/g, '"')
        }
        return {index, role, label, raw: line}
      }

      const formatHostAxTarget = (target: number | string): Record<string, any> => {
        if (typeof target === 'number') return {index: target}
        const raw = String(target).trim()
        const parsed = parseAxQuery(raw)
        if (parsed.indexOnly !== null) return {index: parsed.indexOnly}
        if (!parsed.text) return {query: raw}
        const normalized = parsed.role ? `${parsed.role} "${parsed.text}"` : parsed.text
        return {query: normalized}
      }

      const matchTreeLines = (treeText: string, query: string | RegExp): string[] => {
        const lines = String(treeText ?? '')
          .split(/\r?\n/)
          .filter(l => l.trim().length > 0 && !isMetadataLine(l))
        if (query instanceof RegExp) {
          const flags = query.flags.replace('g', '')
          const re = flags === query.flags ? query : new RegExp(query.source, flags)
          return lines.filter(l => re.test(l))
        }
        const rawStr = String(query ?? '').trim()
        if (!rawStr) return lines
        const parsed = parseAxQuery(rawStr)
        const parsedLines = lines.map(parseAxLine)
        if (parsed.indexOnly !== null) {
          return parsedLines.filter(p => p.index === parsed.indexOnly).map(p => p.raw)
        }
        const needle = parsed.text.toLowerCase()
        if (!needle) {
          const rawLow = rawStr.toLowerCase()
          return lines.filter(l => l.toLowerCase().includes(rawLow))
        }
        if (parsed.role) {
          const roleMatched = parsedLines.filter(p => p.role !== null && axRoleMatches(p.role, parsed.role!))
          const roleExact = roleMatched.filter(p => p.label.toLowerCase() === needle)
          if (roleExact.length > 0) return roleExact.map(p => p.raw)
          const roleSub = roleMatched.filter(
            p => p.label.toLowerCase().includes(needle) || p.raw.toLowerCase().includes(needle),
          )
          if (roleSub.length > 0) return roleSub.map(p => p.raw)
          const anyExact = parsedLines.filter(p => p.label.toLowerCase() === needle)
          if (anyExact.length > 0) return anyExact.map(p => p.raw)
        }
        return lines.filter(l => l.toLowerCase().includes(needle))
      }

      const foregroundMatches = (
        meta: {isSelfApp: boolean; foregroundBundleId: string | null; foregroundAppName: string | null},
        expected: string,
      ): boolean => {
        const exp = expected.trim().toLowerCase()
        if (!exp) return false
        const expIsSelf = exp.includes('izumedonabe.iua') || exp === 'com.iua.app' || exp === 'iua'
        if (meta.isSelfApp && !expIsSelf) return false
        const bid = meta.foregroundBundleId?.toLowerCase() ?? ''
        const name = meta.foregroundAppName?.toLowerCase() ?? ''
        const looksLikeBundleId = exp.includes('.') && !/\s/.test(exp)
        if (looksLikeBundleId) {
          if (!bid) return false
          if (bid === exp) return true
          // Allow sideloaded Team-ID suffix (10-char alphanumeric) on exact base bundle ID only.
          if (bid.startsWith(exp + '.')) {
            const suffix = bid.slice(exp.length + 1)
            if (/^[a-z0-9]{10}$/.test(suffix)) return true
          }
          return false
        }
        if (bid && bid === exp) return true
        if (name && (name === exp || name.includes(exp))) return true
        return false
      }

      try {
        ctx.tools.register(defineTool({
          name: 'iua_run_code',
          description:
            '【iPhone 操控统一入口】运行异步 JS 脚本操控本机（内置持久 `iua`、`vars` 与 `inspect(...)`，单轮完成观察→决策→操作）。' +
            '单次预算：最多 16 次底层操作 / 30 秒超时，同一操作连续失败 2 次自动熔断。' +
            '内置操作感知无障碍缓存（2.5s 复用，任何变更操作自动失效）与自应用保护（前台为 IUA 时自动过滤聊天文本）。' +
            'ALL tap(x,y)/drag(x1,y1,x2,y2)/longPress(x,y) coordinates MUST use 0-1000 normalized coordinates (directly reuse @(x,y) from AX tree; NEVER convert to screenshot pixels). ' +
            '建议打开不确定的 App 前先调用 iua.listApps(filter) 获取精确 bundleId，再调用 iua.launchApp(bundleIdOrName, {expectForeground?})。若返回 [FOREGROUND_UNVERIFIED]（常见于微信文章 WebView 等子进程），说明 App 已拉起但前台进程身份未知，请直接原地 getScreenshot() + getAccessibilityTree() 观察当前页，切勿绕回桌面或重复启动。' +
            '常用方法：iua.listApps(filter?)、iua.launchApp(bundleIdOrName, {expectForeground?, timeoutMs?}?)、iua.home({verify?, expectForeground?}?)、' +
            'iua.getAccessibilityTree({maxElements?, filter?, showDiff?, legacyFallback?, fresh?})（仅当返回 AX_DEVICESAPP_UNAVAILABLE 报告当前页不支持 DevicesApp 时才传 legacyFallback: true）、' +
            'iua.find(query, {fresh?, allowSelfApp?}?)、iua.exists(query, {fresh?, allowSelfApp?}?)、' +
            'iua.click(target, {expect?, absent?, verifyChange?, timeoutMs?}?)（target 支持控件文本/编号或 {x, y} 坐标）、' +
            'iua.waitFor(query, {timeoutMs?, intervalMs?, allowSelfApp?}?)、iua.getChanges()、' +
            'iua.getScreenshot({region?}?)（配合 inspect(shot) 传给视觉模型）、iua.focus(target)、' +
            'iua.tap(x, y)、iua.tapBatch(pts)、iua.longPress(x, y, ms?)、iua.drag(x1, y1, x2, y2)、iua.scroll(dir, amount?)、' +
            'iua.typeText(text, {clear?: true}) 先聚焦目标，clear 为 true 时先清空。iua.getTextInputMode() 只读用户配置，不代表键盘已就绪。' +
            'standard（默认）用 HID 输入 ASCII，其他文本用系统剪贴板，可能出现粘贴授权。iuaKeyboard 仅用用户选配的 TapSeek 键盘，未就绪时停止，禁止改用粘贴。' +
            '不要自行修改输入设置或批准权限。已确认目标页面/聊天对象且使用 iuaKeyboard 时，可在同一脚本内连续执行 await iua.typeText(text); await iua.pressKey("enter"); 并截屏验收（省去多一轮调用）；但微信本地搜索等需先看下拉联想的场景不要按回车。结果不明时禁止盲目重发。iua.wait(sec)。',
          parameters: {
            code: {
              type: 'string',
              description: '异步 JavaScript 代码体（可直接写顶层 await，使用 iua、vars 与 inspect(...)）',
              required: true,
            },
          },
          output: {
            schema: {type: 'object', additionalProperties: true},
            render: (_args: any, value: any) => {
              const blocks: any[] = [{type: 'text', text: String(value?.text ?? '')}]
              if (Array.isArray(value?.images)) {
                for (const ref of value.images) {
                  blocks.push({type: 'image', attachment: ref})
                }
              }
              return blocks
            },
          },
          async execute(args: any, runCtx: any) {
            const code = String(args?.code ?? '')
            if (!code.trim()) throw new Error('iua_run_code requires non-empty code')

            const startedAtMs = Date.now()
            const scriptTimeoutMs = DEFAULT_SCRIPT_TIMEOUT_MS
            const parentSignal: AbortSignal | undefined = runCtx?.signal
            const execController = new AbortController()
            const signal = execController.signal
            let timedOut = false

            const onParentAbort = () => {
              if (!execController.signal.aborted) {
                execController.abort(new Error('工具执行已取消'))
              }
            }
            if (parentSignal?.aborted) {
              onParentAbort()
            } else {
              parentSignal?.addEventListener('abort', onParentAbort, {once: true})
            }

            const timeoutTimer = setTimeout(() => {
              timedOut = true
              if (!execController.signal.aborted) {
                execController.abort(new Error(`SCRIPT_TIMEOUT: iua_run_code exceeded ${scriptTimeoutMs}ms limit`))
              }
            }, scriptTimeoutMs)

            const logs: string[] = []
            const inspectedImages: any[] = []
            const ops: Array<{op: string; ok: boolean; ms: number; error?: string}> = []
            const consecutiveOpFailures = new Map<string, number>()
            let succeeded = 0
            let failed = 0
            let lastError: string | null = null
            // Keep current script's observed foreground strictly separate from prior turn's cache so
            // an `unknown` AX surface is never misreported as the previous turn's app.
            let currentForegroundBundleId: string | null = null
            let budgetExceeded = false
            let consecutiveFailureCutoff = false
            let lastObservedAxSig: string | null = null
            let pendingMutatingCheck: {op: string; prevSig: string} | null = null
            let consecutiveNoChangeCount = 0
            let stallDetected = false

            const inspect = (...values: any[]) => {
              for (const v of values) {
                if (v && typeof v === 'object' && v.__iuaImage && v.attachment) {
                  inspectedImages.push(v.attachment)
                  logs.push(JSON.stringify(v.meta ?? {coordinateSpace: '0-1000'}))
                } else if (typeof v === 'string') {
                  logs.push(v)
                } else {
                  try {
                    logs.push(JSON.stringify(v, null, 2))
                  } catch {
                    logs.push(String(v))
                  }
                }
              }
            }

            const throwIfAborted = () => {
              if (signal.aborted) {
                if (timedOut) {
                  throw new Error(`SCRIPT_TIMEOUT: iua_run_code exceeded ${scriptTimeoutMs}ms wall-clock limit`)
                }
                throw new Error('工具执行已取消')
              }
            }

            const sleepMs = (ms: number) =>
              new Promise<void>((resolve, reject) => {
                if (signal.aborted) {
                  reject(
                    timedOut
                      ? new Error(`SCRIPT_TIMEOUT: iua_run_code exceeded ${scriptTimeoutMs}ms wall-clock limit`)
                      : new Error('工具执行已取消'),
                  )
                  return
                }
                const onAbort = () => {
                  clearTimeout(timer)
                  reject(
                    timedOut
                      ? new Error(`SCRIPT_TIMEOUT: iua_run_code exceeded ${scriptTimeoutMs}ms wall-clock limit`)
                      : new Error('工具执行已取消'),
                  )
                }
                const timer = setTimeout(() => {
                  signal.removeEventListener('abort', onAbort)
                  resolve()
                }, Math.max(0, ms))
                signal.addEventListener('abort', onAbort, {once: true})
              })

            const observeAxText = (text: string, opts?: {diffOnly?: boolean; filtered?: boolean}) => {
              const meta = parseAxMeta(text)
              if (meta.foregroundBundleId) {
                currentForegroundBundleId = meta.foregroundBundleId
                sessionLastForegroundBundleId = meta.foregroundBundleId
              } else if (meta.hasForegroundHeader) {
                currentForegroundBundleId = null
              }
              if (opts?.diffOnly) {
                if (pendingMutatingCheck !== null) {
                  if (text.includes('no UI changes')) {
                    consecutiveNoChangeCount += 1
                    if (consecutiveNoChangeCount >= MAX_CONSECUTIVE_NO_CHANGE && !stallDetected) {
                      stallDetected = true
                      logs.push(`[NO_PROGRESS_STALL] ${consecutiveNoChangeCount} consecutive mutating actions produced no UI change.`)
                    }
                  } else {
                    consecutiveNoChangeCount = 0
                  }
                  pendingMutatingCheck = null
                }
                return meta
              }
              if (!opts?.filtered) {
                const sig = computeAxSignature(text)
                if (pendingMutatingCheck !== null) {
                  if (sig === pendingMutatingCheck.prevSig) {
                    consecutiveNoChangeCount += 1
                    if (consecutiveNoChangeCount >= MAX_CONSECUTIVE_NO_CHANGE && !stallDetected) {
                      stallDetected = true
                      logs.push(`[NO_PROGRESS_STALL] ${consecutiveNoChangeCount} consecutive mutating actions produced no UI change.`)
                    }
                  } else {
                    consecutiveNoChangeCount = 0
                  }
                  pendingMutatingCheck = null
                }
                lastObservedAxSig = sig
              }
              return meta
            }

            const call = async (name: string, params: Record<string, any> = {}) => {
              throwIfAborted()
              const priorFails = consecutiveOpFailures.get(name) ?? 0
              if (priorFails >= MAX_CONSECUTIVE_OP_FAILURES) {
                consecutiveFailureCutoff = true
                const cutoffMsg = `CONSECUTIVE_FAILURE_LIMIT: op "${name}" already failed ${priorFails} consecutive times${lastError ? ` (last error: ${lastError})` : ''}`
                lastError = cutoffMsg
                throw new Error(cutoffMsg)
              }
              if (ops.length >= MAX_HOST_OPS) {
                budgetExceeded = true
                const budgetMsg = `BUDGET_EXCEEDED: max ${MAX_HOST_OPS} operations per iua_run_code call`
                lastError = budgetMsg
                throw new Error(budgetMsg)
              }
              const t0 = Date.now()
              try {
                const res = await invokeHostTool(name, params, signal)
                const ms = Math.max(0, Date.now() - t0)
                ops.push({op: name, ok: true, ms})
                succeeded += 1
                consecutiveOpFailures.set(name, 0)
                return res
              } catch (err: any) {
                const ms = Math.max(0, Date.now() - t0)
                const msg = String(err?.message ?? err)
                ops.push({op: name, ok: false, ms, error: msg})
                failed += 1
                lastError = msg
                const failStreak = (consecutiveOpFailures.get(name) ?? 0) + 1
                consecutiveOpFailures.set(name, failStreak)
                if (failStreak >= MAX_CONSECUTIVE_OP_FAILURES) {
                  consecutiveFailureCutoff = true
                  const cutoffMsg = `CONSECUTIVE_FAILURE_LIMIT: op "${name}" failed ${failStreak} consecutive times (last error: ${msg})`
                  lastError = cutoffMsg
                  throw new Error(cutoffMsg)
                }
                throw err
              }
            }

            const STALL_TRACKED_OPS = new Set([
              'screen_ax_activate',
              'screen_tap',
              'screen_tap_batch',
              'screen_long_press',
            ])

            const callMutating = async (name: string, params: Record<string, any> = {}) => {
              const prevSig = lastObservedAxSig
              try {
                const res = await call(name, params)
                if (STALL_TRACKED_OPS.has(name) && prevSig !== null) {
                  pendingMutatingCheck = {op: name, prevSig}
                } else {
                  pendingMutatingCheck = null
                  consecutiveNoChangeCount = 0
                }
                return res
              } finally {
                invalidateAxCache()
              }
            }

            const iua = {
              async getCapabilities() {
                return {
                  platform: 'ios',
                  accessibility: config.enableIUARunner === true || hostToolNames.has('screen_ax_tree'),
                  screenshots: config.enableIUARunner === true || hostToolNames.has('screen_capture'),
                  coordinateSpace: '0-1000',
                  limits: {
                    maxOperations: MAX_HOST_OPS,
                    timeoutMs: scriptTimeoutMs,
                    consecutiveFailureCutoff: MAX_CONSECUTIVE_OP_FAILURES,
                  },
                  methods: [
                    'getCapabilities', 'listApps', 'findApps', 'launchApp',
                    'getAccessibilityTree', 'find', 'exists', 'click', 'waitFor', 'getChanges',
                    'invoke', 'focus', 'getScreenshot',
                    'tap', 'tapBatch', 'longPress', 'drag', 'scroll', 'getTextInputMode', 'typeText', 'pressKey', 'home', 'wait',
                  ],
                }
              },
              async listApps(filter?: string) {
                return (await call('app_list', filter ? {filter} : {})).text
              },
              async findApps(query?: string) {
                return (await call('app_list', query ? {filter: query} : {})).text
              },
              async launchApp(
                bundleId: string,
                opts?: {expectForeground?: string | boolean; timeoutMs?: number; strict?: boolean},
              ) {
                const target = String(bundleId)
                const resText = (await callMutating('app_launch', {bundle_id: target})).text
                if (opts?.expectForeground) {
                  const expected =
                    typeof opts.expectForeground === 'string' && opts.expectForeground.trim().length > 0
                      ? opts.expectForeground.trim()
                      : target.trim()
                  const timeoutMs = Math.max(200, Number(opts.timeoutMs ?? 4000))
                  const deadline = Date.now() + timeoutMs
                  await sleepMs(Math.min(250, timeoutMs))
                  let delayMs = 150
                  let lastActual = 'unknown'
                  let lastSelf = false
                  let lastBundleId: string | null = null
                  let lastAppName: string | null = null
                  let lastPid: number | null = null
                  while (true) {
                    const tree = await iua.getAccessibilityTree({fresh: true, maxElements: 12})
                    const meta = parseAxMeta(tree)
                    lastSelf = meta.isSelfApp
                    lastBundleId = meta.foregroundBundleId
                    lastAppName = meta.foregroundAppName
                    lastPid = meta.foregroundPid
                    lastActual = lastBundleId ?? lastAppName ?? 'unknown'
                    if (foregroundMatches(meta, expected)) {
                      return `${resText}\n[foreground verified: ${lastActual}]`
                    }
                    const remaining = deadline - Date.now()
                    if (remaining <= 0) {
                      if (!lastSelf && lastBundleId === null && lastAppName === null) {
                        const pidNote = lastPid ? ` (pid=${lastPid})` : ''
                        if (opts?.strict === true) {
                          const errMsg = `FOREGROUND_UNVERIFIED: launched "${target}", but foreground is unknown${pidNote}`
                          lastError = errMsg
                          throw new Error(errMsg)
                        }
                        return `${resText}\n[FOREGROUND_UNVERIFIED: CoreDevice launched "${target}", but current screen process is unknown${pidNote} (often an in-app WebView/sub-process). Do NOT go Home or relaunch; call getScreenshot() + getAccessibilityTree() to inspect the current screen before tapping or typing.]`
                      }
                      const errMsg = `LAUNCH_VERIFY_FAILED: expected foreground "${expected}", got "${lastActual}"${lastSelf ? ' (SELF_APP_FOREGROUND)' : ''}`
                      lastError = errMsg
                      throw new Error(errMsg)
                    }
                    await sleepMs(Math.min(delayMs, remaining))
                    delayMs = Math.min(350, delayMs * 2)
                  }
                }
                return resText
              },
              async getAccessibilityTree(opts?: {
                maxElements?: number
                filter?: string
                showDiff?: boolean
                showVisuals?: boolean
                legacyFallback?: boolean
                fresh?: boolean
              }) {
                const canUseCache =
                  opts?.fresh !== true &&
                  !opts?.showDiff &&
                  !opts?.showVisuals &&
                  !opts?.legacyFallback &&
                  opts?.maxElements == null &&
                  !opts?.filter
                if (canUseCache && isAxCacheWarm(false)) {
                  return axCache!.text
                }
                const p: Record<string, any> = {}
                if (opts?.maxElements != null) p.max_elements = opts.maxElements
                if (opts?.filter) p.filter = opts.filter
                if (opts?.showDiff) p.diff_only = true
                if (opts?.showVisuals) p.show_visuals = true
                if (opts?.legacyFallback) p.legacy_fallback = true
                const text = (await call('screen_ax_tree', p)).text
                const isUnavailable = text.includes('AX_DEVICESAPP_UNAVAILABLE')
                observeAxText(text, {
                  diffOnly: Boolean(opts?.showDiff),
                  filtered: Boolean(opts?.filter) || isUnavailable,
                })
                if (isUnavailable) {
                  invalidateAxCache()
                } else if (!opts?.showDiff) {
                  axCache = {text, fetchedAtMs: Date.now(), filtered: Boolean(opts?.filter)}
                }
                return text
              },
              async find(query: string | RegExp, opts?: {fresh?: boolean; maxElements?: number; allowSelfApp?: boolean}) {
                const tree =
                  opts?.fresh !== true && opts?.maxElements == null && isAxCacheWarm(false)
                    ? axCache!.text
                    : await iua.getAccessibilityTree({fresh: true, maxElements: opts?.maxElements})
                const meta = parseAxMeta(tree)
                if (meta.isSelfApp && opts?.allowSelfApp !== true) {
                  return []
                }
                return matchTreeLines(tree, query)
              },
              async exists(query: string | RegExp, opts?: {fresh?: boolean; allowSelfApp?: boolean}) {
                const matches = await iua.find(query, opts)
                return matches.length > 0
              },
              async getChanges() {
                const text = (await call('screen_ax_tree', {diff_only: true})).text
                observeAxText(text, {diffOnly: true})
                axCache = {text, fetchedAtMs: Date.now(), filtered: true}
                return text
              },
              async click(
                target: number | string | {x: number; y: number},
                opts?: {
                  verifyChange?: boolean
                  expect?: string | RegExp
                  absent?: string | RegExp
                  timeoutMs?: number
                  allowSelfApp?: boolean
                },
              ) {
                const isCoordTarget =
                  target !== null &&
                  typeof target === 'object' &&
                  typeof (target as any).x === 'number' &&
                  typeof (target as any).y === 'number' &&
                  Number.isFinite((target as any).x) &&
                  Number.isFinite((target as any).y)

                let resText: string
                let targetLabel: string
                if (isCoordTarget) {
                  const pt = target as {x: number; y: number}
                  targetLabel = `(${pt.x}, ${pt.y})`
                  resText = await iua.tap(pt.x, pt.y)
                } else {
                  const priorActivateFails = consecutiveOpFailures.get('screen_ax_activate') ?? 0
                  if (priorActivateFails >= MAX_CONSECUTIVE_OP_FAILURES) {
                    consecutiveFailureCutoff = true
                    const cutoffMsg = `CONSECUTIVE_FAILURE_LIMIT: op "screen_ax_activate" already failed ${priorActivateFails} consecutive times${lastError ? ` (last error: ${lastError})` : ''}`
                    lastError = cutoffMsg
                    throw new Error(cutoffMsg)
                  }
                  targetLabel = String(target)
                  const p = formatHostAxTarget(target as number | string)
                  if (typeof p.query === 'string' && !isAxCacheWarm(true)) {
                    await iua.getAccessibilityTree({fresh: true})
                  }
                  resText = (await callMutating('screen_ax_activate', p)).text
                }

                if (opts?.expect !== undefined || opts?.absent !== undefined) {
                  const timeoutMs = Math.max(100, Number(opts.timeoutMs ?? 2500))
                  const deadline = Date.now() + timeoutMs
                  let delayMs = 60
                  await sleepMs(Math.min(delayMs, timeoutMs))
                  while (true) {
                    const tree = await iua.getAccessibilityTree({fresh: true})
                    const meta = parseAxMeta(tree)
                    const blockedBySelf = meta.isSelfApp && opts?.allowSelfApp !== true
                    const expectOk =
                      opts?.expect === undefined
                        ? true
                        : (!blockedBySelf && matchTreeLines(tree, opts.expect).length > 0)
                    const absentOk =
                      opts?.absent === undefined
                        ? true
                        : (!blockedBySelf && matchTreeLines(tree, opts.absent).length === 0)
                    if (expectOk && absentOk) {
                      resText = `${resText}\n[verified]`
                      break
                    }
                    const remaining = deadline - Date.now()
                    if (remaining <= 0) {
                      const reasons: string[] = []
                      if (!expectOk) reasons.push(`expected "${String(opts?.expect)}" not found`)
                      if (!absentOk) reasons.push(`expected "${String(opts?.absent)}" to be absent`)
                      if (blockedBySelf) reasons.push('SELF_APP_FOREGROUND')
                      const errMsg = `CLICK_ASSERT_FAILED: ${reasons.join('; ')} after clicking "${targetLabel}" (${timeoutMs}ms)`
                      lastError = errMsg
                      throw new Error(errMsg)
                    }
                    delayMs = Math.min(250, delayMs * 2)
                    await sleepMs(Math.min(delayMs, remaining))
                  }
                }

                if (opts?.verifyChange === true) {
                  await sleepMs(250)
                  const diff = await iua.getChanges()
                  if (diff) {
                    resText = `${resText}\n[diff]\n${diff}`
                  }
                }
                return resText
              },
              async waitFor(
                query: string | RegExp,
                opts?: {timeoutMs?: number; intervalMs?: number; maxElements?: number; allowSelfApp?: boolean},
              ) {
                const timeoutMs = Math.max(0, Number(opts?.timeoutMs ?? 5000))
                const intervalMs = Math.max(50, Number(opts?.intervalMs ?? 350))
                const deadline = Date.now() + timeoutMs
                let lastWasSelfApp = false
                while (true) {
                  const tree = await iua.getAccessibilityTree({fresh: true, maxElements: opts?.maxElements})
                  const meta = parseAxMeta(tree)
                  if (meta.isSelfApp && opts?.allowSelfApp !== true) {
                    lastWasSelfApp = true
                  } else {
                    lastWasSelfApp = false
                    const matches = matchTreeLines(tree, query)
                    if (matches.length > 0) {
                      return {found: true, matches}
                    }
                  }
                  const remaining = deadline - Date.now()
                  if (remaining <= 0) {
                    return lastWasSelfApp
                      ? {found: false, reason: 'SELF_APP_FOREGROUND'}
                      : {found: false}
                  }
                  await sleepMs(Math.min(intervalMs, remaining))
                }
              },
              async invoke(
                target: number | string | {x: number; y: number},
                opts?: {
                  verifyChange?: boolean
                  expect?: string | RegExp
                  absent?: string | RegExp
                  timeoutMs?: number
                  allowSelfApp?: boolean
                },
              ) {
                return await iua.click(target, opts)
              },
              async focus(target: number | string, showVisuals = true) {
                const p = formatHostAxTarget(target)
                p.show_visuals = showVisuals
                return (await call('screen_focus', p)).text
              },
              async getScreenshot(opts?: {region?: number[]}) {
                const p = opts?.region ? {region: opts.region} : {}
                const res = await call('screen_capture', p)
                let meta: any = {raw: res.text}
                try { meta = JSON.parse(res.text) } catch {}
                return {
                  __iuaImage: true,
                  attachment: res.images[0] ?? null,
                  coordinateSpace: '0-1000',
                  meta,
                }
              },
              async tap(x: number, y: number) {
                return (await callMutating('screen_tap', {x, y})).text
              },
              async tapBatch(points: [number, number][]) {
                return (await callMutating('screen_tap_batch', {points})).text
              },
              async longPress(x: number, y: number, durationMs = 650) {
                return (await callMutating('screen_long_press', {x, y, duration_ms: durationMs})).text
              },
              async drag(x1: number, y1: number, x2: number, y2: number) {
                return (await callMutating('screen_drag', {x1, y1, x2, y2})).text
              },
              async scroll(direction: string, amount = 0.45) {
                return (await callMutating('screen_scroll', {direction, amount})).text
              },
              async getTextInputMode() {
                const mode = (await call('screen_text_input_mode')).text
                if (mode !== 'standard' && mode !== 'iuaKeyboard') throw new Error('无法确认文本输入模式')
                return mode
              },
              async typeText(text: string, opts?: {clear?: boolean}) {
                const p: Record<string, any> = {text: String(text)}
                if (opts?.clear) p.clear = true
                return (await callMutating('screen_type', p)).text
              },
              async pressKey(key: string) {
                return (await callMutating('screen_press_key', {key: String(key)})).text
              },
              async home(opts?: {verify?: boolean; expectForeground?: string; timeoutMs?: number}) {
                const prevFg = currentForegroundBundleId ?? sessionLastForegroundBundleId
                let resText = (await callMutating('screen_home', {})).text
                const shouldVerify = opts?.verify !== false || Boolean(opts?.expectForeground)
                if (shouldVerify) {
                  const timeoutMs = Math.max(350, Number(opts?.timeoutMs ?? 2000))
                  const deadline = Date.now() + timeoutMs
                  await sleepMs(350)
                  while (true) {
                    const tree = await iua.getAccessibilityTree({fresh: true})
                    const meta = parseAxMeta(tree)
                    const currentFg = meta.foregroundBundleId
                    if (opts?.expectForeground) {
                      if (foregroundMatches(meta, opts.expectForeground)) {
                        resText = `${resText}\n[foreground: ${currentFg ?? meta.foregroundAppName ?? 'matched'}]`
                        break
                      }
                      const remaining = deadline - Date.now()
                      if (remaining <= 0) {
                        const errMsg = `HOME_VERIFY_FAILED: expected foreground "${opts.expectForeground}", got "${currentFg ?? meta.foregroundAppName ?? 'unknown'}"`
                        lastError = errMsg
                        throw new Error(errMsg)
                      }
                      await sleepMs(Math.min(300, remaining))
                    } else if (
                      prevFg &&
                      prevFg.toLowerCase() !== 'com.apple.springboard' &&
                      currentFg &&
                      currentFg.toLowerCase() === prevFg.toLowerCase()
                    ) {
                      const remaining = deadline - Date.now()
                      if (remaining <= 0) {
                        const errMsg = `HOME_VERIFY_FAILED: foreground remained on "${prevFg}" after screen_home`
                        lastError = errMsg
                        throw new Error(errMsg)
                      }
                      await sleepMs(Math.min(300, remaining))
                    } else {
                      if (currentFg) {
                        resText = `${resText}\n[foreground: ${currentFg}]`
                      }
                      break
                    }
                  }
                }
                return resText
              },
              async wait(seconds: number) {
                return (await call('screen_wait', {seconds, observe: 'none'})).text
              },
            }

            let scriptErr: any = null
            try {
              const AsyncFn = Object.getPrototypeOf(async function () {}).constructor
              const fn = new AsyncFn('iua', 'inspect', 'vars', code)
              const abortPromise = new Promise<never>((_resolve, reject) => {
                if (signal.aborted) {
                  reject(
                    timedOut
                      ? new Error(`SCRIPT_TIMEOUT: iua_run_code exceeded ${scriptTimeoutMs}ms wall-clock limit`)
                      : new Error('工具执行已取消'),
                  )
                  return
                }
                signal.addEventListener(
                  'abort',
                  () => {
                    reject(
                      timedOut
                        ? new Error(`SCRIPT_TIMEOUT: iua_run_code exceeded ${scriptTimeoutMs}ms wall-clock limit`)
                        : new Error('工具执行已取消'),
                    )
                  },
                  {once: true},
                )
              })
              const ret = await Promise.race([fn(iua, inspect, iuaVars), abortPromise])
              if (ret !== undefined) {
                inspect(ret)
              }
            } catch (err: any) {
              scriptErr = err
              const msg = String(err?.message ?? err)
              if (msg) lastError = msg
            } finally {
              clearTimeout(timeoutTimer)
              parentSignal?.removeEventListener('abort', onParentAbort)
            }

            const allOpsFailed = ops.length > 0 && succeeded === 0
            const status: 'ok' | 'partial' | 'failed' =
              scriptErr !== null || allOpsFailed || timedOut || signal.aborted
                ? 'failed'
                : failed > 0 && succeeded > 0
                  ? 'partial'
                  : 'ok'

            const summaryObj: Record<string, any> = {
              status,
              durationMs: Math.max(0, Date.now() - startedAtMs),
              operations: ops.length,
              succeeded,
              failed,
              lastError,
              foreground: currentForegroundBundleId,
            }
            if (stallDetected) summaryObj.stall = 'NO_PROGRESS_STALL'
            if (budgetExceeded) summaryObj.budgetExceeded = true
            if (consecutiveFailureCutoff) summaryObj.cutoff = 'CONSECUTIVE_FAILURE_LIMIT'
            if (timedOut) summaryObj.timedOut = true

            const summaryLine = `[IUA_SUMMARY] ${JSON.stringify(summaryObj)}`

            if (scriptErr !== null || allOpsFailed) {
              const parts: string[] = []
              if (scriptErr !== null) {
                parts.push(String(scriptErr?.message ?? scriptErr))
              } else {
                parts.push(
                  `iua_run_code failed: all ${ops.length} operation(s) failed${lastError ? ` (lastError: ${lastError})` : ''}`,
                )
              }
              if (logs.length > 0) {
                parts.push(logs.join('\n'))
              }
              parts.push(summaryLine)
              throw new Error(parts.join('\n'))
            }

            const body = logs.length > 0 ? logs.join('\n') : 'iua_run_code completed (no inspect output).'
            return {text: `${body}\n${summaryLine}`, images: inspectedImages}
          },
        }))
      } catch (err: any) {
        emitHarnessEvent({type: 'tool_register_error', name: 'iua_run_code', message: String(err?.message ?? err)})
      }
    }

    const agentOptions: any = {
      provider: config.provider || '',
      model: config.model || '',
    }
    if (config.reasoningEffort) agentOptions.reasoningEffort = config.reasoningEffort

    const sid = SessionId(config.sessionId)
    let handle: any
    let resumedFromDisk = false
    const existingDiskStat = persistence ? await persistence.stat(sid) : undefined
    if (existingDiskStat !== undefined) {
      // Native upstream DSH resume: opens `<id>.jsonl` for write, truncates any torn tail,
      // runs upstream `interruptedTurnClosers`, appends recovery closers to disk, and resumes!
      handle = await ctx.agents.resume({
        resumeSessionId: sid,
        agentOptions,
      })
      resumedFromDisk = true
    } else if (Array.isArray(config.seedEvents) && config.seedEvents.length > 0) {
      const dataOpts: any = {seed: config.seedEvents}
      if (typeof config.inheritedEventCount === 'number' && config.inheritedEventCount > 0) {
        dataOpts.inheritedEventCount = SessionLogOffset(config.inheritedEventCount)
      }
      const data = await ctx.sessionData.create(
        sid,
        config.isSeeded ? {isSeeded: true} : undefined,
        dataOpts,
      )
      handle = await ctx.agents.createFromData(data, {agentOptions})
    } else {
      handle = await ctx.agents.create({
        sessionId: sid,
        agentOptions,
      })
    }
    state.handle = handle
    const agent = handle.agent

    // Apply initial permission preset if provided
    if (typeof config.permissionPreset === 'string' && config.permissionPreset) {
      try {
        const pp: any = ctx.get('permissionPresets')
        if (pp && pp.names.includes(config.permissionPreset)) {
          pp.setPreset({sessionId: agent.session.id, preset: config.permissionPreset})
        }
      } catch {}
    }

    ctx.on('agent/status', ({agent: a, status}: any) => {
      if (a === agent) emitHarnessEvent({type: 'status', status})
    })
    ctx.on('agent/assistant-stream', ({agent: a, frame}: any) => {
      if (a === agent) emitHarnessEvent({type: 'stream', frame})
    })
    ctx.on('session/event', (session: any, event: any) => {
      if (session === agent.session) {
        emitHarnessEvent({type: 'session_event', event})
        if (event.type === 'session/title' && typeof event.data?.title === 'string' && event.data.title) {
          emitHarnessEvent({type: 'session_title', title: event.data.title})
        }
        if (
          event.type === 'todo/write' ||
          event.type === 'plan/mode' ||
          event.type === 'permission/preset' ||
          event.type === 'approval/policy' ||
          event.type === 'goal/change' ||
          event.type === 'command/done' ||
          event.type === 'turn/end' ||
          event.type === 'assistant/message'
        ) {
          emitHarnessEvent({type: 'projections', projections: collectProjections(state)})
        }
      }
    })
    ctx.on('agent/error', ({agent: a, turn, step, error}: any) => {
      if (a === agent) {
        emitHarnessEvent({type: 'error', turn, step, message: String(error?.message ?? error)})
      }
    })

    globalThis.__dshActive = state
    const projections = collectProjections(state)
    const plugins = serializePlugins(state)
    emitHarnessEvent({
      type: 'ready',
      sessionId: agent.id,
      commit: UPSTREAM,
      eventCount: agent.session.snapshotEvents().length,
      resumedFromDisk,
      projections,
      plugins,
    })
    return JSON.stringify({sessionId: agent.id, commit: UPSTREAM, projections, plugins})
  },

  followup(text: string, imagesJson?: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) throw new Error('No active harness session')
    const content: any[] = []
    if (text) content.push({type: 'text', text})
    for (const ref of storeAttachedImages(state, imagesJson)) {
      content.push({type: 'image', attachment: ref})
    }
    if (content.length === 0) return
    state.handle.agent.followup(createUserMessage({
      content,
      source: {kind: 'user'},
    }))
  },

  configureProviders(providersJson: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return
    const list = JSON.parse(providersJson || '[]')
    if (Array.isArray(list) && typeof (state as any).applyProviders === 'function') {
      ;(state as any).applyProviders(list)
    }
  },

  async discoverModels(requestJson: string) {
    const req = JSON.parse(requestJson || '{}')
    const protocol = String(req.apiProtocol || 'openai-completions')
    const baseURL = String(req.baseURL || '').trim().replace(/\/+$/, '')
    const apiKey = String(req.apiKey || '').trim()
    if (protocol === 'deepseek-messages') {
      const opts = resolveAdapterOptions({ baseURL: baseURL || undefined })
      const listing = await requestModelListing({
        baseURL: opts.baseURL,
        headers: apiKey ? { Authorization: `Bearer ${apiKey}` } : {},
        timeoutMs: 20000,
      })
      return JSON.stringify(listing.models.map((m: any) => ({
        id: m.id,
        name: m.name || m.id,
        contextWindow: m.contextWindow,
      })))
    }
    const discovered = await piAiDiscoverModels({
      baseURL: baseURL || undefined,
      api: protocol,
      apiKey: apiKey || undefined,
    })
    return JSON.stringify(discovered.map((m: any) => ({
      id: m.id,
      name: m.name || m.id,
      contextWindow: m.contextWindow,
    })))
  },

  steer(text: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) throw new Error('No active harness session')
    state.handle.agent.steer(createUserMessage({
      content: [{type: 'text', text}],
      source: {kind: 'user'},
    }))
  },

  cancel() {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return
    state.handle.agent.cancel({kind: 'user'})
  },

  selectModel(provider: string, model: string, reasoningEffort?: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return
    const sel: any = {provider, model}
    if (reasoningEffort) sel.reasoningEffort = reasoningEffort
    state.handle.agent.model.select(sel)
  },

  setWorkspaceContext(text: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (state) state.workspaceContext = text
  },

  listCommands() {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return '[]'
    const cmds: any = state.ctx.get('commands')
    return JSON.stringify(cmds ? cmds.list(state.handle.agent) : [])
  },

  async runCommand(line: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return JSON.stringify({kind: 'error', text: 'No active harness session'})
    const cmds: any = state.ctx.get('commands')
    if (!cmds) return JSON.stringify({kind: 'error', text: 'Commands plugin unavailable'})
    const ac = new AbortController()
    const exec = await cmds.execute(state.handle.agent, line, [], ac.signal)
    emitHarnessEvent({type: 'projections', projections: collectProjections(state)})
    if (!exec) return JSON.stringify({kind: 'unmatched'})
    return JSON.stringify(exec.result)
  },

  setPermissionPreset(presetName: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return JSON.stringify({ok: false, error: 'no session'})
    const pp: any = state.ctx.get('permissionPresets')
    if (!pp) return JSON.stringify({ok: false, error: 'permissionPresets unavailable'})
    try {
      const sel = pp.setPreset({sessionId: state.handle.agent.session.id, preset: presetName})
      emitHarnessEvent({type: 'projections', projections: collectProjections(state)})
      return JSON.stringify({ok: true, selection: sel})
    } catch (e: any) {
      return JSON.stringify({ok: false, error: String(e?.message ?? e)})
    }
  },

  listPlugins() {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return '[]'
    return JSON.stringify(serializePlugins(state))
  },

  async setPluginEnabled(id: string, enabled: boolean) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return JSON.stringify({ok: false, error: 'no session'})
    const entry = OPTIONAL_PLUGINS.find(p => p.id === id)
    if (!entry) return JSON.stringify({ok: false, error: `unknown plugin ${id}`})
    const existing = state.pluginForks.get(id)
    if (enabled && !existing) {
      try {
        const forks = entry.mount(state.ctx)
        for (const f of forks) {
          if (f) await f
        }
        await Promise.resolve()
        state.pluginForks.set(id, forks)
      } catch (e: any) {
        return JSON.stringify({ok: false, error: String(e?.message ?? e)})
      }
    } else if (!enabled && existing) {
      for (const f of existing) {
        try { await f.dispose() } catch {}
      }
      state.pluginForks.delete(id)
    }
    const projections = collectProjections(state)
    const plugins = serializePlugins(state)
    emitHarnessEvent({type: 'projections', projections})
    emitHarnessEvent({type: 'plugins_changed', plugins})
    return JSON.stringify({ok: true, plugins, projections})
  },

  resolveApproval(id: string, outcome: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    const pending = state?.approvals.get(id)
    if (!pending) return
    pending.resolve(outcome)
  },

  resolveQuestion(id: string, answerJson: string, cancelled = false) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    const pending = state?.questions.get(id)
    if (!pending) return
    if (cancelled) {
      pending.reject(new Error('用户取消了提问'))
    } else {
      pending.resolve(JSON.parse(answerJson))
    }
  },

  listSkills() {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    const svc: any = state?.ctx?.get('skills')
    if (!svc || typeof svc.list !== 'function') return '[]'
    try {
      return JSON.stringify(svc.list({scope: state?.handle?.agent}))
    } catch {
      return '[]'
    }
  },

  registerSkills(skillsJson: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return '[]'
    const svc: any = state.ctx.get('skills')
    if (!svc || typeof svc.register !== 'function') return '[]'
    for (const d of state.skillDisposers) { try { d() } catch {} }
    state.skillDisposers = []
    const items = JSON.parse(skillsJson)
    if (Array.isArray(items)) {
      for (const item of items) {
        if (!item?.name || !item?.content) continue
        try {
          const dispose = svc.register({
            name: String(item.name),
            description: String(item.description ?? item.name),
            source: 'runtime',
            content: String(item.content),
          })
          if (typeof dispose === 'function') state.skillDisposers.push(dispose)
        } catch {}
      }
    }
    return this.listSkills()
  },

  projections() {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return '{}'
    return JSON.stringify(collectProjections(state))
  },

  resolveTool(toolRunId: string, outputText: string, isError: boolean, imagesJson?: string) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    const pending = state?.tools.get(toolRunId)
    if (!pending) return
    if (isError) {
      pending.reject(new Error(outputText || '工具执行失败'))
    } else {
      const images = state ? storeAttachedImages(state, imagesJson) : []
      pending.resolve({text: outputText, images})
    }
  },

  snapshot() {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return '{}'
    const agent = state.handle.agent
    return JSON.stringify({
      sessionId: agent.id,
      status: agent.status,
      modelSelection: agent.model.current(),
      events: agent.session.snapshotEvents(),
    })
  },

  forkSeed(boundarySeq?: number) {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    if (!state) return '{}'
    const events = state.handle.agent.session.snapshotEvents()
    if (events.length === 0) return JSON.stringify({seedEvents: [], inheritedEventCount: 0})
    const maxSeq = events[events.length - 1].seq
    const target = typeof boundarySeq === 'number' && boundarySeq >= 0 && boundarySeq <= maxSeq
      ? boundarySeq : maxSeq
    const seedEvents = buildForkSeed(events, SessionSeq(target))
    return JSON.stringify({seedEvents, inheritedEventCount: target + 1})
  },

  async dispose() {
    const state: ActiveHarness | undefined = globalThis.__dshActive
    globalThis.__dshActive = undefined
    if (state) {
      await state.handle.dispose()
      try { await state.ctx.stop() } catch {}
    }
  },
}
