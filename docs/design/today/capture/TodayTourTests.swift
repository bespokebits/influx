import XCTest

/// Offline iOS simulator tour for `docs/design/today/` (`scripts/today-pictures.sh refresh`).
///
/// Copied temporarily into `InfluxUITests/` during a Mac capture run and removed on exit.
/// Launches Influx offline with `-InfluxSeedTimeline YES` and records named `.keepAlways`
/// screenshots in light and dark appearances. On an iPad simulator it records the Desk
/// (ADR 0059) in landscape: the articles ahead, then one of them open in the pane.
final class TodayTourTests: XCTestCase {
    @MainActor
    private func snap(_ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func captureTour(look: String) {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "ios"
        if pad { XCUIDevice.shared.orientation = .landscapeLeft }
        let app = XCUIApplication()
        app.launchArguments = [
            "-InfluxSeedTimeline", "YES",
            "-InfluxSampleAhead", pad ? "60" : "0",
            "-InfluxShowScrollDiagnostics", "NO",
        ]
        app.launch()

        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15), "timeline did not appear (\(look))")
        XCTAssertTrue(timeline.staticTexts.firstMatch.waitForExistence(timeout: 15), "seeded timeline rows did not load (\(look))")
        if pad {
            let all = app.descendants(matching: .any)
            let article = all["ahead-article"].firstMatch
            XCTAssertTrue(article.waitForExistence(timeout: 15), "the pane listed no articles ahead (\(look))")
            snap("ipad-desk-\(look)")
            article.tap()
            XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5), "the article did not open in the pane (\(look))")
            snap("ipad-desk-open-\(look)")
            app.buttons["thread-done"].tap()
        } else {
            snap("ios-timeline-\(look)")
        }

        let sourcesButton = app.buttons["sources-button"].firstMatch
        XCTAssertTrue(sourcesButton.waitForExistence(timeout: 5), "sources-button did not appear (\(look))")
        sourcesButton.tap()

        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Sources sheet Done button did not appear (\(look))")
        snap("\(device)-sources-\(look)")
        done.tap()

        app.terminate()
    }

    @MainActor
    func testCaptureLight() throws {
        captureTour(look: "light")
    }

    @MainActor
    func testCaptureDark() throws {
        captureTour(look: "dark")
    }
}
