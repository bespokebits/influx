import Foundation
import GRDB
import SettingsDocument

public enum ViewSettingsError: Error {
    case invalidDocument, tooLarge, changedSinceReview
}

/// The file describes new views, never rows to update. A filter's position
/// in the document determines its scope, so it cannot name another local view.
private struct ViewDocument: Codable {
    struct Filter: Codable, Hashable {
        let pattern: String
        let match: ContentFilter.Match
        let enabled: Bool

        init(_ filter: ContentFilter) {
            pattern = filter.pattern
            match = filter.match
            enabled = filter.isEnabled
        }

        func make(viewID: String?) -> ContentFilter {
            ContentFilter(pattern: pattern, match: match, viewID: viewID, isEnabled: enabled)
        }
    }

    struct View: Codable {
        let name: String
        let sources: [String]
        let filters: [Filter]
    }

    struct Settings: Codable {
        let views: [View]
        let everyView: [Filter]
        let all: [Filter]
        let bookmarks: [Filter]
    }

    let format: String
    let app: String
    let module: String
    let settings: Settings
    let secrets: [String]

    // A stable source ID can itself contain a private URL or an account
    // name. A digest permits local matching without shipping the address.
    static func reference(_ id: String) -> String {
        RecordNameHash.hex("influx.views/1:\(id)".utf8)
    }

    static func decode(_ text: String) throws -> Self {
        guard text.utf8.count <= 1_048_576 else { throw ViewSettingsError.tooLarge }
        let contract = SettingsContract<Settings>(
            app: "influx", module: "views", secretNames: [], maximumBytes: 1_048_576
        ) { _ in }
        guard let settings = try? contract.read(Data(text.utf8)) else {
            throw ViewSettingsError.invalidDocument
        }
        // Keep view limits and error classification in the app.
        let document = Self(format: "bespokebits.settings/1", app: "influx", module: "views",
                            settings: settings, secrets: [])
        try document.validate()
        return document
    }

    func validate() throws {
        guard format == "bespokebits.settings/1", app == "influx", module == "views",
              secrets.isEmpty else { throw ViewSettingsError.invalidDocument }
        let filters = settings.everyView + settings.all + settings.bookmarks + settings.views.flatMap(\.filters)
        guard settings.views.count <= 256, filters.count <= 1_024,
              settings.views.reduce(0, { $0 + $1.sources.count }) <= 8_192 else {
            throw ViewSettingsError.tooLarge
        }
        for view in settings.views {
            guard !view.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  view.name.utf8.count <= 512, !view.name.contains("\0"),
                  Set(view.sources).count == view.sources.count,
                  view.sources.allSatisfy({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil })
            else { throw ViewSettingsError.invalidDocument }
        }
        for filter in filters {
            guard filter.pattern.utf8.count <= 4_096, !filter.pattern.contains("\0"),
                  filter.make(viewID: nil).isValid else { throw ViewSettingsError.invalidDocument }
        }
    }
}

private struct ViewState: Equatable {
    let views: [SavedView]
    let filters: [ContentFilter]
    let sources: [String: String]

    init(_ db: Database) throws {
        views = try SavedView.order(Column("sortIndex"), Column("name"), Column("id")).fetchAll(db)
        filters = try ContentFilter.order(Column("pattern"), Column("id")).fetchAll(db)
        var titles: [String: String] = [:]
        for source in try Source.fetchAll(db) {
            guard titles.updateValue(source.title, forKey: source.id) == nil else {
                throw ViewSettingsError.invalidDocument
            }
        }
        sources = titles
    }

