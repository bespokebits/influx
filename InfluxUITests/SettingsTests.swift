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
        app.launchWithSidebarOnPad()

        app.openSettingsIndex()
        app.buttons["settings-feeds"].tap()
        XCTAssertTrue(app.buttons["add-feed"].waitForExistence(timeout: 5))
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

    @MainActor
    func testIndexAndFeedSearchKeepCommandsReachable() {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES"]
        app.launchWithSidebarOnPad()
        app.openSettingsIndex()
        XCTAssertTrue(app.buttons["sync-service-compare"].isHittable)
        XCTAssertTrue(app.buttons["settings-plan"].isHittable)
        XCTAssertTrue(app.buttons["settings-accounts"].isHittable)
        // Help and the legal pages, with no Premium and no account.
        for page in ["help-contact", "help-privacy", "help-terms"] {
            let link = app.descendants(matching: .any)[page].firstMatch
            for _ in 0..<4 where !link.isHittable { app.swipeUp() }
            XCTAssertTrue(link.isHittable, page)
        }
        for _ in 0..<4 where !app.buttons["settings-feeds"].isHittable { app.swipeDown(velocity: .slow) }
        if UIDevice.current.userInterfaceIdiom == .pad && app.buttons["settings-feeds"].isSelected {
            // The wide sheet opens with the Feeds page alongside the index.
            XCTAssertTrue(app.buttons["add-feed"].waitForExistence(timeout: 5))
        } else {
            XCTAssertFalse(app.buttons["add-feed"].exists)
        }
        app.buttons["settings-feeds"].tap()
        let search = app.textFields["feed-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("no-such-feed.example")
        XCTAssertTrue(app.staticTexts["No matching feeds."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["add-feed"].isHittable)
        XCTAssertTrue(app.buttons["import-opml"].isHittable)
        // Finish searching before switching pages. The iPad keyboard can
        // cover the bottom of the index while the detail stays visible.
        search.typeText("\n")
        app.returnToSettingsIndex()
        let accounts = app.buttons["settings-accounts"]
        XCTAssertTrue(accounts.wait(for: \.isHittable, toEqual: true, timeout: 5))
        accounts.tap()
        XCTAssertTrue(app.buttons["add-account"].waitForExistence(timeout: 5))
    }
}

extension XCUIApplication {
    @MainActor
    func openSettingsIndex() {
        if UIDevice.current.userInterfaceIdiom == .pad {
            let settings = buttons["settings-button"].firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 5))
            settings.tap()
        } else {
            let menu = buttons["views-menu"]
            XCTAssertTrue(menu.waitForExistence(timeout: 15))
            XCTAssertFalse(buttons["settings-button"].exists)
            menu.tap()
            let settings = buttons["Settings"].firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 5))
            settings.tap()
        }
        XCTAssertTrue(buttons["settings-feeds"].waitForExistence(timeout: 5))
    }

    @MainActor
    func returnToSettingsIndex() {
        let back = buttons["settings-back"]
        if back.exists { back.tap() }
        XCTAssertTrue(buttons["settings-feeds"].waitForExistence(timeout: 5))
    }
}
