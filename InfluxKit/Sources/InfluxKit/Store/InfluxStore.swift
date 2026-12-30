import Foundation
import GRDB
import Synchronization

/// Posts, articles, sources and read state live here. Writes run on
/// GRDB's writer queue, off the caller's actor. Concurrent
/// reads and observations see a consistent snapshot.
public final class InfluxStore: Sendable {
    /// Which sources a timeline shows.
    public enum Scope: Sendable, Hashable {
        case all
        case sources(Set<String>)
        /// The posts the reader has bookmarked, from any source.
        case bookmarked
    }

    /// How long items are kept.
    public static let postRetention: TimeInterval = 7 * 24 * 60 * 60
    public static let articleRetention: TimeInterval = 30 * 24 * 60 * 60

    /// How long an item of `kind` is kept, whichever source brought it:
    /// what `prune` deletes by, and what `Refresher` keeps of a page, so a
    /// fetch never stores what the next prune deletes.
    public static func retention(for kind: Item.Kind) -> TimeInterval {
        switch kind {
        case .post: postRetention
        case .article: articleRetention
        }
    }

    let writer: any DatabaseWriter
    /// Only a configured Preview installation participates in this preference.
    public let previewsPremium: Bool
    let timing: PreviewPlaceTiming?
    /// Sources a `Refresher` is fetching right now, so two refreshes of one
    /// source never overlap and a slow response can't rewind a cursor a
    /// later one moved.
    private let refreshing = Mutex<Set<String>>([])
    /// Whether each refresh is written to the refresh log (`RefreshEvent`),
    /// which only a device sharing its diagnostics reads (ADR 0044). Off,
    /// an unchanged answer still writes nothing.
    let keepsRefreshLog = Mutex<Bool>(false)
    /// What each timeline on a screen shows last, which new rows stay
    /// below (`PlacementLine`).
    let onScreen = OnScreenTimelines()

    // Let the network run in parallel with the return sync. Wait outside
    // the writer so the sync can commit the positions and marker first.
    private let handoff = Mutex<Task<Void, Never>?>(nil)

    public func holdPostPages(until read: Task<Void, Never>) {
        handoff.withLock { $0 = read }
    }

    private func reconcileBeforePlacement() async {
        while let read = handoff.withLock({ $0 }) {
            await read.value
            handoff.withLock { if $0 == read { $0 = nil } }
        }
    }

    /// A store in a file, for the app.
    public convenience init(path: String, previewsPremium: Bool = false) throws {
        try self.init(writer: DatabasePool(path: path), previewsPremium: previewsPremium, timing: .shared)
    }

    /// A store in memory, for tests and previews. Each starts as a copy of
    /// one migrated once, which takes a small part of the time that running
    /// every migration again does.
    public static func inMemory(previewsPremium: Bool = false) throws -> InfluxStore {
        try inMemory(previewsPremium: previewsPremium, timing: nil)
    }

    static func inMemory(previewsPremium: Bool = false, timing: PreviewPlaceTiming?) throws -> InfluxStore {
        let queue = try DatabaseQueue()
        try migrated.get().backup(to: queue)
        // Each store is a device of its own.
        try queue.write { try $0.execute(sql: "UPDATE syncDevice SET name = lower(hex(randomblob(8)))") }
        return try InfluxStore(writer: queue, previewsPremium: previewsPremium, timing: timing)
    }

