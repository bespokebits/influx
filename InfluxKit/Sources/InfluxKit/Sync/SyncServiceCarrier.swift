import Foundation
import GRDB

// Influx Sync as a second carrier of sync records, beside iCloud (ADR 0053).
//
// The two carriers move the same records under the same merge rules
// (`SyncMerge`). Each keeps its own outbox and its own server fields, so a
// save one confirms never cancels the other's send, and the change tag one
// hands out is never given to the other. Influx Sync carries each view's
// reading place and last-read marker, plus packed recent post positions
// and passed rows (TimelineHistory).

/// Which carrier a record arrived through, or goes out by.
public enum SyncCarrier: String, Sendable, Hashable {
    /// iCloud, through CloudKit: every record type.
    case iCloud
    /// Influx Sync, the optional server: reading places and markers,
    /// sealed with a key only the reader's devices hold.
    case influxSync

    /// How the journal names it.
    var name: String {
        switch self {
        case .iCloud: "iCloud"
        case .influxSync: "Influx Premium"
        }
    }
}

/// One record's state with Influx Sync: the server's tag from the last
/// save or fetch, and the local change waiting to go there. Kept apart
/// from `SyncRecordState`, which is iCloud's, so each carrier's outbox
/// empties only by its own server's answers.
struct SyncServiceRecordState: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    var recordName: String
    var type: SyncRecordType
    var key: String
    /// The server's tag, as `systemFields`; nil until it has confirmed
    /// the record.
    var systemFields: Data?
    /// Set while a local change waits to go there: a new number for each.
    var pending: Int64?
    /// Whether the change waiting is a deletion.
    var isDeleted: Bool

    static let databaseTableName = "syncServiceRecord"
}

/// Which server and reader the carrier's state is for, the key its record
/// names are made with, and how far this device has read the server's list.
/// There is a row only while this device carries places through Influx
/// Sync; without one nothing here is recorded.
struct SyncServiceCarrierState: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    var id = 1
    var server: String
    var readerID: String
    /// Names the key the devices seal with. Another key means other record
    /// names on the server, so the carrier starts over.
    var keyID: String
    var cursor: String?

    static let databaseTableName = "syncServiceCarrier"
}

// MARK: Recording local changes

enum SyncServiceLog {
    /// The record types Influx Sync carries: where the reader is in each
    /// view, and what they have read there. One record each per view.
    static let carried: Set<SyncRecordType> = [.readingPlace, .lastReadMarker]

    /// Whether this device carries places through Influx Sync now. The
    /// tables come with v33; migrations before it record changes too.
    static func isOn(_ db: Database) throws -> Bool {
        guard try db.tableExists(SyncServiceCarrierState.databaseTableName) else { return false }
        return try SyncServiceCarrierState.exists(db, key: 1)
    }

    /// Queues `key`'s record of `type` to go to Influx Sync, when the
    /// carrier is on and carries the type. Its server tag stays.
    static func queue(_ db: Database, _ type: SyncRecordType, key: String, isDeleted: Bool = false) throws {
        guard carried.contains(type), try isOn(db) else { return }
        let name = SyncRecord.name(type: type, key: key)
        let existing = try SyncServiceRecordState.fetchOne(db, key: name)
        try SyncServiceRecordState(
            recordName: name, type: type, key: key, systemFields: existing?.systemFields,
            pending: try SyncLog.nextVersion(db), isDeleted: isDeleted
        ).upsert(db)
    }

    /// Whether a change to `name` waits to go to Influx Sync.
    static func isPending(_ db: Database, name: String) throws -> Bool {
        guard try db.tableExists(SyncServiceRecordState.databaseTableName) else { return false }
        return try SyncServiceRecordState.filter(key: name).filter(Column("pending") != nil).fetchCount(db) > 0
    }

