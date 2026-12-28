import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import InfluxKit

private let instance = URL(string: "https://example.social")!
private let fetchedAt = Date(timeIntervalSince1970: 1_793_000_000)
private let home = MastodonMapper.homeSource(accountID: "@me@example.social", colorIndex: 1)
private let streamURL = URL(string: "wss://streaming.example.social/api/v1/streaming?stream=user")!

private func instanceInfo(streaming: String?) -> Data {
    let urls = streaming.map { #"{"streaming":"\#($0)"}"# } ?? "{}"
    return Data(#"{"domain":"example.social","configuration":{"urls":\#(urls)}}"#.utf8)
}

/// The home-timeline fixture's statuses as JSON, newest first: ids ending
/// 5 down to 1, then a filtered one (0) and 999.
private func statusJSON() throws -> [String] {
    let url = try #require(Bundle.module.url(forResource: "home-timeline", withExtension: "json", subdirectory: "Fixtures/mastodon"))
    let array = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any])
    return try array.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
}

private func message(_ event: String, payload: String) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: ["stream": ["user"], "event": event, "payload": payload]), as: UTF8.self)
}

@Suite struct MastodonStreamParsing {
    @Test func theStreamIsOnTheInstanceOrASubdomainOverWSS() {
        #expect(MastodonStreaming.userStreamURL(instanceInfo: instanceInfo(streaming: "wss://streaming.example.social"), instance: instance) == streamURL)
        #expect(MastodonStreaming.userStreamURL(instanceInfo: instanceInfo(streaming: "wss://example.social/"), instance: instance)
            == URL(string: "wss://example.social/api/v1/streaming?stream=user"))
        // The token goes there, so nowhere else.
        for refused in ["wss://example.com", "wss://notexample.social", "https://streaming.example.social", "ws://example.social",
                        "wss://user:pass@example.social"] {
            #expect(MastodonStreaming.userStreamURL(instanceInfo: instanceInfo(streaming: refused), instance: instance) == nil, "\(refused)")
        }
        #expect(MastodonStreaming.userStreamURL(instanceInfo: instanceInfo(streaming: nil), instance: instance) == nil)
        #expect(MastodonStreaming.userStreamURL(instanceInfo: Data("not json".utf8), instance: instance) == nil)
    }

    @Test func messagesAreReadByTheirEvent() throws {
        let status = try #require(try statusJSON().first)
        guard case .update(let update)? = MastodonStreaming.event(fromMessage: try message("update", payload: status)) else {
            Issue.record("not an update")
            return
        }
        #expect(update.id == "113400000000000005")
        #expect(MastodonStreaming.event(fromMessage: try message("status.update", payload: status)) == .statusUpdate(id: "113400000000000005"))
        #expect(MastodonStreaming.event(fromMessage: try message("delete", payload: "113400000000000005")) == .delete(id: "113400000000000005"))
        #expect(MastodonStreaming.event(fromMessage: try message("notification", payload: "{}")) == .other("notification"))
        #expect(MastodonStreaming.event(fromMessage: try message("update", payload: "{}")) == nil)
        #expect(MastodonStreaming.event(fromMessage: "garbage") == nil)
    }

    @Test func reconnectingBacksOffFromASecondToTwoMinutes() {
        #expect((0...8).map { MastodonStreaming.reconnectDelay(attempt: $0) } == [1, 2, 4, 8, 16, 32, 64, 120, 120])
        #expect(MastodonStreaming.reconnectDelay(attempt: 10_000) == 120)
        #expect(MastodonStreaming.reconnectDelay(attempt: 7, jitter: 1.1) == 132)
    }

    @Test func theTokenGoesInTheHeaderNeverTheURL() async throws {
        let transport = ScriptedTransport()
        let connector = MastodonConnector(accountID: "@me@example.social", instance: instance, accessToken: "secret-token",
                                          http: FakeHTTPClient { _ in .init(status: 404) })
        _ = connector.openUserStream(at: streamURL, with: transport)
        let opened = try #require(transport.opened.first)
        #expect(opened.bearer == "secret-token")
        #expect(!opened.url.absoluteString.contains("secret-token"))
    }
}

