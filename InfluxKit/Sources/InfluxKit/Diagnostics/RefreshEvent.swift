import Foundation
import GRDB

// The refresh log (ADR 0044): each refresh of each source and what it came
// to. Row Details shows where a row sits and which copies it has, but not
// whether a source fetched at all, so a post that only one feed delivered
// could not tell a slow feed from one that never answered. It is kept only
// while the device shares its diagnostics, for 2 days, and never synced.

/// One refresh of one source.
public struct RefreshEvent: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    /// What kind of refresh it was.
    public enum Direction: String, Codable, Sendable, CaseIterable {
        /// A fetch of the source's newer items.
        case newer
        /// A page of older items.
        case older
        /// Items a stream sent.
        case stream
        /// A page fetched outside a refresh, such as a new feed's first.
        case page
    }

    public var id: Int64?
    /// When it ended, on this device's clock.
    public var at: Date
    public var startedAt: Date
    public var sourceID: String
    public var direction: Direction
    /// `fetched`, `waiting`, `reachedOldest`, `failed`, `cancelled`,
    /// `alreadyRefreshing`, `busy` or `notFetchedYet`.
    public var outcome: String
    public var newItems: Int?
    /// Until when the source asked to wait (`waiting`).
    public var until: Date?
    /// The failure (`failed`).
    public var detail: String?

    public static let databaseTableName = "refreshEvent"

    public init(id: Int64? = nil, at: Date, startedAt: Date, sourceID: String, direction: Direction, outcome: String,
                newItems: Int? = nil, until: Date? = nil, detail: String? = nil) {
        self.id = id
        self.at = at
        self.startedAt = startedAt
        self.sourceID = sourceID
        self.direction = direction
        self.outcome = outcome
        self.newItems = newItems
        self.until = until
        self.detail = detail
    }

    /// The event for a refresh's outcome.
    init(_ outcome: Refresher.Outcome, sourceID: String, direction: Direction, startedAt: Date, at: Date) {
        self.init(at: at, startedAt: startedAt, sourceID: sourceID, direction: direction, outcome: "")
        switch outcome {
        case let .fetched(newItems), let .partly(newItems):
            self.outcome = "fetched"
            self.newItems = newItems
        case let .waiting(until):
            self.outcome = "waiting"
            self.until = until
        case .reachedOldest:
            self.outcome = "reachedOldest"
        case let .failed(error):
            self.outcome = "failed"
            detail = String(String(describing: error).prefix(RefreshLog.detailLength))
        case .cancelled:
            self.outcome = "cancelled"
        case .alreadyRefreshing:
            self.outcome = "alreadyRefreshing"
        }
    }

    /// The event for a stream's outcome.
    init(_ outcome: Refresher.StreamedOutcome, sourceID: String, startedAt: Date, at: Date) {
        self.init(at: at, startedAt: startedAt, sourceID: sourceID, direction: .stream, outcome: "")
        switch outcome {
        case let .stored(newItems):
            self.outcome = "fetched"
            self.newItems = newItems
        case .busy:
            self.outcome = "busy"
        case .notFetchedYet:
            self.outcome = "notFetchedYet"
        }
    }
}

enum RefreshLog {
    /// How long an event is kept.
    static let keptFor: TimeInterval = 2 * 86_400
    /// Old events go once in this many writes, not on every one.
    static let pruneEvery: Int64 = 200
    /// The longest failure kept.
    static let detailLength = 1_000
}

extension InfluxStore {
    /// Whether refreshes are written to the refresh log. On only while the
    /// device shares its diagnostics; switching it off deletes the log.
    public var keepsRefreshes: Bool {
        get { keepsRefreshLog.withLock { $0 } }
        set { keepsRefreshLog.withLock { $0 = newValue } }
    }

    /// Adds a refresh to the log while it is kept. Never fails: a log that
    /// can't be written must not stop what it describes.
    func noteRefresh(_ event: RefreshEvent) async {
        guard keepsRefreshes else { return }
        _ = try? await writer.write { [self] db in
            // Asked again inside the write: Stop Sharing switches the log off
            // before its delete is queued, so an event that arrives after the
            // delete finds it off and is not written.
            guard keepsRefreshes, try db.tableExists(RefreshEvent.databaseTableName) else { return }
            try event.insert(db)
            let id = db.lastInsertedRowID
            guard id % RefreshLog.pruneEvery == 0 else { return }
            try db.execute(sql: "DELETE FROM refreshEvent WHERE at < ?", arguments: [event.at.addingTimeInterval(-RefreshLog.keptFor)])
        }
    }

    /// Deletes the whole refresh log, as when the device stops sharing.
    public func clearRefreshLog() async {
        _ = try? await writer.write { db in
            guard try db.tableExists(RefreshEvent.databaseTableName) else { return }
            try db.execute(sql: "DELETE FROM refreshEvent")
        }
    }

    /// The refreshes logged since `start`, oldest first.
    public func refreshEvents(since start: Date) async throws -> [RefreshEvent] {
        try await writer.read { db in
            try RefreshEvent.filter(Column("at") >= start).order(Column("id")).fetchAll(db)
        }
    }
}
