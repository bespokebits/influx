// Saved views and their filters over the sample feed. Sample runs use an
// in-memory store, so every launch starts with no views and no filters.
import XCTest

final class ViewsTests: XCTestCase {
    @MainActor
    private func launch(ahead: Int = 0) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSelectedView", "all", "-InfluxSampleAhead", String(ahead)]
        app.launchWithSidebarOnPad()
        return app
    }

    /// The top row on screen, read from its accessibility label. Rows are
    /// static text to accessibility, not cells.
    @MainActor
    private func topRow(_ timeline: XCUIElement) -> XCUIElement {
        timeline.staticTexts.element(boundBy: 0)
    }

    @MainActor
    private func addView(named name: String, source: String, in app: XCUIApplication) {
        openNewView(in: app)
        let field = app.textFields["new-view-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // Select the source before the keyboard can move or cover the row.
        // SwiftUI can expose the switch inside a full-width labelled switch.
        let toggle = app.switches["source-\(source)"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let control = toggle.switches.firstMatch
        if control.exists {
            control.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: -22, dy: 0)).tap()
        }
        expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: toggle)
        waitForExpectations(timeout: 5)
        field.tap()
        field.typeText(name)
        let confirm = app.buttons["new-view-confirm"]
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: confirm)
        waitForExpectations(timeout: 5)
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
    }

    /// New View is in the iPad sidebar's Add menu and the iPhone view menu.
    @MainActor
    private func openNewView(in app: XCUIApplication) {
        let menu = app.buttons[UIDevice.current.userInterfaceIdiom == .pad ? "add-menu" : "views-menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.tap()
        let new = app.buttons["New View"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 5))
        new.tap()
    }

    @MainActor
    func testSourceVisitsStartAtNewestWithoutAnUnreadPill() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("Uses the phone view menu") }
        let app = launch(ahead: 60)
        let timeline = app.collectionViews["timeline"]
        let menu = app.buttons["views-menu"]
        let pill = app.buttons["unread-pill"]
        let back = app.buttons["scroll-back"]
        XCTAssertTrue(topRow(timeline).waitForExistence(timeout: 15))
        timeline.swipeDown(velocity: .fast)
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        func picture(_ name: String) {
            let image = XCTAttachment(screenshot: app.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        picture("iphone-view")
        menu.tap()
        let source = app.buttons["Bluesky"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        picture("iphone-sources")
        source.tap()
        expectation(for: NSPredicate(format: "value == 'Bluesky'"), evaluatedWith: menu)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(topRow(timeline).waitForExistence(timeout: 5))
        XCTAssertFalse(pill.exists)
        let newestScreen = topRow(timeline).label
        picture("iphone-source")
        timeline.swipeDown(velocity: .fast)
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertNotEqual(topRow(timeline).label, newestScreen)
        XCTAssertFalse(pill.exists)
        menu.tap()
        source.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 5))
        expectation(for: NSPredicate(format: "label == %@", newestScreen), evaluatedWith: topRow(timeline))
        waitForExpectations(timeout: 5)
        XCTAssertFalse(pill.exists)

        menu.tap()
        app.buttons["All"].firstMatch.tap()
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
    }

    /// Leaving a view and coming back opens it where the reader left it,
    /// and each view keeps its own place.
    @MainActor
    func testSwitchingViewsKeepsEachPlace() throws {
        let app = launch()
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))
        // Up the timeline, away from the newest rows it opens on.
        timeline.swipeDown(velocity: .fast)
        timeline.swipeDown(velocity: .fast)
        // The marker saves once scrolling has paused.
        sleep(2)
        // The timeline reopens on the first row after its marker, the row
        // above the top of the viewport, so it comes back to the row at the
        // top edge. A row half under the bar there may or may not be first
        // to accessibility, so either of the first two counts as the place.
        let placeInAll = [topRow(timeline).label, timeline.staticTexts.element(boundBy: 1).label]

        addView(named: "Daring Fireball", source: "seed:daringfireball.net", in: app)
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let switched = NSPredicate(format: pad ? "label == 'Daring Fireball'" : "value CONTAINS 'Daring Fireball'")
        expectation(for: switched, evaluatedWith: pad ? app.staticTexts["timeline-title"] : app.buttons["views-menu"])
        waitForExpectations(timeout: 5)
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertTrue(topRow(timeline).waitForExistence(timeout: 5))
        XCTAssertFalse(placeInAll.contains(topRow(timeline).label), "the new view shows only its own source")

        if pad {
            app.buttons["view-all"].tap()
        } else {
            app.buttons["views-menu"].tap()
            // The menu's own label can read "All" too; tap the item in it.
            app.buttons.matching(NSPredicate(format: "label == 'All' AND identifier != 'views-menu'")).firstMatch.tap()
        }
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let back = NSPredicate(format: "label IN %@", placeInAll)
        expectation(for: back, evaluatedWith: topRow(timeline))
        waitForExpectations(timeout: 5)
    }

    /// Select All turns on every source, then reads Select None, which
    /// turns them all off again.
    @MainActor
    func testSelectAllSources() throws {
        let app = launch()
        openNewView(in: app)
        let field = app.textFields["new-view-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Everything\n")

        let toggle = app.switches["source-seed:daringfireball.net"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let selectAll = app.buttons["select-all-sources"]
        XCTAssertEqual(selectAll.label, "Select All")
        selectAll.tap()
        let confirm = app.buttons["new-view-confirm"]
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: confirm)
        waitForExpectations(timeout: 5)
        let switches = app.switches.matching(NSPredicate(format: "identifier BEGINSWITH 'source-'"))
        XCTAssertGreaterThan(switches.count, 1)
        for index in 0..<switches.count {
            XCTAssertEqual(switches.element(boundBy: index).value as? String, "1")
        }

        XCTAssertEqual(selectAll.label, "Select None")
        selectAll.tap()
        expectation(for: NSPredicate(format: "isEnabled == false"), evaluatedWith: confirm)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(selectAll.label, "Select All")
    }

    @MainActor
    private func editView(_ name: String, in app: XCUIApplication) {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let title = pad ? app.staticTexts["timeline-title"] : app.buttons["views-menu"]
        let selected = NSPredicate(format: pad ? "label == %@" : "value == %@", name)
        expectation(for: selected, evaluatedWith: title)
        waitForExpectations(timeout: 15)
        if pad {
            let row = app.buttons[name == "All" ? "view-all" : "view-\(name)"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.press(forDuration: 1)
        } else {
            title.tap()
        }
        let edit = app.buttons[pad ? "Edit View…" : "Edit \(name)…"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
    }

    @MainActor
    func testSourceSelectionDoesNotBurySavedViewFilters() {
        let app = launch()
        addView(named: "Morning", source: "seed:daringfireball.net", in: app)
        editView("Morning", in: app)
        let choose = app.buttons["choose-view-sources"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["add-filter"].firstMatch.isHittable)
        XCTAssertFalse(app.buttons["select-all-sources"].exists)
        choose.tap()
        XCTAssertTrue(app.buttons["select-all-sources"].waitForExistence(timeout: 5))
        app.buttons["sources-done"].tap()
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
    }

    @MainActor
    func testHoldFilterBetweenLabelAndSwitch() {
        let app = launch()
        editView("All", in: app)
        app.buttons["add-filter"].firstMatch.tap()
        let pattern = app.textFields["filter-pattern"]
        XCTAssertTrue(pattern.waitForExistence(timeout: 5))
        pattern.tap()
        pattern.typeText("spoilers")
        app.buttons["add-filter-confirm"].tap()
        let row = app.switches["filter-spoilers"].firstMatch
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let enabled = row.value as? String
        let hold = row.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        let outside = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: row.frame.midX, dy: row.frame.midY))
        let delete = app.buttons["delete-filter"].firstMatch
        hold.press(forDuration: 1)
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        outside.tap()
        XCTAssertTrue(delete.waitForNonExistence(timeout: 3))
        XCTAssertEqual(row.value as? String, enabled)
        hold.press(forDuration: 1)
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }

    /// An invalid regular expression can't be saved, and says why.
    @MainActor
    func testInvalidRegexSaysSo() throws {
        let app = launch()
        editView("All", in: app)
        app.buttons["add-filter"].firstMatch.tap()

        let pattern = app.textFields["filter-pattern"]
        XCTAssertTrue(pattern.waitForExistence(timeout: 5))
        app.buttons["filter-match"].firstMatch.tap()
        app.buttons["Regular Expression"].firstMatch.tap()
        pattern.tap()
        pattern.typeText("(unclosed")
        XCTAssertTrue(app.staticTexts["filter-error"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["add-filter-confirm"].isEnabled)
    }
}
