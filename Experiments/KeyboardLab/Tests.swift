import XCTest

#if targetEnvironment(simulator)
import Network

final class Tests: XCTestCase {
    @MainActor func testEnable() {
        let app = XCUIApplication()
        app.launch()
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        for name in ["通用", "键盘", "键盘", "添加新键盘", "IUA Lab"] {
            if name == "添加新键盘", settings.staticTexts["IUA Lab"].firstMatch.exists { return }
            let el = settings.cells.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            guard el.waitForExistence(timeout: 4) else { XCTFail("missing " + name); return }
            el.tap()
        }
        XCTAssertTrue(settings.staticTexts["IUA Lab"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(settings.navigationBars["键盘"].firstMatch.waitForExistence(timeout: 3))
    }
    @MainActor private func chooseLab(_ app: XCUIApplication) -> Bool {
        for i in 0...2 {
            if app.buttons["Arm sample"].firstMatch.waitForExistence(timeout: i == 0 ? 2 : 8) {
                print("LAB selected after", i)
                return true
            }
            let globe = app.buttons.matching(NSPredicate(
                format: "label IN %@", ["Next keyboard", "下一个键盘"]
            )).firstMatch
            guard i < 2, globe.exists else { break }
            if app.buttons["Continue"].firstMatch.exists {
                app.buttons["Continue"].firstMatch.tap()
            } else {
                globe.press(forDuration: 1)
                if app.staticTexts["IUA Lab"].firstMatch.waitForExistence(timeout: 2) {
                    app.staticTexts["IUA Lab"].firstMatch.tap()
                }
            }
        }
        XCTFail("Lab keyboard unavailable")
        return false
    }
    @MainActor func testInput() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let publish = app.buttons["publish"]
        publish.tap()
        XCTAssertTrue(app.staticTexts["Published"].exists)
        app.textFields["fieldA"].tap()
        guard chooseLab(app) else { return }
        let arm = app.buttons["Arm sample"]
        let insert = app.buttons["Insert sample"]
        arm.tap()
        XCTAssertTrue(app.staticTexts["Armed restricted"].waitForExistence(timeout: 2))
        insert.tap()
        XCTAssertTrue(app.staticTexts["A matched"].waitForExistence(timeout: 3))
        print("LAB A matched")
        insert.tap()
        XCTAssertTrue(app.staticTexts["Blocked"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.staticTexts["A matched"].exists)
        // A superseded request must not send either payload.
        let original = app.textFields["fieldA"].value as? String
        publish.tap()
        arm.tap()
        XCTAssertTrue(app.staticTexts["Armed restricted"].waitForExistence(timeout: 2))
        publish.tap()
        insert.tap()
        XCTAssertTrue(app.staticTexts["Blocked"].waitForExistence(timeout: 2))
        XCTAssertEqual(app.textFields["fieldA"].value as? String, original)
        print("LAB superseded sample blocked")
        publish.tap()
        arm.tap()
        XCTAssertTrue(app.staticTexts["Armed restricted"].waitForExistence(timeout: 2))
        app.textFields["fieldB"].tap()
        guard chooseLab(app) else { return }
        insert.tap()
        XCTAssertTrue(app.staticTexts["Blocked"].waitForExistence(timeout: 2))
        XCTAssertEqual(app.textFields["fieldB"].value as? String, "Field B")
        XCTAssertEqual(app.textFields["fieldA"].value as? String, original)
        print("LAB switched field blocked")
        arm.tap()
        insert.tap()
        XCTAssertTrue(app.staticTexts["B matched"].waitForExistence(timeout: 3))
        print("LAB B matched")
        app.buttons["Show secure field"].tap()
        app.secureTextFields["secure"].tap()
        XCTAssertTrue(arm.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        print("LAB secure system keyboard")
    }
    @MainActor func testOtherApp() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["publish"].tap()
        XCTAssertTrue(app.staticTexts["Published"].exists)
        let expected = app.staticTexts["sampleText"].label
        XCTAssertTrue(expected.hasPrefix("中文"))
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        let search = settings.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 4))
        search.tap()
        guard chooseLab(settings) else { return }
        settings.buttons["Arm sample"].tap()
        XCTAssertTrue(settings.staticTexts["Armed restricted"].waitForExistence(timeout: 2))
        settings.buttons["Insert sample"].tap()
        let match = NSPredicate(format: "value == %@", expected)
        let found = XCTNSPredicateExpectation(predicate: match, object: search)
        XCTAssertEqual(XCTWaiter.wait(for: [found], timeout: 4), .completed)
        print("LAB other app matched")
    }
    @MainActor func testSafariReturn() throws {
        continueAfterFailure = false
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        defer { listener.cancel() }
        let ready = expectation(description: "loopback ready")
        let queue = DispatchQueue(label: "lab.fixture")
        let marker = "IUA-" + UUID().uuidString.prefix(8)
        let requestID = UUID().uuidString
        let requestPrefix = Data("GET /\(requestID) HTTP/".utf8)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { client in
            client.start(queue: queue)
            client.receive(minimumIncompleteLength: requestPrefix.count, maximumLength: 4096) { data, _, _, _ in
                guard let data, data.starts(with: requestPrefix) else {
                    client.cancel()
                    return
                }
                let page = "<html><body><h1>\(marker)</h1></body></html>"
                let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n" + page
                client.send(content: Data(reply.utf8), completion: .contentProcessed { _ in client.cancel() })
            }
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 4)
        let port = try XCTUnwrap(listener.port?.rawValue)
        let app = XCUIApplication()
        app.launchEnvironment["IUA_TEST_PORT"] = String(port)
        app.launchEnvironment["IUA_TEST_PATH"] = requestID
        app.launch()
        app.buttons["publish"].tap()
        let expected = app.staticTexts["sampleText"].label
        XCTAssertEqual(expected, "http://127.0.0.1:\(port)/\(requestID)")
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        let title = safari.descendants(matching: .any)["TabBarItemTitle"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 4))
        title.tap()
        guard chooseLab(safari) else { return }
        safari.buttons["Arm sample"].tap()
        XCTAssertTrue(safari.staticTexts["Armed restricted"].waitForExistence(timeout: 2))
        safari.buttons["Insert sample"].tap()
        let field = safari.textFields["URL"]
        XCTAssertEqual(field.value as? String, expected)
        safari.buttons["Return to local fixture"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(safari.webViews.staticTexts[String(marker)].firstMatch.waitForExistence(timeout: 6))
        print("LAB Safari Return loaded local page")
    }

    @MainActor func testSafariInput() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["publish"].tap()
        let expected = app.staticTexts["sampleText"].label
        XCTAssertTrue(expected.hasPrefix("中文"))
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        let title = safari.descendants(matching: .any)["TabBarItemTitle"].firstMatch
        if !title.waitForExistence(timeout: 3) { XCTFail("missing collapsed address bar"); return }
        title.tap()
        guard chooseLab(safari) else { return }
        safari.buttons["Arm sample"].tap()
        XCTAssertTrue(safari.staticTexts["Armed restricted"].waitForExistence(timeout: 2))
        safari.buttons["Insert sample"].tap()
        let field = safari.textFields["URL"]
        XCTAssertTrue(field.waitForExistence(timeout: 2))
        XCTAssertEqual(field.value as? String, expected)
        print("LAB Safari matched")
        let clear = safari.buttons["ClearTextButton"]
        XCTAssertTrue(clear.isEnabled)
        clear.tap()
        XCTAssertFalse(clear.isEnabled)
        XCTAssertNotEqual(field.value as? String, expected)
        print("LAB Safari cleared")
        safari.buttons["CancelBarItemButton"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 3))
    }
}
#endif
