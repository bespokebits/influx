import Foundation
import GRDB

// The store's side of iCloud sync. The store
// records every synced change as it is written, builds the records to send,
// and merges what arrives, so the merge rules live here and run in tests on
// Linux. The CloudKit adapter in the app only moves records, as opaque
// payloads, between this and `CKSyncEngine`.

/// The result of merging records from iCloud.
public struct SyncMergeResult: Sendable, Hashable {
    /// Local changes that won over what arrived, to send again.
    public var toSend: [PendingSyncChange] = []
    /// The kinds of record that changed here, e.g. `.source` when a feed
    /// was added on another device, so the app can refresh what shows them.
    public var changed: Set<SyncRecordType> = []
    /// How many records this build couldn't read, and kept to read after
    /// an update.
    public var unread = 0
}

extension InfluxStore {
    /// Every local change waiting to go to iCloud.
    public func pendingSyncChanges() async throws -> [PendingSyncChange] {
        try await writer.read { db in
            try SyncLog.pending(db)
        }
    }

    /// The local changes waiting to go to iCloud, delivered again after
    /// every write that changes them, so the sync engine hears of new ones.
    public func observePendingSyncChanges() -> AsyncValueObservation<[PendingSyncChange]> {
        ValueObservation
            .tracking { db in try SyncLog.pending(db) }
            .removeDuplicates()
            .values(in: writer)
    }

    /// The record to save for a pending change, as the store has it now;
    /// nil when there is nothing to save (it was sent already, it is a
    /// deletion CloudKit makes, or what it described has gone). A deletion
    /// of a last-writer-wins type is saved as a tombstone.
    public func syncRecordToSend(named name: String) async throws -> OutgoingSyncRecord? {
        try await writer.write { db in try SyncWork.record(named: name, db, timing: self.timing) }
    }

    /// Records saves the server confirmed. A change made after the saved
    /// version stays pending.
    public func didSaveSyncRecords(_ saved: [SavedSyncRecord]) async throws {
        try await writer.write { db in try SyncWork.didSave(saved, db) }
    }

    /// Records deletions the server confirmed, or found already done. A
    /// record saved again since stays pending.
    public func didDeleteSyncRecords(named names: [String]) async throws {
        try await writer.write { db in try SyncWork.didDelete(names, db) }
    }

    /// Forgets the server's fields for records the server no longer has
    /// (CloudKit's `unknownItem`), so they are sent again as new.
    public func forgetSyncSystemFields(named names: [String]) async throws {
        try await writer.write { db in try SyncWork.forgetSystemFields(names, db) }
    }

    /// Merges records that arrived from iCloud, and deletions, by each
    /// type's rule (`SyncRecordType`). Also takes the server's copy of a
    /// record whose save conflicted. Nothing merged here is sent back,
    /// except local changes that win, which the result lists.
    ///
    /// A record this build can't read is kept as it arrived, and so is one
    /// in `unknown`, whose type this build has no name for: a newer Influx
    /// on another device saved it, and this one reads it once it has
    /// updated (`readKeptSyncRecords`).
    public func mergeSyncRecords(_ records: [FetchedSyncRecord], unknown: [UnknownSyncRecord] = [], deletions: [String] = [],
                                 at now: Date = Date()) async throws -> SyncMergeResult {
        try await writer.write { db in try SyncWork.merge(records, unknown: unknown, deletions: deletions, db, at: now, previewsPremium: self.previewsPremium, timing: self.timing) }
    }

    /// Merges again the records an earlier build of Influx on this device
    /// kept because it couldn't read them. Called as sync starts, once a
    /// launch: only an update changes what a build can read. One still
    /// unreadable stays kept.
    public func readKeptSyncRecords(at now: Date = Date()) async throws -> SyncMergeResult {
        try await writer.write { db in try SyncWork.readKept(db, at: now) }
    }

    /// Starts sync over: forgets everything the store knew about iCloud,
    /// and the engine's state, as when the reader signs out of iCloud or
    /// into another account. With `uploadingEverything`, every synced
    /// thing stored here is queued to go up, so a new account gets this
    /// device's sources and read state.
    public func resetSync(uploadingEverything: Bool, at now: Date = Date()) async throws {
        try await writer.write { db in try SyncWork.reset(uploadingEverything: uploadingEverything, db, at: now) }
    }

    // The sync engine's own state, and the container it is for, are in
    // SyncEngineState.swift.

    // MARK: Settings

    /// A synced setting's value, as the app encoded it; nil when unset.
    public func setting(_ key: String) async throws -> Data? {
        try await writer.read { db in
            try SyncedSetting.fetchOne(db, key: key)?.value
        }
    }

    /// Sets or clears a synced setting. The latest change on any device wins.
    public func setSetting(_ key: String, to value: Data?, at now: Date = Date()) async throws {
        try await writer.write { db in
            guard try SyncedSetting.fetchOne(db, key: key)?.value != value else { return }
            try SyncedSetting(key: key, value: value).upsert(db)
            try SyncLog.recordChange(db, .setting, key: key, at: now)
        }
    }
}

// MARK: Records

