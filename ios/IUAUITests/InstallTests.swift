import XCTest

@MainActor
final class InstallTests: XCTestCase {
  func testInstallRunAndRelaunch() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
    app.launch()
    let ok = app.staticTexts["runtime.installed"]
    XCTAssertTrue(ok.waitForExistence(timeout: 35), app.debugDescription)
    #if targetEnvironment(simulator)
      app.buttons["settings.open"].tap()
      let diagLink = app.buttons["settings.diagnostics"]
      if !diagLink.isHittable { app.swipeUp() }
      XCTAssertTrue(diagLink.waitForExistence(timeout: 5), app.debugDescription)
      diagLink.tap()
      let loopbackBtn = app.buttons["loopback.run"]
      XCTAssertTrue(loopbackBtn.waitForExistence(timeout: 5), app.debugDescription)
      loopbackBtn.tap()
      let report = app.staticTexts["loopback.result"]
      XCTAssertTrue(report.waitForExistence(timeout: 6))
      XCTAssertEqual(report.label, "模拟器本地自检通过。未测试本机回环隧道。")
      app.navigationBars["开发者诊断"].buttons.element(boundBy: 0).tap()
      XCTAssertTrue(app.buttons["settings.done"].waitForExistence(timeout: 5))
      app.buttons["settings.done"].tap()
    #endif

    // Verify clean setup prompt when no API key is configured (no fake offline demo)
    let setup = app.buttons["setup.provider"]
    XCTAssertTrue(setup.waitForExistence(timeout: 5), app.debugDescription)

    // Relaunch and confirm offline runtime persists + sessions drawer opens cleanly
    app.terminate()
    app.launch()
    XCTAssertTrue(ok.waitForExistence(timeout: 10))

