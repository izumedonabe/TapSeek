import AgentCore
import CryptoKit
import Foundation
import XCTest

final class WireGuardBridgeTests: XCTestCase {
  private let server = Curve25519.KeyAgreement.PrivateKey()
  private let client = Curve25519.KeyAgreement.PrivateKey()

  private func json(_ changes: [String: Any] = [:]) throws -> Data {
    let record: [String: Any] = [
      "server_priv": server.rawRepresentation.base64EncodedString(),
      "client_pub": client.publicKey.rawRepresentation.base64EncodedString(),
      "udp_port": 51829, "rp_port": 49152,
    ]
    return try JSONSerialization.data(withJSONObject: record.merging(changes) { _, new in new })
  }

  func testExistingConfigAndStandardWireGuardExport() throws {
    let key = client.rawRepresentation.base64EncodedString()
    let config = try WireGuardBridgeConfig(json: json(["client_priv": key]))
    let conf = try config.standardConfig()
    XCTAssertTrue(conf.contains("[Interface]"))
    XCTAssertTrue(conf.contains("PrivateKey = \(key)"))
    XCTAssertTrue(conf.contains("Address = 10.7.0.10/32"))
    XCTAssertTrue(conf.contains("MTU = 1280"))
    XCTAssertTrue(conf.contains("[Peer]"))
    XCTAssertTrue(conf.contains("PublicKey = \(server.publicKey.rawRepresentation.base64EncodedString())"))
    XCTAssertTrue(conf.contains("AllowedIPs = 10.7.0.1/32"))
    XCTAssertTrue(conf.contains("Endpoint = 127.0.0.1:51829"))
    XCTAssertTrue(conf.contains("PersistentKeepalive = 5"))
    XCTAssertFalse(conf.contains(config.serverPrivateKey))
    XCTAssertFalse(conf.contains("include-tun"))
    XCTAssertFalse(conf.contains("peer-passthrough-ports"))
  }

  func testStandbyRoutesKeepNodeKeysSeparate() throws {
    let saved = try WireGuardStandby.generate()
    let primary = try WireGuardBridgeConfig(json: json(["rp_port": 49555]))
    let routes = try WireGuardStandby.routes(primary: primary, saved: saved)
    XCTAssertEqual(routes.map(\.udpPort), [51829, 51830, 51831])
    XCTAssertEqual(Set(routes.map(\.clientPublicKey)).count, 3)
    XCTAssertEqual(Set(routes.map(\.serverPrivateKey)).count, 3)
    for i in 1...2 {
      XCTAssertEqual(routes[i].rpPort, 49555)
      let conf = try routes[i].standardConfig(slot: i)
      XCTAssertTrue(conf.contains("# TapSeek-Standby-\(i)"))
      XCTAssertTrue(conf.contains("Address = 10.7.\(i).10/32"))
      XCTAssertTrue(conf.contains("AllowedIPs = 10.7.\(i).1/32"))
      XCTAssertTrue(conf.contains("Endpoint = 127.0.0.1:\(51829 + i)"))
      XCTAssertFalse(conf.contains(routes[i].serverPrivateKey))
      let reloaded = try WireGuardStandby.routes(primary: primary, saved: saved)
      XCTAssertEqual(try reloaded[i].standardConfig(slot: i), conf)
    }
    XCTAssertThrowsError(try primary.standardConfig(slot: 3))
    XCTAssertThrowsError(try WireGuardStandby.routes(primary: primary, saved: "[]"))
    let conflict = try WireGuardBridgeConfig(json: json(["udp_port": 51830]))
    XCTAssertThrowsError(try WireGuardStandby.routes(primary: conflict, saved: saved))
  }

