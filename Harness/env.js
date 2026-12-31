// Universal Web Platform shims for running unmodified upstream DeepSeek Harness in iOS JavaScriptCore.
// Pure platform primitives only (crypto, TextEncoder/Decoder, timers, AbortSignal, Headers, ReadableStream, Response, fetch).
// Zero LLM protocol or business logic lives here.

globalThis.crypto = {
  getRandomValues(bytes) {
    if (!(bytes instanceof Uint8Array)) throw Error('Unsupported typed array')
    let offset = 0
    while (offset < bytes.length) {
      const chunk = JSON.parse(hostBytes())
      for (let i = 0; i < chunk.length && offset < bytes.length; i++, offset++) {
        bytes[offset] = chunk[i]
      }
    }
    return bytes
  },
  randomUUID() {
    return typeof globalThis.hostUUID === 'function' ? globalThis.hostUUID() : '00000000-0000-4000-8000-000000000000'
  },
}

globalThis.setImmediate = fn => Promise.resolve().then(fn)

if (typeof globalThis.console === 'undefined') {
  const noop = () => {}
  globalThis.console = { log: noop, info: noop, warn: noop, error: noop, debug: noop }
}

if (typeof globalThis.performance === 'undefined') {
  const t0 = Date.now()
  globalThis.performance = { now: () => Date.now() - t0 }
}

if (typeof globalThis.DOMException === 'undefined') {
  globalThis.DOMException = class DOMException extends Error {
    constructor(message = '', name = 'Error') {
      super(String(message))
      this.name = String(name)
    }
  }
}

if (typeof globalThis.Blob === 'undefined') {
  globalThis.Blob = class Blob {
    constructor(parts = [], options = {}) {
      this.type = String(options?.type ?? '')
      const chunks = parts.map(p =>
        typeof p === 'string'
          ? new TextEncoder().encode(p)
          : p instanceof Uint8Array ? p : p instanceof Blob ? p._bytes : new Uint8Array(p)
      )
      const total = chunks.reduce((s, c) => s + c.byteLength, 0)
      this._bytes = new Uint8Array(total)
      let off = 0
      for (const c of chunks) { this._bytes.set(c, off); off += c.byteLength }
      this.size = total
    }
    async arrayBuffer() { return this._bytes.buffer.slice(this._bytes.byteOffset, this._bytes.byteOffset + this._bytes.byteLength) }
    async bytes() { return new Uint8Array(this._bytes) }
    async text() { return new TextDecoder('utf-8').decode(this._bytes) }
  }
}

if (typeof globalThis.File === 'undefined') {
  globalThis.File = class File extends globalThis.Blob {
    constructor(parts = [], name = '', options = {}) {
      super(parts, options)
      this.name = String(name)
      this.lastModified = Number(options?.lastModified ?? Date.now())
    }
  }
}

if (typeof globalThis.FormData === 'undefined') {
  globalThis.FormData = class FormData {
    constructor() { this._entries = [] }
    append(name, value, filename) { this._entries.push([String(name), value, filename]) }
    set(name, value, filename) {
      const k = String(name)
      this._entries = this._entries.filter(e => e[0] !== k)
      this._entries.push([k, value, filename])
    }
    get(name) { const f = this._entries.find(e => e[0] === String(name)); return f ? f[1] : null }
    has(name) { return this._entries.some(e => e[0] === String(name)) }
    delete(name) { this._entries = this._entries.filter(e => e[0] !== String(name)) }
    entries() { return this._entries.map(([k, v]) => [k, v])[Symbol.iterator]() }
    [Symbol.iterator]() { return this.entries() }
  }
}

