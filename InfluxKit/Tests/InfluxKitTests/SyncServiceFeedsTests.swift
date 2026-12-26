import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GRDB
import Testing
@testable import InfluxKit

// The reader's feeds read from Influx Sync (ADR 0045): the client against
// the contract's files, the change stream, where each served article goes,
// the switch, and the read's cursor and feed list.

/// The device session the tests hand out, and what the server refused.
final class FakeSyncSessions: SyncServiceSessionProvider, @unchecked Sendable {
    static let session = SyncServiceSession(token: "session-0123456789", readerID: "reader-0001")
    private let lock = NSLock()
    private var current: SyncServiceSession?
    private var _refused: [SyncServiceSession] = []

    init(_ session: SyncServiceSession? = FakeSyncSessions.session) {
        current = session
    }

    var refusals: [SyncServiceSession] { lock.withLock { _refused } }
    func set(_ session: SyncServiceSession?) { lock.withLock { current = session } }

    func session() async -> SyncServiceSession? { lock.withLock { current } }

    func refused(_ session: SyncServiceSession) async {
        lock.withLock {
            _refused.append(session)
            if current == session { current = nil }
        }
    }
}

/// A server that keeps the contract: the articles in the order it stored
/// them, read after a cursor (`seq:<n>`), and the feed list each `PUT`
/// sent.
final class FakeSyncServer: @unchecked Sendable {
    static let origin = URL(string: "https://sync.example.com")!
    private let lock = NSLock()
    private var articles: [Served] = []
    private var _puts: [[String]] = []
    private var _gets: [String?] = []
    private var _failAfterGets: Int?
    private var _lapsed = false
    private var _beforeGet: (@Sendable () -> Void)?
    private var _unreachable: [String] = []

    /// The feeds each article page names as handed back.
    var unreachable: [String] {
        get { lock.withLock { _unreachable } }
        set { lock.withLock { _unreachable = newValue } }
    }

    /// Runs when a `GET /v1/articles` has arrived, before its answer.
    func beforeAnsweringGet(_ action: (@Sendable () -> Void)?) { lock.withLock { _beforeGet = action } }

    var puts: [[String]] { lock.withLock { _puts } }
    /// The `after` of each `GET /v1/articles`, nil for none.
    var gets: [String?] { lock.withLock { _gets } }
    /// Answers every `GET /v1/articles` after this many with a 500.
    func fail(afterGets count: Int?) { lock.withLock { _failAfterGets = count } }
    func store(_ served: [Served]) { lock.withLock { articles += served } }
    /// While true, the feed routes answer 403 `subscription_required`.
    var lapsed: Bool {
        get { lock.withLock { _lapsed } }
        set { lock.withLock { _lapsed = newValue } }
    }

    var http: FakeHTTPClient {
        FakeHTTPClient { [self] request in try answer(request) }
    }

    private func answer(_ request: URLRequest) throws -> FakeHTTPClient.Response {
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(FakeSyncSessions.session.token)" else {
            return .init(status: 401, text: #"{"error":"unauthorized"}"#)
        }
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        if lapsed, [SyncServiceContract.Path.feeds, SyncServiceContract.Path.articles].contains(components.path) {
            return .init(status: 403, text: #"{"error":"subscription_required"}"#)
        }
        switch (request.httpMethod ?? "GET", components.path) {
        case ("GET", SyncServiceContract.Path.subscription):
            let answer = SyncSubscription(accountToken: FakeSubscriptionServer.token.uuidString,
                                          required: true, active: !lapsed, expiresAt: nil)
            return .init(status: 200, body: try SyncServiceCoding.encoder().encode(answer))
        case ("PUT", SyncServiceContract.Path.feeds):
            let list = try SyncServiceCoding.decoder().decode(FeedList.self, from: request.httpBody ?? Data())
            // A device sends only what the server takes, in its form, once
            // each: anything else would be refused or changed there.
            guard list.feeds.count <= SyncServiceFeedAddress.maximumCount else {
                return .init(status: 413, text: #"{"error":"too_large"}"#)
            }
            guard Set(list.feeds).count == list.feeds.count,
                  list.feeds.allSatisfy({ (try? SyncServiceFeedAddress.normalized($0)) == $0 })
            else { return .init(status: 400, text: #"{"error":"bad_request"}"#) }
            lock.withLock { _puts.append(list.feeds) }
            return .init(status: 204)
        case ("GET", SyncServiceContract.Path.articles):
            let after = components.queryItems?.first { $0.name == "after" }?.value
            let limit = components.queryItems?.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 100
            lock.withLock { _beforeGet }?()
            return try lock.withLock {
                _gets.append(after)
                if let fail = _failAfterGets, _gets.count > fail { return .init(status: 500, text: #"{"error":"server_error"}"#) }
                let start = after.flatMap { Int($0.dropFirst("seq:".count)) } ?? 0
                let page = Array(articles.dropFirst(start).prefix(limit))
                let next = page.isEmpty ? (after ?? "seq:0") : "seq:\(start + page.count)"
                return .init(status: 200, headers: ["Content-Type": "application/json"],
                             body: try SyncServiceCoding.encoder().encode(ArticlePage(
                                 articles: page, next: next, unreachable: _unreachable.isEmpty ? nil : _unreachable)))
            }
        default:
            return .init(status: 404, text: #"{"error":"not_found"}"#)
        }
    }
}

/// The feeds, articles and stores the tests use.
private enum Rig {
    static let t0 = Date(timeIntervalSince1970: 1_793_000_000)
    static let feedURL = "https://example.com/feed.xml"
    static let otherURL = "https://example.org/atom.xml"
    static let feed = Source(id: "rss:" + feedURL, kind: .rss, title: "Example", url: feedURL, colorIndex: 0)
    static let other = Source(id: "rss:" + otherURL, kind: .rss, title: "Other", url: otherURL, colorIndex: 2)
    static let social = Source(id: "social", kind: .mastodonHome, title: "Social", colorIndex: 1)
    static let key = "test reader"

    /// An article as a feed's own fetch makes it, in `sourceID`.
    static func article(_ name: String, published: Date, fetched: Date? = nil, sourceID: String = feed.id,
                        site: String = "https://example.com") -> Item {
        Item(sourceID: sourceID, remoteID: "\(site)/\(name)", kind: .article, mergeKey: "\(site)/\(name)",
             authorName: "Example", authorHandle: "example.com", title: name, body: name, url: "\(site)/\(name)",
             publishedAt: published, fetchedAt: fetched ?? published)
    }

    /// The same article as the server serves it: filed under the feed's
    /// address, first stored at `arrived`.
    static func served(_ name: String, published: Date, arrived: Date, feed address: String = feedURL) -> Served {
        let site = address == feedURL ? "https://example.com" : "https://example.org"
        return Served(item: article(name, published: published, fetched: arrived, sourceID: address, site: site),
                      feed: address, arrivedAt: arrived)
    }

    static func post(_ id: String, at date: Date) -> Item {
        Item(sourceID: social.id, remoteID: id, kind: .post, mergeKey: "social/\(id)", authorName: "Friend",
             authorHandle: "@friend", body: id, publishedAt: date, fetchedAt: date)
    }

    static func store(_ sources: [Source] = [feed, social]) async throws -> InfluxStore {
        let store = try InfluxStore.inMemory(previewsPremium: true)
        try await store.save(sources: sources)
        return store
    }

    static func servingStore(_ sources: [Source] = [feed, social]) async throws -> InfluxStore {
        try await store(sources)
    }

    /// A fetch of the device's own: one page of `source`.
    static func fetch(_ store: InfluxStore, _ source: Source, _ items: [Item], at now: Date) async throws {
        let state = try await store.fetchState(sourceID: source.id)
        let request = FetchRequest(direction: .newer, cursor: state?.newerCursor, notBefore: now.addingTimeInterval(-30 * 86_400), now: now)
        let page = FetchedPage(items: items, newer: Cursor(rawValue: "n\(now.timeIntervalSince1970)"), older: nil)
        _ = try await store.record(page, for: request, sourceID: source.id)
    }

    /// Stores a page the server served, as a read does.
    @discardableResult
    static func serve(_ store: InfluxStore, _ articles: [Served], at now: Date, after cursor: String? = nil, next: String = "next")
        async throws -> Int? {
        try await Refresher(store: store).recordServed(ArticlePage(articles: articles, next: next), after: cursor, key: key, server: FakeSyncServer.origin.absoluteString, now: now)
    }

    static func row(_ store: InfluxStore, _ body: String) async throws -> TimelineRow {
        try #require(try await store.rows().first { $0.body == body })
    }

    static func events(_ store: InfluxStore) async throws -> [RowEvent] {
        try await store.writer.read { db in try RowEvent.order(Column("id")).fetchAll(db) }
    }

    /// How many row positions wait to go to iCloud.
    static func offers(_ store: InfluxStore) async throws -> Int {
        try await store.writer.read { db in try SyncRecordState.fetchAll(db).filter { $0.type == .timelinePosition }.count }
    }

    /// The connector a pass gets with the switch on: the server for what
    /// it serves, `direct` for the rest.
    static func connector(_ feeds: SyncServiceFeeds, direct: any Connector = DirectFetches()) async throws -> SyncServiceConnector {
        SyncServiceConnector(feeds: feeds, direct: direct, served: try await feeds.store.servedFeeds(server: feeds.serverKey).sourceIDs)
    }

    static func feeds(_ store: InfluxStore, server: FakeSyncServer, sessions: FakeSyncSessions = FakeSyncSessions(),
                      pageLimit: Int = 200) -> SyncServiceFeeds {
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: sessions, http: server.http)
        return SyncServiceFeeds(store: store, client: client, pageLimit: pageLimit, now: { t0 + 3_600 })
    }
}

/// The device's own feed fetcher in a test: it records which sources it
/// was asked for and brings nothing.
final class DirectFetches: Connector, @unchecked Sendable {
    private let lock = NSLock()
    private var _fetched: [String] = []
    var fetched: [String] { lock.withLock { _fetched } }

    func handles(_ source: Source) -> Bool { source.kind == .rss }

    func fetch(_ request: InfluxKit.FetchRequest, from source: Source) async throws -> FetchedPage {
        lock.withLock { _fetched.append(source.id) }
        return FetchedPage(items: [], newer: Cursor(rawValue: "direct"), older: nil)
    }
}

/// Polls `condition` until it holds, for at most two seconds.
private func eventually(_ condition: () async throws -> Bool) async throws {
    for _ in 0..<400 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("timed out")
}

// MARK: - The client

@Suite struct SyncServiceClientRequests {
    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/SyncContract"))
        return try Data(contentsOf: url)
    }

    static func client(_ http: any HTTPClient, sessions: FakeSyncSessions = FakeSyncSessions()) -> SyncServiceClient {
        SyncServiceClient(server: FakeSyncServer.origin, sessions: sessions, http: http, now: { Rig.t0 })
    }

    @Test func readsAPageAfterACursorWithTheSession() async throws {
        let body = try Self.fixture("article-page.json")
        let http = FakeHTTPClient { _ in .init(status: 200, headers: ["Content-Type": "application/json"], body: body) }
        let page = try await Self.client(http).articles(after: "c2VxOjQx", limit: 50)
        #expect(page == (try SyncServiceCoding.decoder().decode(ArticlePage.self, from: body)))
        #expect(page.articles.count == 2)
        let request = try #require(http.requests.first)
        #expect(request.httpMethod == nil || request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer session-0123456789")
        let sent = try #require(request.url)
        let components = try #require(URLComponents(url: sent, resolvingAgainstBaseURL: false))
        #expect(components.host == "sync.example.com")
        #expect(components.path == "/v1/articles")
        #expect(components.queryItems == [URLQueryItem(name: "after", value: "c2VxOjQx"), URLQueryItem(name: "limit", value: "50")])

        // From the start, there is no cursor to send.
        _ = try await Self.client(http).articles(after: nil)
        let first = try #require(http.requests.last?.url)
        #expect(URLComponents(url: first, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) == ["limit"])
    }

    @Test func membersItDoesNotKnowAreIgnored() async throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Self.fixture("article-page.json")) as? [String: Any])
        var articles = try #require(object["articles"] as? [[String: Any]])
        articles[0]["rank"] = 3
        var item = try #require(articles[0]["item"] as? [String: Any])
        item["laterMember"] = ["a": 1]
        articles[0]["item"] = item
        object["articles"] = articles
        object["total"] = 99
        let body = try JSONSerialization.data(withJSONObject: object)
        let http = FakeHTTPClient { _ in .init(status: 200, body: body) }
        let page = try await Self.client(http).articles(after: nil)
        #expect(page == (try SyncServiceCoding.decoder().decode(ArticlePage.self, from: Self.fixture("article-page.json"))))
    }

    @Test func sendsTheFeedListAsTheContractWritesIt() async throws {
        let http = FakeHTTPClient { _ in .init(status: 204) }
        try await Self.client(http).putFeeds(["https://example.com/feed.xml", "https://example.com/blog/atom.xml"])
        let request = try #require(http.requests.first)
        #expect(request.httpMethod == "PUT")
        #expect(request.url?.path == "/v1/feeds")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let canonical = { (data: Data) throws -> Data in
            try JSONSerialization.data(withJSONObject: try JSONSerialization.jsonObject(with: data), options: [.sortedKeys])
        }
        #expect(try canonical(try #require(request.httpBody)) == canonical(Self.fixture("feed-list.json")))
    }

    @Test func aRefusedSessionIsSignedOutAndTheProviderIsTold() async throws {
        let sessions = FakeSyncSessions()
        let body = try Self.fixture("error-unauthorized.json")
        let http = FakeHTTPClient { _ in .init(status: 401, body: body) }
        await #expect(throws: SyncServiceError.signedOut) {
            _ = try await Self.client(http, sessions: sessions).articles(after: nil)
        }
        #expect(sessions.refusals == [FakeSyncSessions.session])
        // With no session left, nothing more is sent.
        await #expect(throws: SyncServiceError.signedOut) {
            try await Self.client(http, sessions: sessions).putFeeds([])
        }
        #expect(http.requests.count == 1)
    }

    @Test func aCodeItDoesNotKnowIsHandledByItsStatus() async throws {
        let body = try Self.fixture("error-unknown.json")
        let busy = FakeHTTPClient { _ in .init(status: 503, headers: ["Retry-After": "120"], body: body) }
        await #expect(throws: SyncServiceError.retryLater(Rig.t0.addingTimeInterval(120))) {
            _ = try await Self.client(busy).articles(after: nil)
        }
        let limited = FakeHTTPClient { _ in .init(status: 429, body: body) }
        await #expect(throws: SyncServiceError.retryLater(nil)) {
            _ = try await Self.client(limited).articles(after: nil)
        }
        let refused = FakeHTTPClient { _ in .init(status: 418, body: body) }
        await #expect(throws: SyncServiceError.refused(status: 418, code: "a_code_from_a_later_server")) {
            _ = try await Self.client(refused).articles(after: nil)
        }
        let failed = FakeHTTPClient { _ in .init(status: 502, text: "<html>bad gateway</html>") }
        await #expect(throws: SyncServiceError.serverError(status: 502)) {
            _ = try await Self.client(failed).articles(after: nil)
        }
        let garbled = FakeHTTPClient { _ in .init(status: 200, text: "{\"articles\": 3}") }
        await #expect(throws: SyncServiceError.badResponse("not an article page")) {
            _ = try await Self.client(garbled).articles(after: nil)
        }
    }

    /// Answers every request as if it came from somewhere else.
    final class Elsewhere: HTTPClient, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = URL(string: "https://elsewhere.example.com/v1/articles")!
            return (Data(#"{"articles":[],"next":"x"}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
            try await send(request)
        }
        func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
            try await send(request)
        }
        func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await send(request)
        }
    }

    @Test func anAnswerFromAnotherAddressIsRefused() async throws {
        await #expect(throws: SyncServiceError.badResponse("answered from another address")) {
            _ = try await Self.client(Elsewhere()).articles(after: nil)
        }
    }

    @Test func aRedirectIsNeverFollowed() async throws {
        let http = FakeHTTPClient { _ in .init(status: 302, headers: ["Location": "https://elsewhere.example.com/v1/articles"]) }
        await #expect(throws: SyncServiceError.self) {
            _ = try await Self.client(http).articles(after: nil)
        }
        #expect(http.requests.count == 1)
    }
}

