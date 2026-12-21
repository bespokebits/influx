import Foundation
import Testing
import InfluxKit
@testable import Influx

/// Choosing a service's or one source's timeline (ADR 0060), and leaving it
/// when its sources are gone.
@MainActor
@Suite(.serialized) struct SliceSelection {
    private let rss = Source(id: "rss:https://example.com/feed", kind: .rss, title: "Example", url: "https://example.com/feed", colorIndex: 3)
    private let other = Source(id: "rss:https://example.org/feed", kind: .rss, title: "Other", url: "https://example.org/feed", colorIndex: 5)

    /// Runs `body` with the remembered view put back after, since `Views`
    /// keeps its choice in the defaults.
    private func keepingSelection(_ body: () async throws -> Void) async rethrows {
        let key = "InfluxSelectedView"
        let before = UserDefaults.standard.string(forKey: key)
        defer {
            if let before { UserDefaults.standard.set(before, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try await body()
    }

    @Test func aSourceThatIsGoneFallsBackToAll() async throws {
        try await keepingSelection {
            let views = Views(store: try InfluxStore.inMemory())
            views.selectedID = SavedView.sourceViewID(rss.id)
            views.dropMissingSlice(sources: [rss, other])
            #expect(views.selectedID == SavedView.sourceViewID(rss.id))
            views.dropMissingSlice(sources: [other])
            #expect(views.selectedID == SavedView.allID)
        }
    }

    @Test func removingTheLastSourceLeavesItsServiceToo() async throws {
        try await keepingSelection {
            let views = Views(store: try InfluxStore.inMemory())
            views.selectedID = SavedView.serviceViewID(.rss)
            views.dropMissingSlice(sources: [other])
            #expect(views.selectedID == SavedView.serviceViewID(.rss), "another RSS feed keeps the service")
            views.dropMissingSlice(sources: [])
            #expect(views.selectedID == SavedView.allID)
        }
    }

    @Test func aLaterChoiceWinsOverASliceStillStarting() async throws {
        try await keepingSelection {
            let store = try InfluxStore.inMemory()
            try await store.save(sources: [rss])
            let views = Views(store: store)
            views.selectedID = SavedView.allID
            views.select(SavedView.sourceViewID(rss.id))
            views.select(SavedView.bookmarksID)
            // Long enough for the slice to have started.
            try await Task.sleep(for: .milliseconds(300))
            #expect(views.selectedID == SavedView.bookmarksID)

            views.select(SavedView.sourceViewID(rss.id))
            for _ in 0..<50 where views.selectedID != SavedView.sourceViewID(rss.id) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(views.selectedID == SavedView.sourceViewID(rss.id))
        }
    }
}