if (typeof globalThis.URLSearchParams === 'undefined') {
  globalThis.URLSearchParams = class URLSearchParams {
    constructor(init = '') {
      this._entries = []
      if (typeof init === 'string') {
        const s = init.startsWith('?') ? init.slice(1) : init
        if (s) {
          for (const part of s.split('&')) {
            if (!part) continue
            const eq = part.indexOf('=')
            const k = decodeURIComponent((eq >= 0 ? part.slice(0, eq) : part).replace(/\+/g, ' '))
            const v = eq >= 0 ? decodeURIComponent(part.slice(eq + 1).replace(/\+/g, ' ')) : ''
            this._entries.push([k, v])
          }
        }
      } else if (init instanceof URLSearchParams) {
        for (const [k, v] of init.entries()) this._entries.push([k, v])
      } else if (Array.isArray(init)) {
        for (const [k, v] of init) this._entries.push([String(k), String(v)])
      } else if (init && typeof init === 'object') {
        for (const [k, v] of Object.entries(init)) this._entries.push([k, String(v)])
      }
    }
    append(k, v) { this._entries.push([String(k), String(v)]) }
    set(k, v) {
      const key = String(k)
      let set = false
      const out = []
      for (const pair of this._entries) {
        if (pair[0] === key) {
          if (!set) { out.push([key, String(v)]); set = true }
        } else out.push(pair)
      }
      if (!set) out.push([key, String(v)])
      this._entries = out
    }
    get(k) { const f = this._entries.find(p => p[0] === String(k)); return f ? f[1] : null }
    getAll(k) { return this._entries.filter(p => p[0] === String(k)).map(p => p[1]) }
    has(k) { return this._entries.some(p => p[0] === String(k)) }
    delete(k) { this._entries = this._entries.filter(p => p[0] !== String(k)) }
    entries() { return this._entries[Symbol.iterator]() }
    keys() { return this._entries.map(p => p[0])[Symbol.iterator]() }
    values() { return this._entries.map(p => p[1])[Symbol.iterator]() }
    forEach(cb, thisArg) { for (const [k, v] of this._entries) cb.call(thisArg, v, k, this) }
    [Symbol.iterator]() { return this.entries() }
    toString() {
      return this._entries.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&')
    }
  }
}

if (typeof globalThis.URL === 'undefined') {
  globalThis.URL = class URL {
    constructor(input, base) {
      let raw = String(input)
      if (base !== undefined) {
        const b = base instanceof URL ? base : new URL(String(base))
        if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(raw)) {
          if (raw.startsWith('//')) raw = `${b.protocol}${raw}`
          else if (raw.startsWith('/')) raw = `${b.origin}${raw}`
          else {
            const dir = b.pathname.includes('/') ? b.pathname.slice(0, b.pathname.lastIndexOf('/') + 1) : '/'
            raw = `${b.origin}${dir}${raw}`
          }
        }
      }
      const m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)(?:\/\/([^/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(raw)
      if (!m) throw new TypeError(`Invalid URL: ${raw}`)
      this.protocol = m[1].toLowerCase()
      const authority = m[2] ?? ''
      let hostPart = authority
      const atIdx = authority.lastIndexOf('@')
      if (atIdx >= 0) {
        const userInfo = authority.slice(0, atIdx)
        hostPart = authority.slice(atIdx + 1)
        const cIdx = userInfo.indexOf(':')
        this.username = cIdx >= 0 ? userInfo.slice(0, cIdx) : userInfo
        this.password = cIdx >= 0 ? userInfo.slice(cIdx + 1) : ''
      } else {
        this.username = ''
        this.password = ''
      }
      const hostMatch = /^(\[[^\]]+\]|[^:]*)(?::(\d*))?$/.exec(hostPart)
      this.hostname = (hostMatch?.[1] ?? '').toLowerCase()
      this.port = hostMatch?.[2] ?? ''
      this.host = this.port ? `${this.hostname}:${this.port}` : this.hostname
      this.origin = this.host ? `${this.protocol}//${this.host}` : 'null'
      this.pathname = m[3] || (this.host ? '/' : '')
      this._searchParams = new URLSearchParams(m[4] ?? '')
      this.hash = m[5] ?? ''
    }
    get searchParams() { return this._searchParams }
    get search() {
      const s = this._searchParams.toString()
      return s ? `?${s}` : ''
    }
    set search(v) { this._searchParams = new URLSearchParams(String(v ?? '')) }
    get href() {
      const auth = this.username ? `${this.username}${this.password ? ':' + this.password : ''}@` : ''
      const hostPrefix = this.host ? `//${auth}${this.host}` : ''
      return `${this.protocol}${hostPrefix}${this.pathname}${this.search}${this.hash}`
    }
    toString() { return this.href }
    toJSON() { return this.href }
    static canParse(input, base) {
      try { new URL(input, base); return true } catch { return false }
    }
  }
}

