import XCTest

@testable import AgentCore

@MainActor
private class Recorder: ComputerDriver {
  var display = Pixel(430, 932)
  var actions: [ComputerAction] = []
  var reject: ComputerAction?
  var rotate = false
  var disabledMembers = Set<String>()
  func perform(_ action: ComputerAction) async throws -> ComputerResult {
    actions.append(action)
    if rotate { display = Pixel(932, 430) }
    if action == reject { throw ComputerError.unsupported }
    switch action {
    case .screenshot, .zoom: return .png(Data([UInt8(truncatingIfNeeded: actions.count)]))
    case .cursor: return .position(Pixel(5, 6))
    default: return .ok
    }
  }
}

@MainActor
private final class PressRecorder: Recorder, BatchPressDriver {
  var gestures: [(Pixel, Double, Pixel?)] = []
  func press(at point: Pixel, seconds: Double, dragTo end: Pixel?) async throws {
    gestures.append((point, seconds, end))
  }
}

@MainActor
final class ComputerTests: XCTestCase {
  private func open(_ actions: String) -> Data {
    Data("{\"type\":\"computer_call\",\"call_id\":\"call_1\",\"actions\":[\(actions)]}".utf8)
  }
  private func claude(_ rows: [(String, ObjectJSON)]) throws -> Data {
    let input: [ObjectJSON] = rows.enumerated().map { index, pair in
      [
        "type": "tool_use", "id": "c\(index)", "name": pair.0, "toolset_name": "computer",
        "input": pair.1,
      ]
    }
    return try JSONSerialization.data(withJSONObject: input)
  }

