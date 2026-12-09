import XCTest

final class SceneLifecycleUITests: XCTestCase {
  func testColdLaunchBackgroundAndResume() {
    continueAfterFailure = false
    let app = XCUIApplication()
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    for launch in 1...2 {
      app.launch()
      // Fresh simulator permissions are deliberately denied: the singer UI must
      // still launch without a camera/torch or a connected rehearsal network.
      let deadline = Date().addingTimeInterval(60)
      while !app.buttons["Help & setup"].exists && Date() < deadline {
        let alert = springboard.alerts.firstMatch
        if alert.exists {
          if alert.buttons["Don’t Allow"].exists { alert.buttons["Don’t Allow"].tap() }
          else if alert.buttons["Don't Allow"].exists { alert.buttons["Don't Allow"].tap() }
          else if alert.buttons["OK"].exists { alert.buttons["OK"].tap() }
        }
        _ = app.buttons["Help & setup"].waitForExistence(timeout: 1)
      }
      XCTAssertTrue(app.buttons["Help & setup"].exists, app.debugDescription)
      XCTAssertEqual(app.state, .runningForeground)
      let cold = XCTAttachment(screenshot: app.screenshot())
      cold.name = "Cold launch \(launch)"
      cold.lifetime = .keepAlways
      add(cold)

      app.buttons["Help & setup"].tap()
      let checks = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Connection & phone checks")).firstMatch
      XCTAssertTrue(checks.waitForExistence(timeout: 10), app.debugDescription)
      checks.tap()
      XCTAssertTrue(app.buttons["Back to performance"].waitForExistence(timeout: 10))
      app.buttons["Back to performance"].tap()
      XCUIDevice.shared.press(.home)
      XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
      app.activate()
      XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
      XCTAssertTrue(app.buttons["Help & setup"].waitForExistence(timeout: 15))
      app.buttons["Help & setup"].tap()
      XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Connection & phone checks")).firstMatch.waitForExistence(timeout: 10), app.debugDescription)
      let resumed = XCTAttachment(screenshot: app.screenshot())
      resumed.name = "Interactive after resume \(launch)"
      resumed.lifetime = .keepAlways
      add(resumed)
      app.terminate()
    }
  }
}