// Base64 helpers (used by fetch bridge & Buffer when atob/btoa absent in bare JSC)
const __B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
function __encodeBase64Bytes(bytes) {
  let out = ''
  for (let i = 0; i < bytes.length; i += 3) {
    const b0 = bytes[i]
    const b1 = i + 1 < bytes.length ? bytes[i + 1] : 0
    const b2 = i + 2 < bytes.length ? bytes[i + 2] : 0
    const t = (b0 << 16) | (b1 << 8) | b2
    out += __B64[(t >> 18) & 63]
    out += __B64[(t >> 12) & 63]
    out += i + 1 < bytes.length ? __B64[(t >> 6) & 63] : '='
    out += i + 2 < bytes.length ? __B64[t & 63] : '='
  }
  return out
}
function __decodeBase64Bytes(str) {
  const clean = String(str).replace(/[^A-Za-z0-9+/]/g, '')
  const out = []
  for (let i = 0; i < clean.length; i += 4) {
    const c0 = __B64.indexOf(clean[i])
    const c1 = __B64.indexOf(clean[i + 1])
    const c2 = i + 2 < clean.length ? __B64.indexOf(clean[i + 2]) : -1
    const c3 = i + 3 < clean.length ? __B64.indexOf(clean[i + 3]) : -1
    if (c0 < 0 || c1 < 0) break
    out.push(((c0 << 2) | (c1 >> 4)) & 255)
    if (c2 >= 0) out.push((((c1 & 15) << 4) | (c2 >> 2)) & 255)
    if (c3 >= 0) out.push((((c2 & 3) << 6) | c3) & 255)
  }
  return new Uint8Array(out)
}
globalThis.__encodeBase64Bytes = __encodeBase64Bytes
globalThis.__decodeBase64Bytes = __decodeBase64Bytes

if (typeof globalThis.btoa === 'undefined') {
  globalThis.btoa = str => {
    const s = String(str)
    const bytes = new Uint8Array(s.length)
    for (let i = 0; i < s.length; i++) bytes[i] = s.charCodeAt(i) & 255
    return __encodeBase64Bytes(bytes)
  }
}
if (typeof globalThis.atob === 'undefined') {
  globalThis.atob = b64 => {
    const bytes = __decodeBase64Bytes(b64)
    let out = ''
    for (let i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i])
    return out
  }
}

if (typeof globalThis.TextEncoder === 'undefined') {
  globalThis.TextEncoder = class TextEncoder {
    encoding = 'utf-8'
    encode(str = '') {
      const s = String(str)
      const out = []
      for (let i = 0; i < s.length; i++) {
        let code = s.charCodeAt(i)
        if (code >= 0xd800 && code <= 0xdbff && i + 1 < s.length) {
          const next = s.charCodeAt(i + 1)
          if (next >= 0xdc00 && next <= 0xdfff) {
            code = 0x10000 + ((code - 0xd800) << 10) + (next - 0xdc00)
            i++
          }
        }
        if (code <= 0x7f) out.push(code)
        else if (code <= 0x7ff) out.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f))
        else if (code <= 0xffff) out.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f))
        else out.push(0xf0 | (code >> 18), 0x80 | ((code >> 12) & 0x3f), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f))
      }
      return new Uint8Array(out)
    }
  }
}

