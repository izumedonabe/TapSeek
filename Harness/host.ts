// Minimal pure-JS shims for node:* builtins referenced by upstream DeepSeek Harness plugins in JSC.

// ── node:async_hooks ──────────────────────────────────────────────────────────
export class AsyncLocalStorage<T> {
  private frames: { value: T }[] = []
  getStore() { return this.frames.at(-1)?.value }
  run(value: T, operation: () => any) {
    const frame = { value }
    this.frames.push(frame)
    const pop = () => { if (this.frames.pop() !== frame) throw Error('Overlapping initiators') }
    let result
    try { result = operation() } catch (e) { pop(); throw e }
    if (isPromise(result)) return result.finally(pop)
    pop()
    return result
  }
  disable() { this.frames = [] }
}

// ── node:crypto ───────────────────────────────────────────────────────────────
export const randomUUID = () => (globalThis as any).hostUUID()

export function randomBytes(size: number): Buffer {
  const b = Buffer.alloc(size)
  globalThis.crypto.getRandomValues(b)
  return b
}

export function createHash(alg: string) {
  const chunks: Uint8Array[] = []
  return {
    update(data: string | Uint8Array) {
      if (typeof data === 'string') chunks.push(new TextEncoder().encode(data))
      else chunks.push(new Uint8Array(data.buffer, data.byteOffset, data.byteLength))
      return this
    },
    digest(enc?: string): any {
      const merged = Buffer.concat(chunks)
      if (typeof (globalThis as any).hostSha256Hex === 'function' && alg.toLowerCase().replace('-', '') === 'sha256') {
        const hex: string = (globalThis as any).hostSha256Hex(merged.toString('base64'))
        return enc === 'hex' || enc === undefined ? hex : Buffer.from(hex, 'hex')
      }
      // Deterministic 256-bit fallback when hostSha256Hex is unbound (offline probe)
      let h1 = 0xdeadbeef ^ merged.length, h2 = 0x41c6ce57 ^ merged.length
      for (let i = 0; i < merged.length; i++) {
        h1 = Math.imul(h1 ^ merged[i], 2654435761)
        h2 = Math.imul(h2 ^ merged[i], 1597334677)
      }
      const hex = ((h2 >>> 0).toString(16).padStart(8, '0') + (h1 >>> 0).toString(16).padStart(8, '0')).repeat(4)
      return enc === 'hex' || enc === undefined ? hex : Buffer.from(hex, 'hex')
    },
  }
}

// ── node:util & node:util/types ───────────────────────────────────────────────
export const isPromise = (v: unknown): v is Promise<unknown> => v instanceof Promise

export function isDeepStrictEqual(a: unknown, b: unknown, seen = new Map<unknown, unknown>()): boolean {
  if (Object.is(a, b)) return true
  if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') return false
  if (Object.getPrototypeOf(a) !== Object.getPrototypeOf(b)) return false
  if (a instanceof Date && b instanceof Date) return Object.is(a.getTime(), b.getTime())
  if (a instanceof RegExp && b instanceof RegExp) return a.source === b.source && a.flags === b.flags
  if (seen.get(a) === b) return true
  seen.set(a, b)
  if (Array.isArray(a) && Array.isArray(b)) {
    if (a.length !== b.length) return false
    for (let i = 0; i < a.length; i++) {
      if (!isDeepStrictEqual(a[i], b[i], seen)) return false
    }
    return true
  }
  if (a instanceof Set && b instanceof Set) {
    if (a.size !== b.size) return false
    for (const v of a) if (!b.has(v)) return false
    return true
  }
  if (a instanceof Map && b instanceof Map) {
    if (a.size !== b.size) return false
    for (const [k, v] of a) {
      if (!b.has(k) || !isDeepStrictEqual(v, b.get(k), seen)) return false
    }
    return true
  }
  const ka = Object.keys(a as Record<string, unknown>)
  const kb = Object.keys(b as Record<string, unknown>)
  if (ka.length !== kb.length) return false
  for (const k of ka) {
    if (!Object.prototype.hasOwnProperty.call(b, k)) return false
    if (!isDeepStrictEqual((a as any)[k], (b as any)[k], seen)) return false
  }
  return true
}

export function inspect(v: unknown): string {
  if (typeof v === 'string') return JSON.stringify(v)
  try { return JSON.stringify(v) } catch { return String(v) }
}

export function format(...args: unknown[]): string {
  return args.map(a => typeof a === 'string' ? a : inspect(a)).join(' ')
}

