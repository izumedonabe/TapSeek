import Foundation

public enum ComputerResult: Sendable, Equatable {
  case ok
  case png(Data)
  case position(Pixel)
}

@MainActor
public protocol ComputerDriver: AnyObject {
  /// Pixel size of the full frame supplied to the caller.
  var display: Pixel { get }
  /// Anthropic toolset members that this backend cannot implement.
  var disabledMembers: Set<String> { get }
  /// The driver must check scope and device availability at dispatch time.
  func perform(_ action: ComputerAction) async throws -> ComputerResult
}

extension ComputerDriver {
  public var disabledMembers: Set<String> { [] }
}

/// This backend takes a complete gesture. It never leaves a contact active between calls.
@MainActor
public protocol BatchPressDriver: ComputerDriver {
  func press(at point: Pixel, seconds: Double, dragTo end: Pixel?) async throws
}

@MainActor public final class ComputerSession {
  public enum AnthropicProfile {
    case iPhone, desktop
  }

  private let profile: AnthropicProfile
  private var handledIDs = Set<String>()
  private static let pressMembers: Set<String> = ["mouse_move", "left_mouse_down", "left_mouse_up"]
  private var disabled: Set<String> {
    var blocked = driver.disabledMembers
    if profile == .iPhone {
      blocked.formUnion([
        "right_click", "middle_click", "triple_click", "cursor_position", "hold_key",
      ])
      if !(driver is any BatchPressDriver) || !blocked.isDisjoint(with: Self.pressMembers) {
        blocked.formUnion(Self.pressMembers)
      }
    } else if driver is any BatchPressDriver {
      blocked.formUnion(["left_mouse_down", "left_mouse_up"])
    }
    return blocked
  }

  public static let openAITool = #"{"type":"computer"}"#

  public func anthropicTool() throws -> Data {
    let configs = Dictionary(
      uniqueKeysWithValues: disabled.map { ($0, ["enabled": false]) })
    return try JSONSerialization.data(
      withJSONObject: [
        "type": "computer_toolset_20260801", "configs": configs,
      ] as ObjectJSON)
  }

  private let driver: any ComputerDriver
  private let display: Pixel
  private var busy = false

  public init(driver: any ComputerDriver, anthropicProfile: AnthropicProfile = .iPhone) {
    profile = anthropicProfile
    self.driver = driver
    display = driver.display
  }

  private func begin() throws {
    guard !busy, display.x > 0, display.y > 0 else { throw ComputerError.unavailable }
    busy = true
  }

  private func run(_ action: ComputerAction) async throws -> ComputerResult {
    try Task.checkCancellation()
    // An animated frame has no effect on the coordinate space.
    guard driver.display == display else { throw ComputerError.staleDisplay }
    let result = try await driver.perform(action)
    try Task.checkCancellation()
    switch (action, result) {
    case (.screenshot, .png(let data)), (.zoom, .png(let data)):
      guard !data.isEmpty else { throw ComputerError.unexpectedResult }
    case (.cursor, .position(let p)):
      guard (0..<display.x).contains(p.x), (0..<display.y).contains(p.y) else {
        throw ComputerError.outsideDisplay
      }
    case (.screenshot, _), (.zoom, _), (.cursor, _): throw ComputerError.unexpectedResult
    case (_, .ok): break
    default: throw ComputerError.unexpectedResult
    }
    return result
  }

  /// Accept a single Responses computer_call. Return its computer_call_output.
  public func openAI(_ data: Data) async throws -> Data {
    try begin()
    defer { busy = false }
    guard let call = try JSONSerialization.jsonObject(with: data) as? ObjectJSON,
      call["type"] as? String == "computer_call",
      let id = call["call_id"] as? String, !id.isEmpty,
      let inputs = call["actions"] as? [ObjectJSON], !inputs.isEmpty,
      call["action"] == nil || call["action"] is NSNull
    else { throw ComputerError.invalidInput }
    if let pending = call["pending_safety_checks"], !(pending is NSNull),
      (pending as? [Any])?.isEmpty != true
    {
      throw ComputerError.approvalRequired
    }
    let actions = try inputs.map {
      try ComputerAction.openAI($0, width: display.x, height: display.y)
    }
    var last: ComputerResult = .ok
    for action in actions {
      last = try await run(action)
    }
    // An explicit final screenshot already captures the batch's final state.
    if actions.last != .screenshot { last = try await run(.screenshot) }
    guard case .png(let image) = last else { throw ComputerError.unexpectedResult }
    let output = [
      "type": "computer_screenshot",
      "image_url": "data:image/png;base64," + image.base64EncodedString(),
    ]
    return try JSONSerialization.data(
      withJSONObject: [
        "type": "computer_call_output", "call_id": id, "output": output,
      ] as ObjectJSON)
  }