if (typeof globalThis.TextDecoder === 'undefined') {
  globalThis.TextDecoder = class TextDecoder {
    encoding = 'utf-8'
    constructor(label = 'utf-8') {
      this.encoding = String(label || 'utf-8').toLowerCase()
    }
    decode(input) {
      if (!input) return ''
      const bytes = input instanceof Uint8Array
        ? input
        : ArrayBuffer.isView(input)
          ? new Uint8Array(input.buffer, input.byteOffset, input.byteLength)
          : new Uint8Array(input)
      let out = ''
      for (let i = 0; i < bytes.length; ) {
        const b0 = bytes[i++]
        if (b0 < 0x80) {
          out += String.fromCharCode(b0)
        } else if ((b0 & 0xe0) === 0xc0 && i < bytes.length) {
          const b1 = bytes[i++]
          out += String.fromCharCode(((b0 & 0x1f) << 6) | (b1 & 0x3f))
        } else if ((b0 & 0xf0) === 0xe0 && i + 1 < bytes.length) {
          const b1 = bytes[i++], b2 = bytes[i++]
          out += String.fromCharCode(((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f))
        } else if ((b0 & 0xf8) === 0xf0 && i + 2 < bytes.length) {
          const b1 = bytes[i++], b2 = bytes[i++], b3 = bytes[i++]
          const cp = (((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f)) - 0x10000
          out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff))
        } else {
          out += '\ufffd'
        }
      }
      return out
    }
  }
}

if (typeof globalThis.process === 'undefined') {
  globalThis.process = {
    platform: 'darwin',
    arch: 'arm64',
    env: {},
    version: 'v24.0.0',
    versions: { node: '24.0.0' },
    cwd() { return globalThis.__dshCwd || '/workspace' },
    nextTick(fn, ...args) { Promise.resolve().then(() => fn(...args)) },
  }
}

// Timer bridge: backed by Swift DispatchSource timers when bound, microtask fallback for offline probes.
{
  let nextTimerId = 1
  const timers = new Map()
  globalThis.__dshFireTimer = function (id) {
    const entry = timers.get(id)
    if (!entry) return
    if (!entry.repeat) timers.delete(id)
    try { entry.fn(...entry.args) } catch (e) {
      if (typeof globalThis.hostHarnessEvent === 'function') {
        globalThis.hostHarnessEvent(JSON.stringify({ type: 'error', message: String(e?.message ?? e) }))
      }
    }
  }
  globalThis.setTimeout = function (fn, delay = 0, ...args) {
    const id = nextTimerId++
    const ms = Math.max(0, Number(delay) || 0)
    timers.set(id, { fn, args, repeat: false })
    if (typeof globalThis.hostSetTimer === 'function') {
      globalThis.hostSetTimer(id, ms, false)
    } else {
      Promise.resolve().then(() => globalThis.__dshFireTimer(id))
    }
    return id
  }
  globalThis.clearTimeout = function (id) {
    if (!timers.delete(id)) return
    if (typeof globalThis.hostClearTimer === 'function') {
      globalThis.hostClearTimer(id)
    }
  }
  globalThis.setInterval = function (fn, delay = 0, ...args) {
    const id = nextTimerId++
    const ms = Math.max(10, Number(delay) || 10)
    timers.set(id, { fn, args, repeat: true })
    if (typeof globalThis.hostSetTimer === 'function') {
      globalThis.hostSetTimer(id, ms, true)
    }
    return id
  }
  globalThis.clearInterval = function (id) {
    globalThis.clearTimeout(id)
  }
}

globalThis.structuredClone = function clone(v, seen = new Map()) {
  if (typeof v === 'function' || typeof v === 'symbol') throw Error('Unsupported value')
  if (!v || typeof v !== 'object') return v
  if (seen.has(v)) return seen.get(v)
  if (v instanceof Date) return new Date(v.getTime())
  if (v instanceof RegExp) return new RegExp(v.source, v.flags)
  if (v instanceof Uint8Array) return new Uint8Array(v)
  if (v instanceof Map) {
    const m = new Map()
    seen.set(v, m)
    for (const [k, val] of v.entries()) m.set(clone(k, seen), clone(val, seen))
    return m
  }
  if (v instanceof Set) {
    const s = new Set()
    seen.set(v, s)
    for (const val of v.values()) s.add(clone(val, seen))
    return s
  }
  if (!Array.isArray(v) && ![null, Object.prototype].includes(Object.getPrototypeOf(v))) {
    throw Error('Unsupported object')
  }
  const copy = Array.isArray(v) ? [] : Object.create(Object.getPrototypeOf(v))
  seen.set(v, copy)
  for (const k of Object.keys(v)) {
    Object.defineProperty(copy, k, { value: clone(v[k], seen), writable: true, configurable: true, enumerable: true })
  }
  return copy
}

