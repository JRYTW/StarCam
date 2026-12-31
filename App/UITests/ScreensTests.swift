import XCTest

/// Walks through all pages once and keeps a picture of each.
final class ScreensTests: XCTestCase {
  private let app = XCUIApplication()

  private func shoot(_ name: String) {
    let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    a.name = name
    a.lifetime = .keepAlways
    add(a)
  }

  private func tap(_ e: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(e.waitForExistence(timeout: 10), file: file, line: line)
    e.tap()
  }

  func testPages() {
    continueAfterFailure = true
    app.launchArguments = ["-demo"]
    addUIInterruptionMonitor(withDescription: "permissions") { a in
      for n in ["Allow While Using App", "Allow", "OK", "允許", "好"] where a.buttons[n].exists { a.buttons[n].tap(); return true }
      return false
    }
    app.launch()
    // The first page asks for the location; touching anything lets the monitor above answer.
    let ask = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow While Using App"]
    if ask.waitForExistence(timeout: 5) { ask.tap() }
    XCTAssertTrue(app.staticTexts["把手機螢幕朝下，平放在地上"].waitForExistence(timeout: 20))
    shoot("1-whole-sky")
    tap(app.buttons["今晚的天空"])
    XCTAssertTrue(app.navigationBars["天空"].waitForExistence(timeout: 5))
    shoot("2-plan")
    tap(app.buttons["完成"])
    tap(app.buttons["設定"])
    XCTAssertTrue(app.navigationBars["設定"].waitForExistence(timeout: 5))
    shoot("3-settings")
    tap(app.buttons["完成"])
    tap(app.buttons["作品"])
    XCTAssertTrue(app.navigationBars["作品"].waitForExistence(timeout: 5))
    shoot("4-gallery")
    tap(app.buttons["shot"].firstMatch)
    XCTAssertTrue(app.sliders["曝光"].waitForExistence(timeout: 15))
    sleep(2)
    shoot("5-editor")
    tap(app.buttons["魚眼星圖"])
    // The simulator is slow: the picture says when it is there.
    XCTAssertTrue(app.images["chart"].waitForExistence(timeout: 60))
    shoot("6-star-chart")
    app.buttons["完成"].firstMatch.tap()
    tap(app.navigationBars["作品"].buttons["完成"])
    tap(app.buttons["銀河"])
    sleep(2)
    // Without a camera the simulator says so.
    if app.alerts.buttons["好"].waitForExistence(timeout: 3) { app.alerts.buttons["好"].tap() }
    app.tap()
    tap(app.buttons.containing(NSPredicate(format: "label BEGINSWITH '更多'")).firstMatch)
    sleep(2)
    shoot("7-milky-way")
  }
}
