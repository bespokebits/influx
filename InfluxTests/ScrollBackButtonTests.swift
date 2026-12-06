import Foundation
import Testing
@testable import Influx

/// The scroll-back button gives the day with the time when a bare time
/// would read as the wrong day: the post isn't from today, or the screen
/// has gone back to another day (#410).
@Suite struct ScrollBackButtonLabels {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    /// Monday 2026-10-26, 10:00 UTC.
    private let mark = Date(timeIntervalSince1970: 1_793_008_800)
    private let hour = 3_600.0

    private func label(screen: Date?, now: Date) -> ScrollBackButton.Label {
        ScrollBackButton.label(for: mark, screenTime: screen, now: now, calendar: calendar)
    }

    @Test func aTimeFromTodayOnTheSameDayHasNoDay() {
        #expect(!label(screen: mark - 3 * hour, now: mark + hour).showsDay)
        #expect(!label(screen: nil, now: mark + hour).showsDay)
    }

    @Test func aScreenOnThePreviousDayBringsTheDay() {
        // 21:00 the day before: a bare "10:00" would read as that day's.
        #expect(label(screen: mark - 13 * hour, now: mark + hour).showsDay)
    }

    @Test func aPostFromAnotherDayAlwaysHasTheDay() {
        #expect(label(screen: mark - hour, now: mark + 20 * hour).showsDay)
    }

    @Test func theTitleGivesTheDayOnlyWhenTheLabelSaysSo() {
        let time = ScrollBackButton.title(for: .init(time: mark, showsDay: false))
        let withDay = ScrollBackButton.title(for: .init(time: mark, showsDay: true))
        #expect(withDay != time)
        #expect(withDay.contains(time))
    }
}