// ── node:events ───────────────────────────────────────────────────────────────
export function once(target: any, event: string): Promise<any[]> {
  return new Promise((resolve) => {
    if (event === 'abort' && target?.aborted) {
      resolve([{ target, type: 'abort' }])
      return
    }
    const handler = (...args: any[]) => {
      if (typeof target?.removeEventListener === 'function') {
        target.removeEventListener(event, handler)
      } else if (typeof target?.off === 'function') {
        target.off(event, handler)
      }
      resolve(args)
    }
    if (typeof target?.addEventListener === 'function') {
      target.addEventListener(event, handler, { once: true })
    } else if (typeof target?.once === 'function') {
      target.once(event, handler)
    }
  })
}

export function addAbortListener(signal: AbortSignal, listener: (ev: any) => void) {
  if (signal.aborted) {
    Promise.resolve().then(() => listener({ target: signal, type: 'abort' }))
    return { [Symbol.dispose]() {} }
  }
  signal.addEventListener('abort', listener, { once: true })
  return {
    [Symbol.dispose]() {
      signal.removeEventListener('abort', listener)
    },
  }
}

// ── node:path ─────────────────────────────────────────────────────────────────
export const sep = '/'
export const isAbsolute = (p: string) => p.startsWith('/')

export function normalize(p: string): string {
  if (!p) return '.'
  const abs = p.startsWith('/')
  const parts = p.split('/').filter(Boolean)
  const out: string[] = []
  for (const part of parts) {
    if (part === '.') continue
    if (part === '..') {
      if (out.length > 0 && out[out.length - 1] !== '..') out.pop()
      else if (!abs) out.push('..')
    } else {
      out.push(part)
    }
  }
  const joined = out.join('/')
  return abs ? '/' + joined : (joined || '.')
}

export function join(...parts: string[]): string {
  return normalize(parts.filter(Boolean).join('/'))
}

export function resolve(...parts: string[]): string {
  let resolved = ''
  for (let i = parts.length - 1; i >= 0; i--) {
    const p = parts[i]
    if (!p) continue
    resolved = resolved ? `${p}/${resolved}` : p
    if (p.startsWith('/')) break
  }
  if (!resolved.startsWith('/')) {
    const cwd = (globalThis as any).process?.cwd?.() || '/workspace'
    resolved = `${cwd}/${resolved}`
  }
  return normalize(resolved)
}

export function dirname(p: string): string {
  const n = normalize(p)
  if (n === '/') return '/'
  const idx = n.lastIndexOf('/')
  if (idx < 0) return '.'
  return idx === 0 ? '/' : n.slice(0, idx)
}

export function basename(p: string, ext?: string): string {
  const n = normalize(p)
  if (n === '/') return ''
  const idx = n.lastIndexOf('/')
  let base = idx >= 0 ? n.slice(idx + 1) : n
  if (ext && base.endsWith(ext)) base = base.slice(0, -ext.length)
  return base
}

export function extname(p: string): string {
  const b = basename(p)
  const idx = b.lastIndexOf('.')
  return idx > 0 ? b.slice(idx) : ''
}

export function relative(from: string, to: string): string {
  const f = resolve(from).split('/').filter(Boolean)
  const t = resolve(to).split('/').filter(Boolean)
  let i = 0
  while (i < f.length && i < t.length && f[i] === t[i]) i++
  return [...Array(f.length - i).fill('..'), ...t.slice(i)].join('/') || '.'
}

export const posix = { sep, isAbsolute, normalize, join, resolve, dirname, basename, extname, relative }

// ── node:assert/strict ────────────────────────────────────────────────────────
function strictAssert(condition: unknown, message?: string): asserts condition {
  if (!condition) throw new Error(message ?? 'Assertion failed')
}
strictAssert.equal = (a: unknown, b: unknown, msg?: string) => {
  if (!Object.is(a, b)) throw new Error(msg ?? `Expected ${String(a)} === ${String(b)}`)
}
strictAssert.deepEqual = (a: unknown, b: unknown, msg?: string) => {
  if (!isDeepStrictEqual(a, b)) throw new Error(msg ?? 'Deep equality assertion failed')
}
export default strictAssert

// ── node:os ───────────────────────────────────────────────────────────────────
export const tmpdir = () => '/tmp'
export const homedir = () => '/workspace'
export const platform = () => 'darwin'