@Suite struct MastodonHomeStreaming {
    /// A home timeline whose newest page, asked for without a cursor, is
    /// `firstPage`; asked with `min_id`, `newer`.
    private final class Server: @unchecked Sendable {
        let lock = NSLock()
        var firstPage: [String] = []
        var newer: [String] = []
        var instanceStatus = 200
        var streaming: String? = "wss://streaming.example.social"
        var homeRequests = 0
        /// When set, the whole home timeline by ID, oldest first, paged as
        /// Mastodon does: `min_id` gets the 40 straight after it. `status`
        /// makes each status's JSON, and a page after `failsFrom` requests
        /// fails.
        var timeline: [Int] = []
        var status: @Sendable (Int) -> String = { _ in "{}" }
        var failsFrom = Int.max

        private func page(_ query: [URLQueryItem]) -> [String] {
            let after = query.first { $0.name == "min_id" }?.value.flatMap { Int($0) }
            let page = after.map { after in Array(timeline.filter { $0 > after }.prefix(40)) } ?? Array(timeline.suffix(40))
            return page.reversed().map(status)
        }

        lazy var http = FakeHTTPClient { [unowned self] request in
            lock.withLock {
                switch request.url!.path() {
                case "/api/v2/instance":
                    return instanceStatus == 200 ? .init(body: instanceInfo(streaming: streaming)) : .init(status: instanceStatus)
                case "/api/v1/timelines/home":
                    homeRequests += 1
                    let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    if homeRequests > failsFrom { return .init(status: 500) }
                    if !timeline.isEmpty { return .init(text: "[" + page(query).joined(separator: ",") + "]") }
                    let page = query.contains { $0.name == "min_id" } ? newer : firstPage
                    return .init(text: "[" + page.joined(separator: ",") + "]")
                default:
                    return .init(status: 404)
                }
            }
        }
    }

    private final class Log: @unchecked Sendable {
        let lock = NSLock()
        var events: [String] = []
        var sleeps: [TimeInterval] = []
        func note(_ event: String) { lock.withLock { events.append(event) } }
        var all: [String] { lock.withLock { events } }
    }

    private struct Rig {
        let server = Server()
        let transport = ScriptedTransport()
        let log = Log()
        let store: InfluxStore
        let connector: MastodonConnector

        init() throws {
            store = try InfluxStore.inMemory()
            connector = MastodonConnector(accountID: "@me@example.social", instance: instance, accessToken: "t", colorIndex: 1,
                                          http: server.http, resolver: .testing(server.http))
        }

        func stream(closeGapFails: Bool = false) -> MastodonHomeStream {
            let log = log, store = store, connector = connector
            let hooks = MastodonHomeStream.Hooks(
                closeGap: {
                    log.note("gap")
                    let outcome = try? await Refresher(store: store).refresh(home, with: connector, now: fetchedAt)
                    if case .fetched = outcome { return !closeGapFails }
                    return false
                },
                live: { log.note($0 ? "live" : "not live") },
                refused: { log.note("refused") }
            )
            return MastodonHomeStream(connector: connector, home: home, store: store, transport: transport, hooks: hooks,
                                      batchWindow: .milliseconds(100), busyPause: .milliseconds(10),
                                      sleep: { duration in
                                          log.lock.withLock { log.sleeps.append(TimeInterval(duration.components.seconds)) }
                                          try Task.checkCancellation()
                                      },
                                      jitter: { 1 }, now: { fetchedAt })
        }
    }

