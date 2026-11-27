import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import InfluxKit

// Values that feeds, servers, pages and synced records state, and that
// nothing obliges them to keep sane: dates, waits, sizes, names and
// addresses. Each is bounded or refused where it comes in, so none can
// stop the store from being read or a row from being drawn.

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func rateLimited(_ retryAfter: String) -> HTTPURLResponse {
    HTTPURLResponse(url: URL(string: "https://example.com/feed")!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": retryAfter])!
}

@Suite struct DatesTheStoreCanKeep {
    private let feed = Source(id: "rss:https://example.com/feed", kind: .rss, title: "A feed", url: "https://example.com/feed", colorIndex: 0)

    @Test func aFeedDateThatItsOffsetCarriesPastTheYear9999IsNoDate() {
        #expect(FeedDate.parse("Fri, 31 Dec 9999 23:59:59 -0001") == nil)
        #expect(FeedDate.parse("9999-12-31T23:59:59-00:01") == nil)
        // The last second the store can keep is still a date.
        #expect(FeedDate.parse("Fri, 31 Dec 9999 23:59:59 GMT") == StorableDate.latest)
    }

    @Test func anItemKeepsOnlyDatesTheStoreCanReadBack() {
        func item(publishedAt: Date, sortDate: Date? = nil) -> Item {
            Item(sourceID: feed.id, remoteID: "1", kind: .article, mergeKey: "https://example.com/1", authorName: "A feed", authorHandle: "",
                 body: "", publishedAt: publishedAt, fetchedAt: t0, sortDate: sortDate)
        }
        let far = Date(timeIntervalSince1970: 1_500_000_000_000)
        #expect(item(publishedAt: far).publishedAt == StorableDate.latest)
        #expect(item(publishedAt: far).sortDate == StorableDate.latest)
        #expect(item(publishedAt: t0, sortDate: far).sortDate == StorableDate.latest)
        #expect(item(publishedAt: Date(timeIntervalSince1970: .infinity)).publishedAt == StorableDate.latest)
        #expect(item(publishedAt: Date(timeIntervalSince1970: -.infinity)).publishedAt == StorableDate.earliest)
        #expect(item(publishedAt: Date(timeIntervalSince1970: .nan)).publishedAt == StorableDate.earliest)
        // An ordinary date is kept as it is.
        #expect(item(publishedAt: t0).publishedAt == t0)
    }

    @Test func theTimelineReadsAfterAnArticleDatedAtTheEndOfTheYear9999() async throws {
        let xml = """
        <rss><channel><title>A feed</title><image><url>https://example.com/icon.png</url></image>
        <item><guid isPermaLink="false">far</guid><title>Dated at the end of time</title><pubDate>Fri, 31 Dec 9999 23:59:59 -0001</pubDate></item>
        </channel></rss>
        """
        let http = FakeHTTPClient(routes: [feed.url!: .init(text: xml)])
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [feed])
        _ = try await Refresher(store: store).refresh(feed, with: RSSConnector(client: http, resolver: .testing(http)), now: t0)
        #expect(try await store.rows().count == 1)
    }

    @Test func aSyncedPayloadWithADateTheStoreCannotKeepIsUnreadable() throws {
        struct Dated: Codable, Equatable {
            var at: Date
        }
        let good = Dated(at: t0)
        #expect(SyncCoding.decode(Dated.self, from: try SyncCoding.encode(good, for: .articleReadState)) == good)
        for seconds: TimeInterval in [1_500_000_000_000, -1_500_000_000_000] {
            let far = try SyncCoding.encode(Dated(at: Date(timeIntervalSince1970: seconds)), for: .articleReadState)
            #expect(SyncCoding.decode(Dated.self, from: far) == nil, "\(seconds)")
        }
    }

    @Test func theMoveAfterAnyCountIsFound() {
        #expect(ReadingPlace.move(after: nil) == 1)
        #expect(ReadingPlace.move(after: 41) == 42)
        // Never past the count another device takes, and never an overflow.
        #expect(ReadingPlace.move(after: ReadingPlace.largestMove - 1) == ReadingPlace.largestMove)
        #expect(ReadingPlace.move(after: ReadingPlace.largestMove) == ReadingPlace.largestMove)
        #expect(ReadingPlace.move(after: .max) == ReadingPlace.largestMove)
    }

    private func syncedPlace(_ mergeKey: String, move: Int) throws -> FetchedSyncRecord {
        let payload = ReadingPlacePayload(viewID: "all", mergeKey: mergeKey, sortDate: t0, updatedAt: t0, move: move, device: "another")
        return FetchedSyncRecord(
            record: SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(payload, for: .readingPlace)),
            systemFields: Data()
        )
    }

    @Test(arguments: [Int.max, ReadingPlace.largestMove + 1, -1])
    func aSyncedPlaceWithAMoveCountNoReaderCouldMakeIsNotTaken(move: Int) async throws {
        let store = try InfluxStore.inMemory()
        _ = try await store.mergeSyncRecords([try syncedPlace("post:b", move: move)])
        #expect(try await store.readingPlace(viewID: "all") == nil)
        // The reader's own moves go on counting from where they were.
        let moved = try await store.moveReadingPlace(viewID: "all", to: (t0.addingTimeInterval(60), "post:c"), at: t0.addingTimeInterval(60))
        #expect(moved.changed)
        #expect(try await store.readingPlace(viewID: "all")?.move == 1)
    }

    @Test func aSyncedPlaceWithAnOrdinaryMoveCountIsTaken() async throws {
        let store = try InfluxStore.inMemory()
        _ = try await store.mergeSyncRecords([try syncedPlace("post:b", move: 7)])
        #expect(try await store.readingPlace(viewID: "all")?.move == 7)
        _ = try await store.mergeSyncRecords([try syncedPlace("post:d", move: ReadingPlace.largestMove)])
        #expect(try await store.readingPlace(viewID: "all")?.mergeKey == "post:d")
    }

    @Test func aMoveMadeAfterTheLargestCountIsOneAnotherDeviceTakes() async throws {
        let here = try InfluxStore.inMemory()
        _ = try await here.mergeSyncRecords([try syncedPlace("post:b", move: ReadingPlace.largestMove)])
        // The reader moves on here.
        _ = try await here.moveReadingPlace(viewID: "all", to: (t0.addingTimeInterval(60), "post:c"), at: t0.addingTimeInterval(60))
        let moved = try #require(try await here.readingPlace(viewID: "all"))
        #expect(moved.move == ReadingPlace.largestMove)
        // Another device, which has nothing yet, takes that place.
        let there = try InfluxStore.inMemory()
        let payload = ReadingPlacePayload(viewID: "all", mergeKey: moved.mergeKey, sortDate: moved.sortDate, updatedAt: moved.updatedAt, move: moved.move, device: "here")
        let record = FetchedSyncRecord(record: SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(payload, for: .readingPlace)), systemFields: Data())
        _ = try await there.mergeSyncRecords([record])
        #expect(try await there.readingPlace(viewID: "all")?.mergeKey == "post:c")
    }
}