// MARK: - The change stream

@Suite struct SyncServiceChangeStream {
    static let eventsURL = FakeSyncServer.origin.appending(path: "v1/events")

    static func response(_ status: Int, headers: [String: String] = ["Content-Type": "text/event-stream"]) -> EventStreamChunk {
        .response(HTTPURLResponse(url: eventsURL, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }

    static func bytes(_ text: String) -> EventStreamChunk { .bytes(Data(text.utf8)) }

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _reads = 0
        private var _sleeps: [TimeInterval] = []
        private var _live: [Bool] = []
        var reads: Int { lock.withLock { _reads } }
        var sleeps: [TimeInterval] { lock.withLock { _sleeps } }
        var live: [Bool] { lock.withLock { _live } }
        func read() { lock.withLock { _reads += 1 } }
        func slept(_ seconds: TimeInterval) { lock.withLock { _sleeps.append(seconds) } }
        func note(_ live: Bool) { lock.withLock { _live.append(live) } }
    }

    struct Setup {
        let transport = ScriptedEventTransport()
        let log = Log()
        let sessions = FakeSyncSessions()

        func stream() -> SyncServiceEventStream {
            let log = log
            let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: sessions, http: FakeHTTPClient { _ in .init(status: 404) })
            return SyncServiceEventStream(client: client, transport: transport, read: { log.read() }, live: { log.note($0) },
                                          sleep: { duration in
                                              log.slept(TimeInterval(duration.components.seconds))
                                              try Task.checkCancellation()
                                          },
                                          jitter: { 1 })
        }
    }

    @Test func theContractStreamReadsOnReadyAndOnEachChange() async throws {
        let setup = Setup()
        let running = Task { await setup.stream().run() }
        let connection = try await setup.transport.connection(0)
        let request = try #require(setup.transport.requests.first)
        #expect(request.url == Self.eventsURL)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer session-0123456789")
        #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")

        connection.yield(Self.response(200))
        let url = try #require(Bundle.module.url(forResource: "events", withExtension: "txt", subdirectory: "Fixtures/SyncContract"))
        connection.yield(.bytes(try Data(contentsOf: url)))
        // `ready`, then `feed.changed` before that read began, which
        // covers it: one read. The keepalive is none.
        try await eventually { setup.log.reads == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(setup.log.reads == 1)
        #expect(setup.log.live == [true])
        connection.yield(Self.bytes("event: feed.changed\ndata: {\"feed\":\"https://example.com/feed.xml\"}\n\n"))
        try await eventually { setup.log.reads == 2 }

        // Unknown events, data that isn't a feed, and comments read nothing.
        connection.yield(Self.bytes("event: feed.removed\ndata: {\"feed\":\"x\"}\n\n"))
        connection.yield(Self.bytes("event: feed.changed\ndata: {\"other\":1}\n\n"))
        connection.yield(Self.bytes(": keepalive\n\n"))
        try await Task.sleep(for: .milliseconds(50))
        #expect(setup.log.reads == 2)
        // A change with members this build doesn't know still reads.
        connection.yield(Self.bytes("event: feed.changed\ndata: {\"feed\":\"https://example.com/feed.xml\",\"count\":2}\n\n"))
        try await eventually { setup.log.reads == 3 }

        running.cancel()
        #expect(await running.value == .cancelled)
        #expect(setup.log.live == [true, false])
    }

    @Test func itConnectsAgainAndReadsOnEveryReady() async throws {
        let setup = Setup()
        let running = Task { await setup.stream().run() }
        let first = try await setup.transport.connection(0)
        first.yield(Self.response(200))
        first.yield(Self.bytes("retry: 3000\n\nevent: ready\ndata: {}\n\n"))
        try await eventually { setup.log.reads == 1 }
        first.finish()
        let second = try await setup.transport.connection(1)
        // The server's retry, longer than the first back-off.
        #expect(setup.log.sleeps == [3])
        second.yield(Self.response(200))
        second.yield(Self.bytes("event: ready\ndata: {}\n\n"))
        try await eventually { setup.log.reads == 2 }
        running.cancel()
        _ = await running.value
    }

    @Test func aRefusedSessionEndsTheStream() async throws {
        let setup = Setup()
        let running = Task { await setup.stream().run() }
        let connection = try await setup.transport.connection(0)
        connection.yield(Self.response(401, headers: ["Content-Type": "application/json"]))
        #expect(await running.value == .signedOut)
        #expect(setup.sessions.refusals == [FakeSyncSessions.session])
        #expect(setup.log.reads == 0)
    }

    @Test func noStreamOnTheServerEndsIt() async throws {
        for status in [403, 404, 410] {
            let setup = Setup()
            let running = Task { await setup.stream().run() }
            try await setup.transport.connection(0).yield(Self.response(status))
            #expect(await running.value == .unavailable)
        }
        let setup = Setup()
        let running = Task { await setup.stream().run() }
        try await setup.transport.connection(0).yield(Self.response(200, headers: ["Content-Type": "text/html"]))
        #expect(await running.value == .unavailable)
    }

    @Test func withoutASessionThereIsNoStream() async throws {
        let setup = Setup()
        setup.sessions.set(nil)
        #expect(await setup.stream().run() == .signedOut)
        #expect(setup.transport.requests.isEmpty)
    }

    @Test func aBusyServerIsAskedAgainWhenItSays() async throws {
        let setup = Setup()
        let running = Task { await setup.stream().run() }
        try await setup.transport.connection(0).yield(Self.response(429, headers: ["Retry-After": "30"]))
        _ = try await setup.transport.connection(1)
        #expect(setup.log.sleeps.count == 1)
        #expect((setup.log.sleeps.first ?? 0) >= 29)
        running.cancel()
        _ = await running.value
    }
}

// MARK: - Where a served article goes

@Suite struct ServedArticlePlacement {
    let t0 = Rig.t0

