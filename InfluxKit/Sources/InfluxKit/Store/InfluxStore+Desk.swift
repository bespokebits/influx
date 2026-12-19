import Foundation
import GRDB

/// A service the reader follows sources on, as the Desk's sidebar lists
/// them: one row each, however many accounts, feeds or lists it has
/// (ADR 0059).
public enum SourceService: String, CaseIterable, Sendable, Hashable, Identifiable {
    case bluesky
    case mastodon
    case rss
    case sammy

    public var id: String { rawValue }

    public init(_ kind: Source.Kind) {
        switch kind {
        case .blueskyFollowing, .blueskyFeed: self = .bluesky
        case .mastodonHome, .mastodonList: self = .mastodon
        case .rss: self = .rss
        case .sammyFeed: self = .sammy
        }
    }

    public var name: String {
        switch self {
        case .bluesky: "Bluesky"
        case .mastodon: "Mastodon"
        case .rss: "RSS"
        case .sammy: "Sammy"
        }
    }
}

/// What lies ahead of the reader's place in one view: the rows after its
/// last-read marker.
public struct AheadSummary: Sendable, Hashable {
    /// Every row ahead.
    public var total: Int
    /// The rows ahead that are posts.
    public var posts: Int
    /// The rows ahead that arrived late (`TimelineRow.isLate`).
    public var lateArrivals: Int
    /// Every article ahead, in timeline order, so Next goes on to the last
    /// of them. The rows of the view are read whole for the counts anyway.
    public var articles: [TimelineRow]
    /// Every article ahead, listed or not.
    public var articleCount: Int
    /// The time of the row the reader stopped at; nil before they have
    /// passed any.
    public var stoppedAt: Date?


    public static let none = AheadSummary(total: 0, posts: 0, lateArrivals: 0, articles: [], articleCount: 0, stoppedAt: nil)

    public init(total: Int, posts: Int, lateArrivals: Int, articles: [TimelineRow], articleCount: Int, stoppedAt: Date?) {
        self.total = total
        self.posts = posts
        self.lateArrivals = lateArrivals
        self.articles = articles
        self.articleCount = articleCount
        self.stoppedAt = stoppedAt
    }

    /// The rows of a view after its marker, in timeline order. A view with
    /// no marker opens at its newest rows, so nothing is ahead of it.
    public init(rows: [TimelineRow], marker: LastReadMarker?) {
        guard let marker, let first = ReadingPosition.firstRow(after: marker, in: rows) else {
            self = .none
            self.stoppedAt = marker?.sortDate
            return
        }
        let ahead = rows[first...]
        var articles: [TimelineRow] = []
        var articleCount = 0
        var late = 0
        for row in ahead {
            if row.kind == .article {
                articleCount += 1
                articles.append(row)
            }
            if row.isLate { late += 1 }
        }
        self.init(total: ahead.count, posts: ahead.count - articleCount, lateArrivals: late,
                  articles: articles, articleCount: articleCount, stoppedAt: marker.sortDate)
    }
}

/// The counts the Desk shows (ADR 0059): how many rows are ahead of the
/// reader's place in each view and from each service, and what is ahead in
/// the view on screen.
public struct DeskTally: Sendable, Hashable {
    /// Rows ahead of each view's own place: All and every saved view, by
    /// view ID. Bookmarks has no place, so no count.
    public var views: [String: Int]
    /// Rows ahead of the All view's place from each service the reader
    /// has a source on. A service with no sources isn't listed.
    public var services: [SourceService: Int]
    /// The colour of each listed service's dot: its first source's.
    public var serviceColors: [SourceService: Int]
    /// What lies ahead in the view on screen.
    public var ahead: AheadSummary

    public static let empty = DeskTally(views: [:], services: [:], serviceColors: [:], ahead: .none)

    public init(views: [String: Int], services: [SourceService: Int], serviceColors: [SourceService: Int], ahead: AheadSummary) {
        self.views = views
        self.services = services
        self.serviceColors = serviceColors
        self.ahead = ahead
    }

    /// The services listed, in the sidebar's order.
    public var listedServices: [SourceService] {
        SourceService.allCases.filter { services[$0] != nil }
    }
}

extension InfluxStore {
    /// The Desk's counts, with `viewID` as the view on screen.
    public func deskTally(showing viewID: String) async throws -> DeskTally {
        try await writer.read { db in try Self.deskTally(showing: viewID, db) }
    }

    /// The Desk's counts, delivered again after every write that changes
    /// them: a fetch, a filter, a view, or a reader's place moving.
    public func observeDeskTally(showing viewID: String) -> AsyncValueObservation<DeskTally> {
        ValueObservation
            .tracking { db in try Self.deskTally(showing: viewID, db) }
            .removeDuplicates()
            .values(in: writer, bufferingPolicy: .bufferingNewest(1))
    }

    static func deskTally(showing viewID: String, _ db: Database) throws -> DeskTally {
        let markers = Dictionary(try LastReadMarker.fetchAll(db).map { ($0.viewID, $0) }, uniquingKeysWith: { a, _ in a })
        let allRows = try rows(inView: SavedView.allID, db)
        let allMarker = markers[SavedView.allID]
        let allAhead = allMarker.flatMap { ReadingPosition.firstRow(after: $0, in: allRows) }

        var views: [String: Int] = [SavedView.allID: allAhead.map { allRows.count - $0 } ?? 0]
        var shownRows: [TimelineRow]? = viewID == SavedView.allID ? allRows : nil
        for view in try SavedView.fetchAll(db) {
            let viewRows = try rows(inView: view.id, db)
            if view.id == viewID { shownRows = viewRows }
            views[view.id] = markers[view.id]
                .flatMap { ReadingPosition.firstRow(after: $0, in: viewRows) }
                .map { viewRows.count - $0 } ?? 0
        }
        if shownRows == nil { shownRows = try rows(inView: viewID, db) }

        // Each service the reader has a source on, counted from the All
        // view's place by the source each row is shown from.
        let sources = try Source.order(Column("id")).fetchAll(db)
        var kinds: [String: SourceService] = [:]
        var services: [SourceService: Int] = [:]
        var colors: [SourceService: Int] = [:]
        for source in sources {
            let service = SourceService(source.kind)
            kinds[source.id] = service
            services[service] = 0
            if colors[service] == nil { colors[service] = source.colorIndex }
        }
        if let allAhead {
            for row in allRows[allAhead...] {
                if let service = kinds[row.sourceID] { services[service, default: 0] += 1 }
            }
        }
        return DeskTally(views: views, services: services, serviceColors: colors,
                         ahead: AheadSummary(rows: shownRows ?? [], marker: markers[viewID]))
    }
}
