import Foundation

/// How long the ring that pulling to refresh shows goes on turning.
///
/// A refresh asks every feed and every account, and one slow server can keep
/// it going for a minute with the new posts of all the others already in
/// place. So the ring waits for it, and for iCloud after it, only so long.
public enum PullToRefresh {
    /// The longest the ring turns, counted from the pull.
    public static let limit: Duration = .seconds(10)

    /// Runs `refresh`, then waits while `isSyncing`, both together until
    /// `limit` after `began` at most. True when both had ended by then;
    /// false when the limit came first (or the caller was cancelled), so the
    /// ring must not say that all is up to date.
    ///
    /// The limit ends the waiting, not the refresh. It cancels the task that
    /// calls `refresh`, so `refresh` has to wait for work that has a task of
    /// its own, as the passes over the feeds and the accounts do.
    public static func finishes(since began: ContinuousClock.Instant, limit: Duration = Self.limit,
                                refresh: @escaping @Sendable () async -> Void,
                                isSyncing: @escaping @Sendable () async -> Bool) async -> Bool {
        let left = limit - (ContinuousClock.now - began)
        let finished = await withDeadline(left) { () async -> Bool? in
            await refresh()
            while await isSyncing() {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
            }
            return true
        }
        return finished ?? false
    }
}