  func testStandbyOnlyRotatesAfterProcessExit() {
    XCTAssertEqual(WireGuardStandby.order(last: 0, live: nil, enabled: false), [0])
    XCTAssertEqual(WireGuardStandby.order(last: 0, live: nil, enabled: true), [1, 2, 0])
    XCTAssertEqual(WireGuardStandby.order(last: 1, live: nil, enabled: true), [2, 1, 0])
    XCTAssertEqual(WireGuardStandby.order(last: 2, live: nil, enabled: true), [0, 1, 2, 0])
    XCTAssertEqual(WireGuardStandby.order(last: 1, live: 1, enabled: true).first, 1)
    XCTAssertEqual(WireGuardStandby.order(last: Int.max, live: nil, enabled: true).first, 0)
  }

  func testPublicOnlyClientCanConnectButCannotExport() throws {
    let config = try WireGuardBridgeConfig(json: json())
    XCTAssertEqual(config.rpPort, 49152)
    XCTAssertThrowsError(try config.standardConfig())
  }

  func testInvalidConfigurationFailsClosed() throws {
    for fields: [String: Any] in [
      ["udp_port": -1], ["udp_port": 65536], ["rp_port": 49151],
      ["rp_port": Int.max], ["rp_port": "49152"], ["client_pub": "invalid"],
      ["server_priv": Data(repeating: 0, count: 32).base64EncodedString()],
      ["client_priv": Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString()],
    ] {
      XCTAssertThrowsError(try WireGuardBridgeConfig(json: json(fields)))
    }
  }

  func testDirectLoopbackConfigValidation() throws {
    let defaultCfg = try DirectLoopbackConfig()
    XCTAssertEqual(defaultCfg.host, "10.7.0.1")
    XCTAssertEqual(defaultCfg.rpPort, 49152)

    for validHost in ["10.7.0.1", "10.7.0.2", "192.168.1.20", "172.16.0.1", "127.0.0.1", "fd00::1", "fe80::1"] {
      let cfg = try DirectLoopbackConfig(host: validHost, rpPort: 50000)
      XCTAssertEqual(cfg.host, validHost)
      XCTAssertEqual(cfg.rpPort, 50000)
    }

    for invalidHost in ["", "8.8.8.8", "1.1.1.1", "0.0.0.0", "255.255.255.255", "2001:4860:4860::8888", "example.com"] {
      XCTAssertThrowsError(try DirectLoopbackConfig(host: invalidHost, rpPort: 49152))
    }

    for invalidPort in [0, 80, 49151, 65536] {
      XCTAssertThrowsError(try DirectLoopbackConfig(host: "10.7.0.1", rpPort: invalidPort))
    }
  }

  @MainActor
  func testSharedOpenAndTeardown() async throws {
    let backend = CoreDeviceDriverTests.MockBackend()
    var starts = 0
    let session = ScreenConnection(
      open: { _, _ in
        starts += 1
        await Task.yield()
        return (backend, false)
      }, stop: {})
    async let a = session.connect()
    async let b = session.connect()
    _ = try await (a, b)
    XCTAssertEqual(starts, 1)
    XCTAssertTrue(session.state.isConnected)
    await session.disconnect()
    XCTAssertEqual(backend.log, ["releaseControl", "close"])
    XCTAssertEqual(session.state, .disconnected)
  }

  @MainActor
  func testDisconnectClosesAfterUnconfirmedRelease() async throws {
    let backend = CoreDeviceDriverTests.MockBackend()
    let session = ScreenConnection(open: { _, _ in (backend, true) }, stop: {})
    try await session.connect()
    backend.lock.withLock { backend.releaseControlError = ComputerError.unavailable }
    await session.disconnect()
    XCTAssertEqual(backend.log, ["releaseControl", "close"])
    XCTAssertTrue(session.controlReleaseUnconfirmed)
    XCTAssertEqual(session.state, .disconnected)
  }

