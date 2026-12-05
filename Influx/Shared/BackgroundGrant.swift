#if canImport(UIKit)
import UIKit

/// Time iOS grants to finish after the app leaves the screen. Ended
/// once, by the work finishing or by iOS running out of patience.
@MainActor
final class BackgroundGrant {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }

    /// Asks for time under `name` and returns what gives it back, from
    /// any thread. `expired` runs first if iOS ends the time itself.
    static func begin(_ name: String, expired: @escaping @MainActor @Sendable () -> Void = {}) -> @Sendable () -> Void {
        let grant = BackgroundGrant()
        grant.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            expired()
            grant.end()
        }
        return { Task { @MainActor in grant.end() } }
    }
}
#endif
