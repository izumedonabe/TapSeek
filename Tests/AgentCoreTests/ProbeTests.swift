import XCTest

@testable import DSHBridge

final class ProbeTests: XCTestCase {
  func testUpstreamParity() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let script = try String(
      contentsOf: root.appendingPathComponent(".cache/dsh.js"), encoding: .utf8)
    let url = try XCTUnwrap(Bundle.module.url(forResource: "reference", withExtension: "jsonl"))
    let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
    XCTAssertEqual(lines.count, 3)
    for (scenario, line) in zip(Scenario.allCases, lines) {
      let actual = try HarnessProbe.run(scenario, script: script)
      XCTAssertEqual(
        try JSONSerialization.jsonObject(with: Data(actual.utf8)) as? NSDictionary,
        try JSONSerialization.jsonObject(with: Data(line.utf8)) as? NSDictionary)
    }
  }
}

extension ProbeTests {
  private func store() throws -> (RuntimeStore, URL) {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let config = try String(
      contentsOf: root.appendingPathComponent("ios/Runtime.xcconfig"), encoding: .utf8)
    let lines = config.split(separator: "\n").map { String($0.split(separator: " ").last!) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return (RuntimeStore(folder: dir, pin: lines[0], commit: lines[1]), dir)
  }
  func testInstallAndTamper() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let (store, dir) = try store()
    defer { try? FileManager.default.removeItem(at: dir) }
    let data = try Data(contentsOf: root.appendingPathComponent(".cache/dsh.js"))
    let installed = try await store.install(data)
    let question = "测试 \n ' \" \(UUID().uuidString)"
    let response = try await installed.ask(question) { input in
      XCTAssertEqual(input, question)
      return "实际返回文本 \n \u{1F30F}"
    }
    XCTAssertEqual(response, "实际返回文本 \n \u{1F30F}")
    do {
      _ = try await store.install(Data("modified".utf8))
      XCTFail()
    } catch { XCTAssertEqual(error as? InstallError, .corrupt) }
    let offline = RuntimeStore(folder: dir, pin: installed.digest, commit: installed.commit)
    let verified = try await offline.cached()
    XCTAssertEqual(verified?.bytes, data.count)
    try Data("modified".utf8).write(to: dir.appendingPathComponent("runtime.js"))
    do {
      _ = try await offline.cached()
      XCTFail()
    } catch { XCTAssertEqual(error as? InstallError, .corrupt) }
  }
  func testDownload() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["IUA_HTTP_TEST"] == "1")
    let (store, dir) = try store()
    defer { try? FileManager.default.removeItem(at: dir) }
    let engine = try await store.download(URL(string: "http://127.0.0.1:8765/dsh.js")!)
    XCTAssertGreaterThan(engine.bytes, 0)
  }
}

extension ProbeTests {
  func testInvalidSourceIsRejectedBeforeNetwork() async throws {
    let (store, _) = try store()
    for address in [
      "file:///tmp/runtime.js", "http://example.com/dsh.js", "https://user:pass@example.com/dsh.js",
    ] {
      do {
        _ = try await store.download(XCTUnwrap(URL(string: address)))
        XCTFail("Invalid URL accepted")
      } catch InstallError.address {}
    }
  }

  func testCancelledInstallPreservesNoPartialFile() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appendingPathComponent(".cache/dsh.js"))
    let (store, dir) = try store()
    defer { try? FileManager.default.removeItem(at: dir) }
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await store.install(data)
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled install succeeded")
    } catch is CancellationError {}
    let engine = try await store.cached()
    XCTAssertNil(engine)
  }

  func testControlledHTTPSRedirectPolicy() async throws {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let origin = try XCTUnwrap(URL(string: "https://github.com/izumedonabe/TapSeek/releases/latest/download/dsh.js"))
    let task = session.dataTask(with: origin)
    let response = try XCTUnwrap(
      HTTPURLResponse(url: origin, statusCode: 302, httpVersion: nil, headerFields: nil))

    func evaluate(_ delegate: ControlledHTTPSRedirect, target: String) async throws -> URL? {
      let url = try XCTUnwrap(URL(string: target))
      let next: URLRequest? = await withCheckedContinuation { continuation in
        delegate.urlSession(
          session, task: task, willPerformHTTPRedirection: response,
          newRequest: URLRequest(url: url)
        ) { req in
          continuation.resume(returning: req)
        }
      }
      return next?.url
    }

    // HTTPS -> HTTPS allowed up to 3 hops (e.g., GitHub Releases -> objects.githubusercontent.com)
    let httpsDelegate = ControlledHTTPSRedirect(allowHTTPSRedirects: true)
    let cdn1 = "https://release-assets.githubusercontent.com/hop1/dsh.js"
    let cdn2 = "https://objects.githubusercontent.com/hop2/dsh.js"
    let cdn3 = "https://cdn.example.com/hop3/dsh.js"
    let cdn4 = "https://cdn.example.com/hop4/dsh.js"
    let r1 = try await evaluate(httpsDelegate, target: cdn1)
    let r2 = try await evaluate(httpsDelegate, target: cdn2)
    let r3 = try await evaluate(httpsDelegate, target: cdn3)
    let r4 = try await evaluate(httpsDelegate, target: cdn4)
    XCTAssertEqual(r1?.absoluteString, cdn1)
    XCTAssertEqual(r2?.absoluteString, cdn2)
    XCTAssertEqual(r3?.absoluteString, cdn3)
    XCTAssertNil(r4, "Should block redirects beyond maxHops")

    // Downgrade to HTTP, file URL, or embedded credentials must always be blocked
    let fresh = ControlledHTTPSRedirect(allowHTTPSRedirects: true)
    let httpDowngrade = try await evaluate(fresh, target: "http://objects.githubusercontent.com/dsh.js")
    let fileRedirect = try await evaluate(fresh, target: "file:///tmp/dsh.js")
    let credRedirect = try await evaluate(fresh, target: "https://user:pass@objects.githubusercontent.com/dsh.js")
    XCTAssertNil(httpDowngrade)
    XCTAssertNil(fileRedirect)
    XCTAssertNil(credRedirect)

    // DEBUG local HTTP downloads must never follow any redirect
    let localDelegate = ControlledHTTPSRedirect(allowHTTPSRedirects: false)
    let localRedirect = try await evaluate(localDelegate, target: cdn1)
    XCTAssertNil(localRedirect)
  }

  func testInstallBundledVerifiesPinAndRejectsTamper() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let validURL = root.appendingPathComponent(".cache/dsh.js")
    let (store, dir) = try store()
    defer { try? FileManager.default.removeItem(at: dir) }

    let installed = try await store.installBundled(at: validURL)
    XCTAssertGreaterThan(installed.bytes, 0)
    let cached = try await store.cached()
    XCTAssertEqual(cached?.digest, installed.digest)

    let badFile = dir.appendingPathComponent("tampered.js")
    try Data("console.log('tampered')".utf8).write(to: badFile)
    let (store2, dir2) = try self.store()
    defer { try? FileManager.default.removeItem(at: dir2) }
    do {
      _ = try await store2.installBundled(at: badFile)
      XCTFail("Tampered bundled runtime should be rejected")
    } catch {
      XCTAssertEqual(error as? InstallError, .corrupt)
    }
    let cached2 = try await store2.cached()
    XCTAssertNil(cached2)
  }
}
