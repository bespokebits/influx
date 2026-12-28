import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000) // 2026-10-26T08:53:20Z
private let day: TimeInterval = 24 * 60 * 60
private let feedSource = Source(id: "rss:https://feeds.example.com/all", kind: .rss, title: "Example", url: "https://feeds.example.com/all", colorIndex: 0)

/// An RSS feed of `items`. It names its icon, so no page is read for one.
private func rss(_ items: String) -> String {
    #"<rss xmlns:media="http://search.yahoo.com/mrss/"><channel><title>Example</title><image><url>https://feeds.example.com/icon.png</url></image>"# + items + "</channel></rss>"
}

private func rssDate(_ date: Date) -> String {
    HTTPDate.format(date)
}

private func items(_ xml: String, notBefore: Date = .distantPast, client: FakeHTTPClient = FakeHTTPClient(routes: [:])) async throws -> [Item] {
    let feed = try FeedParser.parse(Data(xml.utf8))
    let response = HTTPURLResponse(url: URL(string: feedSource.url!)!, statusCode: 200, httpVersion: nil, headerFields: [:])!
    return await RSSConnector(client: client, resolver: .testing(client))
        .page(feed, response: response, from: feedSource, fetchedAt: t0, notBefore: notBefore).items
}

/// A Sammy feed page of `items`, each a JSON object.
private func sammyFeed(title: String, items: [String]) throws -> JSONFeed {
    let title = String(decoding: try JSONEncoder().encode(title), as: UTF8.self)
    return try JSONDecoder().decode(JSONFeed.self, from: Data(#"{"version": "https://jsonfeed.org/version/1.1", "title": \#(title), "items": [\#(items.joined(separator: ","))]}"#.utf8))
}

/// Serves `https://feeds.example.com/…?pieces=N` as N pieces of 1 KB, a
/// little apart, and counts the pieces it handed over, so a real
/// URLSession can be watched reading a body, or stopping part way.
final class PiecewiseProtocol: URLProtocol, @unchecked Sendable {
    static let handedOver = Mutex(0)
    static let piece = Data(repeating: UInt8(ascii: " "), count: 1024)
    /// Held while a piece is handed over and by `stopLoading`, so nothing
    /// reaches a task that has ended: URLSession crashes on that. Recursive,
    /// because a hand-over can stop the load itself.
    private let handingOver = NSRecursiveLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let pieces = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pieces" }?.value.flatMap(Int.init) ?? 0
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"v1\""])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        send(pieces)
    }

    private func send(_ left: Int) {
        handingOver.lock()
        defer { handingOver.unlock() }
        guard !stopped else { return }
        guard left > 0 else {
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.handedOver.withLock { $0 += 1 }
        client?.urlProtocol(self, didLoad: Self.piece)
        // URLProtocol isn't Sendable; this one guards what it shares.
        nonisolated(unsafe) let loading = self
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(2)) { loading.send(left - 1) }
    }

    override func stopLoading() {
        handingOver.lock()
        defer { handingOver.unlock() }
        stopped = true
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PiecewiseProtocol.self]
        return configuration
    }

    static func request(pieces: Int) -> URLRequest {
        URLRequest(url: URL(string: "https://feeds.example.com/all?pieces=\(pieces)")!)
    }
}

/// A feed's body is read up to a limit and no further, on the real
/// URLSession: its delegate counts each piece as it arrives.
@Suite(.serialized) struct FeedBodyLimit {
    private let anywhere: @Sendable (URL, URL) -> Bool = { _, _ in true }

    @Test func aBodyWithinTheLimitArrivesWhole() async throws {
        let session = URLSession(configuration: PiecewiseProtocol.configuration)
        let (data, response, movedTo) = try await session.sendNotingMove(PiecewiseProtocol.request(pieces: 4), upTo: 4096, following: anywhere)
        #expect(data.count == 4096)
        #expect(response.statusCode == 200)
        #expect(response.value(forHTTPHeaderField: "ETag") == "\"v1\"")
        #expect(movedTo == nil)
    }

