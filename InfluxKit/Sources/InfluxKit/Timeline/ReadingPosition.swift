import Foundation

/// Where the reader of a saved view is. The view's last-read marker is the
/// newest row they have scrolled past, and the timeline opens on the row
/// after it.
public enum ReadingPosition {
    /// The one view the v1 timeline shows: every source.
    public static let allViewID = "all"

    /// The index of the first row after `marker` in `rows`, which are in
    /// timeline order, or nil when no row comes after it. The marker's own
    /// row needn't be there, since pruning may have removed it.
    public static func firstRow(after marker: LastReadMarker, in rows: [TimelineRow]) -> Int? {
        var low = 0
        var high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if isAfter(rows[mid], marker) {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return low < rows.count ? low : nil
    }

    /// Whether `row` comes after `marker` in timeline order: by date, then
    /// by merge key compared as UTF-8 bytes, as the store orders rows.
    public static func isAfter(_ row: TimelineRow, _ marker: LastReadMarker) -> Bool {
        if row.sortDate != marker.sortDate {
            return row.sortDate > marker.sortDate
        }
        return marker.mergeKey.utf8.lexicographicallyPrecedes(row.mergeKey.utf8)
    }

    /// Whether `row` comes before `other` in timeline order: by date, then
    /// by merge key compared as UTF-8 bytes, as the store orders rows.
    public static func comesBefore(_ row: TimelineRow, _ other: TimelineRow) -> Bool {
        if row.sortDate != other.sortDate {
            return row.sortDate < other.sortDate
        }
        return row.mergeKey.utf8.lexicographicallyPrecedes(other.mergeKey.utf8)
    }

    /// The row a timeline opens with at the top of the screen: the reading
    /// place's, or else the first row after `marker`; nil for the newest
    /// rows, when there's neither or nothing after the marker.
    public static func openingRow(in rows: [TimelineRow], place: ReadingPlace?, marker: LastReadMarker?) -> Int? {
        if let place, let index = row(at: place, in: rows) {
            return index
        }
        return marker.flatMap { firstRow(after: $0, in: rows) }
    }

    /// How a device's rows stand for a reading place.
    public enum Standing: Sendable, Hashable {
        /// The place's own row is here, where the place was set or later.
        case ownRow
        /// The place's own row is here, but earlier than where the place
        /// was set: sync moved it back since, or this device holds it
        /// earlier than the device that set the place. The first row at or
        /// after the place's date stands in, which is where the reader was.
        case movedBack
        /// The row isn't here; the first row at or after its date stands in.
        case standIn
        /// Every row here is before the place's date, and its own row isn't
        /// here or is one of them: the last row stands in, and the reader
        /// hasn't reached the place.
        case pastTheEnd
    }

    /// The row that stands for `place` in `rows`, which are in timeline
    /// order, and how. Nil when there are no rows.
    public static func find(_ place: ReadingPlace, in rows: [TimelineRow]) -> (index: Int, standing: Standing)? {
        find(sortDate: place.sortDate, mergeKey: place.mergeKey, in: rows)
    }

    /// The row that stands for the row with `mergeKey` and `sortDate` in
    /// `rows`, by the same rule as a reading place's.
    public static func find(sortDate: Date, mergeKey: String, in rows: [TimelineRow]) -> (index: Int, standing: Standing)? {
        let place = (sortDate: sortDate, mergeKey: mergeKey)
        guard !rows.isEmpty else { return nil }
        var low = 0
        var high = rows.count
        while low < high {
            let mid = (low + high) / 2
            let row = rows[mid]
            let precedes = row.sortDate == place.sortDate
                ? row.mergeKey.utf8.lexicographicallyPrecedes(place.mergeKey.utf8)
                : row.sortDate < place.sortDate
            if precedes { low = mid + 1 } else { high = mid }
        }
        if let index = rows.firstIndex(where: { $0.mergeKey == place.mergeKey }) {
            // A row that sits earlier than the place was set no longer says
            // where the reader is. Sync moves a row when another device
            // stored it first, by its own time, often half an hour or more
            // back, among rows the reader has read (influx-dev #324). The
            // place stays where it was: the rows after it are still the
            // ones to read. When no row here reaches the place yet, it
            // hasn't been reached, as for a row that isn't here.
            guard rows[index].sortDate < place.sortDate else { return (index, .ownRow) }
            if low < rows.count { return (low, .movedBack) }
        }
        return low < rows.count ? (low, .standIn) : (rows.count - 1, .pastTheEnd)
    }

    /// The index of the row a reading place names in `rows`, which are in
    /// timeline order: its own row, or, when this device doesn't have it or
    /// has it earlier than where the place was set, the first row at or
    /// after its date, or the last row. Nil when there are no rows.
    public static func row(at place: ReadingPlace, in rows: [TimelineRow]) -> Int? {
        find(place, in: rows)?.index
    }
}