    /// Every place and marker stored here, queued to go: for a carrier
    /// that starts, with nothing on the server yet that this device knows.
    static func queueEverything(_ db: Database) throws {
        for key in try String.fetchAll(db, sql: "SELECT viewID FROM readingPlace") {
            try queue(db, .readingPlace, key: key)
        }
        for key in try String.fetchAll(db, sql: "SELECT viewID FROM lastReadMarker") {
            try queue(db, .lastReadMarker, key: key)
        }
    }

    /// The changes waiting, places first, as iCloud's outbox orders them.
    /// A record that iCloud holds in a later version than this build reads
    /// waits, as it does for iCloud: this build would save its older form
    /// over it.
    static func pending(_ db: Database) throws -> [SyncServiceRecordState] {
        try SyncServiceRecordState
            .filter(Column("pending") != nil)
            .filter(sql: "recordName NOT IN (SELECT recordName FROM unreadSyncRecord WHERE isNewer)")
            .order((Column("type") == SyncRecordType.readingPlace.rawValue).desc, Column("pending"))
            .fetchAll(db)
    }
}

// MARK: The carrier's work

enum SyncServiceWork {
    /// What a merge decided, as it concerns Influx Sync.
    enum Outcome {
        /// The record that arrived is now the state here.
        case tookRemote(modifiedAt: Date)
        /// The state here stood, and goes up again.
        case keptLocal
        /// The record wasn't taken: unreadable, or from a later version.
        /// iCloud keeps such records for a later build; this carrier
        /// sends nothing over it.
        case unread
    }

    /// Starts carrying places for `readerID` on `server`, with the key
    /// `keyID` names. When the state is for another server, reader or key,
    /// everything the carrier knew is forgotten and every place and marker
    /// here is queued to go. Returns whether it started over.
    static func start(server: String, readerID: String, keyID: String, _ db: Database, at now: Date) throws -> Bool {
        if let state = try SyncServiceCarrierState.fetchOne(db, key: 1),
           state.server == server, state.readerID == readerID, state.keyID == keyID {
            return false
        }
        try forgetConfirmedRemovals(db)
        try SyncServiceRecordState.deleteAll(db)
        try db.execute(sql: "DELETE FROM syncServiceHistory")
        try SyncServiceCarrierState(server: server, readerID: readerID, keyID: keyID, cursor: nil).upsert(db)
        try SyncServiceLog.queueEverything(db)
        let queued = try SyncServiceRecordState.fetchCount(db)
        try SyncJournal.note(db, .sync, "Influx Premium carries places from now: \(queued) record\(queued == 1 ? "" : "s") queued to go", at: now)
        return true
    }

    /// Stops carrying places: forgets the carrier's state and outbox.
    static func stop(_ db: Database, at now: Date) throws {
        guard try SyncServiceLog.isOn(db) else { return }
        try forgetConfirmedRemovals(db)
        try SyncServiceRecordState.deleteAll(db)
        try db.execute(sql: "DELETE FROM syncServiceHistory")
        try SyncServiceCarrierState.deleteAll(db)
        try SyncJournal.note(db, .sync, "Influx Premium stopped carrying places", at: now)
    }

