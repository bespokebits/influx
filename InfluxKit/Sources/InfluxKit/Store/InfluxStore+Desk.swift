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
/// of the reader's place in each view, each service and each source.
public struct DeskTally: Sendable, Hashable {
    /// Rows ahead of each view's own place: All and every saved view, by
    /// view ID. Bookmarks has no place, so no count.
    public var views: [String: Int]
    /// Rows ahead from each service the reader has a source on: from the
    /// service's own timeline's place once the reader has opened it, and
    /// until then from the All view's place. A service with no sources
    /// isn't listed.
    public var services: [SourceService: Int]
    /// The colour of each listed service's dot: its first source's.
    public var serviceColors: [SourceService: Int]
    /// Each service's sources, in the sidebar's order, for its list of
    /// feeds.
    public var serviceSources: [SourceService: [Entry]]
    /// Rows ahead from each source, by source ID, counted as `services`
    /// is, from the source's own timeline's place or the All view's.
    public var sources: [String: Int]

    /// One source as the sidebar lists it.
    public struct Entry: Sendable, Hashable, Identifiable {
        public var id: String
        public var title: String
        public var colorIndex: Int

        public init(id: String, title: String, colorIndex: Int) {
            self.id = id
            self.title = title
            self.colorIndex = colorIndex
        }
    }

    public static let empty = DeskTally(views: [:], services: [:], serviceColors: [:])

    public init(views: [String: Int], services: [SourceService: Int], serviceColors: [SourceService: Int],
                serviceSources: [SourceService: [Entry]] = [:], sources: [String: Int] = [:]) {
        self.views = views
        self.services = services
        self.serviceColors = serviceColors
        self.serviceSources = serviceSources
        self.sources = sources
    }

    /// The services listed, in the sidebar's order.
    public var listedServices: [SourceService] {
        SourceService.allCases.filter { services[$0] != nil }
    }

    /// The count ahead the sidebar shows beside `viewID`: a view, a
    /// service's timeline or one source's. Nil for Bookmarks.
    public func ahead(in viewID: String) -> Int? {
        switch SavedView.Scope(viewID: viewID) {
        case .bookmarks: nil
        case let .service(service): services[service]
        case let .source(sourceID): sources[sourceID]
        case .all, .saved: views[viewID]
        }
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
            .tracking(region: TimelineRegion(), LastReadMarker.all()) { db in try Self.deskTally(db) }
            .removeDuplicates()
            .values(in: writer, bufferingPolicy: .bufferingNewest(1))
    }