globalThis.AbortSignal = class {
  aborted = false
  reason = undefined
  listeners = new Map()
  addEventListener(type, f, opts) {
    if (type !== 'abort' || typeof f !== 'function') return
    const once = Boolean(opts && typeof opts === 'object' && opts.once)
    if (this.aborted) {
      f.call(this, { target: this, type: 'abort' })
      return
    }
    this.listeners.set(f, once)
  }
  removeEventListener(type, f) {
    if (type === 'abort') this.listeners.delete(f)
  }
  throwIfAborted() {
    if (this.aborted) throw this.reason
  }
  static abort(reason = new DOMException('Aborted', 'AbortError')) {
    const c = new AbortController()
    c.abort(reason)
    return c.signal
  }
  static timeout(ms) {
    const c = new AbortController()
    globalThis.setTimeout(() => c.abort(new DOMException('TimeoutError', 'TimeoutError')), ms)
    return c.signal
  }
  static any(signals) {
    const c = new AbortController()
    for (const s of signals) {
      if (!s) continue
      if (s.aborted) {
        c.abort(s.reason)
        break
      }
      s.addEventListener('abort', () => c.abort(s.reason), { once: true })
    }
    return c.signal
  }
}

globalThis.AbortController = class {
  signal = new AbortSignal()
  abort(reason = new DOMException('Aborted', 'AbortError')) {
    const s = this.signal
    if (s.aborted) return
    s.reason = reason
    s.aborted = true
    const entries = [...s.listeners.entries()]
    s.listeners.clear()
    for (const [f] of entries) {
      try { f.call(s, { target: s, type: 'abort' }) } catch {}
    }
  }
}

// ── Standard Web Fetch / Headers / ReadableStream / Response seam ─────────────
if (typeof globalThis.Headers === 'undefined') {
  globalThis.Headers = class Headers {
    constructor(init) {
      this._map = new Map()
      if (!init) return
      if (init instanceof Headers) {
        for (const [k, v] of init.entries()) this.append(k, v)
      } else if (Array.isArray(init)) {
        for (const [k, v] of init) this.append(k, v)
      } else if (typeof init === 'object') {
        for (const [k, v] of Object.entries(init)) {
          if (v !== undefined && v !== null) this.set(k, String(v))
        }
      }
    }
    append(name, value) {
      const k = String(name).toLowerCase()
      const v = String(value)
      const prev = this._map.get(k)
      this._map.set(k, prev === undefined ? v : `${prev}, ${v}`)
    }
    set(name, value) { this._map.set(String(name).toLowerCase(), String(value)) }
    get(name) {
      const v = this._map.get(String(name).toLowerCase())
      return v === undefined ? null : v
    }
    has(name) { return this._map.has(String(name).toLowerCase()) }
    delete(name) { this._map.delete(String(name).toLowerCase()) }
    entries() { return this._map.entries() }
    keys() { return this._map.keys() }
    values() { return this._map.values() }
    forEach(cb, thisArg) { for (const [k, v] of this._map.entries()) cb.call(thisArg, v, k, this) }
    [Symbol.iterator]() { return this._map.entries() }
  }
}

