import Foundation
import Testing
@testable import InfluxKit

@Suite struct EmptyFirstFetch {
    private let now = Date(timeIntervalSince1970: 1_793_000_000)
    private let home = Source(id: "home", kind: .mastodonHome, title: "Home", colorIndex: 1)

    private func post(_ id: String) -> Item {
        Item(sourceID: home.id, remoteID: id, kind: .post, mergeKey: "social/\(id)", authorName: "Friend", authorHandle: "@friend",
             body: id, publishedAt: now, fetchedAt: now)
    }

    /// A new account's timeline is empty when its stream opens. The first
    /// fetch has been made all the same, so what the stream brings shows.
    @Test func aStreamAddsTheFirstPostsAfterAnEmptyFetch() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home])
        let request = FetchRequest(direction: .newer, cursor: nil, notBefore: now.addingTimeInterval(-86_400), now: now)
        _ = try await store.record(FetchedPage(items: [], newer: nil, older: nil), for: request, sourceID: home.id)
        let outcome = try await Refresher(store: store).recordStreamed([post("1")], for: home, now: now) { _ in Cursor(rawValue: "1") }
        #expect(outcome == .stored(newItems: 1))
        #expect(try await store.rows().map(\.body) == ["1"])
    }

    /// The service may hold older posts that it never streams, such as those
    /// of someone just followed. The next fetch still asks for the newest
    /// page, and it says where paging back starts.
    @Test func theNextFetchIsStillTheFirst() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home])
        let refresher = Refresher(store: store)
        let request = Refresher.request(for: home, direction: .newer, cursor: nil, now: now)
        _ = try await refresher.record(FetchedPage(items: [], newer: nil, older: nil), for: home, request: request)
        _ = try await refresher.recordStreamed([post("5")], for: home, now: now) { _ in Cursor(rawValue: "5") }
        var state = try #require(try await store.fetchState(sourceID: home.id))
        #expect(state.newerCursor == nil && !state.hasFetchedItems)

        let page = FetchedPage(items: [post("5"), post("4"), post("3")], newer: Cursor(rawValue: "5"), older: Cursor(rawValue: "3"))
        #expect(try await refresher.record(page, for: home, request: request) == 2)
        state = try #require(try await store.fetchState(sourceID: home.id))
        #expect(state.newerCursor == Cursor(rawValue: "5") && state.olderCursor == Cursor(rawValue: "3"))
        #expect(state.hasFetchedItems && !state.reachedOldest)
        #expect(try await store.rows().count == 3)
    }

    /// The reader may already be looking at other sources' rows. What the
    /// stream brings is new to them whatever its date, so it lands below the
    /// last row they see, as from any other source.
    @Test func aStreamsFirstPostsLandBelowTheScreen() async throws {
        let store = try InfluxStore.inMemory()
        let other = Source(id: "feed", kind: .rss, title: "Feed", colorIndex: 2)
        try await store.save(sources: [home, other])
        try await store.insert([Item(sourceID: other.id, remoteID: "a", kind: .article, mergeKey: "https://example.com/a",
                                     authorName: "Feed", authorHandle: "example.com", body: "seen", publishedAt: now, fetchedAt: now)])
        let request = Refresher.request(for: home, direction: .newer, cursor: nil, now: now)
        _ = try await store.record(FetchedPage(items: [], newer: nil, older: nil), for: request, sourceID: home.id)

        let screen = store.timelineOnScreen(viewID: SavedView.allID)
        screen.show(downTo: now)
        var late = post("late")
        late.publishedAt = now.addingTimeInterval(-600)
        late.sortDate = late.publishedAt
        _ = try await Refresher(store: store).recordStreamed([late], for: home, now: now.addingTimeInterval(5)) { _ in Cursor(rawValue: "1") }
        #expect(try await store.rows().map(\.body) == ["seen", "late"])
        screen.close()
    }

    @Test func aStreamStillWaitsForAFirstFetchThatFailed() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home])
        try await store.recordFailure(.offline, sourceID: home.id)
        let outcome = try await Refresher(store: store).recordStreamed([post("1")], for: home, now: now) { $0 }
        #expect(outcome == .notFetchedYet)
    }
}
