import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import InfluxKit

extension RichFixtures {
    /// The since fixture's case `name`: the request that gets it and its page.
    static func since(_ name: String) throws -> (request: String, page: [String: Any]) {
        let cases = try object("rich-feed-since.json")
        let entry = try #require(cases[name] as? [String: Any])
        return (try #require(entry["request"] as? String), try #require(entry["page"] as? [String: Any]))
    }

    static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    static func validators(_ page: FetchedPage) throws -> SammyFeedConnector.Validators {
        try #require(page.newer.flatMap(SammyFeedConnector.Validators.init(cursor:)))
    }
}

/// A rich feed is newest first by `publishedAt`, so a post the server learns
/// of late (a repost of an older post) enters below posts a reader already
/// has. These are the since reads that deliver it (`rich-feed-since.json`).
@Suite struct SammySinceReadTests {
    private typealias Files = RichFixtures

    /// A server answering each URL with its body and `headers`, 404 otherwise.
    private static func server(_ headers: [String: String], _ routes: [(String, Data)]) -> FakeHTTPClient {
        let table = Dictionary(routes, uniquingKeysWith: { first, _ in first })
        return FakeHTTPClient { request in
            guard let url = request.url?.absoluteString, let body = table[url] else { return .init(status: 404) }
            return .init(headers: headers, body: body)
        }
    }

    /// The bug: the late post sits below a page of posts the reader has, and
    /// the since link is what reaches it.
    @Test func aLatePostOlderThanEverythingReadComesThroughTheSinceLink() async throws {
        let headers = try Files.headers("page")
        let first = try Files.since("first"), late = try Files.since("late"), nothing = try Files.since("nothingNew")
        let http = Self.server(headers, [(first.request, try Files.json(first.page)), (late.request, try Files.json(late.page)),
                                         (nothing.request, try Files.json(nothing.page))])
        let source = Files.source(.post)
        let connector = try Files.connector(http)
        let read = try await connector.fetch(Files.request(source), from: source)
        #expect(try Files.validators(read).since == late.request)

        let stored = Set(read.items.map(\.remoteID))
        let again = try await connector.fetch(Files.request(source, cursor: read.newer, stored: stored), from: source)
        #expect(http.requests.last?.url?.absoluteString == late.request)
        let latePost = try #require(again.items.first)
        #expect(again.items.count == 1 && !stored.contains(latePost.remoteID))
        #expect(latePost.publishedAt < read.items.map(\.publishedAt).min()!)
        #expect(try Files.validators(again).since == nothing.request)

        let quiet = try await connector.fetch(Files.request(source, cursor: again.newer, stored: stored.union([latePost.remoteID])), from: source)
        #expect(http.requests.last?.url?.absoluteString == nothing.request)
        #expect(quiet.items.isEmpty)
        #expect(try Files.validators(quiet).since == nothing.request)
    }

    /// A since read's pages hold only posts that entered after the token, so
    /// a post the reader has (a repeat) is no reason to stop.
    @Test func everyPageOfASinceReadIsRead() async throws {
        let headers = try Files.headers("page")
        let first = try Files.since("first"), late = try Files.since("late")
        let secondURL = "\(Files.richFeedURL)?before=since-page-2"
        var head = late.page
        head["items"] = try #require(first.page["items"] as? [Any])
        head["nextUrl"] = secondURL
        let http = Self.server(headers, [(first.request, try Files.json(first.page)), (late.request, try Files.json(head)),
                                         (secondURL, try Files.json(late.page))])
        let source = Files.source(.post)
        let connector = try Files.connector(http)
        let read = try await connector.fetch(Files.request(source), from: source)
        let again = try await connector.fetch(Files.request(source, cursor: read.newer, stored: Set(read.items.map(\.remoteID))), from: source)
        #expect(http.requests.last?.url?.absoluteString == secondURL)
        #expect(again.items.count == 2)
    }

    /// A since page with no link gives no token: the old one is kept and
    /// read again, and its pages stop as a top read's do.
    @Test func aSincePageWithoutALinkKeepsTheTokenItHas() async throws {
        let headers = try Files.headers("page")
        let first = try Files.since("first"), late = try Files.since("late")
        var unlinked = late.page
        unlinked.removeValue(forKey: "sinceUrl")
        let http = Self.server(headers, [(first.request, try Files.json(first.page)), (late.request, try Files.json(unlinked))])
        let source = Files.source(.post)
        let connector = try Files.connector(http)
        let read = try await connector.fetch(Files.request(source), from: source)
        let again = try await connector.fetch(Files.request(source, cursor: read.newer), from: source)
        #expect(again.items.count == 1)
        #expect(try Files.validators(again).since == late.request)
    }

    /// An unchanged since read is a 304 on its own validator, and keeps the
    /// cursor.
    @Test func anUnchangedSinceReadIsA304() async throws {
        let headers = try Files.headers("page")
        let first = try Files.since("first"), late = try Files.since("late")
        let sinceTag = "W/\"rich-v1-since-example\""
        var sinceHeaders = headers
        sinceHeaders["ETag"] = sinceTag
        var same = late.page
        same["sinceUrl"] = late.request
        let firstBody = try Files.json(first.page), sameBody = try Files.json(same)
        let answers = sinceHeaders, firstURL = first.request
        let http = FakeHTTPClient { request in
            if request.url?.absoluteString == firstURL { return .init(headers: headers, body: firstBody) }
            if request.value(forHTTPHeaderField: "If-None-Match") == sinceTag { return .init(status: 304, headers: ["ETag": sinceTag]) }
            return .init(headers: answers, body: sameBody)
        }
        let source = Files.source(.post)
        let connector = try Files.connector(http)
        let read = try await connector.fetch(Files.request(source), from: source)
        let changed = try await connector.fetch(Files.request(source, cursor: read.newer), from: source)
        #expect(try Files.validators(changed).etag == sinceTag)
        let unchanged = try await connector.fetch(Files.request(source, cursor: changed.newer), from: source)
        #expect(unchanged.items.isEmpty && unchanged.newer == changed.newer)
        #expect(http.requests.last?.value(forHTTPHeaderField: "If-None-Match") == sinceTag)
    }

    /// A since link off the feed's own origin or path is left out, and the
    /// page is still read.
    @Test func aSinceLinkOffTheFeedIsLeftOut() throws {
        let first = try Files.since("first")
        let feedURL = URL(string: Files.richFeedURL)!
        for link in ["https://other.example/api/v1/feeds/\(Files.richFeedID)?since=x",
                     "\(Files.origin)/api/v1/feeds/0193a1b2-0000-7000-8000-00000000f004?since=x", "http://example.com/x", 7] as [Any] {
            var page = first.page
            page["sinceUrl"] = link
            let decoded = try RichFeedPage.decode(Files.json(page), feedID: Files.richFeedID, feedURL: feedURL)
            #expect(decoded.sinceURL == nil, "\(link)")
            #expect(decoded.posts.count == 1)
        }
        let decoded = try RichFeedPage.decode(Files.json(first.page), feedID: Files.richFeedID, feedURL: feedURL)
        #expect(decoded.sinceURL == (first.page["sinceUrl"] as? String))
    }
}
