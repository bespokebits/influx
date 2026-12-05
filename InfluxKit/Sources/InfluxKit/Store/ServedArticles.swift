import Foundation
import GRDB

// Articles that Influx Sync, the optional server, serves (ADR 0045). With
// the reader's feeds on the server, a device reads the server's one list of
// articles after a cursor instead of fetching each feed itself, and files
// each article under its own source for that feed. Each article goes where
// the server first stored it (`Served.arrivedAt`), the same position on
// every device. Nothing here runs while the switch is off.

/// How the store places the articles of one page Influx Sync served
/// (`InfluxStore.insert`).
struct ServedPlacement {
    /// An article is held below the screen when it gets here less than
    /// this long after the server stored it: the most that two devices
    /// then differ by (ADR 0045).
    static let freshFor: TimeInterval = 60

    struct Key: Hashable {
        var sourceID: String
        var remoteID: String
    }

    /// When the server first stored each article, by the copy filed here.
    var arrivals: [Key: Date]
    /// What each timeline on a screen shows last.
    var onScreen: [ScreenBottom]
    /// When the page got here, on this device's clock.
    var now: Date

    func arrivedAt(of item: Item) -> Date? {
        arrivals[Key(sourceID: item.sourceID, remoteID: item.remoteID)]
    }

    /// Whether an article the server stored at `arrivedAt` got here
    /// moments after that. A date ahead of this device's clock counts as
    /// fresh.
    func isFresh(_ arrivedAt: Date) -> Bool {
        now.timeIntervalSince(arrivedAt) < Self.freshFor
    }

    /// Where an article the server says it stored at `arrivedAt` goes, on
    /// this device's clock at `now`. A date more than `freshFor` ahead of
    /// that clock is a server clock that is wrong, or a date in error, and
    /// would park the row below every row that arrives after it, so it
    /// counts as now. A clock a little ahead keeps the server's date, the
    /// one every device shares.
    static func arrival(_ arrivedAt: Date, now: Date) -> Date {
        let date = StorableDate.clamped(arrivedAt)
        return date.timeIntervalSince(now) > freshFor ? now : date
    }
}

/// Where this device's read of Influx Sync's article list got to, and the
/// feed list it last sent, for one reader on one server. Local only, never
/// synced: each device reads the list for itself.
struct ServedFeedState: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "servedFeedState"

    /// The server's origin and the reader's ID (`SyncServiceFeeds.stateKey`).
    var key: String
    /// The cursor the last stored page gave; nil reads from the start.
    var cursor: String?
    /// The feed addresses last sent with `PUT /v1/feeds`, sorted, as JSON;
    /// nil before the first.
    var pushedFeeds: String?

    var pushed: [String]? {
        pushedFeeds.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }
}

extension InfluxStore {
    // MARK: The switch

    /// The synced setting that holds whether the reader's feeds come from
    /// Influx Sync: set ("on") when they do, unset when each device fetches
    /// them itself, the default. A synced setting, so it turns every device
    /// on or off together (ADR 0045).
    public static let syncServiceFeedsSettingKey = "syncService.feeds"

    static let syncServiceFeedsOn = Data("on".utf8)

    /// Whether the reader has put their feeds on Influx Sync.
    public func isSyncServiceFeedsOn() async throws -> Bool {
        try await setting(Self.syncServiceFeedsSettingKey) == Self.syncServiceFeedsOn
    }

    /// Puts the reader's feeds on Influx Sync, or takes them off, on every
    /// device. Nothing stored moves either way: a device that reads from
    /// the server files each article under the source a fetch of its own
    /// gives it, with the same merge key.
    public func setSyncServiceFeeds(on: Bool, at now: Date = Date()) async throws {
        try await setSetting(Self.syncServiceFeedsSettingKey, to: on ? Self.syncServiceFeedsOn : nil, at: now)
    }

    // MARK: The read

    /// Where the read of Influx Sync's list for `key` got to; nil reads
    /// from the start.
    func servedCursor(key: String) async throws -> String? {
        try await writer.read { db in try ServedFeedState.fetchOne(db, key: key)?.cursor }
    }

    /// The reader's feed list as `PUT /v1/feeds` sends it: each feed
    /// subscription's address, sorted, once each.
    func servedFeedList() async throws -> [String] {
        try await writer.read { db in
            let urls = try String.fetchAll(db, Source.select(Column("url")).filter(Column("kind") == Source.Kind.rss.rawValue && Column("url") != nil))
            return Array(Set(urls)).sorted()
        }
    }

    /// The feed list last sent for `key`; nil before the first.
    func pushedFeedList(key: String) async throws -> [String]? {
        try await writer.read { db in try ServedFeedState.fetchOne(db, key: key)?.pushed }
    }

