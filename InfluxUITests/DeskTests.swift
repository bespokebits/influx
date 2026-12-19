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

    /// The sidebar, the timeline and the pane side by side, the pane
    /// listing the articles ahead. Choosing one opens it in the pane, the
    /// pane's close button brings the list back, and the layout holds in
    /// portrait.
    @MainActor
    func testThePaneListsTheArticlesAheadAndOpensThem() throws {
        let app = try launch()
        let all = app.descendants(matching: .any)
        XCTAssertTrue(all["desk-sidebar"].waitForExistence(timeout: 5))
        XCTAssertTrue(all["ahead-summary"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["sources-button"].exists && app.buttons["sources-button"].frame.minX > app.frame.midX,
                       "the iPhone's buttons don't show in the Desk")
        snap("ipad-desk-ahead-landscape")

        let article = all["ahead-article"].firstMatch
        XCTAssertTrue(article.waitForExistence(timeout: 10))
        article.tap()
        XCTAssertTrue(all["reading-pane"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5))
        XCTAssertFalse(all["ahead-summary"].exists)
        snap("ipad-desk-open-landscape")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5), "the pane stays beside the timeline in portrait")
        snap("ipad-desk-open-portrait")

        app.buttons["thread-done"].tap()
        XCTAssertTrue(all["ahead-summary"].waitForExistence(timeout: 5))
        snap("ipad-desk-ahead-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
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