/// What the store knows about one record's sync.
struct SyncRecordState: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    var recordName: String
    var type: SyncRecordType
    var key: String
    /// When the record last changed, here or on the device whose change was
    /// taken: the clock last-writer-wins compares. Never moves backwards.
    var modifiedAt: Date
    /// The server's fields, from the last save or fetch; nil until the
    /// server has confirmed the record.
    var systemFields: Data?
    /// Set while a local change waits to go up: a new number for every
    /// change, so a save confirmed for an older one doesn't clear it.
    var pending: Int64?
    /// Whether the record is deleted here: a pending deletion, or for the
    /// types that delete by tombstone (`deletesByTombstone`), also one
    /// already sent or taken from another device.
    var isDeleted: Bool

    /// Whether the pending change goes up as a CloudKit deletion, rather
    /// than a save.
    // Picture revisions are never reused. A real deletion frees the
    // bytes, and also removes the unread copy on older builds.
    var goesAsDeletion: Bool {
        isDeleted && (!type.deletesByTombstone || (type == .setting && FeedPicture.isRevision(key)))
    }

    static let databaseTableName = "syncRecord"

    /// The timeline shows when a position was placed, and doesn't watch
    /// this table for it (`TimelineRegion`).
    func willSave(_ db: Database) throws {
        guard type == .timelinePosition else { return }
        // A later insert or move wakes the timeline itself. For a row
        // already here, changes to tags or outbox state alone are invisible.
        let affectsRows = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM timelinePosition WHERE mergeKey = ?
                AND NOT EXISTS (
                    SELECT 1 FROM syncRecord
                    WHERE recordName = ? AND modifiedAt = ? AND isDeleted = ?
                )
            )
            """, arguments: [key, recordName, modifiedAt, isDeleted])
        if affectsRows == true { try TimelineRegion.notifyArrivals(db) }
    }
}

/// A record from iCloud that this build couldn't read, as it arrived: its
/// type isn't one this build knows, its payload is a later version
/// (`SyncRecordType.payloadVersion`), or its fields don't decode, as a
/// source of a kind added since doesn't. Kept until a build that can read
/// it merges it, the record changes in iCloud to one this build can read,
/// or it is deleted there.
struct UnreadSyncRecord: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    var recordName: String
    /// The CloudKit record type, which may not be a `SyncRecordType` here.
    var type: String
    var key: String
    var payload: Data
    var systemFields: Data
    /// Whether the record says it is from a later version of Influx: a
    /// type or a payload version this build doesn't have. Nothing is sent
    /// over such a record (`SyncLog.pending`): this build would save its
    /// own older form on top of it.
    var isNewer: Bool
    var receivedAt: Date

    static let databaseTableName = "unreadSyncRecord"
}

/// A position iCloud agreed for a merge group this store has no row for:
/// the row takes it when it arrives.
struct PendingTimelinePosition: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    var mergeKey: String
    var sortDate: Date
    var receivedAt: Date

    static let databaseTableName = "pendingTimelinePosition"
}

/// One synced setting, encoded by the app.
struct SyncedSetting: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    var key: String
    var value: Data?

    static let databaseTableName = "syncedSetting"
}

// MARK: Recording local changes

enum SyncLog {
    /// The name this install made for itself (`ReadingPlace.device`).
    static func device(_ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT name FROM syncDevice WHERE id = 1")
    }

    /// Queues a local change to `key` to go up on the next sync.
    static func recordChange(_ db: Database, _ type: SyncRecordType, key: String, isDeleted: Bool = false, at now: Date) throws {
        let name = SyncRecord.name(type: type, key: key)
        let existing = try SyncRecordState.fetchOne(db, key: name)
        // Never behind the change it replaces, even if this device's clock
        // is, so a newer change always wins last-writer-wins.
        let modifiedAt = existing.map { max(now, $0.modifiedAt.addingTimeInterval(0.001)) } ?? now
        try queue(db, type, key: key, isDeleted: isDeleted, changedAt: modifiedAt, systemFields: existing?.systemFields)
        // The same change goes to Influx Sync too, when it carries the type.
        try SyncServiceLog.queue(db, type, key: key, isDeleted: isDeleted)
    }

    /// Queues `key` to go up, as last changed at `changedAt`.
    private static func queue(_ db: Database, _ type: SyncRecordType, key: String, isDeleted: Bool = false, changedAt modifiedAt: Date,
                              systemFields: Data? = nil) throws {
        let name = SyncRecord.name(type: type, key: key)
        try SyncRecordState(
            recordName: name, type: type, key: key, modifiedAt: modifiedAt,
            systemFields: systemFields, pending: try nextVersion(db), isDeleted: isDeleted
        ).upsert(db)
    }

    /// The time given to a thing this store has no record of changing: it
    /// loses to any copy that says when it changed.
    static let unknownChangeTime = Date(timeIntervalSince1970: 0)

    /// Queues the deletion of a record iCloud may have; a key that was never
    /// recorded has nothing to delete.
    static func recordDeletion(_ db: Database, _ type: SyncRecordType, key: String, at now: Date) throws {
        guard try SyncRecordState.exists(db, key: SyncRecord.name(type: type, key: key)) else { return }
        try recordChange(db, type, key: key, isDeleted: true, at: now)
    }

    /// Queues this device's position for a merge group, unless iCloud
    /// already has one or one is queued: the first position stored wins.
    /// Returns whether the position was queued: false when iCloud already
    /// has, or is about to get, a position for the row.
    @discardableResult
    static func offerPosition(_ db: Database, mergeKey: String, at now: Date) throws -> Bool {
        guard try !SyncRecordState.exists(db, key: SyncRecord.name(type: .timelinePosition, key: mergeKey)) else { return false }
        try recordChange(db, .timelinePosition, key: mergeKey, at: now)
        return true
    }

    /// Queues the position a row took from a claim under another of its
    /// post's keys (`SyncMerge.settle`), as placed when that claim was.
    static func adoptPosition(_ db: Database, mergeKey: String, placedAt: Date) throws {
        let existing = try SyncRecordState.fetchOne(db, key: SyncRecord.name(type: .timelinePosition, key: mergeKey))
        try queue(db, .timelinePosition, key: mergeKey, changedAt: placedAt, systemFields: existing?.systemFields)
    }

    /// Queues every source, marker, reading place, article state, setting,
    /// saved view and filter, for a first sync, as changed at `now`.
    /// Positions aren't, as each is offered when a row is stored.
    static func enqueueEverything(_ db: Database, at now: Date) throws {
        try queueEverything(db) { _, _ in now }
        try offerPlacedPositions(db, at: now)
    }

    /// Queues everything again after sync started over, each thing as last
    /// changed when `before`, the records from before, says it was.
    /// Stamping them all as changed now would let this device's copy of
    /// something, however old, beat a newer one in iCloud, and bring back
    /// what another device deleted.
    ///
    /// A thing with no record from before goes as `unknownChangeTime`,
    /// except a position, which is offered as placed now: the earliest
    /// position wins, so an unknown one must be the weakest claim.
    static func enqueueEverything(_ db: Database, after before: [SyncRecordState], at now: Date) throws {
        let changed = Dictionary(before.map { ($0.recordName, $0.modifiedAt) }) { first, _ in first }
        try queueEverything(db) { type, key in
            changed[SyncRecord.name(type: type, key: key)] ?? unknownChangeTime
        }
        // A deletion that went as a tombstone goes again: iCloud may have
        // lost it, and another device's copy would bring the thing back.
        for state in before where state.isDeleted && !state.goesAsDeletion {
            guard try !SyncRecordState.exists(db, key: state.recordName) else { continue }
            try queue(db, state.type, key: state.key, isDeleted: true, changedAt: state.modifiedAt)
        }
        for key in try placedPositionKeys(db) {
            try queue(db, .timelinePosition, key: key, changedAt: changed[SyncRecord.name(type: .timelinePosition, key: key)] ?? now)
        }
    }

    private static func queueEverything(_ db: Database, changedAt: (SyncRecordType, String) -> Date) throws {
        func queueAll(_ type: SyncRecordType, _ sql: String) throws {
            for key in try String.fetchAll(db, sql: sql) {
                try queue(db, type, key: key, changedAt: changedAt(type, key))
            }
        }
        try queueAll(.source, "SELECT id FROM source")
        if try db.tableExists("feedPicture") {
            try queueAll(.setting, "SELECT revision FROM feedPicture")
        }
        try queueAll(.lastReadMarker, "SELECT viewID FROM lastReadMarker")
        // From v14; v8 runs this before the table exists.
        if try db.tableExists(ReadingPlace.databaseTableName) {
            try queueAll(.readingPlace, "SELECT viewID FROM readingPlace")
        }
        try queueAll(.articleReadState, "SELECT mergeKey FROM articleReadState")
        // From v15; earlier migrations run this before the table exists.
        if try db.tableExists(ArticleBookmark.databaseTableName) {
            try queueAll(.articleBookmark, "SELECT mergeKey FROM articleBookmark")
        }
        try queueAll(.setting, "SELECT key FROM syncedSetting")
        try queueAll(.savedView, "SELECT id FROM savedView")
        try queueAll(.contentFilter, "SELECT id FROM contentFilter")
    }

    /// Offers this device's position for every row that isn't simply at its
    /// publish date and has no position record yet, for a first sync.
    static func offerPlacedPositions(_ db: Database, at now: Date) throws {
        for key in try placedPositionKeys(db) {
            try offerPosition(db, mergeKey: key, at: now)
        }
    }

    /// The rows that aren't simply at their publish date, which is where
    /// every device would put them without being told. By the position
    /// held, so a row that arrived late and went below the reader's line
    /// (ADR 0041) counts. A row placed by Influx Sync doesn't: the server
    /// is the record of its position, and every device has it from there
    /// (ADR 0045).
    private static func placedPositionKeys(_ db: Database) throws -> [String] {
        // From v32; v8 and v10 run this before the column exists.
        let served = try db.columns(in: Item.databaseTableName).contains { $0.name == "servedAt" } ? "AND item.servedAt IS NULL" : ""
        return try String.fetchAll(db, sql: """
            SELECT timelinePosition.mergeKey FROM timelinePosition
            JOIN item ON item.id = timelinePosition.itemID
            WHERE timelinePosition.sortDate != item.publishedAt \(served)
            """)
    }

    /// A handoff sends reading places first, even with a backlog of feed
    /// changes. Within each group the oldest change goes first. A change to a record that
    /// iCloud has in a later version waits for this device to update, and
    /// isn't listed until then (`UnreadSyncRecord.isNewer`).
    static func pending(_ db: Database, limit: Int? = nil) throws -> [PendingSyncChange] {
        var request = SyncRecordState
            // A range lets SQLite seek past NULLs in the pending index.
            // Include every integer, even before version counters started.
            .filter(Column("pending") >= Int64.min)
            .filter(sql: "recordName NOT IN (SELECT recordName FROM unreadSyncRecord WHERE isNewer)")
            .order((Column("type") == SyncRecordType.readingPlace.rawValue).desc, Column("pending"))
        if let limit { request = request.limit(max(0, limit)) }
        return try request.fetchAll(db)
            .map { PendingSyncChange(name: $0.recordName, type: $0.type, isDeletion: $0.goesAsDeletion) }
    }

    /// A number for a new local change, never given out before, even for
    /// a change since sent: a save confirmed late for an old number must
    /// not clear a newer change that reused it. Kept in `syncVersion` from
    /// v11; the migrations before it count from the outbox.
    static func nextVersion(_ db: Database) throws -> Int64 {
        let fromOutbox = try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(pending), 0) + 1 FROM syncRecord") ?? 1
        guard try db.tableExists("syncVersion") else { return fromOutbox }
        let last = try Int64.fetchOne(db, sql: "SELECT last FROM syncVersion WHERE id = 1") ?? 0
        let next = max(fromOutbox, last + 1)
        try db.execute(sql: "INSERT INTO syncVersion (id, last) VALUES (1, ?) ON CONFLICT(id) DO UPDATE SET last = excluded.last", arguments: [next])
        return next
    }

    /// The payload for a record as the store has it now, or nil if what it
    /// describes has gone.
    static func payload(for state: SyncRecordState, _ db: Database, timing: PreviewPlaceTiming? = nil) throws -> Data? {
        switch state.type {
        case .source:
            return try Source.fetchOne(db, key: state.key).map {
                try SyncCoding.encode(SourcePayload(source: $0, modifiedAt: state.modifiedAt), for: state.type)
            }
        case .lastReadMarker:
            return try LastReadMarker.fetchOne(db, key: state.key).map {
                try SyncCoding.encode(LastReadMarkerPayload(viewID: $0.viewID, mergeKey: $0.mergeKey, sortDate: $0.sortDate, updatedAt: $0.updatedAt), for: state.type)
            }
        case .readingPlace:
            // The record's clock still goes with it, for versions from
            // before moves were counted, which take the latest.
            return try ReadingPlace.fetchOne(db, key: state.key).map {
                let payload = ReadingPlacePayload(viewID: $0.viewID, mergeKey: $0.mergeKey, sortDate: $0.sortDate,
                                                  updatedAt: state.modifiedAt, move: $0.move, device: $0.device)
                // Only the iCloud outbox supplies timing. The service
                // always seals the original, uninstrumented payload.
                if let correction = timing?.correction(for: $0, relativeTo: state.modifiedAt),
                   let data = try? SyncCoding.encode(PreviewPlaceTiming.TimedPlace(place: payload, correction: correction), for: state.type) {
                    return data
                }
                return try SyncCoding.encode(payload, for: state.type)
            }
        case .articleReadState:
            return try ArticleReadState.fetchOne(db, key: state.key).map {
                try SyncCoding.encode(ArticleReadStatePayload(mergeKey: $0.mergeKey, isRead: $0.isRead, updatedAt: $0.updatedAt), for: state.type)
            }
        case .articleBookmark:
            return try ArticleBookmark.fetchOne(db, key: state.key).map {
                try SyncCoding.encode(ArticleBookmarkPayload(mergeKey: $0.mergeKey, isBookmarked: $0.isBookmarked, updatedAt: $0.updatedAt), for: state.type)
            }
        case .timelinePosition:
            return try PositionClaim.current(state.key, state: state, db).map {
                try SyncCoding.encode(TimelinePositionPayload(mergeKey: state.key, sortDate: $0.sortDate, placedAt: $0.placedAt), for: state.type)
            }
        case .setting:
            if FeedPicture.isRevision(state.key) {
                return try FeedPicture.fetchOne(db, key: state.key)?.encoded()
            }
            return try SyncedSetting.fetchOne(db, key: state.key).map {
                try SyncCoding.encode(SettingPayload(key: $0.key, value: $0.value, modifiedAt: state.modifiedAt), for: state.type)
            }
        case .savedView:
            return try SavedView.fetchOne(db, key: state.key).map {
                try SyncCoding.encode(SavedViewPayload(view: $0, modifiedAt: state.modifiedAt), for: state.type)
            }
        case .contentFilter:
            return try ContentFilter.fetchOne(db, key: state.key).map {
                try SyncCoding.encode(ContentFilterPayload(filter: $0, modifiedAt: state.modifiedAt), for: state.type)
            }
        }
    }
}

// MARK: Positions

/// A position for a row, and when the device it came from first stored the
/// row: the earliest wins.
struct PositionClaim: Hashable {
    var sortDate: Date
    var placedAt: Date

    func isEarlier(than other: PositionClaim) -> Bool {
        (placedAt, sortDate) < (other.placedAt, other.sortDate)
    }

    /// This device's claim on a row: the position it holds, placed when
    /// its first copy was fetched, or at `state`'s time (the claim it
    /// adopted or offered) when that is earlier. Nil when the row isn't
    /// stored here.
    ///
    /// The position is always the one held, never one worked out again
    /// from the item's dates. A row that arrived late can sit below the
    /// reader's line, not at its own date (ADR 0041; at the bottom of the
    /// timeline under ADR 0022). Claiming the date sent iCloud a position
    /// this device never gave the row, and the next merge of that record
    /// moved the row up to it, hours above the reader (influx-dev #125).
    ///
    /// A row Influx Sync served and this device held below its screen
    /// (ADR 0045) is this device's alone, so it claims no time of its own:
    /// any position another device sends wins over it.
    static func current(_ mergeKey: String, state: SyncRecordState?, _ db: Database) throws -> PositionClaim? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT timelinePosition.sortDate AS held, item.fetchedAt AS fetchedAt, item.servedAt AS servedAt
            FROM timelinePosition LEFT JOIN item ON item.id = timelinePosition.itemID
            WHERE timelinePosition.mergeKey = ?
            """, arguments: [mergeKey]) else { return nil }
        let held: Date = row["held"]
        var placedAt = state?.modifiedAt ?? .distantFuture
        let servedAt: Date? = row["servedAt"]
        if let fetchedAt: Date = row["fetchedAt"], servedAt == nil || servedAt == held { placedAt = min(placedAt, fetchedAt) }
        return PositionClaim(sortDate: held, placedAt: placedAt)
    }
}