    @Test func aServedArticleGoesWhereTheServerStoredItAndIsNotOffered() async throws {
        let store = try await Rig.store()
        // Published at t0, stored by the server ten minutes later, read by
        // the device an hour after that.
        let new = try await Rig.serve(store, [Rig.served("a", published: t0, arrived: t0 + 600)], at: t0 + 4_200)
        #expect(new == 1)
        let row = try await Rig.row(store, "a")
        #expect(row.sortDate == t0 + 600)
        #expect(row.servedAt == t0 + 600)
        #expect(row.sourceID == Rig.feed.id)
        #expect(row.mergeKey == "https://example.com/a")
        let event = try #require(try await Rig.events(store).last)
        #expect(event.how == .server)
        #expect(event.via == .server)
        #expect(!event.offered)
        #expect(try await Rig.offers(store) == 0)
    }

    @Test func aPositionFromICloudStillWins() async throws {
        let store = try await Rig.store()
        try await store.writer.write { db in
            try PendingTimelinePosition(mergeKey: "https://example.com/a", sortDate: Rig.t0 + 30, receivedAt: Rig.t0).insert(db)
        }
        try await Rig.serve(store, [Rig.served("a", published: t0, arrived: t0 + 600)], at: t0 + 700)
        #expect(try await Rig.row(store, "a").sortDate == t0 + 30)
        #expect(try await Rig.events(store).last?.how == .iCloud)
    }

    @Test func twoDevicesGiveTheSameTwoArticlesOnePositionEach() async throws {
        // influx-dev#369, with the feed on the server. The Mac reads both
        // articles as the server stores them; the phone sleeps, keeps the
        // Mac's marker from iCloud, and reads both two hours later.
        let published = (tc: t0, deadline: t0 + 907)
        let arrived = (tc: t0 + 667, deadline: t0 + 1_627)
        let page = [Rig.served("techcrunch", published: published.tc, arrived: arrived.tc),
                    Rig.served("deadline", published: published.deadline, arrived: arrived.deadline)]

        let mac = try await Rig.store()
        try await Rig.fetch(mac, Rig.social, [Rig.post("p0", at: t0 + 600)], at: t0 + 600)
        let macScreen = mac.timelineOnScreen(viewID: SavedView.allID)
        macScreen.show(downTo: t0 + 600)
        try await Rig.serve(mac, [page[0]], at: arrived.tc + 2, next: "1")
        try await Rig.serve(mac, [page[1]], at: arrived.deadline + 2, after: "1", next: "2")
        let macDeadline = try await Rig.row(mac, "deadline")
        #expect(try await mac.moveLastReadMarker(viewID: SavedView.allID, to: (macDeadline.sortDate, macDeadline.mergeKey)))

        let phone = try await Rig.store()
        try await Rig.fetch(phone, Rig.social, [Rig.post("p0", at: t0 + 600), Rig.post("p1", at: t0 + 7_200)], at: t0 + 7_200)
        let read = try await Rig.row(phone, "p1")
        #expect(try await phone.moveLastReadMarker(viewID: SavedView.allID, to: (read.sortDate, read.mergeKey)))
        let phoneScreen = phone.timelineOnScreen(viewID: SavedView.allID)
        phoneScreen.show(downTo: read.sortDate)
        try await Rig.serve(phone, page, at: t0 + 7_860)

        for name in ["techcrunch", "deadline"] {
            let onMac = try await Rig.row(mac, name), onPhone = try await Rig.row(phone, name)
            #expect(onMac.sortDate == onPhone.sortDate)
            // Above the phone's marker: read, not unread rows below it.
            #expect(onPhone.sortDate < read.sortDate)
        }
        #expect(try await Rig.row(phone, "techcrunch").sortDate == arrived.tc)
        #expect(try await Rig.row(phone, "deadline").sortDate == arrived.deadline)
        #expect(try await Rig.offers(mac) == 0)
        #expect(try await Rig.offers(phone) == 0)
        withExtendedLifetime((macScreen, phoneScreen)) {}
    }

    /// A store whose screen shows down to a post 30 seconds after the
    /// server stored the article at t0, which it reads `age` seconds after.
    func placed(age: TimeInterval) async throws -> (TimelineRow, RowEvent, Int) {
        let store = try await Rig.store()
        try await Rig.fetch(store, Rig.social, [Rig.post("p", at: t0 + 30)], at: t0 + 30)
        let screen = store.timelineOnScreen(viewID: SavedView.allID)
        screen.show(downTo: t0 + 30)
        try await Rig.serve(store, [Rig.served("a", published: t0 - 300, arrived: t0)], at: t0 + age)
        let row = try await Rig.row(store, "a")
        let event = try #require(try await Rig.events(store).last)
        let offers = try await Rig.offers(store)
        withExtendedLifetime(screen) {}
        return (row, event, offers)
    }

    @Test func anArticleLessThanAMinuteOldIsHeldBelowTheScreen() async throws {
        let (row, event, offers) = try await placed(age: 59)
        #expect(row.sortDate == t0 + 30.001)
        #expect(row.servedAt == t0)
        #expect(event.how == .belowScreen)
        #expect(event.lineBound == PlacementLine.Bound.Kind.screen.rawValue)
        // This device's alone.
        #expect(!event.offered)
        #expect(offers == 0)
    }

    @Test func anArticleOlderThanAMinuteGoesWhereTheServerStoredIt() async throws {
        let (row, event, offers) = try await placed(age: 61)
        #expect(row.sortDate == t0)
        #expect(event.how == .server)
        #expect(offers == 0)
    }

    @Test func onlyTheScreenHoldsAFreshArticle() async throws {
        // The reader's marker is past where the server stored it, but no
        // timeline is on screen: it goes where the server stored it.
        let store = try await Rig.store()
        try await Rig.fetch(store, Rig.social, [Rig.post("p", at: t0 + 30)], at: t0 + 30)
        let post = try await Rig.row(store, "p")
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (post.sortDate, post.mergeKey)))
        try await Rig.serve(store, [Rig.served("a", published: t0 - 300, arrived: t0)], at: t0 + 10)
        #expect(try await Rig.row(store, "a").sortDate == t0)

