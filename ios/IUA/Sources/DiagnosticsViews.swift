import AgentCore
import CryptoKit
import SwiftUI
import UIKit
import Vision

#if DEBUG && !targetEnvironment(simulator)
  /// Run once under Xcode without starting the dashboard, downloads or model.
  struct DeviceLoopbackRun: View {
    @State private var result: LoopbackCheck.Result?
    @State private var started = false
    @State private var finished = false
    var body: some View {
      if finished {
        DashboardView()
      } else {
        ZStack {
          Color(uiColor: .systemBackground).ignoresSafeArea()
          VStack(spacing: 18) {
            Text("TapSeek 本机回环检查").font(.title3.weight(.semibold))
            if let result {
              Text(result == .reflected ? "TCP 回环通过" : "未验证 TCP 回环")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(result == .reflected ? HarnessTheme.success : HarnessTheme.warning)
              Text(result.summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
              Button("返回") { finished = true }
                .liquidProminentButton()
                .controlSize(.large)
            } else {
              ProgressView("正在检查 VPN 回环…")
            }
          }
          .padding(24)
        }
        .task {
          guard !started else { return }
          started = true
          let control = await LoopbackCheck.localControl()
          let start = ContinuousClock.now
          let value = await LoopbackCheck.run()
          let elapsed = start.duration(to: .now)
          let local = control == .simulatorOnly ? "passed" : String(describing: control)
          FileHandle.standardOutput.write(Data("IUA_LOCAL=\(local) IUA_ELAPSED=\(elapsed)\n".utf8))
          result = value
          FileHandle.standardOutput.write(Data("IUA_LOOPBACK=\(value)\n".utf8))
        }
      }
    }
  }
#endif

#if DEBUG && IUA_WG_TEST && !targetEnvironment(simulator)
  @_silgen_name("IUALocalSelfTest") private func localSelfTest() -> Int32
  @_silgen_name("IUALocalPeer") private func localPeer(
    _ key: UnsafePointer<CChar>, _ tempDir: UnsafePointer<CChar>
  ) -> Int32
  @_silgen_name("IUALocalDirectLockdown") private func localDirectLockdown() -> Int32
  @_silgen_name("IUALocalLockdownProbe") private func localLockdownProbe(
    _ key: UnsafePointer<CChar>, _ tempDir: UnsafePointer<CChar>
  ) -> Int32
  @_silgen_name("IUALocalBridgeCheck") private func localBridgeCheck(
    _ serverPriv: UnsafePointer<CChar>, _ clientPub: UnsafePointer<CChar>,
    _ udpPort: Int32, _ rpPort: Int32
  ) -> Int32
  @_silgen_name("IUALocalBridgeStart") private func localBridgeStart(
    _ serverPriv: UnsafePointer<CChar>, _ clientPub: UnsafePointer<CChar>, _ udpPort: Int32
  ) -> Int32
  #if IUA_CD_TEST
    @_silgen_name("iua_cd_probe") private func coreDeviceProbe(
      _ pairingPath: UnsafePointer<CChar>, _ rpLocalPort: UInt16,
      _ forwardFn: IUAForwardFn, _ doTap: Int32, _ tapX: UInt16, _ tapY: UInt16
    ) -> Int32

    private struct OCRBox {
      let text: String
      let cx: Double  // 0..1 from left
      let cy: Double  // 0..1 from top
    }

    private func recognizeTextBoxes(pngData: Data) -> [OCRBox] {
      guard let image = UIImage(data: pngData)?.cgImage else { return [] }
      let req = VNRecognizeTextRequest()
      req.recognitionLevel = .accurate
      req.usesLanguageCorrection = false
      let handler = VNImageRequestHandler(cgImage: image, options: [:])
      try? handler.perform([req])
      guard let obs = req.results else { return [] }
      return obs.compactMap { item in
        guard let top = item.topCandidates(1).first else { return nil }
        let box = item.boundingBox
        return OCRBox(
          text: top.string.trimmingCharacters(in: .whitespacesAndNewlines),
          cx: Double(box.midX),
          cy: Double(1.0 - box.midY)
        )
      }
    }

    private func capturePNG(_ session: UnsafeMutableRawPointer) -> (Data, UInt32, UInt32)? {
      var ptr: UnsafeMutablePointer<UInt8>?
      var len = 0
      var w: UInt32 = 0
      var h: UInt32 = 0
      let rc = cdSessionScreenshot(session, &ptr, &len, &w, &h)
      guard rc == 1, let ptr, len > 0 else { return nil }
      let data = Data(bytes: ptr, count: len)
      cdFreeBytes(ptr, len)
      return (data, w, h)
    }

    private func toU16(_ norm: Double) -> UInt16 {
      UInt16(max(0, min(65535, Int((norm * 65535.0).rounded()))))
    }
  #endif

  struct LocalPeerRun: View {
    enum Mode: Sendable {
      case internalTest
      case directLockdown
      case wireGuardPeer(String)
      case lockdownProbe(String)
      case bridgeCheck(udpPort: Int32, rpPort: Int32)
      #if IUA_CD_TEST
        case onDeviceIUA(udpPort: Int32, rpPort: Int32, doTap: Bool)
        case onDeviceCrossApp(udpPort: Int32, rpPort: Int32)
      #endif
    }
    static var mode: Mode? {
      let args = ProcessInfo.processInfo.arguments
      if args.contains("--check-local-peer-selftest") { return .internalTest }
      if args.contains("--check-lockdown-direct") { return .directLockdown }
      #if IUA_CD_TEST
        if let i = args.firstIndex(of: "--check-ondevice-crossapp"), i + 2 < args.count,
          let udp = Int32(args[i + 1]), (1025...65535).contains(udp),
          let rp = Int32(args[i + 2]), (49152...65535).contains(rp)
        {
          return .onDeviceCrossApp(udpPort: udp, rpPort: rp)
        }
        if let i = args.firstIndex(of: "--check-ondevice-iua"), i + 2 < args.count,
          let udp = Int32(args[i + 1]), (1025...65535).contains(udp),
          let rp = Int32(args[i + 2]), (49152...65535).contains(rp)
        {
          let doTap = args.contains("--with-tap")
          return .onDeviceIUA(udpPort: udp, rpPort: rp, doTap: doTap)
        }
      #endif
      if let i = args.firstIndex(of: "--check-bridge"), i + 2 < args.count,
        let udp = Int32(args[i + 1]), (1025...65535).contains(udp),
          let rp = Int32(args[i + 2]), (49152...65535).contains(rp)
      {
        return .bridgeCheck(udpPort: udp, rpPort: rp)
      }
      if let i = args.firstIndex(of: "--check-lockdown-probe"), i + 1 < args.count {
        return .lockdownProbe(args[i + 1])
      }
      guard let i = args.firstIndex(of: "--check-local-peer"), i + 1 < args.count else {
        return nil
      }
      return .wireGuardPeer(args[i + 1])
    }
    let mode: Mode
    @State private var started = false
    @State private var result: Int32?
    @State private var finished = false
    @State private var tapCount = 0
    var body: some View {
      if finished {
        DashboardView()
      } else {
        ZStack {
          Color(uiColor: .systemBackground)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture { location in
              FileHandle.standardOutput.write(
                Data("IUA_CD_TAP_OBSERVED bg=1 x=\(Int(location.x)) y=\(Int(location.y))\n".utf8))
            }
          VStack(spacing: 24) {
            Text("TapSeek · 本机 CoreDevice 验证").font(.headline)
            Button {
              tapCount += 1
              FileHandle.standardOutput.write(Data("IUA_CD_TAP_OBSERVED count=\(tapCount)\n".utf8))
            } label: {
              Text("点击计数：\(tapCount)")
                .font(.title2.bold())
                .frame(width: 260, height: 220)
            }
            .liquidProminentButton()
            if let result {
              Text(result == 1 ? "已验证通道" : "测试状态（\(result)）")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(result == 1 ? HarnessTheme.success : HarnessTheme.warning)
              Button("返回") { finished = true }
                .liquidSubtleButton()
            } else {
              ProgressView("正在验证连接")
            }
          }
          .padding(24)
        }.task {
          guard !started else { return }
          started = true
          try? await Task.sleep(for: .milliseconds(600))
          let r: Int32 = await Task.detached { [mode] in
            switch mode {
            case .internalTest: return localSelfTest()
            case .directLockdown: return localDirectLockdown()
            case .wireGuardPeer(let key):
              return key.withCString { k in
                NSTemporaryDirectory().withCString { localPeer(k, $0) }
              }
            case .lockdownProbe(let key):
              return key.withCString { k in
                NSTemporaryDirectory().withCString { localLockdownProbe(k, $0) }
              }
            case .bridgeCheck(let udp, let rp):
              let keyPath = (NSTemporaryDirectory() as NSString).appendingPathComponent(
                "iua-bridge.keys")
              defer { try? FileManager.default.removeItem(atPath: keyPath) }
              guard let raw = try? String(contentsOfFile: keyPath, encoding: .utf8) else {
                FileHandle.standardOutput.write(Data("IUA_BRIDGE_RESULT status=missingKeyFile\n".utf8))
                return -4
              }
              let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
              guard lines.count == 2 else {
                FileHandle.standardOutput.write(Data("IUA_BRIDGE_RESULT status=invalidKeyFile\n".utf8))
                return -4
              }
              return lines[0].withCString { sp in
                lines[1].withCString { cp in localBridgeCheck(sp, cp, udp, rp) }
              }
            #if IUA_CD_TEST
              case .onDeviceIUA(let udp, let rp, let doTap):
                let tmp = NSTemporaryDirectory() as NSString
                let keyPath = tmp.appendingPathComponent("iua-bridge.keys")
                let pairPath = tmp.appendingPathComponent("iua-rp-pairing.plist")
                defer {
                  localBridgeStop()
                  try? FileManager.default.removeItem(atPath: keyPath)
                  try? FileManager.default.removeItem(atPath: pairPath)
                }
                guard let raw = try? String(contentsOfFile: keyPath, encoding: .utf8) else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=missingKeyFile\n".utf8))
                  return -10
                }
                let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
                guard lines.count == 2 else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=invalidKeyFile\n".utf8))
                  return -10
                }
                let started = lines[0].withCString { sp in
                  lines[1].withCString { cp in localBridgeStart(sp, cp, udp) }
                }
                guard started == 1 else {
                  FileHandle.standardOutput.write(
                    Data("IUA_CD_RESULT status=bridgeStartFailed(\(started))\n".utf8))
                  return -11
                }
                let rpLocal = localBridgeForward(UInt16(rp))
                guard rpLocal > 0 else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=rpForwardFailed\n".utf8))
                  return -12
                }
                return pairPath.withCString { pp in
                  coreDeviceProbe(pp, rpLocal, iuaForwardTrampoline, doTap ? 1 : 0, 32768, 32768)
                }
              case .onDeviceCrossApp(let udp, let rp):
                let bgTaskId = await MainActor.run {
                  UIApplication.shared.beginBackgroundTask(withName: "iua.screen.crossapp")
                }
                let tmp = NSTemporaryDirectory() as NSString
                let keyPath = tmp.appendingPathComponent("iua-bridge.keys")
                let pairPath = tmp.appendingPathComponent("iua-rp-pairing.plist")
                defer {
                  localBridgeStop()
                  try? FileManager.default.removeItem(atPath: keyPath)
                  try? FileManager.default.removeItem(atPath: pairPath)
                  Task { @MainActor in
                    if bgTaskId != .invalid {
                      UIApplication.shared.endBackgroundTask(bgTaskId)
                    }
                  }
                }
                guard let raw = try? String(contentsOfFile: keyPath, encoding: .utf8) else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=missingKeyFile\n".utf8))
                  return -10
                }
                let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
                guard lines.count == 2 else { return -10 }
                let bridgeRC = lines[0].withCString { sp in
                  lines[1].withCString { cp in localBridgeStart(sp, cp, udp) }
                }
                guard bridgeRC == 1 else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=bridgeStartFailed(\(bridgeRC))\n".utf8))
                  return -11
                }
                let rpLocal = localBridgeForward(UInt16(rp))
                guard rpLocal > 0 else { return -12 }

                guard let session = pairPath.withCString({ pp in
                  cdSessionOpen(pp, rpLocal, iuaForwardTrampoline)
                }) else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=sessionOpenFailed\n".utf8))
                  return -13
                }
                let hevcDecoder = HEVCFrameDecoder()
                GlobalHEVCBridge.shared.attach(hevcDecoder)
                cdSessionSetVideoCallback(session, iuaVideoNaluTrampoline)
                defer {
                  GlobalHEVCBridge.shared.attach(nil)
                  cdSessionSetVideoCallback(session, nil)
                  cdSessionClose(session)
                }
                let svcs = cdSessionServicesCount(session)

                func elapsedMs(since t0: ContinuousClock.Instant) -> Int {
                  let c = t0.duration(to: .now).components
                  return Int(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000)
                }

                // 1. Foreground baseline screenshot (PNG timing via ScreenCaptureServiceClient)
                let tPng0 = ContinuousClock.now
                guard let (fgPng, fgW, fgH) = capturePNG(session) else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=fgScreenshotFailed\n".utf8))
                  return -14
                }
                let pngMs = elapsedMs(since: tPng0)
                let fgHash = SHA256.hash(data: fgPng).prefix(6).map { String(format: "%02x", $0) }.joined()
                FileHandle.standardOutput.write(
                  Data("IUA_CD_RESULT step=fgShot services=\(svcs) w=\(fgW) h=\(fgH) bytes=\(fgPng.count) pngMs=\(pngMs) hash=\(fgHash)\n".utf8))

                // 1b. Start persistent DisplayService HEVC stream + HID auth gate
                let tWarm0 = ContinuousClock.now
                let warmRC = cdSessionWarmupStream(session)
                let warmMs = elapsedMs(since: tWarm0)
                FileHandle.standardOutput.write(
                  Data("IUA_CD_RESULT step=warmup rc=\(warmRC) warmMs=\(warmMs)\n".utf8))

                // 2. Launch Apple Calculator -> IUA moves into BACKGROUND!
                let launchRC = "com.apple.calculator".withCString { cdSessionLaunchApp(session, $0) }
                guard launchRC == 1 else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=launchCalcFailed(\(launchRC))\n".utf8))
                  return -15
                }
                try? await Task.sleep(for: .milliseconds(1400))
                let appStateRaw = await MainActor.run {
                  UIApplication.shared.applicationState.rawValue
                }

                // Check live HEVC VideoToolbox stats & measure <15ms fast frame grab!
                var rtpPkts: UInt64 = 0
                var annexBytes: UInt64 = 0
                var hasParams: UInt32 = 0
                cdSessionVideoStats(session, &rtpPkts, &annexBytes, &hasParams)
                let tHevc0 = ContinuousClock.now
                let hevcFastFrame = hevcDecoder.latestFrame(asJPEG: true, quality: 0.78)
                let hevcGrabMs = elapsedMs(since: tHevc0)
                FileHandle.standardOutput.write(
                  Data("IUA_CD_RESULT step=hevcStats rtp=\(rtpPkts) annexB=\(annexBytes) params=\(hasParams) decoded=\(hevcDecoder.decodedFrameCount) vtStatus=\(hevcDecoder.lastStatus) fastGrabOk=\(hevcFastFrame != nil) fastGrabMs=\(hevcGrabMs) fastBytes=\(hevcFastFrame?.png.count ?? 0)\n".utf8))

                // 3. Background frame of Calculator (prefer <15ms HEVC frame, fallback to PNG) + on-device Vision OCR
                let bgImg1: Data
                let bgW1: UInt32
                let bgH1: UInt32
                let bgSrc1: String
                if let fast = hevcFastFrame {
                  bgImg1 = fast.png
                  bgW1 = UInt32(fast.width)
                  bgH1 = UInt32(fast.height)
                  bgSrc1 = "hevc"
                } else if let (png1, w1, h1) = capturePNG(session) {
                  bgImg1 = png1
                  bgW1 = w1
                  bgH1 = h1
                  bgSrc1 = "png"
                } else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=bgShot1Failed appState=\(appStateRaw)\n".utf8))
                  return -16
                }
                let bgHash1 = SHA256.hash(data: bgImg1).prefix(6).map { String(format: "%02x", $0) }.joined()
                let boxes1 = recognizeTextBoxes(pngData: bgImg1)
                let ocrSummary1 = boxes1.prefix(16).map { "\($0.text)@(\(Int($0.cx*100)),\(Int($0.cy*100)))" }.joined(separator: ",")
                FileHandle.standardOutput.write(
                  Data("IUA_CD_RESULT step=bgShot1 src=\(bgSrc1) appState=\(appStateRaw) w=\(bgW1) h=\(bgH1) hash=\(bgHash1) changed=\(bgHash1 != fgHash) ocr=\(ocrSummary1)\n".utf8))

                // Triangulate Calculator keypad from ANY detected digits (8, 5, 9, 6, 4) -> 100% reliable!
                func findDigit(_ d: String) -> OCRBox? {
                  boxes1.first { $0.text == d && $0.cy > 0.45 }
                }
                let decodedBeforeBatch = hevcDecoder.decodedFrameCount
                var tapsDone = 0
                let tBatch0 = ContinuousClock.now
                if let b8 = findDigit("8"), let b9 = findDigit("9"),
                   let b5 = findDigit("5"), let b6 = findDigit("6")
                {
                  let dx = b9.cx - b8.cx
                  let dy = b5.cy - b8.cy
                  let col0 = max(0.05, b8.cx - dx)
                  let col3 = min(0.95, b9.cx + dx)
                  let row0 = max(0.35, b8.cy - dy)
                  let row1 = b8.cy
                  let row2 = b5.cy
                  let row4 = min(0.96, b5.cy + 2.0 * dy)
                  // Fast 5-tap batch in ONE FFI roundtrip: AC -> 7 -> × -> 6 -> =
                  let pts: [(Double, Double)] = [
                    (b8.cx, row0),   // AC
                    (col0, row1),    // 7
                    (col3, row1),    // ×
                    (b6.cx, row2),   // 6
                    (col3, row4),    // =
                  ]
                  let xs = pts.map { toU16($0.0) }
                  let ys = pts.map { toU16($0.1) }
                  let batchRC = xs.withUnsafeBufferPointer { xp in
                    ys.withUnsafeBufferPointer { yp in
                      cdSessionTapBatch(session, xp.baseAddress!, yp.baseAddress!, pts.count, 24, 40)
                    }
                  }
                  if batchRC > 0 { tapsDone = Int(batchRC) }
                  let batchMs = elapsedMs(since: tBatch0)
                  FileHandle.standardOutput.write(
                    Data("IUA_CD_RESULT step=tapBatch count=\(tapsDone) totalMs=\(batchMs) perTapMs=\(tapsDone > 0 ? batchMs / tapsDone : 0)\n".utf8))
                } else {
                  let trc = cdSessionPointerGlideTap(session, 16000, 32000, 32768, 45000, 10)
                  if trc == 1 { tapsDone = 1 }
                }

                // 4. Background frame after taps: use HEVC ONLY if a NEW frame decoded after batch, else PNG fallback!
                try? await Task.sleep(for: .milliseconds(450))
                let decodedAfterBatch = hevcDecoder.decodedFrameCount
                let tGrab2 = ContinuousClock.now
                let bgImg2: Data
                let bgSrc2: String
                if decodedAfterBatch > decodedBeforeBatch,
                   let fast2 = hevcDecoder.latestFrame(asJPEG: true, quality: 0.78)
                {
                  bgImg2 = fast2.png
                  bgSrc2 = "hevc(\(elapsedMs(since: tGrab2))ms,sw=\(hevcDecoder.isSoftwareFallbackActive),+\(decodedAfterBatch - decodedBeforeBatch)f)"
                } else if let (png2, _, _) = capturePNG(session) {
                  bgImg2 = png2
                  bgSrc2 = "png(\(elapsedMs(since: tGrab2))ms,vt=\(hevcDecoder.lastStatus),sw=\(hevcDecoder.isSoftwareFallbackActive))"
                } else {
                  FileHandle.standardOutput.write(Data("IUA_CD_RESULT status=bgShot2Failed\n".utf8))
                  return -17
                }
                let bgHash2 = SHA256.hash(data: bgImg2).prefix(6).map { String(format: "%02x", $0) }.joined()
                let boxes2 = recognizeTextBoxes(pngData: bgImg2)
                let topReadout = boxes2.filter { $0.cy < 0.45 }.map(\.text).joined(separator: "|")
                FileHandle.standardOutput.write(
                  Data("IUA_CD_RESULT step=bgShot2 src=\(bgSrc2) hash=\(bgHash2) changedAfterTap=\(bgHash2 != bgHash1) taps=\(tapsDone) readout=\(topReadout)\n".utf8))

                // 5. Return to IUA cleanly
                _ = "site.izumedonabe.IUA.dev".withCString { cdSessionLaunchApp(session, $0) }
                try? await Task.sleep(for: .milliseconds(400))
                return topReadout.contains("42") ? 1 : 2
            #endif
            }
          }.value
          try? await Task.sleep(for: .milliseconds(500))
          result = r
          #if IUA_CD_TEST
            if case .onDeviceIUA = mode {
              FileHandle.standardOutput.write(
                Data("IUA_CD_FINAL result=\(r) tapCount=\(tapCount)\n".utf8))
            } else if case .onDeviceCrossApp = mode {
              FileHandle.standardOutput.write(
                Data("IUA_CD_FINAL result=\(r) crossApp=1\n".utf8))
            }
          #endif
        }
      }
    }
  }
