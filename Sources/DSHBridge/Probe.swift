import AgentCore
import Foundation
import JavaScriptCore

func makeContext() throws -> JSContext {
  guard let js = JSContext() else { throw ChatError.bridge }
  let uuid: @convention(block) () -> String = { UUID().uuidString.lowercased() }
  let bytes: @convention(block) () -> String = {
    "[" + (0..<16).map { _ in String(UInt8.random(in: 0...255)) }.joined(separator: ",") + "]"
  }
  js.setObject(uuid, forKeyedSubscript: "hostUUID" as NSString)
  js.setObject(bytes, forKeyedSubscript: "hostBytes" as NSString)
  return js
}

public enum Scenario: String, CaseIterable, Sendable { case success, denied, cancel }

/// One isolated VM per offline run. This host has no network or device tools.
enum HarnessProbe {
  public struct Failure: LocalizedError {
    public let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }
  public static func run(_ scenario: Scenario, script: String) throws -> String {
    let js = try makeContext()
    var exception: String?
    js.exceptionHandler = { _, e in exception = e?.toString() }
    var times: (course: String, reminder: String)?
    var saved: [String] = []
    let tool: @convention(block) (String, String) -> String = { name, args in
      if name == "calendar_list", args == "{}", times == nil {
        times = Self.probeFixtureTimes()
        return times?.course ?? ""
      }
      guard scenario == .success, let times, saved.isEmpty, name == "reminders_create",
        let data = args.data(using: .utf8),
        let fields = try? JSONDecoder().decode([String: String].self, from: data),
        fields == ["time": times.reminder], let value = fields["time"]
      else { return "" }
      saved.append(value)
      guard let readback = saved.first, readback == value else { return "" }
      return "verified " + readback
    }
    js.setObject(tool, forKeyedSubscript: "hostTool" as NSString)
    js.evaluateScript(script)
    if let exception { throw Failure(exception) }
    js.evaluateScript(
      """
        runProbe('\(scenario.rawValue)').then(r=>globalThis.result=JSON.stringify(r),
          e=>globalThis.failure=String(e)+'\\n'+e.stack)
      """)
    if let exception { throw Failure(exception) }
    if let failure = js.objectForKeyedSubscript("failure"), !failure.isUndefined {
      throw Failure(failure.toString())
    }
    guard let result = js.objectForKeyedSubscript("result"), result.isString,
      let json = result.toString(), times != nil, saved.count == (scenario == .success ? 1 : 0)
    else { throw Failure("DSH 未返回预期收据") }
    return json
  }

  private static func probeFixtureTimes() -> (course: String, reminder: String)? {
    let fmt = ISO8601DateFormatter()
    let zone = TimeZone(identifier: "Asia/Shanghai")!
    let now = fmt.date(from: "2027-01-04T20:00:00+08:00")!
    func at(_ hour: String) -> Date { fmt.date(from: "2027-01-05T" + hour + ":00:00+08:00")! }
    let events = [
      CourseSchedule.Course("课表", at("00"), allDay: true),
      CourseSchedule.Course("其他", at("07")),
      CourseSchedule.Course("课表", at("14")),
      CourseSchedule.Course("课表", at("09")),
    ]
    guard
      let start = CourseSchedule.firstCourse(
        events, calendarID: "课表", now: now, zone: zone, allowed: true)
    else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let due = start.addingTimeInterval(-1800)
    func hm(_ value: Date) -> String {
      String(
        format: "%02d:%02d", calendar.component(.hour, from: value),
        calendar.component(.minute, from: value))
    }
    return (hm(start), hm(due))
  }
}
