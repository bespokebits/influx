import Foundation
import Testing
@testable import Influx

/// Row times are drawn into each row's bitmap and measured into its
/// geometry, so a flight into another time zone has to draw every row
/// again rather than keep showing the old zone's times.
@Suite struct RowTimeZone {
    private let type = Typography(scale: 1)

    @Test func rowsAreDrawnInTheCurrentZone() {
        let environment = RowEnvironment(width: 390, scale: 3, dark: false, typography: type)
        #expect(environment.timeZone == TimeZone.current.identifier)
    }

    /// `TimelineController.use` and `RowImageCache.use` lay out and draw
    /// every row again only for an environment that differs.
    @Test func anotherZoneIsAnotherEnvironment() {
        let eastern = RowEnvironment(width: 390, scale: 3, dark: false, typography: type, timeZone: "America/New_York")
        var pacific = eastern
        pacific.timeZone = "America/Los_Angeles"
        #expect(eastern != pacific)
    }
}