    func export() throws -> String {
        var groups = Dictionary(grouping: filters, by: \.viewID)
        func take(_ id: String?) -> [ViewDocument.Filter] {
            (groups.removeValue(forKey: id) ?? []).map(ViewDocument.Filter.init)
        }
        let copies = views.map {
            ViewDocument.View(name: $0.name, sources: Set($0.sourceIDs).map(ViewDocument.reference).sorted(),
                              filters: take($0.id))
        }
        let settings = ViewDocument.Settings(views: copies, everyView: take(nil), all: take(SavedView.allID),
                                             bookmarks: take(SavedView.bookmarksID))
        // A filter whose parent has not synced yet must never become global.
        guard groups.isEmpty else { throw ViewSettingsError.invalidDocument }
        let document = ViewDocument(format: "bespokebits.settings/1", app: "influx", module: "views",
                                    settings: settings, secrets: [])
        try document.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(document)
        guard bytes.count <= 1_048_576 else { throw ViewSettingsError.tooLarge }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// A review is tied to the exact store snapshot that supplied the matches.
/// Callers cannot substitute a second document or choose persistence IDs.
public struct ViewSettingsReview: Sendable {
    public struct Addition: Sendable, Identifiable {
        fileprivate let view: SavedView
        public var id: String { view.id }
        public var name: String { view.name }
        public let sourceTitles: [String]
        public let missing: Int
    }

    public let views: [Addition]
    public let filters: [ContentFilter]
    public var isEmpty: Bool { views.isEmpty && filters.isEmpty }
    fileprivate let store: InfluxStore
    fileprivate let before: ViewState

    fileprivate init(store: InfluxStore, before: ViewState, settings: ViewDocument.Settings) throws {
        self.store = store
        self.before = before
        let matches = Dictionary(uniqueKeysWithValues: before.sources.keys.map { (ViewDocument.reference($0), $0) })
        let last = before.views.map(\.sortIndex).max() ?? -1
        guard last < Int.max - settings.views.count else { throw ViewSettingsError.invalidDocument }
        var additions: [Addition] = []
        var newFilters: [ContentFilter] = []
        var names = Set(before.views.map(\.name) + ["All", "Bookmarks"])
        for (index, source) in settings.views.enumerated() {
            let ids = source.sources.compactMap { matches[$0] }.sorted()
            var name = source.name
            var suffix = 2
            while !names.insert(name).inserted {
                name = "\(source.name) (\(suffix))"
                suffix += 1
            }
            guard name.utf8.count <= 512 else { throw ViewSettingsError.tooLarge }
            let view = SavedView(name: name, sourceIDs: ids, sortIndex: last + index + 1)
            additions.append(Addition(view: view, sourceTitles: ids.compactMap { before.sources[$0] }.sorted(),
                                      missing: source.sources.count - ids.count))
            newFilters += source.filters.map { $0.make(viewID: view.id) }
        }
        // Repeating a transfer should not stack identical global filters.
        func append(_ incoming: [ViewDocument.Filter], to id: String?) {
            var known = Set(before.filters.filter { $0.viewID == id }.map(ViewDocument.Filter.init))
            for filter in incoming where known.insert(filter).inserted {
                newFilters.append(filter.make(viewID: id))
            }
        }
        append(settings.everyView, to: nil)
        append(settings.all, to: SavedView.allID)
        append(settings.bookmarks, to: SavedView.bookmarksID)
        views = additions
        filters = newFilters
    }
}

extension InfluxStore {
    public func exportViewSettings() async throws -> String {
        let snapshot = try await writer.read { db in try ViewState(db) }
        return try snapshot.export()
    }

    public func reviewViewSettings(_ text: String) async throws -> ViewSettingsReview {
        let document = try ViewDocument.decode(text)
        let snapshot = try await writer.read { db in try ViewState(db) }
        return try ViewSettingsReview(store: self, before: snapshot, settings: document.settings)
    }

    public func applyViewSettings(_ review: ViewSettingsReview) async throws {
        guard review.store === self else { throw ViewSettingsError.changedSinceReview }
        try await writer.write { db in
            guard try ViewState(db) == review.before else { throw ViewSettingsError.changedSinceReview }
            let now = Date()
            for addition in review.views {
                try addition.view.insert(db)
                try SyncLog.recordChange(db, .savedView, key: addition.id, at: now)
            }
            for filter in review.filters {
                try filter.insert(db)
                try SyncLog.recordChange(db, .contentFilter, key: filter.id, at: now)
            }
        }
    }
}