    @Test func aBurstIsOneWriteAtTheBottomAndMovesTheCursor() async throws {
        let rig = try Rig()
        let statuses = try statusJSON()
        rig.server.firstPage = Array(statuses[3...])
        try await rig.store.save(sources: [home])
        let stream = rig.stream()
        let running = Task { await stream.run() }
        let connection = try await rig.transport.connection(0)
        connection.yield(.opened)
        try await until { rig.log.all == ["gap", "live"] }
        let before = try await rig.store.rows().map(\.mergeKey)
        let rows = RowDeliveries(rig.store)
        try await rows.settle()

        for status in statuses[..<3].reversed() {
            connection.yield(.message(try message("update", payload: status)))
        }
        connection.yield(.message(try message("notification", payload: "{}")))
        connection.yield(.message(try message("delete", payload: "1")))
        try await until { try await rig.store.rows().count == before.count + 3 }
        try await rows.settle()
        // One delivery for the burst of three new rows.
        #expect(rows.count == 2)
        let after = try await rig.store.rows().map(\.mergeKey)
        #expect(Array(after.prefix(before.count)) == before)
        #expect(try await rig.store.fetchState(sourceID: home.id)?.newerCursor == Cursor(rawValue: "113400000000000005"))

        // A poll that brings the same posts adds no rows: one row per post.
        rig.server.newer = Array(statuses[..<3])
        _ = try await Refresher(store: rig.store).refresh(home, with: rig.connector, direction: .newer, now: fetchedAt.addingTimeInterval(60))
        #expect(try await rig.store.rows().map(\.mergeKey) == after)

        running.cancel()
        #expect(await running.value == .cancelled)
        #expect(rig.log.all == ["gap", "live", "not live"])
    }

    @Test func aStreamWhoseGapStayedOpenLeavesTheCursor() async throws {
        let rig = try Rig()
        let statuses = try statusJSON()
        rig.server.firstPage = Array(statuses[3...])
        try await rig.store.save(sources: [home])
        let stream = rig.stream(closeGapFails: true)
        let running = Task { await stream.run() }
        let connection = try await rig.transport.connection(0)
        connection.yield(.opened)
        try await until { rig.log.all == ["gap", "live"] }
        let cursor = try await rig.store.fetchState(sourceID: home.id)?.newerCursor
        connection.yield(.message(try message("update", payload: statuses[0])))
        try await until { try await rig.store.remoteIDs(sourceID: home.id).contains("113400000000000005") }
        #expect(try await rig.store.fetchState(sourceID: home.id)?.newerCursor == cursor)
        running.cancel()
        _ = await running.value
    }

    /// The reader has 10 posts and comes back after `missed` more. IDs are
    /// 1001 on, a minute apart.
    private func away(missing missed: Int) async throws -> (rig: Rig, last: Int) {
        let rig = try Rig()
        let template = try statusJSON()[4]
        rig.server.status = { id in Self.status(id, from: template) }
        rig.server.timeline = Array(1001...1010)
        try await rig.store.save(sources: [home])
        _ = try await Refresher(store: rig.store).refresh(home, with: rig.connector, now: fetchedAt)
        #expect(try await rig.store.rows().count == 10)
        rig.server.lock.withLock {
            rig.server.homeRequests = 0
            rig.server.timeline = Array(1001...(1010 + missed))
        }
        return (rig, 1010 + missed)
    }

    private static func status(_ id: Int, from template: String) -> String {
        var json = try! JSONSerialization.jsonObject(with: Data(template.utf8)) as! [String: Any]
        json["id"] = String(id)
        json["uri"] = "https://example.social/users/ana/statuses/\(id)"
        json["url"] = "https://example.social/@ana/\(id)"
        json["created_at"] = fetchedAt.addingTimeInterval(TimeInterval(id - 3000) * 60).ISO8601Format()
        json["card"] = nil
        return String(decoding: try! JSONSerialization.data(withJSONObject: json), as: UTF8.self)
    }

    /// The stream takes over only once everything before it is stored: the
    /// first streamed post moves the cursor to itself, and nothing asks for
    /// what is behind the cursor again.
    @Test func everythingMissedIsReadBeforeTheStreamTakesOver() async throws {
        let (rig, last) = try await away(missing: 120)
        let stream = rig.stream()
        let running = Task { await stream.run() }
        let connection = try await rig.transport.connection(0)
        connection.yield(.opened)
        try await until { rig.log.all == ["gap", "live"] }
        #expect(try await rig.store.rows().count == 130)
        // Three full pages and the empty one that ends them.
        #expect(rig.server.lock.withLock { rig.server.homeRequests } == 4)

        let next = last + 1
        rig.server.lock.withLock { rig.server.timeline.append(next) }
        connection.yield(.message(try message("update", payload: rig.server.status(next))))
        try await until { try await rig.store.rows().count == 131 }
        #expect(try await rig.store.fetchState(sourceID: home.id)?.newerCursor == Cursor(rawValue: String(next)))
        #expect(try await rig.store.remoteIDs(sourceID: home.id) == Set((1001...next).map(String.init)))
        running.cancel()
        _ = await running.value
    }

