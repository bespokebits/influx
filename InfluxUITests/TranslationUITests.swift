import XCTest

final class TranslationUITests: XCTestCase {
    @MainActor func testOriginalAndTranslationKeepTheSameTop() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InfluxSeedTimeline", "YES", "-InfluxTranslationSample", "YES",
                               "-InfluxTranslate", "YES", "-InfluxTranslationTarget", "en"]
        app.launch()
        let rows = app.collectionViews["timeline"].staticTexts
        func row(_ words: String) -> XCUIElement {
            rows.matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
        }
        let translated = row("Translated from French")
        XCTAssertTrue(translated.waitForExistence(timeout: 20))
        let top = translated.frame.minY
        let mark = translated.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 100, dy: 96))
        mark.tap()
        let original = row("Avez-vous")
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertEqual(original.frame.minY, top, accuracy: 1)
        XCTAssertTrue(original.label.contains("Show translation"))
        XCTAssertTrue(original.label.contains("Translated from Spanish"))
        original.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 100, dy: 96)).tap()
        XCTAssertTrue(translated.waitForExistence(timeout: 5))
        XCTAssertEqual(translated.frame.minY, top, accuracy: 1)
    }
}