        // A screen that ends before where the server stored it holds nothing.
        let other = try await Rig.store()
        let screen = other.timelineOnScreen(viewID: SavedView.allID)
        screen.show(downTo: t0 - 60)
        try await Rig.serve(other, [Rig.served("a", published: t0 - 300, arrived: t0)], at: t0 + 10)
        #expect(try await Rig.row(other, "a").sortDate == t0)
        withExtendedLifetime(screen) {}
    }

    @Test func aDateAheadOfThisClockCountsAsNow() async throws {
        let store = try await Rig.store()
        let now = t0 + 3_600
        try await Rig.serve(store, [
            // A server clock an hour ahead.
            Rig.served("ahead", published: t0, arrived: now + 3_600),
            // One a little ahead keeps the date every device shares.
            Rig.served("slightly", published: t0, arrived: now + 30),
        ], at: now)
        #expect(try await Rig.row(store, "ahead").sortDate == now)
        #expect(try await Rig.row(store, "slightly").sortDate == now + 30)
        let fetched = try await store.writer.read { db in try Date.fetchAll(db, sql: "SELECT fetchedAt FROM item") }
        #expect(fetched.allSatisfy { $0 <= now })
    }

    @Test func startingSyncOverOffersNoServedPosition() async throws {
        let store = try await Rig.store()
        try await Rig.serve(store, [Rig.served("a", published: t0, arrived: t0 + 600)], at: t0 + 700)
        // A row this device held below its line is offered, as before.
        try await Rig.fetch(store, Rig.social, [Rig.post("p", at: t0)], at: t0 + 30)
        let post = try await Rig.row(store, "p")
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (post.sortDate, post.mergeKey)))
        try await Rig.fetch(store, Rig.social, [Rig.post("late", at: t0 - 60)], at: t0 + 800)
        #expect(try await Rig.row(store, "late").sortDate != t0 - 60)
        try await store.resetSync(uploadingEverything: true, at: t0 + 900)
        let offered = try await store.writer.read { db in
            try SyncRecordState.fetchAll(db).filter { $0.type == .timelinePosition }.map(\.key)
        }
        #expect(offered == ["social/late"])
    }

    @Test func aServedCopyOfARowHereJoinsItWhereItIs() async throws {
        let store = try await Rig.store([Rig.feed, Rig.other, Rig.social])
        // The other feed carries the same article, fetched here first.
        try await Rig.fetch(store, Rig.other, [Rig.article("a", published: t0, sourceID: Rig.other.id)], at: t0 + 100)
        let before = try await Rig.row(store, "a")
        let offers = try await Rig.offers(store)
        // A new copy, under its own feed, that joins the row.
        let new = try await Rig.serve(store, [Rig.served("a", published: t0, arrived: t0 + 600)], at: t0 + 700)
        #expect(new == 1)
        let rows = try await store.rows()
        #expect(rows.count == 1)
        #expect(rows.first?.sortDate == before.sortDate)
        #expect(rows.first?.id == before.id)
        // A fetch here placed the row: the served rules don't apply to it.
        #expect(rows.first?.servedAt == nil)
        #expect(try await Rig.offers(store) == offers)
    }

    /// A position as another device sends it to iCloud.
    func position(_ key: String, sortDate: Date, placedAt: Date) throws -> FetchedSyncRecord {
        let payload = try SyncCoding.encode(TimelinePositionPayload(mergeKey: key, sortDate: sortDate, placedAt: placedAt),
                                            for: .timelinePosition)
        return FetchedSyncRecord(record: SyncRecord(type: .timelinePosition, key: key, payload: payload), systemFields: Data("1".utf8))
    }

    @Test func aDeviceThatFetchesItselfSettlesOnOnePositionWithAServedOne() async throws {
        // The served device placed the row where the server stored it,
        // and claims it from then: before a device that fetched the feed
        // itself afterwards. Its position goes up, so both settle on it.
        let served = try await Rig.store()
        try await Rig.serve(served, [Rig.served("a", published: t0, arrived: t0 + 600)], at: t0 + 700)
        let later = try await served.mergeSyncRecords([position("https://example.com/a", sortDate: t0 + 900, placedAt: t0 + 1_000)])
        #expect(try await Rig.row(served, "a").sortDate == t0 + 600)
        #expect(later.toSend.map(\.type) == [.timelinePosition])

        // A device that placed it first wins, as for any row.
        let other = try await Rig.store()
        try await Rig.serve(other, [Rig.served("a", published: t0, arrived: t0 + 600)], at: t0 + 700)
        let earlier = try await other.mergeSyncRecords([position("https://example.com/a", sortDate: t0 + 450, placedAt: t0 + 500)])
        #expect(try await Rig.row(other, "a").sortDate == t0 + 450)
        #expect(earlier.toSend.isEmpty)
    }

    @Test func aRowHeldBelowTheScreenNeverGoesUp() async throws {
        // Held below this device's screen: its place alone. Any position
        // another device sends wins over it, however late it was placed.
        let store = try await Rig.store()
        try await Rig.fetch(store, Rig.social, [Rig.post("p", at: t0 + 30)], at: t0 + 30)
        let screen = store.timelineOnScreen(viewID: SavedView.allID)
        screen.show(downTo: t0 + 30)
        try await Rig.serve(store, [Rig.served("a", published: t0 - 300, arrived: t0)], at: t0 + 10)
        #expect(try await Rig.row(store, "a").sortDate == t0 + 30.001)
        let merged = try await store.mergeSyncRecords([position("https://example.com/a", sortDate: t0 + 900, placedAt: t0 + 1_000)])
        #expect(try await Rig.row(store, "a").sortDate == t0 + 900)
        #expect(merged.toSend.isEmpty)
        withExtendedLifetime(screen) {}
    }

    @Test func theLateMarkShowsOnlyForAnArticleLaterThanOnePoll() async throws {
        let store = try await Rig.store()
        try await Rig.serve(store, [
            Rig.served("on time", published: t0, arrived: t0 + 600),
            Rig.served("late", published: t0, arrived: t0 + 1_200),
            Rig.served("first fetch", published: t0 - 86_400, arrived: t0 - 86_400),
        ], at: t0 + 1_300)
        #expect(try await Rig.row(store, "on time").receivedAt == nil)
        #expect(try await Rig.row(store, "late").receivedAt == t0 + 1_200)
        #expect(try await Rig.row(store, "first fetch").receivedAt == nil)
        #expect(TimelineRow.servedLateAfter > 600 && TimelineRow.servedLateAfter < 1_200)
    }
}

// MARK: - Filing and the merge key

@Suite struct ServedArticleFiling {
    /// The merge key a fetch of `Rig.feed` here gives an entry.
    static func direct(id: String?, url: String?, remoteID: String) -> String {
        ArticleMapper.mergeKey(id: id, url: url.flatMap(URL.init(string:)), source: Rig.feed, remoteID: remoteID)
    }

    static func served(remoteID: String, url: String?, serverKey: String) -> Served {
        let item = Item(sourceID: Rig.feedURL, remoteID: remoteID, kind: .article, mergeKey: serverKey, authorName: "Example",
                        authorHandle: "example.com", body: "body", url: url, publishedAt: Rig.t0, fetchedAt: Rig.t0)
        return Served(item: item, feed: Rig.feedURL, arrivedAt: Rig.t0)
    }

    @Test func eachArticleGetsTheKeyAFetchHereGivesIt() {
        // The entry's own ID, which the feed may name.
        let tag = "tag:example.com,2026:x"
        #expect(InfluxStore.filed(Self.served(remoteID: tag, url: nil, serverKey: tag), under: Rig.feed).mergeKey
            == Self.direct(id: tag, url: nil, remoteID: tag))
        // An ID the feed may not name, and its link, which it may.
        let link = "https://example.com/x"
        #expect(InfluxStore.filed(Self.served(remoteID: "urn:x:1", url: link, serverKey: link), under: Rig.feed).mergeKey
            == Self.direct(id: "urn:x:1", url: link, remoteID: "urn:x:1"))
        // Neither: the key names the source, the device's own, not the
        // server's.
        let fallback = InfluxStore.filed(Self.served(remoteID: "entry-1", url: nil, serverKey: "rss:server-feed#entry-1"), under: Rig.feed)
        #expect(fallback.mergeKey == "rss:https://example.com/feed.xml#entry-1")
        #expect(fallback.mergeKey == Self.direct(id: "entry-1", url: nil, remoteID: "entry-1"))
        // A key on another site is never taken from the server.
        let elsewhere = "https://elsewhere.example.net/x"
        #expect(InfluxStore.filed(Self.served(remoteID: elsewhere, url: elsewhere, serverKey: elsewhere), under: Rig.feed).mergeKey
            == Self.direct(id: elsewhere, url: elsewhere, remoteID: elsewhere))
        let filed = InfluxStore.filed(Self.served(remoteID: tag, url: nil, serverKey: tag), under: Rig.feed)
        #expect(filed.sourceID == Rig.feed.id)
        #expect(filed.id == nil)
    }

    @Test func anArticleOfAFeedWithNoSourceHereIsLeftOut() async throws {
        let store = try await Rig.store()
        let new = try await Rig.serve(store, [Rig.served("o", published: Rig.t0, arrived: Rig.t0, feed: Rig.otherURL)], at: Rig.t0 + 60)
        #expect(new == 0)
        #expect(try await store.rows().isEmpty)
    }

    @Test func aStalePageStoresNothing() async throws {
        let store = try await Rig.store()
        try await Rig.serve(store, [Rig.served("a", published: Rig.t0, arrived: Rig.t0)], at: Rig.t0 + 60, next: "1")
        let stale = try await Rig.serve(store, [Rig.served("b", published: Rig.t0, arrived: Rig.t0)], at: Rig.t0 + 60, after: nil, next: "2")
        #expect(stale == nil)
        #expect(try await store.rows().map(\.body) == ["a"])
        #expect(try await store.servedCursor(key: Rig.key) == "1")
    }
}

// MARK: - The switch

@Suite struct SyncServiceSwitch {
    let t0 = Rig.t0

    @Test func aPassStartedBeforeOptingOutCannotSendNewSubscriptions() async throws {
        let store = try await Rig.store([Rig.feed])
        let server = FakeSyncServer()
        let feeds = Rig.feeds(store, server: server)
        let direct = DirectFetches()
        let connector = try await feeds.feedConnector(direct: direct)
        try #require(connector is SyncServiceConnector)
        try await store.setPreviewPremium(false)
        try await store.save(sources: [Rig.other])

        // A delayed task from the pass still has its original connector.
        let outcome = try await Refresher(store: store).refresh(Rig.feed, with: connector, now: t0)
        #expect(server.puts.isEmpty)
        #expect(server.gets.isEmpty)
        #expect(direct.fetched == [Rig.feed.id])
        #expect(outcome == .fetched(newItems: 0))
        // An earlier feed-list send or stream hint can also run late.
        await #expect(throws: FetchPutOff.self) { try await feeds.pushFeedsIfChanged() }
        await #expect(throws: FetchPutOff.self) { try await feeds.read() }
        #expect(server.puts.isEmpty)
        #expect(server.gets.isEmpty)
        try await store.setPreviewPremium(true)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL, Rig.otherURL]])
    }

    @Test func turningItOnWithAFullStoreDoublesAndMovesNothing() async throws {
        let store = try await Rig.store()
        try await Rig.fetch(store, Rig.feed, [Rig.article("a", published: t0), Rig.article("b", published: t0 + 60)], at: t0 + 120)
        try await Rig.fetch(store, Rig.feed, [Rig.article("c", published: t0 + 200)], at: t0 + 900)
        let before = try await store.rows()
        let events = try await Rig.events(store).count
        let offers = try await Rig.offers(store)

        let new = try await Rig.serve(store, [
            Rig.served("a", published: t0, arrived: t0 + 300),
            Rig.served("b", published: t0 + 60, arrived: t0 + 300),
            Rig.served("c", published: t0 + 200, arrived: t0 + 600),
            Rig.served("d", published: t0 + 1_000, arrived: t0 + 1_200),
        ], at: t0 + 1_300)
        #expect(new == 1)
        let after = try await store.rows()
        #expect(after.count == 4)
        for row in before {
            let now = try #require(after.first { $0.mergeKey == row.mergeKey })
            #expect(now.sortDate == row.sortDate)
            #expect(now.id == row.id)
            #expect(now.servedAt == nil)
        }
        #expect(try await Rig.row(store, "d").sortDate == t0 + 1_200)
        // Only d's placing; nothing for the rows already here.
        #expect(try await Rig.events(store).count == events + 1)
        #expect(try await Rig.offers(store) == offers)
    }

    @Test func turningItOffDoublesAndMovesNothing() async throws {
        let store = try await Rig.store([Rig.feed, Rig.other, Rig.social])
        // The other feed was added while the switch was on: this device
        // never fetched it.
        try await Rig.serve(store, [
            Rig.served("a", published: t0, arrived: t0 + 300),
            Rig.served("o", published: t0, arrived: t0 + 300, feed: Rig.otherURL),
        ], at: t0 + 400)
        #expect(try await store.fetchState(sourceID: Rig.other.id)?.hasFetchedItems == true)
        let before = try await store.rows()
        let read = try await Rig.row(store, "a")
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (read.sortDate, read.mergeKey)))

        try await store.setPreviewPremium(false)
        // The device's own fetch brings what it already has, and one more,
        // dated before the reader's marker.
        try await Rig.fetch(store, Rig.feed, [Rig.article("a", published: t0), Rig.article("b", published: t0 + 100)], at: t0 + 2_000)
        try await Rig.fetch(store, Rig.other, [Rig.article("o", published: t0, sourceID: Rig.other.id, site: "https://example.org"),
                                               Rig.article("p", published: t0 + 100, sourceID: Rig.other.id, site: "https://example.org")],
                            at: t0 + 2_000)
        let after = try await store.rows()
        #expect(after.count == 4)
        for row in before {
            #expect(after.first { $0.mergeKey == row.mergeKey }?.sortDate == row.sortDate)
        }
        // A refresh, not a first fetch: the new articles stay below the
        // reader's marker, as ADR 0041 holds them.
        for name in ["b", "p"] {
            #expect(try await Rig.row(store, name).sortDate > read.sortDate)
        }
        let placings = try await Rig.events(store).filter { $0.kind == .placed && ($0.remoteID?.hasSuffix("/b") == true || $0.remoteID?.hasSuffix("/p") == true) }
        #expect(placings.map(\.via) == [.refresh, .refresh])
        #expect(placings.map(\.how) == [.belowLine, .belowLine])
    }

    @Test func authorizedFeedsIgnoreTheRetiredFeedPreference() async throws {
        let store = try await Rig.store()
        let sessions = FakeSyncSessions()
        let feeds = Rig.feeds(store, server: FakeSyncServer(), sessions: sessions)
        let direct = RSSConnector(client: FakeHTTPClient { _ in .init(status: 404) })
        // The old feed opt-out cleared this setting.
        #expect(try await store.setting("syncService.feeds") == nil)
        #expect(try await feeds.isOn())
        #expect(try await feeds.feedConnector(direct: direct) is SyncServiceConnector)
        // A device not signed in to the server fetches its feeds itself.
        sessions.set(nil)
        #expect(try await !feeds.isOn())
        try await store.setPreviewPremium(false)
        #expect(try await !store.premiumEnabled())
    }
}