// MARK: Merging what arrives

enum SyncMerge {
    /// What merging one record decided.
    enum Outcome {
        /// The record as it arrived is now the state here; `modifiedAt` is
        /// its last-writer-wins clock.
        case tookRemote(modifiedAt: Date)
        /// A tombstone at least as late as any change here: the record is
        /// deleted here too.
        case tookRemoteDeletion(modifiedAt: Date)
        /// This device's state wins and goes up again.
        case keptLocal
        /// A position here was placed earlier than the one that arrived, so
        /// it wins and goes up again, stamped with when it was placed.
        case keptLocalPosition(PositionClaim)
        /// A position waiting for its row was placed earlier than the one
        /// that arrived, and stays; this device can't send it without the
        /// row, so only the server fields are kept.
        case keptWaiting
        /// The record couldn't be read, e.g. from a newer version of Influx;
        /// only its server fields are kept.
        case unreadable

        /// What the outcome means to a carrier other than iCloud.
        var carried: SyncServiceWork.Outcome {
            switch self {
            case .tookRemote(let modifiedAt): .tookRemote(modifiedAt: modifiedAt)
            case .tookRemoteDeletion, .keptWaiting, .unreadable: .unread
            case .keptLocal, .keptLocalPosition: .keptLocal
            }
        }
    }