  func testPressBatchAndDrag() async throws {
    let driver = PressRecorder()
    let session = ComputerSession(driver: driver)
    let tool = try XCTUnwrap(
      JSONSerialization.jsonObject(with: session.anthropicTool()) as? ObjectJSON)
    let blocked = try XCTUnwrap(tool["configs"] as? [String: [String: Bool]])
    XCTAssertEqual(blocked.count, 5)
    for name in ["mouse_move", "left_mouse_down", "left_mouse_up"] { XCTAssertNil(blocked[name]) }
    let payload = try claude([
      ("mouse_move", ["coordinate": [6, 8]]), ("left_mouse_down", [:]),
      ("wait", ["duration": 0.85]), ("left_mouse_up", [:]),
      ("mouse_move", ["coordinate": [5, 9]]), ("left_mouse_down", [:]),
      ("mouse_move", ["coordinate": [7, 11]]), ("left_mouse_up", [:]), ("screenshot", [:]),
    ])
    let output = try await session.anthropic(payload)
    let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [ObjectJSON])
    XCTAssertEqual(rows.compactMap { $0["tool_use_id"] as? String }, (0...8).map { "c\($0)" })
    XCTAssertTrue(rows.prefix(8).allSatisfy { $0["content"] as? String == "OK" })
    XCTAssertEqual(driver.actions, [.screenshot])
    XCTAssertEqual(driver.gestures.map { $0.0 }, [Pixel(6, 8), Pixel(5, 9)])
    XCTAssertEqual(driver.gestures.map { $0.1 }, [0.85, 0])
    XCTAssertEqual(driver.gestures.map { $0.2 }, [nil, Pixel(7, 11)])
  }

  func testIncompletePressNeverTouchesScreen() async throws {
    let driver = PressRecorder()
    let session = ComputerSession(driver: driver)
    let start: [(String, ObjectJSON)] = [
      ("mouse_move", ["coordinate": [2, 3]]), ("left_mouse_down", [:]),
    ]
    let up: [(String, ObjectJSON)] = [("left_mouse_up", [:])]
    let malformed: [[(String, ObjectJSON)]] = [
      start, up, start + [("screenshot", [:])] + up,
      start + [("wait", ["duration": 5.1])] + up,
      start + [("mouse_move", ["coordinate": [999, 0]])] + up,
      start + [("left_mouse_up", ["unexpected": true])],
    ]
    for calls in malformed {
      let output = try await session.anthropic(claude(calls))
      let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [ObjectJSON])
      XCTAssertEqual(rows.count, calls.count)
      XCTAssertTrue(rows.allSatisfy { $0["is_error"] as? Bool == true })
    }
    driver.disabledMembers = ["left_mouse_up"]
    _ = try await session.anthropic(claude(start + up))
    XCTAssertTrue(driver.actions.isEmpty)
    XCTAssertTrue(driver.gestures.isEmpty)
  }

  func testIPhoneMessages() async throws {
    let driver = Recorder()
    driver.disabledMembers = ["key"]
    let session = ComputerSession(driver: driver)
    let tool = try XCTUnwrap(
      JSONSerialization.jsonObject(with: session.anthropicTool()) as? ObjectJSON)
    let disabled = try XCTUnwrap(tool["configs"] as? [String: [String: Bool]])
    XCTAssertEqual(disabled.count, 9)
    XCTAssertEqual(disabled["cursor_position"]?["enabled"], false)
    XCTAssertEqual(disabled["key"]?["enabled"], false)
    let message = Data(
      """
      {"type":"message","role":"assistant","stop_reason":"tool_use","content":[
        {"type":"thinking","thinking":"..."},
        {"type":"text","text":"type this line"},
        {"type":"tool_use","toolset_name":"computer","id":"a","name":"left_click","input":{"coordinate":[1,2]}},
        {"type":"tool_use","toolset_name":"computer","id":"b","name":"screenshot","input":{}}
      ]}
      """.utf8)
    let result = try await session.anthropicTurn(message)
    let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? ObjectJSON)
    XCTAssertEqual(reply["role"] as? String, "user")
    let items = try XCTUnwrap(reply["content"] as? [ObjectJSON])
    XCTAssertEqual(items.compactMap { $0["tool_use_id"] as? String }, ["a", "b"])
    XCTAssertEqual(items.first?["content"] as? String, "OK")
    XCTAssertTrue(items.allSatisfy { $0["toolset_name"] as? String == "computer" })
    XCTAssertEqual((items.last?["content"] as? [ObjectJSON])?.first?["type"] as? String, "image")
    do {
      _ = try await session.anthropicTurn(message)
      XCTFail("Replayed a click")
    } catch ComputerError.invalidInput {}
    XCTAssertEqual(
      driver.actions, [.click(.left, at: Pixel(1, 2), count: 1, keys: []), .screenshot])
  }

  func testRejectMixedAndIncompleteTurnsBeforeDispatch() async throws {
    let driver = Recorder()
    let session = ComputerSession(driver: driver)
    let valid =
      #"{"type":"tool_use","id":"one","toolset_name":"computer","name":"screenshot","input":{}}"#
    for (reason, blocks) in [
      ("max_tokens", valid), ("tool_use", valid + "," + valid), ("tool_use", ""),
      ("tool_use", valid + #",{"type":"tool_use","id":"two","name":"other","input":{}}"#),
    ] {
      let turn = Data(
        """
        {"type":"message","role":"assistant","stop_reason":"\(reason)","content":[\(blocks)]}
        """.utf8)
      do {
        _ = try await session.anthropicTurn(turn)
        XCTFail()
      } catch ComputerError.invalidInput {}
    }
    XCTAssertTrue(driver.actions.isEmpty)
  }

  func testTouchNeedsExplicitCoordinates() async throws {
    let driver = Recorder()
    let session = ComputerSession(driver: driver)
    for item: (String, ObjectJSON) in [
      ("left_click", [:]), ("scroll", ["scroll_direction": "down", "scroll_amount": 1]),
      ("double_click", ["coordinate": [2, 2], "text": "shift"]), ("cursor_position", [:]),
    ] {
      let response = try await session.anthropic(claude([item, ("screenshot", [:])]))
      let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [ObjectJSON])
      XCTAssertTrue(rows.allSatisfy { $0["is_error"] as? Bool == true })
    }
    XCTAssertTrue(driver.actions.isEmpty)
  }

  func testToolConfigEnforced() async throws {
    let driver = Recorder()
    driver.disabledMembers = ["hold_key"]
    let session = ComputerSession(driver: driver)
    let tool = try XCTUnwrap(
      JSONSerialization.jsonObject(with: session.anthropicTool()) as? ObjectJSON)
    XCTAssertEqual(tool["type"] as? String, "computer_toolset_20260801")
    XCTAssertEqual((tool["configs"] as? [String: [String: Bool]])?["hold_key"]?["enabled"], false)
    let call = try claude([("hold_key", ["text": "a", "duration": 0.1])])
    let response = try await session.anthropic(call)
    let result = try XCTUnwrap(
      (JSONSerialization.jsonObject(with: response) as? [ObjectJSON])?.first)
    XCTAssertEqual(result["is_error"] as? Bool, true)
    XCTAssertTrue(driver.actions.isEmpty)
  }

  func testOpenAIAllNine() async throws {
    let driver = Recorder()
    let session = ComputerSession(driver: driver)
    let data = open(
      """
      {"type":"click","button":"right","x":1,"y":2,"keys":["SHIFT"]},
      {"type":"double_click","x":3,"y":4,"keys":null},
      {"type":"drag","path":[{"x":0,"y":0},{"x":10,"y":30},{"x":7,"y":8}]},
      {"type":"move","x":10,"y":20},
      {"type":"scroll","x":1,"y":3,"scroll_x":4,"scroll_y":-201},
      {"type":"keypress","keys":["CTRL","A"]},
      {"type":"type","text":"中文+abc"},
      {"type":"wait"},
      {"type":"screenshot"}
      """)
    let result = try await session.openAI(data)
    XCTAssertEqual(
      driver.actions,
      [
        .click(.right, at: Pixel(1, 2), count: 1, keys: ["SHIFT"]),
        .click(.left, at: Pixel(3, 4), count: 2, keys: []),
        .drag([Pixel(0, 0), Pixel(10, 30), Pixel(7, 8)], keys: []), .move(Pixel(10, 20), keys: []),
        .scroll(.pixels(x: 4, y: -201), at: Pixel(1, 3), keys: []), .key(["CTRL", "A"], count: 1),
        .type("中文+abc"), .wait(seconds: 2), .screenshot,
      ])
    let output = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? ObjectJSON)
    XCTAssertEqual(output["call_id"] as? String, "call_1")
    XCTAssertEqual(output["type"] as? String, "computer_call_output")
    XCTAssertEqual(
      (output["output"] as? ObjectJSON)?["image_url"] as? String, "data:image/png;base64,CQ==")
  }

  func testAnthropicAllSeventeen() async throws {
    let driver = Recorder()
    let session = ComputerSession(driver: driver, anthropicProfile: .desktop)
    let calls = try claude([
      ("screenshot", [:]), ("zoom", ["region": [1, 2, 430, 932]]),
      ("left_click", ["coordinate": [429, 931], "text": "ctrl+shift"]),
      ("middle_click", [:]), ("right_click", [:]), ("double_click", [:]), ("triple_click", [:]),
      ("left_click_drag", ["start_coordinate": [10, 20], "coordinate": [15, 30]]),
      ("mouse_move", ["coordinate": [5, 6]]), ("left_mouse_down", [:]), ("left_mouse_up", [:]),
      ("cursor_position", [:]), ("scroll", ["scroll_direction": "down", "scroll_amount": 3]),
      ("type", ["text": "Hello"]), ("key", ["text": "ctrl+s", "repeat": 4]),
      ("hold_key", ["text": "a", "duration": 0.2]), ("wait", ["duration": 1.5]),
    ])
    let output = try await session.anthropic(calls)
    XCTAssertEqual(
      driver.actions,
      [
        .screenshot, .zoom(Pixel(1, 2), Pixel(430, 932)),
        .click(.left, at: Pixel(429, 931), count: 1, keys: ["ctrl", "shift"]),
        .click(.wheel, at: nil, count: 1, keys: []), .click(.right, at: nil, count: 1, keys: []),
        .click(.left, at: nil, count: 2, keys: []), .click(.left, at: nil, count: 3, keys: []),
        .drag([Pixel(10, 20), Pixel(15, 30)], keys: []), .move(Pixel(5, 6), keys: []), .leftDown,
        .leftUp, .cursor,
        .scroll(.wheel(.down, 3), at: nil, keys: []), .type("Hello"),
        .key(["ctrl", "s"], count: 4),
        .hold(["a"], seconds: 0.2), .wait(seconds: 1.5),
      ])
    let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [ObjectJSON])
    XCTAssertEqual(rows.count, 17)
    for (i, item) in rows.enumerated() {
      XCTAssertEqual(item["type"] as? String, "tool_result")
      XCTAssertEqual(item["toolset_name"] as? String, "computer")
      XCTAssertEqual(item["tool_use_id"] as? String, "c\(i)")
      XCTAssertEqual(
        (item["content"] as? [ObjectJSON])?.first?["type"] as? String, i < 2 ? "image" : nil)
    }
    XCTAssertEqual(rows[11]["content"] as? String, "X=5, Y=6")
  }

  func testStopOnFailure() async throws {
    let driver = Recorder()
    driver.reject = .leftDown
    let calls = try claude([
      ("left_mouse_down", [:]), ("type", ["text": "never"]), ("screenshot", [:]),
    ])
    let output = try await ComputerSession(driver: driver, anthropicProfile: .desktop).anthropic(
      calls)
    let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [ObjectJSON])
    XCTAssertEqual(driver.actions, [.leftDown])
    XCTAssertEqual(rows.count, 3)
    XCTAssertTrue(rows.allSatisfy { $0["is_error"] as? Bool == true })
    XCTAssertEqual(
      rows[1]["content"] as? String, "Not executed: an earlier computer action in this turn failed."
    )
  }

  func testRejectInvalidActions() async throws {
    let driver = Recorder()
    let session = ComputerSession(driver: driver)
    for input in [
      #"{"type":"phone_launch"}"#, #"{"type":"wait","duration":1}"#,
      #"{"type":"move","x":true,"y":20}"#, #"{"type":"move","x":430,"y":0}"#,
      #"{"type":"drag","path":[{"x":0,"y":1,"extra":0},{"x":1,"y":2}]}"#,
    ] {
      do {
        _ = try await session.openAI(open(input))
        XCTFail(input)
      } catch is ComputerError {}
    }
    for item: (String, ObjectJSON) in [
      ("zoom", ["region": [2, 3, 2, 100]]), ("key", ["text": "s", "repeat": 101]),
      ("wait", ["duration": 301]), ("screenshot", ["action": "screenshot"]),
    ] {
      let out = try await session.anthropic(claude([item]))
      let row = try XCTUnwrap((JSONSerialization.jsonObject(with: out) as? [ObjectJSON])?.first)
      XCTAssertEqual(row["is_error"] as? Bool, true)
    }
    let pending = Data(
      #"{"type":"computer_call","call_id":"s","pending_safety_checks":[{}],"actions":[{"type":"screenshot"}]}"#
        .utf8)
    do {
      _ = try await session.openAI(pending)
      XCTFail()
    } catch ComputerError.approvalRequired {}
    let other = Data(
      #"[{"type":"tool_use","id":"m","name":"type","input":{"text":"not a computer tool"}}]"#.utf8)
    do {
      _ = try await session.anthropic(other)
      XCTFail()
    } catch ComputerError.invalidInput {}
    XCTAssertTrue(driver.actions.isEmpty)
  }

  func testChangingFramesDoNotInvalidateActions() async throws {
    let driver = Recorder()
    let session = ComputerSession(driver: driver)
    let payload = open(
      #"{"type":"screenshot"},{"type":"screenshot"},{"type":"click","x":0,"y":0,"button":"left"},{"type":"type","text":"ok"}"#
    )
    _ = try await session.openAI(payload)
    XCTAssertEqual(
      driver.actions,
      [
        .screenshot, .screenshot, .click(.left, at: Pixel(0, 0), count: 1, keys: []), .type("ok"),
        .screenshot,
      ])
    driver.rotate = true
    do {
      _ = try await session.openAI(payload)
      XCTFail()
    } catch ComputerError.staleDisplay {}
    XCTAssertEqual(driver.actions.count, 6)
  }
}