// MARK: - The read

@Suite struct SyncServiceReading {
    let t0 = Rig.t0

    func articles(_ count: Int, from start: Int = 0, feed: String = Rig.feedURL) -> [Served] {
        (start..<(start + count)).map { Rig.served("n\($0)", published: t0 + TimeInterval($0), arrived: t0 + TimeInterval($0) + 60, feed: feed) }
    }

    /// A server with 40 articles, read one a page, that calls `atSecond` as
    /// the second page is asked for. Later pages take a moment.
    private func longRead(atSecond: @escaping @Sendable (FakeSyncServer) -> Void) async throws -> (FakeSyncServer, SyncServiceFeeds) {
        let server = FakeSyncServer()
        server.store((0..<40).map { Rig.served("a\($0)", published: Rig.t0 + Double($0), arrived: Rig.t0 + 300) })
        server.beforeAnsweringGet {
            // Runs before the request is counted.
            switch server.gets.count {
            case 0: break
            case 1: atSecond(server)
            default: Thread.sleep(forTimeInterval: 0.01)
            }
        }
        let store = try await Rig.store()
        return (server, Rig.feeds(store, server: server, pageLimit: 1))
    }

    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var _task: Task<Int, any Error>?
        var task: Task<Int, any Error>? {
            get { lock.withLock { _task } }
            set { lock.withLock { _task = newValue } }
        }
    }

    @Test func aReadStopsWhenItsOnlyCallerIsCancelled() async throws {
        let reader = Reader(), started = AsyncStream<Void>.makeStream()
        let (server, feeds) = try await longRead { _ in
            reader.task?.cancel()
            Thread.sleep(forTimeInterval: 0.05)
        }
        reader.task = Task {
            for await _ in started.stream { break }
            return try await feeds.read()
        }
        started.continuation.yield()
        let task = try #require(reader.task)
        await #expect(throws: CancellationError.self) { try await task.value }
        let asked = server.gets.count
        #expect(asked < 40)
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.gets.count == asked)
        // What it left is read by the next one.
        #expect(try await feeds.read() > 0)
        #expect(try await feeds.store.rows().count == 40)
    }

    @Test func aReadGoesOnForTheCallerThatStays() async throws {
        let reader = Reader(), other = Reader(), started = AsyncStream<Void>.makeStream()
        let holder = FeedsBox()
        let (_, feeds) = try await longRead { _ in
            // Another caller joins the read, then the first one leaves.
            other.task = Task { try await holder.feeds?.refresh(); return 0 }
            Thread.sleep(forTimeInterval: 0.05)
            reader.task?.cancel()
            Thread.sleep(forTimeInterval: 0.05)
        }
        holder.feeds = feeds
        reader.task = Task {
            for await _ in started.stream { break }
            return try await feeds.read()
        }
        started.continuation.yield()
        _ = try? await reader.task?.value
        _ = try await other.task?.value
        #expect(try await feeds.store.rows().count == 40)
    }

    /// A request that is stopped fails as a network error does. The caller
    /// that joined the read too late to keep it going must not hear of it.
    @Test func aCallerThatJoinsAStoppedReadGetsOneOfItsOwn() async throws {
        let reader = Reader(), other = Reader(), started = AsyncStream<Void>.makeStream()
        let holder = FeedsBox()
        let (_, feeds) = try await longRead { server in
            reader.task?.cancel()
            Thread.sleep(forTimeInterval: 0.05)
            other.task = Task { try await holder.feeds?.refresh(); return 0 }
            Thread.sleep(forTimeInterval: 0.05)
            server.fail(afterGets: 1)
            server.beforeAnsweringGet { server.fail(afterGets: nil) }
        }
        holder.feeds = feeds
        reader.task = Task {
            for await _ in started.stream { break }
            return try await feeds.read()
        }
        started.continuation.yield()
        _ = try? await reader.task?.value
        _ = try await other.task?.value
        #expect(try await feeds.store.rows().count == 40)
    }

    private final class FeedsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _feeds: SyncServiceFeeds?
        var feeds: SyncServiceFeeds? {
            get { lock.withLock { _feeds } }
            set { lock.withLock { _feeds = newValue } }
        }
    }

    @Test func defaultCatchUpFillsEachPageAndChecksForMore() async throws {
        let store = try await Rig.servingStore()
        let server = FakeSyncServer()
        server.store(articles(501))
        let feeds = Rig.feeds(store, server: server, pageLimit: SyncServiceClient.pageLimit)
        #expect(try await feeds.read() == 501)
        #expect(server.gets == [nil, "seq:500", "seq:501"])
        #expect(try await store.rows().count == 501)
    }

    @Test func theCursorSurvivesACrashBetweenPages() async throws {
        let store = try await Rig.servingStore()
        let server = FakeSyncServer()
        server.store(articles(5))
        server.fail(afterGets: 2)
        await #expect(throws: SyncServiceError.serverError(status: 500)) {
            try await Rig.feeds(store, server: server, pageLimit: 2).read()
        }
        // Each page went in with its cursor.
        #expect(try await store.rows().count == 4)
        #expect(try await store.servedCursor(key: SyncServiceFeeds.stateKey(server: FakeSyncServer.origin, readerID: "reader-0001")) == "seq:4")

        // As after a relaunch: a new reader on the same store.
        server.fail(afterGets: nil)
        let gets = server.gets.count
        let new = try await Rig.feeds(store, server: server, pageLimit: 2).read()
        #expect(new == 1)
        #expect(Array(server.gets.dropFirst(gets)) == ["seq:4", "seq:5"])
        let rows = try await store.rows()
        #expect(rows.count == 5)
        #expect(Set(rows.map(\.mergeKey)).count == 5)
    }

    /// A read belongs to the reader it began as. When the device has signed
    /// in as another reader before a page came back, the page isn't kept
    /// under the first reader's key, and the next read is the new reader's
    /// own, from the start of its list.
    @Test func aPageAnsweredAfterAnotherReaderSignedInIsNotKept() async throws {
        let store = try await Rig.servingStore()
        let server = FakeSyncServer()
        server.store(articles(2))
        let sessions = FakeSyncSessions()
        let feeds = Rig.feeds(store, server: server, sessions: sessions)
        // The fake server knows one token, so the other reader has it too.
        let other = SyncServiceSession(token: FakeSyncSessions.session.token, readerID: "reader-0002")
        server.beforeAnsweringGet { sessions.set(other) }
        await #expect(throws: SyncServiceError.signedOut) { try await feeds.read() }
        // The read that stopped leaves the reader who signed in signed in.
        #expect(await sessions.session() == other)
        #expect(server.gets == [nil])
        #expect(try await store.rows().isEmpty)
        #expect(try await store.servedCursor(key: SyncServiceFeeds.stateKey(server: FakeSyncServer.origin, readerID: "reader-0001")) == nil)

        server.beforeAnsweringGet(nil)
        #expect(try await feeds.read() == 2)
        #expect(server.gets == [nil, nil, "seq:2"])
        #expect(try await store.servedCursor(key: SyncServiceFeeds.stateKey(server: FakeSyncServer.origin, readerID: "reader-0002")) == "seq:2")
        #expect(try await store.servedCursor(key: SyncServiceFeeds.stateKey(server: FakeSyncServer.origin, readerID: "reader-0001")) == nil)
    }

    @Test func turningFeedsOffDuringAPageStopsTheRead() async throws {
        let store = try await Rig.servingStore()
        let server = FakeSyncServer()
        server.store(articles(3))
        let feeds = Rig.feeds(store, server: server, pageLimit: 1)
        server.beforeAnsweringGet {
            // A synced switch arrives while the first request is in flight.
            _ = try? store.writer.write { db in
                try SyncedSetting(key: InfluxStore.previewPremiumKey, value: Data("off".utf8)).upsert(db)
            }
        }
        await #expect(throws: FetchPutOff.self) { try await feeds.read() }
        #expect(try await !store.premiumEnabled())
        #expect(server.gets == [nil])
        #expect(try await store.rows().isEmpty)

        server.beforeAnsweringGet(nil)
        try await store.setPreviewPremium(true)
        #expect(try await feeds.read() == 3)
        #expect(try await store.rows().count == 3)
    }

    @Test func aDeviceThatNeverSentAListSendsNoEmptyOne() async throws {
        // A new install with the switch from iCloud and no feeds yet.
        let store = try await Rig.servingStore([Rig.social])
        let server = FakeSyncServer()
        server.store(articles(2))
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        #expect(server.puts.isEmpty)
        // Nothing could be filed, so nothing was read past.
        #expect(server.gets.isEmpty)
        try await store.save(sources: [Rig.feed])
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL]])
        #expect(try await store.rows().map(\.body) == ["n0", "n1"])
        // The reader removes every feed: that list goes.
        try await store.delete(sourceID: Rig.feed.id)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL], []])
    }

    @Test func theFeedListGoesWhenItChanges() async throws {
        let store = try await Rig.servingStore()
        let server = FakeSyncServer()
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL]])
        try await feeds.read()
        #expect(server.puts.count == 1)

        // A feed added here, on this device or through iCloud: the list
        // goes, and the read starts from the start of the server's.
        server.store(articles(2))
        try await feeds.read()
        let cursorBefore = server.gets.last ?? nil
        #expect(cursorBefore != nil)
        try await store.save(sources: [Rig.other])
        let gets = server.gets.count
        try await feeds.read()
        #expect(server.puts.last == [Rig.otherURL, Rig.feedURL].sorted())
        #expect(server.gets.dropFirst(gets).first == .some(nil))

        // A feed removed: the list goes; the cursor stays.
        try await store.delete(sourceID: Rig.other.id)
        let kept = server.gets.count
        try await feeds.read()
        #expect(server.puts.count == 3)
        #expect(server.puts.last == [Rig.feedURL])
        #expect(server.gets.dropFirst(kept).first != .some(nil))
    }

    @Test func aFeedThatArrivesLaterGetsWhatTheServerHadForIt() async throws {
        let store = try await Rig.servingStore()
        let server = FakeSyncServer()
        let feeds = Rig.feeds(store, server: server)
        // The other device added the feed; this one hasn't heard yet.
        server.store(articles(1, feed: Rig.otherURL) + articles(1, from: 1))
        try await feeds.read()
        #expect(try await store.rows().map(\.body) == ["n1"])
        try await store.save(sources: [Rig.other])
        try await feeds.read()
        let rows = try await store.rows()
        #expect(rows.map(\.body) == ["n0", "n1"])
        #expect(try await Rig.row(store, "n0").sortDate == t0 + 60)
    }

    @Test func readingFromTheStartAgainChangesNothing() async throws {
        let store = try await Rig.servingStore()
        let server = FakeSyncServer()
        server.store(articles(3))
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        let rows = try await store.rows()
        let events = try await Rig.events(store)
        let states = try await store.observeFetchStatesOnce()
        let key = SyncServiceFeeds.stateKey(server: FakeSyncServer.origin, readerID: "reader-0001")
        try await store.notePushedFeeds(PushedFeeds(feeds: [Rig.feedURL], sources: [Rig.feed.id]), key: key, readingFromStart: true)
        #expect(try await feeds.read() == 0)
        #expect(try await store.rows() == rows)
        #expect(try await Rig.events(store) == events)
        #expect(try await Rig.offers(store) == 0)
        #expect(try await store.observeFetchStatesOnce() == states)
    }

    @Test func theConnectorReadsTheServerAndLeavesEachFeedItsCursor() async throws {
        let store = try await Rig.servingStore([Rig.feed, Rig.other, Rig.social])
        let server = FakeSyncServer()
        server.store(articles(2) + articles(1, from: 2, feed: Rig.otherURL))
        let feeds = Rig.feeds(store, server: server)
        let refresher = Refresher(store: store)
        let outcomes = try await refresher.refreshAll([Rig.feed, Rig.other], with: try await Rig.connector(feeds), now: t0 + 600)
        #expect(outcomes == [Rig.feed.id: .fetched(newItems: 0), Rig.other.id: .fetched(newItems: 0)])
        #expect(try await store.rows().count == 3)
        // One read answered both feeds' fetches.
        #expect(server.gets == [nil, "seq:3"])
        #expect(try await store.fetchState(sourceID: Rig.feed.id)?.newerCursor == nil)
    }

    @Test func theConnectorShowsAFailureButNotARefusedSession() async throws {
        let store = try await Rig.servingStore()
        let server = FakeSyncServer()
        server.fail(afterGets: 0)
        let failing = Rig.feeds(store, server: server)
        let outcome = try await Refresher(store: store).refresh(Rig.feed, with: try await Rig.connector(failing), now: t0)
        #expect(outcome == .failed(.badResponse("Influx Premium: HTTP 500")))

        let other = try await Rig.servingStore()
        let signedOut = Rig.feeds(other, server: FakeSyncServer(), sessions: FakeSyncSessions(nil))
        #expect(try await Refresher(store: other).refresh(Rig.feed, with: try await Rig.connector(signedOut), now: t0) == .cancelled)
        #expect(try await other.fetchState(sourceID: Rig.feed.id)?.problem == nil)
    }
}

