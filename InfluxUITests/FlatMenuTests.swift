import XCTest

final class FlatMenuTests: XCTestCase {
    @MainActor
    private func open(size: String = "UICTContentSizeCategoryL") throws -> XCUIApplication {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("Phone strip") }
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSelectedView", "all",
                               "-InfluxSampleAhead", "60", "-UIPreferredContentSizeCategoryName", size]
        app.launch()
        XCTAssertTrue(app.collectionViews["timeline"].staticTexts.firstMatch.waitForExistence(timeout: 15))
        app.buttons["views-menu"].tap()
        XCTAssertTrue(app.buttons["settings-button"].waitForExistence(timeout: 5))
        return app
    }

    @MainActor
    func testOutsideTapDoesNotOpenFind() throws {
        let app = try open()
        let settings = app.buttons["settings-button"]
        let find = app.buttons["find-button"]
        XCTAssertTrue(app.buttons["view-all"].isSelected)
        XCTAssertTrue((app.buttons["view-all"].value as? String)?.contains("unread") == true)
        XCTAssertFalse((app.buttons["menu-service-bluesky"].value as? String)?.contains("unread") == true)
        XCTAssertFalse(find.isHittable)
        let bar = app.coordinate(withNormalizedOffset: .zero)
        bar.withOffset(CGVector(dx: app.frame.width - 30, dy: settings.frame.minY - 36)).tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.textFields["find-field"].exists)
        XCTAssertTrue(find.isHittable)
    }

    @MainActor
    func testOneAccountChooser() throws {
        let app = try open()
        app.buttons["add-account"].tap()
        XCTAssertTrue(app.buttons["add-bluesky"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["add-mastodon"].exists)
        XCTAssertTrue(app.buttons["add-sammy"].exists)
        XCTAssertFalse(app.buttons["settings-button"].exists)
        app.buttons["add-bluesky"].tap()
        XCTAssertTrue(app.textFields["bluesky-handle"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testLargestTextScrollsToSources() throws {
        let app = try open(size: "UICTContentSizeCategoryAccessibilityXXXL")
        let sources = app.buttons["all-sources"]
        let panel = app.scrollViews["flat-menu"]
        XCTAssertFalse(sources.isHittable)
        for _ in 0..<6 where !sources.isHittable { panel.swipeUp() }
        XCTAssertTrue(sources.isHittable)
        sources.tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
    }
}
