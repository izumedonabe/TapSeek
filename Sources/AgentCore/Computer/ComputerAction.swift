import CoreFoundation
import Foundation

/// All coordinates are pixels in the full screenshot, including after a zoom.
public struct Pixel: Sendable, Equatable {
  public let x, y: Int
  public init(_ x: Int, _ y: Int) {
    self.x = x
    self.y = y
  }
}

public enum ComputerError: String, Error {
  case invalidInput, unsupported, outsideDisplay, approvalRequired, unavailable, staleDisplay,
    unexpectedResult, coordinateRequired
}

public enum ComputerAction: Sendable, Equatable {
  public enum Button: String, Sendable { case left, right, wheel, back, forward }
  public enum Direction: String, Sendable { case up, down, left, right }
  public enum Scroll: Sendable, Equatable {
    case pixels(x: Int, y: Int)
    case wheel(Direction, Int)
  }
  case screenshot
  case zoom(Pixel, Pixel)
  case click(Button, at: Pixel?, count: Int, keys: [String])
  case drag([Pixel], keys: [String])
  case move(Pixel, keys: [String])
  case leftDown, leftUp, cursor
  case scroll(Scroll, at: Pixel?, keys: [String])
  case type(String)
  case key([String], count: Int)
  case hold([String], seconds: Double)
  case wait(seconds: Double)
}

typealias ObjectJSON = [String: Any]

/// Both API formats use an object, but their allowed fields differ by action.
private struct Fields {
  let raw: ObjectJSON
  let width, height: Int
  func only(_ names: String...) throws {
    guard raw.keys.allSatisfy(names.contains) else { throw ComputerError.invalidInput }
  }
  func string(_ name: String) throws -> String {
    guard let value = raw[name] as? String else { throw ComputerError.invalidInput }
    return value
  }
  func number(_ value: Any?) throws -> Double {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite
    else { throw ComputerError.invalidInput }
    return n.doubleValue
  }
  func integer(_ value: Any?) throws -> Int {
    guard let n = Int(exactly: try number(value)) else { throw ComputerError.invalidInput }
    return n
  }
  func point(_ x: Any?, _ y: Any?, corner: Bool = false) throws -> Pixel {
    let p = Pixel(try integer(x), try integer(y))
    guard p.x >= 0, p.y >= 0, p.x <= (corner ? width : width - 1),
      p.y <= (corner ? height : height - 1)
    else { throw ComputerError.outsideDisplay }
    return p
  }
  func coordinate(_ name: String = "coordinate") throws -> Pixel {
    guard let pair = raw[name] as? [Any], pair.count == 2 else { throw ComputerError.invalidInput }
    return try point(pair[0], pair[1])
  }
  func duration() throws -> Double {
    let seconds = try number(raw["duration"])
    guard (0...300).contains(seconds) else { throw ComputerError.invalidInput }
    return seconds
  }
  func keys(required: Bool = false) throws -> [String] {
    if !required && (raw["keys"] == nil || raw["keys"] is NSNull) { return [] }
    guard let values = raw["keys"] as? [String], !values.contains(""), !required || !values.isEmpty
    else { throw ComputerError.invalidInput }
    return values
  }
  func combo(modifiersOnly: Bool = false) throws -> [String] {
    if modifiersOnly && raw["text"] == nil { return [] }
    let value = try string("text")
    if value == "+" && !modifiersOnly { return ["+"] }
    let keys = value.components(separatedBy: "+")
    guard !keys.contains(""),
      !modifiersOnly || keys.allSatisfy(["shift", "ctrl", "alt", "super"].contains)
    else { throw ComputerError.invalidInput }
    return keys
  }
}

