import XCTest

final class FlatMenuTests: XCTestCase {
    @MainActor
    private func open(size: String = "UICTContentSizeCategoryL", addNewer: Bool = false) throws -> XCUIApplication {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("Phone strip") }
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSelectedView", "all",
                               "-InfluxSampleAhead", "60", "-UIPreferredContentSizeCategoryName", size]
        if addNewer { app.launchArguments += ["-InfluxShowScrollDiagnostics", "YES"] }
        app.launch()
        XCTAssertTrue(app.collectionViews["timeline"].staticTexts.firstMatch.waitForExistence(timeout: 15))
        if addNewer {
            // A swipe can save a new marker. Append 20 to the 60 unread
            // rows instead so the pill has a destination at any text size.
            app.buttons["add-newer"].tap()
            XCTAssertTrue(app.buttons["unread-pill"].wait(for: \.label, toEqual: "80 unread", timeout: 5))
        }
        let button = app.buttons["views-menu"]
        let trigger = button.frame
        button.tap()
        XCTAssertTrue(app.buttons["settings-button"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.scrollViews["flat-menu"].frame.minY, trigger.maxY + 8, accuracy: 3)
        return app
    }

    @MainActor
    func testOutsideTapDoesNotOpenFind() throws {
        let app = try open(addNewer: true)
        let settings = app.buttons["settings-button"]
        let find = app.buttons["find-button"]
        XCTAssertTrue(app.buttons["view-all"].isSelected)
        XCTAssertEqual(app.buttons["view-all"].value as? String, "80 unread")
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
        XCTAssertTrue(app.textFields["source-search"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testHoldAPostThenOpenDetails() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSelectedView", "all"]
        app.launch()
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.staticTexts.firstMatch.waitForExistence(timeout: 15))
        timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
        let details = app.buttons["item-details"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["item-copyText"].exists)
        XCTAssertFalse(app.buttons["thread-done"].exists)
        details.tap()
        XCTAssertTrue(app.buttons["row-details-done"].waitForExistence(timeout: 5))
        XCTAssertFalse(details.exists)
    }

    @MainActor
    func testFeedIconAndRemoveCancellation() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSelectedView", "all"]
        app.launchWithSidebarOnPad()
        app.openSettingsIndex()
        app.buttons["settings-feeds"].tap()
        let actions = app.buttons["feed-actions"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        let name = actions.label
        let trigger = actions.frame
        actions.tap()
        let remove = app.buttons["remove-feed"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        let panel = app.scrollViews["flat-menu"].firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(panel.frame.maxX, trigger.minX - 12)
        XCTAssertLessThanOrEqual(panel.frame.minX, trigger.maxX)
        XCTAssertEqual(panel.frame.minY, trigger.maxY + 8, accuracy: 3)
        remove.tap()
        XCTAssertTrue(app.buttons["remove-feed-confirm"].waitForExistence(timeout: 5))
        app.buttons["confirmation-cancel"].tap()
        XCTAssertTrue(actions.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(actions.label, name)
        actions.tap()
        app.buttons["edit-feed"].firstMatch.tap()
        let choose = app.buttons["Choose Icon"].firstMatch
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        choose.tap()
        let book = app.buttons["icon-book.fill"]
        XCTAssertTrue(book.waitForExistence(timeout: 5))
        let icons = app.scrollViews["flat-menu"].firstMatch
        let last = app.buttons["icon-desktopcomputer"]
        if app.frame.height >= 800 {
            XCTAssertTrue(last.isHittable)
            XCTAssertLessThanOrEqual(last.frame.maxY, icons.frame.maxY + 1)
        }
        book.tap()
        XCTAssertEqual(choose.value as? String, "Book")
    }

    @MainActor
    func testDeskAddAndLongPressUseThePanel() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Desk sidebar") }
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSelectedView", "all"]
        app.launchWithSidebarOnPad()
        let add = app.buttons["add-menu"]
        let all = app.buttons["view-all"]
        let outside = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: all.frame.midX, dy: all.frame.midY))
        add.tap()
        XCTAssertTrue(app.buttons["new-view"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["add-account"].isHittable)
        XCTAssertTrue(app.buttons["add-rss-feed"].isHittable)
        outside.tap()
        XCTAssertTrue(app.buttons["new-view"].waitForNonExistence(timeout: 5))
        all.press(forDuration: 1)
        XCTAssertTrue(app.buttons["edit-view"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["delete-view"].exists)
        app.buttons["edit-view"].tap()
        XCTAssertTrue(app.buttons["add-filter"].waitForExistence(timeout: 5))
    }
}
