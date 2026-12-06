// What the scroll-back button shows, on both platforms. It sits beside the
// unread pill once the reader scrolls back up from the furthest place they
// have been (`ScrollBack`), and goes back there.
import Foundation

enum ScrollBackButton {
    /// A line with an arrow down to it: back down to a place, where the
    /// unread pill's count goes to the bottom.
    static let symbol = "arrow.down.to.line"
    static let identifier = "scroll-back"

    /// The time of the post it goes back to, with the day when that isn't
    /// today, as row times show it.
    static func title(for time: Date, now: Date = .now) -> String {
        Calendar.current.isDate(time, inSameDayAs: now)
            ? time.formatted(.dateTime.hour().minute())
            : time.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    static func accessibilityLabel(for time: Date, now: Date = .now) -> String {
        "Back to where you scrolled to, \(title(for: time, now: now))"
    }

    static let hint = "Jumps to the furthest place you had scrolled to."
}