    /// Past the most pages one refresh reads, the cursor stays behind the
    /// stream, and the next poll goes on from it.
    @Test func moreThanOneRefreshReadsIsLeftToTheNextPoll() async throws {
        let (rig, last) = try await away(missing: 40 * Refresher.maxNewerPages + 30)
        let stream = rig.stream()
        let running = Task { await stream.run() }
        let connection = try await rig.transport.connection(0)
        connection.yield(.opened)
        // 800 posts to read, on a machine that may be busy.
        try await until(within: .seconds(30)) { rig.log.all == ["gap", "live"] }
        let cursor = try await rig.store.fetchState(sourceID: home.id)?.newerCursor
        #expect(cursor == Cursor(rawValue: String(last - 30)))
        let next = last + 1
        rig.server.lock.withLock { rig.server.timeline.append(next) }
        connection.yield(.message(try message("update", payload: rig.server.status(next))))
        try await until { try await rig.store.remoteIDs(sourceID: home.id).contains(String(next)) }
        #expect(try await rig.store.fetchState(sourceID: home.id)?.newerCursor == cursor)
        #expect(try await Refresher(store: rig.store).refresh(home, with: rig.connector, now: fetchedAt) == .fetched(newItems: 30))
        #expect(try await rig.store.remoteIDs(sourceID: home.id) == Set((1001...next).map(String.init)))
        running.cancel()
        _ = await running.value
    }

    /// A pass goes on to the next account once a source has had its time,
    /// and the source is due again at once.
    @Test func aLongCatchUpLetsTheOthersHaveTheirTurn() async throws {
        let (rig, last) = try await away(missing: 100)
        let refresher = Refresher(store: rig.store)
        let first = try await refresher.refresh(home, with: rig.connector, now: fetchedAt, catchUpLimit: .zero)
        #expect(first == .partly(newItems: 40))
        #expect(rig.server.lock.withLock { rig.server.homeRequests } == 1)
        var schedule = RefreshSchedule(jitter: { 1 })
        schedule.finish(home.id, first, at: fetchedAt)
        #expect(schedule.isDue(home.id, interval: RefreshCadence.slow, at: fetchedAt))
        let rest = try await refresher.refresh(home, with: rig.connector, now: fetchedAt)
        #expect(rest == .fetched(newItems: 60))
        schedule.finish(home.id, rest, at: fetchedAt)
        #expect(!schedule.isDue(home.id, interval: RefreshCadence.slow, at: fetchedAt))
        #expect(try await rig.store.remoteIDs(sourceID: home.id) == Set((1001...last).map(String.init)))
    }

    /// Pages read before one that fails are kept, with their cursor.
    @Test func aCatchUpThatFailsKeepsWhatItRead() async throws {
        let (rig, last) = try await away(missing: 100)
        rig.server.lock.withLock { rig.server.failsFrom = 2 }
        guard case .failed = try await Refresher(store: rig.store).refresh(home, with: rig.connector, now: fetchedAt) else {
            Issue.record("not failed")
            return
        }
        #expect(try await rig.store.rows().count == 90)
        #expect(try await rig.store.fetchState(sourceID: home.id)?.newerCursor == Cursor(rawValue: String(last - 20)))
        rig.server.lock.withLock { rig.server.failsFrom = .max }
        #expect(try await Refresher(store: rig.store).refresh(home, with: rig.connector, now: fetchedAt) == .fetched(newItems: 20))
    }

    /// A quiet timeline costs one request, and an instance that ignores
    /// `min_id` isn't asked for ever.
    @Test func aShortOrRepeatedPageEndsTheCatchUp() async throws {
        let (rig, _) = try await away(missing: 5)
        #expect(try await Refresher(store: rig.store).refresh(home, with: rig.connector, now: fetchedAt) == .fetched(newItems: 5))
        #expect(rig.server.lock.withLock { rig.server.homeRequests } == 1)

        let other = try await away(missing: 0).rig
        let page = (0..<40).map { Self.status(1011 + $0, from: other.server.status(1010)) }
        other.server.lock.withLock {
            other.server.timeline = []
            other.server.newer = page.reversed()
        }
        #expect(try await Refresher(store: other.store).refresh(home, with: other.connector, now: fetchedAt) == .fetched(newItems: 40))
        #expect(other.server.lock.withLock { other.server.homeRequests } == 2)
    }