    private static let migrated = Result {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue)
        return queue
    }

    private init(writer: any DatabaseWriter, previewsPremium: Bool, timing: PreviewPlaceTiming?) throws {
        self.previewsPremium = previewsPremium
        self.timing = timing
        self.writer = writer
        try Schema.migrator.migrate(writer)
    }

    // MARK: Sources

    /// Adds sources, or updates the ones that already exist. Sources that
    /// changed go to iCloud on the next sync.
    public func save(sources: [Source], at now: Date = Date()) async throws {
        try await writer.write { db in
            for source in sources { try source.saveListing(db, at: now) }
        }
    }

    /// Points a source at its new address, keeping its ID and items. Does
    /// nothing, and returns false, when another source already has that
    /// address, so a move never makes two subscriptions to one feed.
    @discardableResult
    public func move(sourceID: String, to url: String) async throws -> Bool {
        try await writer.write { db in
            try Self.move(sourceID: sourceID, to: url, db, at: Date())
        }
    }

    private static func move(sourceID: String, to url: String, _ db: Database, at now: Date) throws -> Bool {
        try db.execute(sql: """
            UPDATE source SET url = ?, publisherURLAt = max(COALESCE(publisherURLAt, 0) + 1, ?)
            WHERE id = ? AND url IS NOT ? AND NOT EXISTS (SELECT 1 FROM source WHERE url = ? AND id != ?)
            """, arguments: [url, Int64(now.timeIntervalSince1970 * 1000), sourceID, url, url, sourceID])
        guard db.changesCount > 0 else { return false }
        try FeedStyle.queueSource(sourceID, db, at: SyncLog.unknownChangeTime)
        return true
    }

    /// Gives the stored sources the titles their service lists for them
    /// now, e.g. a feed the server renamed after it was added. Only the
    /// title changes: a source's colour and everything else stay as
    /// stored, and a source in `listed` that isn't stored is not added.
    /// Each source renamed goes to iCloud on the next sync. Returns the IDs
    /// of the sources renamed.
    @discardableResult
    public func updateTitles(from listed: [Source], at now: Date = Date()) async throws -> [String] {
        let titles = listed.map { ($0.id, $0.title) }
        guard !titles.isEmpty else { return [] }
        return try await writer.write { db in
            var renamed: [String] = []
            var seen: Set<String> = []
            // A source listed twice takes its first title.
            for (id, title) in titles where seen.insert(id).inserted {
                try db.execute(sql: "UPDATE source SET title = ? WHERE id = ? AND title IS NOT ?", arguments: [title, id, title])
                guard db.changesCount > 0 else { continue }
                try SyncLog.recordChange(db, .source, key: id, at: now)
                renamed.append(id)
            }
            return renamed
        }
    }

    /// Removes a source and every item it brought in, on every device.
    public func delete(sourceID: String, at now: Date = Date()) async throws {
        try await writer.write { db in
            try Self.removeSource(sourceID, db, at: now)
            try Self.forgetRemovedBookmarkLists(db)
            try Self.deleteEmptyPositions(db, at: now)
        }
    }

    /// Adds or updates `sources` and removes the sources `removing` names,
    /// with their items, in one transaction: either all of it happens, or
    /// none of it does.
    public func save(sources: [Source], removing: [String], at now: Date = Date()) async throws {
        try await writer.write { db in
            for source in sources { try source.saveListing(db, at: now) }
            guard !removing.isEmpty else { return }
            for id in removing { try Self.removeSource(id, db, at: now) }
            try Self.forgetRemovedBookmarkLists(db)
            try Self.deleteEmptyPositions(db, at: now)
        }
    }

    private static func removeSource(_ id: String, _ db: Database, at now: Date) throws {
        try FeedStyle.recordRemoval(id, db, at: now, preservingNewerEdits: false)
        try Source.deleteOne(db, key: id)
    }

    /// Drops what was noted of the bookmark lists of accounts with no source left.
    private static func forgetRemovedBookmarkLists(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM bookmarkListRead WHERE account NOT IN (SELECT COALESCE(accountID, id) FROM source)")
    }

    public func sources() async throws -> [Source] {
        try await writer.read { db in
            try Self.listedSources(db)
        }
    }

    public func source(id: String) async throws -> Source? {
        try await writer.read { db in
            try Source.fetchOne(db, key: id)
        }
    }

    // MARK: Items

    /// Writes a batch of items in one transaction and returns how many were
    /// new. An item already stored (same source and remote ID) is left as it
    /// is: a row's content, and so its height, never changes once it can
    /// have been shown. Only `viewer` and a rich post's author and booster
    /// pictures are brought up to date: neither ever changes a height (a
    /// picture is drawn at the avatar's fixed size). `viewer` is kept so
    /// a like made on another device shows
    /// here too. It is the account's state, so it reaches every copy of the
    /// post the same account fetched (an original and its boosts, home and
    /// lists); a change the reader made here after the fetch began stays,
    /// and a new copy takes it.
    ///
    /// The first item stored for a merge key also fixes where its row sits
    /// and which item the row is shown from, except that a fediverse post
    /// is shown over its Bridgy Fed copy. Copies that arrive
    /// later, even earlier-dated ones, join the row without moving it, and
    /// a post bridged between Bluesky and the fediverse joins its other
    /// copy (`joiningBridgedCopies`), as does a copy that a rich feed's
    /// post names as itself (`PostIdentity`, with `identities` as
    /// `FetchedPage.identities`). An article and a post never share a
    /// row (`separatingKinds`).
    /// Within one batch the earliest copy wins, so the order a service
    /// returns a page in doesn't matter. A position already agreed through
    /// iCloud for the merge key wins over all of them.
    ///
    /// With `belowTheLine`, a new row is placed by its own time unless
    /// that is at or above its line: the furthest the reader has read to
    /// or is, in any view that shows the row, and the last row on screen
    /// (`PlacementLine`, ADR 0041). Then it goes directly below the line,
    /// so nothing that arrives late lands where the reader won't see it.
    /// Rows placed that way keep the order of their own times, a
    /// millisecond apart.
    @discardableResult
    public func insert(_ items: [Item], identities: [String: [String]] = [:], belowTheLine: Bool = false) async throws -> Int {
        try await writer.write { [onScreen] db in
            try Self.insert(items, identities: identities, belowTheLine: belowTheLine ? onScreen.bottoms : nil, via: .direct, db)
        }
    }

    /// Says that a timeline showing the view `viewID` is on a screen. The
    /// timeline keeps what this returns for as long as it is, and tells it
    /// the last row it shows.
    public func timelineOnScreen(viewID: String) -> TimelineOnScreen {
        TimelineOnScreen(viewID: viewID, timelines: onScreen)
    }

    /// `belowTheLine` is what each timeline on a screen shows last, when
    /// new rows are to stay below their line; nil places every row by its
    /// own time. `served` places the articles Influx Sync served at their
    /// `arrivedAt` instead (ADR 0045); nil, as for every other caller, and
    /// nothing below changes.
    static func insert(_ items: [Item], identities: [String: [String]] = [:], belowTheLine: [ScreenBottom]? = nil,
                       catchUpFrom: Date? = nil, served: ServedPlacement? = nil, via: RowEvent.Via, _ db: Database) throws -> Int {
        var joined = try joiningCopies(items, identities: identities, db)
        if let catchUpFrom {
            joined = try keepingCatchUp(joined, from: catchUpFrom, db)
        }
        let sources = Dictionary(try Source.fetchAll(db, keys: Array(Set(items.map(\.sourceID)))).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        let sourceKinds = sources.mapValues(\.kind)
        var seenIcons = Set<String>()
        for item in joined where item.kind == .article && sourceKinds[item.sourceID] == .rss {
            if let icon = item.authorAvatar, seenIcons.insert(item.sourceID).inserted {
                try db.execute(sql: "INSERT OR IGNORE INTO feedIcon (sourceID, url) VALUES (?, ?)", arguments: [item.sourceID, icon])
            }
        }
        let ordered = ReplyOrder.sort(joined, sources: sources)
        var replyOrder = ReplyOrder(sources: sources)
        // A reply stored before `replyToKey` was kept gets it before any
        // parent in the same batch checks `beforeStoredChild`.
        for item in ordered where item.replyToKey != nil {
            try db.execute(literal: """
                UPDATE item SET replyToKey = \(item.replyToKey)
                WHERE sourceID = \(item.sourceID) AND remoteID = \(item.remoteID) AND replyToKey IS NULL
                """)
        }
        var inserted = 0
        let lastLists = try lastBookmarkLists(db)
        var history: [TimelineHistory.Entry] = []
        let share = try SyncServiceLog.isOn(db)
        let now = Date()
        var line = try belowTheLine.map { try PlacementLine(db, onScreen: $0, placing: ordered, sourceKinds: sourceKinds) }
        // Only the screen holds a served article, and only one that arrived
        // here moments after the server stored it.
        var screen = try served.map {
            try PlacementLine(db, onScreen: $0.onScreen, placing: ordered, sourceKinds: sourceKinds, screenOnly: true)
        }
        for var item in ordered {
            item.id = nil
            item.viewerFetchedAt = item.viewer == nil ? nil : item.fetchedAt
            try item.insert(db, onConflict: .ignore)
            let isNew = db.changesCount > 0
            if !isNew, !item.onlyInBookmarks {
                // Stored from the bookmark list first; a timeline has it
                // now, so it shows in the other views too.
                try db.execute(literal: """
                    UPDATE item SET onlyInBookmarks = 0
                    WHERE sourceID = \(item.sourceID) AND remoteID = \(item.remoteID) AND onlyInBookmarks = 1
                    """)
            }
            if item.viewer != nil {
                try shareViewer(of: item, isNew: isNew, lastList: sources[item.sourceID].flatMap { lastLists[$0.accountID ?? $0.id] }, db)
            }
            if !isNew, let kind = sourceKinds[item.sourceID] {
                // A rich post stored before identities were kept gets them
                // the next time its feed sends it.
                try PostIdentity.recordMissing(item, sourceKind: kind, identities: identities, db)
                if kind == .sammyFeed, item.kind == .post {
                    // Its author's and booster's pictures follow the feed:
                    // one stored before the feed carried pictures, or
                    // since changed, is brought up to date. A picture is
                    // drawn at the avatar's fixed size, so the row's height
                    // stays the same.
                    try db.execute(literal: """
                        UPDATE item SET authorAvatar = \(item.authorAvatar), boostedByAvatar = \(item.boostedByAvatar)
                        WHERE sourceID = \(item.sourceID) AND remoteID = \(item.remoteID)
                            AND (authorAvatar IS NOT \(item.authorAvatar) OR boostedByAvatar IS NOT \(item.boostedByAvatar))
                        """)
                    // A repost stored before its feed gave its time gets
                    // it, so its row shows when it was boosted (#418). The
                    // row keeps its place: only the copy's date changes.
                    if item.boostedBy != nil, item.sortDate > item.publishedAt {
                        try db.execute(literal: """
                            UPDATE item SET sortDate = \(item.sortDate)
                            WHERE sourceID = \(item.sourceID) AND remoteID = \(item.remoteID)
                                AND boostedBy IS NOT NULL AND sortDate = publishedAt
                            """)
                    }
                }
            }
            guard isNew, let id = item.id else { continue }
            inserted += 1
            if let kind = sourceKinds[item.sourceID] {
                try PostIdentity.record(item, id: id, sourceKind: kind, identities: identities, db)
            }
            // Another copy joining a row brings what waits under its own
            // key: another device can have filed the post there (#535).
            if let own = item.postKey, own != item.mergeKey {
                try SyncMerge.takeWaitingPosition(under: own, for: item.mergeKey, db, at: now)
            }
            let synced = try PendingTimelinePosition.fetchOne(db, key: item.mergeKey)
            // When Influx Sync first stored this article, for one it served.
            let arrivedAt = served?.arrivedAt(of: item)
            // A position agreed through iCloud wins over the line and reply order.
            var position: PlacementLine.Position?
            var placedAt: Date
            if let synced {
                placedAt = synced.sortDate
            } else if let arrivedAt, let served {
                // Where the server first stored it, as on every device
                // (ADR 0045), unless it got here moments after that and the
                // screen already shows a later row: then directly below
                // that row, on this device only.
                position = served.isFresh(arrivedAt) ? screen?.position(of: item, at: arrivedAt) : nil
                placedAt = position?.date ?? arrivedAt
            } else {
                let ownDate = try replyOrder.beforeStoredChild(for: item, db)
                position = line?.position(of: item, at: ownDate)
                placedAt = position?.date ?? ownDate
                if let parentDate = try replyOrder.parentSortDate(for: item, placedAt: placedAt, db), placedAt <= parentDate {
                    placedAt = parentDate.addingTimeInterval(ReplyOrder.step)
                    if position?.below != nil { position?.date = placedAt }
                }
            }
            try db.execute(literal: """
                INSERT OR IGNORE INTO timelinePosition (mergeKey, sortDate, itemID)
                VALUES (\(item.mergeKey), \(placedAt), \(id))
                """)
            let isPlaced = db.changesCount > 0
            if let arrivedAt {
                try db.execute(literal: "UPDATE item SET servedAt = \(arrivedAt) WHERE id = \(id)")
            }
            var event = RowEvent(mergeKey: item.mergeKey, at: now, kind: .placed, sortDate: placedAt, sourceID: item.sourceID,
                                 remoteID: item.remoteID, publishedAt: item.publishedAt, fetchedAt: item.fetchedAt, via: via)
            if isPlaced {
                if let position {
                    if arrivedAt != nil { screen?.placed(at: position) } else { line?.placed(at: position) }
                }
                replyOrder.notePlaced(item, at: placedAt, booster: ReplyOrder.booster(of: item))
                event.how = synced != nil ? .iCloud
                    : arrivedAt != nil ? (position?.below != nil ? .belowScreen : .server)
                    : position?.below != nil ? .belowLine : position?.relisted == true ? .relisted : .ownTime
                event.lineView = position?.line?.viewID
                event.lineBound = position?.line?.kind.rawValue
                event.lineDate = position?.line?.date
                if let synced {
                    try synced.delete(db)
                } else if arrivedAt != nil {
                    // Not offered: the server is the record of a served
                    // article's position, and a row held below the screen
                    // is this device's alone (ADR 0045).
                } else if line != nil || placedAt != item.publishedAt {
                    // Share every new row from a refresh or stream, even
                    // at its own time. A device catching up could otherwise
                    // hold it below its screen and show its own fetch as
                    // the first arrival (#369, #479). For initial and older
                    // pages only a departure from publication needs sharing.
                    event.offered = try SyncLog.offerPosition(db, mergeKey: item.mergeKey, at: item.fetchedAt)
                }
                try RowEvents.record(event, db)
                if share, item.kind == .post {
                    if synced == nil {
                        history.append(.init(key: item.mergeKey, position: placedAt, first: item.fetchedAt, passed: []))
                    } else if let entry = try TimelineHistory.load(TimelineHistory.bucket(item.mergeKey), db).first(where: { $0.key == item.mergeKey }) {
                        try TimelineHistory.restorePassed(entry, db)
                    }
                }
                try placeWaitingMarkers(on: item.mergeKey, at: placedAt, db, now: now)
            } else {
                let heldRow = try Row.fetchOne(db, sql: """
                    SELECT p.sortDate, CASE WHEN pi.boostedBy IS NULL THEN NULL ELSE COALESCE(pi.boostedByID, pi.boostedBy) END AS booster
                    FROM timelinePosition p
                    LEFT JOIN item pi ON pi.id = p.itemID
                    WHERE p.mergeKey = ?
                    """, arguments: [item.mergeKey])
                let held: Date? = heldRow?["sortDate"]
                if let held {
                    let heldBooster: String? = heldRow?["booster"]
                    replyOrder.notePlaced(item, at: held, booster: heldBooster)
                }
                event.kind = .joined
                event.sortDate = held ?? placedAt
                if held != item.placement, arrivedAt == nil {
                    // A copy that would have placed the row elsewhere: devices
                    // that saw it first can disagree, so offer this position.
                    event.offered = try SyncLog.offerPosition(db, mergeKey: item.mergeKey, at: item.fetchedAt)
                }
                try RowEvents.record(event, db)
            }
            // What other devices say of the row under this copy's own key.
            if let own = item.postKey, own != item.mergeKey {
                if share, item.kind == .post,
                   let entry = try TimelineHistory.load(TimelineHistory.bucket(own), db).first(where: { $0.key == own }) {
                    try TimelineHistory.restorePassed(entry, db)
                }
                if let held = try Date.fetchOne(db, sql: "SELECT sortDate FROM timelinePosition WHERE mergeKey = ?", arguments: [item.mergeKey]) {
                    try placeWaitingMarkers(waitingFor: own, on: item.mergeKey, at: held, db, now: now)
                }
            }
        }
        try TimelineHistory.record(history, db)
        return inserted
    }

    /// Places the markers that synced before their row did, now that it is
    /// here at `date`: those naming its merge key, or `key`, the own key of
    /// a copy in it.
    private static func placeWaitingMarkers(waitingFor key: String? = nil, on mergeKey: String, at date: Date, _ db: Database, now: Date) throws {
        for marker in try PendingLastReadMarker.filter(Column("mergeKey") == (key ?? mergeKey)).fetchAll(db) {
            try placeWaitingMarker(marker, on: mergeKey, at: date, db, now: now)
        }
    }

    static func placeWaitingMarker(_ marker: PendingLastReadMarker, on mergeKey: String, at date: Date, _ db: Database, now: Date) throws {
        let arriving = LastReadMarker(viewID: marker.viewID, sortDate: date, mergeKey: mergeKey, updatedAt: marker.updatedAt)
        let reach = try advance(db, to: arriving, sentAt: marker.sortDate)
        // The marker waits until its view is here or its row's position is agreed.
        if reach == .short { return }
        // Behind this device's marker, which then wins: iCloud
        // has the other one, so this one goes up again.
        if reach == .behind, let local = try LastReadMarker.fetchOne(db, key: marker.viewID), local.mergeKey != mergeKey {
            try SyncLog.recordChange(db, .lastReadMarker, key: marker.viewID, at: now)
        }
        try marker.delete(db)
    }

    /// The merge key of the row here that shows the post another device
    /// calls `key`; nil when there is none. Mostly `key` itself. Two
    /// devices that stored a post's copies in a different order file it
    /// under different keys (ADR 0014), and then it is the row holding the
    /// copy whose own key is `key`.
    static func rowKey(for key: String, _ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT \(rowKeySQL("?1"))", arguments: [key])
    }

    /// `rowKey(for:)` as an SQL expression over the expression `key`.
    static func rowKeySQL(_ key: String) -> String {
        """
        COALESCE(
            (SELECT mergeKey FROM timelinePosition WHERE mergeKey = \(key)),
            (SELECT copy.mergeKey FROM item copy JOIN timelinePosition held ON held.mergeKey = copy.mergeKey
             WHERE copy.postKey = \(key) AND copy.kind = '\(Item.Kind.post.rawValue)' ORDER BY copy.id LIMIT 1)
        )
        """
    }

    /// Of a catch-up read's `items` (`FetchedPage.catchUpFrom`), already
    /// given the merge keys they join under, the ones to store: those
    /// already stored, which only bring their copies up to date; those
    /// placed after `start`, the newest the source had when the catch-up
    /// began, which are new to the feed; and those whose merge key already
    /// has a row in the timeline, which they join without moving it (a
    /// late repost whose Mastodon copy is here). The rest are older posts
    /// the reader never had. Stored, each would be a new row below the
    /// reader's line (ADR 0041). A whole window of them would bury the
    /// reader's place under days of old posts, so they are left out (ADR 0031). A
    /// position synced from another device for one of them isn't a row
    /// here, so it doesn't keep the post.
    static func keepingCatchUp(_ items: [Item], from start: Date, _ db: Database) throws -> [Item] {
        let older = items.filter { $0.placement <= start }
        guard !older.isEmpty else { return items }
        var stored: Set<[String]> = []
        for (sourceID, group) in Dictionary(grouping: older, by: \.sourceID) {
            let remoteIDs = group.map(\.remoteID)
            for remoteID in try String.fetchAll(db, SQLRequest<String>(literal: """
                SELECT remoteID FROM item WHERE sourceID = \(sourceID) AND remoteID IN \(remoteIDs)
                """)) {
                stored.insert([sourceID, remoteID])
            }
        }
        let rows = try Set(String.fetchAll(db, SQLRequest<String>(literal: """
            SELECT mergeKey FROM timelinePosition WHERE mergeKey IN \(Array(Set(older.map(\.mergeKey))))
            """)))
        return items.filter { item in
            item.placement > start || stored.contains([item.sourceID, item.remoteID]) || rows.contains(item.mergeKey)
        }
    }

    /// A post fetched outside a refresh (in a thread), as the store has it.
    struct ReconciledPost: Sendable {
        /// The post, with the merge key the store files it under: the other
        /// copy's, for one half of a bridged pair (`joiningBridgedCopies`)
        /// or a post a rich feed names (`PostIdentity`), else its own.
        var item: Item
        /// The account of the post's source.
        var accountID: String?
        /// The post's state as its source's stored copy now has it; nil when
        /// that source doesn't hold the post.
        var viewer: Item.Viewer?
    }

    /// Files posts fetched outside a refresh as the store files them, and
    /// brings the viewer state each came with to the stored copies of it, as
    /// a refetch would. All of a thread at once: a hundred replies one by
    /// one were a hundred write transactions, each waiting its turn.
    func reconcile(_ items: [Item]) async throws -> [ReconciledPost] {
        // Posts with no viewer state, such as a rich feed's, have nothing to bring.
        guard items.contains(where: { $0.viewer != nil }) else { return try await writer.read { try Self.reconciling(items, $0) } }
        return try await writer.write { try Self.reconciling(items, $0) }
    }

    private static func reconciling(_ items: [Item], _ db: Database) throws -> [ReconciledPost] {
        let joined = try Self.joiningCopies(items, db)
        let sources = Dictionary(try Source.fetchAll(db, keys: Array(Set(items.map(\.sourceID)))).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        let lastLists = try Self.lastBookmarkLists(db)
        // Most replies aren't stored, so there is nothing to bring.
        let held = try Set(String.fetchAll(db, SQLRequest<String>(literal: """
            SELECT DISTINCT mergeKey FROM item WHERE mergeKey IN \(Array(Set(joined.map(\.mergeKey))))
            """)))
        return try joined.map { item in
            var post = ReconciledPost(item: item, accountID: sources[item.sourceID]?.accountID)
            guard held.contains(item.mergeKey), sources[item.sourceID] != nil else { return post }
            if item.viewer != nil {
                try Self.shareViewer(of: item, isNew: false, lastList: sources[item.sourceID].flatMap { lastLists[$0.accountID ?? $0.id] }, db)
            }
            post.viewer = try Self.viewer(mergeKey: item.mergeKey, sourceID: item.sourceID, db)
            return post
        }
    }

    /// `items`, each one already stored with its stored keys, and each new
    /// one with the merge key of the row its post already has: a key only
    /// its source uses for one claiming a key that only the store gives
    /// (`reservingKindKeys`) or a rich post's key that isn't its own, then
    /// its bridged copy's (`joiningBridgedCopies`), then that of
    /// a copy it is the same post as by identity (`PostIdentity`), which
    /// is the only way an item from elsewhere comes to a rich post's key.
    /// Last, one whose key's row is of the other kind is filed apart from
    /// it (`separatingKinds`).
    static func joiningCopies(_ items: [Item], identities: [String: [String]] = [:], _ db: Database) throws -> [Item] {
        let (kept, isStored) = try keepingStoredKeys(items, db)
        let reserved = try reservingSammyPostKeys(reservingKindKeys(kept, isStored: isStored), isStored: isStored, db)
        let bridged = try joiningBridgedCopies(reserved, isStored: isStored, db)
        let joined = try PostIdentity.joining(bridged, isStored: isStored, identities: identities, db)
        return try separatingKinds(joined, isStored: isStored, db)
    }

    /// What goes before a merge key to file an item apart from a row of
    /// the other kind that holds the key (`separatingKinds`).
    static func kindKeyPrefix(_ kind: Item.Kind) -> String {
        switch kind {
        case .article: "article-of:"
        case .post: "post-of:"
        }
    }

    /// `items`, with each new one whose merge key's row is of the other
    /// kind filed apart from it, so an article and a post never share a
    /// row (ADR 0014). An article's key can be an address, and so can a
    /// Mastodon post's: a feed on a post's own host could give the post's
    /// URI as an article's ID, and the two would be one row, shown from
    /// whichever was stored first, with the post's boosters above it.
    ///
    /// A row's kind is that of the earliest item stored under its key;
    /// within a batch, of the item `insert` stores first. An item of the
    /// other kind takes the key with its kind before it (`article-of:`,
    /// `post-of:`). That key is the same for every copy, so the copies of
    /// a post kept apart still share a row with each other, as do an
    /// article's from two feeds. A post keeps its own ID in `postKey`, as
    /// a joined copy does, so what looks a post up by its ID still finds
    /// it. Neither key is ever taken from a connector
    /// (`reservingKindKeys`). Nothing stored is re-keyed, so two devices
    /// that stored the two in a different order file them under different
    /// keys, which costs what it costs a bridged pair.
    private static func separatingKinds(_ items: [Item], isStored: [Bool], _ db: Database) throws -> [Item] {
        let new = items.indices.filter { !(isStored.indices.contains($0) && isStored[$0]) }
        guard !new.isEmpty else { return items }
        // Keys compare as bytes, as SQLite compares them.
        let keys = Array(Dictionary(new.map { (Array(items[$0].mergeKey.utf8), items[$0].mergeKey) }, uniquingKeysWith: { first, _ in first }).values)
        var kinds: [[UInt8]: Item.Kind] = [:]
        for row in try Row.fetchAll(db, SQLRequest<Row>(literal: """
            SELECT mergeKey, kind FROM item WHERE id IN (SELECT MIN(id) FROM item WHERE mergeKey IN \(keys) GROUP BY mergeKey)
            """)) {
            guard let kind = Item.Kind(rawValue: row["kind"]) else { continue }
            kinds[Array((row["mergeKey"] as String).utf8)] = kind
        }
        var result = items
        let ordered = new.sorted { a, b in
            (items[a].placement, items[a].sourceID, items[a].remoteID) < (items[b].placement, items[b].sourceID, items[b].remoteID)
        }
        for index in ordered {
            let item = items[index], key = Array(item.mergeKey.utf8)
            guard let held = kinds[key] else {
                kinds[key] = item.kind
                continue
            }
            guard held != item.kind else { continue }
            if item.kind == .post {
                result[index].postKey = item.postKey ?? item.mergeKey
            }
            result[index].mergeKey = kindKeyPrefix(item.kind) + item.mergeKey
        }
        return result
    }

    /// `items`, with every new one that arrives with a key only the store
    /// gives (`kindKeyPrefix`) given the key only its source uses instead.
    /// No connector makes such a key for an article, but Mastodon takes a
    /// post's URI as the server sends it, and one sent with `post-of:`
    /// before another post's URI would join that post's row.
    private static func reservingKindKeys(_ items: [Item], isStored: [Bool]) -> [Item] {
        let prefixes = Item.Kind.allCases.map { Array(kindKeyPrefix($0).utf8) }
        var result = items
        for index in items.indices where !(isStored.indices.contains(index) && isStored[index]) {
            let key = Array(items[index].mergeKey.utf8)
            guard prefixes.contains(where: { key.starts(with: $0) }) else { continue }
            result[index].mergeKey = "\(items[index].sourceID)#\(items[index].remoteID)"
            result[index].postKey = nil
        }
        return result
    }

    /// The source kinds that are Bluesky.
    private static let blueskyKinds = [Source.Kind.blueskyFollowing, .blueskyFeed].map(\.rawValue)

    /// `items`, with each copy of a post bridged by Bridgy Fed between the
    /// fediverse and Bluesky given the merge key of its other copy, when
    /// that is stored, so the two show as one row (ADR 0014). The two
    /// copies share no ID, but a Bluesky copy's link is the original's web
    /// address (`bridgyOriginalUrl`), which is the fediverse copy's link
    /// too: so a post joins the earliest stored post from the other side
    /// with the same link. Only exactly the same address matches, and a
    /// fediverse post's link counts only when it is on the server its own
    /// ID names, since any server can claim any link. A joined copy keeps
    /// its own ID as `postKey`, and a pair admits further copies from a
    /// side only when they have the same ID as that side's copies already
    /// in it, so two posts on one service never merge. The copy stored
    /// first keeps its key, and nothing stored is re-keyed.
    /// A copy already stored (`isStored`) keeps the key it was stored
    /// under, which can differ from a fresh join's: one stored before this
    /// rule, or one whose other side has since gone.
    private static func joiningBridgedCopies(_ items: [Item], isStored: [Bool], _ db: Database) throws -> [Item] {
        let links = Array(Set(items.indices.compactMap { !isStored[$0] && items[$0].kind == .post ? items[$0].url : nil }))
        guard !links.isEmpty else { return items }
        let stored = try SQLRequest<Row>(literal: """
            SELECT item.url, item.mergeKey, item.postKey, source.kind IN \(blueskyKinds) AS fromBluesky
            FROM item JOIN source ON source.id = item.sourceID
            WHERE item.kind = \(Item.Kind.post.rawValue) AND item.url IN \(links)
            ORDER BY item.id
            """).fetchAll(db)
        guard !stored.isEmpty else { return items }
        // For each link, the stored key a new copy on each side can join,
        // the earliest: the other side's copies, and copies on its own side
        // that already joined, so a pair stays joined after the other
        // side's copies have gone (a source removed, aged out).
        var keys: [Bool: [String: String]] = [true: [:], false: [:]]
        // For each stored key, the ID of the post each side holds under it.
        var posts: [Bool: [String: String]] = [true: [:], false: [:]]
        for row in stored {
            let url: String = row["url"], key: String = row["mergeKey"], fromBluesky: Bool = row["fromBluesky"]
            let postKey: String? = row["postKey"]
            let own = postKey ?? key
            guard fromBluesky || isOwnLink(url, of: own) else { continue }
            if keys[!fromBluesky]?[url] == nil { keys[!fromBluesky]?[url] = key }
            if postKey != nil, keys[fromBluesky]?[url] == nil { keys[fromBluesky]?[url] = key }
            if posts[fromBluesky]?[key] == nil { posts[fromBluesky]?[key] = own }
        }
        let sourceIDs = Array(Set(items.map(\.sourceID)))
        let blueskySources = try Set(String.fetchAll(db, SQLRequest<String>(literal: """
            SELECT id FROM source WHERE id IN \(sourceIDs) AND kind IN \(blueskyKinds)
            """)))
        var result = items
        for index in items.indices where !isStored[index] {
            let item = items[index]
            let fromBluesky = blueskySources.contains(item.sourceID)
            guard item.kind == .post, let url = item.url, fromBluesky || isOwnLink(url, of: item.mergeKey),
                  let key = keys[fromBluesky]?[url], key != item.mergeKey,
                  // A key from this side's own service is the ID of the
                  // post first stored for the pair, so it names the post
                  // even after that copy has gone. A pair filed apart from
                  // an article is under that ID with `post-of:` before it.
                  (posts[fromBluesky]?[key] ?? postNamed(by: key, fromBluesky: fromBluesky)).map({ $0 == item.mergeKey }) ?? true
            else { continue }
            // Later items in this batch are checked against this one too.
            posts[fromBluesky]?[key] = item.mergeKey
            result[index].postKey = item.mergeKey
            result[index].mergeKey = key
        }
        return result
    }

    /// `items`, with every `sammy-post:` merge key that isn't the item's
    /// own replaced by one only its source uses, `<source ID>#<remote ID>`
    /// (ADR 0014, 0031). The namespace is a Sammy server's rich posts': a
    /// key there stands only on an item of a `.sammyFeed` source whose
    /// account is on the server the key names. So no other item can take
    /// the row of a rich post, or give its own reading state to one.
    ///
    /// Of the other connectors, RSS can never make such a key:
    /// `ArticleMapper.mergeKey` gives an ID only when it starts `http://`,
    /// `https://`, `tag:` or `urn:uuid:`, a link only as an http(s) URL, and
    /// otherwise `<source ID>#<remote ID>`, whose source ID starts `rss:`
    /// or `sammy:`. Nor can Bluesky, whose key is an `at://` URI or its
    /// source's own. Mastodon can: `MastodonMapper.mergeKey(uri:)` takes
    /// the post's URI as the server sends it, and a server can send any
    /// string, so this check is what keeps it out. Items already stored
    /// keep their keys, which were checked here when they were stored.
    private static func reservingSammyPostKeys(_ items: [Item], isStored: [Bool], _ db: Database) throws -> [Item] {
        let claiming = items.indices.filter { index in
            !(isStored.indices.contains(index) && isStored[index]) && items[index].mergeKey.hasPrefix(SammyPostKey.prefix)
        }
        guard !claiming.isEmpty else { return items }
        let sourceIDs = Array(Set(claiming.map { items[$0].sourceID }))
        let sources = Dictionary(try Source.fetchAll(db, keys: sourceIDs).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = items
        for index in claiming {
            let item = items[index]
            if let source = sources[item.sourceID], source.kind == .sammyFeed, SammyPostKey.isOwn(item.mergeKey, accountID: source.accountID) {
                continue
            }
            result[index].mergeKey = "\(item.sourceID)#\(item.remoteID)"
            result[index].postKey = nil
        }
        return result
    }

    /// `items`, with each one already stored given its stored merge key,
    /// and which of them are stored.
    private static func keepingStoredKeys(_ items: [Item], _ db: Database) throws -> ([Item], [Bool]) {
        let sourceIDs = Array(Set(items.map(\.sourceID))), remoteIDs = Array(Set(items.map(\.remoteID)))
        guard !remoteIDs.isEmpty else { return (items, []) }
        var stored: [String: [String: (mergeKey: String, postKey: String?)]] = [:]
        for row in try SQLRequest<Row>(literal: """
            SELECT sourceID, remoteID, mergeKey, postKey FROM item WHERE sourceID IN \(sourceIDs) AND remoteID IN \(remoteIDs)
            """).fetchAll(db) {
            stored[row["sourceID"], default: [:]][row["remoteID"]] = (row["mergeKey"], row["postKey"])
        }
        var isStored: [Bool] = []
        let kept = items.map { item in
            guard let keys = stored[item.sourceID]?[item.remoteID] else { isStored.append(false); return item }
            isStored.append(true)
            var kept = item
            kept.mergeKey = keys.mergeKey
            kept.postKey = keys.postKey
            return kept
        }
        return (kept, isStored)
    }

    /// The ID of the post a pair's key names on one side, when the key is
    /// from that side's service: the key itself, without the `post-of:`
    /// that files a post apart from an article.
    private static func postNamed(by key: String, fromBluesky: Bool) -> String? {
        let prefix = kindKeyPrefix(.post)
        let named = key.utf8.starts(with: prefix.utf8) ? String(key.dropFirst(prefix.count)) : key
        return named.hasPrefix("at://") == fromBluesky ? named : nil
    }

    /// Whether a fediverse post's link is on the server its ActivityPub ID
    /// names.
    private static func isOwnLink(_ url: String, of key: String) -> Bool {
        guard let link = URL(string: url)?.host()?.lowercased(), let own = URL(string: key)?.host()?.lowercased() else { return false }
        return !link.isEmpty && link == own
    }

    /// Brings `item`'s fetched viewer state to the same account's copies of
    /// its post, except those the reader changed after the fetch began or
    /// that a later-begun fetch already set; a new copy takes the newest
    /// such state instead. `lastList` is when the account's last bookmark
    /// list began (`lastBookmarkLists`).
    private static func shareViewer(of item: Item, isNew: Bool, lastList: Date?, _ db: Database) throws {
        let sameAccount: SQL = """
            sourceID IN (SELECT other.id FROM source other JOIN source this ON this.id = \(item.sourceID)
                         WHERE other.id = this.id OR other.accountID = this.accountID)
            """
        let viewer = try item.databaseDictionary["viewer"] ?? .null
        let fetchedAt = item.fetchedAt
        let notNewer: SQL = """
            (viewerChangedAt IS NULL OR viewerChangedAt < \(fetchedAt))
                AND (viewerFetchedAt IS NULL OR viewerFetchedAt <= \(fetchedAt))
            """
        // Only a fetch that began before the account's last list and lands
        // after it needs that list's date, which costs lookups of its own.
        let beganBeforeList = lastList.map { $0 > fetchedAt } ?? false
        func bookmarkFetchedAt(_ alias: String) -> SQL {
            beganBeforeList ? Self.bookmarkFetchedAt(alias) : "\(sql: alias).viewerBookmarkFetchedAt"
        }
        // A complete bookmark list that began later knows the bookmark
        // better than this fetch does, but nothing else.
        let merged: SQL = """
            CASE WHEN \(bookmarkFetchedAt("item")) > \(fetchedAt)
                THEN json_set(\(viewer), '$.bookmarked', json(CASE WHEN \(Self.isBookmarked) THEN 'true' ELSE 'false' END))
                ELSE \(viewer) END
            """
        try db.execute(literal: """
            UPDATE item SET viewer = \(merged)
            WHERE mergeKey = \(item.mergeKey) AND \(sameAccount) AND viewer IS NOT \(merged) AND \(notNewer)
            """)
        // Stamped apart from the change itself: the timeline doesn't read
        // the stamp, so a fetch that changes nothing redraws nothing.
        try db.execute(literal: """
            UPDATE item SET viewerFetchedAt = \(fetchedAt)
            WHERE mergeKey = \(item.mergeKey) AND \(sameAccount) AND viewerFetchedAt IS NOT \(fetchedAt) AND \(notNewer)
            """)
        guard isNew, let id = item.id else { return }
        let newer: SQL = """
            newer.mergeKey = \(item.mergeKey) AND newer.\(sameAccount) AND newer.id != \(id)
                AND (newer.viewerChangedAt >= \(fetchedAt) OR newer.viewerFetchedAt > \(fetchedAt))
            """
        try db.execute(literal: """
            UPDATE item SET (viewer, viewerChangedAt, viewerFetchedAt, viewerBookmarkFetchedAt) = (
                SELECT viewer, viewerChangedAt, viewerFetchedAt, \(bookmarkFetchedAt("newer")) FROM item AS newer
                WHERE \(newer)
                ORDER BY MAX(COALESCE(newer.viewerChangedAt, ''), COALESCE(newer.viewerFetchedAt, '')) DESC LIMIT 1)
            WHERE id = \(id) AND EXISTS (SELECT 1 FROM item AS newer WHERE \(newer))
            """)
        // Only a later bookmark list: the new copy takes its bookmark.
        let bookmarkNewer: SQL = """
            newer.mergeKey = \(item.mergeKey) AND newer.\(sameAccount) AND newer.id != \(id)
                AND \(bookmarkFetchedAt("newer")) > MAX(\(fetchedAt), COALESCE(item.viewerBookmarkFetchedAt, ''))
            """
        try db.execute(literal: """
            UPDATE item SET (viewer, viewerBookmarkFetchedAt) = (
                SELECT json_set(item.viewer, '$.bookmarked', json(CASE WHEN COALESCE(json_extract(newer.viewer, '$.bookmarked'), 0) = 1 THEN 'true' ELSE 'false' END)),
                       \(bookmarkFetchedAt("newer")) AS listedAt
                FROM item AS newer WHERE \(bookmarkNewer)
                ORDER BY listedAt DESC LIMIT 1)
            WHERE id = \(id) AND viewer IS NOT NULL AND EXISTS (SELECT 1 FROM item AS newer WHERE \(bookmarkNewer))
            """)
    }

    /// When the complete bookmark list that last settled the bookmark of
    /// the item `alias` names began: its own (`viewerBookmarkFetchedAt`), or
    /// its account's last list, for an item stored by then. Nil for neither.
    ///
    /// The list's date stands for every post the account held, so also for
    /// ones it settled nothing for: those it holds, and those a fetch or the
    /// reader changed after it began. That is safe because their own dates
    /// already keep out every fetch that began before the list.
    private static func bookmarkFetchedAt(_ alias: String) -> SQL {
        """
        NULLIF(MAX(COALESCE(\(sql: alias).viewerBookmarkFetchedAt, ''), COALESCE((
            SELECT read.startedAt FROM source holder JOIN bookmarkListRead read ON read.account = COALESCE(holder.accountID, holder.id)
            WHERE holder.id = \(sql: alias).sourceID AND read.lastItemID >= \(sql: alias).id
        ), '')), '')
        """
    }

    /// When the last bookmark list read to its end began, by account, or by
    /// source for one with no account.
    private static func lastBookmarkLists(_ db: Database) throws -> [String: Date] {
        let reads = try Row.fetchAll(db, sql: "SELECT account, startedAt FROM bookmarkListRead")
        return Dictionary(uniqueKeysWithValues: reads.map { ($0["account"], $0["startedAt"]) })
    }

    /// Stores an account's bookmark list as the service has it now.
    /// `items` belong to `homeSourceID`, the account's home source; those
    /// a timeline hasn't stored are kept as `onlyInBookmarks` copies, and
    /// every copy the account holds takes the fetched viewer state, as a
    /// refetch would. When `isComplete`, the list is the whole of it, so a
    /// post the account holds as bookmarked but missing from it was
    /// unbookmarked elsewhere: it is unmarked, unless the reader changed it
    /// here after `fetchedAt`, and a bookmark-only copy of it goes. Returns
    /// how many items were new.
    @discardableResult
    public func storeBookmarks(_ items: [Item], isComplete: Bool, in homeSourceID: String, fetchedAt: Date) async throws -> Int {
        try await writer.write { db in
            guard let home = try Source.fetchOne(db, key: homeSourceID) else { return 0 }
            let items = try Self.joiningCopies(items, db)
            let inserted = try Self.insert(items.filter { $0.sourceID == homeSourceID }, via: .bookmarks, db)
            guard isComplete else { return inserted }
            let sameAccount: SQL = if let accountID = home.accountID {
                "sourceID IN (SELECT id FROM source WHERE accountID = \(accountID))"
            } else {
                "sourceID = \(homeSourceID)"
            }
            let listed = Array(Set(items.map(\.mergeKey)))
            let account = home.accountID ?? home.id
            // A list that began later and was stored first has settled every
            // item up to this one; this list has only the ones after it.
            let settled = try Int64.fetchOne(db, SQLRequest<Int64>(literal: """
                SELECT lastItemID FROM bookmarkListRead WHERE account = \(account) AND startedAt > \(fetchedAt)
                """))
            let notNewer: SQL = """
                id > \(settled ?? 0) AND
                (viewerChangedAt IS NULL OR viewerChangedAt < \(fetchedAt))
                    AND (viewerFetchedAt IS NULL OR viewerFetchedAt <= \(fetchedAt))
                    AND (viewerBookmarkFetchedAt IS NULL OR viewerBookmarkFetchedAt <= \(fetchedAt))
                """
            try db.execute(literal: """
                UPDATE item SET viewer = json_set(viewer, '$.bookmarked', json('false'))
                WHERE \(sameAccount) AND \(Self.isBookmarked) AND mergeKey NOT IN \(listed) AND \(notNewer)
                """)
            // The whole list says every other post isn't bookmarked, so a
            // fetch that began before it can't bring a bookmark back. It
            // says nothing of likes or boosts, which keep their own stamp.
            // Kept once for the account: a date on its every post rewrote
            // them all, megabytes of them, at each read of the list.
            if settled == nil {
                try db.execute(literal: """
                    INSERT INTO bookmarkListRead (account, startedAt, lastItemID)
                    VALUES (\(account), \(fetchedAt), (SELECT COALESCE(MAX(id), 0) FROM item))
                    ON CONFLICT (account) DO UPDATE SET startedAt = excluded.startedAt, lastItemID = excluded.lastItemID
                    """)
            } else {
                try db.execute(literal: """
                    UPDATE item SET viewerBookmarkFetchedAt = \(fetchedAt)
                    WHERE \(sameAccount) AND viewer IS NOT NULL AND mergeKey NOT IN \(listed)
                        AND (viewerBookmarkFetchedAt IS NULL OR viewerBookmarkFetchedAt < \(fetchedAt)) AND \(notNewer)
                    """)
            }
            try db.execute(literal: "DELETE FROM item WHERE \(sameAccount) AND onlyInBookmarks = 1 AND NOT (\(Self.isBookmarked))")
            if db.changesCount > 0 { try Self.deleteEmptyPositions(db, at: fetchedAt) }
            return inserted
        }
    }

    /// How to name the item a row is shown from (`TimelineRow.id`) to its
    /// connector, for an action; nil if it has gone.
    public func itemReference(id: Int64) async throws -> ItemReference? {
        try await writer.read { db in
            try Item.fetchOne(db, key: id).map(ItemReference.init)
        }
    }

    /// Records what the reader has done to a post, on every stored copy of
    /// it that the same account fetched (its home feed and its lists can
    /// both hold the post); copies from other accounts keep their own. The
    /// change is stamped `now`, so a fetch that started earlier can't undo
    /// it. `sourceID` is the source the post was acted on from.
    public func setViewer(_ viewer: Item.Viewer, mergeKey: String, sourceID: String, at now: Date = Date()) async throws {
        try await updateViewer(mergeKey: mergeKey, sourceID: sourceID, at: now) { _ in viewer }
    }

    /// Changes the stored state of a post with `change`, read and written
    /// in one transaction, so two changes to different toggles of the same
    /// post can't overwrite each other. Copies as for `setViewer`; returns
    /// the new state of the copy in `sourceID`, or nil when it isn't
    /// stored (a post seen only in a thread).
    @discardableResult
    public func updateViewer(mergeKey: String, sourceID: String, at now: Date = Date(),
                             _ change: @escaping @Sendable (Item.Viewer) -> Item.Viewer) async throws -> Item.Viewer? {
        try await writer.write { db in
            guard let source = try Source.fetchOne(db, key: sourceID) else { return nil }
            let sameAccount: SQL = if let accountID = source.accountID {
                "sourceID IN (SELECT id FROM source WHERE accountID = \(accountID))"
            } else {
                "sourceID = \(sourceID)"
            }
            let copies = try Item.filter(literal: "mergeKey = \(mergeKey) AND \(sameAccount)").fetchAll(db)
            var result: Item.Viewer?
            for var copy in copies {
                let viewer = change(copy.viewer ?? Item.Viewer())
                if copy.sourceID == sourceID { result = viewer }
                copy.viewer = viewer
                copy.viewerChangedAt = now
                let encoded = try copy.databaseDictionary
                try db.execute(literal: """
                    UPDATE item SET viewer = \(encoded["viewer"] ?? .null), viewerChangedAt = \(encoded["viewerChangedAt"] ?? .null)
                    WHERE id = \(copy.id)
                    """)
            }
            return result
        }
    }

    /// What the reader has done to a post, as stored in `sourceID`'s copy
    /// of it; nil when that source doesn't hold the post.
    public func viewer(mergeKey: String, sourceID: String) async throws -> Item.Viewer? {
        try await writer.read { db in
            try Self.viewer(mergeKey: mergeKey, sourceID: sourceID, db)
        }
    }

    private static func viewer(mergeKey: String, sourceID: String, _ db: Database) throws -> Item.Viewer? {
        try Item.filter(Column("mergeKey") == mergeKey && Column("sourceID") == sourceID).fetchOne(db)
            .map { $0.viewer ?? Item.Viewer() }
    }

    /// The item a row is shown from (`TimelineRow.id`), as stored.
    public func item(id: Int64) async throws -> Item? {
        try await writer.read { db in
            try Item.fetchOne(db, key: id)
        }
    }

    /// Deletes posts older than 7 days and articles older than 30 days,
    /// measured from `now`, and returns how many items went. An item's age
    /// counts from when it entered its source (`Item.retainedFrom`). A
    /// bookmarked item stays in Bookmarks. Once unbookmarked, it goes at
    /// the next prune if it is old enough or came only from the bookmark list.
    @discardableResult
    public func prune(now: Date = Date()) async throws -> Int {
        try await writer.write { db in
            try TimelineHistory.prune(db, at: now)
            let expired = Item.Kind.allCases.map { kind -> SQL in
                "(kind = \(kind.rawValue) AND MIN(MAX(publishedAt, sortDate), fetchedAt) < \(now.addingTimeInterval(-Self.retention(for: kind))))"
            }.joined(separator: " OR ")
            // A copy from the bookmark list whose bookmark has gone shows
            // nowhere, so it goes too.
            let expiredAndNotBookmarked: SQL = "((\(expired)) OR onlyInBookmarks = 1) AND NOT \(Self.inBookmarks)"
            let deleted = try Item.filter(expiredAndNotBookmarked).deleteAll(db)
            // Aged-out rows' positions go from iCloud too, so its records
            // don't outlive the posts.
            let aged = try String.fetchAll(db, sql: "SELECT mergeKey FROM timelinePosition WHERE mergeKey NOT IN (SELECT mergeKey FROM item)")
            try db.execute(sql: "DELETE FROM timelinePosition WHERE mergeKey NOT IN (SELECT mergeKey FROM item)")
            try RowEvents.pruneOrphans(db)
            // A synced marker or position whose row never turned up within
            // the longest retention window never will.
            let longAgo = now.addingTimeInterval(-Self.articleRetention)
            // Look up the bookmarked URLs once for the whole cleanup. A
            // bookmarked article can have no URL, which must not keep
            // every expired page through SQL's NULL comparison.
            try db.execute(literal: """
                DELETE FROM readerArticle WHERE fetchedAt < \(longAgo) AND url NOT IN (
                    SELECT item.url FROM articleBookmark CROSS JOIN item USING (mergeKey)
                    WHERE articleBookmark.isBookmarked AND item.kind = \(Item.Kind.article.rawValue) AND item.url IS NOT NULL
                )
                """)
            try PendingLastReadMarker.filter(Column("updatedAt") < longAgo).deleteAll(db)
            let unplaced = try PendingTimelinePosition.select(Column("mergeKey"), as: String.self).filter(Column("receivedAt") < longAgo).fetchAll(db)
            try PendingTimelinePosition.filter(keys: unplaced).deleteAll(db)
            for mergeKey in aged + unplaced {
                try SyncLog.recordDeletion(db, .timelinePosition, key: mergeKey, at: now)
            }
            return deleted
        }
    }

    /// Forgets the position of every merge group that has no items left.
    /// Positions agreed through iCloud are kept aside, so the row goes back
    /// to the same place if it is fetched again, from another source.
    static func deleteEmptyPositions(_ db: Database, at now: Date) throws {
        try db.execute(literal: """
            INSERT OR REPLACE INTO pendingTimelinePosition (mergeKey, sortDate, receivedAt)
            SELECT p.mergeKey, p.sortDate, \(now) FROM timelinePosition p
            JOIN syncRecord s ON s.type = \(SyncRecordType.timelinePosition.rawValue) AND s.key = p.mergeKey
            WHERE s.systemFields IS NOT NULL AND p.mergeKey NOT IN (SELECT mergeKey FROM item)
            """)
        try db.execute(sql: "DELETE FROM timelinePosition WHERE mergeKey NOT IN (SELECT mergeKey FROM item)")
        try RowEvents.pruneOrphans(db)
    }

    // MARK: Fetching

    /// The `remoteID`s of every item stored for a source.
    public func remoteIDs(sourceID: String) async throws -> Set<String> {
        try await writer.read { db in
            try Set(String.fetchAll(db, sql: "SELECT remoteID FROM item WHERE sourceID = ?", arguments: [sourceID]))
        }
    }

    /// How fetching `sourceID` last went, or nil before its first fetch.
    public func fetchState(sourceID: String) async throws -> SourceFetchState? {
        try await writer.read { db in
            try SourceFetchState.fetchOne(db, key: sourceID)
        }
    }

    /// Clears `.signedOut` from these sources once their account has signed
    /// in again, so the alert goes at once instead of at the next fetch.
    /// Their cursors stay, so the next fetch fills the gap.
    public func clearSignedOut(sourceIDs: [String]) async throws {
        try await writer.write { db in
            for id in sourceIDs {
                guard var state = try SourceFetchState.fetchOne(db, key: id), state.problem == .signedOut else { continue }
                state.problem = nil
                state.problemSince = nil
                state.problemDetail = nil
                try state.update(db)
            }
        }
    }

    /// Every source's fetch state, delivered again after each change, for
    /// showing problems as a quiet state on the source.
    public func observeFetchStates() -> AsyncValueObservation<[SourceFetchState]> {
        ValueObservation
            .tracking { db in try SourceFetchState.order(Column("sourceID")).fetchAll(db) }
            .removeDuplicates()
            .values(in: writer)
    }

    /// Claims `sourceID` for one refresh; false while another holds it.
    func beginRefresh(of sourceID: String) -> Bool {
        refreshing.withLock { $0.insert(sourceID).inserted }
    }

    func endRefresh(of sourceID: String) {
        _ = refreshing.withLock { $0.remove(sourceID) }
    }

    /// Stores a page fetched for `request` and moves the source's cursors
    /// on, in one transaction, so a cursor never gets ahead of the items it
    /// covers. Returns how many items were new. Nothing is stored when the
    /// source was deleted while the page was in flight, or when its cursor
    /// has moved since `request` was made: the page is stale, and storing
    /// it would wind the cursor back.
    @discardableResult
    public func record(_ page: FetchedPage, for request: FetchRequest, sourceID: String) async throws -> Int {
        if page.items.contains(where: { $0.kind == .post }) {
            await reconcileBeforePlacement()
            guard !Task.isCancelled else { return 0 }
        }
        return try await writer.write { [onScreen] db in
            guard try Source.exists(db, key: sourceID) else { return 0 }
            let state = try SourceFetchState.fetchOne(db, key: sourceID) ?? SourceFetchState(sourceID: sourceID)
            let current = request.direction == .newer ? state.newerCursor : state.olderCursor
            guard current == request.cursor else { return 0 }
            // Once a source has given items, what a refresh brings is new
            // to the reader whatever its date, so it stays below their
            // line, and so does what a stream brings, also before any fetch
            // has given items. The first items a fetch gives, and older
            // pages, keep their own dates.
            let belowTheLine = request.direction == .newer && (state.hasFetchedItems || request.isStream)
            let via: RowEvent.Via = request.direction == .older ? .olderPage
                : !state.hasFetchedItems ? .firstFetch : request.isStream ? .stream : .refresh
            let inserted = try Self.insert(page.items.filter { $0.sourceID == sourceID }, identities: page.identities,
                                           belowTheLine: belowTheLine ? onScreen.bottoms : nil, catchUpFrom: page.catchUpFrom,
                                           via: via, db)
            for (remoteID, article) in page.feedArticles {
                let body = try JSONEncoder().encode(article)
                try db.execute(sql: """
                    INSERT OR IGNORE INTO feedArticle (itemID, body)
                    SELECT id, ? FROM item WHERE sourceID = ? AND remoteID = ? AND kind = ?
                    """, arguments: [body, sourceID, remoteID, Item.Kind.article.rawValue])
            }
            let next = state.recording(page, direction: request.direction, at: request.now, isStream: request.isStream)
            // A state that moved only its times is left for a while, so a
            // page of posts already stored wakes nothing that observes it.
            if state.needsRecording(next, at: request.now) {
                try next.upsert(db)
            }
            try Self.updatePublisher(sourceID, title: page.feedTitle, icon: page.articleIcon, db, at: request.now)
            // Only a page that was accepted may move its source.
            if let movedTo = page.movedTo {
                _ = try Self.move(sourceID: sourceID, to: movedTo, db, at: request.now)
            }
            return inserted
        }
    }

    static func updatePublisher(_ sourceID: String, title: String?, icon: String?, _ db: Database, at now: Date) throws {
        if let title = title {
            try db.execute(sql: """
                UPDATE source SET title = ?, publisherTitleAt = max(COALESCE(publisherTitleAt, 0) + 1, ?)
                WHERE id = ? AND kind = 'rss' AND title IS NOT ?
                """, arguments: [title, Int64(now.timeIntervalSince1970 * 1000), sourceID, title])
            // A publisher rename is not a new subscription. Preserve its
            // clock so an unseen deletion still wins on the next sync.
            if db.changesCount > 0 { try FeedStyle.queueSource(sourceID, db, at: SyncLog.unknownChangeTime) }
        }
        if let icon {
            try db.execute(sql: """
                INSERT INTO feedIcon (sourceID, url) VALUES (?, ?)
                ON CONFLICT(sourceID) DO UPDATE SET url = excluded.url WHERE url IS NOT excluded.url
                """, arguments: [sourceID, icon])
            // The feed's icon is every article's picture, and may be
            // known better now than when older rows were stored.
            try db.execute(literal: """
                UPDATE item SET authorAvatar = \(icon)
                WHERE sourceID = \(sourceID) AND kind = \(Item.Kind.article.rawValue) AND authorAvatar IS NOT \(icon)
                """)
        }
    }

    /// Records a failed fetch as the source's problem; its cursors stay put.
    public func recordFailure(_ error: ConnectorError, sourceID: String, at now: Date = Date()) async throws {
        try await writer.write { db in
            guard try Source.exists(db, key: sourceID) else { return }
            let state = try SourceFetchState.fetchOne(db, key: sourceID) ?? SourceFetchState(sourceID: sourceID)
            try state.recording(error, at: now).upsert(db)
        }
    }

    // MARK: Timeline

    /// The timeline's rows, oldest first.
    public func rows(in scope: Scope = .all) async throws -> [TimelineRow] {
        try await writer.read { db in
            try Self.rowsRequest(scope).fetchAll(db)
        }
    }

    /// The timeline's rows, oldest first, delivered again after every write
    /// that changes them. Iterate it off the main actor; the first value is
    /// the current timeline.
    public func observeRows(in scope: Scope = .all) -> AsyncValueObservation<[TimelineRow]> {
        ValueObservation
            .tracking(region: TimelineRegion()) { db in try Self.rowsRequest(scope).fetchAll(db) }
            .removeDuplicates()
            .values(in: writer)
    }

    /// Whether an item's stored viewer state says the reader bookmarked it.
    static let isBookmarked: SQL = "COALESCE(json_extract(viewer, '$.bookmarked'), 0) = 1"

    /// Whether an item belongs in Bookmarks: its service says the reader
    /// bookmarked it, or it keeps its own bookmark (an article, or a rich
    /// feed's post) and its merge key has one. A joined row whose only
    /// bookmark is a service copy's is then shown from that copy, so it
    /// shows its bookmark on; and a Mastodon or Bluesky copy never stays
    /// in Bookmarks for an own bookmark its controls can't remove, as when
    /// the rich feed it joined was removed.
    static let inBookmarks: SQL = """
        (\(isBookmarked) OR (
            (item.kind = \(Item.Kind.article.rawValue) OR item.sourceID IN (SELECT id FROM source WHERE kind = \(Source.Kind.sammyFeed.rawValue)))
            AND item.mergeKey IN (SELECT mergeKey FROM articleBookmark WHERE isBookmarked = 1)
        ))
        """

    /// Whether an item in the rows query is a rich feed's post. A row with
    /// one is shown from it: it is the fullest copy of the post, and the
    /// other copies are what it names as itself (ADR 0031).
    static let isRichPost: SQL = "(source.kind = \(Source.Kind.sammyFeed.rawValue) AND item.kind = \(Item.Kind.post.rawValue))"

    /// Whether an item in the rows query is a Bridgy Fed copy of a
    /// fediverse post: a Bluesky item linked anywhere but bsky.app. A row
    /// with the fediverse copy too is shown from that, which has the full
    /// text, links and content warning that the Bluesky copy cuts (ADR 0014).
    static let isBridgedCopy: SQL = """
        (source.kind IN \(blueskyKinds) AND item.url IS NOT NULL AND item.url NOT LIKE 'https://bsky.app/%')
        """

    /// First in a merge group is the copy the view shows. The Desk
    /// applies its filters to that same copy in each view.
    static let copyOrder: SQL = """
        \(isRichPost) DESC, \(isBridgedCopy), COALESCE(item.id = p.itemID, 0) DESC, item.sortDate, item.sourceID, remoteID
        """

    private static func timelineMembership(_ scope: Scope, bookmarkOnlyCopies: Bool = false) -> SQL {
        switch scope {
        case .all:
            bookmarkOnlyCopies ? "1 = 1" : "onlyInBookmarks = 0"
        case .sources(let ids):
            "sourceID IN \(Array(ids)) AND onlyInBookmarks = 0"
        case .bookmarked:
            inBookmarks
        }
    }

    /// One row per merge key, at the position fixed when the group was first
    /// stored, ordered by that position's date and then merge key. The row
    /// is shown from a rich feed's post over any other copy of it
    /// (`isRichPost`), then from a fediverse post over its Bridgy Fed copy
    /// (`isBridgedCopy`), then from the item that fixed the position while it is in scope;
    /// otherwise from the in-scope item with the earliest sort date, ties
    /// broken on source and remote ID. Each booster is named
    /// once, at their earliest boost, however many of the reader's accounts
    /// saw it. A row shown from a rich post with no picture shows another
    /// copy's, a rich post's first.
    /// With `mergeKey`, only that merge group's row, as `scope` shows it.
    /// `bookmarkOnlyCopies` lets `.all` include items stored only from a
    /// bookmark list (the item link's lookup); timelines never set it.
    /// `start` leaves out the rows placed before it, whole groups at a time,
    /// since every copy of a row shares its position. `withAgreedArrivals`
    /// is false only for `TimelineRegion`, which reads no rows.
    static func rowsRequest(_ scope: Scope, mergeKey: String? = nil, bookmarkOnlyCopies: Bool = false,
                            from start: Date? = nil, withAgreedArrivals: Bool = true) -> SQLRequest<TimelineRow> {
        let agreedArrival: SQL = withAgreedArrivals ? """
            (
                SELECT modifiedAt FROM syncRecord
                WHERE type = \(SyncRecordType.timelinePosition.rawValue) AND key = i.mergeKey
                    AND isDeleted = 0 AND modifiedAt > \(SyncLog.unknownChangeTime)
                    AND modifiedAt < i.fetchedAt
            )
            """ : "NULL"
        let onlyKey: SQL = mergeKey.map { "AND item.mergeKey = \($0)" } ?? ""
        let fromStart: SQL = start.map { "AND p.sortDate >= \($0)" } ?? ""
        let inScope = timelineMembership(scope, bookmarkOnlyCopies: bookmarkOnlyCopies)
        return """
            WITH ranked AS (
                SELECT item.id, row_number() OVER (
                    PARTITION BY item.mergeKey
                    ORDER BY \(copyOrder)
                ) AS rank
                FROM item
                JOIN timelinePosition p ON p.mergeKey = item.mergeKey
                JOIN source ON source.id = item.sourceID
                WHERE \(inScope) \(onlyKey) \(fromStart)
            )
            SELECT
                i.id, i.kind, i.mergeKey, i.sourceID, COALESCE(json_extract(s.style, '$.title.value'), s.title) AS sourceTitle,
                COALESCE(json_extract(s.style, '$.color.value'), s.colorIndex) AS colorIndex, s.kind AS sourceKind,
                CASE WHEN i.kind = 'article' AND
                     (json_extract(s.style, '$.picture.value') NOT LIKE 'asset:%' OR EXISTS (
                         SELECT 1 FROM feedPicture WHERE revision = json_extract(s.style, '$.picture.value') AND sourceID = s.id
                     )) THEN json_extract(s.style, '$.picture.value') END AS feedPicture,
                CASE WHEN i.kind = 'article' THEN json_extract(s.style, '$.title.value') END AS feedTitle,
                -- No more of a name or a title than a row can show, as for
                -- the body below (TimelineRow.nameLimit, titleLimit).
                substr(i.authorName, 1, \(TimelineRow.nameLimit + 1)) AS authorName, i.authorHandle,
                -- The shown copy's picture. A row shown from a rich post
                -- with none takes another in-scope copy's, a rich post's
                -- first (its Mastodon copy may have one). Any other row is
                -- shown from its fullest copy as before, and never pays for
                -- the lookup.
                CASE
                    WHEN i.authorAvatar IS NOT NULL OR s.kind <> \(Source.Kind.sammyFeed.rawValue) OR i.kind <> \(Item.Kind.post.rawValue)
                        THEN i.authorAvatar
                    ELSE (
                        SELECT item.authorAvatar FROM item JOIN source ON source.id = item.sourceID
                        WHERE item.mergeKey = i.mergeKey AND item.authorAvatar IS NOT NULL AND \(inScope)
                        ORDER BY \(isRichPost) DESC, item.sortDate, item.sourceID, item.remoteID
                        LIMIT 1
                    )
                END AS authorAvatar,
                substr(i.title, 1, \(TimelineRow.titleLimit + 1)) AS title,
                -- No more of the body than a row can show (TimelineRow.bodyLimit
                -- UTF-16 units, so at most that many characters, and one more
                -- to tell it was cut): a row is never built from a whole
                -- 100,000-character post.
                substr(i.body, 1, \(TimelineRow.bodyLimit + 1)) AS body, i.url,
                i.publishedAt, p.sortDate, MIN(i.sortDate, i.fetchedAt) AS postedAt,
                -- When the row first arrived here: the earliest fetch of
                -- any copy, since a copy shown in preference can come
                -- later than the one that made the row (#282). A row at
                -- its shown copy's own place needs no lookup.
                CASE
                    WHEN p.sortDate = MIN(i.sortDate, i.fetchedAt) THEN i.fetchedAt
                    ELSE (SELECT MIN(fetchedAt) FROM item WHERE mergeKey = i.mergeKey)
                END AS fetchedAt,
                -- Row Details needs the earliest claim even when the row
                -- sits at publication time and shows no arrow (#479).
                \(agreedArrival) AS agreedArrival,
                i.replyToHandle, i.linkCard, i.media, i.quote, i.viewer, i.links, i.badge,
                -- A warning on any copy in scope covers the row, whichever
                -- copy it is shown from: a bridged copy can lose the mark.
                -- One that covers the words goes first (Item.cover(with:)).
                CASE
                    WHEN instr(i.contentWarning, '"coversText":true') > 0 THEN i.contentWarning
                    ELSE COALESCE((
                        SELECT contentWarning FROM item
                        WHERE mergeKey = i.mergeKey AND contentWarning IS NOT NULL AND \(inScope)
                        ORDER BY instr(contentWarning, '"coversText":true') > 0 DESC, sourceID, remoteID
                        LIMIT 1
                    ), i.contentWarning)
                END AS contentWarning,
                -- Served only when the server's copy placed the row, not
                -- when it joined a row a fetch here placed (ADR 0045).
                CASE WHEN i.id = p.itemID THEN i.servedAt END AS servedAt,
                -- Whether the copy that placed the row is a rich feed's
                -- repost, whose coming late is expected (#415).
                EXISTS (
                    SELECT 1 FROM item placing JOIN source ps ON ps.id = placing.sourceID
                    WHERE placing.id = p.itemID AND placing.boostedBy IS NOT NULL
                        AND ps.kind = \(Source.Kind.sammyFeed.rawValue)
                ) AS placedByRepost,
                -- A rich post's thread: from any of its rich copies in scope
                -- that names one, its own first (TimelineRow.threadItemID).
                CASE
                    WHEN s.kind <> \(Source.Kind.sammyFeed.rawValue) OR i.kind <> \(Item.Kind.post.rawValue) THEN NULL
                    WHEN i.actionRef GLOB 'thread:?*' THEN i.id
                    ELSE (
                        SELECT id FROM item
                        WHERE mergeKey = i.mergeKey AND kind = \(Item.Kind.post.rawValue) AND actionRef GLOB 'thread:?*'
                            AND sourceID IN (SELECT id FROM source WHERE kind = \(Source.Kind.sammyFeed.rawValue)) AND \(inScope)
                        ORDER BY sortDate, sourceID, remoteID
                        LIMIT 1
                    )
                END AS threadItemID,
                (
                    SELECT group_concat(boostedBy, \(TimelineRow.boosterSeparator))
                    FROM (
                        SELECT boostedBy FROM (
                            -- Once per account; and once per name where a
                            -- rich post has a booster of that name: a rich
                            -- post merges only with its own bridged copies,
                            -- where one person's boost arrives again under
                            -- the bridge's ID (#270).
                            SELECT boostedBy, sortDate, sourceID, remoteID, row_number() OVER (
                                PARTITION BY CASE
                                    WHEN EXISTS (
                                        SELECT 1 FROM item r JOIN source rs ON rs.id = r.sourceID
                                        WHERE r.mergeKey = item.mergeKey AND r.boostedBy = item.boostedBy
                                            AND rs.kind = \(Source.Kind.sammyFeed.rawValue) AND r.kind = \(Item.Kind.post.rawValue)
                                    ) THEN 'rich:' || item.boostedBy
                                    ELSE COALESCE(item.boostedByID, item.boostedBy)
                                END
                                ORDER BY item.sortDate, item.sourceID, item.remoteID
                            ) AS boost
                            FROM item
                            WHERE item.mergeKey = i.mergeKey AND item.boostedBy IS NOT NULL AND \(inScope)
                        )
                        WHERE boost = 1
                        ORDER BY sortDate, sourceID, remoteID
                    )
                ) AS boosters,
                (
                    SELECT boostedByAvatar FROM item
                    WHERE mergeKey = i.mergeKey AND boostedBy IS NOT NULL AND \(inScope)
                    ORDER BY sortDate, sourceID, remoteID
                    LIMIT 1
                ) AS boosterAvatar,
                -- When it was first boosted, never after that copy was
                -- fetched. A rich feed's repost without a time of its own
                -- is dated at the original, so only a dated copy's boost
                -- counts (#270): a rich repost's only when its feed gave
                -- the repost's time (#418). A row boosted only by undated
                -- rich reposts has none (#415).
                (
                    SELECT MIN(MIN(sortDate, fetchedAt)) FROM item
                    WHERE mergeKey = i.mergeKey AND boostedBy IS NOT NULL AND \(inScope)
                        AND (sortDate > publishedAt
                             OR sourceID NOT IN (SELECT id FROM source WHERE kind = \(Source.Kind.sammyFeed.rawValue)))
                ) AS boostedAt,
                COALESCE(r.isRead, 0) AS isRead,
                COALESCE(b.isBookmarked, 0) AS articleBookmarked
            FROM ranked
            JOIN item i ON i.id = ranked.id AND ranked.rank = 1
            JOIN timelinePosition p ON p.mergeKey = i.mergeKey
            JOIN source s ON s.id = i.sourceID
            LEFT JOIN articleReadState r ON r.mergeKey = i.mergeKey
            LEFT JOIN articleBookmark b ON b.mergeKey = i.mergeKey
            ORDER BY p.sortDate, i.mergeKey
            """
    }

    /// A saved view's rows, oldest first, without the ones its filters
    /// hide. A view that no longer exists has none.
    public func rows(inView viewID: String) async throws -> [TimelineRow] {
        try await writer.read { db in
            try Self.rows(inView: viewID, db)
        }
    }

    /// A saved view's rows as `rows(inView:)` reads them, delivered again
    /// after every write that changes them, including a change to the view
    /// or its filters. Filtered rows never reach the timeline, so they are
    /// never laid out and never take space.
    public func observeRows(inView viewID: String) -> AsyncValueObservation<[TimelineRow]> {
        Self.rowsObservation(inView: viewID)
            .removeDuplicates()
            .values(in: writer)
    }

    static func rowsObservation(inView viewID: String) -> ValueObservation<ValueReducers.Fetch<[TimelineRow]>> {
        ValueObservation.tracking(region: TimelineRegion()) { db in try Self.rows(inView: viewID, db) }
    }

    /// `start` leaves out the rows placed before it.
    static func rows(inView viewID: String, from start: Date? = nil, _ db: Database) throws -> [TimelineRow] {
        guard let scope = try timelineScope(inView: viewID, db) else { return [] }
        let rows = try rowsRequest(scope, from: start).fetchAll(db)
        return try timelineFilter(inView: viewID, db).apply(to: rows)
    }

    private static func timelineScope(inView viewID: String, _ db: Database) throws -> Scope? {
        switch SavedView.Scope(viewID: viewID) {
        case .all:
            return .all
        case .bookmarks:
            return .bookmarked
        case let .service(service):
            let sources = try Source.fetchAll(db).filter { SourceService($0.kind) == service }
            return .sources(Set(sources.map(\.id)))
        case let .source(sourceID):
            return .sources([sourceID])
        case let .saved(id):
            guard let view = try SavedView.fetchOne(db, key: id) else { return nil }
            return .sources(Set(view.sourceIDs))
        }
    }

    private static func timelineFilter(inView viewID: String, _ db: Database) throws -> TimelineFilter {
        let filters = try ContentFilter.filter(Column("isEnabled") == true).fetchAll(db).filter { $0.applies(in: viewID) }
        return TimelineFilter(filters)
    }

    // MARK: Saved views and filters

    /// Rows a saved view has to catch up on, using its last-read marker.
    /// A new view opens at the newest rows. A missing view has no count.
    /// Read the marker, membership, filters and merged rows in one snapshot.
    public func unreadCount(inSavedView id: String) async throws -> Int? {
        guard !SavedView.isBuiltIn(id) else { return nil }
        return try await writer.read { db in
            guard try SavedView.exists(db, key: id) else { return nil }
            guard let marker = try LastReadMarker.fetchOne(db, key: id) else { return 0 }
            // Keep the marker second for ties and stored date precision.
            let rows = try Self.rows(inView: id, from: marker.sortDate.addingTimeInterval(-1), db)
            guard let first = ReadingPosition.firstRow(after: marker, in: rows) else { return 0 }
            return rows.count - first
        }
    }

    /// The saved views, in list order; the All view isn't among them.
    public func savedViews() async throws -> [SavedView] {
        try await writer.read { db in
            try Self.savedViewsRequest.fetchAll(db)
        }
    }

    /// The saved views, in list order, delivered again after each change.
    public func observeSavedViews() -> AsyncValueObservation<[SavedView]> {
        ValueObservation
            .tracking { db in try Self.savedViewsRequest.fetchAll(db) }
            .removeDuplicates()
            .values(in: writer)
    }

    private static var savedViewsRequest: QueryInterfaceRequest<SavedView> {
        SavedView.order(Column("sortIndex"), Column("name"))
    }

    /// Adds a saved view, or updates the one with its ID.
    public func save(view: SavedView) async throws {
        try await writer.write { db in
            guard try SavedView.fetchOne(db, key: view.id) != view else { return }
            try view.upsert(db)
            try SyncLog.recordChange(db, .savedView, key: view.id, at: Date())
        }
    }

    /// Changes a saved view as it is stored now, in one write, so two
    /// changes made in quick succession (a rename and a source switched on)
    /// never start from the same old copy and undo each other. Does nothing
    /// if the view has gone.
    public func updateView(id: String, at now: Date = Date(), _ change: @escaping @Sendable (inout SavedView) -> Void) async throws {
        try await writer.write { db in
            guard var view = try SavedView.fetchOne(db, key: id) else { return }
            change(&view)
            view.id = id
            view.updatedAt = now
            try view.update(db)
            try SyncLog.recordChange(db, .savedView, key: id, at: now)
        }
    }

    /// Removes a saved view with its own filters, last-read marker and
    /// reading place, on every device.
    public func deleteView(id: String, at now: Date = Date()) async throws {
        guard !SavedView.isBuiltIn(id) else { return }
        try await writer.write { db in
            let filterIDs = try String.fetchAll(db, sql: "SELECT id FROM contentFilter WHERE viewID = ?", arguments: [id])
            try Self.deleteView(id: id, db)
            try SyncLog.recordDeletion(db, .savedView, key: id, at: now)
            try SyncLog.recordDeletion(db, .lastReadMarker, key: id, at: now)
            try SyncLog.recordDeletion(db, .readingPlace, key: id, at: now)
            for filterID in filterIDs {
                try SyncLog.recordDeletion(db, .contentFilter, key: filterID, at: now)
            }
        }
    }

    static func deleteView(id: String, _ db: Database) throws {
        try SavedView.deleteOne(db, key: id)
        try ContentFilter.filter(Column("viewID") == id).deleteAll(db)
        try LastReadMarker.deleteOne(db, key: id)
        try PendingLastReadMarker.filter(Column("viewID") == id).deleteAll(db)
        try ReadingPlace.deleteOne(db, key: id)
    }

    /// Every filter, for every view, by pattern.
    public func filters() async throws -> [ContentFilter] {
        try await writer.read { db in
            try Self.filtersRequest.fetchAll(db)
        }
    }

    /// Every filter, delivered again after each change.
    public func observeFilters() -> AsyncValueObservation<[ContentFilter]> {
        ValueObservation
            .tracking { db in try Self.filtersRequest.fetchAll(db) }
            .removeDuplicates()
            .values(in: writer)
    }

    private static var filtersRequest: QueryInterfaceRequest<ContentFilter> {
        ContentFilter.order(Column("pattern").collating(.nocase), Column("id"))
    }

    /// Adds a filter, or updates the one with its ID.
    public func save(filter: ContentFilter) async throws {
        try await writer.write { db in
            guard try ContentFilter.fetchOne(db, key: filter.id) != filter else { return }
            try filter.upsert(db)
            try SyncLog.recordChange(db, .contentFilter, key: filter.id, at: Date())
        }
    }

    public func deleteFilter(id: String, at now: Date = Date()) async throws {
        try await writer.write { db in
            _ = try ContentFilter.deleteOne(db, key: id)
            try SyncLog.recordDeletion(db, .contentFilter, key: id, at: now)
        }
    }

    // MARK: Read state

    /// Moves a saved view's last-read marker to `row`, unless the marker is
    /// already further along; returns whether it moved. A move goes to
    /// iCloud on the next sync, where the furthest marker wins.
    ///
    /// A row's date can differ between devices, so the marker
    /// always takes this store's date for the row, never the one it arrived
    /// with. A marker for a row this store doesn't have yet is set aside,
    /// leaving the current marker where it is, and placed by `insert` when
    /// the row arrives; the next synced marker usually names a row this
    /// store has anyway.
    @discardableResult
    public func moveLastReadMarker(viewID: String, to row: (sortDate: Date, mergeKey: String), at now: Date = Date(), passedPosts: [String] = []) async throws -> Bool {
        try await writer.write { db in
            guard let localDate = try Date.fetchOne(db, sql: "SELECT sortDate FROM timelinePosition WHERE mergeKey = ?", arguments: [row.mergeKey]) else {
                try PendingLastReadMarker(viewID: viewID, mergeKey: row.mergeKey, updatedAt: now, sortDate: row.sortDate).upsert(db)
                return false
            }
            let marker = LastReadMarker(viewID: viewID, sortDate: localDate, mergeKey: row.mergeKey, updatedAt: now)
            guard try Self.advance(db, to: marker) else {
                return false
            }
            try TimelineHistory.passed(passedPosts, in: viewID, db)
            // Another device read further, to a row that isn't here yet.
            // Its marker is the shared one, so this one doesn't go up over
            // it until the reader is past it here too.
            if try !Self.isBehindWaitingMarker(marker, db) {
                try SyncLog.recordChange(db, .lastReadMarker, key: viewID, at: now)
            }
            try SyncJournal.note(db, .place, "marker of \(viewID) read on to \(SyncJournal.describe(marker))", at: now)
            return true
        }
    }

    /// Whether a marker from another device that waits for its row is
    /// further along than `marker`, by the date its sender had for the row,
    /// as a marker that arrives is compared (`SyncMerge.mergeMarker`).
    private static func isBehindWaitingMarker(_ marker: LastReadMarker, _ db: Database) throws -> Bool {
        try PendingLastReadMarker.filter(Column("viewID") == marker.viewID).fetchAll(db).contains { waiting in
            guard let date = waiting.sortDate else { return false }
            return LastReadMarker(viewID: waiting.viewID, sortDate: date, mergeKey: waiting.mergeKey, updatedAt: waiting.updatedAt)
                .isAhead(of: marker)
        }
    }

    /// Stores `candidate` if it is further along than the view's marker.
    @discardableResult
    static func advance(_ db: Database, to candidate: LastReadMarker) throws -> Bool {
        if let current = try LastReadMarker.fetchOne(db, key: candidate.viewID), !candidate.isAhead(of: current) {
            return false
        }
        try candidate.upsert(db)
        return true
    }

    /// How far a marker from another device was followed here.
    enum MarkerReach {
        /// The marker here is on the row it names.
        case there
        /// The marker here is further along already.
        case behind
        /// The marker waits for its view or stops short of unread rows.
        case short
    }

    static func hasMarkerView(_ viewID: String, _ db: Database) throws -> Bool {
        try SavedView.isBuiltIn(viewID) || SavedView.exists(db, key: viewID)
    }

    /// Finds an unread row between two positions, or the visible predecessor
    /// of a single position. Whole-timeline markers still use every position.
    enum MarkerRows {
        case wholeTimeline
        case view(Scope, TimelineFilter)

        init?(inView viewID: String, _ db: Database) throws {
            if viewID == SavedView.allID {
                self = .wholeTimeline
            } else {
                guard let scope = try timelineScope(inView: viewID, db) else { return nil }
                self = try .view(scope, timelineFilter(inView: viewID, db))
            }
        }

        func row(before upper: LastReadMarker, after lower: LastReadMarker? = nil, _ db: Database) throws -> (sortDate: Date, mergeKey: String)? {
            let after: SQL = lower.map { "AND (position.sortDate, position.mergeKey) > (\($0.sortDate), \($0.mergeKey))" } ?? ""
            let order: SQL = lower == nil ? "position.sortDate DESC, position.mergeKey DESC" : "position.sortDate, position.mergeKey"
            var fields: SQL = ""
            var join: SQL = ""
            var membership: SQL = ""
            var hides: ((_ author: String, _ fields: [String?]) -> Bool)?
            if case let .view(scope, filter) = self {
                let inScope = timelineMembership(scope)
                if filter.isEmpty {
                    membership = "AND EXISTS (SELECT 1 FROM item WHERE item.mergeKey = position.mergeKey AND \(inScope))"
                } else {
                    // Evaluate the same copy the view displays; a hidden copy
                    // does not let a second copy make the row visible.
                    join = """
                        CROSS JOIN item ON item.id = (
                            SELECT item.id FROM item JOIN source ON source.id = item.sourceID
                            JOIN timelinePosition p ON p.mergeKey = item.mergeKey
                            WHERE item.mergeKey = position.mergeKey AND \(inScope)
                            ORDER BY \(copyOrder) LIMIT 1
                        )
                        """
                    fields = """
                        , substr(item.title, 1, \(TimelineRow.titleLimit + 1)) AS title,
                          substr(item.body, 1, \(TimelineRow.bodyLimit + 1)) AS body,
                          json_extract(item.linkCard, '$.title') AS cardTitle,
                          json_extract(item.quote, '$.body') AS quoteBody,
                          CASE WHEN item.kind = 'post' THEN item.authorHandle ELSE '' END AS author
                        """
                    hides = filter.matcher()
                }
            }
            let limit: SQL = hides == nil ? "LIMIT 1" : ""
            let rows = try Row.fetchCursor(db, SQLRequest<Row>(literal: """
                SELECT position.sortDate, position.mergeKey \(fields)
                FROM timelinePosition position \(join)
                WHERE (position.sortDate, position.mergeKey) < (\(upper.sortDate), \(upper.mergeKey)) \(after) \(membership)
                ORDER BY \(order) \(limit)
                """))
            while let row = try rows.next() {
                if let hides {
                    let title: String? = row["title"]
                    if hides(row["author"], [title.map { TimelineRow.line($0, limit: TimelineRow.titleLimit) },
                                             TimelineRow.bounded(row["body"], []).0, row["cardTitle"], row["quoteBody"]]) { continue }
                }
                return (row["sortDate"], row["mergeKey"])
            }
            return nil
        }
    }

    /// Stores `candidate`, a marker from another device on a row that is
    /// here, if it is further along than the view's marker.
    ///
    /// `sentAt` is the date the row had on that device. Where the row sits
    /// later here, the marker says nothing of the rows between, so it never
    /// goes over one that is unread. It then goes to the last row before
    /// `sentAt`, which the reader did pass there.
    static func advance(_ db: Database, to candidate: LastReadMarker, sentAt: Date?) throws -> MarkerReach {
        if let sentAt, sentAt < candidate.sortDate {
            guard let rows = try MarkerRows(inView: candidate.viewID, db) else { return .short }
            var read = candidate
            read.sortDate = sentAt
            var from = read
            if let current = try LastReadMarker.fetchOne(db, key: candidate.viewID), current.isAhead(of: read) { from = current }
            if try rows.row(before: candidate, after: from, db) != nil {
                if let before = try rows.row(before: read, db) {
                    read.sortDate = before.sortDate
                    read.mergeKey = before.mergeKey
                    try advance(db, to: read)
                }
                return .short
            }
        } else if try !hasMarkerView(candidate.viewID, db) {
            return .short
        }
        return try advance(db, to: candidate) ? .there : .behind
    }

    /// The earliest of the views' last-read markers, counting those set
    /// aside until their row arrives: how far back every timeline needs its
    /// posts, so each view's unread rows, and a set-aside marker's row, are
    /// all here.
    public func earliestLastReadDate() async throws -> Date? {
        try await writer.read { db in
            try Date.fetchOne(db, sql: """
                SELECT MIN(sortDate) FROM (
                    SELECT sortDate FROM lastReadMarker
                    UNION ALL SELECT sortDate FROM pendingLastReadMarker WHERE sortDate IS NOT NULL
                )
                """)
        }
    }

    /// How far back a source's timeline has been fetched: the earliest
    /// placement (its timeline date, never later than its fetch) of the
    /// items kept from it, or nil when there are none. Not the publish
    /// date, which a fresh boost of an old post would make look further
    /// back than the pages fetched. Items placed before `notBefore` (the
    /// retention floor) don't count: the only ones left are bookmarks kept
    /// past it, which say nothing about the pages since.
    public func oldestItemDate(sourceID: String, notBefore: Date = .distantPast) async throws -> Date? {
        try await writer.read { db in
            try Date.fetchOne(db, sql: """
                SELECT MIN(MIN(sortDate, fetchedAt)) FROM item
                WHERE sourceID = ? AND onlyInBookmarks = 0 AND MIN(sortDate, fetchedAt) >= ?
                """, arguments: [sourceID, notBefore])
        }
    }

    /// The latest time of a post kept from a source's timeline, never
    /// after it was fetched, or nil when there are none: where a catch-up
    /// read of it begins (`FetchedPage.catchUpFrom`). By the posts' own
    /// times, not a dated repost's (#418): a rich page is ordered by its
    /// posts' times, so a post written before a recent repost of an older
    /// one, but after the newest post held, is still new to the reader.
    public func newestItemDate(sourceID: String) async throws -> Date? {
        try await writer.read { db in
            try Date.fetchOne(db, sql: """
                SELECT MAX(MIN(publishedAt, fetchedAt)) FROM item WHERE sourceID = ? AND onlyInBookmarks = 0
                """, arguments: [sourceID])
        }
    }

    public func lastReadMarker(viewID: String) async throws -> LastReadMarker? {
        try await writer.read { db in
            try LastReadMarker.fetchOne(db, key: viewID)
        }
    }

    /// A view's marker, delivered again whenever it moves, whether this
    /// device's reader moved it or one arrived from another device.
    public func observeLastReadMarker(viewID: String) -> AsyncValueObservation<LastReadMarker?> {
        ValueObservation
            .tracking { db in try LastReadMarker.fetchOne(db, key: viewID) }
            .removeDuplicates()
            .values(in: writer)
    }

    // MARK: Reading place

    /// Moves a saved view's reading place to `row`, which is at the top of
    /// the reader's screen, if the move may replace the shared place
    /// (ADR 0028): the reader had seen the place it replaces, or the row
    /// is further along than it. Any other move stays on this device: it
    /// was made from a screen that hadn't caught up, and must not take
    /// every device back with it. A move that stands is one more than the
    /// place it replaces, and goes to iCloud on the next sync.
    ///
    /// The rule is applied here, in the same write, because the place may
    /// have changed since the timeline last heard of it. `knowledge` is
    /// what the reader had seen when they moved. `because` says what made
    /// the timeline save, for the sync journal.
    @discardableResult
    public func moveReadingPlace(viewID: String, to row: (sortDate: Date, mergeKey: String), at now: Date = Date(),
                                 knowing knowledge: PlaceKnowledge = .current,
                                 because reason: String? = nil) async throws -> ReadingPlaceMove {
        let write: @Sendable (Database) throws -> ReadingPlaceMove = { db in
            let current = try ReadingPlace.fetchOne(db, key: viewID)
            if let current, current.standsOn(mergeKey: row.mergeKey, sortDate: row.sortDate) {
                return .unchanged(current)
            }
            var place = ReadingPlace(viewID: viewID, mergeKey: row.mergeKey, sortDate: row.sortDate, updatedAt: now,
                                     move: ReadingPlace.move(after: current?.move), device: try SyncLog.device(db))
            let why = reason.map { " (\($0))" } ?? ""
            var basis = "the first place"
            if let current {
                if knowledge.includes(current) {
                    basis = "the reader had seen the place before it"
                } else if try SyncMerge.furtherAlong(place, than: current, db) {
                    basis = "further along than the place here, which the reader hadn't seen"
                } else {
                    try SyncJournal.note(db, .place, """
                        move of \(viewID) to \(row.mergeKey) stays on this device\(why): the reader hadn't seen the \
                        place \(SyncJournal.describe(current)), and this isn't further along
                        """)
                    return .stayedLocal(current: current)
                }
            }
            try SyncLog.recordChange(db, .readingPlace, key: viewID, at: now)
            place.updatedAt = try SyncRecordState.fetchOne(db, key: SyncRecord.name(type: .readingPlace, key: viewID))?.modifiedAt ?? now
            try place.upsert(db)
            try SyncJournal.note(db, .place, """
                place of \(viewID) set here\(why): \(SyncJournal.describe(place)); \(basis); \
                was \(SyncJournal.describe(current))
                """)
            if let timing = self.timing {
                let key = PreviewPlaceTiming.key(place)
                db.afterNextTransaction { _ in timing.committed(key) }
            }
            return .moved(place)
        }
        do {
            return try await writer.write(write)
        } catch let error as DatabaseError where error.resultCode == .SQLITE_BUSY || error.resultCode == .SQLITE_LOCKED {
            // There may be no next scroll after the phone locks. Retry
            // once, outside the transaction, with exactly the knowledge
            // the reader had. A remote move in between must still win.
            try await Task.sleep(for: .milliseconds(200))
            return try await writer.write(write)
        }
    }

    public func readingPlace(viewID: String) async throws -> ReadingPlace? {
        try await writer.read { db in
            try ReadingPlace.fetchOne(db, key: viewID)
        }
    }

    /// A view's reading place, delivered again whenever it changes, whether
    /// this device's reader moved it or it arrived from another device.
    public func observeReadingPlace(viewID: String) -> AsyncValueObservation<ReadingPlace?> {
        ValueObservation
            .tracking { db in try ReadingPlace.fetchOne(db, key: viewID) }
            .removeDuplicates()
            .values(in: writer)
    }

    /// Marks an article read or unread. A change only applies when it
    /// supersedes the one stored: last writer wins, and a tie goes to
    /// "read", so changes from other devices settle the same way.
    public func setArticle(mergeKey: String, read: Bool, at now: Date = Date()) async throws {
        let change = ArticleReadState(mergeKey: mergeKey, isRead: read, updatedAt: now)
        try await writer.write { db in
            if let current = try ArticleReadState.fetchOne(db, key: mergeKey), !change.supersedes(current) {
                return
            }
            try change.upsert(db)
            try SyncLog.recordChange(db, .articleReadState, key: mergeKey, at: now)
        }
    }

    /// Bookmarks an article or removes its bookmark. As
    /// with read state, a change only applies when it supersedes the one
    /// stored: last writer wins, and a tie goes to the bookmark.
    public func setArticle(mergeKey: String, bookmarked: Bool, at now: Date = Date()) async throws {
        let change = ArticleBookmark(mergeKey: mergeKey, isBookmarked: bookmarked, updatedAt: now)
        try await writer.write { db in
            if let current = try ArticleBookmark.fetchOne(db, key: mergeKey), !change.supersedes(current) {
                return
            }
            try change.upsert(db)
            try SyncLog.recordChange(db, .articleBookmark, key: mergeKey, at: now)
        }
    }

    /// Flips Influx's own bookmark of an article or a rich feed's post
    /// (`TimelineRow.keepsOwnBookmark`), as it is stored now, in one write, so
    /// two quick taps never start from the same old state. Returns whether
    /// it is bookmarked now. The change is stamped no earlier than the one
    /// it replaces, so a tap always wins even if another device's clock
    /// ran ahead.
    @discardableResult
    public func toggleOwnBookmark(mergeKey: String, at now: Date = Date()) async throws -> Bool {
        try await writer.write { db in
            let current = try ArticleBookmark.fetchOne(db, key: mergeKey)
            let isBookmarked = !(current?.isBookmarked ?? false)
            let at = max(now, current.map { $0.updatedAt.addingTimeInterval(0.001) } ?? now)
            try ArticleBookmark(mergeKey: mergeKey, isBookmarked: isBookmarked, updatedAt: at).upsert(db)
            try SyncLog.recordChange(db, .articleBookmark, key: mergeKey, at: at)
            return isBookmarked
        }
    }
}
