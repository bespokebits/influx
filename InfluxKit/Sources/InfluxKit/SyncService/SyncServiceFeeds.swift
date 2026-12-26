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
    /// What this device knows of the reader's subscription: while the
    /// server refuses for want of one, the device fetches the feeds itself.
    public nonisolated let subscription: SyncServiceSubscription
    private let pageLimit: Int
    private let maxPages: Int
    private let freshFor: TimeInterval
    private let now: @Sendable () -> Date

    /// Reads asked for, and the latest of them a finished read covers.
    private var requested = 0
    private var covered = 0
    private var running: Task<Int, any Error>?
    /// The callers waiting for `running` that haven't been cancelled.
    private var waiting = 0
    private var lastRead: Date?
    /// The latest feed list send. Each send waits for the one before it,
    /// so a newer list can never reach the server before an older one.
    private var pushingList: Task<Void, any Error>?

    /// `freshFor` is how long a read answers the fetches of the reader's
    /// feeds that follow it; `maxPages` bounds one read.
    public init(store: InfluxStore, client: SyncServiceClient, pageLimit: Int = SyncServiceClient.pageLimit,
                maxPages: Int = 100, freshFor: TimeInterval = 30, subscription: SyncServiceSubscription? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.client = client
        self.subscription = subscription ?? SyncServiceSubscription(client: client, now: now)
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

    /// The server the feeds a server handed back are kept under
    /// (`InfluxStore.syncServiceHandedBackSettingKey`).
    nonisolated var serverKey: String { client.server.absoluteString }

    /// How old the list last sent may get before it is sent again, though
    /// it hasn't changed: a server deletes a feed it handed back a week
    /// after, so a device that was away all that time, and never heard,
    /// sends the feed again and hears then.
    static let resendAfter: TimeInterval = 7 * 24 * 60 * 60

    // MARK: The switch

    /// Whether this device reads the reader's feeds from the server: the
    /// reader turned it on (a synced setting) and this device holds a
    /// session with the server. Otherwise it fetches them itself, as
    /// before, so a device that hasn't signed in to the server, or whose
    /// session the server refused, keeps its feeds. So does a reader whose
    /// subscription the server found lapsed, until it is time to ask again
    /// (`SyncServiceSubscription`).
    public func isOn() async throws -> Bool {
        guard try await store.isSyncServiceFeedsOn() else { return false }
        guard await client.sessions.session() != nil else { return false }
        return await subscription.allowsServedFeeds()
    }

    /// A pass, stream hint or queued send can outlive the reader's choice.
    /// Check it again before using the server, including between pages.
    private func checkSwitch() async throws {
        guard try await store.isSyncServiceFeedsOn() else { throw FetchPutOff() }
    }

    /// The connector for one pass over the reader's feeds. When `isOn()`,
    /// it reads each feed the server serves from the server, and fetches
    /// every other feed with `direct`, the device's own (`RSSConnector`):
    /// one at a private name, on another port or past the list's limit
    /// (`ServedFeeds`). Otherwise it is `direct`. The choice is made per
    /// feed, from the feeds as they are when this is called, so ask for it
    /// at the start of each pass.
    public func feedConnector(direct: any Connector) async throws -> any Connector {
        guard try await isOn() else { return direct }
        return SyncServiceConnector(feeds: self, direct: direct, served: try await store.servedFeeds(server: serverKey).sourceIDs)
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
            try Task.checkCancellation()
            if let running {
                _ = try? await outcome(of: running)
                continue
            }
            let covering = requested
            let task = Task { try await self.pass(covering: covering) }
            running = task
            waiting = 0
            stored += try await outcome(of: task)
        }
        return stored
    }

    /// Waits for `task`, the read under way. The read is every waiting
    /// caller's, so it stops only once all of them have been cancelled.
    private func outcome(of task: Task<Int, any Error>) async throws -> Int {
        waiting += 1
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.stopWaiting(for: task) }
        }
    }

    private func stopWaiting(for task: Task<Int, any Error>) {
        guard running == task else { return }
        waiting -= 1
        if waiting == 0 { task.cancel() }
    }

    /// For a fetch of one of the reader's feeds: nothing when a read ended
    /// less than `freshFor` ago, the end of the read under way when there
    /// is one, else a read.
    public func refresh() async throws {
        try await checkSwitch()
        guard await subscription.allowsServedFeeds() else {
            throw SyncServiceError.refused(status: 403, code: SyncServiceErrorCode.subscriptionRequired.rawValue)
        }
        if let running {
            do {
                _ = try await outcome(of: running)
                return
            } catch where running.isCancelled && !Task.isCancelled {
                // Its other callers left before this one came, and stopping
                // it can fail its request as a lost network does: read afresh.
                try await read()
                return
            }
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
        do {
            let stored = try await readAll(key: key, as: session)
            await subscription.noteServed()
            return stored
        } catch let error as SyncServiceError where error.isSubscriptionRequired {
            // The server may drop the list while the reader has no
            // subscription, so it is sent again once it serves them.
            await subscription.noteRefused()
            try? await store.forgetPushedFeeds(key: key)
            throw error
        }
    }

    /// A page that names feeds the server handed back (`unreachable`)
    /// notes them for every device, and the list goes again without them
    /// once the read ends: from then on this device fetches them itself.
    /// Their articles in the page are still stored: the server may hold
    /// ones that have left the feed.
    private func readAll(key: String, as session: SyncServiceSession) async throws -> Int {
        try await pushFeedsIfChanged(as: session)
        // With no feed here the server serves, nothing served could be
        // filed: the cursor waits for the feeds. A feed handed back still
        // counts: the server keeps its articles for a week.
        guard try await !store.filingSourceIDs(server: serverKey).isEmpty else { return 0 }
        let refresher = Refresher(store: store)
        var cursor = try await store.servedCursor(key: key)
        var stored = 0
        var handedBack = false
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            try await checkSwitch()
            let page = try await client.articles(after: cursor, limit: pageLimit, as: session)
            try Task.checkCancellation()
            try await stillSignedIn(as: session)
            try await checkSwitch()
            if let unreachable = page.unreachable, !unreachable.isEmpty,
               try await store.noteHandedBack(unreachable, server: serverKey, at: now()) {
                handedBack = true
            }
            guard let new = try await refresher.recordServed(page, after: cursor, key: key, server: serverKey, now: now()) else { break }
            stored += new
            if page.articles.isEmpty || page.next == cursor { break }
            cursor = page.next
        }
        if handedBack { try await pushFeedsIfChanged(as: session) }
        return stored
    }

    // MARK: The feed list

    /// Sends the reader's feed list when it differs from the one this
    /// device last sent to the server for this reader: the feeds the server
    /// serves, each in the form it keeps them (`ServedFeeds`), so the two
    /// lists are compared in that form too. When it names a feed the last
    /// one didn't, the next read starts from the start of the server's
    /// list: the server may have stored that feed's articles before this
    /// device's cursor. So does a source new to this device whose form the
    /// list already held (a second source of one form), though nothing is
    /// sent for it, so that it gets its copies of what was read. Articles
    /// already stored stay as they are, so the cost is only the read.
    ///
    /// A list a week old (`resendAfter`) is sent again, though it hasn't
    /// changed.
    ///
    /// A device that has never sent a list doesn't send an empty one: a
    /// new install can have the switch from iCloud before the reader's
    /// feeds, and an empty list would take every feed off the server. A
    /// list that empties after one was sent goes, as the reader removed
    /// their feeds.
    ///
    /// One send runs at a time, whichever path asked for it (a read or a
    /// change to the feeds): each compares the list as it is when its turn
    /// comes, so the last list sent is always the newest.
    public func pushFeedsIfChanged() async throws {
        guard let session = await client.sessions.session() else { throw SyncServiceError.signedOut }
        try await pushFeedsIfChanged(as: session)
    }

    private func pushFeedsIfChanged(as session: SyncServiceSession) async throws {
        let previous = pushingList
        let push = Task {
            // A send that failed before this one doesn't stop it.
            _ = try? await previous?.value
            try await self.sendFeedsIfChanged(as: session)
        }
        pushingList = push
        try await push.value
    }

    /// A read and a send belong to the reader whose session they began
    /// with: their state is kept under that reader's key, and each request
    /// goes out with that session or not at all (`SyncServiceClient.send`).
    /// When the device has signed out, or in as another reader, while a
    /// request was under way, this throws before anything that came back
    /// is kept. The next read begins with the session held then.
    private func stillSignedIn(as session: SyncServiceSession) async throws {
        guard await client.sessions.session()?.readerID == session.readerID else { throw SyncServiceError.signedOut }
    }

    private func sendFeedsIfChanged(as session: SyncServiceSession) async throws {
        try await stillSignedIn(as: session)
        let key = Self.stateKey(server: client.server, readerID: session.readerID)
        let served = try await store.servedFeeds(server: serverKey)
        let date = self.now()
        let filing = try await store.filingSourceIDs(server: serverKey)
        var current = PushedFeeds(feeds: served.addresses, sources: filing.sorted())
        let last = try await store.pushedFeeds(key: key)
        // Take the list first. A feed added after the switch went off
        // must never be included by a send that was waiting its turn.
        try await checkSwitch()
        let isOld = last?.sentAt.map { date.timeIntervalSince($0) >= Self.resendAfter } ?? false
        if last?.feeds != current.feeds || isOld {
            guard last != nil || !current.feeds.isEmpty else { return }
            try await client.putFeeds(current.feeds, as: session)
            try await stillSignedIn(as: session)
            current.sentAt = date
        } else {
            // A state from before the date was kept starts its week now.
            current.sentAt = last?.sentAt ?? date
            if current == last { return }
        }
        // A feed new to the list, or a source new to this device, reads
        // from the start; so does the first list this device sends. A
        // source counts whenever served articles are filed under it, so a
        // feed handed back before its source reached this device still
        // gets what the server kept. A state from before the sources were
        // kept can't tell a new source.
        let gainedFeed = last.map { !Set(current.feeds).isSubset(of: Set($0.feeds)) } ?? true
        let gainedSource = last.map { $0.sources.map { !Set(current.sources ?? []).isSubset(of: Set($0)) } ?? false } ?? true
        try await store.notePushedFeeds(current, key: key, readingFromStart: gainedFeed || gainedSource)
    }
}

