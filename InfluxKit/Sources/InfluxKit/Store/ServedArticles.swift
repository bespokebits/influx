import Foundation
import GRDB

// Articles that Influx Sync, the optional server, serves (ADR 0045). With
// the reader's feeds on the server, a device reads the server's one list of
// articles after a cursor instead of fetching each feed the server serves
// itself (`ServedFeeds`), and files each article under its own source for
// that feed. A feed the server doesn't serve is fetched here, as before.
// Each article goes where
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

/// Which of this device's feeds Influx Sync serves, and under which
/// address (ADR 0045). `PUT /v1/feeds`, the filing of a served article and
/// the choice of connector for each feed all read this one value, so a feed
/// is never fetched by both or by neither. Filing alone leaves out no feed
/// the server handed back: what the server kept for it is still filed, with
/// the keys a fetch here gives each article.
///
/// A feed is served when the server takes its address
/// (`SyncServiceFeedAddress.normalized`) and hasn't handed it back
/// (`ArticlePage.unreachable`): a feed at a private name, on another port
/// or with a password, an address that is malformed or too long, and a
/// feed the server can't reach, is fetched here, as before. The server keeps each address in one
/// form and names each article's feed in it, so the list is in that form:
/// sorted, once each, and at most `SyncServiceFeedAddress.maximumCount`;
/// the feeds past that, the last in that order, are fetched here too. Every
/// device with the same feeds sends the same list.
///
/// Two sources here can have one form (`http://Example.com/feed.xml` and
/// `https://example.com/feed.xml`). Both are served: a served article is
/// filed under each, with the merge key a fetch of each gives it, which is
/// what fetching each would store. So when the switch goes off, a fetch of
/// either finds its articles already there.
struct ServedFeeds: Sendable {
    /// What `PUT /v1/feeds` sends.
    let addresses: [String]
    /// The sources here the server serves, by the address it serves them
    /// under, in source ID order.
    private let byAddress: [String: [Source]]
    /// The sources a source's first address names (`RSSSubscriptions
    /// .addresses`), for an address no served source is at now: another
    /// device of the reader can still send a feed's address from before it
    /// moved. Only served sources are named.
    private let byFirstAddress: [String: [Source]]

    /// `handedBack` holds the addresses the server handed back
    /// (`InfluxStore.handedBackFeeds`). With `filing`, their sources are
    /// still served here, past the list, so that what the server kept for
    /// them is filed (`InfluxStore.recordServed`); the list sent is the same.
    init(_ sources: [Source], handedBack: Set<String>, filing: Bool = false) {
        var forms: [String: [Source]] = [:]
        for source in sources where source.kind == .rss {
            guard let url = source.url, let address = try? SyncServiceFeedAddress.normalized(url) else { continue }
            forms[address, default: []].append(source)
        }
        let addresses = Array(forms.keys.filter { !handedBack.contains($0) }.sorted().prefix(SyncServiceFeedAddress.maximumCount))
        var byAddress: [String: [Source]] = [:]
        for address in addresses + (filing ? Array(handedBack) : []) {
            byAddress[address] = forms[address]?.sorted { $0.id < $1.id }
        }
        var byFirstAddress: [String: [Source]] = [:]
        for source in byAddress.values.joined() {
            for address in Set(RSSSubscriptions.addresses(of: source).compactMap({ try? SyncServiceFeedAddress.normalized($0) }))
            where byAddress[address] == nil && !handedBack.contains(address) {
                byFirstAddress[address, default: []].append(source)
            }
        }
        self.addresses = addresses
        self.byAddress = byAddress
        self.byFirstAddress = byFirstAddress.mapValues { $0.sorted { $0.id < $1.id } }
    }

    /// The IDs of the sources the server serves. Every other feed is
    /// fetched here.
    var sourceIDs: Set<String> {
        Set(byAddress.values.joined().map(\.id))
    }

