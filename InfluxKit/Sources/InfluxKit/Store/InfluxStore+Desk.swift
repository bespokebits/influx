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

/// The counts the Desk's sidebar shows (ADR 0059): how many rows are ahead
/// of the reader's place in each view and from each service.
public struct DeskTally: Sendable, Hashable {
    /// Rows ahead of each view's own place: All and every saved view, by
    /// view ID. Bookmarks has no place, so no count.
    public var views: [String: Int]
    /// Rows ahead of the All view's place from each service the reader
    /// has a source on. A service with no sources isn't listed.
    public var services: [SourceService: Int]
    /// The colour of each listed service's dot: its first source's.
    public var serviceColors: [SourceService: Int]

    public static let empty = DeskTally(views: [:], services: [:], serviceColors: [:])

    public init(views: [String: Int], services: [SourceService: Int], serviceColors: [SourceService: Int]) {
        self.views = views
        self.services = services
        self.serviceColors = serviceColors
    }

    /// The services listed, in the sidebar's order.
    public var listedServices: [SourceService] {
        SourceService.allCases.filter { services[$0] != nil }
    }
}

extension InfluxStore {
    /// The Desk's counts.
    public func deskTally() async throws -> DeskTally {
        try await writer.read { db in try Self.deskTally(db) }
    }

    /// The Desk's counts, delivered again after every write that changes
    /// them: a fetch, a filter, a view, or a reader's place moving.
    public func observeDeskTally() -> AsyncValueObservation<DeskTally> {
        ValueObservation
            .tracking { db in try Self.deskTally(db) }
            .removeDuplicates()
            .values(in: writer, bufferingPolicy: .bufferingNewest(1))
    }

    static func deskTally(_ db: Database) throws -> DeskTally {
        let markers = Dictionary(try LastReadMarker.fetchAll(db).map { ($0.viewID, $0) }, uniquingKeysWith: { a, _ in a })
        let allRows = try rows(inView: SavedView.allID, db)
        let allMarker = markers[SavedView.allID]
        let allAhead = allMarker.flatMap { ReadingPosition.firstRow(after: $0, in: allRows) }

        var views: [String: Int] = [SavedView.allID: allAhead.map { allRows.count - $0 } ?? 0]
        for view in try SavedView.fetchAll(db) {
            let viewRows = try rows(inView: view.id, db)
            views[view.id] = markers[view.id]
                .flatMap { ReadingPosition.firstRow(after: $0, in: viewRows) }
                .map { viewRows.count - $0 } ?? 0
        }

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
        return DeskTally(views: views, services: services, serviceColors: colors)
    }
}
