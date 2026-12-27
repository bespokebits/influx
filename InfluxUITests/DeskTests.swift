// The Desk on iPad (ADR 0059), over the sample feed. These run from the
// InfluxUITests-iOS scheme on an iPad simulator and skip on an iPhone,
// whose layout the other UI tests cover.
import XCTest

extension XCUIApplication {
    /// Leave the sidebar beside the timeline so switching views doesn't
    /// change the column width between saving a place and checking it.
    @MainActor
    func launchWithSidebarOnPad() {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad { XCUIDevice.shared.orientation = .landscapeLeft }
        launch()
        guard pad else { return }
        let show = buttons["show-sidebar"]
        XCTAssertTrue(show.waitForExistence(timeout: 15))
        show.tap()
        XCTAssertTrue(buttons["view-all"].waitForExistence(timeout: 5))
    }
}

final class DeskTests: XCTestCase {
    @MainActor
    private func launch() throws -> XCUIApplication {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("The Desk is for iPad and Mac") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSampleAhead", "60", "-InfluxShowScrollDiagnostics", "NO",
                               // Not the one feed an earlier test left selected.
                               "-InfluxSelectedView", "all",
                               // Not where an earlier test left the divider.
                               "-InfluxReadingPaneWidth", "0", "-InfluxReadingOverlayWidth", "0"]
        app.launch()
        XCTAssertTrue(app.collectionViews["timeline"].waitForExistence(timeout: 15))
        return app
    }

    @MainActor
    private func snap(_ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        // Also kept in the runner's temporary folder, for a look without
        // the result bundle.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("desk-screens", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(name).png")
        try? screenshot.pngRepresentation.write(to: file)
        print("desk screen: \(file.path)")
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The full-width feed has a centred column of posts. Only selection
    /// adds the pane. Rotation keeps the article and closing fills the window.
    @MainActor
    func testAnArticleOpensInThePane() throws {
        let app = try launch()
        let all = app.descendants(matching: .any)
        let timeline = app.collectionViews["timeline"]
        let row = timeline.staticTexts.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertFalse(all["reading-pane"].exists)
        XCTAssertEqual(timeline.frame.width, app.frame.width, accuracy: 2)
        XCTAssertEqual(row.frame.midX, timeline.frame.midX, accuracy: 1)
        XCTAssertEqual(row.frame.width, 600, accuracy: 1)
        XCTAssertLessThan(app.buttons["show-sidebar"].frame.maxX, row.frame.minX)
        XCTAssertGreaterThan(app.buttons["find-button"].frame.minX, row.frame.maxX)
        XCTAssertFalse(app.buttons["thread-done"].exists, "nothing is open at launch")
        XCTAssertFalse(app.buttons["settings-button"].exists && app.buttons["settings-button"].frame.minX > app.frame.midX,
                       "the iPhone's buttons don't show in the Desk")
        snap("ipad-desk-landscape")

        try openArticle(in: app)
        XCTAssertEqual(timeline.frame.width, 600, accuracy: 1)
        XCTAssertEqual(row.frame.width, 600, accuracy: 1)
        snap("ipad-desk-open-landscape")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5), "the pane stays beside the timeline in portrait")
        snap("ipad-desk-open-portrait")

        app.buttons["thread-done"].tap()
        XCTAssertTrue(app.buttons["thread-done"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(all["reading-pane"].exists)
        XCTAssertEqual(timeline.frame.width, app.frame.width, accuracy: 2)
        XCTAssertEqual(row.frame.midX, timeline.frame.midX, accuracy: 1)
        snap("ipad-desk-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    /// The divider drags both ways, the posts take the column it leaves,
    /// and the next page opens as wide as the last one was left.
    @MainActor
    func testTheDividerResizesBothColumns() throws {
        let app = try launch()
        let timeline = app.collectionViews["timeline"]
        let row = timeline.staticTexts.firstMatch
        let divider = app.descendants(matching: .any)["desk-divider"].firstMatch
        XCTAssertFalse(divider.exists)
        try openArticle(in: app)
        XCTAssertTrue(divider.waitForExistence(timeout: 5))
        XCTAssertEqual(timeline.frame.width, 600, accuracy: 1)

        func drag(_ dx: CGFloat) {
            let from = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: dx, dy: 0)),
                       withVelocity: .slow, thenHoldForDuration: 0.2)
            Thread.sleep(forTimeInterval: 1)
        }
        // Two points or so go to telling a drag from a tap.
        drag(-120)
        XCTAssertEqual(timeline.frame.width, 480, accuracy: 6)
        XCTAssertEqual(row.frame.width, timeline.frame.width, accuracy: 1)
        snap("ipad-desk-divider-left")
        drag(200)
        XCTAssertEqual(timeline.frame.width, 680, accuracy: 12)
        XCTAssertEqual(row.frame.width, timeline.frame.width, accuracy: 1)
        snap("ipad-desk-divider-right")
        drag(-600)
        XCTAssertEqual(timeline.frame.width, 440, accuracy: 1)

        // Closing keeps the posts' width; opening again keeps the pane's.
        app.buttons["thread-done"].tap()
        XCTAssertTrue(app.buttons["thread-done"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(timeline.frame.width, app.frame.width, accuracy: 2)
        XCTAssertEqual(row.frame.width, 440, accuracy: 1)
        try openArticle(in: app)
        XCTAssertEqual(timeline.frame.width, 440, accuracy: 1)
    }

    /// Taps the first article row on screen, by its title line, and waits
    /// for it in the pane. The sample's articles are from its two feeds.
    @MainActor
    private func openArticle(in app: XCUIApplication) throws {
        let timeline = app.collectionViews["timeline"]
        // Rows are read as text, so they're static texts, not cells.
        let article = timeline.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@",
                                                                "Daring Fireball", "The Verge")).firstMatch
        for _ in 0..<8 where !(article.exists && article.isHittable) { timeline.swipeDown() }
        XCTAssertTrue(article.isHittable, "no article on screen")
        article.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: article.frame.width * 0.6, dy: 44)).tap()
        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5), "the article did not open in the pane")
    }

    /// The sidebar's Settings opens Settings, as the iPhone's gear does.
    @MainActor
    func testTheSidebarOpensSettings() throws {
        let app = try launch()
        app.buttons["show-sidebar"].tap()
        let settings = app.buttons["settings-button"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.staticTexts["settings-title"].firstMatch.waitForExistence(timeout: 5))
        let feeds = app.buttons["settings-feeds"].firstMatch
        XCTAssertTrue(feeds.waitForExistence(timeout: 5))
        feeds.tap()
        XCTAssertTrue(app.textFields["feed-search"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Done"].firstMatch.tap()
    }

    @MainActor
    func testReselectingSourceClosesFindAndShowsNewest() throws {
        let app = try launch()
        app.buttons["show-sidebar"].tap()
        let rss = app.buttons["sidebar-service-rss"].firstMatch
        XCTAssertTrue(rss.waitForExistence(timeout: 5))
        rss.tap()
        expectation(for: NSPredicate(format: "label == 'RSS'"), evaluatedWith: app.staticTexts["timeline-title"])
        waitForExpectations(timeout: 5)
        let timeline = app.collectionViews["timeline"]
        // Accessibility order can include rows outside the viewport. Read
        // the bottom visible article and its frame from the same snapshot.
        func bottomArticle() throws -> String? {
            let screen = try timeline.snapshot()
            var pending = screen.children
            var bottom: (y: CGFloat, label: String)?
            while let row = pending.popLast() {
                pending.append(contentsOf: row.children)
                guard row.elementType == .staticText, !row.label.isEmpty,
                      screen.frame.contains(CGPoint(x: row.frame.midX, y: row.frame.midY)) else { continue }
                if row.frame.midY > (bottom?.y ?? -.infinity) { bottom = (row.frame.midY, row.label) }
            }
            return bottom?.label
        }
        func waitForArticle(_ matches: (String) -> Bool) throws -> String {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                if let label = try bottomArticle(), matches(label) { return label }
                Thread.sleep(forTimeInterval: 0.1)
            } while Date() < deadline
            return try XCTUnwrap(bottomArticle())
        }
        XCTAssertTrue(timeline.staticTexts.firstMatch.waitForExistence(timeout: 5))
        let newest = try waitForArticle { _ in true }
        timeline.swipeDown(velocity: .fast)
        let back = app.buttons["scroll-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertNotEqual(try waitForArticle { $0 != newest }, newest)

        app.buttons["find-button"].tap()
        let field = app.textFields["find-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("hairlines")
        let result = app.buttons.matching(identifier: "find-result").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        rss.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertFalse(result.exists)
        XCTAssertTrue(back.waitForNonExistence(timeout: 5))
        XCTAssertTrue(timeline.staticTexts.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(try waitForArticle { $0 == newest }, newest)
        XCTAssertTrue(timeline.isHittable)
    }

    /// A service in the sidebar shows its own timeline, and one of its
    /// feeds shows only that feed; neither opens Settings.
    @MainActor
    func testASourceShowsItsOwnTimeline() throws {
        let app = try launch()
        app.buttons["show-sidebar"].tap()
        let title = app.staticTexts["timeline-title"]
        let rss = app.buttons["sidebar-service-rss"].firstMatch
        XCTAssertTrue(rss.waitForExistence(timeout: 5))
        let all = app.buttons["view-all"].firstMatch
        expectation(for: NSPredicate(format: "value == '60 unread'"), evaluatedWith: all)
        waitForExpectations(timeout: 5)
        XCTAssertFalse(app.staticTexts["ahead-line"].exists)
        XCTAssertFalse((rss.value as? String ?? "").contains(where: { $0.isNumber }))
        rss.tap()
        expectation(for: NSPredicate(format: "label == 'RSS'"), evaluatedWith: title)
        waitForExpectations(timeout: 5)
        XCTAssertFalse(app.staticTexts["settings-title"].exists)

        // The row reads as one element, so its chevron, at the trailing
        // edge, is tapped by place.
        rss.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
        let feed = app.buttons["sidebar-feed-Daring Fireball"].firstMatch
        XCTAssertTrue(feed.waitForExistence(timeout: 5))
        XCTAssertFalse((feed.value as? String ?? "").contains(where: { $0.isNumber }))
        feed.tap()
        expectation(for: NSPredicate(format: "label == 'Daring Fireball'"), evaluatedWith: title)
        waitForExpectations(timeout: 5)
        let timeline = app.collectionViews["timeline"]
        let other = timeline.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'The Verge'")).firstMatch
        XCTAssertFalse(other.exists, "only the feed's own rows show")
        XCTAssertTrue(timeline.staticTexts.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["ahead-line"].exists)
        snap("ipad-desk-one-feed")
        timeline.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["scroll-back"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["unread-pill"].exists)

        all.tap()
        expectation(for: NSPredicate(format: "label == 'All'"), evaluatedWith: title)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(app.buttons["unread-pill"].waitForExistence(timeout: 5))
        XCTAssertEqual(all.value as? String, "60 unread")
        XCTAssertEqual(app.buttons["unread-pill"].label, all.value as? String)
        XCTAssertFalse(app.staticTexts["ahead-line"].exists)
        snap("ipad-desk-view")
    }
}
