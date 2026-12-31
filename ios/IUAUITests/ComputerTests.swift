import AgentCore
import UIKit
import XCTest

/// Confined to our own app under XCUITest. Full image uses one pixel per point.
/// Zoom crops the original high-resolution image, never a previous zoom.
@MainActor
private final class SimulatorDriver: BatchPressDriver {
  let app: XCUIApplication
  let disabledMembers: Set<String> = [
    "middle_click", "hold_key",
  ]
  private var lastCursor: Pixel?
  init(_ app: XCUIApplication) { self.app = app }

  var display: Pixel {
    let frame = app.frame
    return Pixel(Int(frame.width), Int(frame.height))
  }

  private func image(_ region: CGRect? = nil) throws -> ComputerResult {
    let frame = app.frame
    let raw = app.screenshot().image
    guard let cg = raw.cgImage else { throw ComputerError.unavailable }
    let scaleX = CGFloat(cg.width) / frame.width
    let scaleY = CGFloat(cg.height) / frame.height
    let crop = region ?? CGRect(origin: .zero, size: frame.size)
    guard let part = cg.cropping(to: crop.applying(.init(scaleX: scaleX, y: scaleY))) else {
      throw ComputerError.invalidInput
    }
    let factor = min(1, frame.width / CGFloat(part.width), frame.height / CGFloat(part.height))
    let size = CGSize(
      width: max(1, floor(CGFloat(part.width) * factor)),
      height: max(1, floor(CGFloat(part.height) * factor)))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let data = UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
      UIImage(cgImage: part).draw(in: CGRect(origin: .zero, size: size))
    }
    return .png(data)
  }

  private func flags(_ keys: [String]) throws -> XCUIElement.KeyModifierFlags {
    var flags: XCUIElement.KeyModifierFlags = []
    for key in keys {
      switch key.lowercased() {
      case "ctrl", "control": flags.insert(.control)
      case "super", "cmd", "meta", "command": flags.insert(.command)
      case "alt", "option": flags.insert(.option)
      case "shift": flags.insert(.shift)
      default: throw ComputerError.unsupported
      }
    }
    return flags
  }

  private func withModifiers(_ keys: [String], _ body: () -> Void) throws {
    // Setting empty hardware modifiers can stall the simulator's software keyboard.
    if keys.isEmpty {
      body()
    } else {
      XCUIElement.perform(withKeyModifiers: try flags(keys), block: body)
    }
  }

  private func key(_ value: String) throws -> XCUIKeyboardKey {
    let named: [String: XCUIKeyboardKey] = [
      "return": .return, "enter": .return, "escape": .escape, "esc": .escape, "tab": .tab,
      "space": .space, "backspace": .delete, "delete": .forwardDelete,
      "left": .leftArrow, "right": .rightArrow, "up": .upArrow, "down": .downArrow,
      "arrowleft": .leftArrow, "arrowright": .rightArrow, "arrowup": .upArrow,
      "arrowdown": .downArrow,
      "home": .home, "end": .end, "pageup": .pageUp, "pagedown": .pageDown,
    ]
    if let k = named[value.lowercased()] { return k }
    guard value.utf8.count == 1 else { throw ComputerError.unsupported }
    return XCUIKeyboardKey(rawValue: value)
  }

  private func location(_ p: Pixel?) throws -> XCUICoordinate {
    guard let p = p ?? lastCursor else { throw ComputerError.unavailable }
    return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y))
  }

  func press(at point: Pixel, seconds: Double, dragTo end: Pixel?) async throws {
    guard app.state == .runningForeground else { throw ComputerError.unavailable }
    let start = try location(point)
    if let end {
      start.press(forDuration: seconds, thenDragTo: try location(end))
    } else if seconds == 0 {
      start.tap()
    } else {
      start.press(forDuration: seconds)
    }
    lastCursor = end ?? point
  }

  func perform(_ action: ComputerAction) async throws -> ComputerResult {
    guard app.state == .runningForeground else { throw ComputerError.unavailable }
    switch action {
    case .screenshot: return try image()
    case .zoom(let a, let b):
      return try image(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y))
    case .cursor:
      guard let lastCursor else { throw ComputerError.unavailable }
      return .position(lastCursor)
    case .click(let button, let at, let count, let keys):
      let c = try location(at)
      guard [.left, .right].contains(button) else { throw ComputerError.unsupported }
      if count == 3 {
        // XCUI can synthesize a true triple tap on an element, not on arbitrary coordinates.
        let point = c.screenPoint
        let target = app.descendants(matching: .any).allElementsBoundByIndex.last {
          let frame = $0.frame
          return abs(frame.midX - point.x) < 1 && abs(frame.midY - point.y) < 1 && $0.isHittable
        }
        guard let target else { throw ComputerError.unsupported }
        try withModifiers(keys) {
          target.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        }
        lastCursor = at ?? lastCursor
        return .ok
      }
      try withModifiers(keys) {
        if button == .right {
          c.rightClick()
        } else if count == 1 {
          c.tap()
        } else {
          c.doubleTap()
        }
      }
      lastCursor = at ?? lastCursor
    case .move(let p, let keys):
      let c = try location(p)
      try withModifiers(keys) { c.hover() }
      lastCursor = p
    case .drag(let path, let keys):
      // XCT permits one continuous segment. Never silently drop waypoints.
      guard path.count == 2 else { throw ComputerError.unsupported }
      let from = try location(path[0])
      let to = try location(path[1])
      try withModifiers(keys) {
        from.press(forDuration: 0.15, thenDragTo: to)
      }
      lastCursor = path[1]
    case .scroll(let delta, let p, let keys):
      let c = try location(p)
      let dx: CGFloat
      let dy: CGFloat
      switch delta {
      case .pixels(let x, let y):
        dx = CGFloat(x)
        dy = CGFloat(y)
      case .wheel(let direction, let ticks):
        let step = CGFloat(ticks) * 40
        dx = direction == .right ? step : direction == .left ? -step : 0
        dy = direction == .down ? step : direction == .up ? -step : 0
      }
      try withModifiers(keys) {
        c.scroll(byDeltaX: -dx, deltaY: -dy)
      }
      lastCursor = p ?? lastCursor
    case .type(let text): app.typeText(text)
    case .key(let keys, let count):
      guard let last = keys.last else { throw ComputerError.invalidInput }
      let key = try key(last)
      let flags = try flags(Array(keys.dropLast()))
      for _ in 0..<count {
        try Task.checkCancellation()
        guard app.state == .runningForeground else { throw ComputerError.unavailable }
        // The iOS software keyboard ignores an unmodified hardware delete event.
        if flags.isEmpty && key == .delete {
          app.typeText(XCUIKeyboardKey.delete.rawValue)
        } else {
          app.typeKey(key, modifierFlags: flags)
        }
      }
    case .wait(let seconds): try await Task.sleep(for: .seconds(seconds))
    case .leftDown, .leftUp, .hold: throw ComputerError.unsupported
    }
    return .ok
  }
}

