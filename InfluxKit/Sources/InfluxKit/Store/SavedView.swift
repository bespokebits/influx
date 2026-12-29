import Foundation
import GRDB

/// A named timeline over chosen sources. The All view, every source,
/// isn't stored: it is always there and can't be changed, and its ID is
/// `SavedView.allID`. Bookmarks, every bookmarked post, is built in
/// the same way, as `SavedView.bookmarksID`. A Bluesky custom feed is a source like any other, so a
/// view can hold one.
public struct SavedView: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    /// The All view's ID, which its last-read marker is stored under.
    public static let allID = ReadingPosition.allViewID
    /// The Bookmarks view's ID. Saved views' IDs are UUIDs, so it can't
    /// clash with one.
    public static let bookmarksID = "bookmarks"

    /// Whether `id` names a view that is always there and isn't stored:
    /// All, Bookmarks, or a service's or one source's timeline.
    public static func isBuiltIn(_ id: String) -> Bool {
        switch Scope(viewID: id) {
        case .saved: false
        default: true
        }
    }

    /// The timeline of one service's sources, as the sidebar's service row
    /// opens it.
    public static func serviceViewID(_ service: SourceService) -> String {
        servicePrefix + service.rawValue
    }

    /// The timeline of one source, as the sidebar's feed row opens it.
    public static func sourceViewID(_ sourceID: String) -> String {
        sourcePrefix + sourceID
    }

    private static let servicePrefix = "service:"
    private static let sourcePrefix = "source:"

    /// What a view ID shows.
    public enum Scope: Sendable, Hashable {
        case all
        case bookmarks
        case service(SourceService)
        case source(String)
        case saved(String)

        public init(viewID: String) {
            if viewID == SavedView.allID {
                self = .all
            } else if viewID == SavedView.bookmarksID {
                self = .bookmarks
            } else if viewID.hasPrefix(SavedView.servicePrefix),
                      let service = SourceService(rawValue: String(viewID.dropFirst(SavedView.servicePrefix.count))) {
                self = .service(service)
            } else if viewID.hasPrefix(SavedView.sourcePrefix), viewID.count > SavedView.sourcePrefix.count {
                self = .source(String(viewID.dropFirst(SavedView.sourcePrefix.count)))
            } else {
                self = .saved(viewID)
            }
        }

        /// Whether it is a slice of All: a service's or one source's
        /// timeline. It uses All's filters and opens at the newest row.
        public var isSliceOfAll: Bool {
            switch self {
            case .service, .source: true
            default: false
            }
        }
    }

    /// Stable across devices, so its marker and filters sync with it.
    public var id: String
    public var name: String
    /// The sources it shows. A source removed later just drops out.
    public var sourceIDs: [String]
    /// Its place in the view list, smallest first.
    public var sortIndex: Int
    public var updatedAt: Date

    public init(id: String = UUID().uuidString, name: String, sourceIDs: [String], sortIndex: Int, updatedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.sourceIDs = sourceIDs
        self.sortIndex = sortIndex
        self.updatedAt = updatedAt
    }

    public static let databaseTableName = "savedView"
}

/// A keyword, regular expression or author whose matching rows are hidden, in
/// every view or in one. See `TimelineFilter` for how each matches.
public struct ContentFilter: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public enum Match: String, Codable, Sendable, CaseIterable {
        /// A word or phrase, ignoring case and accents.
        case keyword
        /// A regular expression, ignoring case.
        case regex
        /// A post's author, by handle: what muting or blocking someone
        /// adds (ADR 0064).
        case author
    }

    /// Stable across devices, so it syncs.
    public var id: String
    public var pattern: String
    public var match: Match
    /// The one view it applies to (a saved view, or `SavedView.allID` for
    /// the All view alone); nil for every view.
    public var viewID: String?
    /// Switched off, it hides nothing but is kept.
    public var isEnabled: Bool
    public var updatedAt: Date

    public init(id: String = UUID().uuidString, pattern: String, match: Match, viewID: String? = nil,
                isEnabled: Bool = true, updatedAt: Date = Date()) {
        self.id = id
        self.pattern = pattern
        self.match = match
        self.viewID = viewID
        self.isEnabled = isEnabled
        self.updatedAt = updatedAt
    }

    public static let databaseTableName = "contentFilter"

    /// Whether it applies in the view `viewID`. A service's or one
    /// source's timeline is a slice of All, so All's filters apply there
    /// too.
    public func applies(in viewID: String) -> Bool {
        if self.viewID == nil || self.viewID == viewID { return true }
        return self.viewID == SavedView.allID && SavedView.Scope(viewID: viewID).isSliceOfAll
    }

    /// Whether the pattern can be saved: not blank, and for a regular
    /// expression, one that compiles.
    public var isValid: Bool {
        switch match {
        case .keyword, .author: !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .regex: TimelineFilter.expression(pattern) != nil
        }
    }
}
