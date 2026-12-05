import Foundation

/// The reader's feeds read from Influx Sync, the optional server, instead
/// of fetched by this device (ADR 0045).
///
/// A read sends the feed list first when it has changed since this device
/// last sent it (`PUT /v1/feeds`), then reads the server's list of articles
/// after the stored cursor, a page at a time, until nothing newer is left
/// (`GET /v1/articles`). Each page is stored with the cursor it moves to in
/// one transaction (`Refresher.recordServed`), so a read cut off between
/// pages, by a crash or anything else, starts again from the last page
/// stored and loses nothing.
///
/// One read runs at a time. A read asked for while one is under way
/// (`read()`) gets one more after it, however many are asked for, so a
/// change the server announced meanwhile is read; a fetch of a feed
/// (`SyncServiceConnector`) only waits for the read under way, or is
/// answered by one that ended moments ago.
public actor SyncServiceFeeds {
    public nonisolated let store: InfluxStore
    public nonisolated let client: SyncServiceClient
    private let pageLimit: Int
    private let maxPages: Int
    private let freshFor: TimeInterval
    private let now: @Sendable () -> Date

    /// Reads asked for, and the latest of them a finished read covers.
    private var requested = 0
    private var covered = 0
    private var running: Task<Int, any Error>?
    private var lastRead: Date?

    /// `freshFor` is how long a read answers the fetches of the reader's
    /// feeds that follow it; `maxPages` bounds one read.
    public init(store: InfluxStore, client: SyncServiceClient, pageLimit: Int = SyncServiceClient.pageLimit,
                maxPages: Int = 100, freshFor: TimeInterval = 30, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.client = client
        self.pageLimit = pageLimit
        self.maxPages = maxPages
        self.freshFor = freshFor
        self.now = now
    }

    /// Where the state of a read is kept: one per server and reader, so a
    /// device that signs in as another reader, or to another server,
    /// starts that list from its start.
    static func stateKey(server: URL, readerID: String) -> String {
        "\(server.absoluteString) \(readerID)"
    }

    // MARK: The switch

    /// Whether this device reads the reader's feeds from the server: the
    /// reader turned it on (a synced setting) and this device holds a
    /// session with the server. Otherwise it fetches them itself, as
    /// before, so a device that hasn't signed in to the server, or whose
    /// session the server refused, keeps its feeds.
    public func isOn() async throws -> Bool {
        guard try await store.isSyncServiceFeedsOn() else { return false }
        return await client.sessions.session() != nil
    }

    /// The connector for the reader's feeds: this one when `isOn()`,
    /// otherwise `direct`, the device's own (`RSSConnector`).
    public func feedConnector(direct: any Connector) async throws -> any Connector {
        try await isOn() ? connector : direct
    }

    /// The connector that reads the reader's feeds from the server.
    public nonisolated var connector: SyncServiceConnector {
        SyncServiceConnector(feeds: self)
    }

    // MARK: Reading

    /// Reads everything the server stored after the cursor. While a read
    /// is under way this waits for it and then for one more, which starts
    /// after this was asked. Returns how many articles were new to the
    /// store in the reads this call started.
    @discardableResult
    public func read() async throws -> Int {
        requested += 1
        let mine = requested
        var stored = 0
        while covered < mine {
            if let running {
                _ = try? await running.value
                continue
            }
            let covering = requested
            let task = Task { try await self.pass(covering: covering) }
            running = task
            stored += try await task.value
        }
        return stored
    }

    /// For a fetch of one of the reader's feeds: nothing when a read ended
    /// less than `freshFor` ago, the end of the read under way when there
    /// is one, else a read.
    public func refresh() async throws {
        if let running {
            _ = try await running.value
            return
        }
        if let lastRead, now().timeIntervalSince(lastRead) < freshFor, now() >= lastRead { return }
        try await read()
    }

    /// One read, covering the reads asked for up to `covering`.
    private func pass(covering: Int) async throws -> Int {
        defer { running = nil }
        let stored = try await readAll()
        covered = max(covered, covering)
        lastRead = now()
        return stored
    }

    private func readAll() async throws -> Int {
        guard let session = await client.sessions.session() else { throw SyncServiceError.signedOut }
        let key = Self.stateKey(server: client.server, readerID: session.readerID)
        try await pushFeedsIfChanged(key: key)
        // With no feed here, nothing served could be filed: the cursor
        // waits for the feeds.
        guard try await !store.servedFeedList().isEmpty else { return 0 }
        let refresher = Refresher(store: store)
        var cursor = try await store.servedCursor(key: key)
        var stored = 0
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let page = try await client.articles(after: cursor, limit: pageLimit)
            try Task.checkCancellation()
            guard let new = try await refresher.recordServed(page, after: cursor, key: key, now: now()) else { break }
            stored += new
            if page.articles.isEmpty || page.next == cursor { break }
            cursor = page.next
        }
        return stored
    }

    // MARK: The feed list

    /// Sends the reader's feed list when it differs from the one this
    /// device last sent to the server for this reader. When it names a
    /// feed the last one didn't, the next read starts from the start of
    /// the server's list: the server may have stored that feed's articles
    /// before this device's cursor. Articles already stored stay as they
    /// are, so the cost is only the read.
    ///
    /// A device that has never sent a list doesn't send an empty one: a
    /// new install can have the switch from iCloud before the reader's
    /// feeds, and an empty list would take every feed off the server. A
    /// list that empties after one was sent goes, as the reader removed
    /// their feeds.
    public func pushFeedsIfChanged() async throws {
        guard let session = await client.sessions.session() else { throw SyncServiceError.signedOut }
        try await pushFeedsIfChanged(key: Self.stateKey(server: client.server, readerID: session.readerID))
    }

    private func pushFeedsIfChanged(key: String) async throws {
        let feeds = try await store.servedFeedList()
        let pushed = try await store.pushedFeedList(key: key)
        guard pushed != feeds, pushed != nil || !feeds.isEmpty else { return }
        try await client.putFeeds(feeds)
        // The first list this device sends reads from the start too.
        let gained = pushed.map { !Set(feeds).isSubset(of: Set($0)) } ?? true
        try await store.notePushedFeeds(feeds, key: key, readingFromStart: gained)
    }
}