    /// The records to send, and the names to delete, as the store has them
    /// now. A record whose subject has gone leaves the outbox.
    static func outgoing(_ db: Database, at now: Date) throws -> (saving: [OutgoingSyncRecord], deleting: [(name: String, version: Int64)]) {
        var saving: [OutgoingSyncRecord] = []
        var deleting: [(name: String, version: Int64)] = []
        for row in try SyncServiceLog.pending(db) {
            guard let version = row.pending else { continue }
            if row.isDeleted {
                deleting.append((row.recordName, version))
                continue
            }
            if row.type == .timelinePosition {
                if let payload = try Data.fetchOne(db, sql: "SELECT payload FROM syncServiceHistory WHERE bucket = ?", arguments: [row.key]) {
                    saving.append(OutgoingSyncRecord(
                        record: SyncRecord(type: row.type, key: row.key, payload: payload), systemFields: row.systemFields, version: version))
                }
                continue
            }
            // iCloud's clock for the record, which a place carries as when
            // the reader moved; the place's own time when iCloud has none.
            let modifiedAt = try SyncRecordState.fetchOne(db, key: row.recordName)?.modifiedAt
                ?? ReadingPlace.fetchOne(db, key: row.key).map(\.updatedAt) ?? now
            let state = SyncRecordState(recordName: row.recordName, type: row.type, key: row.key, modifiedAt: modifiedAt,
                                        systemFields: nil, pending: nil, isDeleted: false)
            guard let payload = try SyncLog.payload(for: state, db) else {
                if row.systemFields == nil {
                    try row.delete(db)
                } else {
                    try db.execute(sql: "UPDATE syncServiceRecord SET pending = NULL WHERE recordName = ?", arguments: [row.recordName])
                }
                continue
            }
            saving.append(OutgoingSyncRecord(
                record: SyncRecord(type: row.type, key: row.key, payload: payload), systemFields: row.systemFields, version: version))
        }
        return (saving, deleting)
    }

    /// Evidence that the server appended only this device's saves after
    /// the cursor it last read. Check the local half in the same write
    /// that acknowledges those versions.
    struct Advance: Sendable {
        let expected: SyncServiceCarrierState
        let next: String

        func apply(_ saved: [SavedSyncRecord], _ db: Database) throws {
            guard !saved.isEmpty, !next.isEmpty, next != expected.cursor,
                  try SyncServiceCarrierState.fetchOne(db, key: 1) == expected else { return }
            let rows = try SyncServiceRecordState.filter(keys: saved.map(\.name)).fetchAll(db)
            guard rows.count == saved.count else { return }
            let byName = Dictionary(uniqueKeysWithValues: rows.map { ($0.recordName, $0) })
            for record in saved {
                guard let row = byName[record.name], !row.isDeleted, row.pending == record.version else { return }
            }
            // Even a marker with a matching tag can restore a lower
            // bound from passed rows when its real row is missing.
            let views = rows.filter { $0.type == .lastReadMarker }.map(\.key)
            if !views.isEmpty, try PendingLastReadMarker.filter(views.contains(Column("viewID"))).fetchCount(db) > 0 {
                return
            }
            try db.execute(sql: "UPDATE syncServiceCarrier SET cursor = ? WHERE id = 1", arguments: [next])
        }
    }

    static func didSave(_ saved: [SavedSyncRecord], _ db: Database, at now: Date) throws {
        guard !saved.isEmpty else { return }
        for record in saved {
            try db.execute(sql: """
                UPDATE syncServiceRecord SET systemFields = ?, pending = CASE WHEN pending = ? THEN NULL ELSE pending END
                WHERE recordName = ?
                """, arguments: [record.systemFields, record.version, record.name])
        }
        let rows = try SyncServiceRecordState.filter(keys: saved.map(\.name)).fetchAll(db)
        var line = "Influx Premium took \(SyncWork.tally(rows.map(\.type)))"
        for row in rows where row.type == .readingPlace {
            let held = try ReadingPlace.fetchOne(db, key: row.key)
            // With nothing newer waiting, the place here is the one the
            // reader's other devices can now have: the last shared place.
            if row.pending == nil, let held {
                try ReadingPlaceBase(held).upsert(db)
            }
            let place = SyncJournal.describe(held)
            line += row.pending == nil
                ? "; place of \(row.key) \(place)"
                : "; an earlier place of \(row.key), the place here is now \(place) and still to go"
        }
        try SyncJournal.note(db, .sync, line, at: now)
    }

    /// Deletions the server confirmed. A record changed here since stays.
    static func didDelete(_ names: [String], _ db: Database) throws {
        guard !names.isEmpty else { return }
        try forgetConfirmedRemovals(db, names: names)
        _ = try SyncServiceRecordState.filter(keys: names).filter(Column("isDeleted") == true).deleteAll(db)
    }