if (typeof globalThis.ReadableStream === 'undefined') {
  globalThis.ReadableStream = class ReadableStream {
    constructor(underlyingSource = {}) {
      this._queue = []
      this._waiters = []
      this._closed = false
      this._errored = false
      this._error = undefined
      this._cancelFn = typeof underlyingSource.cancel === 'function' ? underlyingSource.cancel : null
      this.locked = false
      const controller = {
        enqueue: chunk => {
          if (this._closed || this._errored) return
          if (this._waiters.length > 0) {
            const w = this._waiters.shift()
            w.resolve({ value: chunk, done: false })
          } else {
            this._queue.push(chunk)
          }
        },
        close: () => {
          if (this._closed || this._errored) return
          this._closed = true
          while (this._waiters.length > 0) {
            this._waiters.shift().resolve({ value: undefined, done: true })
          }
        },
        error: err => {
          if (this._closed || this._errored) return
          this._errored = true
          this._error = err
          while (this._waiters.length > 0) {
            this._waiters.shift().reject(err)
          }
        },
      }
      if (typeof underlyingSource.start === 'function') {
        try { underlyingSource.start(controller) } catch (e) { controller.error(e) }
      }
    }
    _next() {
      if (this._queue.length > 0) return Promise.resolve({ value: this._queue.shift(), done: false })
      if (this._errored) return Promise.reject(this._error)
      if (this._closed) return Promise.resolve({ value: undefined, done: true })
      return new Promise((resolve, reject) => this._waiters.push({ resolve, reject }))
    }
    async cancel(reason) {
      this._closed = true
      this._queue.length = 0
      while (this._waiters.length > 0) this._waiters.shift().resolve({ value: undefined, done: true })
      if (this._cancelFn) {
        const fn = this._cancelFn
        this._cancelFn = null
        await fn(reason)
      }
    }
    getReader() {
      if (this.locked) throw new TypeError('ReadableStream is locked')
      this.locked = true
      const stream = this
      return {
        read: () => stream._next(),
        cancel: reason => stream.cancel(reason),
        releaseLock: () => { stream.locked = false },
      }
    }
    [Symbol.asyncIterator]() {
      const reader = this.getReader()
      return {
        async next() {
          const r = await reader.read()
          if (r.done) reader.releaseLock()
          return r
        },
        async return() {
          await reader.cancel()
          reader.releaseLock()
          return { value: undefined, done: true }
        },
      }
    }
    pipeThrough(transform) {
      const reader = this.getReader()
      const writer = transform.writable.getWriter()
      ;(async () => {
        try {
          while (true) {
            const { done, value } = await reader.read()
            if (done) {
              await writer.close()
              break
            }
            await writer.write(value)
          }
        } catch (err) {
          await writer.abort(err).catch(() => {})
        } finally {
          reader.releaseLock()
          writer.releaseLock()
        }
      })()
      return transform.readable
    }
  }
}

if (typeof globalThis.WritableStream === 'undefined') {
  globalThis.WritableStream = class WritableStream {
    constructor(sink = {}) {
      this._sink = sink
      this.locked = false
    }
    getWriter() {
      this.locked = true
      const sink = this._sink
      return {
        write: async chunk => { if (typeof sink.write === 'function') await sink.write(chunk) },
        close: async () => { if (typeof sink.close === 'function') await sink.close() },
        abort: async reason => { if (typeof sink.abort === 'function') await sink.abort(reason) },
        releaseLock: () => { this.locked = false },
      }
    }
  }
}

if (typeof globalThis.TransformStream === 'undefined') {
  globalThis.TransformStream = class TransformStream {
    constructor(transformer = {}) {
      let readableController
      this.readable = new ReadableStream({
        start(c) { readableController = c },
      })
      const ctrl = {
        enqueue: chunk => readableController.enqueue(chunk),
        terminate: () => readableController.close(),
        error: err => readableController.error(err),
      }
      if (typeof transformer.start === 'function') transformer.start(ctrl)
      this.writable = new WritableStream({
        write: async chunk => {
          if (typeof transformer.transform === 'function') await transformer.transform(chunk, ctrl)
          else ctrl.enqueue(chunk)
        },
        close: async () => {
          if (typeof transformer.flush === 'function') await transformer.flush(ctrl)
          readableController.close()
        },
        abort: async reason => { readableController.error(reason) },
      })
    }
  }
}