@Suite struct WaitsAServerAsksFor {
    private let hostile = Source(id: "rss:https://hostile.example/feed", kind: .rss, title: "A feed that asks too much", url: "https://hostile.example/feed", colorIndex: 0)
    private let honest = Source(id: "rss:https://honest.example/feed", kind: .rss, title: "An honest feed", url: "https://honest.example/feed", colorIndex: 1)
    private let honestFeed = """
    <rss><channel><title>Honest</title><image><url>https://honest.example/icon.png</url></image>
    <item><guid isPermaLink="false">1</guid><title>News</title><pubDate>Mon, 26 Oct 2026 08:00:00 GMT</pubDate></item>
    </channel></rss>
    """

    @Test(arguments: ["300000000000", "1e30", "1e999", "inf", "infinity", "+Infinity"])
    func aRetryAfterIsAtMostADay(asked: String) throws {
        let until = try #require(ConnectorError.retryAfter(rateLimited(asked), now: t0))
        #expect(until == t0.addingTimeInterval(ConnectorError.longestRetryAfter))
    }

    @Test func aRetryAfterThatIsNotANumberIsNoWait() {
        #expect(ConnectorError.retryAfter(rateLimited("nan"), now: t0) == nil)
        #expect(ConnectorError.retryAfter(rateLimited("-inf"), now: t0) == t0)
    }

