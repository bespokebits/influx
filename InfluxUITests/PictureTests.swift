// Moving through a post's pictures, over the sample feed, on an iPhone or an
// iPad simulator. Each step keeps a screenshot.
import XCTest

final class PictureTests: XCTestCase {
    private struct NoSuchPost: Error { let pictures: ClosedRange<Int> }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxShowScrollDiagnostics", "NO", "-InfluxSelectedView", "all"]
        app.launch()
        XCTAssertTrue(app.collectionViews["timeline"].waitForExistence(timeout: 15))
        return app
    }

    @MainActor
    private func snap(_ name: String) {
        Thread.sleep(forTimeInterval: 0.6)
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "\(device)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
        // Also in the runner's temporary folder, for a look without the
        // result bundle.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("picture-screens", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(device)-\(name).png")
        try? screenshot.pngRepresentation.write(to: file)
        print("picture screen: \(file.path)")
    }

    /// The nearest post with this many pictures, whose lower right tile is
    /// well on screen. Rows are read as text, "Image" once for each. A quote
    /// would go below the pictures, where this looks for them.
    @MainActor
    private func post(withPictures counts: ClosedRange<Int>, in app: XCUIApplication) throws -> (row: XCUIElement, count: Int) {
        let timeline = app.collectionViews["timeline"]
        let run = { (count: Int) in Array(repeating: "Image", count: count).joined(separator: ". ") }
        let rows = timeline.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND NOT label CONTAINS %@ AND NOT label CONTAINS 'Quot'",
                                                             ". \(run(counts.lowerBound)). ", ". \(run(counts.upperBound + 1)). "))
        // The sample feed's nearest three pictures are some ten thousand points up on an iPhone.
        for _ in 0..<60 {
            for row in rows.allElementsBoundByIndex where row.exists {
                let tile = row.frame.maxY - 80
                if tile > timeline.frame.minY + 160, tile < timeline.frame.maxY - 160 {
                    let count = row.label.components(separatedBy: ". ").filter { $0 == "Image" }.count
                    return (row, count)
                }
            }
            // Half a screen at a time, so no row is passed over.
            let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            start.press(forDuration: 0.05, thenDragTo: timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)),
                        withVelocity: .fast, thenHoldForDuration: 0.1)
            Thread.sleep(forTimeInterval: 0.3)
        }
        // The sample feed is always the same, so this is a fault and never a reason to skip.
        throw NoSuchPost(pictures: counts)
    }

    /// The tile at the lower right, just above the row's icons.
    @MainActor
    private func openLastTile(of row: XCUIElement) {
        row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: row.frame.width - 70, dy: row.frame.height - 80)).tap()
    }

    @MainActor
    private func expect(_ place: String, in app: XCUIApplication, _ message: String, line: UInt = #line) {
        let label = app.staticTexts["image-place"]
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Image \(place)"), object: label)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed, "\(message): \(label.exists ? label.label : "no place shown")", line: line)
    }

    @MainActor
    func testSwipingMovesThroughAPostsPictures() throws {
        let app = launch()
        let (row, count) = try post(withPictures: 3...6, in: app)
        snap("timeline")
        // Four tiles at most: with more pictures, the last tile is the fourth.
        let tapped = min(count, 4)
        openLastTile(of: row)
        XCTAssertTrue(app.buttons["image-done"].waitForExistence(timeout: 5))
        expect("\(tapped) of \(count)", in: app, "the tapped picture didn't open")
        snap("opened")

        // Back to the first, and no further.
        for place in stride(from: tapped - 1, through: 1, by: -1) {
            app.swipeRight()
            expect("\(place) of \(count)", in: app, "a swipe back didn't show the one before")
        }
        snap("first")
        app.swipeRight()
        expect("1 of \(count)", in: app, "a swipe went before the first")
        app.swipeLeft()
        expect("2 of \(count)", in: app, "a swipe on didn't show the next")
        snap("second")

        // Zoomed in, a drag moves the picture and stays on it.
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.doubleTap()
        Thread.sleep(forTimeInterval: 0.6)
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: -60, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
        expect("2 of \(count)", in: app, "a drag over a zoomed picture turned the page")
        // Compare the painted button and tap its actual location. A hidden
        // accessibility element can still exist for keyboard and VoiceOver.
        let done = app.buttons["image-done"]
        let scroll = app.scrollViews["image-viewer-scroll"].firstMatch
        XCTAssertTrue(done.isHittable)
        let frame = done.frame
        XCTAssertFalse(frame.intersects(scroll.frame))
        let target = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - app.frame.minX, dy: frame.midY - app.frame.minY))
        func buttonPixels() -> Data {
            let image = XCUIScreen.main.screenshot().image
            return UIGraphicsImageRenderer(size: frame.size).pngData { _ in
                image.draw(at: CGPoint(x: -frame.minX, y: -frame.minY))
            }
        }
        let shown = buttonPixels()
        middle.tap()
        snap("zoomed-hidden")
        XCTAssertNotEqual(buttonPixels(), shown)
        XCTAssertTrue(done.exists)
        target.tap()
        XCTAssertTrue(scroll.exists, "the hidden button intercepted a tap")
        middle.tap()
        snap("zoomed-restored")
        XCTAssertEqual(buttonPixels(), shown)
        XCTAssertTrue(done.isHittable)
        expect("2 of \(count)", in: app, "toggling the controls changed the picture")
        snap("zoomed")
        middle.doubleTap()
        Thread.sleep(forTimeInterval: 0.6)

        // On to the last.
        for place in 3...count {
            app.swipeLeft()
            expect("\(place) of \(count)", in: app, "a swipe on didn't show the next")
        }
        app.swipeLeft()
        expect("\(count) of \(count)", in: app, "a swipe went past the last")
        middle.doubleTap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(done.isHittable)
        target.tap()
        XCTAssertTrue(app.buttons["image-done"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.collectionViews["timeline"].isHittable)
    }

    /// The same from the open post, whose pictures are one below another.
    @MainActor
    func testAnOpenPostsPicturesSwipeToo() throws {
        let app = launch()
        let (row, count) = try post(withPictures: 2...6, in: app)
        // The post's own text, beside the icons, opens it.
        row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: row.frame.width - 24, dy: row.frame.height - 24)).tap()
        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["thread-missing-ancestors"].waitForExistence(timeout: 5))
        let picture = app.buttons["thread-media"].firstMatch
        XCTAssertTrue(picture.waitForExistence(timeout: 5))
        for _ in 0..<4 where !picture.isHittable { app.scrollViews.firstMatch.swipeUp(velocity: .slow) }
        snap("post")
        picture.tap()
        XCTAssertTrue(app.buttons["image-done"].waitForExistence(timeout: 5))
        expect("1 of \(count)", in: app, "the first picture didn't open")
        app.swipeLeft()
        expect("2 of \(count)", in: app, "a swipe on didn't show the next")
        snap("post-second")
        app.buttons["image-done"].tap()
        XCTAssertTrue(app.buttons["thread-done"].waitForExistence(timeout: 5))
    }

    /// Turning the device keeps the picture on screen. An iPad's viewer turns
    /// with it; an iPhone's stays upright, as the whole app does.
    @MainActor
    func testTurningTheDeviceKeepsThePicture() throws {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = launch()
        let (row, count) = try post(withPictures: 3...6, in: app)
        openLastTile(of: row)
        XCTAssertTrue(app.buttons["image-done"].waitForExistence(timeout: 5))
        app.swipeRight()
        let place = "\(min(count, 4) - 1) of \(count)"
        expect(place, in: app, "a swipe back didn't show the one before")

        XCUIDevice.shared.orientation = .landscapeLeft
        snap("turned")
        let window = app.windows.firstMatch.frame
        XCTAssertEqual(window.width > window.height, UIDevice.current.userInterfaceIdiom == .pad)
        expect(place, in: app, "turning the device changed the picture")
        XCUIDevice.shared.orientation = .portrait
        snap("turned-back")
        expect(place, in: app, "turning back changed the picture")
        // The pages still line up: the next one is a swipe away.
        app.swipeLeft()
        expect("\(min(count, 4)) of \(count)", in: app, "a swipe on didn't show the next")
    }

    /// One picture opens as before, with no place and nowhere to swipe.
    @MainActor
    func testOnePictureShowsNoPlace() throws {
        let app = launch()
        let (row, _) = try post(withPictures: 1...1, in: app)
        openLastTile(of: row)
        XCTAssertTrue(app.buttons["image-done"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["image-place"].exists)
        app.swipeLeft()
        XCTAssertTrue(app.buttons["image-done"].exists)
        XCTAssertFalse(app.staticTexts["image-place"].exists)
        snap("one")
    }
}