    /// A place deletion that iCloud already confirmed kept its clock
    /// only for this carrier's outstanding deletion.
    private static func forgetConfirmedRemovals(_ db: Database, names: [String]? = nil) throws {
        let removed = SyncRecordState.filter(Column("isDeleted") == true && Column("pending") == nil)
            .filter(sql: "recordName IN (SELECT recordName FROM syncServiceRecord WHERE isDeleted)")
        try (names.map { removed.filter(keys: $0) } ?? removed).deleteAll(db)
    }

    /// Records the server no longer has: sent again as new.
    static func forgetSystemFields(_ names: [String], _ db: Database) throws {
        _ = try SyncServiceRecordState.filter(keys: names).updateAll(db, Column("systemFields").set(to: nil))
    }

    /// Merges records that arrived through Influx Sync, by the same rules
    /// as iCloud's (`SyncMerge`). A record whose tag is the one this device
    /// already holds is its own save coming back, or one it has merged, and
    /// changes nothing. A deletion forgets the record here: what it was
    /// about is deleted with its view, which iCloud carries.
    static func merge(_ records: [FetchedSyncRecord], deletions: [String], _ db: Database, at now: Date,
                      timing: PreviewPlaceTiming? = nil) throws -> SyncMergeResult {
        var result = SyncMergeResult()
        var merged = 0
        // Apply markers before their supporting history, including on conflicts.
        for fetched in records where SyncServiceLog.carried.contains(fetched.record.type) {
            if let row = try SyncServiceRecordState.fetchOne(db, key: fetched.record.name), row.systemFields == fetched.systemFields {
                continue
            }
            merged += 1
            try SyncMerge.merge(fetched, from: .influxSync, db, at: now, into: &result, timing: timing)
        }
        for fetched in records where fetched.record.type == .timelinePosition {
            let old = try SyncServiceRecordState.fetchOne(db, key: fetched.record.name)
            guard old?.systemFields != fetched.systemFields else { continue }
            try TimelineHistory.merge(fetched, db, at: now, into: &result)
        }
        for fetched in records where fetched.record.type == .lastReadMarker {
            try TimelineHistory.restorePending(view: fetched.record.key, db)
        }
        for name in deletions {
            guard var row = try SyncServiceRecordState.fetchOne(db, key: name) else { continue }
            if row.pending != nil, !row.isDeleted {
                // Changed here since: it goes up again, as new.
                row.systemFields = nil
                try row.upsert(db)
                result.toSend.append(PendingSyncChange(name: name, type: row.type, isDeletion: false))
            } else {
                if row.isDeleted { try forgetConfirmedRemovals(db, names: [name]) }
                try row.delete(db)
            }
        }
        if merged > 0 || !deletions.isEmpty {
            try SyncJournal.note(db, .merge, """
                merged \(merged) record\(merged == 1 ? "" : "s") and \(deletions.count) deletion\(deletions.count == 1 ? "" : "s") \
                from Influx Premium; \(result.toSend.count) of ours won and go up again
                """, at: now)
        }
        return result
    }

