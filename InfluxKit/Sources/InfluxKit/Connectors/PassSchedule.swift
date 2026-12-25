import Foundation

/// When the next pass over the accounts is due (ADR 0036): the timed read
/// of what doesn't need the sources' own cadence, which is each account's
/// bookmarks, feed list and gaps back to the reader's place. It only keeps
/// time, as `RefreshSchedule` does for the sources; the app runs the pass.
///
/// A pass is due every `RefreshCadence.slow`, jittered. Coming on screen
/// makes one due at once only when `RefreshCadence.passIsDue` says so, which
/// goes by the last *full* pass: one the app was on screen for from start to
/// end. Off screen, Mastodon and Bluesky aren't asked, so a pass there, or
/// one that leaving cut short, says nothing about how old theirs are.
public struct PassSchedule: Sendable {
    public private(set) var isOnScreen = false
    /// When the next pass is due; at launch, at once.
    public private(set) var nextPassAt = Date.distantPast
    /// When the last full pass ended, or nil before the first.
    public private(set) var lastFullPass: Date?
    /// How often the app has left the screen, so a pass can tell that it
    /// did meanwhile, even if it is back.
    private var departures = 0
    private let jitter: @Sendable () -> Double

    /// `jitter` as for `RefreshSchedule`.
    public init(jitter: @escaping @Sendable () -> Double = RefreshSchedule.randomJitter) {
        self.jitter = jitter
    }

    /// Whether the reader can see the app. Saying again what it already is
    /// changes nothing.
    public mutating func setOnScreen(_ onScreen: Bool, at now: Date) {
        guard onScreen != isOnScreen else { return }
        isOnScreen = onScreen
        if !onScreen {
            departures += 1
        } else if RefreshCadence.passIsDue(lastFullPass: lastFullPass, now: now) {
            nextPassAt = .distantPast
        }
    }

    /// A pass under way, for `end`.
    public struct Pass: Sendable {
        fileprivate var beganOnScreen: Bool
        fileprivate var departures: Int
    }

    /// Call as a pass starts, before anything is fetched.
    public func begin() -> Pass {
        Pass(beganOnScreen: isOnScreen, departures: departures)
    }

    /// Ends `pass`, and says when the next is due: after the interval, or at
    /// once when the reader left during this one, is back already, and has
    /// had no full pass for that long.
    public mutating func end(_ pass: Pass, at now: Date) {
        let isFull = pass.beganOnScreen && pass.departures == departures
        if isFull { lastFullPass = now }
        if !isFull, isOnScreen, RefreshCadence.passIsDue(lastFullPass: lastFullPass, now: now) {
            nextPassAt = .distantPast
        } else {
            nextPassAt = now.addingTimeInterval(RefreshCadence.slow * jitter())
        }
    }
}
