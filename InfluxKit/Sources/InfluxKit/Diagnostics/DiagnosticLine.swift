import Foundation
import GRDB

// What a device that shares its diagnostics sends (ADR 0044): its row
// events, its sync journal and its refresh log, each line as the OAuth
// Worker's schema takes it. A field the Worker doesn't know, or a value
// past its bounds, would refuse the whole upload, so every line is fitted
// here: optional fields that are empty are left out, strings are cut to
// the Worker's limits, and a required string is never empty.

/// One line of the diagnostics a device sends.
public struct DiagnosticLine: Encodable, Sendable, Hashable {
    public enum Log: String, Encodable, Sendable, CaseIterable {
        case row
        case journal
        case refresh
    }

    /// One stored copy of a row's post, as it was when the line was sent.
    public struct Copy: Encodable, Sendable, Hashable {
        public var source: String
        public var sourceTitle: String?
        public var sourceKind: String?
        public var remoteID: String
        public var address: String?
        public var author: String?
        public var handle: String?
        public var postKey: String?
        public var published: String
        public var fetched: String
        /// Present, and true, only for the copy the row is shown from.
        public var shown: Bool?
    }

    public var log: Log
    /// The line's ID in its own log on this device, which never repeats.
    public var id: Int64
    /// When it happened, to the millisecond in UTC.
    public var at: String
    /// `at` as a date, to order the logs by; not sent.
    public var date: Date

    // A row event.
    public var event: String?
    public var mergeKey: String?
    public var sortDate: String?
    public var how: String?
    public var via: String?
    public var previous: String?
    public var line: String?
    public var offered: Bool?
    /// The source of the row event's copy, or of a refresh.
    public var source: String?
    public var remoteID: String?
    public var published: String?
    public var fetched: String?
    public var copies: [Copy]?

    // A sync journal line.
    public var topic: String?
    public var message: String?

    // A refresh.
    public var sourceTitle: String?
    public var sourceKind: String?
    public var direction: String?
    public var started: String?
    public var outcome: String?
    public var newItems: Int?
    public var until: String?
    public var detail: String?

    enum CodingKeys: String, CodingKey {
        case log, id, at
        case event, mergeKey, sortDate, how, via, previous, line, offered, source, remoteID, published, fetched, copies
        case topic, message
        case sourceTitle, sourceKind, direction, started, outcome, newItems, until, detail
    }

    init(log: Log, id: Int64, date: Date) {
        self.log = log
        self.id = id
        self.date = date
        at = SyncJournal.stamp(date)
    }

    /// The Worker's limits on each field, in UTF-16 units as JavaScript
    /// counts a string's length.
    enum Limit {
        static let copies = 20
        static let short = 40
        static let name = 300
        static let key = 600
        static let address = 2_000
        static let message = 4_000
        static let detail = 1_000
    }

    /// `text` cut to `limit` UTF-16 units at a whole character, or nil
    /// when it is empty.
    static func fit(_ text: String?, _ limit: Int) -> String? {
        guard let text, !text.isEmpty else { return nil }
        guard text.utf16.count > limit else { return text }
        var kept = ""
        var units = 0
        for character in text {
            let size = character.utf16.count
            if units + size > limit { break }
            kept.append(character)
            units += size
        }
        return kept.isEmpty ? nil : kept
    }

    /// `text` fitted, or `placeholder` when nothing of it is left: a
    /// required field the Worker takes only when it isn't empty.
    static func required(_ text: String?, _ limit: Int, placeholder: String = "?") -> String {
        fit(text, limit) ?? placeholder
    }

    /// The line for a row event, with the row's copies.
    init(_ event: RowEvent, copies: [Copy]) {
        self.init(log: .row, id: event.id ?? 0, date: event.at)
        self.event = event.kind.rawValue
        mergeKey = Self.required(event.mergeKey, Limit.key)
        sortDate = SyncJournal.stamp(event.sortDate)
        how = event.how?.rawValue
        via = event.via?.rawValue
        previous = event.previous.map(SyncJournal.stamp)
        if let lineDate = event.lineDate {
            line = Self.fit("\(event.lineView ?? "?") \(event.lineBound ?? "?") at \(SyncJournal.stamp(lineDate))", Limit.name)
        }
        offered = event.offered ? true : nil
        source = Self.fit(event.sourceID, Limit.name)
        remoteID = Self.fit(event.remoteID, Limit.key)
        published = event.publishedAt.map(SyncJournal.stamp)
        fetched = event.fetchedAt.map(SyncJournal.stamp)
        self.copies = Array(copies.prefix(Limit.copies))
    }

    /// The line for a sync journal entry.
    init(_ entry: SyncJournalEntry) {
        self.init(log: .journal, id: entry.id ?? 0, date: entry.at)
        topic = entry.kind.rawValue
        message = Self.required(entry.message, Limit.message, placeholder: "(empty)")
    }

    /// The line for a refresh, with its source's title and kind.
    init(_ refresh: RefreshEvent, source: Source?) {
        self.init(log: .refresh, id: refresh.id ?? 0, date: refresh.at)
        self.source = Self.required(refresh.sourceID, Limit.name)
        sourceTitle = Self.fit(source?.title, Limit.name)
        sourceKind = Self.fit(source?.kind.rawValue, Limit.short)
        direction = refresh.direction.rawValue
        started = SyncJournal.stamp(refresh.startedAt)
        outcome = Self.required(refresh.outcome, Limit.short)
        newItems = refresh.newItems.map { max(0, $0) }
        until = refresh.until.map(SyncJournal.stamp)
        detail = Self.fit(refresh.detail, Limit.detail)
    }
}

