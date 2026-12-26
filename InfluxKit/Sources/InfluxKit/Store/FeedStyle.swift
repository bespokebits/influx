import Foundation
import GRDB

/// The three controls can change independently, including while the editor
/// is open. A nil value in a dated edit is an explicit reset. A missing
/// edit means the sender has never seen a choice for this field.
struct FeedStyle: Codable, Sendable, Hashable {
    struct Edit<Value: Codable & Sendable & Hashable>: Codable, Sendable, Hashable {
        var value: Value?
        var time: Int64
        var device: String
        var legacyTime: Int64?

        var editedAt: Int64 { legacyTime ?? time }

        func newest(_ other: Self?) -> Self {
            guard let other, (time, legacyTime ?? 0, device) < (other.time, other.legacyTime ?? 0, other.device) else { return self }
            return other
        }
    }

    var title: Edit<String>?
    // An old app can re-import a feed before the prior removal reaches
    // us. Keep its label behind an older explicit choice until then.
    var pendingLabel: Edit<String>?
    private var importedLabel: Edit<String>? { title?.legacyTime != nil ? title : pendingLabel }
    var color: Edit<Int>?
    var picture: Edit<String>?
    // The Source tombstone goes away on re-subscription. Keep its date
    // here so an offline edit from the previous subscription stays retired.
    var removedAt: Int64?

    func merging(_ other: Self) -> Self {
        let cutoff = [removedAt, other.removedAt].compactMap { $0 }.max()
        func latest<T>(_ left: Edit<T>?, _ right: Edit<T>?) -> Edit<T>? {
            guard let cutoff else { return left?.newest(right) ?? right }
            // Filter before ranking. A newer imported label can replace
            // a deleted choice, but not a subsequent explicit edit.
            let a = left.flatMap { $0.editedAt > cutoff ? $0 : nil }
            let b = right.flatMap { $0.editedAt > cutoff ? $0 : nil }
            return a?.newest(b) ?? b ?? Edit(value: nil, time: cutoff, device: "")
        }
        let label = latest(importedLabel, other.importedLabel)
        let chosen = latest(latest(title, other.title), label)
        let hidden = chosen?.legacyTime == nil && (label?.legacyTime ?? 0) > (chosen?.time ?? 0)
        return Self(title: chosen, pendingLabel: hidden ? label : nil, color: latest(color, other.color),
                    picture: latest(picture, other.picture), removedAt: cutoff)
    }

    mutating func change(from before: FeedChoices, to after: FeedChoices, at now: Date, device: String) {
        let time = max(Int64(now.timeIntervalSince1970 * 1000), min(removedAt ?? 0, Int64.max - 1) + 1)
        func edit<T>(_ value: T?, replacing old: Edit<T>?) -> Edit<T> {
            Edit(value: value, time: max(time, min(old?.time ?? 0, Int64.max - 1) + 1), device: device)
        }
        if before.title != after.title {
            let label = importedLabel
            let chosen = edit(after.title, replacing: title)
            title = chosen
            pendingLabel = (label?.legacyTime ?? 0) > chosen.time ? label : nil
        }
        if before.color != after.color { color = edit(after.color, replacing: color) }
        if before.picture != after.picture { picture = edit(after.picture, replacing: picture) }
    }

    // A version-one Source writer drops fields it doesn't know. Keep the
    // same choices in a Setting whose value those builds round-trip as
    // opaque bytes. Either record can arrive first, even on a new device.
    static let prefix = "feed-style.v1."

    // Before the editor there was no distinction between an OPML label
    // and a channel name. Preserve that label until the reader resets it.
    // Every explicit edit, including a reset on another device, ranks above it.
    static func legacy(_ title: String, _ db: Database, at changed: Date, preserving saved: Self? = nil) throws -> Self {
        let date = Int64(changed.timeIntervalSince1970 * 1000)
        let choices = saved ?? FeedStyle()
        // An equal subscription date may just be a modern publisher
        // refresh relayed by an old device. Keep the known label then.
        if let prior = choices.importedLabel?.legacyTime, prior >= date { return choices }
        let label = Edit(value: title, time: 0, device: try SyncLog.device(db) ?? "", legacyTime: date)
        return choices.merging(FeedStyle(title: label))
    }

    static func stored(_ id: String, _ db: Database) throws -> Self? {
        guard let data = try SyncedSetting.fetchOne(db, key: prefix + id)?.value else { return nil }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func store(_ id: String, _ db: Database, queueAt now: Date?) throws {
        try FeedPicture.discardSuperseded(in: id, by: self, db)
        let key = Self.prefix + id
        try SyncedSetting(key: key, value: JSONEncoder().encode(self)).upsert(db)
        if let now { try SyncLog.recordChange(db, .setting, key: key, at: now) }
    }

    static func queueSource(_ id: String, _ db: Database, at now: Date) throws {
        let name = SyncRecord.name(type: .source, key: id)
        if var state = try SyncRecordState.fetchOne(db, key: name) {
            state.pending = try SyncLog.nextVersion(db)
            try state.update(db)
        } else {
            try SyncLog.recordChange(db, .source, key: id, at: now)
        }
    }

    /// Record one removal date for both the subscription and its choices.
    /// A remote deletion already carries the originating device's date.
    static func recordRemoval(_ id: String, _ db: Database, at now: Date, preservingNewerEdits: Bool) throws {
        let saved = try stored(id, db)
        let style = saved ?? FeedStyle()
        var cutoff = try FeedPicture.remove(in: id, at: now, preservingNewerEdits: preservingNewerEdits, db)
        // Only an explicit local removal supersedes all observed edits
        // when this device's clock is behind.
        if !preservingNewerEdits {
            cutoff = max(cutoff, style.removedAt ?? 0, style.title?.editedAt ?? 0, style.pendingLabel?.editedAt ?? 0,
                         style.color?.editedAt ?? 0, style.picture?.editedAt ?? 0)
            let observed = StorableDate.clamped(Date(timeIntervalSince1970: Double(cutoff) / 1000))
            try SyncLog.recordDeletion(db, .source, key: id, at: max(now, observed))
            // The log can advance the date again past the last subscription.
            let name = SyncRecord.name(type: .source, key: id)
            if let deletion = try SyncRecordState.fetchOne(db, key: name) {
                cutoff = Int64(deletion.modifiedAt.timeIntervalSince1970 * 1000)
            }
        }
        guard try saved != nil || id.hasPrefix("rss:") || Source.fetchOne(db, key: id)?.kind == .rss else { return }
        let cleared = style.merging(FeedStyle(removedAt: cutoff))
        if cleared != saved { try cleared.store(id, db, queueAt: now) }
    }
}

public struct FeedChoices: Sendable, Hashable {
    public var title: String?
    public var color: Int?
    public var picture: String?

