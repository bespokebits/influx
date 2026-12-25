import Foundation
import GRDB
import Testing
@testable import InfluxKit

// A rich feed's post has Influx's own bookmark, kept and synced as an
// article's is (ADR 0018, 0031): its row's one action, shown in Bookmarks,
// kept past the retention window while it lasts, and on every device.

private let now = RichFixtures.now
private let day: TimeInterval = 24 * 60 * 60
private let rich = RichFixtures.source(.post)
private let mastodon = MastodonMapper.homeSource(accountID: "@reader@example.social", colorIndex: 2)

private func richKey(_ n: Int) -> String {
    "sammy-post:example.com:urn:uuid:0193a1b2-0000-7000-8000-\(String(format: "%012d", n))"
}

/// A rich post as the store keeps one: no viewer state.
private func richPost(_ n: Int, at offset: TimeInterval = 0) -> Item {
    Item(sourceID: rich.id, remoteID: "urn:uuid:7bba3b0c-0000-8000-8000-\(String(format: "%012d", n))", kind: .post, mergeKey: richKey(n),
         authorName: "Example Author", authorHandle: "", body: "Rich post \(n)", url: "https://www.example.com/author/posts/\(n)",
         publishedAt: now.addingTimeInterval(offset), fetchedAt: now.addingTimeInterval(offset))
}

private func nativePost() -> Item {
    Item(sourceID: mastodon.id, remoteID: "1", kind: .post, mergeKey: "https://example.social/users/ada/statuses/1",
         authorName: "Ada", authorHandle: "@ada@example.social", body: "Native", url: "https://example.social/@ada/1",
         publishedAt: now, fetchedAt: now, viewer: Item.Viewer())
}

private func store() async throws -> InfluxStore {
    let store = try InfluxStore.inMemory()
    try await store.save(sources: [rich, mastodon], at: now)
    return store
}

@Suite struct RichPostBookmarks {
    @Test func aRichPostsOnlyActionIsInfluxsOwnBookmark() async throws {
        let store = try await store()
        try await store.insert([richPost(1), nativePost()])
        let rows = try await store.rows()
        let row = try #require(rows.first { $0.sourceID == rich.id })
        #expect(row.isRich && row.keepsOwnBookmark)
        #expect(row.viewer == Item.Viewer())
        let native = try #require(rows.first { $0.sourceID == mastodon.id })
        #expect(!native.keepsOwnBookmark)

        #expect(try await store.keepsOwnBookmark(richPost(1)))
        #expect(try await !store.keepsOwnBookmark(nativePost()))
    }

    @Test func aBookmarkedRichPostIsInBookmarksAndKeptUntilTheBookmarkGoes() async throws {
        let store = try await store()
        try await store.insert([richPost(1, at: -8 * day), richPost(2, at: -8 * day)])

        #expect(try await store.toggleOwnBookmark(mergeKey: richKey(1), at: now))
        let bookmarks = try await store.rows(inView: SavedView.bookmarksID)
        #expect(bookmarks.map(\.mergeKey) == [richKey(1)])
        #expect(bookmarks.first?.viewer == Item.Viewer(bookmarked: true))
        // Posts go after 7 days, but not a bookmarked one.
        #expect(try await store.prune(now: now) == 1)
        #expect(try await store.rows().map(\.mergeKey) == [richKey(1)])

        #expect(try await !store.toggleOwnBookmark(mergeKey: richKey(1), at: now))
        #expect(try await store.rows(inView: SavedView.bookmarksID).isEmpty)
        #expect(try await store.prune(now: now) == 1)
        #expect(try await store.rows().isEmpty)
    }

    /// What Bookmarks to Sammy Inbox checks before each send.
    @Test func theInboxSeesARichPostsOwnBookmark() async throws {
        let store = try await store()
        try await store.insert([richPost(1)])
        #expect(try await store.isBookmarked(mergeKey: richKey(1), kind: .post) == nil)
        try await store.toggleOwnBookmark(mergeKey: richKey(1), at: now)
        #expect(try await store.isBookmarked(mergeKey: richKey(1), kind: .post) == true)
        try await store.toggleOwnBookmark(mergeKey: richKey(1), at: now)
        #expect(try await store.isBookmarked(mergeKey: richKey(1), kind: .post) == false)
    }

    /// A thread view offers the bookmark on a rich post only when the store
    /// holds it, so Bookmarks can show it.
    @Test func aThreadPostHasItsOwnBookmarkOnlyWhenStored() async throws {
        let store = try await store()
        try await store.insert([richPost(1), nativePost()])
        #expect(try await store.ownBookmark(of: richPost(1)) == Item.Viewer())
        try await store.toggleOwnBookmark(mergeKey: richKey(1), at: now)
        #expect(try await store.ownBookmark(of: richPost(1)) == Item.Viewer(bookmarked: true))
        // Only in the thread: no bookmark to show anywhere.
        #expect(try await store.ownBookmark(of: richPost(2)) == nil)
        // A Mastodon post's bookmark is its service's.
        #expect(try await store.ownBookmark(of: nativePost()) == nil)
        // A rich thread post joined to a stored Mastodon copy, with no rich
        // copy stored: Bookmarks would show the Mastodon copy, so the own
        // bookmark couldn't be removed there.
        var joined = richPost(3)
        joined.mergeKey = nativePost().mergeKey
        #expect(try await store.ownBookmark(of: joined) == nil)
    }

    /// A thread asks for the own bookmark only of posts with no viewer
    /// state, so a stored rich post must never take the state of the copies
    /// from other services that share its key.
    @Test func aRichPostNeverTakesAnotherCopysViewerState() async throws {
        let store = try await store()
        var native = nativePost()
        native.viewer = Item.Viewer(liked: true)
        try await store.insert([native])
        var joined = richPost(1)
        joined.mergeKey = native.mergeKey
        try await store.insert([joined])
        // Fetched again, and acted on.
        native.fetchedAt = now.addingTimeInterval(60)
        try await store.insert([native])
        try await store.setViewer(Item.Viewer(liked: true, bookmarked: true), mergeKey: native.mergeKey, sourceID: mastodon.id,
                                  at: now.addingTimeInterval(120))

        let copies = try await store.writer.read { try Item.filter(Column("mergeKey") == nativePost().mergeKey).fetchAll($0) }
        try #require(copies.count == 2)
        let kept = try #require(copies.first { $0.sourceID == rich.id })
        #expect(kept.viewer == nil)
        #expect(copies.first { $0.sourceID == mastodon.id }?.viewer == Item.Viewer(liked: true, bookmarked: true))
        #expect(try await store.ownBookmark(of: kept) == Item.Viewer())
    }
}
