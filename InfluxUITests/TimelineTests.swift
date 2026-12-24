// The timeline over the sample feed. These run on a simulator or a device
// from the InfluxUITests-iOS scheme; the perf test only means anything on a
// device.
import XCTest

final class TimelineTests: XCTestCase {
    @MainActor
    private func launch(diagnostics: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxShowScrollDiagnostics", diagnostics ? "YES" : "NO"]
        app.launch()
        return app
    }

    /// The pill counts the unread rows below the screen, newer rows
    /// arriving while the reader is up the timeline among them, and takes
    /// the reader down to them. Opening at the newest rows doesn't mark
    /// them read, so the last of those may count too.
    @MainActor
    func testTheUnreadPillCountsNewerRowsAndJumpsToTheNewest() throws {
        let app = launch(diagnostics: true)
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))
        timeline.swipeDown(velocity: .fast)

        // The count settles once scrolling pauses; it may be 0 (no pill).
        let pill = app.buttons["unread-pill"]
        Thread.sleep(forTimeInterval: 2)
        let before = pill.exists ? Self.unreadCount(in: pill.label) : 0

        app.buttons["add-newer"].tap()
        expectation(for: NSPredicate(format: "label == %@", "\(before + 20) unread"), evaluatedWith: pill)
        waitForExpectations(timeout: 5)

        pill.tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: pill)
        waitForExpectations(timeout: 5)
    }

    /// Scrolling back up from where the reader had got to brings up the
    /// scroll-back button beside the unread pill, and it takes them back.
    /// At the accessibility text sizes it goes above the pill. Each run
    /// keeps a screenshot of the two.
    @MainActor
    func testTheScrollBackButtonReturnsToWhereTheReaderHadScrolledTo() throws {
        for size in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryAccessibilityXL"] {
            let app = XCUIApplication()
            app.launchArguments = ["-InfluxSeedTimeline", "YES", "-UIPreferredContentSizeCategoryName", size]
            app.launch()
            let timeline = app.collectionViews["timeline"]
            XCTAssertTrue(timeline.waitForExistence(timeout: 15))
            let button = app.buttons["scroll-back"]
            XCTAssertFalse(button.exists)

            timeline.swipeDown(velocity: .fast)
            timeline.swipeDown(velocity: .fast)
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            XCTAssertTrue(button.label.hasPrefix("Back to where you scrolled to"))
            let pill = app.buttons["unread-pill"]
            XCTAssertTrue(pill.waitForExistence(timeout: 5))
            // Apart, and both whole on the screen: side by side, or at the
            // accessibility sizes the button above the pill.
            let screen = app.windows.firstMatch.frame
            XCTAssertFalse(button.frame.intersects(pill.frame))
            XCTAssertTrue(screen.contains(button.frame))
            XCTAssertTrue(screen.contains(pill.frame))
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "scroll-back \(size)"
            screenshot.lifetime = .keepAlways
            add(screenshot)

            button.tap()
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: button)
            waitForExpectations(timeout: 5)
            app.terminate()
        }
    }

    /// While "Syncing in Progress" covers the timeline it can't be scrolled
    /// from a place another device may have moved on from; once it lifts,
    /// here after its limit as with a slow iCloud, it can (influx-dev #106).
    @MainActor
    func testTheSyncingScreenHoldsTheTimelineUntilItLifts() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSyncingScreenFor", "25"]
        // Long enough for XCUITest's own queries and swipes, which take
        // around 12 s on a simulator, to finish well inside it.
        app.launch()
        let screen = app.descendants(matching: .any)["syncing-screen"]
        XCTAssertTrue(screen.waitForExistence(timeout: 5))
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let top = timeline.staticTexts.element(boundBy: 0)
        XCTAssertTrue(top.waitForExistence(timeout: 5))
        let before = top.label

        screen.swipeDown(velocity: .fast)
        screen.swipeDown(velocity: .fast)
        XCTAssertTrue(screen.exists, "the screen lifted before the swipes were tried")
        XCTAssertEqual(timeline.staticTexts.element(boundBy: 0).label, before)

        // The stand-in lifts as a slow iCloud would, and that lift is quiet
        // (no note, influx-dev #113), so wait for the screen itself to go.
        XCTAssertTrue(screen.waitForNonExistence(timeout: 30), "the screen never lifted")
        XCTAssertFalse(app.descendants(matching: .any)["syncing-note"].exists, "a slow lift showed a note")
        timeline.swipeDown(velocity: .fast)
        timeline.swipeDown(velocity: .fast)
        XCTAssertNotEqual(timeline.staticTexts.element(boundBy: 0).label, before)
    }

    /// The count in the unread pill's "N unread".
    private static func unreadCount(in label: String) -> Int {
        Int(label.split(separator: " ").first ?? "") ?? 0
    }

    /// A reply's "Replying to" chip opens its thread, and a post there can
    /// be liked and unliked (the sample timeline acts through a stand-in).
    @MainActor
    func testReplyChipOpensTheThread() throws {
        let app = launch()
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))
        // Rows are read as text, so they're static texts, not cells.
        let reply = timeline.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Replying to")).firstMatch
        for _ in 0..<8 where !(reply.exists && reply.isHittable) {
            timeline.swipeDown()
        }
        XCTAssertTrue(reply.isHittable)
        // The tap goes near the row's top, so bring its top well onto the
        // screen first: a tall row can be hittable with its top above it.
        let top = timeline.frame.minY + 200
        if abs(reply.frame.minY - top) > 100 {
            let start = timeline.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: timeline.frame.width / 2, dy: 450))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: top - reply.frame.minY)),
                        withVelocity: .slow, thenHoldForDuration: 0.5)
        }
        XCTAssertGreaterThan(reply.frame.minY, timeline.frame.minY)
        // The chip is the line under the author.
        reply.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 60, dy: 44)).tap()

        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5))
        // The sample thread has posts missing at both edges, each noted with
        // a way to the whole thread, a quote and an unavailable quote.
        let thread = app.descendants(matching: .any)
        XCTAssertTrue(thread["thread-missing-ancestors"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Some earlier posts were deleted by their authors."].exists)
        XCTAssertTrue(thread["thread-whole-ancestors"].exists)
        let quote = thread["thread-quote"].firstMatch
        let navigationBottom = app.navigationBars["Thread"].frame.maxY
        for _ in 0..<3 where !quote.exists || quote.frame.minY < navigationBottom {
            app.scrollViews.firstMatch.swipeDown()
        }
        XCTAssertGreaterThanOrEqual(quote.frame.minY, navigationBottom)
        XCTAssertTrue(quote.isHittable)
        quote.tap()
        let quotePage = app.navigationBars["Quoted post"]
        XCTAssertTrue(quotePage.waitForExistence(timeout: 5))
        quotePage.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(quotePage.waitForNonExistence(timeout: 5))
        // The app draws the back button, so both of the system's swipes are
        // checked too: from the edge, and across the page.
        for start in [0.002, 0.3] {
            XCTAssertTrue(quote.waitForExistence(timeout: 5))
            quote.tap()
            XCTAssertTrue(quotePage.waitForExistence(timeout: 5))
            swipeRight(app, from: start)
            XCTAssertTrue(quotePage.waitForNonExistence(timeout: 5), "a swipe from \(start) didn't go back")
        }
        // Nothing lies below the first page: a swipe there leaves it be.
        swipeRight(app, from: 0.002)
        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5))
        // The post that opens its own thread takes on the card's identifier
        // too, so the card is the one that reads as the card.
        let unavailable = thread.matching(NSPredicate(format: "identifier == %@ AND label == %@", "thread-quote-unavailable",
                                                      "Quoted post unavailable, example.net")).firstMatch
        for _ in 0..<4 where !unavailable.exists { app.swipeUp() }
        XCTAssertTrue(unavailable.exists)
        for _ in 0..<4 where !thread["thread-missing-replies"].exists { app.swipeUp() }
        XCTAssertTrue(thread["thread-missing-replies"].exists)
        XCTAssertTrue(app.staticTexts["The thread goes on past what was collected."].exists)
        let like = app.buttons["Like"].firstMatch
        XCTAssertTrue(like.waitForExistence(timeout: 5))
        like.tap()
        XCTAssertTrue(app.buttons["Unlike"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["thread-done"].tap()
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
    }

    /// Quicker than `.fast`, which the system's own swipe sometimes lets
    /// spring back.
    @MainActor
    private func swipeRight(_ app: XCUIApplication, from x: Double) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.6))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.6)),
                    withVelocity: XCUIGestureVelocity(2000), thenHoldForDuration: 0)
    }

    /// Pulling up past the newest row refreshes. On the sample timeline a
    /// refresh adds 20 newer rows, which the hitch counter's row count shows.
    @MainActor
    func testPullingUpPastTheNewestRowRefreshes() throws {
        let app = launch(diagnostics: true)
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))
        // The HUD takes taps, so it may show as a button rather than static text.
        let hud = app.descendants(matching: .any)["hitch-hud"]
        XCTAssertTrue(hud.waitForExistence(timeout: 10))
        // The timeline opens on a window of rows, then fills in the rest;
        // wait for the count to settle. Boosts merge into their posts' rows,
        // so the sample makes fewer rows than its 2,000 items.
        var rows = 0
        for _ in 0..<30 {
            let now = Self.rowCount(in: hud.label)
            if now > 0, now == rows { break }
            rows = now
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertGreaterThan(rows, 100)

        let from = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let to = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)

        expectation(for: NSPredicate(format: "label CONTAINS %@", " \(rows + 20) rows"), evaluatedWith: hud)
        waitForExpectations(timeout: 10)
    }

    /// Find in Timeline: typing lists the matching rows, choosing one goes
    /// there with a way back, and Back returns.
    @MainActor
    func testFindInTimelineGoesToAResultAndBack() throws {
        let app = launch()
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))
        app.buttons["find-button"].tap()
        let field = app.textFields["find-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("hairlines serifs")

        let results = app.buttons.matching(identifier: "find-result")
        XCTAssertTrue(results.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["find-count"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["find-count"].label.hasSuffix("matches") || app.staticTexts["find-count"].label == "1 match")
        // The Search key puts the keyboard away and leaves the matches,
        // and the field, where they were.
        XCTAssertTrue(Self.waitForKeyboardFocus(field, toBe: true))
        field.typeText("\n")
        XCTAssertTrue(Self.waitForKeyboardFocus(field, toBe: false))
        XCTAssertTrue(field.exists)
        XCTAssertTrue(results.firstMatch.exists)
        // So does scrolling the matches.
        field.tap()
        XCTAssertTrue(Self.waitForKeyboardFocus(field, toBe: true))
        app.scrollViews["find-results"].swipeDown()
        XCTAssertTrue(Self.waitForKeyboardFocus(field, toBe: false))
        XCTAssertTrue(field.exists)
        XCTAssertTrue(results.firstMatch.exists)
        // The list opens at the newest match, at the bottom, like the
        // timeline; older ones are laid out above the screen.
        let onScreen = (0..<results.count).reversed().map { results.element(boundBy: $0) }.first { $0.isHittable }
        let result = try XCTUnwrap(onScreen)
        result.tap()

        XCTAssertFalse(field.exists)
        let back = app.buttons["find-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        // Find covers the way back while it is open, and gives it back.
        app.buttons["find-button"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(back.exists)
        app.buttons["find-cancel"].tap()
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: back)
        waitForExpectations(timeout: 5)

        // A word nothing has says so; Cancel brings the timeline back.
        app.buttons["find-button"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("zyzzyva")
        XCTAssertTrue(app.descendants(matching: .any)["find-no-results"].waitForExistence(timeout: 5))
        app.buttons["find-cancel"].tap()
        XCTAssertTrue(app.buttons["find-button"].waitForExistence(timeout: 5))

        // With nothing typed, a tap on the timeline behind closes Find.
        app.buttons["find-button"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        XCTAssertTrue(app.buttons["find-button"].waitForExistence(timeout: 5))
        XCTAssertFalse(field.exists)
    }

    /// Waits up to five seconds for a text field to have the keyboard, or
    /// to have lost it, and says whether it did. A field has the keyboard
    /// whether or not the simulator shows one on screen.
    @MainActor
    private static func waitForKeyboardFocus(_ element: XCUIElement, toBe wanted: Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        func hasFocus() -> Bool { (element.value(forKey: "hasKeyboardFocus") as? Bool) ?? false }
        while hasFocus() != wanted, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        return hasFocus() == wanted
    }

    /// The row count in the hitch counter's "… · N rows · …" line.
    private static func rowCount(in label: String) -> Int {
        guard let range = label.range(of: #"\d+ rows"#, options: .regularExpression) else { return 0 }
        return Int(label[range].split(separator: " ")[0]) ?? 0
    }

    /// Apple's scroll hitch metric. Run on the iPhone 15 Pro Max and read
    /// "Hitch Time Ratio" in the test report; the bar is under 5 ms/s.
    @MainActor
    func testFlingThroughTimeline() throws {
        let app = launch()
        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))

        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStop]
        // The timeline opens at the newest row (the bottom), so flinging
        // down travels back through older rows.
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            timeline.swipeDown(velocity: .fast)
            stopMeasuring()
            timeline.swipeUp(velocity: .fast)
        }
    }
}