    public init(title: String? = nil, color: Int? = nil, picture: String? = nil) {
        self.title = title
        self.color = color
        self.picture = picture
    }
}

extension Source {
    public var choices: FeedChoices {
        FeedChoices(title: style?.title?.value, color: style?.color?.value, picture: style?.picture?.value)
    }

    public var displayTitle: String { choices.title ?? title }
    public var displayColor: Int { choices.color ?? colorIndex }

    /// Connector updates supply publisher values only. Never save a stale
    /// copy of the editor's fields from a listing or fetch request.
    func saveListing(_ db: Database, at now: Date) throws {
        let current = try Source.fetchOne(db, key: id)
        var listing = self
        listing.style = try current?.style ?? FeedStyle.stored(id, db)
        guard listing != current else { return }
        try listing.upsert(db)
        try SyncLog.recordChange(db, .source, key: id, at: now)
    }
}

extension InfluxStore {
    /// Install the label and subscription atomically, before the first
    /// refresh. An outline without a name follows the publisher as usual.
    func importFeeds(_ outlines: [(Source, String?)], at now: Date) async throws -> [Source] {
        try await writer.write { db in
            var imported: [Source] = []
            let device = try SyncLog.device(db) ?? ""
            for (feed, title) in outlines {
                guard try !Source.exists(db, key: feed.id) else { continue }
                var source = feed
                source.style = try FeedStyle.stored(feed.id, db)
                if let title {
                    var style = source.style ?? FeedStyle()
                    style.change(from: FeedChoices(), to: FeedChoices(title: title), at: now, device: device)
                    try style.store(feed.id, db, queueAt: now)
                    source.style = style
                }
                try source.insert(db)
                try SyncLog.recordChange(db, .source, key: feed.id, at: now)
                imported.append(source)
            }
            return imported
        }
    }

    public enum FeedEditError: Error { case removed, invalidPicture }

    public func editFeed(_ original: Source, choices: FeedChoices, photo: Data? = nil, at now: Date = Date()) async throws {
        try await writer.write { db in
            guard var source = try Source.fetchOne(db, key: original.id) else { throw FeedEditError.removed }
            guard original.choices != choices else { return }
            var style = source.style ?? FeedStyle()
            style.change(from: original.choices, to: choices, at: now, device: try SyncLog.device(db) ?? "")
            if original.choices.picture != choices.picture, let revision = choices.picture, revision.hasPrefix("asset:") {
                guard source.kind == .rss, let photo, let edit = style.picture,
                      FeedPicture.valid(revision, photo) else { throw FeedEditError.invalidPicture }
                let picture = FeedPicture(revision: revision, sourceID: source.id, edit: edit, bytes: photo)
                guard try picture.encoded().count <= FeedPicture.payloadLimit else { throw FeedEditError.invalidPicture }
                try picture.insert(db)
                try SyncLog.recordChange(db, .setting, key: revision, at: now)
            }
            source.style = style
            try source.update(db)
            try style.store(source.id, db, queueAt: now)
            try FeedStyle.queueSource(source.id, db, at: now)
        }
    }

    public func observeSources() -> AsyncValueObservation<[Source]> {
        ValueObservation.tracking { db in try Self.presentedSources(db) }
            .removeDuplicates().values(in: writer)
    }

    public func presentedSources() async throws -> [Source] {
        try await writer.read { db in try Self.presentedSources(db) }
    }

    private static func presentedSources(_ db: Database) throws -> [Source] {
        let available = try Row.fetchAll(db, sql: "SELECT sourceID, revision FROM feedPicture")
        let icons = try Row.fetchAll(db, sql: "SELECT sourceID, url FROM feedIcon")
        let originals = Dictionary(uniqueKeysWithValues: icons.map { ($0["sourceID"] as String, $0["url"] as String) })
        let revisions = Dictionary(uniqueKeysWithValues: available.map { ($0["revision"] as String, $0["sourceID"] as String) })
        return try listedSources(db).map { source in
            var source = source
            if source.kind == .rss {
                source.originalIcon = originals[source.id]
                source.hasPhoto = source.choices.picture.flatMap { revisions[$0] } == source.id
            }
            return source
        }
    }

    static func listedSources(_ db: Database) throws -> [Source] {
        try Source.fetchAll(db).sorted {
            ($0.displayTitle.localizedLowercase, $0.id) < ($1.displayTitle.localizedLowercase, $1.id)
        }
    }
}