    /// The sources here an article of `feed`, an address in the server's
    /// form, is filed under.
    func sources(for feed: String) -> [Source] {
        byAddress[feed] ?? byFirstAddress[feed] ?? []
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
    /// The list last sent with `PUT /v1/feeds`, and the sources it served
    /// here, as JSON (`PushedFeeds`); nil before the first.
    var pushedFeeds: String?

    var pushed: PushedFeeds? {
        pushedFeeds.flatMap { PushedFeeds(json: $0) }
    }
}

/// The feed list a device last sent for a reader, and which of its sources
/// that list served (`ServedFeeds.sourceIDs`). The sources tell a source
/// that came since, whose form the list already held (a second source of
/// one form), from none: the list doesn't change for it, but the read
/// starts from the start so that it gets its copies of what was read.
struct PushedFeeds: Codable, Sendable, Hashable {
    /// The addresses sent, sorted.
    var feeds: [String]
    /// The IDs of the sources here a served article is filed under, sorted
    /// (`InfluxStore.filingSourceIDs`): those the list serves, and those of
    /// feeds the server handed back, whose kept articles still come. Nil in
    /// a state written before they were kept, which held only the addresses.
    var sources: [String]?
    /// When the list was last sent, or, for a state written before this
    /// was kept, when the device first found it unchanged; nil in such a
    /// state until then. A list is sent again when it is a week old
    /// (`SyncServiceFeeds.resendAfter`).
    var sentAt: Date?

    init(feeds: [String], sources: [String]?, sentAt: Date? = nil) {
        self.feeds = feeds
        self.sources = sources
        self.sentAt = sentAt
    }

    init?(json: String) {
        let data = Data(json.utf8)
        if let pushed = try? JSONDecoder().decode(Self.self, from: data) {
            self = pushed
        } else if let feeds = try? JSONDecoder().decode([String].self, from: data) {
            self.init(feeds: feeds, sources: nil, sentAt: nil)
        } else {
            return nil
        }
    }

    var json: String {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }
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

    /// The same, delivered again after each change, from this device or
    /// another, for the switch on screen.
    public func observeSyncServiceFeedsOn() -> AsyncValueObservation<Bool> {
        ValueObservation
            .tracking { db in
                try SyncedSetting.fetchOne(db, key: Self.syncServiceFeedsSettingKey)?.value == Self.syncServiceFeedsOn
            }
            .removeDuplicates()
            .values(in: writer)
    }

    /// Puts the reader's feeds on Influx Sync, or takes them off, on every
    /// device. Nothing stored moves either way: a device that reads from
    /// the server files each article under the source a fetch of its own
    /// gives it, with the same merge key.
    ///
    /// Turning it off also forgets the feeds a server handed back, so
    /// turning it on again offers the server every feed. One the server
    /// handed back less than a week before is named again and taken back;
    /// later, the server has deleted it and tries it afresh: one it couldn't
    /// reach before may be reachable now.
    public func setSyncServiceFeeds(on: Bool, at now: Date = Date()) async throws {
        try await setSetting(Self.syncServiceFeedsSettingKey, to: on ? Self.syncServiceFeedsOn : nil, at: now)
        if !on { try await setSetting(Self.syncServiceHandedBackSettingKey, to: nil, at: now) }
    }

    // MARK: Feeds handed back

    /// The synced setting that holds the feeds each server handed back
    /// (`ArticlePage.unreachable`): JSON, each server's origin to the
    /// addresses it handed back, sorted. A synced setting, so every device
    /// of the reader fetches those feeds itself and leaves them out of the
    /// list it sends, and two devices never send different lists for them.
    /// Another server may reach a feed this one can't, so each server has
    /// its own.
    public static let syncServiceHandedBackSettingKey = "syncService.handedBack"

    private static func handedBackByServer(_ db: Database) throws -> [String: [String]] {
        guard let data = try SyncedSetting.fetchOne(db, key: syncServiceHandedBackSettingKey)?.value else { return [:] }
        return (try? JSONDecoder().decode([String: [String]].self, from: data)) ?? [:]
    }

    /// The addresses the server at `server` handed back.
    static func handedBackFeeds(server: String, _ db: Database) throws -> Set<String> {
        Set(try handedBackByServer(db)[server] ?? [])
    }

    /// The addresses the server at `server` handed back.
    func handedBackFeeds(server: String) async throws -> Set<String> {
        try await writer.read { db in try Self.handedBackFeeds(server: server, db) }
    }