@MainActor
final class ComputerTests: XCTestCase {
  func testOneBatchLongPress() async throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--iua-fixture"]
    app.launch()
    let target = app.descendants(matching: .any)["hold"]
    XCTAssertTrue(target.waitForExistence(timeout: 6))
    let frame = target.frame
    let session = ComputerSession(driver: SimulatorDriver(app))
    let data = Data(
      """
      {"type":"message","role":"assistant","stop_reason":"tool_use","content":[
        {"type":"tool_use","toolset_name":"computer","id":"p1","name":"mouse_move","input":{"coordinate":[\(Int(frame.midX)),\(Int(frame.midY))]}},
        {"type":"tool_use","toolset_name":"computer","id":"p2","name":"left_mouse_down","input":{}},
        {"type":"tool_use","toolset_name":"computer","id":"p3","name":"wait","input":{"duration":0.85}},
        {"type":"tool_use","toolset_name":"computer","id":"p4","name":"left_mouse_up","input":{}}
      ]}
      """.utf8)
    let output = try await session.anthropicTurn(data)
    let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
    let results = try XCTUnwrap(reply["content"] as? [[String: Any]])
    XCTAssertEqual(results.compactMap { $0["content"] as? String }, ["OK", "OK", "OK", "OK"])
    XCTAssertEqual(target.label, "已长按 1 次")
    app.buttons["increment"].tap()
    XCTAssertEqual(app.staticTexts["count"].label, "已点击 1 次")
  }

  func testAnimatedScreen() async throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--iua-fixture"]
    app.launch()
    let entry = app.textFields["entry"]
    XCTAssertTrue(entry.waitForExistence(timeout: 6))
    let driver = SimulatorDriver(app)
    let session = ComputerSession(driver: driver)
    let motion = app.otherElements["motion"]
    XCTAssertTrue(motion.exists, app.debugDescription)
    let region = motion.frame
    let crop = ComputerAction.zoom(
      Pixel(Int(region.minX), Int(region.minY)), Pixel(Int(region.maxX), Int(region.maxY)))
    let before = try await driver.perform(crop)
    try await Task.sleep(for: .milliseconds(170))
    var after = try await driver.perform(crop)
    if before == after {
      try await Task.sleep(for: .milliseconds(90))
      after = try await driver.perform(crop)
    }
    XCTAssertNotEqual(before, after, "Animation must actually change pixels")
    let field = entry.frame
    let call = """
      {"type":"computer_call","call_id":"input-1","actions":[
        {"type":"click","x":\(Int(field.midX)),"y":\(Int(field.midY)),"button":"left"},
        {"type":"type","text":"391"}]}
      """
    let output = try await session.openAI(Data(call.utf8))
    let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
    XCTAssertEqual(reply["call_id"] as? String, "input-1")
    XCTAssertEqual(entry.value as? String, "391")
    let image = try XCTUnwrap(reply["output"] as? [String: String])
    let url = try XCTUnwrap(image["image_url"])
    let data = try XCTUnwrap(
      Data(base64Encoded: String(url.dropFirst("data:image/png;base64,".count))))
    let screen = try XCTUnwrap(UIImage(data: data)?.cgImage)
    XCTAssertEqual(Pixel(screen.width, screen.height), driver.display)
    let keys = """
      [{"type":"tool_use","toolset_name":"computer","id":"k1","name":"key","input":{"text":"BackSpace","repeat":2}},
       {"type":"tool_use","toolset_name":"computer","id":"k2","name":"wait","input":{"duration":0.06}}]
      """
    _ = try await session.anthropic(Data(keys.utf8))
    XCTAssertEqual(entry.value as? String, "3")
    let suffix =
      #"{"type":"computer_call","call_id":"input-2","actions":[{"type":"type","text":"91"}]}"#
    _ = try await session.openAI(Data(suffix.utf8))
    XCTAssertEqual(entry.value as? String, "391")
    let b = app.buttons["increment"].frame
    let turn = """
      {"type":"message","role":"assistant","stop_reason":"tool_use","content":[
       {"type":"tool_use","toolset_name":"computer","id":"b1","name":"left_click","input":{"coordinate":[\(Int(b.midX)),\(Int(b.midY))]}},
       {"type":"tool_use","toolset_name":"computer","id":"b2","name":"zoom","input":{"region":[0,0,120,120]}},
       {"type":"tool_use","toolset_name":"computer","id":"b3","name":"screenshot","input":{}}]}
      """
    let response = try await session.anthropicTurn(Data(turn.utf8))
    let message = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
    XCTAssertEqual(message["role"] as? String, "user")
    let results = try XCTUnwrap(message["content"] as? [[String: Any]])
    XCTAssertEqual(results.compactMap { $0["tool_use_id"] as? String }, ["b1", "b2", "b3"])
    XCTAssertEqual(results[0]["content"] as? String, "OK")
    for row in results.dropFirst() {
      let blocks = try XCTUnwrap(row["content"] as? [[String: Any]])
      let source = try XCTUnwrap(blocks.first?["source"] as? [String: String])
      XCTAssertNotNil(UIImage(data: try XCTUnwrap(Data(base64Encoded: source["data"] ?? ""))))
    }
    XCTAssertTrue(results.allSatisfy { $0["is_error"] == nil })
    XCTAssertEqual(app.staticTexts["count"].label, "已点击 1 次")
    let shot = XCTAttachment(screenshot: app.screenshot())
    shot.name = "IUA animated screen"
    shot.lifetime = .keepAlways
    add(shot)
  }
}
