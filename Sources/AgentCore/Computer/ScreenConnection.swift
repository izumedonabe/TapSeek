import Foundation
import Observation

/// One owner for the in-flight open, the live backend and the native bridge.
@MainActor @Observable
public final class ScreenConnection {
  public enum State: Equatable {
    case disconnected
    case connecting(String)
    case connected(services: Int, hevcWarmed: Bool)
    case disconnecting
    case failed(String)

    public var label: String {
      switch self {
      case .disconnected: "未连接"
      case .connecting(let step): step
      case .connected(let count, let hevc): hevc ? "已连接（\(count) 服务 · HEVC）" : "已连接（\(count) 服务）"
      case .disconnecting: "正在断开…"
      case .failed(let reason): "连接失败：\(reason)"
      }
    }

    public var isConnected: Bool {
      if case .connected = self { return true }
      return false
    }
  }

  public typealias Open =
    @MainActor (_ refreshing: Bool, @escaping @MainActor (String) -> Void) async throws -> (
      any ScreenAutomationBackend, Bool
    )
  public private(set) var state: State = .disconnected
  public private(set) var generation = 0
  public private(set) var controlReleaseUnconfirmed = false
  private let open: Open
  private let pause: @Sendable () async -> Void
  private let stop: @Sendable () async -> Void
  private var backend: (any ScreenAutomationBackend)?
  private var opening: Task<Void, Error>?
  private var closing: Task<Void, Never>?

  public init(open: @escaping Open, pause: (@Sendable () async -> Void)? = nil, stop: @escaping @Sendable () async -> Void) {
    self.open = open
    self.pause = pause ?? stop
    self.stop = stop
  }

  @discardableResult
  public func connect() async throws -> any ScreenAutomationBackend {
    try Task.checkCancellation()
    guard closing == nil else { throw CancellationError() }
    if let backend { return backend }
    let current = generation
    if opening == nil { startOpening() }
    try await opening?.value
    try Task.checkCancellation()
    guard current == generation, let backend else { throw CancellationError() }
    return backend
  }

  private func startOpening() {
    let previous = backend
    if previous != nil {
      generation += 1
      backend = nil
    }
    let current = generation
    state = .connecting("正在检查同机配置…")
    opening = Task {
      defer { opening = nil }
      do {
        await releaseAndClose(previous)
        try Task.checkCancellation()
        let (live, warmed) = try await open(previous != nil) { step in
          if current == self.generation { self.state = .connecting(step) }
        }
        if Task.isCancelled {
          await releaseAndClose(live)
          throw CancellationError()
        }
        backend = live
        state = .connected(services: live.servicesCount, hevcWarmed: warmed)
      } catch {
        if current == generation {
          await stop()
          if current == generation { state = .failed(error.localizedDescription) }
        }
        throw error
      }
    }
  }

  private func releaseAndClose(_ live: (any ScreenAutomationBackend)?) async {
    guard let live else { return }
    do { try await live.releaseControl() }
    catch { controlReleaseUnconfirmed = true }
    await live.close()
  }

  public func disconnect(keepPeer: Bool = true) async {
    if let closing {
      await closing.value
      if !keepPeer { await disconnect(keepPeer: false) }
      return
    }
    generation += 1
    state = .disconnecting
    let pending = opening
    let live = backend
    backend = nil
    pending?.cancel()
    let task = Task {
      // Interrupt a blocked wake. Drain the opener before permitting the next generation.
      if pending != nil { await stop() }
      _ = await pending?.result
      await releaseAndClose(live)
      if keepPeer && live != nil {
        await pause()
      } else {
        await stop()
      }
      state = .disconnected
      closing = nil
    }
    closing = task
    await task.value
  }

  /// Best-effort clear of any lingering Accessibility Inspector highlight box on the device.
  /// No-op when disconnected (never initiates a new WireGuard/CoreDevice connection) and
  /// bypasses `perform` so errors never disconnect or bump `generation`.
  @MainActor
  public func clearAXVisualsIfConnected() async {
    guard let live = backend, state.isConnected else { return }
    try? await live.axVisuals(enabled: false)
  }

  /// Releases active screen/HID control (`DisplayService` media stream + HID + AX visuals)
  /// while keeping WireGuard + RSD + `AppService` + `RemoteAx` warm.
  /// No-op when disconnected (never initiates a new WireGuard/CoreDevice connection) and
  /// bypasses `perform` so errors never disconnect or bump `generation`.
  @MainActor
  public func releaseControlIfConnected() async {
    guard let live = backend, state.isConnected else { return }
    let current = generation
    do {
      try await live.releaseControl()
    } catch {
      controlReleaseUnconfirmed = true
    }
    if current == generation, case .connected(let services, _) = state {
      state = .connected(services: services, hevcWarmed: false)
    }
  }

  /// Only a user acknowledgement clears an earlier uncertain stop. A later
  /// no-op release cannot confirm what happened to a disconnected session.
  public func acknowledgeControlWarning() {
    controlReleaseUnconfirmed = false
  }

  /// Only observations may be replayed. A failed action can already have taken effect.
  public func perform<T>(
    retryRead: Bool = false,
    _ operation: @MainActor (any ScreenAutomationBackend) async throws -> T
  ) async throws -> T {
    var canRetry = retryRead
    while true {
      let live = try await connect()
      let current = generation
      do {
        let result = try await operation(live)
        guard current == generation else { throw CancellationError() }
        return result
      } catch let error as ComputerError where error == .unavailable || error == .unexpectedResult {
        guard current == generation else { throw CancellationError() }
        guard canRetry, !Task.isCancelled else {
          await disconnect(keepPeer: false)
          throw error
        }
        canRetry = false
        startOpening()
      }
    }
  }
}