  /// Process a complete, non-streaming assistant message in a computer-only loop.
  /// Return the next user message. Preserve the original assistant content in history.
  public func anthropicTurn(_ data: Data) async throws -> Data {
    try begin()
    defer { busy = false }
    guard let message = try JSONSerialization.jsonObject(with: data) as? ObjectJSON,
      message["type"] as? String == "message", message["role"] as? String == "assistant",
      message["stop_reason"] as? String == "tool_use",
      let content = message["content"] as? [ObjectJSON]
    else { throw ComputerError.invalidInput }
    let calls = try content.filter { block in
      switch block["type"] as? String {
      case "tool_use": return true
      case "text", "thinking", "redacted_thinking": return false
      default: throw ComputerError.invalidInput
      }
    }
    let results = try await execute(calls, preventReplay: true)
    return try JSONSerialization.data(
      withJSONObject: ["role": "user", "content": results] as ObjectJSON)
  }

  /// Accept the ordered computer tool_use blocks in one Messages turn.
  /// The caller handles non-computer content separately.
  public func anthropic(_ data: Data) async throws -> Data {
    try begin()
    defer { busy = false }
    guard let calls = try JSONSerialization.jsonObject(with: data) as? [ObjectJSON], !calls.isEmpty
    else { throw ComputerError.invalidInput }
    let results = try await execute(calls, preventReplay: false)
    return try JSONSerialization.data(withJSONObject: results)
  }

  private typealias Member = (id: String, name: String, input: ObjectJSON)

  /// Preflight the entire sequence before touching the display. Only the duration
  /// specified in this batch contributes to the hold, never model or network latency.
  private func press(_ batch: ArraySlice<Member>) async throws -> Int {
    guard let backend = driver as? any BatchPressDriver else { throw ComputerError.unsupported }
    var rest = batch
    func next() throws -> ComputerAction {
      guard let member = rest.popFirst() else { throw ComputerError.invalidInput }
      guard !disabled.contains(member.name) else { throw ComputerError.unsupported }
      return try ComputerAction.anthropic(
        member.name, member.input, width: display.x, height: display.y)
    }
    guard case .move(let point, _) = try next(), try next() == .leftDown
    else { throw ComputerError.invalidInput }
    var seconds = 0.0
    if rest.first?.name == "wait" {
      guard case .wait(let duration) = try next(), duration <= 5 else {
        throw ComputerError.invalidInput
      }
      seconds = duration
    }
    var end: Pixel?
    if rest.first?.name == "mouse_move" {
      guard case .move(let to, _) = try next() else { throw ComputerError.invalidInput }
      end = to
    }
    guard try next() == .leftUp else { throw ComputerError.invalidInput }
    try Task.checkCancellation()
    guard driver.display == display else { throw ComputerError.staleDisplay }
    try await backend.press(at: point, seconds: seconds, dragTo: end)
    return batch.count - rest.count
  }

  private func execute(_ calls: [ObjectJSON], preventReplay: Bool) async throws -> [ObjectJSON] {
    guard !calls.isEmpty else { throw ComputerError.invalidInput }
    var ids = Set<String>()
    let members = try calls.map { block -> Member in
      guard block["type"] as? String == "tool_use", block["toolset_name"] as? String == "computer",
        let id = block["id"] as? String, !id.isEmpty, ids.insert(id).inserted,
        let name = block["name"] as? String, let input = block["input"] as? ObjectJSON
      else { throw ComputerError.invalidInput }
      return (id, name, input)
    }
    if preventReplay {
      guard ids.isDisjoint(with: handledIDs) else { throw ComputerError.invalidInput }
      handledIDs.formUnion(ids)
    }
    var failed = false
    var results: [ObjectJSON] = []
    var completedUntil = 0
    for (index, member) in members.enumerated() {
      let (id, name, input) = member
      var result: ObjectJSON = [
        "type": "tool_result", "toolset_name": "computer", "tool_use_id": id,
      ]
      if index < completedUntil {
        result["content"] = "OK"
      } else if failed {
        result["is_error"] = true
        result["content"] = "Not executed: an earlier computer action in this turn failed."
      } else {
        do {
          guard !disabled.contains(name) else { throw ComputerError.unsupported }
          if profile == .iPhone && Self.pressMembers.contains(name) {
            completedUntil = index + (try await press(members[index...]))
            result["content"] = "OK"
            results.append(result)
            continue
          }
          let action = try ComputerAction.anthropic(
            name, input, width: display.x, height: display.y)
          if profile == .iPhone {
            switch action {
            case .click(_, nil, _, _), .scroll(_, nil, _):
              throw ComputerError.coordinateRequired
            case .click(_, _, _, let keys), .scroll(_, _, let keys), .drag(_, let keys):
              guard keys.isEmpty else { throw ComputerError.unsupported }
            default: break
            }
          }
          switch try await run(action) {
          case .ok: result["content"] = "OK"
          case .position(let p): result["content"] = "X=\(p.x), Y=\(p.y)"
          case .png(let image):
            let source = [
              "type": "base64", "media_type": "image/png", "data": image.base64EncodedString(),
            ]
            result["content"] = [["type": "image", "source": source] as ObjectJSON]
          }
        } catch {
          failed = true
          result["is_error"] = true
          result["content"] =
            (error as? ComputerError)?.rawValue
            ?? (error is CancellationError ? "cancelled" : "unavailable")
        }
      }
      results.append(result)
    }
    return results
  }
}