    /// Merges one record that arrived through `carrier`. The rules are the
    /// same whichever carrier brought it; what differs is which carrier's
    /// server fields and outbox the outcome is written to (ADR 0053).
    static func merge(_ fetched: FetchedSyncRecord, from carrier: SyncCarrier = .iCloud, _ db: Database, at now: Date,
                      into result: inout SyncMergeResult, timing: PreviewPlaceTiming? = nil) throws {
        let record = fetched.record
        // A name that doesn't match its key isn't one this store made.
        guard record.name == SyncRecord.name(type: record.type, key: record.key) else { return }
        var state = try SyncRecordState.fetchOne(db, key: record.name)
        // Whether a change made here waits to go up through either carrier.
        let pendingHere = try state?.pending != nil || SyncServiceLog.isPending(db, name: record.name)
        if pendingHere, let removed = state, removed.isDeleted,
           try replaysRemovedPlace(record, removedAt: removed.modifiedAt, db) {
            // The queued delete needs no server tag. An older build may
            // have put this copy aside until it could read it.
            if carrier == .iCloud { try UnreadSyncRecord.deleteOne(db, key: record.name) }
            return
        }
        // What this device held before, for the outboxes and the journal.
        let before = try Position.held(record.type, key: record.key, db)

        // A later version of this type's payload isn't read, even where
        // its fields would decode: they may not mean what they did.
        let isPicture = record.type == .setting && FeedPicture.isRevision(record.key)
        let supported = isPicture ? FeedPicture.version : record.type.payloadVersion
        let isNewer = SyncCoding.version(of: record.payload) > supported
        var markerSetAside = false
        var resendStyle = false
        let outcome: Outcome
        if isNewer {
            outcome = .unreadable
        } else if isPicture {
            outcome = try FeedPicture.merge(record, db, at: now)
        } else if record.type.deletesByTombstone, let tombstone = SyncCoding.decode(SyncTombstone.self, from: record.payload) {
            outcome = try mergeTombstone(tombstone, record: record, local: state, db, at: now)
        } else {
            switch record.type {
            case .source:
                outcome = try mergeSource(record, local: state, db, resend: &resendStyle)
            case .lastReadMarker:
                outcome = try mergeMarker(record, db, setAside: &markerSetAside)
            case .readingPlace:
                outcome = try mergePlace(record, local: state, pendingHere: pendingHere, db)
            case .articleReadState:
                outcome = try mergeArticleReadState(record, db)
            case .articleBookmark:
                outcome = try mergeArticleBookmark(record, db)
            case .timelinePosition:
                outcome = try mergePosition(record, local: state, db, at: now)
            case .setting:
                outcome = try mergeSetting(record, local: state, db, resend: &resendStyle)
            case .savedView:
                outcome = try lastWriterWins(record, local: state, SavedViewPayload.self, key: \.view.id, modifiedAt: \.modifiedAt) {
                    try $0.view.upsert(db)
                    for marker in try PendingLastReadMarker.filter(Column("viewID") == $0.view.id).fetchAll(db) {
                        guard let key = try InfluxStore.rowKey(for: marker.mergeKey, db),
                              let date = try Date.fetchOne(db, sql: "SELECT sortDate FROM timelinePosition WHERE mergeKey = ?", arguments: [key]) else { continue }
                        try InfluxStore.placeWaitingMarker(marker, on: key, at: date, db, now: now)
                    }
                }
            case .contentFilter:
                outcome = try lastWriterWins(record, local: state, ContentFilterPayload.self, key: \.filter.id, modifiedAt: \.modifiedAt) {
                    try $0.filter.upsert(db)
                }
            }
        }

        var after = try Position.held(record.type, key: record.key, db)
        if let timing, case .place(let previous) = before, !isNewer {
            let taken: Bool
            if case .tookRemote = outcome { taken = true } else { taken = false }
            timing.observe(record, from: carrier, replacing: previous, taken: taken, db)
        }
        if pendingHere, before != after {
            // The other carrier may be sending the previous position.
            // Its receipt must keep the new one pending, including when
            // the same row won with a higher move count.
            if carrier == .iCloud, case .tookRemote = outcome {
                if var service = try SyncServiceRecordState.fetchOne(db, key: record.name),
                   service.pending != nil, !service.isDeleted {
                    service.pending = try SyncLog.nextVersion(db)
                    try service.update(db)
                }
            } else if state?.pending != nil, state?.isDeleted == false {
                state?.pending = try SyncLog.nextVersion(db)
            }
        }
        if carrier == .influxSync {
            try SyncServiceWork.record(outcome: outcome.carried, of: fetched, state: state, positionChanged: before != after,
                                       db, at: now, into: &result)
            try journal(record, from: carrier, before: before, after: after, outcome: outcome, db, at: now)
            return
        }

        var updated = state ?? SyncRecordState(
            recordName: record.name, type: record.type, key: record.key, modifiedAt: now,
            systemFields: nil, pending: nil, isDeleted: false
        )
        updated.systemFields = fetched.systemFields
        switch outcome {
        case .tookRemote(let modifiedAt):
            updated.modifiedAt = modifiedAt
            updated.pending = nil
            updated.isDeleted = false
            result.changed.insert(record.type)
        case .tookRemoteDeletion(let modifiedAt):
            updated.modifiedAt = modifiedAt
            updated.pending = isPicture ? try SyncLog.nextVersion(db) : nil
            updated.isDeleted = true
            result.changed.insert(record.type)
        case .keptLocal, .keptLocalPosition:
            if case .keptLocalPosition(let winner) = outcome {
                updated.modifiedAt = winner.placedAt
            }
            if updated.pending == nil {
                updated.pending = try SyncLog.nextVersion(db)
            }
            result.toSend.append(PendingSyncChange(name: record.name, type: record.type, isDeletion: updated.goesAsDeletion))
            // What stood here goes to Influx Sync again too: a merge can
            // change it (a place's move count), and the copy there may be
            // the one that lost.
            try SyncServiceLog.queue(db, record.type, key: record.key, isDeleted: updated.isDeleted)
        case .unreadable, .keptWaiting:
            break
        }
        if resendStyle {
            updated.pending = try SyncLog.nextVersion(db)
            result.toSend.append(PendingSyncChange(name: record.name, type: record.type, isDeletion: false))
        }
        if case .unreadable = outcome {
            // Nothing is known here of a record this build can't read but
            // what is kept, the server's fields with it. State made for it
            // now would say the thing last changed here, at this moment,
            // and win over the record when a build that reads it merges it.
            if state != nil {
                try updated.upsert(db)
            }
            try UnreadSyncRecord(
                recordName: record.name, type: record.type.rawValue, key: record.key, payload: record.payload,
                systemFields: fetched.systemFields, isNewer: isNewer, receivedAt: now
            ).upsert(db)
            result.unread += 1
        } else {
            try updated.upsert(db)
            // Whatever was kept under this name is behind what just merged.
            try UnreadSyncRecord.deleteOne(db, key: record.name)
        }
        // Premium checks earlier history after its page. Do the same for
        // iCloud after settling its outbox, so a restored marker can
        // renew any outstanding save without that change being overwritten.
        if markerSetAside, try SyncServiceLog.isOn(db) {
            try TimelineHistory.restorePending(view: record.key, db)
            after = try Position.held(record.type, key: record.key, db)
        }
        try journal(record, from: carrier, before: before, after: after, outcome: outcome, db, at: now)
    }

    /// The journal's line for a place or a marker that arrived.
    private static func journal(_ record: SyncRecord, from carrier: SyncCarrier, before: Position?, after: Position?, outcome: Outcome,
                                _ db: Database, at now: Date) throws {
        guard let before else { return }
        let decision: String
        switch outcome {
        case .tookRemote: decision = "took it"
        case .tookRemoteDeletion: decision = "deleted here too"
        case .keptLocal, .keptLocalPosition: decision = "kept ours, which goes up again"
        case .keptWaiting: decision = "kept the one waiting"
        case .unreadable: decision = "couldn't read it"
        }
        try SyncJournal.note(db, .merge, """
            \(before.name) of \(record.key) from \(carrier.name): \(decision); ours was \(before.text), \
            now \(after?.text ?? "none")
            """, at: now)
    }

    /// The reading place or marker a view holds, as the journal shows it;
    /// nil for the record types whose merges are only counted.
    enum Position: Equatable {
        case place(ReadingPlace?)
        case marker(LastReadMarker?)

        var name: String {
            switch self {
            case .place: "place"
            case .marker: "marker"
            }
        }

        var text: String {
            switch self {
            case .place(let place): SyncJournal.describe(place)
            case .marker(let marker): SyncJournal.describe(marker)
            }
        }

        static func held(_ type: SyncRecordType, key: String, _ db: Database) throws -> Position? {
            switch type {
            case .readingPlace:
                .place(try ReadingPlace.fetchOne(db, key: key))
            case .lastReadMarker:
                .marker(try LastReadMarker.fetchOne(db, key: key))
            default:
                nil
            }
        }
    }

    static func mergeDeletion(of name: String, _ db: Database, at now: Date, into result: inout SyncMergeResult) throws {
        try UnreadSyncRecord.deleteOne(db, key: name)
        guard var state = try SyncRecordState.fetchOne(db, key: name) else { return }
        if state.pending != nil, !state.isDeleted {
            // Changed here since: the change wins and goes up as a new record.
            state.systemFields = nil
            try state.upsert(db)
            result.toSend.append(PendingSyncChange(name: name, type: state.type, isDeletion: false))
            return
        }
        try removeLocal(state.type, key: state.key, db, at: now)
        if state.isDeleted {
            try SyncWork.didDelete([name], db)
        } else {
            try state.delete(db)
        }
        result.changed.insert(state.type)
    }

    /// A tombstone: the later of it and the change here wins. A change made
    /// here after the deletion, or a later deletion, goes up again over it,
    /// so iCloud keeps the latest time for an edit elsewhere to lose to.
    private static func mergeTombstone(_ tombstone: SyncTombstone, record: SyncRecord, local: SyncRecordState?, _ db: Database, at now: Date) throws -> Outcome {
        if let local, local.modifiedAt > tombstone.deletedAt {
            return .keptLocal
        }
        // Direct fetch and the sync engine can deliver the same removal.
        // Accept its server fields without clearing a second time.
        if record.type == .source, let local, local.isDeleted, local.modifiedAt == tombstone.deletedAt {
            return .tookRemoteDeletion(modifiedAt: tombstone.deletedAt)
        }
        try removeLocal(record.type, key: record.key, db, at: tombstone.deletedAt)
        return .tookRemoteDeletion(modifiedAt: tombstone.deletedAt)
    }

