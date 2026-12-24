// The sign-in alert over the sample timeline, with its accounts shown as
// signed out (they have no credentials). Sample runs never reach the
// network, so this checks what shows, not a real sign-in.
import XCTest

final class SignInAlertTests: XCTestCase {
    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSampleSignedOut", "YES"]
        app.launch()
        return app
    }

    /// Signed-out accounts put a bar above the timeline: one line for all
    /// of them, whose button lists each with its own Sign in again.
    @MainActor
    func testSignedOutAccountsShowOneLineThatOpensTheList() throws {
        let app = launch()
        let alert = app.otherElements["sign-in-alert"]
        XCTAssertTrue(alert.waitForExistence(timeout: 15))
        // The sample feed has one Bluesky account and two Mastodon ones.
        XCTAssertTrue(app.staticTexts["3 accounts need signing in."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["sign-in-again"].exists)
        XCTAssertLessThan(alert.frame.height, 80)
        // The timeline starts below the bar, not under it.
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(timeline.frame.minY, alert.frame.maxY - 1)

        app.buttons["sign-in-list"].tap()
        let button = app.buttons["sign-in-again"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        XCTAssertTrue(button.isHittable)
        XCTAssertEqual(app.buttons.matching(identifier: "sign-in-again").count, 3)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "isn't signed in on this device")).firstMatch.exists)
        app.buttons["sign-in-list-done"].tap()
        XCTAssertTrue(button.waitForNonExistence(timeout: 5))
    }

    /// The default sample run has no alert.
    @MainActor
    func testNoAlertWhenAccountsAreFine() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES"]
        app.launch()
        XCTAssertTrue(app.collectionViews["timeline"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.otherElements["sign-in-alert"].exists)
    }
}
