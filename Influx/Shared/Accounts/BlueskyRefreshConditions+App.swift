import Foundation
import InfluxKit
#if canImport(UIKit)
import UIKit
#endif

extension BlueskyRefreshConditions {
    /// The app's (influx-dev #372). On an iPhone a Bluesky refresh token is
    /// spent only while the app is not in the background, where iOS stops
    /// it mid-request, and only once iOS has granted it time to finish, which
    /// it holds until its session is stored. A Mac app isn't
    /// stopped that way, so there a refresh may start at any time. Each
    /// refresh's lines go in the journal, which the diagnostics carry.
    @MainActor static func app(store: InfluxStore) -> BlueskyRefreshConditions {
        let note: @Sendable (String) -> Void = { line in
            // Stamped here, so two lines keep their order.
            let at = Date()
            Task { await store.noteInJournal(.account, line, at: at) }
        }
        #if canImport(UIKit)
        let grants = BlueskyRefreshGrants(
            begin: { ended in
                UIApplication.shared.beginBackgroundTask(withName: "Renew the Bluesky sign-in") {
                    note("Bluesky refresh: iOS ended the time to finish it")
                    ended()
                }
            },
            finish: { UIApplication.shared.endBackgroundTask($0) }
        )
        return BlueskyRefreshConditions(
            allowed: { await MainActor.run { UIApplication.shared.applicationState != .background && grants.take() } },
            hold: { await grants.claim() },
            note: note
        )
        #else
        return BlueskyRefreshConditions(note: note)
        #endif
    }
}
