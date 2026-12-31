import AgentCore
import Foundation
import XCTest

final class PhoneMCPServerTests: XCTestCase {
  private func makeURL(port: UInt16, path: String = "/mcp") -> URL {
    URL(string: "http://127.0.0.1:\(port)\(path)")!
  }

  private func postRPC(
    port: UInt16,
    token: String?,
    body: [String: Any],
    sessionID: String? = nil
  ) async throws -> (HTTPURLResponse, Data) {
    var req = URLRequest(url: makeURL(port: port, path: "/mcp"))
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token {
      req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    if let sessionID {
      req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
    }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, resp) = try await URLSession.shared.data(for: req)
    return (try XCTUnwrap(resp as? HTTPURLResponse), data)
  }

  func testStreamableHTTPLifecycleAuthToolsAndImageBlock() async throws {
    let token = PhoneMCPServer.generateToken()
    XCTAssertEqual(token.count, 48)

    let server = PhoneMCPServer(
      port: 0,
      bindScope: .loopbackOnly,
      bearerToken: token
    ) { name, args in
      switch name {
      case "iphone_tap":
        let x = args["x"]?.rawValue as? NSNumber
        let y = args["y"]?.rawValue as? NSNumber
        return .text("tapped \(x?.intValue ?? -1),\(y?.intValue ?? -1)")
      case "iphone_screenshot":
        return PhoneMCPToolCallResult(
          content: [
            .image(base64: "iVBORw0KGgo=", mimeType: "image/png"),
            .text("1179x2556"),
          ],
          isError: false
        )
      default:
        return .text("handled \(name)")
      }
    }

    let port = try await server.start()
    defer { server.stop() }
    XCTAssertGreaterThan(port, 0)
    XCTAssertEqual(server.listeningPort, port)

    // 1. GET /health works without auth
    let (healthData, healthRespAny) = try await URLSession.shared.data(
      from: makeURL(port: port, path: "/health")
    )
    let healthResp = try XCTUnwrap(healthRespAny as? HTTPURLResponse)
    XCTAssertEqual(healthResp.statusCode, 200)
    let healthJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: healthData) as? [String: Any])
    XCTAssertEqual(healthJSON["ok"] as? Bool, true)
    XCTAssertEqual(healthJSON["service"] as? String, PhoneMCPToolCatalog.serverName)

    // 2. Missing & wrong Bearer token rejected with 401
    let (unauthResp, _) = try await postRPC(
      port: port, token: nil, body: ["jsonrpc": "2.0", "id": 1, "method": "ping"]
    )
    XCTAssertEqual(unauthResp.statusCode, 401)

    let (wrongResp, _) = try await postRPC(
      port: port, token: "wrong-token", body: ["jsonrpc": "2.0", "id": 1, "method": "ping"]
    )
    XCTAssertEqual(wrongResp.statusCode, 401)

    // 3. initialize returns protocolVersion, serverInfo, and Mcp-Session-Id header
    let (initResp, initData) = try await postRPC(
      port: port,
      token: token,
      body: [
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": [
          "protocolVersion": "2025-06-18",
          "clientInfo": ["name": "xctest", "version": "1.0"],
        ],
      ]
    )
    XCTAssertEqual(initResp.statusCode, 200)
    let sessionID = try XCTUnwrap(initResp.value(forHTTPHeaderField: "Mcp-Session-Id"))
    XCTAssertFalse(sessionID.isEmpty)
    let initJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: initData) as? [String: Any])
    let initResult = try XCTUnwrap(initJSON["result"] as? [String: Any])
    XCTAssertEqual(initResult["protocolVersion"] as? String, "2025-06-18")
    let srvInfo = try XCTUnwrap(initResult["serverInfo"] as? [String: Any])
    XCTAssertEqual(srvInfo["name"] as? String, "tapseek-iphone-mcp")

    // 4. notifications/initialized -> 202 Accepted
    let (notifResp, _) = try await postRPC(
      port: port,
      token: token,
      body: ["jsonrpc": "2.0", "method": "notifications/initialized"],
      sessionID: sessionID
    )
    XCTAssertEqual(notifResp.statusCode, 202)

    // 5. tools/list returns all 14 iPhone tools with honest readOnly/destructive annotations
    let (listResp, listData) = try await postRPC(
      port: port,
      token: token,
      body: ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]],
      sessionID: sessionID
    )
    XCTAssertEqual(listResp.statusCode, 200)
    let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: listData) as? [String: Any])
    let listResult = try XCTUnwrap(listJSON["result"] as? [String: Any])
    let tools = try XCTUnwrap(listResult["tools"] as? [[String: Any]])
    XCTAssertEqual(tools.count, PhoneMCPToolCatalog.defaultTools.count)
    let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { t -> (String, [String: Any])? in
      guard let n = t["name"] as? String else { return nil }
      return (n, t)
    })
    XCTAssertEqual((byName["iphone_ax_tree"]?["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
    XCTAssertEqual((byName["iphone_tap"]?["annotations"] as? [String: Any])?["destructiveHint"] as? Bool, true)

    // 6. tools/call text tool
    let (tapResp, tapData) = try await postRPC(
      port: port,
      token: token,
      body: [
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": ["name": "iphone_tap", "arguments": ["x": 500, "y": 250]],
      ],
      sessionID: sessionID
    )
    XCTAssertEqual(tapResp.statusCode, 200)
    let tapJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: tapData) as? [String: Any])
    let tapResult = try XCTUnwrap(tapJSON["result"] as? [String: Any])
    XCTAssertEqual(tapResult["isError"] as? Bool, false)
    let tapContent = try XCTUnwrap(tapResult["content"] as? [[String: Any]])
    XCTAssertEqual(tapContent.first?["text"] as? String, "tapped 500,250")

    // 7. tools/call image tool
    let (shotResp, shotData) = try await postRPC(
      port: port,
      token: token,
      body: [
        "jsonrpc": "2.0",
        "id": 4,
        "method": "tools/call",
        "params": ["name": "iphone_screenshot", "arguments": [:]],
      ],
      sessionID: sessionID
    )
    XCTAssertEqual(shotResp.statusCode, 200)
    let shotJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: shotData) as? [String: Any])
    let shotResult = try XCTUnwrap(shotJSON["result"] as? [String: Any])
    let shotBlocks = try XCTUnwrap(shotResult["content"] as? [[String: Any]])
    XCTAssertEqual(shotBlocks.count, 2)
    XCTAssertEqual(shotBlocks[0]["type"] as? String, "image")
    XCTAssertEqual(shotBlocks[0]["mimeType"] as? String, "image/png")
    XCTAssertEqual(shotBlocks[0]["data"] as? String, "iVBORw0KGgo=")

    // 8. Unknown tool returns isError=true without crashing
    let (_, unknownData) = try await postRPC(
      port: port,
      token: token,
      body: [
        "jsonrpc": "2.0",
        "id": 5,
        "method": "tools/call",
        "params": ["name": "nonexistent_tool", "arguments": [:]],
      ],
      sessionID: sessionID
    )
    let unknownJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: unknownData) as? [String: Any])
    let unknownResult = try XCTUnwrap(unknownJSON["result"] as? [String: Any])
    XCTAssertEqual(unknownResult["isError"] as? Bool, true)

    // 9. Unknown method returns JSON-RPC -32601
    let (_, badMethodData) = try await postRPC(
      port: port,
      token: token,
      body: ["jsonrpc": "2.0", "id": 6, "method": "resources/list"]
    )
    let badMethodJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: badMethodData) as? [String: Any])
    let rpcErr = try XCTUnwrap(badMethodJSON["error"] as? [String: Any])
    XCTAssertEqual(rpcErr["code"] as? Int, -32601)

    // 10. DELETE /mcp ends session cleanly
    var delReq = URLRequest(url: makeURL(port: port, path: "/mcp"))
    delReq.httpMethod = "DELETE"
    delReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    delReq.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
    let (_, delRespAny) = try await URLSession.shared.data(for: delReq)
    let delResp = try XCTUnwrap(delRespAny as? HTTPURLResponse)
    XCTAssertEqual(delResp.statusCode, 200)
  }

  func testInvalidConfigurationAndErrorStatusCodes() async throws {
    let emptyTokenServer = PhoneMCPServer(
      port: 0, bindScope: .loopbackOnly, bearerToken: "   "
    ) { _, _ in .text("ok") }
    do {
      _ = try await emptyTokenServer.start()
      XCTFail("Expected empty token to throw")
    } catch {}

    let lowPortServer = PhoneMCPServer(
      port: 80, bindScope: .loopbackOnly, bearerToken: "secret"
    ) { _, _ in .text("ok") }
    do {
      _ = try await lowPortServer.start()
      XCTFail("Expected privileged port to throw")
    } catch {}

    let server = PhoneMCPServer(
      port: 0, bindScope: .loopbackOnly, bearerToken: "tok123"
    ) { _, _ in .text("ok") }
    let port = try await server.start()
    defer { server.stop() }

    // 404 on unknown path
    let (_, notFoundAny) = try await URLSession.shared.data(from: makeURL(port: port, path: "/nope"))
    let notFound = try XCTUnwrap(notFoundAny as? HTTPURLResponse)
    XCTAssertEqual(notFound.statusCode, 404)

    // 400 + -32700 on invalid JSON
    var badJSONReq = URLRequest(url: makeURL(port: port, path: "/mcp"))
    badJSONReq.httpMethod = "POST"
    badJSONReq.setValue("Bearer tok123", forHTTPHeaderField: "Authorization")
    badJSONReq.httpBody = Data("{not-json".utf8)
    let (badData, badRespAny) = try await URLSession.shared.data(for: badJSONReq)
    let badResp = try XCTUnwrap(badRespAny as? HTTPURLResponse)
    XCTAssertEqual(badResp.statusCode, 400)
    let badObj = try XCTUnwrap(JSONSerialization.jsonObject(with: badData) as? [String: Any])
    XCTAssertEqual((badObj["error"] as? [String: Any])?["code"] as? Int, -32700)
  }

  func testAppleDataSourcePolicyAndLiveDynamicToolSwitching() async throws {
    // 1. Default policy is strictly fail-closed and excludes clipboard
    let defaultPolicy = AppleDataSourcePolicy()
    XCTAssertEqual(AppleDataSourceKind.allCases.count, 8)
    XCTAssertTrue(AppleDataSourceCatalog.mcpTools(for: defaultPolicy).isEmpty)
    XCTAssertFalse(AppleDataSourceCatalog.isToolAllowed("apple_calendar_list", policy: defaultPolicy))

    // 2. Read-only vs read-write gating
    var policy = AppleDataSourcePolicy()
    policy.setEnabled(true, for: .calendar)
    XCTAssertEqual(
      AppleDataSourceCatalog.mcpTools(for: policy).map(\.name),
      ["apple_calendar_list"]
    )
    policy.setAccess(.readWrite, for: .calendar)
    XCTAssertEqual(
      AppleDataSourceCatalog.mcpTools(for: policy).map(\.name),
      ["apple_calendar_list", "apple_calendar_create", "apple_calendar_delete"]
    )
    // Non-writable source (photos) ignores readWrite toggle
    policy.setEnabled(true, for: .photos)
    policy.setAccess(.readWrite, for: .photos)
    XCTAssertFalse(policy.allowsWrite(.photos))

    // 3. Live dynamic toolsProvider updates tools/list and gates tools/call without restarting server
    final class MutablePolicyBox: @unchecked Sendable {
      let lock = NSLock()
      var value = AppleDataSourcePolicy()
      func get() -> AppleDataSourcePolicy { lock.withLock { value } }
      func set(_ v: AppleDataSourcePolicy) { lock.withLock { value = v } }
    }
    let box = MutablePolicyBox()
    let token = "dyn-token-123"
    let server = PhoneMCPServer(
      port: 0,
      bindScope: .loopbackOnly,
      bearerToken: token,
      toolsProvider: {
        PhoneMCPToolCatalog.defaultTools + AppleDataSourceCatalog.mcpTools(for: box.get())
      }
    ) { name, _ in
      .text("ran \(name)")
    }
    let port = try await server.start()
    defer { server.stop() }

    // Initially apple_device_info is NOT exposed and rejected on call
    let (_, listBefore) = try await postRPC(
      port: port, token: token, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:]]
    )
    let namesBefore = (((try JSONSerialization.jsonObject(with: listBefore) as? [String: Any])?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
    XCTAssertFalse(namesBefore.contains("apple_device_info"))

    let (_, callBlocked) = try await postRPC(
      port: port, token: token,
      body: ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "apple_device_info", "arguments": [:]]]
    )
    let blockedResult = ((try JSONSerialization.jsonObject(with: callBlocked) as? [String: Any])?["result"] as? [String: Any])
    XCTAssertEqual(blockedResult?["isError"] as? Bool, true)

    // Enable deviceStatus live -> immediately visible and callable
    var next = AppleDataSourcePolicy()
    next.setEnabled(true, for: .deviceStatus)
    box.set(next)

    let (_, listAfter) = try await postRPC(
      port: port, token: token, body: ["jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": [:]]
    )
    let namesAfter = (((try JSONSerialization.jsonObject(with: listAfter) as? [String: Any])?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
    XCTAssertTrue(namesAfter.contains("apple_device_info"))

    let (_, callAllowed) = try await postRPC(
      port: port, token: token,
      body: ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "apple_device_info", "arguments": [:]]]
    )
    let allowedResult = ((try JSONSerialization.jsonObject(with: callAllowed) as? [String: Any])?["result"] as? [String: Any])
    XCTAssertEqual(allowedResult?["isError"] as? Bool, false)
    let allowedText = ((allowedResult?["content"] as? [[String: Any]])?.first?["text"] as? String)
    XCTAssertEqual(allowedText, "ran apple_device_info")
  }

  func testOriginSessionIdProtocolVersionAndStopCancelsInFlight() async throws {
    let token = "sec-tok-999"
    final class FlightTracker: @unchecked Sendable {
      let lock = NSLock()
      var entered = false
      var cancelled = false
    }
    let tracker = FlightTracker()

    let server = PhoneMCPServer(
      port: 0,
      bindScope: .loopbackOnly,
      bearerToken: token
    ) { name, _ in
      if name == "iphone_home" {
        tracker.lock.withLock { tracker.entered = true }
        do {
          try await Task.sleep(for: .seconds(5))
        } catch {
          tracker.lock.withLock { tracker.cancelled = true }
          return .text("cancelled", isError: true)
        }
      }
      return .text("ok")
    }
    let port = try await server.start()
    defer { server.stop() }

    // 1. Cross-origin browser Origin header rejected with 403
    var badOriginReq = URLRequest(url: makeURL(port: port, path: "/mcp"))
    badOriginReq.httpMethod = "POST"
    badOriginReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    badOriginReq.setValue("https://evil.example.com", forHTTPHeaderField: "Origin")
    badOriginReq.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "ping"])
    let (_, badOriginAny) = try await URLSession.shared.data(for: badOriginReq)
    XCTAssertEqual((badOriginAny as? HTTPURLResponse)?.statusCode, 403)

    // 2. Unsupported MCP-Protocol-Version rejected with 400
    var badVerReq = URLRequest(url: makeURL(port: port, path: "/mcp"))
    badVerReq.httpMethod = "POST"
    badVerReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    badVerReq.setValue("1999-01-01", forHTTPHeaderField: "MCP-Protocol-Version")
    badVerReq.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "method": "ping"])
    let (_, badVerAny) = try await URLSession.shared.data(for: badVerReq)
    XCTAssertEqual((badVerAny as? HTTPURLResponse)?.statusCode, 400)

    // 3. Unknown Mcp-Session-Id rejected with 404
    let (badSessResp, _) = try await postRPC(
      port: port,
      token: token,
      body: ["jsonrpc": "2.0", "id": 3, "method": "ping"],
      sessionID: "non-existent-session-id"
    )
    XCTAssertEqual(badSessResp.statusCode, 404)

    // 4. Write tool classifier matches expected write tools
    XCTAssertTrue(AppleDataSourceCatalog.isWriteTool("apple_calendar_create"))
    XCTAssertTrue(AppleDataSourceCatalog.isWriteTool("apple_reminders_complete"))
    XCTAssertTrue(AppleDataSourceCatalog.isWriteTool("apple_notification_send"))
    XCTAssertFalse(AppleDataSourceCatalog.isWriteTool("apple_calendar_list"))
    XCTAssertFalse(AppleDataSourceCatalog.isWriteTool("apple_photos_read"))

    // 5. stop() actually cancels an in-flight tool handler and terminates its HTTP connection
    var inflightReq = URLRequest(url: makeURL(port: port, path: "/mcp"))
    inflightReq.httpMethod = "POST"
    inflightReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
    inflightReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    inflightReq.httpBody = try JSONSerialization.data(withJSONObject: [
      "jsonrpc": "2.0",
      "id": 99,
      "method": "tools/call",
      "params": ["name": "iphone_home", "arguments": [:]],
    ])
    let capturedReq = inflightReq
    let inflight = Task {
      try await URLSession.shared.data(for: capturedReq)
    }
    for _ in 0..<40 {
      if tracker.lock.withLock({ tracker.entered }) { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertTrue(tracker.lock.withLock { tracker.entered })
    server.stop()
    do {
      _ = try await inflight.value
      XCTFail("Expected in-flight HTTP call to abort when server stops")
    } catch {
      // Expected connection cancellation / reset
    }
    for _ in 0..<20 {
      if tracker.lock.withLock({ tracker.cancelled }) { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertTrue(tracker.lock.withLock { tracker.cancelled })
  }
}
