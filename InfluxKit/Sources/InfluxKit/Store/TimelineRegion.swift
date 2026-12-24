import GRDB

/// What a write has to change for a timeline to be read again: everything
/// the rows, their view and its filters are read from, but for `syncRecord`.
///
/// The rows take one thing from there, when another device first got a row
/// (`TimelineRow.arrivedElsewhereAt`). The same table has a record for
/// every place, marker and setting that syncs, and SQLite says only which
/// table changed. Watching it read the whole timeline again each time the
/// reading place was saved, which is at every pause in scrolling. So a
/// position's own record says it changed (`notifyArrivals`), and no other
/// does.
struct TimelineRegion: DatabaseRegionConvertible {
    func databaseRegion(_ db: Database) throws -> DatabaseRegion {
        var region = try Source.all().databaseRegion(db)
        region.formUnion(try SavedView.all().databaseRegion(db))
        region.formUnion(try ContentFilter.all().databaseRegion(db))
        for scope in [InfluxStore.Scope.all, .bookmarked] {
            region.formUnion(try InfluxStore.rowsRequest(scope, withAgreedArrivals: false).databaseRegion(db))
        }
        return region
    }

    /// Has the timelines read again for a change to when a row first
    /// arrived elsewhere, which can come without moving the row.
    static func notifyArrivals(_ db: Database) throws {
        try db.notifyChanges(in: Table("timelinePosition"))
    }
}