    @Test func postsLeftToThePollKeepTheCursorBehindThem() async throws {
        let rig = try Rig()
        let statuses = try statusJSON()
        rig.server.firstPage = Array(statuses[3...])
        try await rig.store.save(sources: [home])
        let stream = rig.stream()
        let running = Task { await stream.run() }
        let connection = try await rig.transport.connection(0)
        connection.yield(.opened)
        try await until { rig.log.all == ["gap", "live"] }
        let cursor = try await rig.store.fetchState(sourceID: home.id)?.newerCursor
        // A fetch holds the home timeline for longer than a write waits.
        #expect(rig.store.beginRefresh(of: home.id))
        connection.yield(.message(try message("update", payload: statuses[2])))
        try await Task.sleep(for: .milliseconds(400))
        rig.store.endRefresh(of: home.id)
        #expect(try await !rig.store.remoteIDs(sourceID: home.id).contains("113400000000000003"))
        // A later post is stored, but the cursor stays where the poll finds the first.
        connection.yield(.message(try message("update", payload: statuses[0])))
        try await until { try await rig.store.remoteIDs(sourceID: home.id).contains("113400000000000005") }
        #expect(try await rig.store.fetchState(sourceID: home.id)?.newerCursor == cursor)
        running.cancel()
        _ = await running.value
    }

    @Test func aDropPollsAgainAndReconnectsWithBackOff() async throws {
        let rig = try Rig()
        rig.server.firstPage = try Array(statusJSON()[3...])
        try await rig.store.save(sources: [home])
        let stream = rig.stream()
        let running = Task { await stream.run() }
        // Fails before opening twice, then opens and drops.
        try await rig.transport.connection(0).finish(throwing: MastodonStreamFailure.dropped)
        try await rig.transport.connection(1).finish(throwing: URLError(.networkConnectionLost))
        let third = try await rig.transport.connection(2)
        third.yield(.opened)
        try await until { rig.log.all == ["gap", "live"] }
        third.finish(throwing: MastodonStreamFailure.dropped)
        let fourth = try await rig.transport.connection(3)
        try await until { rig.log.all == ["gap", "live", "not live"] }
        // Each failure in a row waits longer; an open connection starts over.
        #expect(rig.log.lock.withLock { rig.log.sleeps } == [1, 2, 1])
        fourth.yield(.opened)
        try await until { rig.log.all == ["gap", "live", "not live", "gap", "live"] }
        running.cancel()
        #expect(await running.value == .cancelled)
        #expect(rig.transport.closed >= 4)
    }

    @Test func aRefusedTokenEndsTheStreamAndSaysSo() async throws {
        let rig = try Rig()
        let stream = rig.stream()
        let running = Task { await stream.run() }
        let connection = try await rig.transport.connection(0)
        connection.finish(throwing: MastodonStreamFailure.unauthorized)
        #expect(await running.value == .refused)
        #expect(rig.log.all == ["refused"])

        // Refused when finding the stream, too.
        let other = try Rig()
        other.server.instanceStatus = 401
        #expect(await other.stream().run() == .refused)
        #expect(other.transport.opened.isEmpty)
    }

    @Test(arguments: [404, 403, 500])
    func anInstanceWithoutAStreamLeavesPolling(status: Int) async throws {
        let rig = try Rig()
        rig.server.instanceStatus = status
        #expect(await rig.stream().run() == .unavailable)
        #expect(rig.transport.opened.isEmpty)
        #expect(rig.log.all.isEmpty)
    }

    @Test func anInstanceThatNamesNoStreamLeavesPolling() async throws {
        let rig = try Rig()
        rig.server.streaming = nil
        #expect(await rig.stream().run() == .unavailable)
        // A stream refused at the handshake does too.
        let other = try Rig()
        let running = Task { await other.stream().run() }
        try await other.transport.connection(0).finish(throwing: MastodonStreamFailure.unavailable)
        #expect(await running.value == .unavailable)
    }

