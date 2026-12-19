// The Desk on iPad (ADR 0059), over the sample feed. These run from the
// InfluxUITests-iOS scheme on an iPad simulator and skip on an iPhone,
// whose layout the other UI tests cover.
import XCTest

final class DeskTests: XCTestCase {
    @MainActor
    private func launch() throws -> XCUIApplication {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("The Desk is for iPad and Mac") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxSampleAhead", "60", "-InfluxShowScrollDiagnostics", "NO"]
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

    /// The sidebar, the timeline and the pane side by side, the pane empty
    /// with nothing open. Tapping an article's row opens it in the pane,
    /// the layout holds in portrait, and the pane's close button leaves it
    /// empty again.
    @MainActor
    func testAnArticleOpensInThePane() throws {
        let app = try launch()
        let all = app.descendants(matching: .any)
        XCTAssertTrue(all["desk-sidebar"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["thread-done"].exists, "nothing is open at launch")
        XCTAssertFalse(app.buttons["sources-button"].exists && app.buttons["sources-button"].frame.minX > app.frame.midX,
                       "the iPhone's buttons don't show in the Desk")
        snap("ipad-desk-landscape")

        try openArticle(in: app)
        XCTAssertFalse(all["desk-tab"].exists, "the pane is beside the timeline, not folded")
        snap("ipad-desk-open-landscape")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5), "the pane stays beside the timeline in portrait")
        snap("ipad-desk-open-portrait")

        app.buttons["thread-done"].tap()
        XCTAssertTrue(app.buttons["thread-done"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(all["desk-tab"].exists)
        snap("ipad-desk-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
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

    /// The sidebar's Add Source opens Sources, as the iPhone's button does.
    @MainActor
    func testTheSidebarOpensSources() throws {
        let app = try launch()
        let add = app.buttons["sources-button"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Done"].firstMatch.tap()
    }
}
