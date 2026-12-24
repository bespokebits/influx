import Foundation

/// The Mac app's own updates, in the copy that people download outside the
/// App Store (ADR 0062). Every other build leaves updates to TestFlight or
/// the App Store: it names no feed, has no InfluxUpdates framework, and shows
/// nothing of this.
@MainActor
enum Updates {
    /// The Info.plist key that names the update feed. Only the direct build
    /// has it (project-direct.yml); Sparkle reads the same key.
    nonisolated static let feedInfoKey = "SUFeedURL"

    /// Whether this copy updates itself.
    nonisolated static let areOffered = areOffered(feed: Bundle.main.object(forInfoDictionaryKey: feedInfoKey))

    nonisolated static func areOffered(feed: Any?) -> Bool {
        guard let text = feed as? String else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Starts the daily check. The app calls it after the first screen, so
    /// Sparkle doesn't load during launch.
    static func start() {
        guard areOffered else { return }
        call("influx_updates_start")
    }

    /// Checks for an update now, and shows what it finds.
    static func check() {
        guard areOffered else { return }
        call("influx_updates_check")
    }

    private static func call(_ name: String) {
        typealias Function = @convention(c) () -> Void
        guard let symbol = EmbeddedFramework.symbol(name, in: "InfluxUpdates") else { return }
        unsafeBitCast(symbol, to: Function.self)()
    }
}