if (typeof globalThis.TextDecoderStream === 'undefined') {
  globalThis.TextDecoderStream = class TextDecoderStream extends TransformStream {
    constructor(label = 'utf-8', options = {}) {
      const decoder = new TextDecoder(label, options)
      super({
        transform(chunk, controller) {
          const text = decoder.decode(chunk, { stream: true })
          if (text) controller.enqueue(text)
        },
        flush(controller) {
          const text = decoder.decode()
          if (text) controller.enqueue(text)
        },
      })
    }
  }
}

if (typeof globalThis.Response === 'undefined') {
  globalThis.Response = class Response {
    constructor(body = null, init = {}) {
      this.status = init.status ?? 200
      this.statusText = init.statusText ?? ''
      this.ok = this.status >= 200 && this.status < 300
      this.url = init.url ?? ''
      this.redirected = Boolean(init.redirected)
      this.type = 'basic'
      this.headers = init.headers instanceof Headers ? init.headers : new Headers(init.headers)
      this.bodyUsed = false
      if (body === null || body === undefined) {
        this.body = null
      } else if (body instanceof ReadableStream) {
        this.body = body
      } else {
        const bytes = typeof body === 'string'
          ? new TextEncoder().encode(body)
          : body instanceof Uint8Array ? body : new Uint8Array(body)
        this.body = new ReadableStream({
          start(c) { c.enqueue(bytes); c.close() },
        })
      }
    }
    async bytes() {
      if (this.bodyUsed) throw new TypeError('Body already read')
      this.bodyUsed = true
      if (!this.body) return new Uint8Array(0)
      const chunks = []
      let total = 0
      const reader = this.body.getReader()
      try {
        while (true) {
          const { done, value } = await reader.read()
          if (done) break
          const u8 = value instanceof Uint8Array ? value : new Uint8Array(value)
          chunks.push(u8)
          total += u8.byteLength
        }
      } finally {
        reader.releaseLock()
      }
      const out = new Uint8Array(total)
      let off = 0
      for (const c of chunks) { out.set(c, off); off += c.byteLength }
      return out
    }
    async arrayBuffer() { return (await this.bytes()).buffer }
    async text() { return new TextDecoder('utf-8').decode(await this.bytes()) }
    async json() { return JSON.parse(await this.text()) }
    static json(data, init = {}) {
      const headers = new Headers(init.headers)
      if (!headers.has('content-type')) headers.set('content-type', 'application/json')
      return new Response(JSON.stringify(data), { ...init, headers })
    }
  }
}

if (typeof globalThis.Request === 'undefined') {
  globalThis.Request = class Request {
    constructor(input, init = {}) {
      if (input instanceof Request) {
        this.url = input.url
        this.method = init.method ?? input.method
        this.headers = new Headers(init.headers ?? input.headers)
        this.body = init.body ?? input.body
        this.redirect = init.redirect ?? input.redirect
        this.signal = init.signal ?? input.signal
      } else {
        this.url = String(input)
        this.method = (init.method ?? 'GET').toUpperCase()
        this.headers = new Headers(init.headers)
        this.body = init.body ?? null
        this.redirect = init.redirect ?? 'follow'
        this.signal = init.signal
      }
    }
  }
}

