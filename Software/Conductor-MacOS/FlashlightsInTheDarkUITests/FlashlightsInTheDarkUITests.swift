//
//  FlashlightsInTheDarkUITests.swift
//  FlashlightsInTheDarkUITests
//
//  Created by Jonathan Nelson on 5/15/25.
//

import XCTest

final class FlashlightsInTheDarkUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testFixedPhonePreflightOpensWithNetworkingDisabled() {
        let app = XCUIApplication()
        app.launchEnvironment["FLASHLIGHTS_DISABLE_NETWORK"] = "1"
        app.launch()
        let prepare = app.buttons["prepareFixedPhones"]
        XCTAssertTrue(prepare.waitForExistence(timeout: 15))
        XCTAssertTrue(prepare.isEnabled)
        prepare.click()
        let view = app.buttons["fixedPhonePreflight"]
        XCTAssertTrue(view.waitForExistence(timeout: 5))
        view.click()
        let emptyReceipt = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", "No Go commands", "No Go commands")).firstMatch
        let didOpen = emptyReceipt.waitForExistence(timeout: 6)
        if !didOpen {
            let image = XCTAttachment(screenshot: app.screenshot())
            image.lifetime = .keepAlways
            add(image)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        XCTAssertTrue(didOpen)
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