// ── node:buffer ───────────────────────────────────────────────────────────────
export class Buffer extends Uint8Array {
  static from(input: any, encoding?: string): Buffer {
    if (typeof input === 'string') {
      if (encoding === 'base64') {
        const bin = (globalThis as any).atob ? (globalThis as any).atob(input) : decodeBase64(input)
        const arr = new Buffer(bin.length)
        for (let i = 0; i < bin.length; i++) arr[i] = bin.charCodeAt(i)
        return arr
      }
      if (encoding === 'hex') {
        const arr = new Buffer(Math.floor(input.length / 2))
        for (let i = 0; i < arr.length; i++) arr[i] = parseInt(input.slice(i * 2, i * 2 + 2), 16)
        return arr
      }
      const enc = new TextEncoder().encode(input)
      const arr = new Buffer(enc.length)
      arr.set(enc)
      return arr
    }
    if (input instanceof ArrayBuffer) return new Buffer(input)
    if (ArrayBuffer.isView(input)) return new Buffer(input.buffer, input.byteOffset, input.byteLength)
    return new Buffer(input)
  }
  static alloc(size: number, fill = 0): Buffer {
    const b = new Buffer(size)
    if (fill) b.fill(fill)
    return b
  }
  static isBuffer(v: unknown): v is Buffer {
    return v instanceof Uint8Array
  }
  static byteLength(input: string | Uint8Array): number {
    if (typeof input === 'string') return new TextEncoder().encode(input).length
    return input.byteLength
  }
  static concat(list: Uint8Array[]): Buffer {
    const total = list.reduce((s, b) => s + b.byteLength, 0)
    const out = new Buffer(total)
    let off = 0
    for (const b of list) { out.set(b, off); off += b.byteLength }
    return out
  }
  override toString(encoding = 'utf8'): string {
    if (encoding === 'base64') return encodeBase64(this)
    if (encoding === 'hex') return Array.from(this).map(b => b.toString(16).padStart(2, '0')).join('')
    return new TextDecoder().decode(this)
  }
}

const B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
function encodeBase64(bytes: Uint8Array): string {
  let out = ''
  for (let i = 0; i < bytes.length; i += 3) {
    const b0 = bytes[i]
    const b1 = i + 1 < bytes.length ? bytes[i + 1] : 0
    const b2 = i + 2 < bytes.length ? bytes[i + 2] : 0
    const triple = (b0 << 16) | (b1 << 8) | b2
    out += B64_CHARS[(triple >> 18) & 63]
    out += B64_CHARS[(triple >> 12) & 63]
    out += i + 1 < bytes.length ? B64_CHARS[(triple >> 6) & 63] : '='
    out += i + 2 < bytes.length ? B64_CHARS[triple & 63] : '='
  }
  return out
}
function decodeBase64(str: string): string {
  const clean = str.replace(/[^A-Za-z0-9+/]/g, '')
  let out = ''
  for (let i = 0; i < clean.length; i += 4) {
    const c0 = B64_CHARS.indexOf(clean[i])
    const c1 = B64_CHARS.indexOf(clean[i + 1])
    const c2 = i + 2 < clean.length ? B64_CHARS.indexOf(clean[i + 2]) : -1
    const c3 = i + 3 < clean.length ? B64_CHARS.indexOf(clean[i + 3]) : -1
    out += String.fromCharCode(((c0 << 2) | (c1 >> 4)) & 255)
    if (c2 >= 0) out += String.fromCharCode((((c1 & 15) << 4) | (c2 >> 2)) & 255)
    if (c3 >= 0) out += String.fromCharCode((((c2 & 3) << 6) | c3) & 255)
  }
  return out
}

// ── node:fs & node:fs/promises (delegated to sandboxed Swift FileManager) ─────
export const constants = { F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1 }

function fsCall(op: string, payload: Record<string, unknown>): any {
  if (typeof (globalThis as any).hostFsOp !== 'function') {
    const err: any = new Error(`ENOENT: fs.${op} unavailable`)
    err.code = 'ENOENT'
    throw err
  }
  const raw = (globalThis as any).hostFsOp(op, JSON.stringify(payload))
  const res = JSON.parse(raw || '{}')
  if (res.error) {
    const err: any = new Error(res.error)
    err.code = res.code || 'EIO'
    throw err
  }
  return res
}

function makeStatObj(info: any) {
  return {
    isFile: () => Boolean(info.exists && !info.isDirectory),
    isDirectory: () => Boolean(info.exists && info.isDirectory),
    isSymbolicLink: () => false,
    size: Number(info.size ?? 0),
    mtimeMs: Number(info.mtimeMs ?? 0),
    mtime: new Date(Number(info.mtimeMs ?? 0)),
    ino: Number(info.ino ?? 0),
    dev: Number(info.dev ?? 0),
  }
}

