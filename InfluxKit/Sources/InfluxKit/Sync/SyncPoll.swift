import Foundation

/// When to ask iCloud for other devices' changes (influx-dev #140, ADR
/// 0036). Its pushes usually say first, but one can be late or dropped, and
/// a Mac that isn't the active app mostly gets none, so on screen it is
/// asked every few seconds. Off screen nobody sees a place move, and it is
/// asked only as a safety net.
///
/// The app looks every `interval` and asks when a poll is due.
public struct SyncPoll: Sendable, Equatable {
    /// Short enough that a second open device follows the reader's place
    /// within a few seconds; one zone-changes fetch with nothing new is tiny.
    public static let interval: Duration = .seconds(5)
    /// While the app can't be seen and has nothing to send.
    public static let offScreenInterval: Duration = .seconds(5 * 60)

    /// Whether the reader can see the app. It counts as seen until the app
    /// says otherwise.
    public private(set) var onScreen = true
    private var last: ContinuousClock.Instant?

    public init() {}

    /// How long between polls. A change that waits to go up keeps the fast
    /// one off screen too, and so does a sync that failed: the poll is what
    /// tries them again. `waiting` is nil before the first count, when
    /// something may.
    public static func gap(onScreen: Bool, waiting: Int?, failed: Bool) -> Duration {
        onScreen || waiting != 0 || failed ? interval : offScreenInterval
    }

    /// Whether to poll at `now`, one of the app's looks; a yes counts as
    /// the poll. The fast one is due at every look.
    public mutating func isDue(at now: ContinuousClock.Instant, waiting: Int?, failed: Bool) -> Bool {
        let gap = Self.gap(onScreen: onScreen, waiting: waiting, failed: failed)
        if gap > Self.interval, let last, last.duration(to: now) < gap { return false }
        last = now
        return true
    }

    /// The app came on screen or left it. Returns whether to poll at once,
    /// as when it comes on screen: the last poll may be minutes old.
    public mutating func setOnScreen(_ onScreen: Bool, at now: ContinuousClock.Instant) -> Bool {
        guard onScreen != self.onScreen else { return false }
        self.onScreen = onScreen
        if onScreen { last = now }
        return onScreen
    }
}
