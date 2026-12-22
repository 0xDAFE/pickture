//
//  PicktureUITests.swift
//  PicktureUITests
//
//  Created by Vibe Coder on 27.09.26.
//

import XCTest

final class PicktureUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunch() throws {
        let app = XCUIApplication()
        app.launch()
        #if os(iOS)
        let openFolder = app.buttons["OpenFolder"].firstMatch
        XCTAssertTrue(openFolder.waitForExistence(timeout: 5))
        app.buttons["Settings"].firstMatch.tap()
        let layout = app.buttons["LibraryGridStyle"].firstMatch
        XCTAssertTrue(layout.waitForExistence(timeout: 3))
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(openFolder.waitForExistence(timeout: 3))
        #else
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))
        #endif
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