    /// Notes that the server at `server` handed `feeds` back, for every
    /// device. Returns whether any of them is new: the device then sends
    /// a list without them. An address no feed here is at any more is
    /// dropped as the list is written, so it never outgrows the reader's
    /// feeds.
    func noteHandedBack(_ feeds: [String], server: String, at now: Date) async throws -> Bool {
        try await writer.write { db in
            var all = try Self.handedBackByServer(db)
            let held = Set(all[server] ?? [])
            let new = Set(feeds).subtracting(held)
            guard !new.isEmpty else { return false }
            let here = Set(try Self.feedSources(db).compactMap { $0.url.flatMap { try? SyncServiceFeedAddress.normalized($0) } })
            all[server] = held.intersection(here).union(new).sorted()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try SyncedSetting(key: Self.syncServiceHandedBackSettingKey, value: try encoder.encode(all)).upsert(db)
            try SyncLog.recordChange(db, .setting, key: Self.syncServiceHandedBackSettingKey, at: now)
            return true
        }
    }

    // MARK: The read

    /// Where the read of Influx Sync's list for `key` got to; nil reads
    /// from the start.
    func servedCursor(key: String) async throws -> String? {
        try await writer.read { db in try ServedFeedState.fetchOne(db, key: key)?.cursor }
    }

    /// Which of this device's feeds the Influx Sync server at `server`
    /// serves (`ServedFeeds`).
    func servedFeeds(server: String) async throws -> ServedFeeds {
        try await writer.read { db in
            try ServedFeeds(Self.feedSources(db), handedBack: Self.handedBackFeeds(server: server, db))
        }
    }

    /// The sources here an article the server at `server` serves is filed
    /// under: those its list serves, and those of feeds it handed back
    /// (`recordServed`).
    func filingSourceIDs(server: String) async throws -> Set<String> {
        try await writer.read { db in try Self.filingFeeds(server: server, db).sourceIDs }
    }

    private static func filingFeeds(server: String, _ db: Database) throws -> ServedFeeds {
        try ServedFeeds(feedSources(db), handedBack: handedBackFeeds(server: server, db), filing: true)
    }

    private static func feedSources(_ db: Database) throws -> [Source] {
        try Source.filter(Column("kind") == Source.Kind.rss.rawValue).fetchAll(db)
    }

    /// The feed list last sent for `key`, with the sources it served; nil
    /// before the first.
    func pushedFeeds(key: String) async throws -> PushedFeeds? {
        try await writer.read { db in try ServedFeedState.fetchOne(db, key: key)?.pushed }
    }

    /// Notes that `pushed` is the list the server holds from this device
    /// for `key`. With `readingFromStart`, the next read starts from the
    /// start of the list: a feed new to the list, or a source new to this
    /// device, may have articles the server stored before this device's
    /// cursor, for another reader or before the source reached this device.
    /// Articles already stored are left as they are.
    func notePushedFeeds(_ pushed: PushedFeeds, key: String, readingFromStart: Bool) async throws {
        let json = try pushed.json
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
    /// Each article goes under every source here that the server serves
    /// under its feed's address (`ServedFeeds.sources(for:)`), each copy
    /// with the merge key a fetch of that source gives it, as a fetch of
    /// each would have stored it. An article of a feed with no source here
    /// is left out; the read starts over from the start when that source
    /// arrives (`notePushedFeeds`). An article already stored, from this
    /// server or from a fetch of the device's own, stays as it is.
    func recordServed(_ articles: [Served], publishers: [String: ArticlePage.Publisher] = [:], next: String, after cursor: String?, key: String, server: String, now: Date) async throws -> Int? {
        try await writer.write { [onScreen] db in
            let state = try ServedFeedState.fetchOne(db, key: key) ?? ServedFeedState(key: key)
            guard state.cursor == cursor else { return nil }
            // Filed whether or not the server has handed the feed back:
            // what it kept for the feed reaches this device only this way,
            // and a fetch here gives each article the same key.
            let feeds = try Self.filingFeeds(server: server, db)
            for (address, publisher) in publishers {
                for source in feeds.sources(for: address) where source.url.flatMap({ try? SyncServiceFeedAddress.normalized($0) }) == address {
                    let title = RSSSubscriptions.name(publisher.title)
                    let icon = publisher.icon.flatMap { ArticleMapper.showablePicture($0, against: nil)?.absoluteString }
                    try Self.updatePublisher(source.id, title: title, icon: icon, db, at: now)
                }
            }
            var items: [Item] = []
            var arrivals: [ServedPlacement.Key: Date] = [:]
            for served in articles where served.item.kind == .article {
                for source in feeds.sources(for: served.feed) {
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
