// Settings over the sample feed. Sample runs never fetch, so these
// stay off the network.
import XCTest

final class SettingsTests: XCTestCase {
    /// An address that can't be a feed gets a quiet inline message, and the
    /// sheet stays open to fix it.
    @MainActor
    func testBadAddressSaysSoInline() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES"]
        app.launch()

        let sources = app.buttons["settings-button"]
        XCTAssertTrue(sources.waitForExistence(timeout: 15))
        sources.tap()
        app.buttons["add-feed"].tap()

        let address = app.textFields["feed-address"]
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        address.tap()
        address.typeText("not a feed")
        app.buttons["add-feed-confirm"].tap()

        let error = app.staticTexts["add-feed-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "That doesn't look like a web address.")
    }
}