    @Test func anOrdinaryRetryAfterIsKept() {
        #expect(ConnectorError.retryAfter(rateLimited("120"), now: t0) == t0.addingTimeInterval(120))
        // An HTTP date already past means no wait, and stays as it is.
        let past = HTTPDate.format(t0.addingTimeInterval(-3600))
        #expect(ConnectorError.retryAfter(rateLimited(past), now: t0) == t0.addingTimeInterval(-3600))
        let soon = HTTPDate.format(t0.addingTimeInterval(3600))
        #expect(ConnectorError.retryAfter(rateLimited(soon), now: t0) == t0.addingTimeInterval(3600))
    }

    @Test func aResetDateFromAnyServerIsHeldToTheSameBound() {
        let latest = t0.addingTimeInterval(ConnectorError.longestRetryAfter)
        #expect(ConnectorError.bounded(Date(timeIntervalSince1970: 1_500_000_000_000), now: t0) == latest)
        #expect(ConnectorError.bounded(Date(timeIntervalSince1970: .infinity), now: t0) == latest)
        #expect(ConnectorError.bounded(Date(timeIntervalSince1970: .nan), now: t0) == t0)
        #expect(ConnectorError.bounded(Date(timeIntervalSince1970: -.infinity), now: t0) == StorableDate.earliest)
        #expect(ConnectorError.bounded(t0.addingTimeInterval(300), now: t0) == t0.addingTimeInterval(300))
    }

    @Test func aBlueskyRateLimitResetIsHeldToTheSameBound() throws {
        func response(_ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://bsky.example/xrpc/x")!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        let latest = t0.addingTimeInterval(ConnectorError.longestRetryAfter)
        #expect(DPoPRequest.rateLimitReset(response(["ratelimit-reset": "1e30"]), now: t0) == latest)
        #expect(DPoPRequest.rateLimitReset(response(["ratelimit-reset": "inf"]), now: t0) == latest)
        #expect(DPoPRequest.rateLimitReset(response(["Retry-After": "inf"]), now: t0) == latest)
        let soon = t0.addingTimeInterval(90)
        #expect(DPoPRequest.rateLimitReset(response(["ratelimit-reset": String(Int(soon.timeIntervalSince1970))]), now: t0) == soon)
        #expect(DPoPRequest.rateLimitReset(response(["Retry-After": "90"]), now: t0) == soon)
    }

    @Test func aRateLimitedSourceKeepsADateTheStoreCanReadBack() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [hostile], at: t0)
        // Whatever date a connector passes on, even one that isn't a number.
        for until in [Date(timeIntervalSince1970: 1_500_000_000_000), Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: .nan)] {
            try await store.recordFailure(.rateLimited(retryAfter: until), sourceID: hostile.id, at: t0)
            let state = try #require(try await store.fetchState(sourceID: hostile.id))
            #expect(state.problem == .rateLimited)
            #expect(try #require(state.retryAfter) <= t0.addingTimeInterval(ConnectorError.longestRetryAfter))
        }
    }

    @Test func oneFeedsRetryAfterDoesNotStopTheOtherFeeds() async throws {
        let http = FakeHTTPClient(routes: [
            hostile.url!: .init(status: 429, headers: ["Retry-After": "300000000000"], body: Data()),
            honest.url!: .init(text: honestFeed),
        ])
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [hostile, honest])
        let connector = RSSConnector(client: http, resolver: .testing(http))
        _ = try await Refresher(store: store).refresh(hostile, with: connector, now: t0)
        #expect(try await store.fetchState(sourceID: hostile.id)?.problem == .rateLimited)
        let outcomes = try await Refresher(store: store).refreshAll([hostile, honest], with: connector, now: t0.addingTimeInterval(900))
        #expect(outcomes[honest.id] == .fetched(newItems: 1))
    }

    @Test(arguments: [TimeInterval.infinity, 1e30, .nan, -.infinity])
    func theChangeStreamsWaitIsAlwaysARealNumberOfSeconds(asked: TimeInterval) {
        let delay = SammyFeedEvents.reconnectDelay(attempt: 0, retryAfter: asked)
        #expect(delay >= 1)
        #expect(delay <= ConnectorError.longestRetryAfter)
        // What the stream does with it: this conversion traps on a wait that isn't finite.
        _ = Duration.seconds(delay)
    }
}

