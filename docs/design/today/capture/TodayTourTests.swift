import XCTest

/// Offline iOS simulator tour for `docs/design/today/` (`scripts/today-pictures.sh refresh`).
///
/// Copied temporarily into `InfluxUITests/` during a Mac capture run and removed on exit.
/// Launches Influx offline with `-InfluxSeedTimeline YES` and records named `.keepAlways`
/// screenshots in light and dark appearances. On an iPad simulator it records the Desk
/// (ADR 0059) in landscape: nothing open, then an article open in the pane, then the
/// sidebar with a service's feeds listed. On an iPhone it records the timeline, the view
/// menu and All's editor (ADR 0060). On both it records Settings, Influx Cloud in it
/// (with the debug stand-in for the server) and the comparison with iCloud.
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
            "-InfluxSelectedView", "all",
            "-InfluxSyncServiceStub", "YES",
        ]
        app.launch()

        let timeline = app.collectionViews["timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15), "timeline did not appear (\(look))")
        XCTAssertTrue(timeline.staticTexts.firstMatch.waitForExistence(timeout: 15), "seeded timeline rows did not load (\(look))")
        if pad {
            snap("ipad-desk-\(look)")
            // The sample's articles are from its two feeds; rows are read
            // as text. The tap goes on the article's title line.
            let article = timeline.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@",
                                                                    "Daring Fireball", "The Verge")).firstMatch
            for _ in 0..<8 where !(article.exists && article.isHittable) { timeline.swipeDown() }
            XCTAssertTrue(article.isHittable, "no article on screen (\(look))")
            article.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: article.frame.width * 0.6, dy: 44)).tap()
            XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5), "the article did not open in the pane (\(look))")
            snap("ipad-desk-open-\(look)")
            app.buttons["thread-done"].tap()
            app.buttons["show-sidebar"].tap()
            // The service's chevron, at the row's trailing edge, lists its feeds.
            let rss = app.buttons["sidebar-service-rss"].firstMatch
            XCTAssertTrue(rss.waitForExistence(timeout: 5), "the sidebar did not show RSS (\(look))")
            rss.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
            snap("ipad-desk-sidebar-\(look)")
        } else {
            snap("ios-timeline-\(look)")
            // Items in a menu are found by their titles.
            app.buttons["views-menu"].tap()
            let edit = app.buttons["Edit All…"].firstMatch
            XCTAssertTrue(edit.waitForExistence(timeout: 5), "the view menu did not open (\(look))")
            snap("ios-view-menu-\(look)")
            edit.tap()
            let editorDone = app.buttons["views-done"]
            XCTAssertTrue(editorDone.waitForExistence(timeout: 5), "All's editor did not open (\(look))")
            snap("ios-view-editor-\(look)")
            editorDone.tap()
            XCTAssertTrue(editorDone.waitForNonExistence(timeout: 5))
        }

        let settingsButton = app.buttons["settings-button"].firstMatch
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5), "settings-button did not appear (\(look))")
        settingsButton.tap()

        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Settings Done button did not appear (\(look))")
        snap("\(device)-settings-\(look)")
        // Influx Cloud sits below the accounts and feeds.
        let compare = app.buttons["sync-service-compare"]
        for _ in 0..<8 where !(compare.exists && compare.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(compare.isHittable, "Influx Cloud did not show in Settings (\(look))")
        snap("\(device)-settings-cloud-\(look)")
        compare.tap()
        let compareDone = app.buttons["compare-done"]
        XCTAssertTrue(compareDone.waitForExistence(timeout: 5), "the comparison did not open (\(look))")
        snap("\(device)-cloud-compare-\(look)")
        compareDone.tap()
        XCTAssertTrue(compareDone.waitForNonExistence(timeout: 5))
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