    @Test func aBodyPastTheLimitStopsBeingRead() async throws {
        PiecewiseProtocol.handedOver.withLock { $0 = 0 }
        let session = URLSession(configuration: PiecewiseProtocol.configuration)
        await #expect(throws: ConnectorError.bodyOver(4096)) {
            _ = try await session.sendNotingMove(PiecewiseProtocol.request(pieces: 500), upTo: 4096, following: anywhere)
        }
        // Whatever was on its way when the fetch stopped, and no more.
        try await Task.sleep(for: .milliseconds(100))
        #expect(PiecewiseProtocol.handedOver.withLock { $0 } < 250)
    }

    @Test func theFeedSessionHoldsEachFetchToItsOwnLimit() async throws {
        let session = FeedLoader.session(PiecewiseProtocol.configuration)
        defer { session.invalidateAndCancel() }
        // Three at once: bytes read, or why not.
        func read(pieces: Int, upTo limit: Int) async -> Result<Int, ConnectorError> {
            do {
                return .success(try await session.sendNotingMove(PiecewiseProtocol.request(pieces: pieces), upTo: limit, following: anywhere).data.count)
            } catch {
                return .failure(error as? ConnectorError ?? .unsupported)
            }
        }
        async let small = read(pieces: 3, upTo: 4096)
        async let large = read(pieces: 40, upTo: 4096)
        async let whole = read(pieces: 40, upTo: 64 * 1024)
        #expect(await small == .success(3 * 1024))
        #expect(await large == .failure(.bodyOver(4096)))
        #expect(await whole == .success(40 * 1024))
    }

    @Test func aCancelledFetchEndsAtOnce() async throws {
        let session = FeedLoader.session(PiecewiseProtocol.configuration)
        defer { session.invalidateAndCancel() }
        let fetch = Task { try await session.sendNotingMove(PiecewiseProtocol.request(pieces: 5_000), upTo: 64 * 1024 * 1024, following: anywhere) }
        try await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        fetch.cancel()
        await #expect(throws: ConnectorError.offline) { _ = try await fetch.value }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func aClientThatCannotBoundAFeedIsNotAskedForOne() async {
        struct Plain: HTTPClient {
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!)
            }
            func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
                try await send(request)
            }
            func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
                try await send(request)
            }
        }
        await #expect(throws: ConnectorError.self) {
            _ = try await Plain().sendNotingMove(PiecewiseProtocol.request(pieces: 1), upTo: 4096, following: { _, _ in true })
        }
    }

    @Test func aFeedPastTheLimitIsAQuietProblemOnItsSource() async throws {
        let item = "<item><guid>https://example.com/1</guid><title>One</title><pubDate>\(rssDate(t0 - day))</pubDate></item>"
        let padding = Data(repeating: UInt8(ascii: " "), count: RSSConnector.largestFeed)
        let client = FakeHTTPClient(routes: [feedSource.url!: .init(body: Data(rss(item).utf8) + padding)])
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [feedSource])
        let outcome = try await Refresher(store: store).refresh(feedSource, with: RSSConnector(client: client), now: t0)
        #expect(outcome == .failed(.bodyOver(RSSConnector.largestFeed)))
        #expect(try await store.fetchState(sourceID: feedSource.id)?.problem == .badResponse)
        #expect(try await store.rows().isEmpty)
    }

    @Test func aPagePastTheLimitIsNoFeedToAdd() async throws {
        let client = FakeHTTPClient(routes: ["https://example.com/": .init(body: Data(count: RSSConnector.largestFeed + 1))])
        let store = try InfluxStore.inMemory()
        await #expect(throws: ConnectorError.bodyOver(RSSConnector.largestFeed)) {
            _ = try await RSSSubscriptions(store: store, connector: RSSConnector(client: client)).add("example.com", now: t0)
        }
        #expect(try await store.sources().isEmpty)
    }
}