    static func deskTally(_ db: Database) throws -> DeskTally {
        let markers = Dictionary(try LastReadMarker.fetchAll(db).map { ($0.viewID, $0) }, uniquingKeysWith: { a, _ in a })
        let allMarker = markers[SavedView.allID]
        let saved = try SavedView.fetchAll(db)
        let sources = try Source.fetchAll(db).sorted { ($0.title.localizedLowercase, $0.id) < ($1.title.localizedLowercase, $1.id) }
        let filters = try ContentFilter.filter(Column("isEnabled") == true).fetchAll(db)
        var counts: [String: Int] = [:]
        var targets: [String: [(view: String, marker: LastReadMarker)]] = [:]
        var matchers: [String: ([String?]) -> Bool] = [:]
        var start: Date?

        func include(_ viewID: String, sources: [String], after marker: LastReadMarker?) {
            counts[viewID] = 0
            guard let marker, !sources.isEmpty else { return }
            let applicable = filters.filter { $0.applies(in: viewID) }
            if !applicable.isEmpty {
                matchers[viewID] = TimelineFilter(applicable).matcher()
            }
            for source in sources { targets[source, default: []].append((viewID, marker)) }
            start = min(start ?? marker.sortDate, marker.sortDate)
        }

        include(SavedView.allID, sources: sources.map(\.id), after: allMarker)
        for view in saved { include(view.id, sources: view.sourceIDs, after: markers[view.id]) }
        for source in sources {
            let id = SavedView.sourceViewID(source.id)
            include(id, sources: [source.id], after: markers[id] ?? allMarker)
        }
        for (service, members) in Dictionary(grouping: sources, by: { SourceService($0.kind) }) {
            let id = SavedView.serviceViewID(service)
            include(id, sources: members.map(\.id), after: markers[id] ?? allMarker)
        }

        // Walk the positions once. With filters, visit the copies of each
        // position in display order, taking the first in each view even
        // when its text hides it. Without filters no text or ranking is needed.
        if let start {
            let text: SQL = matchers.isEmpty ? "" : """
                , substr(item.title, 1, \(TimelineRow.titleLimit + 1)) AS title,
                  substr(item.body, 1, \(TimelineRow.bodyLimit + 1)) AS body,
                  json_extract(item.linkCard, '$.title') AS cardTitle,
                  json_extract(item.quote, '$.body') AS quoteBody
                """
            let source: SQL = matchers.isEmpty ? "" : "JOIN source ON source.id = item.sourceID"
            let order: SQL = matchers.isEmpty ? "" : ", \(copyOrder)"
            let rows = try Row.fetchCursor(db, SQLRequest<Row>(literal: """
                SELECT p.rowid AS positionID, p.sortDate, p.mergeKey, item.sourceID \(text)
                FROM timelinePosition p CROSS JOIN item ON item.mergeKey = p.mergeKey
                \(source)
                WHERE p.sortDate >= \(start.addingTimeInterval(-1)) AND item.onlyInBookmarks = 0
                ORDER BY p.sortDate, p.mergeKey \(order)
                """))
            var last: [String: Int64] = [:]
            while let row = try rows.next() {
                guard let views = targets[row["sourceID"]] else { continue }
                let position: Int64 = row["positionID"]
                let date: Date = row["sortDate"]
                let key: String = row["mergeKey"]
                var fields: [String?]?
                for (view, marker) in views where last[view] != position {
                    last[view] = position
                    guard date > marker.sortDate || (date == marker.sortDate && marker.mergeKey.utf8.lexicographicallyPrecedes(key.utf8)) else { continue }
                    if let hides = matchers[view] {
                        if fields == nil {
                            let title: String? = row["title"]
                            fields = [title.map { TimelineRow.line($0, limit: TimelineRow.titleLimit) },
                                      TimelineRow.bounded(row["body"], []).0, row["cardTitle"], row["quoteBody"]]
                        }
                        if let fields, hides(fields) { continue }
                    }
                    counts[view, default: 0] += 1
                }
            }
        }
        var views = [SavedView.allID: counts[SavedView.allID, default: 0]]
        for view in saved { views[view.id] = counts[view.id] }

        // Each service and each source, counted along its own timeline's
        // rows: a post that several sources carry shows in each of their
        // timelines, though All shows one copy. The count runs from the
        // slice's own place once the reader has opened it, and from All's
        // until then.
        var services: [SourceService: Int] = [:]
        var colors: [SourceService: Int] = [:]
        var entries: [SourceService: [DeskTally.Entry]] = [:]
        var perSource: [String: Int] = [:]
        for source in sources.sorted(by: { $0.id < $1.id }) {
            let service = SourceService(source.kind)
            if colors[service] == nil { colors[service] = source.colorIndex }
        }
        for source in sources {
            let service = SourceService(source.kind)
            entries[service, default: []].append(DeskTally.Entry(id: source.id, title: source.title, colorIndex: source.colorIndex))
            let viewID = SavedView.sourceViewID(source.id)
            perSource[source.id] = counts[viewID]
        }
        for service in entries.keys {
            let viewID = SavedView.serviceViewID(service)
            services[service] = counts[viewID]
        }
        return DeskTally(views: views, services: services, serviceColors: colors, serviceSources: entries, sources: perSource)
    }
}
