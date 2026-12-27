#if os(macOS)
import XCTest

final class MacFindTests: XCTestCase {
    @MainActor
    func testMenuAndCommandFFindMoveAndClose() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSelectedView", "all",
                               "-InfluxSampleAhead", "60"]
        app.launch()
        let field = app.textFields["find-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        let result = app.buttons.matching(identifier: "find-result").firstMatch
        let count = app.staticTexts["find-count"]

        // The real Desk should leave typing with the timeline at launch.
        app.typeKey("x", modifierFlags: [])
        XCTAssertEqual(field.value as? String, "")

        app.menuBars.menuBarItems["Timeline"].click()
        app.menuItems["Find in Timeline…"].click()
        // Send keys to the app. Clicking the field here would hide a lost
        // focus request from the menu or the shortcut.
        app.typeText("hairlines")
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(count.waitForNonExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "")

        app.typeKey("f", modifierFlags: .command)
        app.typeText("serifs")
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        func waitForMatch(_ index: Int) {
            let prefix = "\(index) of "
            expectation(for: NSPredicate(format: "value BEGINSWITH %@ OR label BEGINSWITH %@", prefix, prefix),
                        evaluatedWith: count)
            waitForExpectations(timeout: 5)
        }
        app.typeKey("g", modifierFlags: .command)
        waitForMatch(1)
        app.typeKey("g", modifierFlags: .command)
        waitForMatch(2)
        app.typeKey("g", modifierFlags: [.shift, .command])
        waitForMatch(1)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.buttons["find-back"].waitForExistence(timeout: 5))
        XCTAssertTrue(count.waitForNonExistence(timeout: 5))
        app.buttons["find-back"].click()

        app.buttons["find-button"].click()
        app.typeText("hairlines")
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(count.waitForNonExistence(timeout: 5))

        field.click()
        app.typeText("hairlines")
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        app.buttons["find-clear"].click()
        XCTAssertTrue(count.waitForNonExistence(timeout: 5))
    }
}
#endif
