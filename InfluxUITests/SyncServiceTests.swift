// The sync section of Settings, over the sample feed. Without a server
// in the build it says only that iCloud carries the place; with the debug stand-in
// (`-InfluxSyncServiceStub YES`) it signs in, signs out and
// deletes without the network or a real Apple Account.
import XCTest

final class SyncServiceTests: XCTestCase {
    @MainActor
    func openSettings(_ arguments: [String], plan: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES"] + arguments
        app.launchWithSidebarOnPad()
        app.openSettingsIndex()
        if plan {
            app.buttons["settings-plan"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["sync-service-carrier"].firstMatch.waitForExistence(timeout: 5))
        }
        return app
    }

    /// Reveal account actions that are below the fold on smaller screens.
    func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 where !element.exists || !element.isHittable {
            app.swipeUp(velocity: .slow)
        }
    }

    @MainActor
    func testWithoutAServerOnlyICloudIsNamed() throws {
        let app = openSettings([])
        let carrier = app.descendants(matching: .any)["sync-service-carrier"].firstMatch
        reveal(carrier, in: app)
        XCTAssertTrue(carrier.waitForExistence(timeout: 5))
        XCTAssertTrue(carrier.label.contains("iCloud"), carrier.label)
        XCTAssertFalse(app.staticTexts["sync-service-lead"].exists)
        XCTAssertFalse(app.switches["sync-service-switch"].exists)
        XCTAssertFalse(app.staticTexts["sync-service-status"].exists)
        XCTAssertFalse(app.buttons["sync-service-sign-in"].exists)

        app.returnToSettingsIndex()
        let version = app.staticTexts["version-line"]
        reveal(version, in: app)
        XCTAssertTrue(version.waitForExistence(timeout: 5))
        XCTAssertTrue(version.label.hasPrefix("Influx "), version.label)
        XCTAssertFalse(app.buttons["views-transfer"].exists)
    }

    @MainActor
    func testSignInSignOutAndDelete() throws {
        let app = openSettings(["-InfluxSyncServiceStub", "YES"])
        let status = app.staticTexts["sync-service-status"]
        let signIn = app.buttons["sync-service-sign-in"]
        let toggle = app.switches["sync-service-switch"]
        let lead = app.staticTexts["sync-service-lead"]
        reveal(lead, in: app)
        XCTAssertTrue(lead.waitForExistence(timeout: 2))
        // The system's button shows once its framework has loaded.
        reveal(signIn, in: app)
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        reveal(signIn, in: app)
        XCTAssertFalse(status.exists)
        XCTAssertFalse(toggle.exists)
        XCTAssertFalse(app.switches["premium-preview"].exists)

        signIn.tap()
        let signOut = app.buttons["sync-service-sign-out"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.hasPrefix("This iPhone is signed in."), status.label)
        XCTAssertFalse(toggle.exists)
        // A server that serves every reader shows no price and sells nothing.
        XCTAssertFalse(app.staticTexts["sync-subscription-terms"].exists)
        XCTAssertFalse(app.buttons["sync-subscription-restore"].exists)

        signOut.tap()
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        XCTAssertFalse(status.exists)
        XCTAssertFalse(toggle.exists)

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
        XCTAssertEqual(notice.label, "Your Influx Premium data is deleted, and every device is signed out.")
        XCTAssertFalse(toggle.exists)
        XCTAssertFalse(delete.exists)
    }
}

extension SyncServiceTests {
    /// Signs in on the stand-in and waits for the subscription's first line.
    private func signInForSubscription(_ app: XCUIApplication) -> XCUIElement {
        signInOnTheStandIn(app)
        let line = app.staticTexts.matching(identifier: "sync-subscription-line").firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        return line
    }

    /// The same for someone who never subscribed, who sees the offer alone.
    private func signInForOffer(_ app: XCUIApplication) {
        signInOnTheStandIn(app)
        XCTAssertTrue(app.staticTexts["sync-subscription-terms"].waitForExistence(timeout: 5))
    }