extension InfluxStore {
    /// Every source's fetch state, once.
    fileprivate func observeFetchStatesOnce() async throws -> [SourceFetchState] {
        try await writer.read { db in try SourceFetchState.order(Column("sourceID")).fetchAll(db) }
    }
}

// MARK: - Which feeds the server serves

/// The feed list holds what the server serves, in its form; every other
/// feed is fetched here; and a served article finds its sources by that
/// form (influx-dev#392).
@Suite struct ServedFeedChoice {
    let t0 = Rig.t0

    static func source(_ address: String) -> Source {
        Source(id: "rss:" + address, kind: .rss, title: address, url: address, colorIndex: 0)
    }

    /// The same article as `Rig.served`, with its own ID or one only its
    /// feed knows.
    static func served(remoteID: String, key: String, arrived: Date) -> Served {
        let item = Item(sourceID: Rig.feedURL, remoteID: remoteID, kind: .article, mergeKey: key, authorName: "Example",
                        authorHandle: "example.com", body: remoteID, publishedAt: arrived - 60, fetchedAt: arrived)
        return Served(item: item, feed: Rig.feedURL, arrivedAt: arrived)
    }

    @Test func theListHoldsWhatTheServerServesInItsFormOnce() async throws {
        let notServed = [
            Self.source("https://nas.example.test/feed.xml"),
            Self.source("https://example.net:8443/feed.xml"),
            Self.source("https://example.com/" + String(repeating: "x", count: SyncServiceFeedAddress.maximumLength)),
            Self.source("not an address"),
        ]
        let served = [
            Rig.feed,
            Self.source("http://Example.org/atom.xml"),
            // One form with the first, under another ID.
            Self.source("https://EXAMPLE.com/feed.xml"),
        ]
        let store = try await Rig.store(served + notServed)
        let server = FakeSyncServer()
        let feeds = Rig.feeds(store, server: server)
        let direct = DirectFetches()
        let connector = try await feeds.feedConnector(direct: direct)
        let outcomes = try await Refresher(store: store).refreshAll(served + notServed, with: connector, now: t0)
        #expect(outcomes.count == 7)
        #expect(outcomes.values.allSatisfy { $0 == .fetched(newItems: 0) }, "\(outcomes)")
        #expect(server.puts == [["https://example.com/feed.xml", "https://example.org/atom.xml"]])
        // Each feed the server doesn't take is fetched here, once.
        #expect(direct.fetched.sorted() == notServed.map(\.id).sorted())
        // One read answered the served feeds.
        #expect(server.gets.count == 1)
    }

    /// A server that holds its answer to the first `PUT` until released,
    /// and applies each list when it answers.
    final class HeldFirstPut: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var held: CheckedContinuation<Void, Never>?
        private var heldOnce = false
        private var _applied: [[String]] = []
        private var _sent = 0

