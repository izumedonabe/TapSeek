import Foundation
import SQLite3

public enum CourseSchedule {
  public struct Course: Sendable {
    public let calendar: String
    public let start: Date
    public let allDay: Bool
    public init(_ calendar: String, _ start: Date, allDay: Bool = false) {
      self.calendar = calendar
      self.start = start
      self.allDay = allDay
    }
  }
  public static func firstCourse(
    _ events: [Course], calendarID: String, now: Date,
    zone: TimeZone, allowed: Bool
  ) -> Date? {
    guard allowed else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)),
      let end = calendar.date(byAdding: .day, value: 1, to: tomorrow)
    else { return nil }
    return events.lazy.filter {
      $0.calendar == calendarID && !$0.allDay && $0.start >= tomorrow && $0.start < end
    }.map(\.start).min()
  }
}

public struct Ticket: Codable, Sendable, Identifiable, Equatable {
  public enum State: String, Codable, Sendable {
    case prepared, dispatched, verified, reconcile, draft, stopped
  }
  public let id: UUID
  public let title: String
  public let date: Date
  public let test: Bool
  public var state: State
  public var evidence: String
  public init(id: UUID = UUID(), title: String, date: Date, test: Bool) {
    self.id = id
    self.title = title
    self.date = date
    self.test = test
    state = .prepared
    evidence = ""
  }
}

public enum CoreError: LocalizedError {
  case store, conflict, invalid
  public var errorDescription: String? {
    switch self {
    case .store: "任务记录读写失败。请先核对提醒清单。"
    case .conflict: "此请求已处理或参数有变化。请核对任务记录。"
    case .invalid: "请输入有效的提醒内容和时间。"
    }
  }
}

/// The SQLite primary key coordinates App and Intent invocations. Every state
/// change compares the old state before admitting another external operation.
public actor Journal {
  private let file: URL
  public init(_ file: URL) throws {
    self.file = file
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Self.withDB(file) { db in
      guard
        sqlite3_exec(
          db,
          """
          CREATE TABLE IF NOT EXISTS tasks (
            id TEXT PRIMARY KEY, state TEXT NOT NULL, record BLOB NOT NULL
          );
          """, nil, nil, nil) == SQLITE_OK
      else { throw CoreError.store }
    }
  }
  private static func withDB<T>(_ file: URL, _ action: (OpaquePointer) throws -> T) throws -> T {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    guard sqlite3_open(file.path, &handle) == SQLITE_OK, let handle else { throw CoreError.store }
    sqlite3_busy_timeout(handle, 2000)
    return try action(handle)
  }
  private func change(_ ticket: Ticket, from state: Ticket.State?) throws -> Bool {
    try Self.withDB(file) { db in
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      let sql =
        state == nil
        ? "INSERT INTO tasks(record,state,id) VALUES(?,?,?) ON CONFLICT(id) DO NOTHING"
        : "UPDATE tasks SET record=?,state=? WHERE id=? AND state=?"
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw CoreError.store }
      let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      let data = try JSONEncoder().encode(ticket)
      let bind = data.withUnsafeBytes {
        sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32(data.count), transient)
      }
      guard bind == SQLITE_OK,
        sqlite3_bind_text(stmt, 2, ticket.state.rawValue, -1, transient) == SQLITE_OK,
        sqlite3_bind_text(stmt, 3, ticket.id.uuidString, -1, transient) == SQLITE_OK
      else { throw CoreError.store }
      if let state, sqlite3_bind_text(stmt, 4, state.rawValue, -1, transient) != SQLITE_OK {
        throw CoreError.store
      }
      guard sqlite3_step(stmt) == SQLITE_DONE else { throw CoreError.store }
      return sqlite3_changes(db) == 1
    }
  }
  public func history(id: UUID? = nil) throws -> [Ticket] {
    try Self.withDB(file) { db in
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      let query =
        "SELECT record FROM tasks " + (id == nil ? "ORDER BY rowid DESC LIMIT 50" : "WHERE id=?")
      guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else {
        throw CoreError.store
      }
      if let id {
        guard
          sqlite3_bind_text(
            stmt, 1, id.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            == SQLITE_OK
        else { throw CoreError.store }
      }
      var results: [Ticket] = []
      while true {
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { return results }
        guard status == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) else {
          throw CoreError.store
        }
        let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
        var t = try JSONDecoder().decode(Ticket.self, from: data)
        if t.state == .dispatched { t.state = .reconcile }
        results.append(t)
      }
    }
  }
  public func submit(
    _ input: Ticket, writeAllowed: Bool,
    perform: @Sendable () async throws -> String
  ) async throws -> Ticket {
    var t = input
    guard t.state == .prepared, !t.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw CoreError.invalid
    }
    if try !change(t, from: nil) {
      guard let existing = try history(id: t.id).first, existing.title == t.title,
        existing.test == t.test, abs(existing.date.timeIntervalSince(t.date)) < 0.001
      else { throw CoreError.conflict }
      if existing.state != .prepared { return existing }
    }
    t.state = Task.isCancelled ? .stopped : writeAllowed ? .dispatched : .draft
    guard try change(t, from: .prepared) else {
      guard let current = try history(id: t.id).first else { throw CoreError.conflict }
      return current
    }
    guard t.state == .dispatched else { return t }
    do {
      try Task.checkCancellation()
      let receipt = try await perform()
      guard !receipt.isEmpty else { throw CoreError.invalid }
      t.evidence = receipt
      t.state = .verified
    } catch {
      t.state = .reconcile
      t.evidence = "操作结果未确认。请核对后再提交。"
    }
    guard try change(t, from: .dispatched) else { throw CoreError.conflict }
    return t
  }
}

public struct Intake: Sendable {
  public enum Kind: String, Sendable { case answer, failed }
  public let requestID: UUID
  public let kind: Kind
  public let spokenText: String
  // Synthetic clients can only check round trips. No device capability is attached.
  public static func echo(id: UUID, text: String) -> Self {
    let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return Self(
      requestID: id, kind: empty ? .failed : .answer,
      spokenText: empty ? "未收到问题" : "测试回执 " + UUID().uuidString.prefix(8))
  }
}
