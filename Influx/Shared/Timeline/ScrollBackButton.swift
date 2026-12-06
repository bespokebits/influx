// What the scroll-back button shows, on both platforms. It sits beside the
// unread pill once the reader scrolls back up from the furthest place they
// have been (`ScrollBack`), and goes back there.
import Foundation

enum ScrollBackButton {
    /// A line with an arrow down to it: back down to a place, where the
    /// unread pill's count goes to the bottom.
    static let symbol = "arrow.down.to.line"
    static let identifier = "scroll-back"

    /// What the button says: the time of the post it goes back to, and
    /// whether the day goes with it.
    struct Label: Equatable {
        var time: Date
        var showsDay: Bool
    }

    /// The day goes with the time when the post isn't from today, or when
    /// the screen has gone back to another day than the post's, where a
    /// bare time would read as that day's. `screenTime` is where the
    /// timeline is at the top of the screen.
    static func label(for time: Date, screenTime: Date?, now: Date = .now,
                      calendar: Calendar = .current) -> Label {
        let otherDay = !calendar.isDate(time, inSameDayAs: now)
            || screenTime.map { !calendar.isDate(time, inSameDayAs: $0) } == true
        return Label(time: time, showsDay: otherDay)
    }

    /// The time as row times show it, with the day when it goes with it.
    static func title(for label: Label) -> String {
        label.showsDay
            ? label.time.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            : label.time.formatted(.dateTime.hour().minute())
    }

    static func accessibilityLabel(for label: Label) -> String {
        "Back to where you scrolled to, \(title(for: label))"
    }

    static let hint = "Jumps to the furthest place you had scrolled to."
}