    /// Writes what merging one record that Influx Sync brought decided:
    /// its tag and outbox here, and the record's shared clock. iCloud's
    /// server fields are never touched, and its outbox only gains: a place
    /// taken from Influx Sync may still go to iCloud from here, which is
    /// the same place and changes nothing there.
    static func record(outcome: Outcome, of fetched: FetchedSyncRecord, state: SyncRecordState?, positionChanged: Bool,
                       _ db: Database, at now: Date, into result: inout SyncMergeResult) throws {
        let record = fetched.record
        var row = try SyncServiceRecordState.fetchOne(db, key: record.name) ?? SyncServiceRecordState(
            recordName: record.name, type: record.type, key: record.key, systemFields: nil, pending: nil, isDeleted: false)
        row.systemFields = fetched.systemFields
        switch outcome {
        case .tookRemote(let modifiedAt):
            row.pending = nil
            row.isDeleted = false
            var updated = state ?? SyncRecordState(
                recordName: record.name, type: record.type, key: record.key, modifiedAt: modifiedAt,
                systemFields: nil, pending: nil, isDeleted: false)
            updated.modifiedAt = modifiedAt
            updated.isDeleted = false
            try updated.upsert(db)
            result.changed.insert(record.type)
        case .keptLocal:
            // Winning a conflict can raise the move count while the
            // previous move is in flight on this very carrier.
            if row.pending == nil || positionChanged { row.pending = try SyncLog.nextVersion(db) }
            result.toSend.append(PendingSyncChange(name: record.name, type: record.type, isDeletion: false))
            // iCloud gets what stood here too: the merge may have changed
            // it (a place's move count).
            var updated = state ?? SyncRecordState(
                recordName: record.name, type: record.type, key: record.key, modifiedAt: now,
                systemFields: nil, pending: nil, isDeleted: false)
            if updated.pending == nil { updated.pending = try SyncLog.nextVersion(db) }
            try updated.upsert(db)
        case .unread:
            // This device sends nothing over it.
            row.pending = nil
        }
        try row.upsert(db)
    }
}

// MARK: The store's calls

extension InfluxStore {
    /// Starts carrying places through Influx Sync for `readerID` on
    /// `server`, with the sealing key `keyID` names (ADR 0053). Another
    /// server, reader or key than the last start forgets what the carrier
    /// knew and queues every place and marker. Returns whether it did.
    @discardableResult
    public func startSyncServiceCarrier(server: String, readerID: String, keyID: String, at now: Date = Date()) async throws -> Bool {
        try await writer.write { db in try SyncServiceWork.start(server: server, readerID: readerID, keyID: keyID, db, at: now) }
    }

    /// Stops carrying places through Influx Sync: the device signed out.
    public func stopSyncServiceCarrier(at now: Date = Date()) async throws {
        try await writer.write { db in try SyncServiceWork.stop(db, at: now) }
    }

    /// Whether this device carries places through Influx Sync.
    public func isSyncServiceCarrierOn() async throws -> Bool {
        try await writer.read { db in try SyncServiceLog.isOn(db) }
    }

    /// How far this device has read the server's places.
    public func syncServiceCarrierCursor() async throws -> String? {
        try await writer.read { db in try SyncServiceCarrierState.fetchOne(db, key: 1)?.cursor }
    }

    /// The records waiting for Influx Sync: saves built from the store as
    /// it is now, and deletions with their change numbers.
    public func syncServiceOutgoing(at now: Date = Date()) async throws -> (saving: [OutgoingSyncRecord], deleting: [(name: String, version: Int64)]) {
        try await writer.write { db in try SyncServiceWork.outgoing(db, at: now) }
    }

    /// The names of every record the carrier knows, to tell which record a
    /// deletion from the server is about.
    public func syncServiceRecordNames() async throws -> [String] {
        try await writer.read { db in
            let carried = SyncServiceLog.carried.map(\.rawValue)
            let known = try String.fetchAll(db, sql: "SELECT recordName FROM syncServiceRecord")
            let iCloud = try String.fetchAll(db, SyncRecordState.select(Column("recordName")).filter(carried.contains(Column("type"))))
            return Array(Set(known + iCloud))
        }
    }

    /// The number of the newest change waiting for Influx Sync, 0 when
    /// none waits, delivered again whenever it changes, so the carrier
    /// hears of each new one. It is not a count: a record changed again
    /// while its earlier change is on its way still waits as one record,
    /// and a count would say nothing new.
    public func observePendingSyncServiceChanges() -> AsyncValueObservation<Int> {
        ValueObservation
            .tracking { db in
                guard try db.tableExists(SyncServiceRecordState.databaseTableName) else { return 0 }
                return try Int.fetchOne(db, sql: "SELECT max(pending) FROM syncServiceRecord") ?? 0
            }
            .removeDuplicates()
            .values(in: writer)
    }