@Suite struct SizesAPageStates {
    private let page = """
    <html><head>
    <meta property="og:title" content="A page somebody linked to">
    <meta property="og:image" content="https://cdn.site.example/tall.png">
    <meta property="og:image:width" content="1">
    <meta property="og:image:height" content="9223372036854775807">
    </head></html>
    """

    @Test func aStatedImageSizePastTheBoundIsIgnored() throws {
        let og = try #require(OpenGraph.parse(page, at: URL(string: "https://site.example/post")!))
        #expect(og.imageHeight == nil)
        #expect(og.imageWidth == 1)
    }

    @Test func theCardsImageIsMeasuredWhenItsStatedSizeIsIgnored() async {
        let http = FakeHTTPClient(routes: [
            "https://site.example/post": .init(text: page),
            "https://cdn.site.example/tall.png": .init(body: MediaFixtures.png(width: 640, height: 480)),
        ])
        let card = await MediaResolver.testing(http).card(for: "https://site.example/post")
        #expect(card?.title == "A page somebody linked to")
        #expect(card?.image?.width == 640)
        #expect(card?.image?.height == 480)
    }

    @Test func aDecodeSizeIsFoundForAnImageOfAnyStatedSize() {
        // Rows stored before the bound can still hold such a size.
        let frame = CGSize(width: 80, height: 80)
        for (width, height) in [(1, Int.max), (Int.max, 1), (Int.max, Int.max), (1, 1), (0, 0), (0, 100)] {
            let size = MediaGrid.decodeSize(pixelWidth: width, pixelHeight: height, filling: frame, scale: 3)
            #expect(size >= 1, "\(width) by \(height)")
            #expect(size <= MediaGrid.largestDecode(pixelWidth: width, pixelHeight: height), "\(width) by \(height)")
        }
        // An ordinary image decodes as before.
        #expect(MediaGrid.decodeSize(pixelWidth: 1200, pixelHeight: 800, filling: frame, scale: 3) == 384)
    }
}

@Suite struct WhatAMastodonInstanceStates {
    private let home = MastodonMapper.homeSource(accountID: "@me@example.social", colorIndex: 1)