extension ComputerAction {
  static func openAI(_ input: ObjectJSON, width: Int, height: Int) throws -> Self {
    let f = Fields(raw: input, width: width, height: height)
    let name = try f.string("type")
    func point() throws -> Pixel { try f.point(input["x"], input["y"]) }
    switch name {
    case "screenshot":
      try f.only("type")
      return .screenshot
    case "click":
      try f.only("type", "x", "y", "button", "keys")
      guard let button = Button(rawValue: try f.string("button")) else {
        throw ComputerError.invalidInput
      }
      return try .click(button, at: point(), count: 1, keys: f.keys())
    case "double_click":
      try f.only("type", "x", "y", "keys")
      return try .click(.left, at: point(), count: 2, keys: f.keys())
    case "move":
      try f.only("type", "x", "y", "keys")
      return try .move(point(), keys: f.keys())
    case "drag":
      try f.only("type", "path", "keys")
      guard let path = input["path"] as? [ObjectJSON], path.count >= 2 else {
        throw ComputerError.invalidInput
      }
      return try .drag(
        path.map { item in
          guard item.count == 2 else { throw ComputerError.invalidInput }
          return try f.point(item["x"], item["y"])
        }, keys: f.keys())
    case "scroll":
      try f.only("type", "x", "y", "scroll_x", "scroll_y", "keys")
      return try .scroll(
        .pixels(x: f.integer(input["scroll_x"]), y: f.integer(input["scroll_y"])), at: point(),
        keys: f.keys())
    case "keypress":
      try f.only("type", "keys")
      return try .key(f.keys(required: true), count: 1)
    case "type":
      try f.only("type", "text")
      return try .type(f.string("text"))
    case "wait":
      try f.only("type")
      return .wait(seconds: 2)  // OpenAI recipe default, no duration field on the wire.
    default: throw ComputerError.unsupported
    }
  }

  static func anthropic(_ name: String, _ input: ObjectJSON, width: Int, height: Int) throws -> Self
  {
    let f = Fields(raw: input, width: width, height: height)
    func optionalPoint() throws -> Pixel? { try input["coordinate"] == nil ? nil : f.coordinate() }
    switch name {
    case "screenshot", "cursor_position", "left_mouse_down", "left_mouse_up":
      try f.only()
      switch name {
      case "screenshot": return .screenshot
      case "cursor_position": return .cursor
      case "left_mouse_down": return .leftDown
      default: return .leftUp
      }
    case "zoom":
      try f.only("region")
      guard let region = input["region"] as? [Any], region.count == 4 else {
        throw ComputerError.invalidInput
      }
      let start = try f.point(region[0], region[1])
      let end = try f.point(region[2], region[3], corner: true)
      guard end.x > start.x && end.y > start.y else { throw ComputerError.invalidInput }
      return .zoom(start, end)
    case "left_click", "right_click", "middle_click", "double_click", "triple_click":
      try f.only("coordinate", "text")
      let button: Button = name == "right_click" ? .right : name == "middle_click" ? .wheel : .left
      let count = name == "double_click" ? 2 : name == "triple_click" ? 3 : 1
      return try .click(
        button, at: optionalPoint(), count: count, keys: f.combo(modifiersOnly: true))
    case "left_click_drag":
      try f.only("start_coordinate", "coordinate", "text")
      return try .drag(
        [f.coordinate("start_coordinate"), f.coordinate()], keys: f.combo(modifiersOnly: true))
    case "mouse_move":
      try f.only("coordinate")
      return try .move(f.coordinate(), keys: [])
    case "scroll":
      try f.only("coordinate", "scroll_direction", "scroll_amount", "text")
      let count = try f.integer(input["scroll_amount"])
      guard count > 0, let direction = Direction(rawValue: try f.string("scroll_direction")) else {
        throw ComputerError.invalidInput
      }
      return try .scroll(
        .wheel(direction, count), at: optionalPoint(), keys: f.combo(modifiersOnly: true))
    case "type":
      try f.only("text")
      return try .type(f.string("text"))
    case "key":
      try f.only("text", "repeat")
      let count = try f.integer(input["repeat"] ?? 1)
      guard (1...100).contains(count) else { throw ComputerError.invalidInput }
      return try .key(f.combo(), count: count)
    case "hold_key":
      try f.only("text", "duration")
      return try .hold(f.combo(), seconds: f.duration())
    case "wait":
      try f.only("duration")
      return try .wait(seconds: f.duration())
    default: throw ComputerError.unsupported
    }
  }
}