    /// Notes that `feeds` went to the server for `key`. With
    /// `readingFromStart`, the next read starts from the start of the list:
    /// a feed new to the list may have articles the server stored before
    /// this device's cursor, for another reader or before a source reached
    /// this device. Articles already stored are left as they are.
    func notePushedFeeds(_ feeds: [String], key: String, readingFromStart: Bool) async throws {
        let json = String(decoding: try JSONEncoder().encode(feeds), as: UTF8.self)
        try await writer.write { db in
            var state = try ServedFeedState.fetchOne(db, key: key) ?? ServedFeedState(key: key)
            state.pushedFeeds = json
            if readingFromStart { state.cursor = nil }
            try state.upsert(db)
        }
    }

    /// Stores the articles of a page Influx Sync served after `cursor`,
    /// each under this device's source for its feed, and moves the cursor
    /// to `next`, in one transaction, so the cursor never gets ahead of the
    /// articles it covers. Returns how many were new, or nil when the
    /// cursor has moved since the page was asked for: the page is stale.
    ///
    /// An article of a feed with no source here is left out; the read
    /// starts over from the start when that source arrives
    /// (`notePushedFeeds`). An article already stored, from this server or
    /// from a fetch of the device's own, stays as it is.
    func recordServed(_ articles: [Served], next: String, after cursor: String?, key: String, now: Date) async throws -> Int? {
        try await writer.write { [onScreen] db in
            let state = try ServedFeedState.fetchOne(db, key: key) ?? ServedFeedState(key: key)
            guard state.cursor == cursor else { return nil }
            let feeds = try Source.filter(Column("kind") == Source.Kind.rss.rawValue).fetchAll(db)
            var byAddress: [String: Source] = [:]
            for source in feeds {
                if let url = source.url { byAddress[url] = source }
            }
            for source in feeds {
                for address in RSSSubscriptions.addresses(of: source) where byAddress[address] == nil {
                    byAddress[address] = source
                }
            }
            var items: [Item] = []
            var arrivals: [ServedPlacement.Key: Date] = [:]
            for served in articles where served.item.kind == .article {
                guard let source = byAddress[served.feed] else { continue }
                var item = Self.filed(served, under: source)
                // Never later than it got here, as for a fetch of its own.
                item.fetchedAt = min(StorableDate.clamped(item.fetchedAt), now)
                let arrivedAt = ServedPlacement.arrival(served.arrivedAt, now: now)
                let key = ServedPlacement.Key(sourceID: item.sourceID, remoteID: item.remoteID)
                // The earliest, should the page name an article twice.
                if let known = arrivals[key], known <= arrivedAt { continue }
                if arrivals[key] == nil { items.append(item) }
                arrivals[key] = arrivedAt
            }
            let placement = ServedPlacement(arrivals: arrivals, onScreen: onScreen.bottoms, now: now)
            let inserted = try Self.insert(items, served: placement, via: .server, db)
            // A source the server filled has given items, so a fetch of
            // its own after the switch goes off holds what it brings below
            // the reader's line, as a refresh does (ADR 0041).
            for sourceID in Set(items.map(\.sourceID)) {
                var fetchState = try SourceFetchState.fetchOne(db, key: sourceID) ?? SourceFetchState(sourceID: sourceID)
                guard !fetchState.hasFetchedItems else { continue }
                fetchState.hasFetchedItems = true
                try fetchState.upsert(db)
            }
            if state.cursor != next {
                var moved = state
                moved.cursor = next
                try moved.upsert(db)
            }
            return inserted
        }
    }

    /// `served`'s article as this device files it: under `source`, with
    /// the merge key a fetch of `source` here gives it. The server's key
    /// stands when it is the article's own ID or link and the feed may
    /// name it (`ArticleMapper.mayName`); otherwise it is the key only this
    /// source uses, which names the source (`<source ID>#<remote ID>`), as
    /// a fetch here makes it. The remote ID is the feed's own, the same in
    /// both, so a copy already stored is the same item and is never doubled.
    static func filed(_ served: Served, under source: Source) -> Item {
        var item = served.item
        item.id = nil
        item.sourceID = source.id
        item.postKey = nil
        item.replyToKey = nil
        item.viewer = nil
        item.viewerChangedAt = nil
        item.viewerFetchedAt = nil
        item.viewerBookmarkFetchedAt = nil
        item.onlyInBookmarks = false
        let hosts = Set([source.url, served.feed].compactMap { $0.flatMap(URL.init(string:)).flatMap(ArticleMapper.siteHost) })
        let key = served.item.mergeKey
        let isOwn = key == item.remoteID || key == item.url
        if !(isOwn && ArticleMapper.mayName(key, from: source, on: hosts)) {
            item.mergeKey = "\(source.id)#\(item.remoteID)"
        }
        return item
    }
}
