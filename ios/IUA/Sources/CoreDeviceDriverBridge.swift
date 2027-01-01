import AgentCore
import Foundation

#if (IUA_COREDEVICE_DRIVER || (DEBUG && IUA_WG_TEST && IUA_CD_TEST)) && !targetEnvironment(simulator)
  @_silgen_name("IUALocalBridgeRoute") func localBridgeRoute(
    _ serverPriv: UnsafePointer<CChar>, _ clientPub: UnsafePointer<CChar>, _ udpPort: Int32,
    _ slot: Int32, _ quick: Int32, _ refresh: Int32
  ) -> Int32
  @_silgen_name("IUALocalBridgeForward") func localBridgeForward(_ targetPort: UInt16) -> UInt16
  @_silgen_name("IUALocalBridgePause") func localBridgePause()
  @_silgen_name("IUALocalBridgeStop") func localBridgeStop()

  typealias IUAForwardFn = @convention(c) (UInt16) -> UInt16
  typealias IUAVideoNaluFn = @convention(c) (UnsafePointer<UInt8>?, Int) -> Void

  @_silgen_name("iua_cd_last_error") func cdLastError(
    _ outPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outLen: UnsafeMutablePointer<Int>
  ) -> Int32
  @_silgen_name("iua_cd_session_open") func cdSessionOpen(
    _ pairingPath: UnsafePointer<CChar>, _ rpLocalPort: UInt16, _ forwardFn: IUAForwardFn
  ) -> UnsafeMutableRawPointer?
  @_silgen_name("iua_cd_session_open_direct") func cdSessionOpenDirect(
    _ pairingPath: UnsafePointer<CChar>, _ targetIP: UnsafePointer<CChar>, _ rpPort: UInt16
  ) -> UnsafeMutableRawPointer?
  @_silgen_name("iua_cd_session_set_video_callback") func cdSessionSetVideoCallback(
    _ handle: UnsafeMutableRawPointer, _ cb: IUAVideoNaluFn?
  )
  @_silgen_name("iua_cd_session_warmup_stream") func cdSessionWarmupStream(
    _ handle: UnsafeMutableRawPointer
  ) -> Int32
  @_silgen_name("iua_cd_session_video_stats") func cdSessionVideoStats(
    _ handle: UnsafeMutableRawPointer,
    _ outRtp: UnsafeMutablePointer<UInt64>?,
    _ outBytes: UnsafeMutablePointer<UInt64>?,
    _ outParams: UnsafeMutablePointer<UInt32>?
  )
  @_silgen_name("iua_cd_session_tap_batch") func cdSessionTapBatch(
    _ handle: UnsafeMutableRawPointer,
    _ xs: UnsafePointer<UInt16>,
    _ ys: UnsafePointer<UInt16>,
    _ count: Int,
    _ holdMs: UInt32,
    _ gapMs: UInt32
  ) -> Int32
  @_silgen_name("iua_cd_session_pointer_glide_tap") func cdSessionPointerGlideTap(
    _ handle: UnsafeMutableRawPointer,
    _ x1: UInt16, _ y1: UInt16, _ x2: UInt16, _ y2: UInt16, _ steps: UInt32
  ) -> Int32
  @_silgen_name("iua_cd_session_services_count") func cdSessionServicesCount(
    _ handle: UnsafeMutableRawPointer
  ) -> Int32
  @_silgen_name("iua_cd_session_screenshot") func cdSessionScreenshot(
    _ handle: UnsafeMutableRawPointer,
    _ outPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outLen: UnsafeMutablePointer<Int>,
    _ outW: UnsafeMutablePointer<UInt32>,
    _ outH: UnsafeMutablePointer<UInt32>
  ) -> Int32
  @_silgen_name("iua_cd_free_bytes") func cdFreeBytes(
    _ ptr: UnsafeMutablePointer<UInt8>?, _ len: Int
  )
  @_silgen_name("iua_cd_session_tap") func cdSessionTap(
    _ handle: UnsafeMutableRawPointer, _ x: UInt16, _ y: UInt16
  ) -> Int32
  @_silgen_name("iua_cd_session_long_press") func cdSessionLongPress(
    _ handle: UnsafeMutableRawPointer, _ x: UInt16, _ y: UInt16, _ durationMs: UInt32
  ) -> Int32
  @_silgen_name("iua_cd_session_drag") func cdSessionDrag(
    _ handle: UnsafeMutableRawPointer,
    _ x1: UInt16, _ y1: UInt16, _ x2: UInt16, _ y2: UInt16,
    _ steps: UInt32, _ delayMs: UInt32
  ) -> Int32
  @_silgen_name("iua_cd_session_type_text") func cdSessionTypeText(
    _ handle: UnsafeMutableRawPointer, _ text: UnsafePointer<CChar>
  ) -> Int32
  @_silgen_name("iua_cd_session_press_key") func cdSessionPressKey(
    _ handle: UnsafeMutableRawPointer, _ usage: UInt64
  ) -> Int32
  @_silgen_name("iua_cd_session_launch_app") func cdSessionLaunchApp(
    _ handle: UnsafeMutableRawPointer, _ bundleId: UnsafePointer<CChar>
  ) -> Int32
  @_silgen_name("iua_cd_session_list_apps") func cdSessionListApps(
    _ handle: UnsafeMutableRawPointer,
    _ outPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outLen: UnsafeMutablePointer<Int>
  ) -> Int32
  @_silgen_name("iua_cd_session_home") func cdSessionHome(
    _ handle: UnsafeMutableRawPointer
  ) -> Int32
  @_silgen_name("iua_cd_session_paste_text") func cdSessionPasteText(
    _ handle: UnsafeMutableRawPointer, _ text: UnsafePointer<CChar>
  ) -> Int32
  @_silgen_name("iua_cd_session_clear_text") func cdSessionClearText(
    _ handle: UnsafeMutableRawPointer
  ) -> Int32
  @_silgen_name("iua_cd_session_ax_tree") func cdSessionAxTree(
    _ handle: UnsafeMutableRawPointer,
    _ maxElements: UInt32,
    _ axFlags: Int32,
    _ outPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outLen: UnsafeMutablePointer<Int>
  ) -> Int32
  @_silgen_name("iua_cd_session_ax_focus") func cdSessionAxFocus(
    _ handle: UnsafeMutableRawPointer,
    _ index: Int32,
    _ query: UnsafePointer<CChar>?,
    _ showVisuals: Int32,
    _ outPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outLen: UnsafeMutablePointer<Int>
  ) -> Int32
  @_silgen_name("iua_cd_session_ax_activate") func cdSessionAxActivate(
    _ handle: UnsafeMutableRawPointer,
    _ index: Int32,
    _ query: UnsafePointer<CChar>?,
    _ outPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outLen: UnsafeMutablePointer<Int>
  ) -> Int32
  @_silgen_name("iua_cd_session_ax_visuals") func cdSessionAxVisuals(
    _ handle: UnsafeMutableRawPointer, _ enabled: Int32
  ) -> Int32
  @_silgen_name("iua_cd_session_release_control") func cdSessionReleaseControl(
    _ handle: UnsafeMutableRawPointer
  ) -> Int32
  @_silgen_name("iua_cd_session_close") func cdSessionClose(
    _ handle: UnsafeMutableRawPointer
  )

  func iuaStartOnDeviceWireGuardBridge(
    serverPriv: String, clientPub: String, udpPort: Int32, slot: Int, quick: Bool, refreshing: Bool
  ) -> Int32 {
    serverPriv.withCString { sp in
      clientPub.withCString { cp in
        localBridgeRoute(sp, cp, udpPort, Int32(slot), quick ? 1 : 0, refreshing ? 1 : 0)
      }
    }
  }

  func iuaPauseOnDeviceBridge() {
    localBridgePause()
  }

  func iuaStopOnDeviceBridge() {
    localBridgeStop()
  }

  func iuaLastCoreDeviceError() -> String {
    var ptr: UnsafeMutablePointer<UInt8>?
    var len = 0
    let rc = cdLastError(&ptr, &len)
    guard rc == 1, let ptr, len > 0 else { return "" }
    let data = Data(bytes: ptr, count: len)
    cdFreeBytes(ptr, len)
    return String(data: data, encoding: .utf8) ?? ""
  }

  func iuaForwardOnDevicePort(_ targetPort: UInt16) -> UInt16 {
    localBridgeForward(targetPort)
  }

  func iuaForwardTrampoline(_ targetPort: UInt16) -> UInt16 {
    localBridgeForward(targetPort)
  }

  final class GlobalHEVCBridge: @unchecked Sendable {
    static let shared = GlobalHEVCBridge()
    private let lock = NSLock()
    private var activeDecoder: HEVCFrameDecoder?

    func attach(_ decoder: HEVCFrameDecoder?) {
      lock.withLock { activeDecoder = decoder }
    }

    func feed(_ ptr: UnsafePointer<UInt8>?, _ len: Int) {
      guard let ptr, len > 0 else { return }
      let dec = lock.withLock { activeDecoder }
      dec?.feedAnnexB(Data(bytes: ptr, count: len))
    }
  }

  func iuaVideoNaluTrampoline(_ ptr: UnsafePointer<UInt8>?, _ len: Int) {
    GlobalHEVCBridge.shared.feed(ptr, len)
  }

  func iuaFormatCoreDeviceDetail(_ detail: String) -> String {
    let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.contains("ddi_not_mounted") {
      return "开发者服务尚未就绪，可能是开发者镜像（DDI）未挂载。请稍后重试；若重启手机后持续出现，请用数据线连接一次 Mac（打开 Xcode 或运行 devicectl）重新挂载后再重连。"
    }
    return trimmed
  }

  /// Live on-device `ScreenAutomationBackend` backed by the persistent Rust `CoreDeviceSessionHandle`.
  final class LiveCoreDeviceBackend: ScreenAutomationBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var handle: UnsafeMutableRawPointer?
    private var lastCursor: (x: UInt16, y: UInt16) = (32768, 32768)
    let servicesCount: Int
    let hevcDecoder = HEVCFrameDecoder()

    init(pairingPath: String, rpLocalPort: UInt16) throws {
      guard let h = pairingPath.withCString({ pp in
        cdSessionOpen(pp, rpLocalPort, iuaForwardTrampoline)
      }) else {
        let raw = iuaLastCoreDeviceError()
        if !raw.isEmpty {
          let formatted = iuaFormatCoreDeviceDetail(raw)
          if raw.contains("ddi_not_mounted") {
            throw DeviceIssue(formatted)
          }
          throw DeviceIssue("CoreDevice 建链失败（\(formatted)）")
        }
        throw ComputerError.unavailable
      }
      self.handle = h
      self.servicesCount = Int(cdSessionServicesCount(h))
      GlobalHEVCBridge.shared.attach(hevcDecoder)
      cdSessionSetVideoCallback(h, iuaVideoNaluTrampoline)
    }

    init(pairingPath: String, directIP: String, rpPort: UInt16) throws {
      guard let h = pairingPath.withCString({ pp in
        directIP.withCString { ip in
          cdSessionOpenDirect(pp, ip, rpPort)
        }
      }) else {
        let raw = iuaLastCoreDeviceError()
        if !raw.isEmpty {
          let formatted = iuaFormatCoreDeviceDetail(raw)
          if raw.contains("ddi_not_mounted") {
            throw DeviceIssue(formatted)
          }
          throw DeviceIssue("CoreDevice 直连建链失败（\(formatted)）")
        }
        throw ComputerError.unavailable
      }
      self.handle = h
      self.servicesCount = Int(cdSessionServicesCount(h))
      GlobalHEVCBridge.shared.attach(hevcDecoder)
      cdSessionSetVideoCallback(h, iuaVideoNaluTrampoline)
    }

    func warmupStream() -> Bool {
      (try? withHandle { cdSessionWarmupStream($0) == 1 }) ?? false
    }

    private func withHandle<T>(_ body: (UnsafeMutableRawPointer) throws -> T) throws -> T {
      try lock.withLock {
        guard let h = handle else { throw ComputerError.unavailable }
        return try body(h)
      }
    }

    private func throwForCoreDeviceRC(
      _ rc: Int32,
      op: String,
      transportError: ComputerError = .unavailable
    ) throws -> Never {
      let detail = iuaLastCoreDeviceError().trimmingCharacters(in: .whitespacesAndNewlines)
      switch rc {
      case -5:
        let msg = detail.isEmpty
          ? "找不到目标控件（\(op)），请重新读取无障碍树。"
          : "找不到目标控件（\(detail)），请重新读取无障碍树。"
        throw DeviceIssue(msg)
      case -6:
        let msg = detail.isEmpty
          ? "系统服务拒绝请求（\(op), rc=-6），请检查应用包名或参数。"
          : iuaFormatCoreDeviceDetail(detail)
        throw DeviceIssue(msg)
      case -7:
        let msg = detail.isEmpty
          ? "设备动作未执行（\(op), rc=-7）。"
          : detail
        throw DeviceIssue(msg)
      case -1:
        let msg = detail.isEmpty
          ? "无效参数（\(op), rc=-1）。"
          : detail
        throw DeviceIssue(msg)
      default:
        print("IUA_CD_TRANSPORT_ERR op=\(op) rc=\(rc) detail=\(detail.isEmpty ? "none" : detail)")
        fflush(stdout)
        throw transportError
      }
    }

    private func readOwnedJSON(
      op: String,
      _ call: (
        UnsafeMutableRawPointer,
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
        UnsafeMutablePointer<Int>
      ) -> Int32
    ) throws -> Data {
      try withHandle { h in
        var ptr: UnsafeMutablePointer<UInt8>?
        var len = 0
        let rc = call(h, &ptr, &len)
        guard rc == 1, let ptr, len > 0 else {
          if let ptr, len > 0 { cdFreeBytes(ptr, len) }
          if rc == 1 {
            print("IUA_CD_TRANSPORT_ERR op=\(op) rc=1 detail=empty_payload")
            fflush(stdout)
            throw ComputerError.unexpectedResult
          }
          try throwForCoreDeviceRC(rc, op: op, transportError: .unexpectedResult)
        }
        let data = Data(bytes: ptr, count: len)
        cdFreeBytes(ptr, len)
        return data
      }
    }

    func screenshot() async throws -> ScreenFrame {
      if hevcDecoder.hasFreshFrame(maxAgeMs: 600),
        let fast = hevcDecoder.latestFrame(asJPEG: false)
      {
        return fast
      }
      return try await Task.detached {
        try self.withHandle { h in
          var ptr: UnsafeMutablePointer<UInt8>?
          var len = 0
          var w: UInt32 = 0
          var hPx: UInt32 = 0
          let rc = cdSessionScreenshot(h, &ptr, &len, &w, &hPx)
          guard rc == 1, let ptr, len > 0 else {
            if let ptr, len > 0 { cdFreeBytes(ptr, len) }
            if rc == 1 {
              print("IUA_CD_TRANSPORT_ERR op=screenshot rc=1 detail=empty_payload")
              fflush(stdout)
              throw ComputerError.unexpectedResult
            }
            try self.throwForCoreDeviceRC(rc, op: "screenshot", transportError: .unexpectedResult)
          }
          let data = Data(bytes: ptr, count: len)
          cdFreeBytes(ptr, len)
          return ScreenFrame(png: data, width: Int(w), height: Int(hPx))
        }
      }.value
    }

    func tap(x: UInt16, y: UInt16) async throws {
      try await Task.detached {
        let from = self.lock.withLock { self.lastCursor }
        let rc = try self.withHandle {
          cdSessionPointerGlideTap($0, from.x, from.y, x, y, 8)
        }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "tap", transportError: .unavailable)
        }
        self.lock.withLock { self.lastCursor = (x, y) }
      }.value
    }

    func tapBatch(points: [(x: UInt16, y: UInt16)], holdMs: UInt32, gapMs: UInt32) async throws -> Int {
      guard !points.isEmpty else { return 0 }
      return try await Task.detached {
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let rc: Int32 = try self.withHandle { h in
          xs.withUnsafeBufferPointer { xp in
            ys.withUnsafeBufferPointer { yp in
              cdSessionTapBatch(h, xp.baseAddress!, yp.baseAddress!, points.count, holdMs, gapMs)
            }
          }
        }
        guard rc > 0 else {
          try self.throwForCoreDeviceRC(rc, op: "tapBatch", transportError: .unavailable)
        }
        if let last = points.last {
          self.lock.withLock { self.lastCursor = last }
        }
        return Int(rc)
      }.value
    }

    func longPress(x: UInt16, y: UInt16, durationMs: UInt32) async throws {
      try await Task.detached {
        let rc = try self.withHandle { cdSessionLongPress($0, x, y, durationMs) }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "longPress", transportError: .unavailable)
        }
        self.lock.withLock { self.lastCursor = (x, y) }
      }.value
    }

    func drag(x1: UInt16, y1: UInt16, x2: UInt16, y2: UInt16, steps: UInt32, delayMs: UInt32)
      async throws
    {
      try await Task.detached {
        let rc = try self.withHandle { cdSessionDrag($0, x1, y1, x2, y2, steps, delayMs) }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "drag", transportError: .unavailable)
        }
        self.lock.withLock { self.lastCursor = (x2, y2) }
      }.value
    }

    func typeText(_ text: String) async throws {
      try await Task.detached {
        let rc = try self.withHandle { h in
          text.withCString { cdSessionTypeText(h, $0) }
        }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "typeText", transportError: .unavailable)
        }
      }.value
    }

    func pasteText(_ text: String) async throws {
      try await Task.detached {
        let rc = try self.withHandle { h in
          text.withCString { cdSessionPasteText(h, $0) }
        }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "pasteText", transportError: .unavailable)
        }
      }.value
    }

    func clearFocusedText() async throws {
      try await Task.detached {
        let rc = try self.withHandle { cdSessionClearText($0) }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "clearFocusedText", transportError: .unavailable)
        }
      }.value
    }

    func pressKey(usage: UInt64) async throws {
      try await Task.detached {
        let rc = try self.withHandle { cdSessionPressKey($0, usage) }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "pressKey", transportError: .unavailable)
        }
      }.value
    }

    func goHome() async throws {
      try await Task.detached {
        let rc = try self.withHandle { cdSessionHome($0) }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "goHome", transportError: .unavailable)
        }
      }.value
    }

    func launchApp(bundleID: String) async throws {
      try await Task.detached {
        let rc = try self.withHandle { h in
          bundleID.withCString { cdSessionLaunchApp(h, $0) }
        }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "launchApp(\(bundleID))", transportError: .unavailable)
        }
      }.value
    }

    func listApps() async throws -> [InstalledAppInfo] {
      try await Task.detached {
        let data = try self.readOwnedJSON(op: "listApps") { h, ptr, len in
          cdSessionListApps(h, ptr, len)
        }
        return try JSONDecoder().decode([InstalledAppInfo].self, from: data)
      }.value
    }

    func axTree(maxElements: Int, showVisuals: Bool, legacyFallback: Bool) async throws
      -> AXTreeSnapshot
    {
      try await Task.detached {
        let axFlags: Int32 = (showVisuals ? 1 : 0) | (legacyFallback ? 2 : 0)
        let data = try self.readOwnedJSON(op: "axTree") { h, ptr, len in
          cdSessionAxTree(h, UInt32(max(1, min(120, maxElements))), axFlags, ptr, len)
        }
        return try JSONDecoder().decode(AXTreeSnapshot.self, from: data)
      }.value
    }

    func axFocus(index: Int?, query: String?, showVisuals: Bool) async throws -> AXFocusResult {
      try await Task.detached {
        guard let idx = Int32(exactly: index ?? -1), idx >= -1 else { throw ComputerError.invalidInput }
        let vis: Int32 = showVisuals ? 1 : 0
        let data = try self.readOwnedJSON(op: "axFocus") { h, ptr, len in
          if let query, !query.isEmpty {
            return query.withCString { q in cdSessionAxFocus(h, idx, q, vis, ptr, len) }
          }
          return cdSessionAxFocus(h, idx, nil, vis, ptr, len)
        }
        return try JSONDecoder().decode(AXFocusResult.self, from: data)
      }.value
    }

    func axActivate(index: Int?, query: String?) async throws -> AXFocusResult {
      try await Task.detached {
        guard let idx = Int32(exactly: index ?? -1), idx >= -1 else { throw ComputerError.invalidInput }
        let data = try self.readOwnedJSON(op: "axActivate") { h, ptr, len in
          if let query, !query.isEmpty {
            return query.withCString { q in cdSessionAxActivate(h, idx, q, ptr, len) }
          }
          return cdSessionAxActivate(h, idx, nil, ptr, len)
        }
        return try JSONDecoder().decode(AXFocusResult.self, from: data)
      }.value
    }

    func axVisuals(enabled: Bool) async throws {
      try await Task.detached {
        let rc = try self.withHandle { cdSessionAxVisuals($0, enabled ? 1 : 0) }
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "axVisuals", transportError: .unavailable)
        }
      }.value
    }

    func releaseControl() async throws {
      try await Task.detached {
        let rc = try self.withHandle { cdSessionReleaseControl($0) }
        self.hevcDecoder.reset()
        guard rc == 1 else {
          try self.throwForCoreDeviceRC(rc, op: "releaseControl", transportError: .unavailable)
        }
      }.value
    }

    func close() async {
      GlobalHEVCBridge.shared.attach(nil)
      let h = lock.withLock { () -> UnsafeMutableRawPointer? in
        let old = handle
        handle = nil
        return old
      }
      let decoder = hevcDecoder
      await Task.detached {
        if let h {
          cdSessionSetVideoCallback(h, nil)
          cdSessionClose(h)
        }
        decoder.reset()
      }.value
    }
  }
#endif