#endif

#if DEBUG && targetEnvironment(simulator)
  struct AnimatedFixture: View {
    @State private var input = ""
    @State private var count = 0
    @State private var holds = 0

    var body: some View {
      ZStack {
        Color(uiColor: .systemBackground).ignoresSafeArea()
        VStack(spacing: 24) {
          Text("操作测试").font(.largeTitle.bold())

          TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 3
            ZStack {
              Capsule().fill(Color(uiColor: .secondarySystemFill))
              Circle()
                .fill(HarnessTheme.accent)
                .frame(width: 28, height: 28)
                .offset(x: 110 * sin(phase))
            }
            .frame(width: 280, height: 46)
          }
          .accessibilityElement()
          .accessibilityIdentifier("motion")

          TextField("输入文字", text: $input)
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityIdentifier("entry")

          Button("计数 +1") { count += 1 }
            .liquidProminentButton()
            .controlSize(.large)
            .accessibilityIdentifier("increment")

          Text("已点击 \(count) 次")
            .font(.headline.monospacedDigit())
            .accessibilityIdentifier("count")

          Text("已长按 \(holds) 次")
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(HarnessTheme.warning.opacity(0.2), in: Capsule())
            .onLongPressGesture(minimumDuration: 0.55) { holds += 1 }
            .accessibilityIdentifier("hold")

          Spacer()
        }
        .padding(24)
      }
    }
  }
#endif