/// The connector for the reader's feeds while they come from Influx Sync
/// (`SyncServiceFeeds.feedConnector`). A fetch of a feed reads the server's
/// one list, which brings every feed's articles at once, and gives the
/// feed itself an empty page, so the feed keeps its own cursor for when the
/// switch goes off. A failure shows on each feed as a fetch's would, but a
/// refused session shows nothing: the device fetches its feeds itself again
/// (`SyncServiceFeeds.isOn`).
public struct SyncServiceConnector: Connector {
    public let feeds: SyncServiceFeeds

    public init(feeds: SyncServiceFeeds) {
        self.feeds = feeds
    }

    public func handles(_ source: Source) -> Bool {
        source.kind == .rss
    }

    public func fetch(_ request: FetchRequest, from source: Source) async throws -> FetchedPage {
        let unchanged = FetchedPage(items: [], newer: request.cursor, older: nil)
        guard request.direction == .newer else { return unchanged }
        do {
            try await feeds.refresh()
        } catch let error as SyncServiceError {
            if error == .signedOut { throw FetchPutOff() }
            throw error.connectorError
        }
        return unchanged
    }
}

extension Refresher {
    /// Stores a page Influx Sync served after `cursor` for the reader
    /// `key` names (`InfluxStore.recordServed`), keeping only what the
    /// retention window keeps, as for a fetched page. A page holds the
    /// articles of many feeds and one cursor for them all, so it can't go
    /// through `record(_:for:sourceID:)`, which is per source; this is
    /// still the one way it reaches the store. Returns how many articles
    /// were new, or nil when the page is stale.
    func recordServed(_ page: ArticlePage, after cursor: String?, key: String, now: Date) async throws -> Int? {
        let notBefore = now.addingTimeInterval(-InfluxStore.articleRetention)
        let kept = page.articles.filter { Self.keeps($0.item.kind, from: $0.item.retainedFrom, notBefore: notBefore, now: now) }
        return try await store.recordServed(kept, next: page.next, after: cursor, key: key, now: now)
    }
}