/// One page of a feed gives a bounded number of entries, lookups and
/// pictures, however much it lists.
@Suite struct FeedPageLimits {
    @Test func repeatedEntriesCannotCrowdOutADistinctArticle() async throws {
        // One repeated item puts the feed just over the limit. Even
        // matching titles can belong to different articles.
        func entry(_ id: Int) -> String {
            "<item><guid isPermaLink=\"false\">e\(id)</guid><title>Update</title></item>"
        }
        let count = RSSConnector.entryLimit
        let page = rss(entry(0) + (0..<count).map(entry).joined())
        let kept = try await items(page, notBefore: t0 - 30 * day)
        #expect(kept.count == count)
        #expect(Set(kept.map(\.remoteID)).count == count)
        #expect(kept.first?.remoteID == "e0")
        #expect(kept.last?.remoteID == "e\(count - 1)")
    }

    @Test func aRepeatedFullArticleAfterAShortRevisionStillOpensInReader() async throws {
        let short = "<item><guid isPermaLink=\"false\">story</guid><title>News</title></item>"
        let full = short.replacingOccurrences(of: "</item>", with: "<content:encoded><![CDATA[<p>Full article text.</p>]]></content:encoded></item>")
        let rest = (0..<RSSConnector.entryLimit).map { "<item><guid>e\($0)</guid><title>Update</title></item>" }.joined()
        let xml = rss(full + short + full + rest).replacingOccurrences(of: "<rss ", with: "<rss xmlns:content=\"http://purl.org/rss/1.0/modules/content/\" ")
        let feed = try FeedParser.parse(Data(xml.utf8))
        let response = HTTPURLResponse(url: URL(string: feedSource.url!)!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        let http = FakeHTTPClient(routes: [:])
        let page = await RSSConnector(client: http, resolver: .testing(http))
            .page(feed, response: response, from: feedSource, fetchedAt: t0)
        #expect(page.feedArticles["story"] != nil)
    }

    @Test func repeatedSammyEntriesLeaveRoomForAnotherArticle() async throws {
        let one = #"{"id":"urn:uuid:one","title":"News"}"#
        let two = #"{"id":"urn:uuid:two","title":"News"}"#
        let feed = try sammyFeed(title: "Example", items: [one, two] + Array(repeating: one, count: RSSConnector.entryLimit))
        let source = Source(id: "sammy:feed", kind: .sammyFeed, title: "Example", url: "https://example.com/feed", colorIndex: 0)
        let kept = await JSONFeedMapper.items(from: feed, source: source, fetchedAt: t0, stored: [],
                                              resolver: .testing(FakeHTTPClient(routes: [:])))
        #expect(kept.count == 2)
        #expect(kept.first?.remoteID == "urn:uuid:one")
        #expect(kept.last?.remoteID == "urn:uuid:two")
    }

    @Test func aLongPageKeepsItsNewestEntries() async throws {
        // Oldest first, a minute apart, with the undated one in the middle.
        let extra = 25
        let count = RSSConnector.entryLimit + extra
        var xml = ""
        for n in 0..<count {
            let date = n == count / 2 ? "" : "<pubDate>\(rssDate(t0 - day + TimeInterval(n * 60)))</pubDate>"
            xml += "<item><guid isPermaLink=\"false\">e\(n)</guid><title>Entry \(n)</title>\(date)</item>"
        }
        let kept = try await items(rss(xml), notBefore: t0 - 30 * day)
        #expect(kept.count == RSSConnector.entryLimit)
        // In the feed's order, without its oldest; the undated entry counts as new.
        #expect(kept.first?.remoteID == "e\(extra)")
        #expect(kept.last?.remoteID == "e\(count - 1)")
        #expect(kept.contains { $0.remoteID == "e\(count / 2)" })
    }

    @Test func entriesTheWindowDropsAreNotLookedUp() async throws {
        var xml = ""
        for n in 0..<40 {
            xml += "<item><guid isPermaLink=\"false\">old-\(n)</guid><title>Old \(n)</title><pubDate>Mon, 01 Jan 2001 00:00:00 GMT</pubDate>"
            xml += "<enclosure url=\"https://pictures-\(n).example.com/a.jpg\" type=\"image/jpeg\"/></item>"
        }
        xml += "<item><guid isPermaLink=\"false\">new</guid><title>New</title><pubDate>\(rssDate(t0 - day))</pubDate>"
        xml += "<enclosure url=\"https://pictures.example.com/new.png\" type=\"image/png\"/></item>"
        let http = FakeHTTPClient(routes: [
            feedSource.url!: .init(text: rss(xml)),
            "https://pictures.example.com/new.png": .init(body: MediaFixtures.png(width: 800, height: 600)),
        ])
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [feedSource])
        let outcome = try await Refresher(store: store).refresh(feedSource, with: RSSConnector(client: http, resolver: .testing(http)), now: t0)
        #expect(outcome == .fetched(newItems: 1))
        #expect(try await store.rows().first?.media.first?.width == 800)
        #expect(http.requests.compactMap(\.url?.host).sorted() == ["feeds.example.com", "pictures.example.com"])
    }