    @Test(arguments: [false, true])
    func aLivePostDoesNotUndoARefusedFetch(rateLimited: Bool) async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home])
        let refresher = Refresher(store: store)
        let start = Refresher.request(for: home, direction: .newer, cursor: nil, now: fetchedAt)
        let cursor = Cursor(rawValue: "100")
        let page = FetchedPage(items: [], newer: cursor, older: nil)
        try await store.record(page, for: start, sourceID: home.id)
        let until = fetchedAt.addingTimeInterval(300)
        let error: ConnectorError = rateLimited ? .rateLimited(retryAfter: until) : .unauthorized
        let failedAt = fetchedAt.addingTimeInterval(1)
        try await store.recordFailure(error, sourceID: home.id, at: failedAt)

        // The stream is connected but the catch-up fetch failed.
        let item = try #require(MastodonMapper.item(from: try Mastodon.decoder().decode(Mastodon.Status.self, from: Data(try statusJSON()[0].utf8)),
                                                    source: home.id, instanceHost: "example.social", fetchedAt: fetchedAt))
        let result = try await refresher.recordStreamed([item], for: home, now: fetchedAt.addingTimeInterval(2)) { $0 }
        #expect(result == .stored(newItems: 1))
        let state = try #require(try await store.fetchState(sourceID: home.id))
        #expect(state.problem == (rateLimited ? .rateLimited : .signedOut))
        #expect(state.problemSince == failedAt)
        #expect(state.retryAfter == (rateLimited ? until : nil))
        #expect(state.lastSuccessAt == fetchedAt)
        #expect(state.newerCursor == cursor)

        let retry = Refresher.request(for: home, direction: .newer, cursor: cursor, now: until)
        try await store.record(page, for: retry, sourceID: home.id)
        let recovered = try #require(try await store.fetchState(sourceID: home.id))
        #expect(recovered.problem == nil)
        #expect(recovered.retryAfter == nil)
        #expect(recovered.lastSuccessAt == until)
    }

    @Test func aStreamBeforeTheFirstFetchStoresNothing() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home])
        let item = try #require(MastodonMapper.item(from: try Mastodon.decoder().decode(Mastodon.Status.self, from: Data(try statusJSON()[0].utf8)),
                                                    source: home.id, instanceHost: "example.social", fetchedAt: fetchedAt))
        #expect(try await Refresher(store: store).recordStreamed([item], for: home, now: fetchedAt) { $0 } == .notFetchedYet)
        #expect(try await store.rows().isEmpty)
    }
}

/// Polls `condition` until it holds, for at most `limit`.
private func until(within limit: Duration = .seconds(10), _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("timed out")
}

/// A transport whose connections the test drives.
final class ScriptedTransport: MastodonStreamTransport, @unchecked Sendable {
    typealias Connection = AsyncThrowingStream<MastodonStreamFrame, any Error>.Continuation
    private let lock = NSLock()
    private var _opened: [(url: URL, bearer: String)] = []
    private var connections: [Connection] = []
    private var _closed = 0

    var opened: [(url: URL, bearer: String)] { lock.withLock { _opened } }
    var closed: Int { lock.withLock { _closed } }

    func open(_ url: URL, bearer: String) -> AsyncThrowingStream<MastodonStreamFrame, any Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in self?.lock.withLock { self?._closed += 1 } }
            lock.withLock {
                _opened.append((url, bearer))
                connections.append(continuation)
            }
        }
    }

    /// The `index`th connection, once it has been opened.
    func connection(_ index: Int) async throws -> Connection {
        for _ in 0..<400 {
            if let connection = lock.withLock({ connections.count > index ? connections[index] : nil }) { return connection }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CancellationError()
    }
}

/// Counts what the timeline's observation delivers.
private final class RowDeliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    private var task: Task<Void, Never>?
    var count: Int { lock.withLock { _count } }

    init(_ store: InfluxStore) {
        let rows = store.observeRows()
        task = Task { [weak self] in
            do { for try await _ in rows { self?.lock.withLock { self?._count += 1 } } } catch {}
        }
    }

    deinit { task?.cancel() }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }
}