// Universal streaming fetch() bridged to Swift URLSession via hostFetchStart / hostFetchAbort.
if (typeof globalThis.fetch === 'undefined') {
  let nextFetchId = 1
  const activeFetches = new Map()

  globalThis.__dshFetchHead = function (id, status, finalURL, headersJson, redirected) {
    const entry = activeFetches.get(id)
    if (!entry || entry.headReceived) return
    entry.headReceived = true
    let parsedHeaders = {}
    try { parsedHeaders = JSON.parse(headersJson || '{}') } catch {}
    const stream = new ReadableStream({
      start(c) { entry.streamController = c },
      cancel() {
        activeFetches.delete(id)
        if (typeof globalThis.hostFetchAbort === 'function') globalThis.hostFetchAbort(id)
      },
    })
    const res = new Response(stream, {
      status: Number(status) || 200,
      url: finalURL || entry.url,
      redirected: Boolean(redirected),
      headers: parsedHeaders,
    })
    entry.resolveHead(res)
  }

  globalThis.__dshFetchChunk = function (id, base64Data) {
    const entry = activeFetches.get(id)
    if (!entry || !entry.streamController || !base64Data) return
    entry.streamController.enqueue(__decodeBase64Bytes(base64Data))
  }

  globalThis.__dshFetchEnd = function (id, errorMessage) {
    const entry = activeFetches.get(id)
    if (!entry) return
    activeFetches.delete(id)
    if (entry.cleanupAbort) entry.cleanupAbort()
    if (errorMessage) {
      const err = errorMessage === 'ABORTED'
        ? new DOMException('The operation was aborted.', 'AbortError')
        : new TypeError(errorMessage)
      if (!entry.headReceived) entry.rejectHead(err)
      else if (entry.streamController) entry.streamController.error(err)
    } else {
      if (!entry.headReceived) {
        entry.resolveHead(new Response(null, { status: 204, url: entry.url }))
      } else if (entry.streamController) {
        entry.streamController.close()
      }
    }
  }

  globalThis.fetch = function fetch(input, init = {}) {
    return new Promise((resolve, reject) => {
      if (typeof globalThis.hostFetchStart !== 'function') {
        reject(new TypeError('fetch unavailable: hostFetchStart not bound'))
        return
      }
      const req = input instanceof Request ? input : new Request(input, init)
      const signal = init.signal ?? req.signal
      if (signal?.aborted) {
        reject(signal.reason ?? new DOMException('Aborted', 'AbortError'))
        return
      }
      const id = `f_${nextFetchId++}`
      const headersObj = {}
      for (const [k, v] of req.headers.entries()) headersObj[k] = v

      let bodyBase64 = null
      let bodyText = null
      const rawBody = init.body !== undefined ? init.body : req.body
      if (typeof rawBody === 'string') {
        bodyText = rawBody
      } else if (rawBody instanceof Uint8Array) {
        bodyBase64 = __encodeBase64Bytes(rawBody)
      } else if (rawBody instanceof ArrayBuffer) {
        bodyBase64 = __encodeBase64Bytes(new Uint8Array(rawBody))
      } else if (rawBody && ArrayBuffer.isView(rawBody)) {
        bodyBase64 = __encodeBase64Bytes(new Uint8Array(rawBody.buffer, rawBody.byteOffset, rawBody.byteLength))
      }

      const entry = {
        url: req.url,
        headReceived: false,
        resolveHead: resolve,
        rejectHead: reject,
        streamController: null,
        cleanupAbort: null,
      }
      if (signal) {
        const onAbort = () => {
          const e = activeFetches.get(id)
          if (!e) return
          activeFetches.delete(id)
          const err = signal.reason ?? new DOMException('Aborted', 'AbortError')
          if (!e.headReceived) e.rejectHead(err)
          else if (e.streamController) e.streamController.error(err)
          if (typeof globalThis.hostFetchAbort === 'function') globalThis.hostFetchAbort(id)
        }
        signal.addEventListener('abort', onAbort, { once: true })
        entry.cleanupAbort = () => signal.removeEventListener('abort', onAbort)
      }
      activeFetches.set(id, entry)
      globalThis.hostFetchStart(id, JSON.stringify({
        url: req.url,
        method: (init.method ?? req.method ?? 'GET').toUpperCase(),
        headers: headersObj,
        bodyText,
        bodyBase64,
        redirect: init.redirect ?? req.redirect ?? 'follow',
      }))
    })
  }
}

Symbol.dispose ??= Symbol.for('Symbol.dispose')
Symbol.asyncDispose ??= Symbol.for('Symbol.asyncDispose')
if (typeof Promise.withResolvers !== 'function') {
  Promise.withResolvers = function withResolvers() {
    let resolve, reject
    const promise = new Promise((res, rej) => { resolve = res; reject = rej })
    return { promise, resolve, reject }
  }
}