  @MainActor
  func testLateOpenCannotResurrectDisconnectedBridge() async {
    let backend = CoreDeviceDriverTests.MockBackend()
    var started = false
    let session = ScreenConnection(
      open: { _, _ in
        started = true
        while !Task.isCancelled { await Task.yield() }
        return (backend, false)
      }, stop: {})
    let opening = Task { try await session.connect() }
    while !started { await Task.yield() }
    await session.disconnect()
    if case .success = await opening.result { XCTFail("late open") }
    XCTAssertEqual(backend.log, ["releaseControl", "close"])
    XCTAssertEqual(session.state, .disconnected)
  }

  @MainActor
  func testReadRetryLimitedAndActionNeverReplayed() async throws {
    var refreshes: [Bool] = []
    let session = ScreenConnection(
      open: { refreshing, _ in
        refreshes.append(refreshing)
        return (CoreDeviceDriverTests.MockBackend(), false)
      }, stop: {})
    var reads = 0
    do {
      try await session.perform(retryRead: true) { _ in
        reads += 1
        throw ComputerError.unavailable
      }
      XCTFail()
    } catch ComputerError.unavailable {}
    XCTAssertEqual(reads, 2)
    XCTAssertEqual(refreshes, [false, true])
    XCTAssertFalse(session.state.isConnected)
    var actions = 0
    do {
      try await session.perform { _ in
        actions += 1
        throw ComputerError.unexpectedResult
      }
      XCTFail()
    } catch ComputerError.unexpectedResult {}
    XCTAssertEqual(actions, 1)
    XCTAssertFalse(session.state.isConnected)
  }

  @MainActor
  func testFailedOpenLeavesVisibleErrorAndCanRetry() async throws {
    var attempts = 0
    let session = ScreenConnection(
      open: { _, _ in
        attempts += 1
        if attempts == 1 { throw WireGuardBridgeConfig.Issue.port }
        return (CoreDeviceDriverTests.MockBackend(), false)
      }, stop: {})
    do {
      try await session.connect()
      XCTFail()
    } catch WireGuardBridgeConfig.Issue.port {}
    guard case .failed = session.state else { return XCTFail() }
    try await session.connect()
    XCTAssertTrue(session.state.isConnected)
    await session.disconnect()
  }

  @MainActor
  func testUserDisconnectPausesButFailureAndPairingChangeStop() async throws {
    actor Events {
      var log: [String] = []
      func record(_ name: String) { log.append(name) }
    }
    let events = Events()
    let session = ScreenConnection(
      open: { _, _ in (CoreDeviceDriverTests.MockBackend(), false) },
      pause: { await events.record("pause") },
      stop: { await events.record("stop") })
    try await session.connect()
    await session.disconnect()
    await session.disconnect(keepPeer: false)
    do {
      try await session.perform { _ in throw ComputerError.unavailable }
      XCTFail("failed action")
    } catch ComputerError.unavailable {}
    let log = await events.log
    XCTAssertEqual(log, ["pause", "stop", "stop"])
  }

  @MainActor
  func testClearAXVisualsIfConnectedNoOpWhenDisconnectedAndNeverTearsDownOnFailure() async throws {
    actor Events {
      var log: [String] = []
      func record(_ name: String) { log.append(name) }
    }
    let events = Events()
    let backend = CoreDeviceDriverTests.MockBackend()
    var opens = 0
    let session = ScreenConnection(
      open: { _, _ in
        opens += 1
        return (backend, true)
      },
      pause: { await events.record("pause") },
      stop: { await events.record("stop") }
    )

    await session.clearAXVisualsIfConnected()
    XCTAssertEqual(opens, 0)
    XCTAssertEqual(session.state, .disconnected)
    XCTAssertEqual(session.generation, 0)
    XCTAssertTrue(backend.lock.withLock { backend.log.isEmpty })

    try await session.connect()
    let genBefore = session.generation
    await session.clearAXVisualsIfConnected()
    XCTAssertEqual(opens, 1)
    XCTAssertTrue(session.state.isConnected)
    XCTAssertEqual(session.generation, genBefore)
    XCTAssertEqual(backend.lock.withLock { backend.log }, ["axVisuals(false)"])

    backend.lock.withLock { backend.axVisualsError = ComputerError.unavailable }
    await session.clearAXVisualsIfConnected()
    XCTAssertTrue(session.state.isConnected)
    XCTAssertEqual(session.generation, genBefore)
    XCTAssertFalse(session.controlReleaseUnconfirmed)
    let eventLogAfterUnavailable = await events.log
    XCTAssertTrue(eventLogAfterUnavailable.isEmpty)

    backend.lock.withLock { backend.axVisualsError = ComputerError.unexpectedResult }
    await session.clearAXVisualsIfConnected()
    XCTAssertTrue(session.state.isConnected)
    XCTAssertEqual(session.generation, genBefore)
    let eventLogAfterUnexpected = await events.log
    XCTAssertTrue(eventLogAfterUnexpected.isEmpty)
    XCTAssertEqual(
      backend.lock.withLock { backend.log },
      ["axVisuals(false)", "axVisuals(false)", "axVisuals(false)"]
    )

    await session.disconnect()
  }

