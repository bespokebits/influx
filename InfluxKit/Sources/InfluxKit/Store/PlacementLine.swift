import Foundation
import GRDB
import Synchronization

/// A timeline that is on a screen, as the store knows it: the view it
/// shows and the last row the reader can see there. A new row that would
/// land at or above that row goes directly below it instead (ADR 0041), so
/// nothing arrives above the viewport or between two rows on screen.
///
/// InfluxKit has no UI, so the timeline says what it shows: `show(downTo:)`
/// whenever its last row on screen changes, and `close()` when it leaves
/// the screen for good. It is kept in memory only, and goes with the
/// timeline that holds it.
public final class TimelineOnScreen: Sendable {
    private let viewID: String
    private let timelines: OnScreenTimelines

    init(viewID: String, timelines: OnScreenTimelines) {
        self.viewID = viewID
        self.timelines = timelines
    }

    /// Says that the last row with any part on the screen is the one at
    /// `position` (`TimelineRow.sortDate`); nil when no row is shown.
    public func show(downTo position: Date?) {
        timelines.set(position.map { ScreenBottom(viewID: viewID, position: $0) }, for: ObjectIdentifier(self))
    }

    /// The timeline has left the screen.
    public func close() {
        timelines.set(nil, for: ObjectIdentifier(self))
    }

    deinit {
        timelines.set(nil, for: ObjectIdentifier(self))
    }
}

/// The last row on screen in one view.
struct ScreenBottom: Sendable, Hashable {
    var viewID: String
    var position: Date
}

/// What every timeline on a screen shows last, for one store.
final class OnScreenTimelines: Sendable {
    private let shown = Mutex<[ObjectIdentifier: ScreenBottom]>([:])

    func set(_ bottom: ScreenBottom?, for timeline: ObjectIdentifier) {
        shown.withLock { $0[timeline] = bottom }
    }

    var bottoms: [ScreenBottom] {
        shown.withLock { Array($0.values) }
    }
}

/// Where the rows of one stored page may go (ADR 0041). A new row is placed
/// by its own time unless that is at or above its line, and then directly
/// below the line.
///
/// A row's line is the furthest along of three things, over every view
/// that shows the row: the view's last-read marker (what the reader has
/// read), its reading place when that row is stored here (where the view
/// opens), and the last row on a screen showing the view now. The views
/// that show a row are All, each saved view that includes its source, and
/// Bookmarks when it arrives bookmarked. A view that doesn't show the row
/// never holds it down.
///
/// It is read once for a page: the markers, the places and the saved
/// views, none of which grows with the timeline.
struct PlacementLine {
    /// One view's furthest point, and which of the three it is.
    struct Bound: Sendable, Hashable {
        enum Kind: String, Sendable {
            /// The view's last-read marker.
            case marker
            /// The view's reading place.
            case place
            /// The last row on a screen that shows the view.
            case screen
        }

        var viewID: String
        var kind: Kind
        var date: Date
    }

    /// The furthest of each view's marker, place and last row on screen.
    private let furthest: [String: Bound]
    /// The sources of each saved view that has such a point.
    private let views: [(id: String, sourceIDs: Set<String>)]
    /// The merge keys among the page's that have Influx's own bookmark.
    private let ownBookmarks: Set<String>
    private let sourceKinds: [String: Source.Kind]
    /// Each source's line, once worked out; nil inside for none.
    private var lines: [String: Bound?] = [:]
    /// The last position given directly below each line, so the rows held
    /// there go a millisecond apart, in the order they are placed.
    private var lastBelow: [Date: Date] = [:]
    /// For each feed in the page, the latest own time among the articles
    /// it gave this device before the page: what a re-listed article is
    /// told by (`isRelisted`).
    private let newestArticles: [String: Date]

    /// How much older than an article its feed already gave this device an
    /// article must be to count as listed again, not late. Wide enough for
    /// feeds that date an article by its day, or by when it was written.
    static let relistedAfter: TimeInterval = 12 * 3_600

