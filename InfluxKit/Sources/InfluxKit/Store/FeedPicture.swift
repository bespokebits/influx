import Foundation
import GRDB

/// Each immutable revision uses the existing private Setting record with
/// a reserved key. Only this key family uses v2. Older readers keep the
/// encrypted payload's contents for upgrade without ever re-uploading the
/// image in an unbounded batch. The source carries just the revision.
struct FeedPicture: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "feedPicture"
    var revision: String
    var sourceID: String
    var edit: FeedStyle.Edit<String>
    var bytes: Data

    private var editedAt: Date { Date(timeIntervalSince1970: Double(edit.time) / 1000) }

    static let version = 2
    static let payloadLimit = 96 * 1024

    static func isRevision(_ key: String) -> Bool {
        key.hasPrefix("asset:") && UUID(uuidString: String(key.dropFirst(6))) != nil
    }

    struct Payload: Codable {
        var v: Int
        var picture: FeedPicture
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Payload(v: Self.version, picture: self))
    }

    static func valid(_ revision: String, _ bytes: Data) -> Bool {
        isRevision(revision) && !bytes.isEmpty && bytes.count <= InfluxStore.feedPictureByteLimit
    }

    static func merge(_ record: SyncRecord, _ db: Database, at now: Date) throws -> SyncMerge.Outcome {
        guard record.payload.count <= payloadLimit,
              let payload = SyncCoding.decode(Payload.self, from: record.payload), payload.v == version,
              payload.picture.revision == record.key, payload.picture.edit.value == record.key,
              valid(record.key, payload.picture.bytes) else { return .unreadable }
        let picture = payload.picture
        let id = picture.sourceID
        let source = try SyncRecordState.fetchOne(db, key: SyncRecord.name(type: .source, key: id))
        let style = try FeedStyle.stored(id, db)
        if let source, source.isDeleted, source.modifiedAt >= picture.editedAt {
            return .tookRemoteDeletion(modifiedAt: now)
        }
        if let style, picture.isRetired(by: style) {
            return .tookRemoteDeletion(modifiedAt: now)
        }
        // A picture may arrive before the source or its reference. Only
        // an exact revision match is visible to the list and timeline.
        try picture.upsert(db)
        return .tookRemote(modifiedAt: picture.editedAt)
    }

    // Use the same ordering as the reference, including a removal
    // at the exact millisecond of an edit on another device.
    private func isRetired(by style: FeedStyle) -> Bool {
        style.merging(FeedStyle(picture: edit)).picture != edit
    }

    static func discardSuperseded(in id: String, by style: FeedStyle, _ db: Database) throws {
        guard let edit = style.picture else { return }
        let date = Date(timeIntervalSince1970: Double(edit.time) / 1000)
        // The reference can arrive before the bytes. A reset here must
        // still retire the cloud record even if this device never gets it.
        if let old = try FeedStyle.stored(id, db)?.picture?.value,
           old.hasPrefix("asset:"), old != edit.value {
            try retire(old, db, at: date)
        }
        for picture in try FeedPicture.filter(Column("sourceID") == id).fetchAll(db)
        where picture.revision != edit.value && picture.isRetired(by: style) {
            try retire(picture.revision, db, at: date)
        }
    }

    static func remove(in id: String, at now: Date, preservingNewerEdits: Bool, _ db: Database) throws -> Int64 {
        // A re-added feed's bytes can arrive before its Source and style.
        // Only a local removal also retires observed edits ahead of our clock.
        var cutoff = Int64(now.timeIntervalSince1970 * 1000)
        for picture in try FeedPicture.filter(Column("sourceID") == id).fetchAll(db)
        where !preservingNewerEdits || picture.edit.editedAt <= cutoff {
            cutoff = max(cutoff, picture.edit.editedAt)
            try retire(picture.revision, db, at: now)
        }
        return cutoff
    }

    private static func retire(_ revision: String, _ db: Database, at now: Date) throws {
        try deleteOne(db, key: revision)
        let name = SyncRecord.name(type: .setting, key: revision)
        if try SyncRecordState.fetchOne(db, key: name)?.isDeleted == true { return }
        try SyncLog.recordChange(db, .setting, key: revision, isDeleted: true, at: now)
    }
}

extension InfluxStore {
    public static let feedPictureByteLimit = 60_000

    public func feedPicture(_ revision: String) async throws -> Data? {
        try await writer.read { db in
            try Data.fetchOne(db, sql: "SELECT bytes FROM feedPicture WHERE revision = ?", arguments: [revision])
        }
    }
}