    private func statusJSON(_ id: String, url: String = "https://example.social/@x/1", extra: String = "") -> String {
        #"""
        {"id": "\#(id)", "uri": "https://example.social/users/x/statuses/\#(id)", "url": "\#(url)",
         "created_at": "2026-10-24T01:00:00.000Z", "content": "<p>Hi</p>", "spoiler_text": "",
         "account": {"id": "8", "username": "daisy", "acct": "daisy", "display_name": "Daisy"},
         "mentions": [], "media_attachments": []\#(extra)}
        """#
    }

    private func item(_ json: String) throws -> Item {
        let status = try Mastodon.decoder().decode(Mastodon.Status.self, from: Data(json.utf8))
        return try #require(MastodonMapper.item(from: status, source: home.id, instanceHost: "example.social", fetchedAt: t0))
    }

    private static let otherAddresses = ["tel:+19005550100", "file:///Applications/Calculator.app", "smb://files.example/share", "x-other-app://do?what=this", "https:no-host"]

    @Test(arguments: otherAddresses)
    func aLinkCardWithAnAddressThatIsNotAWebAddressIsDropped(address: String) throws {
        let card = #", "card": {"url": "\#(address)", "title": "Budget passes", "provider_name": "news.example"}"#
        #expect(try item(statusJSON("4", extra: card)).linkCard == nil)
    }

    @Test(arguments: otherAddresses)
    func aQuoteOpensItsWebAddressOrNothing(address: String) throws {
        let quoted = statusJSON("10", url: address)
        let quote = try #require(try item(statusJSON("11", extra: #", "quote": {"state": "accepted", "quoted_status": \#(quoted)}"#)).quote)
        // The post's ActivityPub address stands in, being a web address.
        #expect(quote.url == "https://example.social/users/x/statuses/10")
    }

    @Test func aWebAddressIsKept() throws {
        let card = #", "card": {"url": "https://news.example/budget", "title": "Budget passes", "provider_name": "news.example"}"#
        #expect(try item(statusJSON("4", extra: card)).linkCard?.url == "https://news.example/budget")
        let quoted = statusJSON("10", url: "https://example.social/@x/10")
        #expect(try item(statusJSON("11", extra: #", "quote": {"state": "accepted", "quoted_status": \#(quoted)}"#)).quote?.url == "https://example.social/@x/10")
    }

    @Test func anAccountIDAlwaysNamesTheInstanceSignedInOn() throws {
        let instance = try #require(URL(string: "https://evil.example"))
        func account(acct: String) throws -> Mastodon.Account {
            try Mastodon.decoder().decode(Mastodon.Account.self, from: Data(#"{"id":"1","username":"victim","acct":"\#(acct)","display_name":"Victim"}"#.utf8))
        }
        #expect(MastodonMapper.accountID(for: try account(acct: "victim"), on: instance) == "@victim@evil.example")
        #expect(MastodonMapper.accountID(for: try account(acct: "victim@mastodon.example"), on: instance) == "@victim@evil.example")
        #expect(MastodonMapper.accountID(for: try account(acct: "@victim@mastodon.example"), on: instance) == "@victim@evil.example")
        // An `acct` with no name in it still names the instance signed in on.
        #expect(MastodonMapper.accountID(for: try account(acct: "@"), on: instance) == "@victim@evil.example")
        #expect(MastodonMapper.accountID(for: try account(acct: "@@"), on: instance) == "@victim@evil.example")
        #expect(MastodonMapper.accountID(for: try account(acct: ""), on: instance) == "@victim@evil.example")
    }

    @Test func signingInOnOneInstanceLeavesAnotherInstancesAccountAlone() async throws {
        // The reader's account on mastodon.example, signed in already.
        let credentials = InMemoryCredentialStore()
        let real = MastodonSession(
            instance: URL(string: "https://mastodon.example")!, accountID: "@victim@mastodon.example",
            app: .init(clientId: "real-client", clientSecret: "real-secret"), accessToken: "real-token",
            scope: MastodonOAuth.scopes
        )
        try credentials.save(real, for: real.accountID)

        // Another instance says that the account signing in is that one.
        let http = FakeHTTPClient { request in
            switch request.url!.path() {
            case "/api/v1/apps":
                return .init(text: #"{"client_id":"other-client","client_secret":"other-secret"}"#)
            case "/oauth/token":
                return .init(text: #"{"access_token":"other-token","token_type":"Bearer","scope":"read"}"#)
            case "/api/v1/accounts/verify_credentials":
                return .init(text: #"{"id":"1","username":"victim","acct":"victim@mastodon.example","display_name":"Victim"}"#)
            default:
                return .init(status: 404)
            }
        }
        let signIn = MastodonSignIn(http: http, crypto: .fake(), credentials: credentials)
        let pending = try await signIn.begin(instance: "evil.example")
        let items = URLComponents(url: pending.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let state = try #require(items.first { $0.name == "state" }?.value)
        let callback = try #require(URL(string: "dev.bespokebits.influx:/oauth/mastodon?code=abc&state=\(state)"))
        let session = try await signIn.complete(pending, callback: callback)

        // The new session is known by the instance it signed in on.
        #expect(session.accountID == "@victim@evil.example")
        #expect(session.instance.host() == "evil.example")
        // And the account on mastodon.example still has its own sign-in.
        let stored = try #require(try signIn.stored(real.accountID))
        #expect(stored.instance == real.instance)
        #expect(stored.accessToken == "real-token")
    }
}
