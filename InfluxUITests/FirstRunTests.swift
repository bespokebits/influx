// The first screen of a reader who follows nothing yet: what Influx is, and
// what to add. It opens the same sheets as the Add menu.
import XCTest

final class FirstRunTests: XCTestCase {
    @MainActor
    func testANewReaderIsOfferedSomethingToAdd() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSampleEmpty", "YES"]
        app.launch()
        let title = app.staticTexts["first-run-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        XCTAssertEqual(title.label, "A news & social media reader designed for completionists")
        for id in ["first-run-bluesky", "first-run-mastodon", "first-run-feed", "first-run-import"] {
            XCTAssertTrue(app.buttons[id].isHittable, id)
        }
        app.buttons["first-run-feed"].tap()
        XCTAssertTrue(app.textFields["feed-address"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testATimelineWithSourcesDoesntShowIt() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["settings-button"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["first-run-title"].exists)
    }
}
