import Darwin
import XCTest

@testable import AgentCore

final class LoopbackTests: XCTestCase {
  func testLoopbackSocketCannotCertifyVPN() {
    for _ in 0..<3 {
      XCTAssertEqual(LoopbackCheck.selfTest(), .simulatorOnly)
    }
  }

  func testClientConnectedWithoutIncomingConnection() throws {
    var pair = [Int32](repeating: -1, count: 2)
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return XCTFail() }
    defer { pair.forEach { close($0) } }
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    guard listener >= 0 else { return XCTFail() }
    defer { close(listener) }
    var local = sockaddr_in()
    local.sin_family = sa_family_t(AF_INET)
    local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    local.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &local) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(bound, 0)
    XCTAssertEqual(listen(listener, 1), 0)
    XCTAssertNil(LoopbackCheck.finishConnect(pair[0], until: .now + .milliseconds(100)))
    func check() -> LoopbackCheck.Result? {
      LoopbackCheck.waitForIncoming(
        listener: listener, client: pair[0], until: .now + .milliseconds(25))
    }
    XCTAssertEqual(check(), .failed(.listenerTimeout))
    var byte: UInt8 = 1
    XCTAssertEqual(send(pair[1], &byte, 1, 0), 1)
    XCTAssertEqual(check(), .failed(.unexpectedData))
    XCTAssertEqual(recv(pair[0], &byte, 1, MSG_DONTWAIT), 1)
    XCTAssertEqual(shutdown(pair[1], SHUT_WR), 0)
    XCTAssertEqual(check(), .failed(.clientClosed))
  }
}