extension DiagnosticLine.Copy {
    init(_ item: Item, source: Source?, shown: Bool) {
        self.source = DiagnosticLine.required(item.sourceID, DiagnosticLine.Limit.name)
        sourceTitle = DiagnosticLine.fit(source?.title, DiagnosticLine.Limit.name)
        sourceKind = DiagnosticLine.fit(source?.kind.rawValue, DiagnosticLine.Limit.short)
        remoteID = DiagnosticLine.required(item.remoteID, DiagnosticLine.Limit.key)
        address = DiagnosticLine.fit(item.url, DiagnosticLine.Limit.address)
        author = DiagnosticLine.fit(item.authorName, DiagnosticLine.Limit.name)
        handle = DiagnosticLine.fit(item.authorHandle, DiagnosticLine.Limit.name)
        postKey = DiagnosticLine.fit(item.postKey, DiagnosticLine.Limit.key)
        published = SyncJournal.stamp(item.publishedAt)
        fetched = SyncJournal.stamp(item.fetchedAt)
        self.shown = shown ? true : nil
    }
}

/// How far each log has been sent: the last ID of each that the Worker
/// took. IDs in each log only grow, so what is after them is new.
public struct DiagnosticsCursor: Codable, Sendable, Hashable {
    public var row: Int64 = 0
    public var journal: Int64 = 0
    public var refresh: Int64 = 0

    public init(row: Int64 = 0, journal: Int64 = 0, refresh: Int64 = 0) {
        self.row = row
        self.journal = journal
        self.refresh = refresh
    }

    /// The cursor past `lines` too.
    public func advanced(past lines: [DiagnosticLine]) -> DiagnosticsCursor {
        var next = self
        for line in lines {
            switch line.log {
            case .row: next.row = max(next.row, line.id)
            case .journal: next.journal = max(next.journal, line.id)
            case .refresh: next.refresh = max(next.refresh, line.id)
            }
        }
        return next
    }
}

extension InfluxStore {
    /// Up to `limit` lines logged after `cursor` and no earlier than
    /// `notBefore`, oldest first across the three logs, each log in its own
    /// order. A row line carries the row's copies as they are now.
    public func diagnosticLines(after cursor: DiagnosticsCursor, notBefore: Date, limit: Int) async throws -> [DiagnosticLine] {
        guard limit > 0 else { return [] }
        return try await writer.read { db in
            let rowEvents = try db.tableExists(RowEvent.databaseTableName)
                ? RowEvent.filter(Column("id") > cursor.row && Column("at") >= notBefore).order(Column("id")).limit(limit).fetchAll(db)
                : []
            let journal = try SyncJournalEntry.filter(Column("id") > cursor.journal && Column("at") >= notBefore)
                .order(Column("id")).limit(limit).fetchAll(db)
            let refreshes = try db.tableExists(RefreshEvent.databaseTableName)
                ? RefreshEvent.filter(Column("id") > cursor.refresh && Column("at") >= notBefore).order(Column("id")).limit(limit).fetchAll(db)
                : []

            // Merged by time, each log keeping its own order, so a line the
            // limit leaves out is never older than one it takes from the
            // same log, and the cursor can move past what was taken.
            let heads = [rowEvents.map(\.at), journal.map(\.at), refreshes.map(\.at)]
            var next = [0, 0, 0]
            var order: [(log: Int, index: Int)] = []
            while order.count < limit {
                var pick: Int?
                for log in 0..<3 where next[log] < heads[log].count {
                    if let current = pick, heads[current][next[current]] <= heads[log][next[log]] { continue }
                    pick = log
                }
                guard let log = pick else { break }
                order.append((log, next[log]))
                next[log] += 1
            }

            let takenRows = rowEvents.prefix(next[0])
            let mergeKeys = Array(Set(takenRows.map(\.mergeKey)))
            let items = try mergeKeys.isEmpty ? [] : Item.filter(mergeKeys.contains(Column("mergeKey")))
                .order(Column("fetchedAt"), Column("id")).fetchAll(db)
            let shown: [String: Int64] = try mergeKeys.isEmpty ? [:] : Dictionary(
                GRDB.Row.fetchAll(db, sql: "SELECT mergeKey, itemID FROM timelinePosition WHERE mergeKey IN (\(mergeKeys.map { _ in "?" }.joined(separator: ",")))",
                             arguments: StatementArguments(mergeKeys))
                    .compactMap { row -> (String, Int64)? in
                        guard let itemID: Int64 = row["itemID"] else { return nil }
                        return (row["mergeKey"], itemID)
                    },
                uniquingKeysWith: { first, _ in first }
            )
            let sourceIDs = Set(items.map(\.sourceID)).union(refreshes.prefix(next[2]).map(\.sourceID))
            let sources = try Dictionary(Source.fetchAll(db, keys: Array(sourceIDs)).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let copies = Dictionary(grouping: items, by: \.mergeKey).mapValues { copies in
                copies.map { item in
                    DiagnosticLine.Copy(item, source: sources[item.sourceID],
                                        shown: item.id != nil && item.id == shown[item.mergeKey])
                }
            }

            return order.map { log, index in
                switch log {
                case 0:
                    let event = rowEvents[index]
                    return DiagnosticLine(event, copies: copies[event.mergeKey] ?? [])
                case 1:
                    return DiagnosticLine(journal[index])
                default:
                    let refresh = refreshes[index]
                    return DiagnosticLine(refresh, source: sources[refresh.sourceID])
                }
            }
        }
    }
}
