// Influx Sync on the Sources sheet, over the sample feed. Without a server
// in the build the section isn't there; with the debug stand-in
// (`-InfluxSyncServiceStub YES`) it signs in, switches, signs out and
// deletes without the network or a real Apple Account.
import XCTest

final class SyncServiceTests: XCTestCase {
    private func openSources(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES"] + arguments
        app.launch()
        let sources = app.buttons["sources-button"]
        XCTAssertTrue(sources.waitForExistence(timeout: 15))
        sources.tap()
        return app
    }

    /// Scrolls the sheet until `element` is on screen, a few swipes at most.
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 where !element.exists || !element.isHittable {
            app.swipeUp()
        }
    }

    /// Taps a switch on its knob, not its label.
    private func flip(_ toggle: XCUIElement) {
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
    }

    @MainActor
    func testWithoutAServerThereIsNoSection() throws {
        let app = openSources([])
        XCTAssertTrue(app.buttons["add-feed"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches["sync-service-switch"].exists)
        XCTAssertFalse(app.staticTexts["sync-service-status"].exists)
        XCTAssertFalse(app.buttons["sync-service-sign-in"].exists)
    }

    @MainActor
    func testSignInSwitchSignOutAndDelete() throws {
        let app = openSources(["-InfluxSyncServiceStub", "YES"])
        let status = app.staticTexts["sync-service-status"]
        let signIn = app.buttons["sync-service-sign-in"]
        let toggle = app.switches["sync-service-switch"]
        reveal(signIn, in: app)
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "This iPhone isn’t signed in to Influx Sync.")
        // Off, and it can't go on before this device signs in.
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(toggle.isEnabled)

        signIn.tap()
        let signOut = app.buttons["sync-service-sign-out"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "This iPhone is signed in to Influx Sync.")
        XCTAssertTrue(toggle.isEnabled)

        flip(toggle)
        XCTAssertTrue(toggle.waitForValue("1"))

        // Signing out leaves the switch, which is every device's.
        signOut.tap()
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "This iPhone isn’t signed in to Influx Sync.")
        XCTAssertEqual(toggle.value as? String, "1")

        signIn.tap()
        let delete = app.buttons["sync-service-delete"]
        reveal(delete, in: app)
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        // The dialog's button can be listed twice (its sheet and its popover form).
        let confirm = app.buttons.matching(identifier: "sync-service-delete-confirm").firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let notice = app.staticTexts["sync-service-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(notice.label, "Your Influx Sync data is deleted, and every device is signed out.")
        XCTAssertTrue(toggle.waitForValue("0"))
        XCTAssertFalse(delete.exists)
    }
}

private extension XCUIElement {
    /// Waits up to five seconds for the element's value to become `value`.
    func waitForValue(_ value: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: self)
        return XCTWaiter().wait(for: [expectation], timeout: 5) == .completed
    }
}