    /// Deletes what a record of `type` describes here, for a deletion from
    /// another device.
    private static func removeLocal(_ type: SyncRecordType, key: String, _ db: Database, at now: Date) throws {
        switch type {
        case .source:
            try FeedStyle.recordRemoval(key, db, at: now, preservingNewerEdits: true)
            try Source.deleteOne(db, key: key)
            try InfluxStore.deleteEmptyPositions(db, at: now)
        case .lastReadMarker:
            // Its saved view was deleted on another device.
            try LastReadMarker.deleteOne(db, key: key)
            try PendingLastReadMarker.filter(Column("viewID") == key).deleteAll(db)
        case .readingPlace:
            try ReadingPlace.deleteOne(db, key: key)
            try ReadingPlaceBase.deleteOne(db, key: key)
        case .articleReadState, .articleBookmark:
            break
        case .timelinePosition:
            // Aged out on another device. A row here keeps its place.
            try PendingTimelinePosition.deleteOne(db, key: key)
        case .setting:
            if FeedPicture.isRevision(key) {
                try FeedPicture.deleteOne(db, key: key)
            } else {
                try SyncedSetting.deleteOne(db, key: key)
            }
        case .savedView:
            // With its filters and marker, as deleting it here would.
            try InfluxStore.deleteView(id: key, db)
        case .contentFilter:
            try ContentFilter.deleteOne(db, key: key)
        }
    }

    /// Last writer wins, by the time each device changed the source.
    private static func mergeSource(_ record: SyncRecord, local: SyncRecordState?, _ db: Database, resend: inout Bool) throws -> Outcome {
        guard let payload = SyncCoding.decode(SourcePayload.self, from: record.payload), payload.source.id == record.key else {
            return .unreadable
        }
        let keep = local.map { $0.modifiedAt > payload.modifiedAt } ?? false
        if keep, local?.isDeleted == true { return .keptLocal }
        let current = try Source.fetchOne(db, key: record.key)
        var source = keep ? current ?? payload.source : payload.source
        let saved = try FeedStyle.stored(record.key, db)
        let incoming = payload.source.style
        source.style = incoming.map { $0.merging(saved ?? FeedStyle()) } ?? saved
        // An old build can reimport a subscription without touching the
        // opaque choices. Only a newer subscription supplies a new label.
        // A same-date rewrite can just be relaying publisher metadata.
        if !keep, source.kind == .rss, payload.hasFeedChoices != true, local?.modifiedAt != payload.modifiedAt {
            source.style = try FeedStyle.legacy(payload.source.title, db, at: payload.modifiedAt, preserving: source.style)
        }
        // A style-only save can carry yesterday's address or name. Within
        // the same subscription merge each publisher field independently.
        if let current, source.kind == .rss, local?.modifiedAt == payload.modifiedAt {
            if let moved = current.publisherURLAt, (moved, current.url ?? "") > (source.publisherURLAt ?? 0, source.url ?? "") {
                source.url = current.url
                source.publisherURLAt = moved
            }
            if let renamed = current.publisherTitleAt, (renamed, current.title) > (source.publisherTitleAt ?? 0, source.title) {
                source.title = current.title
                source.publisherTitleAt = renamed
            }
        }
        if source != current { try source.upsert(db) }
        if let style = source.style, style != saved {
            try style.store(record.key, db, queueAt: payload.modifiedAt)
        }
        // Also repair a legacy rewrite. Keep the publisher's modification
        // date so an appearance edit cannot win over a newer listing.
        resend = !keep && source != payload.source
        return keep ? .keptLocal : .tookRemote(modifiedAt: payload.modifiedAt)
    }

    /// A concurrent move can tie after a clock correction and arrive
    /// before its restored view. This install's own moves necessarily
    /// predate its pending deletion, even if the clock has since changed.
    private static func replaysRemovedPlace(_ record: SyncRecord, removedAt: Date, _ db: Database) throws -> Bool {
        guard SyncServiceLog.carried.contains(record.type),
              SyncCoding.version(of: record.payload) <= record.type.payloadVersion else { return false }
        let viewName = SyncRecord.name(type: .savedView, key: record.key)
        guard let view = try SyncRecordState.fetchOne(db, key: viewName), view.isDeleted else { return false }
        if record.type == .readingPlace {
            guard let place = SyncCoding.decode(ReadingPlacePayload.self, from: record.payload),
                  (0...ReadingPlace.largestMove).contains(place.move ?? 0) else { return false }
            guard place.viewID == record.key else { return false }
            if let device = place.device, device == (try SyncLog.device(db)) { return true }
            return place.updatedAt < removedAt
        }
        guard let marker = SyncCoding.decode(LastReadMarkerPayload.self, from: record.payload) else { return false }
        return marker.viewID == record.key && marker.updatedAt < removedAt
    }

    /// The furthest marker wins, by this device's order of rows. Two
    /// devices whose positions aren't agreed yet can order the same rows
    /// differently, and then each can think its own marker is ahead. That
    /// is settled by the dates the senders used: whichever marker is ahead
    /// in the sender's order is the one both keep, so exactly one device
    /// resends and the other takes the arriving marker as the shared one.
    /// The marker here never goes back for it, as that would make the rows
    /// between unread again: the arriving one is set aside, and placed when
    /// its row's position is agreed (`moveRow`).
    private static func mergeMarker(_ record: SyncRecord, _ db: Database, setAside markerSetAside: inout Bool) throws -> Outcome {
        guard let payload = SyncCoding.decode(LastReadMarkerPayload.self, from: record.payload), payload.viewID == record.key else {
            return .unreadable
        }
        let remoteModified = payload.updatedAt
        let asSent = LastReadMarker(viewID: payload.viewID, sortDate: payload.sortDate, mergeKey: payload.mergeKey, updatedAt: payload.updatedAt)
        func setAside() throws -> Outcome {
            if let local = try LastReadMarker.fetchOne(db, key: payload.viewID), local.mergeKey != payload.mergeKey, local.isAhead(of: asSent) {
                return .keptLocal
            }
            try PendingLastReadMarker(viewID: payload.viewID, mergeKey: payload.mergeKey, updatedAt: payload.updatedAt, sortDate: payload.sortDate).upsert(db)
            markerSetAside = true
            return .tookRemote(modifiedAt: remoteModified)
        }
        // The row it names, which this device can hold under another key.
        guard let rowKey = try InfluxStore.rowKey(for: payload.mergeKey, db),
              let localDate = try Date.fetchOne(db, sql: "SELECT sortDate FROM timelinePosition WHERE mergeKey = ?", arguments: [rowKey]) else {
            // Its row isn't here yet, and may never be (aged out, or never
            // fetched), so compare by the sender's date for it: a marker
            // here that is further along goes up, as the sending device
            // compares them the same way. Otherwise `insert` places the
            // arriving one when its row arrives.
            return try setAside()
        }
        let arriving = LastReadMarker(viewID: payload.viewID, sortDate: localDate, mergeKey: rowKey, updatedAt: payload.updatedAt)
        if try InfluxStore.advance(db, to: arriving, sentAt: payload.sortDate) == .there {
            return .tookRemote(modifiedAt: remoteModified)
        }
        if try LastReadMarker.fetchOne(db, key: payload.viewID)?.mergeKey == rowKey,
           try InfluxStore.hasMarkerView(payload.viewID, db) {
            return .tookRemote(modifiedAt: remoteModified)
        }
        // Behind in this device's order, or beyond rows that are unread
        // here, so the orders differ: compare them again in the sender's
        // order, where only one of the two can be ahead.
        return try setAside()
    }

    /// The later change wins, and at the same instant "read" wins.
    private static func mergeArticleReadState(_ record: SyncRecord, _ db: Database) throws -> Outcome {
        guard let payload = SyncCoding.decode(ArticleReadStatePayload.self, from: record.payload), payload.mergeKey == record.key else {
            return .unreadable
        }
        let arriving = ArticleReadState(mergeKey: payload.mergeKey, isRead: payload.isRead, updatedAt: payload.updatedAt)
        if let current = try ArticleReadState.fetchOne(db, key: payload.mergeKey), current.supersedes(arriving) {
            return .keptLocal
        }
        try arriving.upsert(db)
        return .tookRemote(modifiedAt: payload.updatedAt)
    }

    /// The later change wins, and at the same instant the bookmark wins.
    private static func mergeArticleBookmark(_ record: SyncRecord, _ db: Database) throws -> Outcome {
        guard let payload = SyncCoding.decode(ArticleBookmarkPayload.self, from: record.payload), payload.mergeKey == record.key else {
            return .unreadable
        }
        let arriving = ArticleBookmark(mergeKey: payload.mergeKey, isBookmarked: payload.isBookmarked, updatedAt: payload.updatedAt)
        if let current = try ArticleBookmark.fetchOne(db, key: payload.mergeKey), current.supersedes(arriving) {
            return .keptLocal
        }
        try arriving.upsert(db)
        return .tookRemote(modifiedAt: payload.updatedAt)
    }