        var applied: [[String]] { lock.withLock { _applied } }
        var isHolding: Bool { lock.withLock { held != nil } }
        var sent: Int { lock.withLock { _sent } }
        func release() { lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { held = nil }; return held }?.resume() }

        func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let list = try SyncServiceCoding.decoder().decode(FeedList.self, from: request.httpBody ?? Data()).feeds
            let hold = lock.withLock { () -> Bool in
                _sent += 1
                defer { heldOnce = true }
                return !heldOnce
            }
            if hold { await withCheckedContinuation { continuation in lock.withLock { held = continuation } } }
            lock.withLock { _applied.append(list) }
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await sendRefusingRedirects(request) }
        func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
            try await sendRefusingRedirects(request)
        }
        func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
            try await sendRefusingRedirects(request)
        }
    }

    @Test func aQueuedListChecksTheSwitchWhenItsTurnComes() async throws {
        let store = try await Rig.store([Rig.feed])
        let http = HeldFirstPut()
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: FakeSyncSessions(), http: http)
        let feeds = SyncServiceFeeds(store: store, client: client)
        let first = Task { try await feeds.pushFeedsIfChanged() }
        try await eventually { http.isHolding }
        let second = Task { try await feeds.pushFeedsIfChanged() }
        try await store.setPreviewPremium(false)
        try await store.save(sources: [Rig.other])
        http.release()
        try await first.value
        await #expect(throws: FetchPutOff.self) { try await second.value }
        #expect(http.applied == [[Rig.feedURL]])
    }

    @Test func aNewerListWaitsForTheOlderToBeAnswered() async throws {
        let store = try await Rig.store([Rig.feed, Rig.other])
        let http = HeldFirstPut()
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: FakeSyncSessions(), http: http)
        let feeds = SyncServiceFeeds(store: store, client: client)
        let first = Task { try await feeds.pushFeedsIfChanged() }
        try await eventually { http.isHolding }
        // The reader removes a feed while the first list is on its way.
        try await store.delete(sourceID: Rig.other.id)
        let second = Task { try await feeds.pushFeedsIfChanged() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(http.sent == 1)
        http.release()
        try await first.value
        try await second.value
        // The server applied the older list first, so it keeps the newer.
        #expect(http.applied == [[Rig.feedURL, Rig.otherURL], [Rig.feedURL]])
    }

    /// A send belongs to the reader it began as: when the device has
    /// signed in as another reader before the answer came, nothing of it
    /// is kept under the first reader's key, and the new reader's first
    /// send is its own.
    @Test func aSendAnsweredAfterAnotherReaderSignedInKeepsNothing() async throws {
        let store = try await Rig.store([Rig.feed])
        let http = HeldFirstPut()
        let sessions = FakeSyncSessions()
        let feeds = SyncServiceFeeds(store: store, client: SyncServiceClient(server: FakeSyncServer.origin, sessions: sessions, http: http))
        let first = Task { try await feeds.pushFeedsIfChanged() }
        try await eventually { http.isHolding }
        sessions.set(SyncServiceSession(token: "session-9876543210", readerID: "reader-0002"))
        http.release()
        await #expect(throws: SyncServiceError.signedOut) { try await first.value }
        #expect(await sessions.session()?.readerID == "reader-0002")
        #expect(try await store.pushedFeeds(key: SyncServiceFeeds.stateKey(server: FakeSyncServer.origin, readerID: "reader-0001")) == nil)

        try await feeds.pushFeedsIfChanged()
        #expect(http.applied == [[Rig.feedURL], [Rig.feedURL]])
        #expect(try await store.pushedFeeds(key: SyncServiceFeeds.stateKey(server: FakeSyncServer.origin, readerID: "reader-0002"))?.feeds == [Rig.feedURL])
    }

    @Test func aRequestBegunAsOneReaderIsNeverSentAsAnother() async throws {
        // An empty list sent as the reader who signed in since would take
        // every feed of theirs off the server.
        let http = HeldFirstPut()
        let sessions = FakeSyncSessions()
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: sessions, http: http)
        let first = FakeSyncSessions.session
        sessions.set(SyncServiceSession(token: "session-9876543210", readerID: "reader-0002"))
        await #expect(throws: SyncServiceError.signedOut) { try await client.putFeeds([], as: first) }
        await #expect(throws: SyncServiceError.signedOut) { _ = try await client.articles(after: nil, as: first) }
        #expect(http.sent == 0)
        #expect(await sessions.session()?.readerID == "reader-0002")
    }

    @Test func aFeedPastTheLimitIsFetchedHere() async throws {
        let sources = (0...SyncServiceFeedAddress.maximumCount).map {
            Self.source("https://feed\(String(format: "%03d", $0)).example.com/feed.xml")
        }
        let store = try await Rig.store(sources)
        let server = FakeSyncServer()
        let feeds = Rig.feeds(store, server: server)
        try await feeds.pushFeedsIfChanged()
        let sent = try #require(server.puts.first)
        #expect(sent.count == SyncServiceFeedAddress.maximumCount)
        // The last in the server's order is the one left out, on every
        // device with these feeds.
        let last = try #require(sources.last)
        #expect(!sent.contains(last.url!))
        let connector = try #require(try await feeds.feedConnector(direct: DirectFetches()) as? SyncServiceConnector)
        #expect(connector.served == Set(sources.dropLast().map(\.id)))
    }

    /// A feed handed back makes room in the list for the first past the
    /// limit, and what the server serves for each is filed.
    @Test func aFeedHandedBackLetsTheNextPastTheLimitIn() async throws {
        let sources = (0...SyncServiceFeedAddress.maximumCount).map {
            Self.source("https://feed\(String(format: "%03d", $0)).example.com/feed.xml")
        }
        let (first, last) = (try #require(sources.first?.url), try #require(sources.last?.url))
        let store = try await Rig.servingStore(sources)
        let server = FakeSyncServer()
        server.unreachable = [first]
        server.store([
            Rig.served("a", published: t0, arrived: t0 + 60, feed: first),
            Rig.served("b", published: t0, arrived: t0 + 120, feed: last),
        ])
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        let sent = try #require(server.puts.last)
        #expect(sent.count == SyncServiceFeedAddress.maximumCount)
        #expect(!sent.contains(first) && sent.contains(last))
        try await feeds.read()
        let bodies = try await store.rows().map(\.body).sorted()
        #expect(bodies == ["a", "b"])
    }

    @Test func aServedArticleFindsASourceStoredInAnotherForm() async throws {
        for address in ["http://Example.com/feed.xml", "https://Example.com:443/feed.xml", "https://example.com./feed.xml"] {
            let source = Self.source(address)
            let store = try await Rig.store([source])
            let new = try await Rig.serve(store, [Rig.served("a", published: t0, arrived: t0 + 60)], at: t0 + 120)
            #expect(new == 1, "\(address)")
            #expect(try await store.remoteIDs(sourceID: source.id) == ["https://example.com/a"], "\(address)")
        }
    }

    /// Two sources with one form each get the article, as a fetch of each
    /// would have stored it, so turning the switch off adds and moves
    /// nothing.
    @Test func twoSourcesWithOneFormEachGetTheArticle() async throws {
        let cleartext = Self.source("http://example.com/feed.xml")
        let store = try await Rig.store([Rig.feed, cleartext])
        let tag = "tag:example.com,2026:shared"
        let new = try await Rig.serve(store, [
            Self.served(remoteID: tag, key: tag, arrived: t0),
            // The server's key names its own source; each copy here gets
            // its source's.
            Self.served(remoteID: "entry-1", key: "rss:https://example.com/feed.xml#entry-1", arrived: t0 + 60),
        ], at: t0 + 600)
        #expect(new == 4)
        for source in [Rig.feed, cleartext] {
            #expect(try await store.remoteIDs(sourceID: source.id) == [tag, "entry-1"])
        }
        // One row for the article with its own ID; one for each source's
        // copy of the other, as two fetches here would show.
        let rows = try await store.rows()
        #expect(rows.map(\.mergeKey).sorted() == ["rss:http://example.com/feed.xml#entry-1", "rss:https://example.com/feed.xml#entry-1", tag])

        try await store.setPreviewPremium(false)
        for source in [Rig.feed, cleartext] {
            let own = [tag, "entry-1"].map { id in
                Item(sourceID: source.id, remoteID: id, kind: .article,
                     mergeKey: ArticleMapper.mergeKey(id: id, url: nil, source: source, remoteID: id), authorName: "Example",
                     authorHandle: "example.com", body: id, publishedAt: t0 - 60, fetchedAt: t0 + 900)
            }
            let request = FetchRequest(direction: .newer, cursor: nil, notBefore: t0 - 30 * 86_400, now: t0 + 900)
            #expect(try await store.record(FetchedPage(items: own, newer: Cursor(rawValue: "n"), older: nil), for: request, sourceID: source.id) == 0)
        }
        #expect(try await store.rows() == rows)
    }

    /// A source whose form the list already holds, synced here after the
    /// read went past that feed's articles, gets them: the read starts
    /// from the start, though the list stays as it was.
    @Test func aSourceOfAFormAlreadySentGetsWhatWasReadBefore() async throws {
        let store = try await Rig.servingStore([Rig.feed])
        let server = FakeSyncServer()
        server.store([Rig.served("a", published: t0, arrived: t0 + 60)])
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        let cleartext = Self.source("http://example.com/feed.xml")
        try await store.save(sources: [cleartext])
        var gets = server.gets.count
        try await feeds.read()
        #expect(server.puts.count == 1)
        #expect(server.gets.dropFirst(gets).first == .some(nil))
        #expect(try await store.remoteIDs(sourceID: cleartext.id) == ["https://example.com/a"])
        #expect(try await store.rows().count == 1)

        // Removing one of them reads on from the cursor.
        try await store.delete(sourceID: cleartext.id)
        gets = server.gets.count
        try await feeds.read()
        #expect(server.puts.count == 1)
        #expect(server.gets.dropFirst(gets).first != .some(nil))
    }

    /// A state written when only the addresses were kept reads on from
    /// its cursor, and keeps the sources from then on.
    @Test func aStateWithoutSourcesReadsOn() async throws {
        let store = try await Rig.servingStore([Rig.feed])
        let server = FakeSyncServer()
        let key = SyncServiceFeeds.stateKey(server: FakeSyncServer.origin, readerID: "reader-0001")
        try await store.writer.write { db in
            try ServedFeedState(key: key, cursor: "seq:1", pushedFeeds: #"["https://example.com/feed.xml"]"#).upsert(db)
        }
        try await Rig.feeds(store, server: server).read()
        #expect(server.puts.isEmpty)
        #expect(server.gets.first == "seq:1")
        #expect(try await store.pushedFeeds(key: key) == PushedFeeds(feeds: [Rig.feedURL], sources: [Rig.feed.id], sentAt: t0 + 3_600))
    }

    /// A direct fetch moves an `http://` feed to its https address, the
    /// form the server keeps: the list is the same, so nothing goes and
    /// the read goes on from its cursor.
    @Test func aMoveToTheServersFormSendsNothing() async throws {
        let cleartext = Self.source("http://Example.org/atom.xml")
        let store = try await Rig.servingStore([Rig.feed, cleartext])
        let server = FakeSyncServer()
        server.store([Rig.served("a", published: t0, arrived: t0 + 60)])
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL, "https://example.org/atom.xml"]])
        #expect(try await store.move(sourceID: cleartext.id, to: "https://Example.org/atom.xml"))
        let gets = server.gets.count
        try await feeds.read()
        #expect(server.puts.count == 1)
        #expect(server.gets.dropFirst(gets).first != .some(nil))
    }
}

// MARK: - Feeds the server hands back

/// A feed the server can't reach comes back to the devices: each fetches
/// it itself from then on and leaves it out of the list it sends, through
/// a synced setting, so every device sends the same list (influx-dev#457).
@Suite struct HandedBackFeeds {
    let t0 = Rig.t0

