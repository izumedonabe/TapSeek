import AgentCore
import XCTest

final class HarnessTurnSegmentTests: XCTestCase {
  func testInterleavedTimelineOrderingAndParagraphSeparation() {
    var turn = HarnessTurn(role: .assistant, status: .streaming)

    turn.appendReasoningDelta("先确认")
    turn.appendReasoningDelta("当前时间")
    turn.finishReasoning(durationMs: 420)

    turn.appendTextDelta("我先查看时间和")
    turn.appendTextDelta("任务历史。")

    let tool1 = HarnessToolCall(id: "c1", name: "device_time", argumentsJSON: "{}")
    let tool2 = HarnessToolCall(id: "c2", name: "task_history", argumentsJSON: "{}")
    turn.recordToolCall(tool1)
    turn.recordToolCall(tool2)
    // Duplicate toolCall id should not duplicate either toolCalls or segments
    turn.recordToolCall(tool1)

    turn.appendTextDelta("已拿到时间，接下来查询课表。")

    let tool3 = HarnessToolCall(id: "c3", name: "calendar_list", argumentsJSON: "{}")
    turn.recordToolCall(tool3)

    turn.appendReasoningDelta("整理最终回答")
    turn.finishReasoning(durationMs: 280)

    turn.appendTextDelta("明天第一节课是 09:00。")

    XCTAssertEqual(
      turn.segments,
      [
        .reasoning(id: "r-0", text: "先确认当前时间", durationMs: 420),
        .text(id: "t-1", text: "我先查看时间和任务历史。"),
        .toolCall(id: "c1"),
        .toolCall(id: "c2"),
        .text(id: "t-4", text: "已拿到时间，接下来查询课表。"),
        .toolCall(id: "c3"),
        .reasoning(id: "r-6", text: "整理最终回答", durationMs: 280),
        .text(id: "t-7", text: "明天第一节课是 09:00。"),
      ]
    )

    XCTAssertEqual(turn.displaySegments, turn.segments)
    XCTAssertEqual(turn.toolCalls.map(\.id), ["c1", "c2", "c3"])
    XCTAssertEqual(turn.reasoning, "先确认当前时间\n\n整理最终回答")
    XCTAssertEqual(turn.reasoningDurationMs, 700)
    XCTAssertEqual(
      turn.text,
      "我先查看时间和任务历史。\n\n已拿到时间，接下来查询课表。\n\n明天第一节课是 09:00。"
    )
  }

  func testParagraphSeparationAvoidsDuplicateBlankLines() {
    var turn = HarnessTurn(role: .assistant, status: .streaming)
    turn.appendTextDelta("第一段\n")
    turn.recordToolCall(HarnessToolCall(id: "c1", name: "device_time", argumentsJSON: "{}"))
    turn.appendTextDelta("第二段")
    turn.recordToolCall(HarnessToolCall(id: "c2", name: "task_history", argumentsJSON: "{}"))
    turn.appendTextDelta("\n\n第三段")

    XCTAssertEqual(turn.text, "第一段\n\n第二段\n\n第三段")
  }

  func testLegacyDisplaySegmentsFallbackWhenSegmentsEmpty() {
    let call1 = HarnessToolCall(id: "legacy-1", name: "device_time", argumentsJSON: "{}")
    let call2 = HarnessToolCall(id: "legacy-2", name: "calendar_list", argumentsJSON: "{}")
    let turn = HarnessTurn(
      role: .assistant,
      text: "已完成全部查询",
      reasoning: "先查时间再查课表",
      reasoningDurationMs: 1200,
      toolCalls: [call1, call2],
      status: .completed
    )

    XCTAssertTrue(turn.segments.isEmpty)
    XCTAssertEqual(
      turn.displaySegments,
      [
        .reasoning(id: "legacy-r", text: "先查时间再查课表", durationMs: 1200),
        .toolCall(id: "legacy-1"),
        .toolCall(id: "legacy-2"),
        .text(id: "legacy-t", text: "已完成全部查询"),
      ]
    )
  }

  func testCodableRoundTripWithAndWithoutSegments() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    var modern = HarnessTurn(role: .assistant, status: .completed)
    modern.appendReasoningDelta("思考")
    modern.finishReasoning(durationMs: 350)
    modern.appendTextDelta("准备调用工具")
    modern.recordToolCall(
      HarnessToolCall(
        id: "call_1", name: "device_time", argumentsJSON: "{}", status: .succeeded, output: "12:00"))
    modern.appendTextDelta("现在是 12:00")

    let encodedModern = try encoder.encode(modern)
    let decodedModern = try decoder.decode(HarnessTurn.self, from: encodedModern)
    XCTAssertEqual(decodedModern, modern)
    XCTAssertEqual(decodedModern.segments.count, 4)

    // Simulate a legacy persisted HarnessTurn JSON payload with no `segments` key.
    let rawDict = try XCTUnwrap(
      JSONSerialization.jsonObject(with: encodedModern) as? [String: Any]
    )
    var legacyDict = rawDict
    legacyDict.removeValue(forKey: "segments")
    let legacyData = try JSONSerialization.data(withJSONObject: legacyDict)

    let decodedLegacy = try decoder.decode(HarnessTurn.self, from: legacyData)
    XCTAssertTrue(decodedLegacy.segments.isEmpty)
    XCTAssertEqual(decodedLegacy.text, modern.text)
    XCTAssertEqual(decodedLegacy.reasoning, modern.reasoning)
    XCTAssertEqual(decodedLegacy.toolCalls, modern.toolCalls)
    XCTAssertEqual(
      decodedLegacy.displaySegments,
      [
        .reasoning(id: "legacy-r", text: "思考", durationMs: 350),
        .toolCall(id: "call_1"),
        .text(id: "legacy-t", text: "准备调用工具\n\n现在是 12:00"),
      ]
    )
  }

  func testSQLiteStorePreservesInterleavedSegments() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try HarnessStore(dir.appendingPathComponent("harness.sqlite"))

    var turn = HarnessTurn(role: .assistant, status: .completed)
    turn.appendTextDelta("先查时间")
    turn.recordToolCall(HarnessToolCall(id: "t1", name: "device_time", argumentsJSON: "{}", status: .succeeded, output: "08:00"))
    turn.appendTextDelta("已确认是 08:00")

    var session = HarnessSessionRecord(title: "时间线持久化测试")
    session.turns = [HarnessTurn(role: .user, text: "几点了"), turn]
    try await store.save(session)

    let rawLoaded = try await store.load(id: session.id)
    let loaded = try XCTUnwrap(rawLoaded)
    let reloadedAssistant = try XCTUnwrap(loaded.turns.last)
    XCTAssertEqual(
      reloadedAssistant.segments,
      [
        .text(id: "t-0", text: "先查时间"),
        .toolCall(id: "t1"),
        .text(id: "t-2", text: "已确认是 08:00"),
      ]
    )
    XCTAssertEqual(reloadedAssistant.displaySegments, reloadedAssistant.segments)
  }
}