    /// The position placed earliest wins: this device's own (when it first
    /// stored the row), the one it holds, or the one that arrived. The row
    /// moves to it (`moveRow`). Earliest rather than first
    /// uploaded, so a device that stored the row hours before it could
    /// reach iCloud still wins over one that fetched it later.
    static func mergePosition(_ record: SyncRecord, local: SyncRecordState?, _ db: Database, at now: Date) throws -> Outcome {
        guard let payload = SyncCoding.decode(TimelinePositionPayload.self, from: record.payload), payload.mergeKey == record.key else {
            return .unreadable
        }
        let remote = PositionClaim(sortDate: payload.sortDate, placedAt: payload.placedAt ?? .distantFuture)
        guard let held = try Date.fetchOne(db, sql: "SELECT sortDate FROM timelinePosition WHERE mergeKey = ?", arguments: [payload.mergeKey]) else {
            // The row can be here under another key. It takes the position
            // when that was placed earlier than its own. This record is
            // the other device's either way: nothing goes up under its key.
            if let rowKey = try InfluxStore.rowKey(for: payload.mergeKey, db) {
                try settle(remote, on: rowKey, db, at: now)
                return .tookRemote(modifiedAt: payload.placedAt ?? now)
            }
            // No row here yet. A position already waiting for it, taken
            // from an earlier-placed claim (the state's time), stays: the
            // direct fetch and the engine can deliver versions out of order.
            if let waiting = try PendingTimelinePosition.fetchOne(db, key: payload.mergeKey), let local,
               PositionClaim(sortDate: waiting.sortDate, placedAt: local.modifiedAt).isEarlier(than: remote) {
                return .keptWaiting
            }
            try PendingTimelinePosition(mergeKey: payload.mergeKey, sortDate: payload.sortDate, receivedAt: now).upsert(db)
            return .tookRemote(modifiedAt: payload.placedAt ?? now)
        }
        let here = try PositionClaim.current(payload.mergeKey, state: local, db)
        let winner = here.map { remote.isEarlier(than: $0) || remote == $0 ? remote : $0 } ?? remote
        if winner.sortDate != held {
            try moveRow(payload.mergeKey, from: held, to: winner.sortDate, db, at: now)
        }
        return winner == remote ? .tookRemote(modifiedAt: payload.placedAt ?? now) : .keptLocalPosition(winner)
    }

    /// Weighs `claim`, which another device made on the row `mergeKey` under
    /// another of its post's keys, by the rule for a claim under its own:
    /// the earliest wins. When it does, the row moves to it, and it goes up as this row's claim too, so a device that
    /// knows the post only by this key has it.
    private static func settle(_ claim: PositionClaim, on mergeKey: String, _ db: Database, at now: Date) throws {
        guard let held = try Date.fetchOne(db, sql: "SELECT sortDate FROM timelinePosition WHERE mergeKey = ?", arguments: [mergeKey]) else { return }
        let state = try SyncRecordState.fetchOne(db, key: SyncRecord.name(type: .timelinePosition, key: mergeKey))
        if let here = try PositionClaim.current(mergeKey, state: state, db), !claim.isEarlier(than: here) { return }
        if claim.sortDate != held {
            try moveRow(mergeKey, from: held, to: claim.sortDate, db, at: now)
        }
        try SyncLog.adoptPosition(db, mergeKey: mergeKey, placedAt: claim.placedAt)
        try TimelineHistory.record([.init(key: mergeKey, position: claim.sortDate, first: claim.placedAt, passed: [])], db)
    }

    /// Moves the row `mergeKey` from `held` to `date`, its agreed position,
    /// and settles the last-read markers that name it.
    ///
    /// A marker on a row that moves past others stays where the reader was:
    /// it goes to the row before the place left (or keeps `held` when no row
    /// precedes it), so going back never marks read rows unread again and
    /// going forward never skips unread rows. With no row before it the
    /// marker still names the moved row, so it is `advance(_:to:sentAt:)`
    /// that keeps it from going over them on a device it reaches. A marker
    /// from another device that was set aside because the row sat elsewhere
    /// there counts now, if the row is past what has been read here.
    private static func moveRow(_ mergeKey: String, from held: Date, to date: Date, _ db: Database, at now: Date) throws {
        try db.execute(sql: "UPDATE timelinePosition SET sortDate = ? WHERE mergeKey = ?", arguments: [date, mergeKey])
        for var marker in try LastReadMarker.filter(Column("mergeKey") == mergeKey).fetchAll(db) {
            // A marker left behind at an earlier place stays there if the row
            // moves again.
            guard marker.sortDate >= held, let rows = try InfluxStore.MarkerRows(inView: marker.viewID, db) else { continue }
            var previous = marker
            previous.sortDate = held
            marker.sortDate = date
            if try date < held || rows.row(before: marker, after: previous, db) != nil {
                guard let before = try rows.row(before: previous, db) else { continue }
                marker.sortDate = before.sortDate
                marker.mergeKey = before.mergeKey
            }
            try marker.upsert(db)
            if marker.mergeKey != mergeKey {
                try SyncLog.recordChange(db, .lastReadMarker, key: marker.viewID, at: now)
                try SyncJournal.note(db, .merge, """
                    marker of \(marker.viewID) stays, now on \(SyncJournal.describe(marker)): \
                    its row \(mergeKey) moved to \(SyncJournal.stamp(date))
                    """, at: now)
            }
        }
        for waiting in try PendingLastReadMarker.fetchAll(db, sql: """
            SELECT * FROM pendingLastReadMarker WHERE mergeKey = ?1
            OR mergeKey IN (SELECT postKey FROM item WHERE mergeKey = ?1 AND postKey IS NOT NULL AND kind = '\(Item.Kind.post.rawValue)')
            """, arguments: [mergeKey]) {
            let marker = LastReadMarker(viewID: waiting.viewID, sortDate: date, mergeKey: mergeKey, updatedAt: waiting.updatedAt)
            if try InfluxStore.advance(db, to: marker, sentAt: waiting.sortDate) == .there {
                try waiting.delete(db)
                try SyncJournal.note(db, .merge, "marker of \(marker.viewID) that waited is now on \(SyncJournal.describe(marker))", at: now)
            }
        }
        try RowEvents.record(RowEvent(mergeKey: mergeKey, at: now, kind: .moved, sortDate: date, previous: held), db)
    }