    @Test func aFeedTheServerHandsBackIsFetchedHereFromThen() async throws {
        let store = try await Rig.servingStore([Rig.feed, Rig.other, Rig.social])
        let server = FakeSyncServer()
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL, Rig.otherURL].sorted()])

        server.unreachable = [Rig.otherURL]
        server.store([Rig.served("a", published: t0, arrived: t0 + 60, feed: Rig.otherURL)])
        try await feeds.read()
        #expect(server.puts.last == [Rig.feedURL])
        #expect(try await store.handedBackFeeds(server: feeds.serverKey) == [Rig.otherURL])
        // What the server kept for it is still filed: a fetch here can't
        // bring back articles that have left the feed.
        #expect(try await store.rows().map(\.body) == ["a"])

        let direct = DirectFetches()
        let connector = try await Rig.connector(feeds, direct: direct)
        _ = try await Refresher(store: store).refreshAll([Rig.feed, Rig.other], with: connector, now: t0 + 600)
        #expect(direct.fetched == [Rig.other.id])

        // The server goes on naming it until it deletes it: nothing more goes.
        try await feeds.read()
        #expect(server.puts.count == 2)
    }

    @Test func anotherDeviceLeavesItOutThroughTheSyncedSetting() async throws {
        let first = try await Rig.servingStore([Rig.feed, Rig.other])
        let server = FakeSyncServer()
        server.unreachable = [Rig.otherURL]
        let feeds = Rig.feeds(first, server: server)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL, Rig.otherURL].sorted(), [Rig.feedURL]])

        // The setting reaches the other device through iCloud.
        let setting = try await first.setting(InfluxStore.syncServiceHandedBackSettingKey)
        let second = try await Rig.servingStore([Rig.feed, Rig.other])
        try await second.setSetting(InfluxStore.syncServiceHandedBackSettingKey, to: setting)
        let quiet = FakeSyncServer()
        try await Rig.feeds(second, server: quiet).read()
        #expect(quiet.puts == [[Rig.feedURL]])
    }

    /// A device that hears of the hand-back through iCloud before it reads
    /// still files what the server kept, though it has no feed left for
    /// the server to fetch.
    @Test func everyFeedHandedBackStillReadsWhatTheServerKept() async throws {
        let setting = #"{"\#(FakeSyncServer.origin.absoluteString)":["\#(Rig.feedURL)"]}"#
        let store = try await Rig.servingStore([Rig.feed])
        try await store.setSetting(InfluxStore.syncServiceHandedBackSettingKey, to: Data(setting.utf8))
        let server = FakeSyncServer()
        let feeds = Rig.feeds(store, server: server)
        #expect(try await store.handedBackFeeds(server: feeds.serverKey) == [Rig.feedURL])
        server.store([Rig.served("a", published: t0, arrived: t0 + 60, feed: Rig.feedURL)])
        try await feeds.read()
        #expect(server.puts.isEmpty)
        #expect(try await store.rows().map(\.body) == ["a"])
    }

    /// A feed handed back before its source reaches this device still gets
    /// what the server kept once the source arrives.
    @Test func aHandedBackFeedThatArrivesLaterGetsWhatTheServerKept() async throws {
        let setting = #"{"\#(FakeSyncServer.origin.absoluteString)":["\#(Rig.otherURL)"]}"#
        let store = try await Rig.servingStore([Rig.feed])
        try await store.setSetting(InfluxStore.syncServiceHandedBackSettingKey, to: Data(setting.utf8))
        let server = FakeSyncServer()
        server.store([
            Rig.served("a", published: t0, arrived: t0 + 60, feed: Rig.otherURL),
            Rig.served("b", published: t0, arrived: t0 + 120, feed: Rig.feedURL),
        ])
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        #expect(try await store.rows().map(\.body) == ["b"])
        try await store.save(sources: [Rig.other])
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL]])
        #expect(try await store.rows().map(\.body).sorted() == ["a", "b"])
    }

    @Test func anotherServerIsOfferedEveryFeed() async throws {
        let store = try await Rig.servingStore([Rig.feed, Rig.other])
        let server = FakeSyncServer()
        server.unreachable = [Rig.otherURL]
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        #expect(try await store.servedFeeds(server: feeds.serverKey).addresses == [Rig.feedURL])
        #expect(try await store.servedFeeds(server: "https://another.example.com").addresses == [Rig.feedURL, Rig.otherURL].sorted())
    }

    @Test func disablingPreviewPreservesHandedBackFeeds() async throws {
        let store = try await Rig.servingStore([Rig.feed, Rig.other])
        let server = FakeSyncServer()
        server.unreachable = [Rig.otherURL]
        let feeds = Rig.feeds(store, server: server)
        try await feeds.read()
        #expect(try await store.handedBackFeeds(server: feeds.serverKey) == [Rig.otherURL])
        try await store.setPreviewPremium(false)
        try await store.setPreviewPremium(true)
        #expect(try await store.handedBackFeeds(server: feeds.serverKey) == [Rig.otherURL])
    }

    /// The server deletes a feed it handed back a week later. A device that
    /// was away all that time never heard, so a list a week old goes again,
    /// and the server tells it then.
    @Test func aListAWeekOldGoesAgain() async throws {
        let store = try await Rig.servingStore([Rig.feed])
        let server = FakeSyncServer()
        let clock = TestClock(t0)
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: FakeSyncSessions(), http: server.http)
        let feeds = SyncServiceFeeds(store: store, client: client, now: { clock.now })
        try await feeds.read()
        clock.advance(6 * 86_400)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL]])
        clock.advance(86_400)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL], [Rig.feedURL]])
    }
}

// MARK: - The subscription

/// While the server refuses for want of a subscription, the device fetches
/// the reader's feeds itself, shows no problem on them, and asks the
/// server again an hour later.
@Suite struct SyncServiceSubscriptionFallback {
    let t0 = Rig.t0

    @Test func aLapsedReaderFetchesHereAndTriesTheServerAgainLater() async throws {
        let store = try await Rig.store()
        let server = FakeSyncServer()
        let clock = TestClock(t0)
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: FakeSyncSessions(), http: server.http)
        let subscription = SyncServiceSubscription(client: client, now: { clock.now })
        let feeds = SyncServiceFeeds(store: store, client: client, freshFor: 0, subscription: subscription, now: { clock.now })
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL]])

        server.lapsed = true
        let direct = DirectFetches()
        let connector = try await Rig.connector(feeds, direct: direct)
        // The feed is fetched here at once, and shows no problem.
        let outcome = try await Refresher(store: store).refresh(Rig.feed, with: connector, now: t0)
        #expect(outcome == .fetched(newItems: 0))
        #expect(direct.fetched == [Rig.feed.id])
        #expect(try await store.fetchState(sourceID: Rig.feed.id)?.problem == nil)
        #expect(await subscription.isLapsed)
        #expect(try await !feeds.isOn())
        #expect(try await feeds.feedConnector(direct: direct) is DirectFetches)
        await #expect(throws: SyncServiceError.refused(status: 403, code: "subscription_required")) { try await feeds.refresh() }

        // An hour on, the server is asked again; once it serves, the list
        // goes again, since the server may have dropped it meanwhile.
        clock.advance(SyncServiceSubscription.recheckAfter)
        #expect(try await feeds.isOn())
        server.lapsed = false
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL], [Rig.feedURL]])
        #expect(await !subscription.isLapsed)
    }

    @Test func storeRechecksRefusedAccessBeforeServingAfterRenewal() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [Rig.feed])
        let server = FakeSyncServer(), clock = TestClock(t0)
        let http = server.http
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: FakeSyncSessions(), http: http)
        let access = SyncServiceSubscription(client: client, requiresPurchase: true, now: { clock.now })
        let purchases = SyncServicePurchases(productID: FakeAppStore.productID, subscription: access, store: FakeAppStore())
        let feeds = SyncServiceFeeds(store: store, client: client, subscription: access)
        await purchases.start()
        try await feeds.read()
        server.lapsed = true
        await #expect(throws: SyncServiceError.refused(status: 403, code: "subscription_required")) { try await feeds.read() }
        let afterRefusal = http.requests.count
        clock.advance(SyncServiceSubscription.recheckAfter - 1)
        #expect(try await !feeds.isOn())
        #expect(http.requests.count == afterRefusal)

        // A negative check starts another cooldown without sending feeds.
        clock.advance(1)
        #expect(try await !feeds.isOn())
        #expect(await purchases.status.subscription?.active == false)
        server.lapsed = false
        #expect(try await !feeds.isOn())
        #expect(http.requests.dropFirst(afterRefusal).map { $0.url?.path } == [SyncServiceContract.Path.subscription])
        clock.advance(SyncServiceSubscription.recheckAfter)
        #expect(try await feeds.isOn())
        #expect(await purchases.status.subscription?.active == true)
        #expect(http.requests.count == afterRefusal + 2)
        try await feeds.read()
        #expect(server.puts == [[Rig.feedURL], [Rig.feedURL]])
        await purchases.stop()
    }

    @Test func storeBuildNeedsAnActivePurchaseEvenWithAPreviewChoice() async throws {
        let store = try InfluxStore.inMemory()
        try await store.setSetting(InfluxStore.previewPremiumKey, to: Data("on".utf8))
        let answer = Locked(#"{"accountToken":"11111111-2222-4333-8444-555555555555","active":false,"required":false}"#)
        let http = FakeHTTPClient { _ in .init(status: 200, text: answer.value) }
        let sessions = FakeSyncSessions()
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: sessions, http: http)
        let access = SyncServiceSubscription(client: client, requiresPurchase: true)
        let feeds = SyncServiceFeeds(store: store, client: client, subscription: access)
        #expect(try await !feeds.isOn())
        try await access.refresh()
        #expect(try await feeds.feedConnector(direct: DirectFetches()) is DirectFetches)
        answer.value = #"{"accountToken":"11111111-2222-4333-8444-555555555555","active":true,"required":true}"#
        try await access.refresh()
        #expect(try await feeds.isOn())
        sessions.set(SyncServiceSession(token: "other", readerID: "other"))
        #expect(try await !feeds.isOn())
    }

    @Test func readingTheSubscriptionSaysWhetherTheServerServes() async throws {
        let answer = Locked(#"{"accountToken":"11111111-2222-4333-8444-555555555555","active":false,"required":true}"#)
        let http = FakeHTTPClient { _ in .init(status: 200, headers: ["Content-Type": "application/json"], text: answer.value) }
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: FakeSyncSessions(), http: http)
        let subscription = SyncServiceSubscription(client: client, now: { Rig.t0 })
        let lapsed = try await subscription.refresh()
        #expect(!lapsed.serves && lapsed.accountTokenUUID == UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
        #expect(await subscription.isLapsed)
        #expect(await !subscription.allowsServedFeeds())

        answer.value = #"{"accountToken":"11111111-2222-4333-8444-555555555555","active":true,"expiresAt":"2026-12-31T09:30:00.000Z","required":true}"#
        #expect(try await subscription.submitPurchase(signedTransaction: "a.b.c").serves)
        #expect(await !subscription.isLapsed)
        #expect(await subscription.allowsServedFeeds())

        // A server without the requirement serves a reader who never paid.
        answer.value = #"{"accountToken":"11111111-2222-4333-8444-555555555555","active":false,"required":false}"#
        #expect(try await subscription.refresh().serves)
        #expect(await !subscription.isLapsed)

        let request = try #require(http.requests.dropFirst().first)
        #expect(request.httpMethod == "POST" && request.url?.path == "/v1/subscription")
        let sent = try SyncServiceCoding.decoder().decode(PurchaseRequest.self, from: request.httpBody ?? Data())
        #expect(sent == PurchaseRequest(signedTransaction: "a.b.c"))
    }

    @Test func aRefusedPurchaseSaysSo() async throws {
        let http = FakeHTTPClient { _ in .init(status: 403, text: #"{"error":"purchase_refused"}"#) }
        let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: FakeSyncSessions(), http: http)
        do {
            _ = try await client.submitPurchase(signedTransaction: "a.b.c")
            Issue.record("taken")
        } catch {
            #expect(error.isPurchaseRefused && !error.isSubscriptionRequired)
        }
    }
}

private final class Locked: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: String
    init(_ value: String) { _value = value }
    var value: String {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