  @MainActor
  func testReleaseControlIfConnectedNoOpWhenDisconnectedFlipsHevcWarmedAndSwallowsErrors()
    async throws
  {
    actor Events {
      var log: [String] = []
      func record(_ name: String) { log.append(name) }
    }
    let events = Events()
    let backend = CoreDeviceDriverTests.MockBackend()
    var opens = 0
    let session = ScreenConnection(
      open: { _, _ in
        opens += 1
        return (backend, true)
      },
      pause: { await events.record("pause") },
      stop: { await events.record("stop") }
    )

    await session.releaseControlIfConnected()
    XCTAssertEqual(opens, 0)
    XCTAssertEqual(session.state, .disconnected)
    XCTAssertEqual(session.generation, 0)
    XCTAssertTrue(backend.lock.withLock { backend.log.isEmpty })

    try await session.connect()
    XCTAssertEqual(session.state, .connected(services: 0, hevcWarmed: true))
    let genBefore = session.generation
    await session.releaseControlIfConnected()
    XCTAssertEqual(opens, 1)
    XCTAssertEqual(session.state, .connected(services: 0, hevcWarmed: false))
    XCTAssertEqual(session.generation, genBefore)
    XCTAssertEqual(backend.lock.withLock { backend.log }, ["releaseControl"])
    XCTAssertFalse(session.controlReleaseUnconfirmed)
    let eventLogAfterClean = await events.log
    XCTAssertTrue(eventLogAfterClean.isEmpty)

    backend.lock.withLock { backend.releaseControlError = ComputerError.unavailable }
    await session.releaseControlIfConnected()
    XCTAssertEqual(session.state, .connected(services: 0, hevcWarmed: false))
    XCTAssertEqual(session.generation, genBefore)
    XCTAssertTrue(session.controlReleaseUnconfirmed)
    let eventLogAfterUnavailable = await events.log
    XCTAssertTrue(eventLogAfterUnavailable.isEmpty)

    backend.lock.withLock { backend.releaseControlError = ComputerError.unexpectedResult }
    await session.releaseControlIfConnected()
    XCTAssertEqual(session.state, .connected(services: 0, hevcWarmed: false))
    XCTAssertEqual(session.generation, genBefore)
    let eventLogAfterUnexpected = await events.log
    XCTAssertTrue(eventLogAfterUnexpected.isEmpty)
    XCTAssertEqual(
      backend.lock.withLock { backend.log },
      ["releaseControl", "releaseControl", "releaseControl"]
    )
    backend.lock.withLock { backend.releaseControlError = nil }
    await session.releaseControlIfConnected()
    XCTAssertTrue(session.controlReleaseUnconfirmed)
    session.acknowledgeControlWarning()
    XCTAssertFalse(session.controlReleaseUnconfirmed)

    await session.disconnect()
  }
}