    /// Gives the row `mergeKey` the position that waits here under `key`,
    /// the own key of a copy that joins it, when that was placed earlier
    /// than the row's.
    static func takeWaitingPosition(under key: String, for mergeKey: String, _ db: Database, at now: Date) throws {
        guard let waiting = try PendingTimelinePosition.fetchOne(db, key: key),
              try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM timelinePosition WHERE mergeKey = ?)", arguments: [mergeKey]) == true else { return }
        let state = try SyncRecordState.fetchOne(db, key: SyncRecord.name(type: .timelinePosition, key: key))
        try settle(PositionClaim(sortDate: waiting.sortDate, placedAt: state?.modifiedAt ?? .distantFuture), on: mergeKey, db, at: now)
        try waiting.delete(db)
    }

    /// The reading place (ADR 0028). No clock is compared.
    ///
    /// With nothing waiting to go up here, the place that arrives was made
    /// knowing this one, or settled by this rule elsewhere: the one with
    /// more moves behind it stands, and of two with the same number, the
    /// one further along, so every device ends on the same place.
    ///
    /// A move made here that hasn't gone up yet is different: the place
    /// here waits to go up, through iCloud or Influx Sync (ADR 0053), and
    /// is not the last one this device shared through either. A place that
    /// arrives then, by either carrier, and is news (not this device's
    /// own coming back, and later than that last shared place), was made
    /// without knowing of the move here, as the move here was made without
    /// knowing of it. The one further along stands: reading on is never
    /// undone by a device that hadn't seen it. If that is the place here,
    /// it becomes the move after the one that arrived, and goes up again.
    /// If it isn't, the move made here stays on this device.
    private static func mergePlace(_ record: SyncRecord, local: SyncRecordState?, pendingHere: Bool, _ db: Database) throws -> Outcome {
        // A move count no reader could have made is not taken: it would
        // stand over every place made after it.
        guard let payload = SyncCoding.decode(ReadingPlacePayload.self, from: record.payload), payload.viewID == record.key,
              (0...ReadingPlace.largestMove).contains(payload.move ?? 0) else {
            return .unreadable
        }
        let theirs = ReadingPlace(viewID: payload.viewID, mergeKey: payload.mergeKey, sortDate: payload.sortDate,
                                  updatedAt: payload.updatedAt, move: payload.move ?? 0, device: payload.device)
        func take() throws -> Outcome {
            try theirs.upsert(db)
            try ReadingPlaceBase(theirs).upsert(db)
            return .tookRemote(modifiedAt: theirs.updatedAt)
        }
        guard var ours = try ReadingPlace.fetchOne(db, key: theirs.viewID), ours.identity != theirs.identity else {
            return try take()
        }
        // Same move and post, different positions. Keep the later
        // position without inventing a new move, even during a save.
        if ours.move == theirs.move, ours.mergeKey == theirs.mergeKey {
            return theirs.sortDate > ours.sortDate ? try take() : .keptLocal
        }
        let base = try ReadingPlaceBase.fetchOne(db, key: theirs.viewID)?.place
        // The place here can also wait to go up without anyone having
        // moved: it stood over an older one that arrived, and is being
        // sent again. It is still the place iCloud had, so that is not a
        // move, and the ordinary rule below applies.
        let movedHere = pendingHere && !(local?.isDeleted ?? false) && base?.identity != ours.identity
        if movedHere {
            let isOurs = try theirs.device != nil && theirs.device == SyncLog.device(db)
            guard !isOurs, base.map({ theirs.supersedes($0) }) ?? true else { return .keptLocal }
            guard try furtherAlong(ours, than: theirs, db) else { return try take() }
            if ours.move <= theirs.move {
                ours.move = ReadingPlace.move(after: theirs.move)
                try ours.upsert(db)
            }
            return .keptLocal
        }
        guard theirs.supersedes(ours) else { return .keptLocal }
        return try take()
    }

    /// Whether `place` is further along the timeline than `other`. A place
    /// carries its row's date as the device that set it had it; where this
    /// device has the row, its own date for it is the one the rows here
    /// are ordered by.
    static func furtherAlong(_ place: ReadingPlace, than other: ReadingPlace, _ db: Database) throws -> Bool {
        func here(_ place: ReadingPlace) throws -> ReadingPlace {
            var place = place
            if let date = try Date.fetchOne(db, sql: "SELECT sortDate FROM timelinePosition WHERE mergeKey = ?", arguments: [place.mergeKey]) {
                // The reader stays where a row used to be if sync moves it back.
                place.sortDate = max(place.sortDate, date)
            }
            return place
        }
        return try here(place).isFurtherAlong(than: here(other))
    }

    /// Last writer wins, by the time each device made its change; a record
    /// that can't be read, or whose key doesn't match, changes nothing.
    private static func lastWriterWins<Payload: Decodable>(
        _ record: SyncRecord, local: SyncRecordState?, _ type: Payload.Type,
        key: KeyPath<Payload, String>, modifiedAt: KeyPath<Payload, Date>,
        store: (Payload) throws -> Void
    ) throws -> Outcome {
        guard let payload = SyncCoding.decode(type, from: record.payload), payload[keyPath: key] == record.key else {
            return .unreadable
        }
        if let local, local.modifiedAt > payload[keyPath: modifiedAt] {
            return .keptLocal
        }
        try store(payload)
        return .tookRemote(modifiedAt: payload[keyPath: modifiedAt])
    }

    /// Last writer wins, as for sources.
    private static func mergeSetting(_ record: SyncRecord, local: SyncRecordState?, _ db: Database, resend: inout Bool) throws -> Outcome {
        guard let payload = SyncCoding.decode(SettingPayload.self, from: record.payload), payload.key == record.key else {
            return .unreadable
        }
        if payload.key.hasPrefix(FeedStyle.prefix) {
            let id = String(payload.key.dropFirst(FeedStyle.prefix.count))
            guard let value = payload.value, let incoming = try? JSONDecoder().decode(FeedStyle.self, from: value) else {
                return .unreadable
            }
            let saved = try FeedStyle.stored(id, db)
            let style = incoming.merging(saved ?? FeedStyle())
            if style != saved { try style.store(id, db, queueAt: nil) }
            if var source = try Source.fetchOne(db, key: id), source.style != style {
                source.style = style
                try source.update(db)
                try FeedStyle.queueSource(id, db, at: payload.modifiedAt)
            }
            resend = style != incoming
            return .tookRemote(modifiedAt: max(payload.modifiedAt, local?.modifiedAt ?? payload.modifiedAt))
        }
        // A tie between offline devices must resolve the same way in
        // either order. Prefer Off for equally recent explicit choices.
        if let local, local.modifiedAt > payload.modifiedAt {
            return .keptLocal
        }
        if record.key == InfluxStore.previewPremiumKey, local?.modifiedAt == payload.modifiedAt,
           payload.value == Data("on".utf8),
           try SyncedSetting.fetchOne(db, key: record.key)?.value == Data("off".utf8) {
            return .keptLocal
        }
        try SyncedSetting(key: payload.key, value: payload.value).upsert(db)
        return .tookRemote(modifiedAt: payload.modifiedAt)
    }
}

/// The store's sync work, shared by the async calls and the blocking ones
/// (`InfluxStore.BlockingSync`).
enum SyncWork {
    static func record(named name: String, _ db: Database, timing: PreviewPlaceTiming? = nil) throws -> OutgoingSyncRecord? {
        guard let state = try SyncRecordState.fetchOne(db, key: name), let version = state.pending else {
            return nil
        }
        // iCloud has a later version of this record than this build
        // reads: the change here waits for an update.
        guard try UnreadSyncRecord.filter(key: name).filter(Column("isNewer") == true).isEmpty(db) else {
            return nil
        }
        if state.isDeleted {
            guard !state.goesAsDeletion else { return nil }
            return OutgoingSyncRecord(
                record: SyncRecord(type: state.type, key: state.key, payload: try SyncCoding.encode(SyncTombstone(deletedAt: state.modifiedAt), for: state.type)),
                systemFields: state.systemFields, version: version
            )
        }
        guard let payload = try SyncLog.payload(for: state, db, timing: timing) else {
            // Gone without a deletion, e.g. a position whose row was
            // removed before it was sent: nothing to send.
            if state.systemFields == nil {
                try state.delete(db)
            } else {
                try db.execute(sql: "UPDATE syncRecord SET pending = NULL WHERE recordName = ?", arguments: [name])
            }
            return nil
        }
        return OutgoingSyncRecord(
            record: SyncRecord(type: state.type, key: state.key, payload: payload),
            systemFields: state.systemFields, version: version
        )
    }
    static func didSave(_ saved: [SavedSyncRecord], _ db: Database) throws {
        for record in saved {
            try db.execute(sql: """
                UPDATE syncRecord SET systemFields = ?, pending = CASE WHEN pending = ? THEN NULL ELSE pending END
                WHERE recordName = ?
                """, arguments: [record.systemFields, record.version, record.name])
        }
        guard !saved.isEmpty else { return }
        // iCloud now has what this device sent under these names. A copy
        // kept of what it had before is of a record that is gone, and
        // reading it later would undo the change.
        _ = try UnreadSyncRecord.filter(keys: saved.map(\.name)).deleteAll(db)
        let states = try SyncRecordState.filter(keys: saved.map(\.name)).fetchAll(db)
        var line = "iCloud took \(tally(states.map(\.type)))"
        // Which places went. Only the place held now is stored: when a
        // newer move still waits, the one iCloud took was an earlier one,
        // and the line must not say the place held now reached iCloud.
        for state in states where state.type == .readingPlace {
            let held = try ReadingPlace.fetchOne(db, key: state.key)
            // With nothing newer waiting, the place here is the one iCloud
            // now has too.
            if state.pending == nil, let held {
                try ReadingPlaceBase(held).upsert(db)
            }
            let place = SyncJournal.describe(held)
            line += state.pending == nil
                ? "; place of \(state.key) \(place)"
                : "; an earlier place of \(state.key), the place here is now \(place) and still to go"
        }
        try SyncJournal.note(db, .sync, line)
    }

    /// "3 records: LastReadMarker 1, ReadingPlace 2".
    static func tally(_ types: [SyncRecordType]) -> String {
        let counts = Dictionary(grouping: types, by: \.rawValue).mapValues(\.count)
        let each = counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        return "\(types.count) record\(types.count == 1 ? "" : "s")\(each.isEmpty ? "" : ": \(each)")"
    }

    static func didDelete(_ names: [String], _ db: Database) throws {
        guard !names.isEmpty else { return }
        let removed = SyncRecordState.filter(keys: names).filter(Column("isDeleted") == true)
        // Keep the individual deletion clock until both carriers finish.
        // After a clock correction it can be ahead of the view tombstone.
        if try SyncServiceLog.isOn(db) {
            let waiting = "SELECT recordName FROM syncServiceRecord WHERE isDeleted AND pending IS NOT NULL"
            try removed.filter(sql: "recordName IN (\(waiting))")
                .updateAll(db, Column("pending").set(to: nil), Column("systemFields").set(to: nil))
            try removed.filter(sql: "recordName NOT IN (\(waiting))").deleteAll(db)
        } else {
            try removed.deleteAll(db)
        }
        // A copy kept of a record iCloud no longer has would bring it back.
        _ = try UnreadSyncRecord.filter(keys: names).deleteAll(db)
    }

