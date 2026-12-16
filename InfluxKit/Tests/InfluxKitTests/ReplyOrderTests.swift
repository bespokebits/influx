import Foundation
import Testing
@testable import InfluxKit

/// Threads whose posts share a timestamp, or arrive with small timestamp
/// inversions, stay in parent-before-reply order in the oldest-first
/// timeline (influx-dev#362).
@Suite struct ReplyOrderTests {
    private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
    private let mastodonHome = Source(
        id: "mastodon:@reader@example.social:home",
        kind: .mastodonHome,
        accountID: "@reader@example.social",
        title: "Home",
        colorIndex: 0
    )
    private let mastodonList = Source(
        id: "mastodon:@reader@example.social:list:1",
        kind: .mastodonList,
        accountID: "@reader@example.social",
        title: "Friends",
        colorIndex: 1
    )
    private let blueskyHome = Source(
        id: "bluesky:did:plc:reader:following",
        kind: .blueskyFollowing,
        accountID: "did:plc:reader",
        title: "Following",
        colorIndex: 2
    )
    private let sammyFeed = Source(
        id: "sammy:@reader@example.com:feed:1",
        kind: .sammyFeed,
        accountID: "@reader@example.com",
        title: "Posts",
        colorIndex: 3,
        itemKind: .post
    )

