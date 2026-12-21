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

        // Each service and each source, counted along its own timeline's
        // rows: a post that several sources carry shows in each of their
        // timelines, though All shows one copy. The count runs from the
        // slice's own place once the reader has opened it, and from All's
        // until then.
        let sources = try Source.fetchAll(db).sorted { ($0.title.localizedLowercase, $0.id) < ($1.title.localizedLowercase, $1.id) }
        var services: [SourceService: Int] = [:]
        var colors: [SourceService: Int] = [:]
        var entries: [SourceService: [DeskTally.Entry]] = [:]
        var perSource: [String: Int] = [:]
        for source in sources.sorted(by: { $0.id < $1.id }) {
            let service = SourceService(source.kind)
            if colors[service] == nil { colors[service] = source.colorIndex }
        }
        func count(_ viewID: String) throws -> Int {
            guard let marker = markers[viewID] ?? allMarker else { return 0 }
            let slice = try rows(inView: viewID, db)
            return ReadingPosition.firstRow(after: marker, in: slice).map { slice.count - $0 } ?? 0
        }
        for source in sources {
            let service = SourceService(source.kind)
            entries[service, default: []].append(DeskTally.Entry(id: source.id, title: source.title, colorIndex: source.colorIndex))
            perSource[source.id] = try count(SavedView.sourceViewID(source.id))
        }
        for service in entries.keys {
            services[service] = try count(SavedView.serviceViewID(service))
        }
        return DeskTally(views: views, services: services, serviceColors: colors, serviceSources: entries, sources: perSource)
    }
}