    app.buttons["sessions.open"].tap()
    XCTAssertTrue(app.buttons["drawer.newSession"].waitForExistence(timeout: 5), app.debugDescription)
    app.buttons["sessions.close"].tap()
  }

  func testHarnessVisualAuditLightAndDark() {
    continueAfterFailure = false
    for (label, flag) in [("light", "--force-light"), ("dark", "--force-dark")] {
      let app = XCUIApplication()
      app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", flag]
      app.launch()
      XCTAssertTrue(app.staticTexts["runtime.installed"].waitForExistence(timeout: 25))

      // 1. Clean Empty / Welcome State
      let emptyShot = XCTAttachment(screenshot: app.screenshot())
      emptyShot.name = "audit_\(label)_01_empty"
      emptyShot.lifetime = .keepAlways
      add(emptyShot)

      // 2. Harness Mode / Model Switcher
      app.buttons["harness.mode"].tap()
      XCTAssertTrue(app.buttons["mode.done"].waitForExistence(timeout: 5))
      let modeShot = XCTAttachment(screenshot: app.screenshot())
      modeShot.name = "audit_\(label)_04_mode"
      modeShot.lifetime = .keepAlways
      add(modeShot)
      app.buttons["mode.done"].tap()

      // 5. Sessions Drawer Sheet
      app.buttons["sessions.open"].tap()
      XCTAssertTrue(app.buttons["sessions.close"].waitForExistence(timeout: 5))
      let sessionsShot = XCTAttachment(screenshot: app.screenshot())
      sessionsShot.name = "audit_\(label)_05_sessions"
      sessionsShot.lifetime = .keepAlways
      add(sessionsShot)
      app.buttons["sessions.close"].tap()

      // 6. Settings Sheet (Alma-style Hub + Diagnostics)
      app.buttons["settings.open"].tap()
      XCTAssertTrue(app.buttons["settings.providers"].waitForExistence(timeout: 5))
      let settingsShot = XCTAttachment(screenshot: app.screenshot())
      settingsShot.name = "audit_\(label)_06_settings"
      settingsShot.lifetime = .keepAlways
      add(settingsShot)

      let diagLink = app.buttons["settings.diagnostics"]
      if !diagLink.isHittable { app.swipeUp() }
      if diagLink.waitForExistence(timeout: 3) {
        diagLink.tap()
        XCTAssertTrue(app.buttons["loopback.run"].waitForExistence(timeout: 5))
        app.navigationBars["开发者诊断"].buttons.element(boundBy: 0).tap()
      }
      XCTAssertTrue(app.buttons["settings.done"].waitForExistence(timeout: 5))
      app.buttons["settings.done"].tap()

      // 8. 1:1 DSH Plugins: Slash Commands (/), GoalBar, Plan Mode, Workspace & Plugin Manager
      let slashInput = app.textViews["composer.input"].exists
        ? app.textViews["composer.input"] : app.textFields["composer.input"]
      if slashInput.waitForExistence(timeout: 3) {
        slashInput.tap()
        slashInput.typeText("/")
        let slashMenu = app.otherElements["dsh.slashMenu"]
        _ = slashMenu.waitForExistence(timeout: 3)
        let slashShot = XCTAttachment(screenshot: app.screenshot())
        slashShot.name = "audit_\(label)_09_slash_commands"
        slashShot.lifetime = .keepAlways
        add(slashShot)

        // Create a real upstream /goal so GoalBar renders!
        slashInput.typeText("goal 验证手机端 1:1 DeepSeek Harness 插件")
        let sendBtn = app.buttons["composer.send"]
        if sendBtn.waitForExistence(timeout: 2) { sendBtn.tap() }
        _ = app.otherElements["dsh.goalBar"].waitForExistence(timeout: 5)
        let goalShot = XCTAttachment(screenshot: app.screenshot())
        goalShot.name = "audit_\(label)_10_goal_bar"
        goalShot.lifetime = .keepAlways
        add(goalShot)
      }

      // Open Plugin Manager via Mode Sheet
      app.buttons["harness.mode"].tap()
      if app.buttons["mode.done"].waitForExistence(timeout: 5) {
        let pluginLink = app.buttons["mode.plugins"]
        if !pluginLink.isHittable { app.swipeUp() }
        if pluginLink.waitForExistence(timeout: 3) {
          pluginLink.tap()
          XCTAssertTrue(app.navigationBars["DSH 插件与 MCP 管理"].waitForExistence(timeout: 5))
          let plugShot = XCTAttachment(screenshot: app.screenshot())
          plugShot.name = "audit_\(label)_12_plugin_manager"
          plugShot.lifetime = .keepAlways
          add(plugShot)
        }
      }

      app.terminate()
    }
  }
}