export function accessSync(p: string, _mode?: number) {
  const info = fsCall('stat', { path: resolve(p) })
  if (!info.exists) {
    const e: any = new Error(`ENOENT: ${p}`)
    e.code = 'ENOENT'
    throw e
  }
}

export function statSync(p: string) {
  const info = fsCall('stat', { path: resolve(p) })
  if (!info.exists) {
    const e: any = new Error(`ENOENT: ${p}`)
    e.code = 'ENOENT'
    throw e
  }
  return makeStatObj(info)
}

export function existsSync(p: string): boolean {
  try {
    return Boolean(fsCall('stat', { path: resolve(p) }).exists)
  } catch {
    return false
  }
}

export function realpathSync(p: string): string { return normalize(resolve(p)) }

export function mkdirSync(p: string, opts?: any) {
  fsCall('mkdir', { path: resolve(p), recursive: Boolean(opts?.recursive ?? true) })
}

export function readFileSync(p: string, enc?: any): any {
  const res = fsCall('read', { path: resolve(p) })
  const buf = Buffer.from(String(res.base64 ?? ''), 'base64')
  const encoding = typeof enc === 'string' ? enc : enc?.encoding
  return encoding ? buf.toString(encoding) : buf
}

export function writeFileSync(p: string, data: string | Uint8Array) {
  const buf = typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data)
  fsCall('write', { path: resolve(p), base64: buf.toString('base64') })
}

export function readdirSync(p: string): string[] {
  const res = fsCall('readdir', { path: resolve(p) })
  return Array.isArray(res.entries) ? res.entries.map((e: any) => String(e.name)) : []
}

export async function access(p: string, mode?: number) { accessSync(p, mode) }
export async function stat(p: string) { return statSync(p) }
export async function lstat(p: string) { return statSync(p) }
export async function realpath(p: string) { return realpathSync(p) }
export async function mkdir(p: string, opts?: any) { mkdirSync(p, opts) }
export async function readFile(p: string, enc?: any) { return readFileSync(p, enc) }
export async function writeFile(p: string, data: string | Uint8Array) { writeFileSync(p, data) }
export async function rename(src: string, dst: string) { fsCall('rename', { src: resolve(src), dst: resolve(dst) }) }
export async function rm(p: string, opts?: any) { fsCall('rm', { path: resolve(p), force: Boolean(opts?.force) }) }
export async function opendir(p: string) {
  const res = fsCall('readdir', { path: resolve(p) })
  const entries = (Array.isArray(res.entries) ? res.entries : []).map((e: any) => ({
    name: String(e.name),
    isFile: () => !e.isDirectory,
    isDirectory: () => Boolean(e.isDirectory),
    isSymbolicLink: () => false,
  }))
  return {
    async *[Symbol.asyncIterator]() { for (const e of entries) yield e },
    async close() {},
  }
}

export const promises = { access, stat, lstat, realpath, mkdir, readFile, writeFile, rename, rm, opendir }

// ── node:timers/promises ──────────────────────────────────────────────────────
export function setTimeout(ms = 0, value?: any, opts?: { signal?: AbortSignal }): Promise<any> {
  return new Promise((resolve, reject) => {
    const sig = opts?.signal
    if (sig?.aborted) { reject(sig.reason ?? new DOMException('Aborted', 'AbortError')); return }
    const timer = globalThis.setTimeout(() => {
      sig?.removeEventListener('abort', onAbort)
      resolve(value)
    }, ms)
    const onAbort = () => {
      globalThis.clearTimeout(timer)
      reject(sig?.reason ?? new DOMException('Aborted', 'AbortError'))
    }
    sig?.addEventListener('abort', onAbort, { once: true })
  })
}

// ── Minimal stubs for unused Node SDK branches (stream / module / readline / child_process) ──
export function createRequire() { return () => ({}) }
export class Readable {}
export class Writable {}
export class Transform {}
export class PassThrough {}
export function createInterface() { throw new Error('readline unavailable in iOS JSC') }
export function spawn() { throw new Error('child_process unavailable in iOS JSC') }
export function execFile() { throw new Error('child_process unavailable in iOS JSC') }
export const pathToFileURL = (p: string) => new URL('file://' + resolve(p))
export const fileURLToPath = (u: string | URL) => decodeURIComponent(new URL(String(u)).pathname)

if (typeof (globalThis as any).Buffer === 'undefined') {
  ;(globalThis as any).Buffer = Buffer
}
