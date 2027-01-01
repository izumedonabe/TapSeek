import AgentCore
import Foundation
import XCTest

final class CoreDeviceDriverTests: XCTestCase {
  final class MockBackend: ScreenAutomationBackend, @unchecked Sendable {
    let lock = NSLock()
    var log: [String] = []
    var axVisualsError: Error?
    var releaseControlError: Error?
    let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])

    func screenshot() async throws -> ScreenFrame {
      lock.withLock { log.append("screenshot") }
      return ScreenFrame(png: fakePNG, width: 1290, height: 2796)
    }
    func tap(x: UInt16, y: UInt16) async throws {
      lock.withLock { log.append("tap(\(x),\(y))") }
    }
    func longPress(x: UInt16, y: UInt16, durationMs: UInt32) async throws {
      lock.withLock { log.append("longPress(\(x),\(y),\(durationMs))") }
    }
    func drag(x1: UInt16, y1: UInt16, x2: UInt16, y2: UInt16, steps: UInt32, delayMs: UInt32) async throws {
      lock.withLock { log.append("drag(\(x1),\(y1)->\(x2),\(y2))") }
    }
    func typeText(_ text: String) async throws {
      lock.withLock { log.append("type(\(text))") }
    }
    func pressKey(usage: UInt64) async throws {
      lock.withLock { log.append("key(\(usage))") }
    }
    func launchApp(bundleID: String) async throws {
      lock.withLock { log.append("launch(\(bundleID))") }
    }
    func axVisuals(enabled: Bool) async throws {
      let err = lock.withLock { () -> Error? in
        log.append("axVisuals(\(enabled))")
        return axVisualsError
      }
      if let err { throw err }
    }
    func releaseControl() async throws {
      let err = lock.withLock { () -> Error? in
        log.append("releaseControl")
        return releaseControlError
      }
      if let err { throw err }
    }
    func close() async {
      lock.withLock { log.append("close") }
    }
  }

  @MainActor
  func testCoreDeviceDriverIntegratesWithComputerSession() async throws {
    let backend = MockBackend()
    var trails: [(Pixel, Pixel?)] = []
    let driver = CoreDeviceComputerDriver(
      display: Pixel(1290, 2796),
      backend: backend,
      onTouchEvent: { from, to in trails.append((from, to)) }
    )
    let session = ComputerSession(driver: driver, anthropicProfile: .iPhone)

    // OpenAI batch: click + type -> auto trailing screenshot
    let openAICall = try JSONSerialization.data(withJSONObject: [
      "type": "computer_call",
      "call_id": "c_oa_1",
      "actions": [
        ["type": "click", "button": "left", "x": 645, "y": 1398],
        ["type": "type", "text": "42"],
      ],
    ] as [String: Any])
    let openAIOut = try await session.openAI(openAICall)
    let openAIJSON = try JSONSerialization.jsonObject(with: openAIOut) as? [String: Any]
    XCTAssertEqual(openAIJSON?["call_id"] as? String, "c_oa_1")

    // Anthropic batch press (long press at center)
    let anthTurn = try JSONSerialization.data(withJSONObject: [
      "type": "message",
      "role": "assistant",
      "stop_reason": "tool_use",
      "content": [
        [
          "type": "tool_use", "toolset_name": "computer", "id": "t1",
          "name": "mouse_move", "input": ["coordinate": [645, 1398]],
        ],
        [
          "type": "tool_use", "toolset_name": "computer", "id": "t2",
          "name": "left_mouse_down", "input": [:],
        ],
        [
          "type": "tool_use", "toolset_name": "computer", "id": "t3",
          "name": "wait", "input": ["duration": 0.4],
        ],
        [
          "type": "tool_use", "toolset_name": "computer", "id": "t4",
          "name": "left_mouse_up", "input": [:],
        ],
      ],
    ] as [String: Any])
    _ = try await session.anthropicTurn(anthTurn)

    let recorded = backend.lock.withLock { backend.log }
    XCTAssertTrue(recorded.contains("tap(32793,32780)") || recorded.contains { $0.hasPrefix("tap(327") })
    XCTAssertTrue(recorded.contains("type(42)"))
    XCTAssertTrue(recorded.contains("screenshot"))
    XCTAssertTrue(recorded.contains { $0.hasPrefix("longPress(327") && $0.contains(",400)") })
    XCTAssertEqual(trails.count, 2)
  }

  func testHIDKeyMapBasics() {
    XCTAssertEqual(HIDKeyMap.usage(for: " "), 0x2C)
    XCTAssertEqual(HIDKeyMap.usage(for: " Space "), 0x2C)
    XCTAssertNil(HIDKeyMap.usage(for: ""))
    XCTAssertEqual(HIDKeyMap.usage(for: "Return"), 0x28)
    XCTAssertEqual(HIDKeyMap.usage(for: "backspace"), 0x2A)
    XCTAssertEqual(HIDKeyMap.usage(for: "a"), 0x04)
    XCTAssertEqual(HIDKeyMap.usage(for: "0"), 0x27)
  }

  func testHEVCAnnexBNALUSplitting() {
    let sample = Data([
      0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0xAA, 0xBB,  // VPS (nalType = 32)
      0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0xCC,        // SPS (nalType = 33)
      0x00, 0x00, 0x00, 0x01, 0x44, 0x01, 0xDD, 0xEE,  // PPS (nalType = 34)
    ])
    let nalus = HEVCFrameDecoder.splitAnnexBNALUs(sample)
    XCTAssertEqual(nalus.count, 3)
    XCTAssertEqual((nalus[0][0] >> 1) & 0x3F, 32)
    XCTAssertEqual((nalus[1][0] >> 1) & 0x3F, 33)
    XCTAssertEqual((nalus[2][0] >> 1) & 0x3F, 34)
  }

  func testHEVCFrameDecoderConcurrentFeedAndResetDoesNotDeadlock() async {
    let decoder = HEVCFrameDecoder()
    let sample = Data([
      0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0xAA, 0xBB,
      0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0xCC,
      0x00, 0x00, 0x00, 0x01, 0x44, 0x01, 0xDD, 0xEE,
      0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0x11, 0x22,
    ])
    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        for _ in 0..<40 {
          decoder.feedAnnexB(sample)
        }
      }
      group.addTask {
        for _ in 0..<40 {
          decoder.reset()
        }
      }
    }
    decoder.reset()
    XCTAssertFalse(decoder.hasFrame)
  }

  func testAXTreeFormatterFilterAndDiffOnly() {
    let snap1 = AXTreeSnapshot(
      source: "native_ios_axAuditDaemon",
      count: 3,
      elapsed_ms: 420,
      visuals_on: false,
      text_tree: """
      [0] key "7" id="Seven" actions=[Activate]
      [1] key "8" id="Eight" actions=[Activate]
      [2] key "等于" id="Equals" actions=[Activate]
      """,
      elements: []
    )
    let (filtered, lines1) = AXTreeFormatter.format(
      snapshot: snap1, previousLines: nil, filter: "7|等于", diffOnly: false)
    XCTAssertTrue(filtered.contains("matched 2"))
    XCTAssertTrue(filtered.contains("\"7\""))
    XCTAssertTrue(filtered.contains("\"等于\""))
    XCTAssertFalse(filtered.contains("\"8\""))

    // Same elements with shifted index -> no UI changes
    let snapShifted = AXTreeSnapshot(
      source: "native_ios_axAuditDaemon",
      count: 3,
      elapsed_ms: 310,
      visuals_on: false,
      text_tree: """
      [5] key "7" id="Seven" actions=[Activate]
      [6] key "8" id="Eight" actions=[Activate]
      [7] key "等于" id="Equals" actions=[Activate]
      """,
      elements: []
    )
    let (noChange, lines2) = AXTreeFormatter.format(
      snapshot: snapShifted, previousLines: lines1, filter: nil, diffOnly: true)
    XCTAssertTrue(noChange.contains("no UI changes"))

    // One added element, one removed element -> diff +1/-1
    let snapChanged = AXTreeSnapshot(
      source: "native_ios_axAuditDaemon",
      count: 3,
      elapsed_ms: 330,
      visuals_on: false,
      text_tree: """
      [0] key "7" id="Seven" actions=[Activate]
      [1] key "等于" id="Equals" actions=[Activate]
      [2] text "42" id="Result"
      """,
      elements: []
    )
    let (diffed, _) = AXTreeFormatter.format(
      snapshot: snapChanged, previousLines: lines2, filter: nil, diffOnly: true)
    XCTAssertTrue(diffed.contains("diff +1/-1"))
    XCTAssertTrue(diffed.contains("+ [2] text \"42\""))
    XCTAssertTrue(diffed.contains("- [6] key \"8\""))
  }

  func testAXTreeSnapshotDecodesStructuredMetadata() throws {
    let json = """
    {
      "source": "native_ios_devicesApp",
      "count": 1,
      "elapsed_ms": 112,
      "visuals_on": false,
      "text_tree": "[0] key \\"下一个键盘\\" val=\\"TapSeek Keyboard\\" @(38,815,44,44)",
      "app_pid": 5490,
      "app_bundle_id": "com.tencent.xin",
      "app_name": "微信",
      "root_w": 393.0,
      "root_h": 852.0,
      "elements": [
        {
          "index": 0,
          "role": "key",
          "label": "下一个键盘",
          "value": "TapSeek Keyboard",
          "caption": "",
          "identifier": "NextKeyboard",
          "actions": ["Activate"],
          "visible": true,
          "frame": {"x": 16.0, "y": 793.0, "w": 44.0, "h": 44.0}
        }
      ]
    }
    """
    let snap = try JSONDecoder().decode(AXTreeSnapshot.self, from: Data(json.utf8))
    XCTAssertEqual(snap.root_w, 393.0)
    XCTAssertEqual(snap.root_h, 852.0)
    XCTAssertEqual(snap.elements.first?.value, "TapSeek Keyboard")
    XCTAssertEqual(snap.elements.first?.visible, true)
    XCTAssertEqual(snap.elements.first?.frame, AXElementFrame(x: 16, y: 793, w: 44, h: 44))
  }

  func testKeyboardSwitcherResolverDirectValueHitAndMenuFallback() {
    let globeDirect = AXTreeElement(
      index: 10, role: "key", label: "下一个键盘", value: "TapSeek Keyboard — TapSeek",
      frame: AXElementFrame(x: 16, y: 790, w: 44, h: 44), visible: true
    )
    let snapDirect = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 1, elapsed_ms: 80, visuals_on: false,
      text_tree: "", elements: [globeDirect],
      app_pid: 5490, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852
    )
    if case .tapDirectly(let pt, let val) = KeyboardSwitcherResolver.resolveGlobePlan(from: snapDirect) {
      XCTAssertEqual(val, "TapSeek Keyboard — TapSeek")
      XCTAssertEqual(pt.nx, (16.0 + 22.0) / 393.0, accuracy: 0.001)
      XCTAssertEqual(pt.ny, (790.0 + 22.0) / 852.0, accuracy: 0.001)
    } else {
      XCTFail("Expected tapDirectly when globe value matches TapSeek")
    }

    // When globe value is another IME (e.g. WeChat IME), resolver asks for long-press menu.
    let globeOther = AXTreeElement(
      index: 10, role: "button", label: "Next keyboard", value: "廣東話手寫",
      frame: AXElementFrame(x: 16, y: 790, w: 44, h: 44), visible: true
    )
    let snapOther = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 1, elapsed_ms: 80, visuals_on: false,
      text_tree: "", elements: [globeOther],
      app_pid: 5490, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852
    )
    if case .longPressForMenu(let pt, let val) = KeyboardSwitcherResolver.resolveGlobePlan(from: snapOther) {
      XCTAssertEqual(val, "廣東話手寫")
      XCTAssertGreaterThan(pt.ny, 0.9)
    } else {
      XCTFail("Expected longPressForMenu when globe value is not TapSeek")
    }

    // Long-press menu with overlapping cell + label at same center deduplicates cleanly to 1 hit.
    let otherRow = AXTreeElement(
      index: 0, role: "cell", class_name: "UIInputSwitcherTableCell", label: "简体拼音",
      frame: AXElementFrame(x: 20, y: 472, w: 240, h: 44), visible: true, visible_known: true
    )
    let menuCell = AXTreeElement(
      index: 1, role: "cell", class_name: "UIInputSwitcherTableCell", label: "TapSeek Keyboard — TapSeek",
      frame: AXElementFrame(x: 20, y: 520, w: 240, h: 44), visible: true, visible_known: true
    )
    let menuText = AXTreeElement(
      index: 2, role: "text", label: "TapSeek Keyboard — TapSeek",
      frame: AXElementFrame(x: 24, y: 522, w: 230, h: 40), visible: true, visible_known: true
    )
    let snapMenu = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 4, elapsed_ms: 90, visuals_on: false,
      text_tree: "", elements: [globeOther, otherRow, menuCell, menuText],
      app_pid: 5490, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    if case .tapMenuItem(let pt, let label) = KeyboardSwitcherResolver.resolveMenuItem(
      from: snapMenu, expectedBundleID: "com.tencent.xin", expectedPID: 5490
    ) {
      XCTAssertTrue(label.contains("TapSeek Keyboard"))
      XCTAssertEqual(pt.nx, (20.0 + 120.0) / 393.0, accuracy: 0.01)
    } else {
      XCTFail("Expected unique deduplicated menu item hit")
    }
  }

  func testKeyboardSwitcherResolverFailsClosedOnAmbiguousOrInvalidState() {
    // Rejects self app
    let globe = AXTreeElement(
      index: 1, role: "key", label: "下一个键盘", value: "TapSeek Keyboard",
      frame: AXElementFrame(x: 16, y: 790, w: 44, h: 44), visible: true, visible_known: true
    )
    let selfSnap = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 1, elapsed_ms: 50, visuals_on: false,
      text_tree: "", elements: [globe],
      app_pid: 1234, app_bundle_id: "site.izumedonabe.IUA.dev", app_name: "TapSeek",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    if case .unavailable = KeyboardSwitcherResolver.resolveGlobePlan(from: selfSnap) {
      // expected
    } else {
      XCTFail("Should fail closed when foreground app is TapSeek itself")
    }

    // Rejects unreliable fallback root dimensions (P1-06)
    let unreliableSnap = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 1, elapsed_ms: 50, visuals_on: false,
      text_tree: "", elements: [globe],
      app_pid: 5490, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 430, root_h: 932, root_frame_reliable: false
    )
    if case .unavailable = KeyboardSwitcherResolver.resolveGlobePlan(from: unreliableSnap) {
      // expected
    } else {
      XCTFail("Should fail closed when root_frame_reliable is false")
    }

    // Rejects unknown visibility (P1-05)
    let unknownVisGlobe = AXTreeElement(
      index: 1, role: "key", label: "下一个键盘", value: "TapSeek Keyboard",
      frame: AXElementFrame(x: 16, y: 790, w: 44, h: 44), visible: true, visible_known: false
    )
    let unknownVisSnap = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 1, elapsed_ms: 50, visuals_on: false,
      text_tree: "", elements: [unknownVisGlobe],
      app_pid: 5490, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    if case .unavailable = KeyboardSwitcherResolver.resolveGlobePlan(from: unknownVisSnap) {
      // expected
    } else {
      XCTFail("Should reject elements whose AX visibility is unknown")
    }

    // Rejects ordinary chat/page text matching "TapSeek Keyboard" when no switcher menu exists (P1-05)
    let chatBubble = AXTreeElement(
      index: 1, role: "text", label: "TapSeek Keyboard",
      frame: AXElementFrame(x: 20, y: 520, w: 220, h: 44), visible: true, visible_known: true
    )
    let chatSnap = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 1, elapsed_ms: 50, visuals_on: false,
      text_tree: "", elements: [chatBubble],
      app_pid: 5490, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    if case .unavailable = KeyboardSwitcherResolver.resolveMenuItem(
      from: chatSnap, expectedBundleID: "com.tencent.xin", expectedPID: 5490
    ) {
      // expected
    } else {
      XCTFail("Should never match ordinary page text as a keyboard switcher menu item")
    }

    // Rejects hidden or top-bar globe key
    let topGlobe = AXTreeElement(
      index: 1, role: "button", label: "Globe", value: "TapSeek Keyboard",
      frame: AXElementFrame(x: 16, y: 60, w: 44, h: 44), visible: true, visible_known: true
    )
    let hiddenGlobe = AXTreeElement(
      index: 2, role: "key", label: "下一个键盘", value: "TapSeek Keyboard",
      frame: AXElementFrame(x: 16, y: 790, w: 44, h: 44), visible: false, visible_known: true
    )
    let invalidGlobeSnap = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 2, elapsed_ms: 50, visuals_on: false,
      text_tree: "", elements: [topGlobe, hiddenGlobe],
      app_pid: 5490, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    if case .unavailable = KeyboardSwitcherResolver.resolveGlobePlan(from: invalidGlobeSnap) {
      // expected
    } else {
      XCTFail("Should ignore top-bar and hidden globe elements")
    }

    // Rejects spatially distinct duplicate menu items
    let dup1 = AXTreeElement(
      index: 1, role: "cell", class_name: "UIInputSwitcherTableCell", label: "TapSeek Keyboard",
      frame: AXElementFrame(x: 20, y: 400, w: 220, h: 44), visible: true, visible_known: true
    )
    let dup2 = AXTreeElement(
      index: 2, role: "cell", class_name: "UIInputSwitcherTableCell", label: "TapSeek Keyboard",
      frame: AXElementFrame(x: 20, y: 600, w: 220, h: 44), visible: true, visible_known: true
    )
    let dupSnap = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 2, elapsed_ms: 50, visuals_on: false,
      text_tree: "", elements: [dup1, dup2],
      app_pid: 5490, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    if case .unavailable(let reason) = KeyboardSwitcherResolver.resolveMenuItem(
      from: dupSnap, expectedBundleID: "com.tencent.xin", expectedPID: 5490
    ) {
      XCTAssertTrue(reason.contains("多个"))
    } else {
      XCTFail("Should reject ambiguous duplicate menu items")
    }

    // Rejects app switch during menu lookup
    let validItem = AXTreeElement(
      index: 1, role: "cell", class_name: "UIInputSwitcherTableCell", label: "TapSeek Keyboard",
      frame: AXElementFrame(x: 20, y: 520, w: 220, h: 44), visible: true, visible_known: true
    )
    let wrongAppSnap = AXTreeSnapshot(
      source: "native_ios_devicesApp", count: 1, elapsed_ms: 50, visuals_on: false,
      text_tree: "", elements: [validItem],
      app_pid: 9999, app_bundle_id: "com.apple.springboard", app_name: "SpringBoard",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    if case .unavailable = KeyboardSwitcherResolver.resolveMenuItem(
      from: wrongAppSnap, expectedBundleID: "com.tencent.xin", expectedPID: 5490
    ) {
      // expected
    } else {
      XCTFail("Should reject menu lookup if foreground app changed")
    }
  }

  func testKeyboardSwitcherResolverDetectsSystemVsRemoteKeyboard() {
    let sysLayout = AXTreeElement(
      index: 28, role: "element", label: "UIKeyboardLayoutStar Preview",
      frame: AXElementFrame(x: 0, y: 580, w: 393, h: 272), visible: true, visible_known: true
    )
    let sysSnap = AXTreeSnapshot(
      source: "native_ios_devicesapp", count: 1, elapsed_ms: 40, visuals_on: false,
      text_tree: "", elements: [sysLayout],
      app_pid: 1501, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    XCTAssertTrue(KeyboardSwitcherResolver.isSystemKeyboardVisible(in: sysSnap))
    XCTAssertFalse(KeyboardSwitcherResolver.isRemoteCustomKeyboardVisible(in: sysSnap))

    let qwertyKeys = ["Q", "W", "E", "R", "T", "Y"].enumerated().map { idx, ch in
      AXTreeElement(
        index: idx + 1, role: "key", label: ch,
        frame: AXElementFrame(x: Double(idx) * 40, y: 610, w: 36, h: 42),
        visible: true, visible_known: true
      )
    }
    let qwertySnap = AXTreeSnapshot(
      source: "native_ios_devicesapp", count: qwertyKeys.count, elapsed_ms: 40, visuals_on: false,
      text_tree: "", elements: qwertyKeys,
      app_pid: 1501, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    XCTAssertTrue(KeyboardSwitcherResolver.isSystemKeyboardVisible(in: qwertySnap))

    let remoteBridge = AXTreeElement(
      index: 15, role: "element", label: "RemoteViewBridge",
      frame: AXElementFrame(x: 0, y: 600, w: 393, h: 252), visible: true, visible_known: true
    )
    let globe = AXTreeElement(
      index: 16, role: "key", label: "下一个键盘", value: "简体拼音",
      frame: AXElementFrame(x: 10, y: 790, w: 50, h: 44), visible: true, visible_known: true
    )
    let dictation = AXTreeElement(
      index: 17, role: "key", label: "听写", identifier: "dictation",
      frame: AXElementFrame(x: 330, y: 790, w: 50, h: 44), visible: true, visible_known: true
    )
    let remoteSnap = AXTreeSnapshot(
      source: "native_ios_devicesapp", count: 3, elapsed_ms: 40, visuals_on: false,
      text_tree: "", elements: [remoteBridge, globe, dictation],
      app_pid: 1501, app_bundle_id: "com.tencent.xin", app_name: "微信",
      root_w: 393, root_h: 852, root_frame_reliable: true
    )
    XCTAssertTrue(KeyboardSwitcherResolver.isRemoteCustomKeyboardVisible(in: remoteSnap))
    XCTAssertFalse(KeyboardSwitcherResolver.isSystemKeyboardVisible(in: remoteSnap))
  }
}