    @Test func aSammyFeedsOldItemsAreNotLookedUpEither() async throws {
        let old = (0..<20).map { #"{"id": "urn:uuid:old-\#($0)", "title": "Old \#($0)", "image": "https://pictures-\#($0).example.com/a.jpg", "date_published": "2025-01-01T00:00:00Z"}"# }
        let new = #"{"id": "urn:uuid:new", "title": "New", "image": "https://pictures.example.com/new.png", "date_published": "2026-10-25T08:00:00Z"}"#
        let feed = try sammyFeed(title: "Example", items: old + [new])
        let http = FakeHTTPClient(routes: ["https://pictures.example.com/new.png": .init(body: MediaFixtures.png(width: 800, height: 600))])
        let source = Source(id: "sammy:feed", kind: .sammyFeed, title: "Example", url: "https://example.com/feed", colorIndex: 0)
        let request = Refresher.request(for: source, direction: .newer, cursor: nil, now: t0)
        let kept = await JSONFeedMapper.items(from: feed, source: source, fetchedAt: t0, stored: [], notBefore: request.notBefore, resolver: .testing(http))
        #expect(kept.map(\.remoteID) == ["urn:uuid:new"])
        #expect(kept.first?.media.first?.width == 800)
        #expect(http.requests.compactMap(\.url?.host) == ["pictures.example.com"])
    }

    @Test func anEntryKeepsItsBestPicturesAndNoMoreThanTheLimit() throws {
        var item = "<item><title>Gallery</title>"
        for n in 0..<200 { item += "<enclosure url=\"https://example.com/e\(n).jpg\" type=\"image/jpeg\"/>" }
        for n in 0..<200 { item += "<media:thumbnail url=\"https://example.com/t\(n).jpg\"/>" }
        item += "<media:content url=\"https://example.com/lead.jpg\" medium=\"image\"/>"
        for n in 0..<200 { item += "<enclosure url=\"https://example.com/v\(n).mp4\" type=\"video/mp4\"/>" }
        let entry = try #require(try FeedParser.parse(Data(rss(item + "</item>").utf8)).entries.first)
        #expect(entry.images.count == FeedParser.mediaPerEntry)
        #expect(entry.images.prefix(3).map(\.url) == ["https://example.com/lead.jpg", "https://example.com/t0.jpg", "https://example.com/t1.jpg"])
        #expect(entry.videos.count == FeedParser.mediaPerEntry)
        #expect(entry.videos.first?.url == "https://example.com/v0.mp4")
    }

    @Test func aJSONFeedItemKeepsNoMoreAttachmentsThanTheLimit() throws {
        let attachments = (0..<200).map { #"{"url": "https://example.com/a\#($0).jpg", "mime_type": "image/jpeg"}, {"url": "https://example.com/a\#($0).mp4", "mime_type": "video/mp4"}"# }.joined(separator: ",")
        let json = #"{"version": "https://jsonfeed.org/version/1.1", "title": "Example", "items": [{"id": "1", "title": "Gallery", "attachments": [\#(attachments)]}]}"#
        let entry = try #require(try FeedParser.parse(Data(json.utf8)).entries.first)
        #expect(entry.images.count == FeedParser.mediaPerEntry)
        #expect(entry.videos.count == FeedParser.mediaPerEntry)
    }

    @Test func anEntrysPicturesAreNotedOnce() throws {
        func feed(_ images: Int) -> Data {
            let item = (0..<images).map { "<media:thumbnail url=\"https://example.com/\($0).jpg\"/>" }.joined()
            return Data(rss("<item><title>T</title>\(item)</item>").utf8)
        }
        let grew = Scaling.ratio(feed(1_000), feed(4_000)) { _ = try? FeedParser.parse($0) }
        #expect(grew < 8, "4 times the pictures took \(grew) times as long")
    }

    @Test func aPageThatAdvertisesManyFeedsIsAskedForAFew() async throws {
        let links = (0..<200).map { #"<link rel="alternate" type="application/rss+xml" href="https://feeds-\#($0).example.com/rss">"# }.joined()
        let http = FakeHTTPClient(routes: ["https://example.com/": .init(text: "<html><head>\(links)</head></html>")])
        let store = try InfluxStore.inMemory()
        await #expect(throws: RSSSubscriptions.Failure.noFeedFound) {
            _ = try await RSSSubscriptions(store: store, connector: RSSConnector(client: http, resolver: .testing(http))).add("example.com", now: t0)
        }
        let advertised = http.requests.compactMap(\.url?.host).filter { $0.hasPrefix("feeds-") }
        #expect(advertised == (0..<FeedDiscovery.feedLimit).map { "feeds-\($0).example.com" })
    }
}

/// An article's title and author are bounded where the article is made.
@Suite struct ArticleTextLimits {
    @Test func aLongTitleAndAuthorAreCutWhereTheArticleIsMade() async throws {
        let long = String(repeating: "word ", count: 1_000)
        let xml = rss("<item><guid isPermaLink=\"false\">1</guid><title>\(long)</title><author>\(long)</author><pubDate>\(rssDate(t0 - day))</pubDate></item>")
        let item = try #require(try await items(xml).first)
        let title = try #require(item.title)
        #expect(title.hasPrefix("word word") && title.hasSuffix("word…"))
        #expect(title.utf16.count <= TimelineRow.titleLimit + 1)
        #expect(item.authorName.hasSuffix("word…"))
        #expect(item.authorName.utf16.count <= TimelineRow.nameLimit + 1)
    }

    @Test func anOrdinaryTitleAndAuthorAreKeptWhole() async throws {
        let title = String(repeating: "A long but ordinary title. ", count: 10).trimmingCharacters(in: .whitespaces)
        let xml = rss("<item><guid isPermaLink=\"false\">1</guid><title>\(title)</title><author>Ana Example and Bo Example</author><pubDate>\(rssDate(t0 - day))</pubDate></item>")
        let item = try #require(try await items(xml).first)
        #expect(item.title == title)
        #expect(item.authorName == "Ana Example and Bo Example")
    }

    @Test func aSammyArticlesTitleAndAFeedsNameAreCut() throws {
        let long = String(repeating: "word ", count: 1_000)
        let feed = try sammyFeed(title: long, items: [])
        let source = Source(id: "sammy:feed", kind: .sammyFeed, title: "Example", url: "https://example.com/feed", colorIndex: 0)
        let item = JSONFeedMapper.item(from: JSONFeed.Item(id: "urn:uuid:1", title: long), feed: feed, source: source, fetchedAt: t0)
        #expect((item?.title?.utf16.count ?? .max) <= TimelineRow.titleLimit + 1)
        #expect((item?.authorName.utf16.count ?? .max) <= TimelineRow.nameLimit + 1)
    }

    @Test func aNewSubscriptionsNameIsCut() async throws {
        let long = String(repeating: "word ", count: 1_000)
        let xml = "<rss><channel><title>\(long)</title><image><url>https://feeds.example.com/icon.png</url></image></channel></rss>"
        let http = FakeHTTPClient(routes: [feedSource.url!: .init(text: xml)])
        let store = try InfluxStore.inMemory()
        let source = try await RSSSubscriptions(store: store, connector: RSSConnector(client: http)).add(feedSource.url!, now: t0)
        #expect(source.title.hasSuffix("word…"))
        #expect(source.title.utf16.count <= TimelineRow.nameLimit + 1)
    }
}
