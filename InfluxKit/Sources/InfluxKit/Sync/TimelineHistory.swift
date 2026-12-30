import Foundation
import GRDB

/// A bounded second route for position claims. Only the devices see row
/// keys. A bucket shares one sealed place, tag and outbox version. Older
/// readers ignore this record type on the places route.
enum TimelineHistory {
    struct Entry: Codable, Equatable {
        var key: String
        var position: Date
        var first: Date
        var passed: [String]

        var claim: PositionClaim { PositionClaim(sortDate: position, placedAt: first) }
    }

    static func bucket(_ key: String) -> String {
        "history/1/" + String(RecordNameHash.digest(key.utf8)[0])
    }

    static func load(_ bucket: String, _ db: Database) throws -> [Entry] {
        guard let bytes = try Data.fetchOne(db, sql: "SELECT payload FROM syncServiceHistory WHERE bucket = ?", arguments: [bucket]) else { return [] }
        return try JSONDecoder().decode([Entry].self, from: bytes)
    }

    /// Keep the newest entries that fit. JSON in a sealed record is
    /// base64 encoded once, so reserve space for that and the envelope.
    static func packed(_ entries: [Entry]) throws -> (entries: [Entry], payload: Data) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var kept: [Entry] = []
        var data = Data("[".utf8)
        for entry in entries.sorted(by: { ($0.first, $0.key) > ($1.first, $1.key) }) {
            let bytes = try encoder.encode(entry)
            guard data.count + bytes.count + 2 <= 2800 else { continue }
            if !kept.isEmpty { data.append(44) }
            data.append(bytes)
            kept.append(entry)
        }
        data.append(93)
        return (kept, data)
    }

    static func record(_ entries: [Entry], _ db: Database) throws {
        guard !entries.isEmpty, try SyncServiceLog.isOn(db) else { return }
        for (key, changes) in Dictionary(grouping: entries, by: { bucket($0.key) }) {
            try combine(key, changes, tag: nil, db)
        }
    }

    /// Called only at a marker save. Use the actual rows from this view,
    /// never infer that all older items were visible to the reader.
    static func passed(_ keys: [String], in view: String, _ db: Database) throws {
        guard !keys.isEmpty, try SyncServiceLog.isOn(db) else { return }
        var entries: [Entry] = []
        for key in keys {
            let name = SyncRecord.name(type: .timelinePosition, key: key)
            let state = try SyncRecordState.fetchOne(db, key: name)
            guard let claim = try PositionClaim.current(key, state: state, db) else { continue }
            entries.append(Entry(key: key, position: claim.sortDate, first: claim.placedAt, passed: [view]))
        }
        try record(entries, db)
    }

    /// A conflict is a union, including when two offline devices updated
    /// different rows in the same bucket. Never clear a concurrent edit.
    @discardableResult
    static func combine(_ key: String, _ incoming: [Entry], tag: Data?, _ db: Database,
                        since cutoff: Date = .distantPast, corrections: [Entry] = []) throws -> Bool {
        let held = try load(key, db)
        var all = Dictionary(uniqueKeysWithValues: held.map { ($0.key, $0) })
        for var entry in incoming + corrections {
            if let prior = all[entry.key] {
                let views = Set(prior.passed + entry.passed)
                if prior.claim.isEarlier(than: entry.claim) { entry = prior }
                entry.passed = Array(views.sorted().prefix(16))
            }
            all[entry.key] = entry
        }
        let packed = try packed(all.values.filter { $0.first >= cutoff })
        if tag == nil && held == packed.entries { return false }
        let name = SyncRecord.name(type: .timelinePosition, key: key)
        let previous = try SyncServiceRecordState.fetchOne(db, key: name)
        let send = tag == nil || packed.entries != incoming
        let version = send ? try SyncLog.nextVersion(db) : nil
        try SyncServiceRecordState(recordName: name, type: .timelinePosition, key: key,
                                   systemFields: tag ?? previous?.systemFields, pending: version, isDeleted: false).upsert(db)
        try db.execute(sql: "INSERT OR REPLACE INTO syncServiceHistory (bucket, payload, oldest) VALUES (?, ?, ?)", arguments: [key, packed.payload, packed.entries.last?.first])
        return send
    }

    static func merge(_ fetched: FetchedSyncRecord, _ db: Database, at now: Date, into result: inout SyncMergeResult) throws {
        let record = fetched.record
        guard let entries = try? JSONDecoder().decode([Entry].self, from: record.payload),
              entries.allSatisfy({ bucket($0.key) == record.key }) else { return }
        let cutoff = now.addingTimeInterval(-InfluxStore.postRetention)
        var corrections: [Entry] = []
        for entry in entries where entry.first >= cutoff {
            let claim = TimelinePositionPayload(mergeKey: entry.key, sortDate: entry.position, placedAt: entry.first)
            let position = SyncRecord(type: .timelinePosition, key: entry.key, payload: try SyncCoding.encode(claim, for: .timelinePosition))
            let prior = try SyncRecordState.fetchOne(db, key: position.name)
            var state = prior ?? SyncRecordState(recordName: position.name, type: .timelinePosition, key: entry.key,
                                   modifiedAt: entry.first, systemFields: nil, pending: nil, isDeleted: false)
            guard !state.isDeleted else { continue }
            switch try SyncMerge.mergePosition(position, local: prior, db, at: now) {
            case .tookRemote(let time):
                state.modifiedAt = time
                try state.upsert(db)
                result.changed.insert(.timelinePosition)
            case .keptLocalPosition(let winner):
                // The row may predate history sync. Include its winning
                // claim when comparing the merged batch to the server's.
                corrections.append(Entry(key: entry.key, position: winner.sortDate, first: winner.placedAt, passed: []))
            default:
                break
            }
            try restorePassed(entry, db)
        }
        if try combine(record.key, entries, tag: fetched.systemFields, db, since: cutoff, corrections: corrections) {
            result.toSend.append(PendingSyncChange(name: record.name, type: .timelinePosition, isDeletion: false))
        }
    }

    /// Replace stale entries with a new version, even for an empty
    /// bucket. A deletion without a tag could erase a concurrent update.
    static func prune(_ db: Database, at now: Date) throws {
        let cutoff = now.addingTimeInterval(-InfluxStore.postRetention)
        for key in try String.fetchAll(db, sql: "SELECT bucket FROM syncServiceHistory WHERE oldest < ?", arguments: [cutoff]) {
            try combine(key, [], tag: nil, db, since: cutoff)
        }
    }

    /// Several missing rows may share a date. Keep the same tie-break
    /// as the timeline and LastReadMarker.isAhead(of:).
    private static func furthestPending(in view: String, _ db: Database) throws -> LastReadMarker? {
        guard let marker = try PendingLastReadMarker.filter(Column("viewID") == view)
            .order(Column("sortDate").desc, Column("mergeKey").desc).fetchOne(db),
              let date = marker.sortDate else { return nil }
        return LastReadMarker(viewID: view, sortDate: date, mergeKey: marker.mergeKey, updatedAt: marker.updatedAt)
    }

    // History can be on an earlier page than its marker. Only look
    // through the bounded batches when the new anchor itself is absent.
    static func restorePending(view: String, _ db: Database) throws {
        guard let marker = try furthestPending(in: view, db) else { return }
        let best = try Row.fetchOne(db, sql: """
            SELECT p.mergeKey, p.sortDate
            FROM syncServiceHistory h, json_each(CAST(h.payload AS TEXT)) e
            JOIN timelinePosition p ON p.mergeKey = \(InfluxStore.rowKeySQL("json_extract(e.value, '$.key')"))
            WHERE (p.sortDate, p.mergeKey) <= (?, ?)
              AND EXISTS (SELECT 1 FROM json_each(e.value, '$.passed') WHERE value = ?)
            ORDER BY p.sortDate DESC, p.mergeKey DESC LIMIT 1
            """, arguments: [marker.sortDate, marker.mergeKey, view])
        if let best {
            try restore(LastReadMarker(viewID: view, sortDate: best["sortDate"], mergeKey: best["mergeKey"],
                                       updatedAt: marker.updatedAt), db)
        }
    }

    /// If the marker names a post this device lacks, a passed row that
    /// is here supplies a lower bound. Keep the real marker pending.
    static func restorePassed(_ entry: Entry, _ db: Database) throws {
        guard !entry.passed.isEmpty,
              let rowKey = try InfluxStore.rowKey(for: entry.key, db),
              let date = try Date.fetchOne(db, sql: "SELECT sortDate FROM timelinePosition WHERE mergeKey = ?", arguments: [rowKey]) else { return }
        for view in entry.passed {
            guard let marker = try furthestPending(in: view, db) else { continue }
            let passed = LastReadMarker(viewID: view, sortDate: date, mergeKey: rowKey, updatedAt: marker.updatedAt)
            if !passed.isAhead(of: marker) { try restore(passed, db) }
        }
    }

    /// A receipt for the previous marker must not clear a newer save.
    /// History alone creates no work for either carrier.
    private static func restore(_ marker: LastReadMarker, _ db: Database) throws {
        guard try InfluxStore.hasMarkerView(marker.viewID, db), try InfluxStore.advance(db, to: marker) else { return }
        let name = SyncRecord.name(type: .lastReadMarker, key: marker.viewID)
        if var cloud = try SyncRecordState.fetchOne(db, key: name), cloud.pending != nil, !cloud.isDeleted {
            cloud.pending = try SyncLog.nextVersion(db)
            try cloud.update(db)
        }
        if var service = try SyncServiceRecordState.fetchOne(db, key: name), service.pending != nil, !service.isDeleted {
            service.pending = try SyncLog.nextVersion(db)
            try service.update(db)
        }
    }
}