#if DEBUG
@MainActor
final class KeyboardIntegrationTests: XCTestCase {
  private func marker(_ prefix: String, _ app: XCUIApplication) -> XCUIElement {
    app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "iua.keyboard." + prefix)).firstMatch
  }

  private func selectKeyboard(_ app: XCUIApplication) {
    let idle = marker("idle", app)
    if idle.waitForExistence(timeout: 2) { return }
    let globe = app.buttons.matching(NSPredicate(format: "label IN %@", ["Next keyboard", "下一个键盘"])).firstMatch
    XCTAssertTrue(globe.waitForExistence(timeout: 3))
    globe.press(forDuration: 1)
    let option = app.staticTexts["TapSeek Keyboard — TapSeek"].firstMatch
    XCTAssertTrue(option.waitForExistence(timeout: 3))
    option.tap()
    XCTAssertTrue(idle.waitForExistence(timeout: 6))
  }

  private func openKeyboardList(_ settings: XCUIApplication) {
    settings.launch()
    for name in ["通用", "键盘", "键盘"] {
      XCTAssertEqual(settings.state, .runningForeground)
      let item = settings.cells.descendants(matching: .any).matching(
        NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
      XCTAssertTrue(item.waitForExistence(timeout: 5), name)
      item.tap()
    }
    XCTAssertTrue(settings.buttons["AddNewKeyboard"].waitForExistence(timeout: 4))
  }

  private func removeTestKeyboard(_ settings: XCUIApplication) {
    let label = settings.staticTexts["TapSeek Keyboard — TapSeek"].firstMatch
    let row = settings.cells.containing(.staticText, identifier: label.identifier.isEmpty ? label.label : label.identifier).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 3))
    guard row.exists, settings.state == .runningForeground else { return }
    row.swipeLeft()
    let delete = settings.buttons.matching(NSPredicate(format: "label IN %@", ["删除", "Delete"])).firstMatch
    if delete.waitForExistence(timeout: 2), label.exists, settings.state == .runningForeground {
      XCTAssertLessThan(abs(delete.frame.midY - label.frame.midY), 26)
      delete.tap()
    }
    XCTAssertTrue(row.waitForNonExistence(timeout: 3))
    print("IUA_KEYBOARD_REMOVED")
  }

  func testKeyboardTransfer() throws {
    #if targetEnvironment(simulator)
    try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "IUA-Keyboard-Integration",
      "Requires a dedicated disposable simulator")
    #else
    try XCTSkipUnless(ProcessInfo.processInfo.environment["IUA_KEYBOARD_TEST"] == "temporary",
      "Explicit device opt-in required")
    #endif
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--verify-keyboard"]
    app.launch()
    XCTAssertTrue(app.textFields["check.a"].waitForExistence(timeout: 4))
    let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    openKeyboardList(settings)
    let active = settings.staticTexts["TapSeek Keyboard — TapSeek"].firstMatch
    let initiallyAdded = active.exists
    #if targetEnvironment(simulator)
    let removeWhenDone = true
    #else
    let removeWhenDone = !initiallyAdded
    #endif
    if !initiallyAdded {
      settings.buttons["AddNewKeyboard"].tap()
      let option = settings.staticTexts["site.izumedonabe.IUA.dev"].firstMatch
      XCTAssertTrue(option.waitForExistence(timeout: 5))
      option.tap()
      XCTAssertTrue(active.waitForExistence(timeout: 5))
      print("IUA_KEYBOARD_ADDED")
    }
    if removeWhenDone {
      addTeardownBlock { @MainActor [self] in
        guard app.state == .runningForeground else { return }
        openKeyboardList(settings)
        removeTestKeyboard(settings)
      }
    }
    XCTAssertEqual(settings.state, .runningForeground)
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6))
    XCTAssertTrue(app.textFields["check.a"].waitForExistence(timeout: 4))
    let a = app.textFields["check.a"], b = app.textFields["check.b"]
    let prepare = app.buttons["check.prepare"], send = app.buttons["check.send"], clear = app.buttons["check.clear"]
    a.tap()
    selectKeyboard(app)
    prepare.tap()
    let ready = marker("ready.", app)
    XCTAssertTrue(ready.waitForExistence(timeout: 4))
    let expected = ready.identifier.replacingOccurrences(of: ".ready.", with: ".sent.")
    send.tap()
    XCTAssertTrue(app.staticTexts[expected].waitForExistence(timeout: 4))
    XCTAssertTrue(app.staticTexts["样本匹配"].waitForExistence(timeout: 3))
    let original = a.value as? String
    send.tap()
    XCTAssertEqual(a.value as? String, original)
    print("IUA_KEYBOARD_MATCHED no_duplicate=1")
    clear.tap()
    XCTAssertTrue(app.staticTexts["已清理"].waitForExistence(timeout: 2))
    XCTAssertTrue(marker("idle", app).waitForExistence(timeout: 3))
    a.tap()
    prepare.tap()
    XCTAssertTrue(ready.waitForExistence(timeout: 4))
    b.tap()
    // iOS can return to the system keyboard on focus change. An old request
    // must remain invalid even after explicitly choosing IUA again.
    XCTAssertTrue(ready.waitForNonExistence(timeout: 4))
    selectKeyboard(app)
    send.tap()
    XCTAssertFalse(marker("sent.", app).waitForExistence(timeout: 2))
    XCTAssertEqual(b.value as? String, "输入框 B")
    XCTAssertEqual(a.value as? String, "输入框 A")
    clear.tap()
    XCTAssertTrue(app.staticTexts["已清理"].waitForExistence(timeout: 3))
    print("IUA_KEYBOARD_FOCUS_BLOCKED cleaned=1")
  }
}
#endif