/// The connector for the reader's feeds while they come from Influx Sync
/// (`SyncServiceFeeds.feedConnector`). A fetch of a feed the server serves
/// reads the server's one list, which brings every served feed's articles
/// at once, and gives the feed itself an empty page, so the feed keeps its
/// own cursor for when the switch goes off. A failure shows on each feed as
/// a fetch's would, but a refused session shows nothing: the device fetches
/// its feeds itself again (`SyncServiceFeeds.isOn`). Nor does a refusal for
/// want of a subscription: the feed is fetched with `direct` at once. A feed the server
/// doesn't serve is fetched with `direct`, the device's own connector.
public struct SyncServiceConnector: Connector {
    public let feeds: SyncServiceFeeds
    /// The device's own connector, for the feeds the server doesn't serve.
    public let direct: any Connector
    /// The IDs of the sources the server serves (`ServedFeeds.sourceIDs`).
    public let served: Set<String>

    public init(feeds: SyncServiceFeeds, direct: any Connector, served: Set<String>) {
        self.feeds = feeds
        self.direct = direct
        self.served = served
    }

    public func handles(_ source: Source) -> Bool {
        source.kind == .rss
    }

    public func fetch(_ request: FetchRequest, from source: Source) async throws -> FetchedPage {
        guard served.contains(source.id) else { return try await direct.fetch(request, from: source) }
        let unchanged = FetchedPage(items: [], newer: request.cursor, older: nil)
        guard request.direction == .newer else { return unchanged }
        do {
            try await feeds.refresh()
        } catch is FetchPutOff {
            // This pass chose its connector before the switch went off.
            return try await direct.fetch(request, from: source)
        } catch let error as SyncServiceError {
            if error == .signedOut { throw FetchPutOff() }
            if error.isSubscriptionRequired { return try await direct.fetch(request, from: source) }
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
    func recordServed(_ page: ArticlePage, after cursor: String?, key: String, server: String, now: Date) async throws -> Int? {
        let notBefore = now.addingTimeInterval(-InfluxStore.articleRetention)
        let kept = page.articles.filter { Self.keeps($0.item.kind, from: $0.item.retainedFrom, notBefore: notBefore, now: now) }
        return try await store.recordServed(kept, publishers: page.publishers ?? [:], next: page.next, after: cursor, key: key, server: server, now: now)
    }
}