    /// With `screenOnly`, the line is only the last row on each screen,
    /// and no article counts as listed again: the guard that holds an
    /// article Influx Sync stored moments ago below the screen (ADR 0045),
    /// which neither the reader's markers nor places hold.
    init(_ db: Database, onScreen: [ScreenBottom], placing items: [Item], sourceKinds: [String: Source.Kind],
         screenOnly: Bool = false) throws {
        var furthest: [String: Bound] = [:]
        func reach(_ viewID: String, _ position: Date, _ kind: Bound.Kind) {
            if let held = furthest[viewID], held.date >= position { return }
            furthest[viewID] = Bound(viewID: viewID, kind: kind, date: position)
        }
        if !screenOnly {
            // A marker always carries this store's date for its row.
            for row in try Row.fetchAll(db, sql: "SELECT viewID, sortDate FROM lastReadMarker") {
                reach(row["viewID"], row["sortDate"], .marker)
            }
            // A marker and its agreed position can arrive together before
            // its post. A truly unseen post in the same catch-up page must
            // land beyond it. Known posts bypass this line in insert.
            if items.contains(where: { $0.kind == .post }), try SyncServiceLog.isOn(db) {
                for row in try Row.fetchAll(db, sql: """
                    SELECT m.viewID, p.sortDate FROM pendingLastReadMarker m
                    JOIN pendingTimelinePosition p ON p.mergeKey = m.mergeKey
                    WHERE p.sortDate = m.sortDate
                    """) {
                    reach(row["viewID"], row["sortDate"], .marker)
                }
            }
            // A place whose row isn't here names somewhere this device hasn't
            // caught up to: the rows on the way to it keep their own times.
            for row in try Row.fetchAll(db, sql: """
                SELECT readingPlace.viewID, timelinePosition.sortDate FROM readingPlace
                JOIN timelinePosition ON timelinePosition.mergeKey = readingPlace.mergeKey
                """) {
                reach(row["viewID"], row["sortDate"], .place)
            }
        }
        for bottom in onScreen {
            reach(bottom.viewID, bottom.position, .screen)
        }
        self.furthest = furthest
        self.sourceKinds = sourceKinds
        guard !furthest.isEmpty else {
            views = []
            ownBookmarks = []
            newestArticles = [:]
            return
        }
        let feeds = screenOnly ? [] : Array(Set(items.map(\.sourceID).filter { sourceKinds[$0] == .rss }))
        var newestArticles: [String: Date] = [:]
        if !feeds.isEmpty {
            // Each article's own time, never later than its fetch, as
            // `Item.placement` has it, so a feed dated in the future
            // doesn't make every later article look old.
            for row in try Row.fetchAll(db, SQLRequest<Row>(literal: """
                SELECT sourceID, MAX(MIN(publishedAt, fetchedAt)) AS newest FROM item
                WHERE sourceID IN \(feeds) AND kind = \(Item.Kind.article.rawValue)
                GROUP BY sourceID
                """)) {
                if let newest: Date = row["newest"] { newestArticles[row["sourceID"]] = newest }
            }
        }
        self.newestArticles = newestArticles
        var views = try SavedView.fetchAll(db).filter { furthest[$0.id] != nil }.map { ($0.id, Set($0.sourceIDs)) }
        // A service's or one source's timeline holds new rows below its
        // own place too.
        for viewID in furthest.keys {
            switch SavedView.Scope(viewID: viewID) {
            case let .service(service):
                views.append((viewID, Set(sourceKinds.filter { SourceService($0.value) == service }.keys)))
            case let .source(sourceID):
                views.append((viewID, [sourceID]))
            default:
                break
            }
        }
        self.views = views
        if furthest[SavedView.bookmarksID] != nil {
            ownBookmarks = try Set(String.fetchAll(db, SQLRequest<String>(literal: """
                SELECT mergeKey FROM articleBookmark WHERE isBookmarked = 1 AND mergeKey IN \(Array(Set(items.map(\.mergeKey))))
                """)))
        } else {
            ownBookmarks = []
        }
    }

    /// Where a new row would go, and the line it goes below when that is
    /// not its own time. `line` is the row's line whether or not it held
    /// the row, for the row's history (`RowEvent`). `relisted` says the
    /// line would have held the row, but it is an article its feed listed
    /// again (`isRelisted`), so it went by its own time.
    struct Position {
        var date: Date
        var below: Date?
        var line: Bound?
        var relisted = false
    }

    /// Where a new row shown from `item` goes: its own time (or `ownDate`,
    /// when a parent is nudged ahead of an already-stored reply), or directly
    /// below its line when that is later, unless its feed listed it again.
    mutating func position(of item: Item, at ownDate: Date? = nil) -> Position {
        let own = ownDate ?? item.placement
        guard let bound = line(of: item) else { return Position(date: own) }
        let line = bound.date
        let below = (lastBelow[line] ?? line).addingTimeInterval(0.001)
        guard own < below else { return Position(date: own, line: bound) }
        if isRelisted(item) { return Position(date: own, line: bound, relisted: true) }
        return Position(date: below, below: line, line: bound)
    }

    /// Whether `item` is an article its feed lists again, not one that is
    /// late: well older than an article the same feed already gave this
    /// device. The feed listed newer articles without it, so most likely
    /// it had come and gone (a site that lists an article again when it
    /// is edited) while this device wasn't fetching. The reader had it
    /// when it was new, on this device or another, and is past it. Held
    /// below the line, it came back as an unread row among the day's
    /// (influx-dev#355). An article a feed lists for the first time this
    /// late goes above the reader too: the cost of this rule.
    private func isRelisted(_ item: Item) -> Bool {
        guard item.kind == .article, sourceKinds[item.sourceID] == .rss, let newest = newestArticles[item.sourceID] else { return false }
        return item.placement < newest.addingTimeInterval(-Self.relistedAfter)
    }

    /// Says that a row was placed at `position`, so the next row held
    /// below the same line goes after it.
    mutating func placed(at position: Position) {
        guard let line = position.below else { return }
        lastBelow[line] = position.date
    }

    private mutating func line(of item: Item) -> Bound? {
        let line: Bound?
        if let known = lines[item.sourceID] {
            line = known
        } else {
            var points = views.filter { $0.sourceIDs.contains(item.sourceID) }.compactMap { furthest[$0.id] }
            if let all = furthest[SavedView.allID] { points.append(all) }
            line = points.max { $0.date < $1.date }
            lines[item.sourceID] = .some(line)
        }
        guard isInBookmarks(item), let bookmarks = furthest[SavedView.bookmarksID] else { return line }
        guard let line, line.date >= bookmarks.date else { return bookmarks }
        return line
    }

    /// Whether the Bookmarks view shows `item` as it arrives
    /// (`InfluxStore.inBookmarks`).
    private func isInBookmarks(_ item: Item) -> Bool {
        if item.viewer?.bookmarked == true { return true }
        guard item.kind == .article || sourceKinds[item.sourceID] == .sammyFeed else { return false }
        return ownBookmarks.contains(item.mergeKey)
    }
}