    static func forgetSystemFields(_ names: [String], _ db: Database) throws {
        _ = try SyncRecordState.filter(keys: names).updateAll(db, Column("systemFields").set(to: nil))
        _ = try UnreadSyncRecord.filter(keys: names).deleteAll(db)
    }

    static func merge(_ records: [FetchedSyncRecord], unknown: [UnknownSyncRecord] = [], deletions: [String], _ db: Database,
                      at now: Date, previewsPremium: Bool, timing: PreviewPlaceTiming? = nil) throws -> SyncMergeResult {
        var result = SyncMergeResult()
        for fetched in records {
            if !previewsPremium, fetched.record.type == .setting, fetched.record.key == InfluxStore.previewPremiumKey { continue }
            try SyncMerge.merge(fetched, db, at: now, into: &result, timing: timing)
        }
        for record in unknown {
            try UnreadSyncRecord(
                recordName: record.name, type: record.type, key: record.key, payload: record.payload,
                systemFields: record.systemFields, isNewer: true, receivedAt: now
            ).upsert(db)
            result.unread += 1
        }
        for name in deletions {
            try SyncMerge.mergeDeletion(of: name, db, at: now, into: &result)
        }
        if !records.isEmpty || !deletions.isEmpty || !unknown.isEmpty {
            var kept = ""
            if result.unread > 0 {
                let which = try unreadTally(db, in: records.map(\.record.name) + unknown.map(\.name))
                kept = """
                    ; \(result.unread) couldn't be read by this version of Influx (\(which)) and \
                    \(result.unread == 1 ? "is" : "are") kept to read after an update
                    """
            }
            try SyncJournal.note(db, .merge, """
                merged \(tally(records.map(\.record.type))) and \(deletions.count) deletion\(deletions.count == 1 ? "" : "s") \
                from iCloud; \(result.toSend.count) of ours won and go up again\(kept)
                """, at: now)
        }
        return result
    }

    /// "Source 1, Widget (from a newer version) 2": the kept records among
    /// `names`, by type, for the journal.
    private static func unreadTally(_ db: Database, in names: [String]) throws -> String {
        let kept = try UnreadSyncRecord.filter(keys: names).fetchAll(db)
        let counts = Dictionary(grouping: kept) { "\($0.type)\($0.isNewer ? " (from a newer version)" : "")" }.mapValues(\.count)
        return counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    }

    /// Merges the kept records again (`InfluxStore.readKeptSyncRecords`).
    /// One this build reads now merges by its type's rule, against
    /// whatever changed here while it was kept, and is no longer kept.
    static func readKept(_ db: Database, at now: Date) throws -> SyncMergeResult {
        var result = SyncMergeResult()
        let kept = try UnreadSyncRecord.order(Column("receivedAt"), Column("recordName")).fetchAll(db)
        for unread in kept {
            // Still a type this build has no name for.
            guard let type = SyncRecordType(rawValue: unread.type) else { continue }
            let record = SyncRecord(type: type, key: unread.key, payload: unread.payload)
            guard record.name == unread.recordName else { continue }
            try SyncMerge.merge(FetchedSyncRecord(record: record, systemFields: unread.systemFields), db, at: now, into: &result)
        }
        let read = kept.count - (try UnreadSyncRecord.fetchCount(db))
        if read > 0 {
            try SyncJournal.note(db, .merge, """
                read \(read) of \(kept.count) record\(kept.count == 1 ? "" : "s") an earlier version of Influx kept; \
                \(result.toSend.count) of ours won and go up
                """, at: now)
        }
        return result
    }

    /// Forgets what the store knew of iCloud: the server's fields for
    /// every record, what waited for a row, what was kept unread, and the
    /// engine's state, so the next fetch brings everything again.
    ///
    /// With `uploadingEverything`, what the store knew of its own data
    /// stays: when each thing last changed, which deletions it sent, and
    /// the reading place it and iCloud both had. Everything goes up
    /// again with those, and merges with what comes down by the usual
    /// rules (`SyncLog.enqueueEverything(_:after:at:)`).
    static func reset(uploadingEverything: Bool, _ db: Database, at now: Date) throws {
        let before = try SyncRecordState.fetchAll(db)
        try SyncRecordState.deleteAll(db)
        try TimelineRegion.notifyArrivals(db)
        // What was kept comes again with everything else.
        try UnreadSyncRecord.deleteAll(db)
        try PendingTimelinePosition.deleteAll(db)
        try db.execute(sql: "DELETE FROM syncEngineState")
        if uploadingEverything {
            try SyncLog.enqueueEverything(db, after: before, at: now)
        } else {
            try ReadingPlaceBase.deleteAll(db)
        }
        try SyncJournal.note(db, .sync, """
            sync started over\(uploadingEverything ? ", everything here queued to go up, each with when it last changed" : "")
            """, at: now)
    }
}

extension InfluxStore {
    /// The sync calls the CloudKit framework needs answered on its own
    /// thread, which waits for them. They wait only on the store's queue.
    /// The async calls can't be waited on that way: the framework calls
    /// from Swift concurrency's thread pool, and a pool thread that blocks
    /// until a task finishes deadlocks once every pool thread does it,
    /// since none is left to run the tasks. Never call
    /// these on the main thread.
    public var blocking: BlockingSync { BlockingSync(previewsPremium: previewsPremium, writer: writer, timing: timing) }

    public struct BlockingSync: Sendable {
        let previewsPremium: Bool
        let writer: any DatabaseWriter
        let timing: PreviewPlaceTiming?

        /// Up to `limit` pending changes, each with the record to save, or
        /// nil for a deletion or a change with nothing to send, read in one
        /// transaction.
        public func pendingBatch(limit: Int) throws -> [(change: PendingSyncChange, record: OutgoingSyncRecord?)] {
            try writer.write { db in
                // Keep reading places first and leave room for CloudKit
                // encryption and framing under its 2 MB request guideline.
                // Stop encoding as soon as this batch fills. The next
                // acknowledgement makes the remaining records eligible.
                var remaining = 1_000_000
                var batch: [(PendingSyncChange, OutgoingSyncRecord?)] = []
                for change in try SyncLog.pending(db, limit: limit) {
                    let outgoing = change.isDeletion ? nil : try SyncWork.record(named: change.name, db, timing: timing)
                    let record = outgoing?.record
                    let size = (record?.payload.count ?? 0) + (record?.key.utf8.count ?? 0) + 512
                    if !batch.isEmpty, size > remaining { break }
                    batch.append((change, outgoing))
                    remaining -= size
                }
                return batch
            }
        }

        public func didSaveSyncRecords(_ saved: [SavedSyncRecord]) throws {
            try writer.write { db in try SyncWork.didSave(saved, db) }
        }

        public func didDeleteSyncRecords(named names: [String]) throws {
            try writer.write { db in try SyncWork.didDelete(names, db) }
        }

        public func forgetSyncSystemFields(named names: [String]) throws {
            try writer.write { db in try SyncWork.forgetSystemFields(names, db) }
        }

        public func mergeSyncRecords(_ records: [FetchedSyncRecord], unknown: [UnknownSyncRecord] = [], deletions: [String] = [],
                                     at now: Date = Date()) throws -> SyncMergeResult {
            try writer.write { db in try SyncWork.merge(records, unknown: unknown, deletions: deletions, db, at: now, previewsPremium: self.previewsPremium, timing: self.timing) }
        }

        /// CloudKit advances past a report only once every part is durable.
        public func applySyncReport(saved: [SavedSyncRecord], deleted: [String], missing: [String],
                                    fetched: [FetchedSyncRecord], unknown: [UnknownSyncRecord], removed: [String],
                                    at now: Date = Date()) throws -> SyncMergeResult {
            try writer.write { db in
                try SyncWork.didSave(saved, db)
                try SyncWork.didDelete(deleted, db)
                try SyncWork.forgetSystemFields(missing, db)
                return try SyncWork.merge(fetched, unknown: unknown, deletions: removed, db, at: now, previewsPremium: self.previewsPremium, timing: self.timing)
            }
        }

        public func resetSync(uploadingEverything: Bool, accountChanged: Bool = false, at now: Date = Date()) throws {
            try writer.write { db in
                // An account switch must not publish the previous account's
                // override. A zone rebuild on the same account preserves it.
                if previewsPremium && accountChanged {
                    try SyncedSetting.deleteOne(db, key: InfluxStore.previewPremiumKey)
                }
                try SyncWork.reset(uploadingEverything: uploadingEverything, db, at: now)
                if !previewsPremium {
                    // Older store builds could cache any opaque setting.
                    try SyncRecordState.deleteOne(db, key: SyncRecord.name(type: .setting, key: InfluxStore.previewPremiumKey))
                }
            }
        }
    }
}