    /// What the server confirmed: saves, deletions, records it no longer
    /// has, and its copies of records whose saves it refused, merged.
    public func applySyncServiceAnswer(saved: [SavedSyncRecord], deleted: [String], unknown: [String],
                                       conflicts: [FetchedSyncRecord], at now: Date = Date()) async throws -> SyncMergeResult {
        try await applySyncServiceAnswer(saved: saved, deleted: deleted, unknown: unknown, conflicts: conflicts,
                                         advance: nil, at: now)
    }

    func applySyncServiceAnswer(saved: [SavedSyncRecord], deleted: [String], unknown: [String],
                                conflicts: [FetchedSyncRecord], advance: SyncServiceWork.Advance?,
                                at now: Date) async throws -> SyncMergeResult {
        try await writer.write { db in
            if deleted.isEmpty, unknown.isEmpty, conflicts.isEmpty { try advance?.apply(saved, db) }
            try SyncServiceWork.didSave(saved, db, at: now)
            try SyncServiceWork.didDelete(deleted, db)
            try SyncServiceWork.forgetSystemFields(unknown, db)
            return try SyncServiceWork.merge(conflicts, deletions: [], db, at: now, timing: self.timing)
        }
    }

    /// Merges what the server's list brought, and moves the cursor past it,
    /// in one transaction.
    public func mergeSyncServiceRecords(_ records: [FetchedSyncRecord], deletions: [String], cursor: String?,
                                        at now: Date = Date()) async throws -> SyncMergeResult {
        try await writer.write { db in
            let result = try SyncServiceWork.merge(records, deletions: deletions, db, at: now, timing: self.timing)
            if let cursor {
                try db.execute(sql: "UPDATE syncServiceCarrier SET cursor = ? WHERE id = 1", arguments: [cursor])
            }
            return result
        }
    }

    /// Keeps the server's tag for records this device couldn't open, so
    /// the next save of one takes its ID instead of being refused again.
    /// What waits to go stays waiting.
    public func keepSyncServiceTags(_ tags: [String: Data], at now: Date = Date()) async throws {
        guard !tags.isEmpty else { return }
        try await writer.write { db in
            guard try SyncServiceLog.isOn(db) else { return }
            for (name, tag) in tags {
                if var row = try SyncServiceRecordState.fetchOne(db, key: name) {
                    row.systemFields = tag
                    try row.upsert(db)
                } else if let known = try SyncRecordState.fetchOne(db, key: name) {
                    try SyncServiceRecordState(recordName: name, type: known.type, key: known.key, systemFields: tag,
                                               pending: nil, isDeleted: false).insert(db)
                }
            }
        }
    }

    /// Takes changes out of Influx Sync's outbox unsent: records too large
    /// for the server, which iCloud alone carries. Only the change named
    /// by `version` goes; a later one waits as before.
    public func leaveToICloud(_ changes: [(name: String, version: Int64)], at now: Date = Date()) async throws {
        guard !changes.isEmpty else { return }
        try await writer.write { db in
            for change in changes {
                try db.execute(sql: "UPDATE syncServiceRecord SET pending = NULL WHERE recordName = ? AND pending = ?",
                               arguments: [change.name, change.version])
            }
            try SyncJournal.note(db, .sync, "Influx Premium left \(changes.count) too large for it to iCloud", at: now)
        }
    }

    /// Notes in the journal what the carrier couldn't do, such as records
    /// it couldn't open.
    func noteSyncService(_ message: String, at now: Date = Date()) async {
        try? await writer.write { db in try SyncJournal.note(db, .sync, message, at: now) }
    }
}
