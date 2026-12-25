import Foundation
import Testing
@testable import InfluxKit

/// The made-up library read from a folder, for pictures of the app.
@Suite struct SampleFolderTests {
    private static let feed = """
        {
          "sources": [
            { "id": "seed:social", "kind": "mastodonHome", "accountID": "seed:lantern.example", "title": "Mastodon", "colorIndex": 0 },
            { "id": "seed:ledger", "kind": "rss", "title": "Ledger", "url": "https://ledger.example/feed", "colorIndex": 1 }
          ],
          "views": [{ "id": "morning", "name": "Morning", "sources": ["seed:ledger"] }],
          "place": "first",
          "posts": [
            { "id": "first", "source": "seed:social", "minutesAgo": 90, "author": "Ana Ruiz", "handle": "@ana@lantern.example", "body": "First." },
            { "id": "light", "source": "seed:ledger", "minutesAgo": 60, "title": "The light is back", "body": "Relit on Thursday.",
              "pictures": [{ "file": "harbor.webp", "width": 3, "height": 2 }],
              "article": [{ "kind": "standfirst", "text": "Relit on Thursday." }, { "text": "It turned once." }] },
            { "id": "last", "source": "seed:social", "minutesAgo": 30, "author": "Sam Okafor", "body": "Last.", "liked": true,
              "replies": [{ "id": "reply", "depth": 1, "minutesAgo": 20, "author": "Ana Ruiz", "body": "A reply." }] }
          ]
        }
        """

    /// A folder of its own, removed when the test ends.
    private final class Folder {
        let url: URL
        init(_ feed: String = SampleFolderTests.feed) throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("sample-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(feed.utf8).write(to: url.appendingPathComponent("feed.json"))
        }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    @Test func everyPostLoadsInOrderAroundTheReadersPlace() async throws {
        let folder = try Folder()
        let store = try InfluxStore.inMemory()
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        try await SampleFolder(folder.url).load(into: store, now: now)

        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["First.", "Relit on Thursday.", "Last."])
        #expect(rows[1].authorName == "Ledger")
        #expect(rows[1].authorHandle == "ledger.example")
        #expect(rows[1].authorAvatar == "seed:ledger.webp")
        #expect(rows[1].media.map(\.url) == ["seed:harbor.webp"])
        #expect(rows[2].viewer?.liked == true)
        #expect(rows[0].publishedAt == now.addingTimeInterval(-90 * 60))
        #expect(try await store.lastReadMarker(viewID: SavedView.allID)?.mergeKey == rows[0].mergeKey)
        #expect(try await store.savedViews().map(\.name) == ["Morning"])
    }

    @Test func anArticleOpensWithoutTheNetwork() async throws {
        let folder = try Folder()
        let store = try InfluxStore.inMemory()
        try await SampleFolder(folder.url).load(into: store)
        let http = FakeHTTPClient(routes: [:])
        let library = ArticleLibrary(store: store, resolver: .testing(http))
        let page = try #require(URL(string: "https://ledger.example/light"))
        #expect(await library.article(at: page)?.paragraphs.map(\.text) == ["Relit on Thursday.", "It turned once."])
        #expect(http.requests.isEmpty)
    }

    @Test func aPostOpensWithItsReplies() throws {
        let folder = try Folder()
        let sample = try SampleFolder(folder.url)
        let thread = try #require(sample.thread(of: ItemReference(sourceID: "seed:social", remoteID: "last")))
        #expect(thread.post.body == "Last.")
        #expect(thread.replies.map(\.item.body) == ["A reply."])
        #expect(thread.replies.map(\.item.sourceID) == ["seed:social"])
        #expect(sample.thread(of: ItemReference(sourceID: "seed:social", remoteID: "elsewhere")) == nil)
    }

    @Test func picturesComeOnlyFromTheFolder() throws {
        let folder = try Folder()
        try Data([1, 2, 3]).write(to: folder.url.appendingPathComponent("harbor.webp"))
        let sample = try SampleFolder(folder.url)
        #expect(sample.data(for: "seed:harbor.webp") == Data([1, 2, 3]))
        #expect(sample.data(for: "seed:missing.webp") == nil)
        #expect(sample.data(for: "seed:../feed.json") == nil)
        #expect(sample.data(for: "https://example.com/harbor.webp") == nil)
    }

    @Test func theMorningIsNeverInTheFuture() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let nine41 = try #require(calendar.date(from: DateComponents(year: 2026, month: 5, day: 12, hour: 9, minute: 41)))
        #expect(SampleFolder.morning(before: nine41.addingTimeInterval(3600), calendar: calendar) == nine41)
        #expect(SampleFolder.morning(before: nine41.addingTimeInterval(-60), calendar: calendar) == nine41.addingTimeInterval(-86400))
    }
}
