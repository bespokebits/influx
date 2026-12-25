#if canImport(UIKit)
import UIKit

/// Time iOS grants to finish after the app leaves the screen. Ended
/// once, by the work finishing or by iOS running out of patience.
@MainActor
final class BackgroundGrant {
    var id = UIBackgroundTaskIdentifier.invalid
    private let finish: @MainActor (UIBackgroundTaskIdentifier) -> Void

    init(finish: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }) {
        self.finish = finish
    }

    func end() {
        guard id != .invalid else { return }
        finish(id)
        id = .invalid
    }
}

/// The background time Bluesky refreshes hold. iOS can refuse it, and a
/// refresh without it can spend its single-use token and be stopped before
/// the new session is stored. So the time is taken before a refresh is
/// allowed, and handed to the refresh when it starts.
@MainActor
final class BlueskyRefreshGrants {
    typealias Begin = @MainActor (_ expired: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier

    private let begin: Begin
    private let finish: @MainActor (UIBackgroundTaskIdentifier) -> Void
    /// How long time that no refresh came for is kept. One doesn't come when
    /// the session ended meanwhile, or another request started the refresh.
    private let unclaimed: Duration
    /// Taken, and not yet handed to a refresh.
    private var ready: [BackgroundGrant] = []

    init(unclaimed: Duration = .seconds(5), begin: @escaping Begin, finish: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void) {
        self.unclaimed = unclaimed
        self.begin = begin
        self.finish = finish
    }

    /// Takes time for a refresh about to start; false when iOS gives none.
    func take() -> Bool {
        let grant = BackgroundGrant(finish: finish)
        grant.id = begin { grant.end() }
        guard grant.id != .invalid else { return false }
        ready.append(grant)
        Task {
            try? await Task.sleep(for: unclaimed)
            guard let index = ready.firstIndex(where: { $0 === grant }) else { return }
            ready.remove(at: index).end()
        }
        return true
    }

    /// Hands a refresh the time taken for it, and returns what gives it
    /// back, from any thread.
    func claim() -> @Sendable () -> Void {
        // iOS may have ended one that waited here.
        ready.removeAll { $0.id == .invalid }
        guard !ready.isEmpty || take() else { return {} }
        let grant = ready.removeFirst()
        return { Task { @MainActor in grant.end() } }
    }
}
#endif