    private func signInOnTheStandIn(_ app: XCUIApplication) {
        let signIn = app.buttons["sync-service-sign-in"]
        reveal(signIn, in: app)
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        reveal(signIn, in: app)
        signIn.tap()
        XCTAssertTrue(app.buttons["sync-service-sign-out"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testSubscribeShowsThePriceThenTurnsTheFeedsOn() throws {
        let app = openSettings(["-InfluxSyncServiceStub", "YES", "-InfluxSyncServiceStubSubscription", "required"])
        signInForOffer(app)
        // The App Store's name, price and period, and the two pages.
        XCTAssertFalse(app.staticTexts["sync-subscription-title"].exists)
        XCTAssertEqual(app.staticTexts["sync-subscription-terms"].label, "First month free, then $3 a month. Renews monthly until you cancel.")
        XCTAssertTrue(app.links["Terms of Use"].exists || app.buttons["Terms of Use"].exists)
        XCTAssertTrue(app.links["Privacy Policy"].exists || app.buttons["Privacy Policy"].exists)
        XCTAssertTrue(app.buttons["sync-subscription-restore"].exists)

        let subscribe = app.buttons["sync-subscription-startTrial"]
        reveal(subscribe, in: app)
        subscribe.tap()
        let line = app.staticTexts.matching(identifier: "sync-subscription-line").firstMatch
        let manage = app.buttons["sync-subscription-manage"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        XCTAssertTrue(line.label.hasPrefix("Free until "), line.label)
        XCTAssertTrue(line.label.hasSuffix(" Then $3 a month."), line.label)
        XCTAssertFalse(subscribe.exists)
        // What the reader paid for is on.
        XCTAssertFalse(app.switches["sync-service-switch"].exists)
        XCTAssertFalse(app.switches["premium-preview"].exists)
    }

    @MainActor
    func testALapsedSubscriptionSaysSoAndRestoreBringsItBack() throws {
        let app = openSettings(["-InfluxSyncServiceStub", "YES", "-InfluxSyncServiceStubSubscription", "lapsed",
                               "-InfluxSyncServiceStubRestorable", "YES"])
        let line = signInForSubscription(app)
        XCTAssertTrue(line.label.hasPrefix("Your subscription ended "), line.label)
        XCTAssertTrue(app.buttons["sync-subscription-subscribeAgain"].exists)

        let restore = app.buttons["sync-subscription-restore"]
        reveal(restore, in: app)
        restore.tap()
        XCTAssertTrue(app.buttons["sync-subscription-manage"].waitForExistence(timeout: 5))
        XCTAssertTrue(line.label.hasPrefix("$3 a month. Renews "), line.label)
        XCTAssertFalse(app.buttons["sync-subscription-subscribeAgain"].exists)
    }

    @MainActor
    func testAPurchaseWaitingForApprovalSaysSo() throws {
        let app = openSettings(["-InfluxSyncServiceStub", "YES", "-InfluxSyncServiceStubSubscription", "required",
                               "-InfluxSyncServiceStubPurchase", "pending"])
        signInForOffer(app)
        let subscribe = app.buttons["sync-subscription-startTrial"]
        reveal(subscribe, in: app)
        subscribe.tap()
        let waiting = app.staticTexts["The purchase is waiting for approval. Influx Premium starts once it is approved."]
        XCTAssertTrue(waiting.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["sync-subscription-startTrial"].exists)
    }
}

extension SyncServiceTests {
    @MainActor
    func testPreviewComparisonWithBothLegacyChoices() {
        for legacyOff in ["YES", "NO"] {
            let app = openSettings(["-InfluxSyncServiceStub", "YES", "-InfluxPreviewStub", "YES",
                                    "-InfluxPreviewPremiumOff", legacyOff], plan: false)
            let toggle = app.switches["premium-preview"].firstMatch
            reveal(toggle, in: app)
            XCTAssertTrue(toggle.waitForExistence(timeout: 5))
            XCTAssertEqual(toggle.label, "Influx Premium")
            let compare = app.buttons["sync-service-compare"]
            for value in ["1", "0"] {
                let loaded = NSPredicate(format: "isEnabled == true AND value == %@", value)
                expectation(for: loaded, evaluatedWith: toggle)
                waitForExpectations(timeout: 5)
                XCTAssertFalse(app.switches["sync-service-switch"].exists)
                compare.tap()
                let done = app.buttons["compare-done"]
                XCTAssertTrue(done.waitForExistence(timeout: 5))
                done.tap()
                XCTAssertTrue(done.waitForNonExistence(timeout: 5))
                XCTAssertEqual(toggle.value as? String, value)
                if value == "1" { toggle.tap() }
            }
            app.terminate()
        }
    }

    @MainActor
    func testComparisonOpensWithoutAService() {
        let app = openSettings([], plan: false)
        let compare = app.buttons["sync-service-compare"]
        reveal(compare, in: app)
        XCTAssertTrue(compare.waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches["premium-preview"].exists)
        compare.tap()
        XCTAssertTrue(app.buttons["compare-done"].waitForExistence(timeout: 5))
    }

    /// The lead's info button opens the comparison with iCloud.
    @MainActor
    func testTheInfoButtonComparesWithICloud() throws {
        let app = openSettings(["-InfluxSyncServiceStub", "YES"], plan: false)
        let compare = app.buttons["sync-service-compare"]
        reveal(compare, in: app)
        XCTAssertTrue(compare.waitForExistence(timeout: 10))
        compare.tap()
        // Each row reads as one element: its topic, then both answers.
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Timeline sync across devices. Influx.' AND label CONTAINS 'Influx Premium.'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let done = app.buttons["compare-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
    }
}