    private func store() async throws -> InfluxStore {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [mastodonHome, mastodonList, blueskyHome, sammyFeed])
        return store
    }

    private func refresh(_ store: InfluxStore, source: Source, _ items: [Item], at now: Date) async throws {
        let state = try await store.fetchState(sourceID: source.id)
        let request = FetchRequest(direction: .newer, cursor: state?.newerCursor, notBefore: now.addingTimeInterval(-7 * 86_400), now: now)
        let page = FetchedPage(items: items, newer: Cursor(rawValue: "n\(now.timeIntervalSince1970)"), older: Cursor(rawValue: "o"))
        _ = try await store.record(page, for: request, sourceID: source.id)
    }

    private func mastodonStatusJSON(id: String, uri: String, createdAt: String, body: String, inReplyToId: String? = nil,
                                    inReplyToAccountId: String? = nil) -> String {
        let replyID = inReplyToId.map { "\"\($0)\"" } ?? "null"
        let replyAccount = inReplyToAccountId.map { "\"\($0)\"" } ?? "null"
        return """
        {
          "id": "\(id)",
          "uri": "\(uri)",
          "url": "\(uri)",
          "created_at": "\(createdAt)",
          "account": {
            "id": "42",
            "acct": "author@threads.example",
            "username": "author",
            "display_name": "Author"
          },
          "content": "<p>\(body)</p>",
          "spoiler_text": "",
          "in_reply_to_id": \(replyID),
          "in_reply_to_account_id": \(replyAccount),
          "mentions": [],
          "media_attachments": []
        }
        """
    }

    @Test func sameSecondFediverseThreadWithReversedURIsStaysParentBeforeReply() async throws {
        let store = try await store()
        let json = """
        [
          \(mastodonStatusJSON(
            id: "117724266349309830",
            uri: "https://threads.example/ap/users/1/post/17800000000000001/",
            createdAt: "2026-12-03T20:13:27.000Z",
            body: "Second post in the thread",
            inReplyToId: "117724266349309831",
            inReplyToAccountId: "42"
          )),
          \(mastodonStatusJSON(
            id: "117724266349309831",
            uri: "https://threads.example/ap/users/1/post/18480711028140016/",
            createdAt: "2026-12-03T20:13:27.000Z",
            body: "First post in the thread"
          ))
        ]
        """
        let statuses = try Mastodon.decoder().decode([Mastodon.Status].self, from: Data(json.utf8))
        let fetched = Date(timeIntervalSince1970: 1_796_337_056)
        let items = MastodonMapper.items(from: statuses, source: mastodonHome.id, instanceHost: "example.social", fetchedAt: fetched)
        #expect(items[0].replyToKey == "mastodon:example.social:117724266349309831")
        #expect(items[1].replyToKey == nil)

        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["First post in the thread", "Second post in the thread"])
        #expect(rows[1].sortDate == rows[0].sortDate.addingTimeInterval(0.001))
        // The 1 ms separation never triggers the late-row arrow.
        #expect(rows[0].receivedAt == nil)
        #expect(rows[1].receivedAt == nil)
        // The nudged reply offers its position to iCloud so other devices agree.
        let offered = try await store.pendingSyncChanges().filter { $0.type == .timelinePosition }.map(\.name)
        #expect(offered == [SyncRecord.name(type: .timelinePosition, key: rows[1].mergeKey)])
    }

    @Test func multiPostThreadChainStaysInOrderEvenWithReversedIDsAndMergeKeys() async throws {
        let store = try await store()
        let items = [
            Item(sourceID: mastodonHome.id, remoteID: "100", kind: .post, mergeKey: "https://threads.example/post/a",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Part 3",
                 publishedAt: t0, fetchedAt: t0 + 10, replyToHandle: "@author@threads.example",
                 replyToKey: "mastodon:example.social:200", actionRef: "100"),
            Item(sourceID: mastodonHome.id, remoteID: "200", kind: .post, mergeKey: "https://threads.example/post/b",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Part 2",
                 publishedAt: t0, fetchedAt: t0 + 10, replyToHandle: "@author@threads.example",
                 replyToKey: "mastodon:example.social:300", actionRef: "200"),
            Item(sourceID: mastodonHome.id, remoteID: "300", kind: .post, mergeKey: "https://threads.example/post/c",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Part 1",
                 publishedAt: t0, fetchedAt: t0 + 10, actionRef: "300"),
        ]
        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Part 1", "Part 2", "Part 3"])
        #expect(rows[0].sortDate == t0)
        #expect(rows[1].sortDate == t0.addingTimeInterval(0.001))
        #expect(rows[2].sortDate == t0.addingTimeInterval(0.002))
    }

    @Test func lateThreadHeldBelowTheLineKeepsParentBeforeReplyAndAdvancesSpacing() async throws {
        let store = try await store()
        // Establish the source and advance the reader's marker past t0.
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "10", kind: .post, mergeKey: "https://example.social/10",
                 authorName: "Reader", authorHandle: "@reader@example.social", body: "Anchor",
                 publishedAt: t0 + 600, fetchedAt: t0 + 610, actionRef: "10"),
        ], at: t0 + 610)
        let anchor = try #require(try await store.rows().first)
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (anchor.sortDate, anchor.mergeKey)))

        // Late thread arrives together with reply having a smaller remoteID and mergeKey,
        // followed by an unrelated late post at a slightly later publish time.
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "20", kind: .post, mergeKey: "https://threads.example/post/100",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Reply",
                 publishedAt: t0 + 100, fetchedAt: t0 + 700, replyToHandle: "@author@threads.example",
                 replyToKey: "mastodon:example.social:21", actionRef: "20"),
            Item(sourceID: mastodonHome.id, remoteID: "21", kind: .post, mergeKey: "https://threads.example/post/999",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Parent",
                 publishedAt: t0 + 100, fetchedAt: t0 + 700, actionRef: "21"),
            Item(sourceID: mastodonHome.id, remoteID: "22", kind: .post, mergeKey: "https://example.social/22",
                 authorName: "Other", authorHandle: "@other@example.social", body: "After",
                 publishedAt: t0 + 200, fetchedAt: t0 + 700, actionRef: "22"),
        ], at: t0 + 700)

        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Anchor", "Parent", "Reply", "After"])
        #expect(rows[1].sortDate == anchor.sortDate.addingTimeInterval(0.001))
        #expect(rows[2].sortDate == anchor.sortDate.addingTimeInterval(0.002))
        #expect(rows[3].sortDate == anchor.sortDate.addingTimeInterval(0.003))
        #expect(try await store.rowHistory(mergeKey: rows[1].mergeKey).events.first?.how == .belowLine)
        #expect(try await store.rowHistory(mergeKey: rows[2].mergeKey).events.first?.how == .belowLine)
    }

    @Test func replyArrivingInALaterBatchFollowsItsStoredParentAcrossSourcesOnSameInstance() async throws {
        let store = try await store()
        try await store.insert([
            Item(sourceID: mastodonHome.id, remoteID: "501", kind: .post, mergeKey: "https://threads.example/post/z",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Parent",
                 publishedAt: t0, fetchedAt: t0 + 5, actionRef: "501"),
        ])
        // Reply arrives in a second fetch from a list on the same Mastodon instance.
        try await store.insert([
            Item(sourceID: mastodonList.id, remoteID: "500", kind: .post, mergeKey: "https://threads.example/post/a",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Reply",
                 publishedAt: t0, fetchedAt: t0 + 10, replyToHandle: "@author@threads.example",
                 replyToKey: "mastodon:example.social:501", actionRef: "500"),
        ])

        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Parent", "Reply"])
        #expect(rows[1].sortDate == t0.addingTimeInterval(0.001))
    }

    @Test func lateReplyInNextBatchFollowsParentAlreadyHeldBelowTheLine() async throws {
        let store = try await store()
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "10", kind: .post, mergeKey: "https://example.social/10",
                 authorName: "Reader", authorHandle: "@reader@example.social", body: "Anchor",
                 publishedAt: t0 + 600, fetchedAt: t0 + 610, actionRef: "10"),
        ], at: t0 + 610)
        let anchor = try #require(try await store.rows().first)
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (anchor.sortDate, anchor.mergeKey)))

        // Batch 1 brings the parent late (placed at anchor + 1 ms).
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "21", kind: .post, mergeKey: "https://threads.example/post/999",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Parent",
                 publishedAt: t0 + 100, fetchedAt: t0 + 700, actionRef: "21"),
        ], at: t0 + 700)

        // Batch 2 brings the reply (smaller mergeKey) and another late post while the line hasn't moved.
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "20", kind: .post, mergeKey: "https://threads.example/post/100",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Reply",
                 publishedAt: t0 + 100, fetchedAt: t0 + 720, replyToHandle: "@author@threads.example",
                 replyToKey: "mastodon:example.social:21", actionRef: "20"),
            Item(sourceID: mastodonHome.id, remoteID: "22", kind: .post, mergeKey: "https://example.social/22",
                 authorName: "Other", authorHandle: "@other@example.social", body: "After",
                 publishedAt: t0 + 200, fetchedAt: t0 + 720, actionRef: "22"),
        ], at: t0 + 720)

        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Anchor", "Parent", "Reply", "After"])
        #expect(rows[1].sortDate == anchor.sortDate.addingTimeInterval(0.001))
        #expect(rows[2].sortDate == anchor.sortDate.addingTimeInterval(0.002))
        #expect(rows[3].sortDate == anchor.sortDate.addingTimeInterval(0.003))
    }

    @Test func parentArrivingAfterUnreadReplyPlacesBeforeItWithoutCrossingTheLine() async throws {
        let store = try await store()
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "1", kind: .post, mergeKey: "https://example.social/1",
                 authorName: "Reader", authorHandle: "@reader@example.social", body: "Earlier",
                 publishedAt: t0 - 300, fetchedAt: t0 - 290, actionRef: "1"),
        ], at: t0 - 290)
        let earlier = try #require(try await store.rows().first)
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (earlier.sortDate, earlier.mergeKey)))

        // Federation delivers the reply first while the reader is still back at Earlier.
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "20", kind: .post, mergeKey: "https://threads.example/post/100",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Reply",
                 publishedAt: t0, fetchedAt: t0 + 2, replyToHandle: "@author@threads.example",
                 replyToKey: "mastodon:example.social:21", actionRef: "20"),
        ], at: t0 + 2)

        // Parent arrives a second later: still below the reader's line, so it lands 1 ms before Reply.
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "21", kind: .post, mergeKey: "https://threads.example/post/999",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Parent",
                 publishedAt: t0, fetchedAt: t0 + 3, actionRef: "21"),
        ], at: t0 + 3)

        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Earlier", "Parent", "Reply"])
        #expect(rows[1].sortDate == t0.addingTimeInterval(-0.001))
        #expect(rows[2].sortDate == t0)
    }

    @Test func parentArrivingAfterOnScreenReplyNeverInsertsAboveTheLine() async throws {
        let store = try await store()
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "20", kind: .post, mergeKey: "https://threads.example/post/100",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Reply",
                 publishedAt: t0, fetchedAt: t0 + 2, replyToHandle: "@author@threads.example",
                 replyToKey: "mastodon:example.social:21", actionRef: "20"),
        ], at: t0 + 2)
        // Reader is already viewing Reply on screen.
        let screen = store.timelineOnScreen(viewID: SavedView.allID)
        screen.show(downTo: t0)
        defer { screen.close() }

        // Parent arrives late: ADR 0041 forbids inserting above the viewport, so it lands below Reply.
        try await refresh(store, source: mastodonHome, [
            Item(sourceID: mastodonHome.id, remoteID: "21", kind: .post, mergeKey: "https://threads.example/post/999",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Parent",
                 publishedAt: t0, fetchedAt: t0 + 3, actionRef: "21"),
        ], at: t0 + 3)

        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Reply", "Parent"])
        #expect(rows[1].sortDate == t0.addingTimeInterval(0.001))
    }

    @Test func blueskyThreadWithInvertedIndexedAtStaysParentBeforeReply() async throws {
        let store = try await store()
        let json = """
        {"feed": [
          {
            "post": {
              "uri": "at://did:plc:alice/app.bsky.feed.post/3aaa0001",
              "cid": "cid2",
              "author": {"did": "did:plc:alice", "handle": "alice.example.com", "displayName": "Alice"},
              "record": {
                "text": "Part 2",
                "createdAt": "2026-12-03T20:13:27.002Z",
                "reply": {
                  "root": {"uri": "at://did:plc:alice/app.bsky.feed.post/3zzz9999", "cid": "cid1"},
                  "parent": {"uri": "at://did:plc:alice/app.bsky.feed.post/3zzz9999", "cid": "cid1"}
                }
              },
              "indexedAt": "2026-12-03T20:13:27.400Z"
            }
          },
          {
            "post": {
              "uri": "at://did:plc:alice/app.bsky.feed.post/3zzz9999",
              "cid": "cid1",
              "author": {"did": "did:plc:alice", "handle": "alice.example.com", "displayName": "Alice"},
              "record": {
                "text": "Part 1",
                "createdAt": "2026-12-03T20:13:27.001Z"
              },
              "indexedAt": "2026-12-03T20:13:27.405Z"
            }
          }
        ]}
        """
        let page = try JSONDecoder().decode(FeedPage.self, from: Data(json.utf8))
        let fetched = Date(timeIntervalSince1970: 1_796_337_056)
        let items = BlueskyMapping.items(page, sourceID: blueskyHome.id, fetchedAt: fetched)
        #expect(items[0].replyToKey == "at://did:plc:alice/app.bsky.feed.post/3zzz9999")
        #expect(items[1].replyToKey == nil)

        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Part 1", "Part 2"])
        #expect(rows[1].sortDate == rows[0].sortDate.addingTimeInterval(0.001))
    }

    @Test func boostedParentDoesNotDragUnboostedReplyForward() async throws {
        let store = try await store()
        let items = [
            Item(sourceID: mastodonHome.id, remoteID: "900", kind: .post, mergeKey: "https://example.social/parent",
                 authorName: "Alice", authorHandle: "@alice@example.social", body: "Parent",
                 publishedAt: t0, fetchedAt: t0 + 3_700, sortDate: t0 + 3_600,
                 boostedBy: "Bob", boostedByID: "https://example.social/users/bob", actionRef: "100"),
            Item(sourceID: mastodonHome.id, remoteID: "101", kind: .post, mergeKey: "https://example.social/reply",
                 authorName: "Carol", authorHandle: "@carol@example.social", body: "Unboosted reply",
                 publishedAt: t0 + 60, fetchedAt: t0 + 3_700, sortDate: t0 + 60,
                 replyToHandle: "@alice@example.social", replyToKey: "mastodon:example.social:100", actionRef: "101"),
        ]
        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Unboosted reply", "Parent"])
        #expect(rows[0].sortDate == t0 + 60)
        #expect(rows[1].sortDate == t0 + 3_600)
    }

    @Test func boostedThreadAtSameSecondStaysParentBeforeReply() async throws {
        let store = try await store()
        let items = [
            Item(sourceID: mastodonHome.id, remoteID: "900", kind: .post, mergeKey: "https://threads.example/post/a",
                 authorName: "Alice", authorHandle: "@alice@threads.example", body: "Boosted reply",
                 publishedAt: t0, fetchedAt: t0 + 100, sortDate: t0 + 60,
                 boostedBy: "Bob", boostedByID: "https://example.social/users/bob",
                 replyToHandle: "@alice@threads.example", replyToKey: "mastodon:example.social:100", actionRef: "101"),
            Item(sourceID: mastodonHome.id, remoteID: "901", kind: .post, mergeKey: "https://threads.example/post/z",
                 authorName: "Alice", authorHandle: "@alice@threads.example", body: "Boosted parent",
                 publishedAt: t0, fetchedAt: t0 + 100, sortDate: t0 + 60,
                 boostedBy: "Bob", boostedByID: "https://example.social/users/bob", actionRef: "100"),
        ]
        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Boosted parent", "Boosted reply"])
        #expect(rows[1].sortDate == rows[0].sortDate.addingTimeInterval(0.001))
    }

    @Test func independentBoostsByDifferentAccountsOrHoursApartStayOldestFirst() async throws {
        let store = try await store()
        let items = [
            // Carol boosts the reply at +10 min; Bob boosts the parent 3 hours later.
            Item(sourceID: mastodonHome.id, remoteID: "900", kind: .post, mergeKey: "https://threads.example/post/a",
                 authorName: "Alice", authorHandle: "@alice@threads.example", body: "Earlier reply boost",
                 publishedAt: t0, fetchedAt: t0 + 11_000, sortDate: t0 + 600,
                 boostedBy: "Carol", boostedByID: "https://example.social/users/carol",
                 replyToHandle: "@alice@threads.example", replyToKey: "mastodon:example.social:100", actionRef: "101"),
            Item(sourceID: mastodonHome.id, remoteID: "901", kind: .post, mergeKey: "https://threads.example/post/z",
                 authorName: "Alice", authorHandle: "@alice@threads.example", body: "Later parent boost",
                 publishedAt: t0, fetchedAt: t0 + 11_000, sortDate: t0 + 10_800,
                 boostedBy: "Bob", boostedByID: "https://example.social/users/bob", actionRef: "100"),
            // Even the same booster boosting a reply at +20 min and the parent 2 hours later stays oldest-first.
            Item(sourceID: mastodonHome.id, remoteID: "902", kind: .post, mergeKey: "https://threads.example/post/c",
                 authorName: "Dan", authorHandle: "@dan@threads.example", body: "Same-booster earlier reply",
                 publishedAt: t0, fetchedAt: t0 + 11_000, sortDate: t0 + 1_200,
                 boostedBy: "Bob", boostedByID: "https://example.social/users/bob",
                 replyToHandle: "@dan@threads.example", replyToKey: "mastodon:example.social:200", actionRef: "201"),
            Item(sourceID: mastodonHome.id, remoteID: "903", kind: .post, mergeKey: "https://threads.example/post/d",
                 authorName: "Dan", authorHandle: "@dan@threads.example", body: "Same-booster later parent",
                 publishedAt: t0, fetchedAt: t0 + 11_000, sortDate: t0 + 7_200,
                 boostedBy: "Bob", boostedByID: "https://example.social/users/bob", actionRef: "200"),
        ]
        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.map(\.body) == [
            "Earlier reply boost",
            "Same-booster earlier reply",
            "Same-booster later parent",
            "Later parent boost",
        ])
        #expect(rows[0].sortDate == t0 + 600)
        #expect(rows[1].sortDate == t0 + 1_200)
        #expect(rows[2].sortDate == t0 + 7_200)
        #expect(rows[3].sortDate == t0 + 10_800)
    }

    @Test func sammyRichTwoPostThreadAtSameSecondStaysRootBeforeReply() async throws {
        let store = try await store()
        let items = [
            Item(sourceID: sammyFeed.id, remoteID: "urn:uuid:00000000-0000-4000-8000-000000000001", kind: .post,
                 mergeKey: "sammy-post:example.com:urn:uuid:00000000-0000-4000-8000-000000000001",
                 authorName: "Author", authorHandle: "@author", body: "Thread reply",
                 publishedAt: t0, fetchedAt: t0 + 10, replyToHandle: "@author", actionRef: "thread:abc"),
            Item(sourceID: sammyFeed.id, remoteID: "urn:uuid:ffffffff-ffff-4000-8000-ffffffffffff", kind: .post,
                 mergeKey: "sammy-post:example.com:urn:uuid:ffffffff-ffff-4000-8000-ffffffffffff",
                 authorName: "Author", authorHandle: "@author", body: "Thread root",
                 publishedAt: t0, fetchedAt: t0 + 10, actionRef: "thread:abc"),
        ]
        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Thread root", "Thread reply"])
        #expect(rows[1].sortDate == t0.addingTimeInterval(0.001))
    }

    // Per-feed IDs sort parent first, canonical IDs sort reply first, and
    // each thread ref opens a different focus. All three times are equal.
    private func richThread() throws -> RichFeedPage {
        let data = try RichFixtures.page("rich-feed-page-attribution.json") { page in
            let ids = (1...3).map { "urn:uuid:00000000-0000-4000-8000-00000000000\($0)" }
            page["items"] = (0...2).reversed().map { index -> [String: Any] in
                var post: [String: Any] = [
                    "id": ids[index], "canonicalId": ids[2 - index], "classification": ["kind": "post"],
                    "url": "https://example.com/posts/\(index)", "author": ["name": "Author", "handle": "@author"],
                    "text": "Part \(index)", "publishedAt": "2026-11-02T12:30:00Z", "thread": ["ref": "focus\(index)"],
                ]
                if index > 0 { post["extensions"] = ["reply-to-canonical-id": ids[3 - index]] }
                if index == 1 { post["replyTo"] = ["handle": "@author"] }
                return post
            }
        }
        return try RichFeedPage.decode(data, feedID: RichFixtures.richFeedID, feedURL: URL(string: RichFixtures.richFeedURL)!)
    }

    @Test func richRepliesWithDistinctFocusesFollowTheirDirectParents() async throws {
        let page = try richThread()
        let items = RichFeedMapper.items(from: page, source: sammyFeed, fetchedAt: RichFixtures.now)
        try #require(items.count == 3)
        #expect(items.map(\.actionRef) == ["thread:focus2", "thread:focus1", "thread:focus0"])
        #expect(items[0].replyToHandle == nil)
        #expect(items[0].replyToKey == items[1].mergeKey)
        #expect(items[1].replyToKey == items[2].mergeKey)
        #expect(items[2].replyToKey == nil)
        let identities = RichFeedMapper.identities(from: page, source: sammyFeed)
        for batches in [[items], [[items[2]], [items[0], items[1]]], [[items[0]], [items[1]], [items[2]]]] {
            let store = try await store()
            for batch in batches { try await store.insert(batch, identities: identities) }
            let rows = try await store.rows()
            #expect(rows.map(\.body) == ["Part 0", "Part 1", "Part 2"])
        }
        var other = sammyFeed
        other.accountID = "reader@other.example.com"
        let mapped = RichFeedMapper.items(from: page, source: other, fetchedAt: RichFixtures.now)
        #expect(mapped[1].replyToKey == mapped[2].mergeKey)
        #expect(mapped[1].replyToKey != items[2].mergeKey)
        other.accountID = nil
        #expect(RichFeedMapper.items(from: page, source: other, fetchedAt: RichFixtures.now)[1].replyToKey == nil)
    }

    @Test func unusableRichParentHintKeepsThePostAndReplyHandle() throws {
        let alias = "urn:uuid:00000000-0000-4000-8000-000000000007"
        let raw = try RichFixtures.object("rich-feed-page-attribution.json")
        let post = try #require((raw["items"] as? [[String: Any]])?.first)
        let own = try #require(post["canonicalId"] as? String)
        let hints: [Any] = [7, ["other": 1], ["reply-to-canonical-id": 5], ["reply-to-canonical-id": "bad"],
                            ["reply-to-canonical-id": own], ["reply-to-canonical-id": alias]]
        let data = try RichFixtures.page("rich-feed-page-attribution.json") { page in
            page["items"] = hints.map { hint in
                var item = post
                item["aliases"] = [alias]
                item["extensions"] = hint
                return item
            }
        }
        let page = try RichFeedPage.decode(data, feedID: RichFixtures.richFeedID, feedURL: URL(string: RichFixtures.richFeedURL)!)
        let items = RichFeedMapper.items(from: page, source: sammyFeed, fetchedAt: RichFixtures.now)
        #expect(items.count == hints.count)
        #expect(items.allSatisfy { $0.replyToKey == nil && $0.replyToHandle == "@another_author" })
    }

    @Test func replyCycleTerminatesAndKeepsAllPosts() async throws {
        let store = try await store()
        let items = [
            Item(sourceID: blueskyHome.id, remoteID: "at://did:plc:a/app.bsky.feed.post/1", kind: .post,
                 mergeKey: "at://did:plc:a/app.bsky.feed.post/1",
                 authorName: "A", authorHandle: "@a.example.com", body: "One",
                 publishedAt: t0, fetchedAt: t0 + 10, replyToKey: "at://did:plc:a/app.bsky.feed.post/2"),
            Item(sourceID: blueskyHome.id, remoteID: "at://did:plc:a/app.bsky.feed.post/2", kind: .post,
                 mergeKey: "at://did:plc:a/app.bsky.feed.post/2",
                 authorName: "A", authorHandle: "@a.example.com", body: "Two",
                 publishedAt: t0, fetchedAt: t0 + 10, replyToKey: "at://did:plc:a/app.bsky.feed.post/1"),
        ]
        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.count == 2)
        #expect(Set(rows.map(\.body)) == ["One", "Two"])
    }

    @Test func syncedICloudPositionWinsOverReplyOrder() async throws {
        let store = try await store()
        let replyKey = "at://did:plc:alice/app.bsky.feed.post/3aaa0001"
        let parentKey = "at://did:plc:alice/app.bsky.feed.post/3zzz9999"
        let syncedDate = t0.addingTimeInterval(-5)
        let payload = try SyncCoding.encode(TimelinePositionPayload(mergeKey: replyKey, sortDate: syncedDate, placedAt: t0), for: .timelinePosition)
        _ = try await store.mergeSyncRecords([
            FetchedSyncRecord(record: SyncRecord(type: .timelinePosition, key: replyKey, payload: payload), systemFields: Data()),
        ])

        try await store.insert([
            Item(sourceID: blueskyHome.id, remoteID: parentKey, kind: .post, mergeKey: parentKey,
                 authorName: "Alice", authorHandle: "@alice.example.com", body: "Parent",
                 publishedAt: t0, fetchedAt: t0 + 10),
            Item(sourceID: blueskyHome.id, remoteID: replyKey, kind: .post, mergeKey: replyKey,
                 authorName: "Alice", authorHandle: "@alice.example.com", body: "Reply",
                 publishedAt: t0, fetchedAt: t0 + 10, replyToKey: parentKey),
        ])

        let rows = try await store.rows()
        #expect(rows.first { $0.mergeKey == replyKey }?.sortDate == syncedDate)
    }

    @Test func refetchedPreUpgradeReplyBackfillsReplyToKeyForLaterParent() async throws {
        let store = try await store()
        // Reply stored before migration v30 has no replyToKey.
        try await store.insert([
            Item(sourceID: mastodonHome.id, remoteID: "20", kind: .post, mergeKey: "https://threads.example/post/100",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Reply",
                 publishedAt: t0, fetchedAt: t0 + 2, replyToHandle: "@author@threads.example", actionRef: "20"),
        ])
        // Refetching the reply after upgrade backfills its replyToKey, allowing
        // the parent (arriving in the same batch or later) to land before it.
        try await store.insert([
            Item(sourceID: mastodonHome.id, remoteID: "20", kind: .post, mergeKey: "https://threads.example/post/100",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Reply",
                 publishedAt: t0, fetchedAt: t0 + 5, replyToHandle: "@author@threads.example",
                 replyToKey: "mastodon:example.social:21", actionRef: "20"),
            Item(sourceID: mastodonHome.id, remoteID: "21", kind: .post, mergeKey: "https://threads.example/post/999",
                 authorName: "Author", authorHandle: "@author@threads.example", body: "Parent",
                 publishedAt: t0, fetchedAt: t0 + 5, actionRef: "21"),
        ])

        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Parent", "Reply"])
        #expect(rows[0].sortDate == t0.addingTimeInterval(-0.001))
        #expect(rows[1].sortDate == t0)
    }

    // An X thread through Sammy where the first reply lost its parent hint:
    // per-post thread refs, canonical IDs that sort the reply above the root,
    // all three posts at the same second.
    private func selfThreadWithMissingHint() -> (root: Item, first: Item, second: Item) {
        func post(_ id: String, _ canonical: String, _ body: String, replyTo: String? = nil, replyToKey: String? = nil) -> Item {
            Item(sourceID: sammyFeed.id, remoteID: "urn:uuid:\(id)", kind: .post,
                 mergeKey: "sammy-post:example.com:urn:uuid:\(canonical)",
                 authorName: "Author", authorHandle: "@Author", body: body,
                 publishedAt: t0, fetchedAt: t0 + 25, replyToHandle: replyTo, replyToKey: replyToKey,
                 actionRef: "thread:\(canonical)")
        }
        let root = post("d5650000-0000-4000-8000-000000000001", "11a30000-0000-5000-8000-000000000001", "Root")
        let first = post("3f870000-0000-4000-8000-000000000002", "03870000-0000-5000-8000-000000000002", "First reply",
                         replyTo: "@author")
        let second = post("867a0000-0000-4000-8000-000000000003", "cc5c0000-0000-5000-8000-000000000003", "Second reply",
                          replyTo: "@author", replyToKey: first.mergeKey)
        return (root, first, second)
    }

    @Test func selfThreadReplyMissingItsParentHintStillFollowsTheRoot() async throws {
        let (root, first, second) = selfThreadWithMissingHint()
        let batchings: [[[Item]]] = [
            [[first, second, root]],
            [[root], [first, second]],
            [[root], [first], [second]],
        ]
        for batches in batchings {
            let store = try await store()
            for batch in batches { try await store.insert(batch) }
            let rows = try await store.rows()
            #expect(rows.map(\.body) == ["Root", "First reply", "Second reply"])
            #expect(rows.map(\.sortDate) == [t0, t0.addingTimeInterval(0.001), t0.addingTimeInterval(0.002)])
        }
    }

    @Test func selfThreadRootArrivingAfterItsRepliesPlacesBeforeThem() async throws {
        let (root, first, second) = selfThreadWithMissingHint()
        let store = try await store()
        try await store.insert([first, second])
        try await store.insert([root])
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Root", "First reply", "Second reply"])
        #expect(rows[0].sortDate == t0.addingTimeInterval(-0.001))
    }

    @Test func selfReplyIsNotTiedToAnotherAuthorOrAnotherSecond() async throws {
        let store = try await store()
        try await store.insert([
            Item(sourceID: sammyFeed.id, remoteID: "urn:uuid:a", kind: .post, mergeKey: "sammy-post:example.com:urn:uuid:a",
                 authorName: "Author", authorHandle: "@author", body: "Reply",
                 publishedAt: t0, fetchedAt: t0 + 10, replyToHandle: "@author", actionRef: "thread:a"),
            Item(sourceID: sammyFeed.id, remoteID: "urn:uuid:b", kind: .post, mergeKey: "sammy-post:example.com:urn:uuid:b",
                 authorName: "Other", authorHandle: "@other", body: "Other at the same second",
                 publishedAt: t0, fetchedAt: t0 + 10, actionRef: "thread:b"),
            Item(sourceID: sammyFeed.id, remoteID: "urn:uuid:c", kind: .post, mergeKey: "sammy-post:example.com:urn:uuid:c",
                 authorName: "Author", authorHandle: "@author", body: "Author a second later",
                 publishedAt: t0 + 1, fetchedAt: t0 + 10, actionRef: "thread:c"),
        ])
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["Reply", "Other at the same second", "Author a second later"])
        #expect(rows.map(\.sortDate) == [t0, t0, t0 + 1])
    }
}
