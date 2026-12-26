/// Which row a timeline holds still on the screen when its rows change.
///
/// Rows arrive, go and change above the reader all the time, and the
/// timeline keeps one row where it was on the screen so the reader doesn't
/// see any of it. That row was always the one at the top. But sync can move
/// a row: two devices that placed a post differently settle on one position
/// (ADR 0016), and the row goes there on the device that had it elsewhere.
/// Holding a row that moved takes the screen with it, so a reader whose top
/// row was moved hours up the timeline found themselves among posts they
/// had read long before (influx-dev #125). A row that moved isn't where the
/// reader is; the rows around it that stayed are.
public enum HeldRow {
    /// How many rows below the screen, and then above it, are tried when
    /// every row on it has moved or gone.
    public static let reach = 200

    /// The index in `rows`, the rows as they were shown, of the row to hold
    /// through a change: the first of the `visible` rows, from the top, that
    /// is still where it was. When none of them is, the nearest row below
    /// the screen that is, and then the nearest above. Nil when there's no
    /// such row within reach, or no rows.
    ///
    /// `now` gives the row with a merge key as the store has it now, or nil
    /// if it has gone. A row is where it was when its position is the same:
    /// rows arriving or going elsewhere change its index, not its position.
    public static func choose(in rows: [TimelineRow], visible: Range<Int>, now: (String) -> TimelineRow?) -> Int? {
        let visible = visible.clamped(to: rows.indices)
        func stayed(_ index: Int) -> Bool {
            now(rows[index].mergeKey)?.sortDate == rows[index].sortDate
        }
        if let index = visible.first(where: stayed) { return index }
        let below = visible.upperBound..<min(rows.count, visible.upperBound + reach)
        if let index = below.first(where: stayed) { return index }
        let above = max(0, visible.lowerBound - reach)..<visible.lowerBound
        return above.last(where: stayed)
    }

    /// The store's `rows` as the timeline shows them, with every row on the
    /// screen that sync moved still where it was: the rows in `onScreen`,
    /// as they were shown. `kept` names those rows. Everything else,
    /// including a row on the screen whose content changed in place, is as
    /// the store has it.
    ///
    /// A device that fetched a post late puts it below the reader's line
    /// (ADR 0041). If another device stored the post first, by its own time,
    /// that position wins once the two meet, and the row moves here, often
    /// seconds after it came onto the screen (influx-dev #324). Moving a
    /// row the reader is looking at takes it out from under them, and with
    /// it whatever the screen was holding. So the move waits until the row
    /// is off the screen, as a change of height on the screen does, and the
    /// timeline asks again once the reader has scrolled.
    ///
    /// A new row that Influx Sync served waits the same way when it would
    /// split two rows on the screen: a device reading the server puts an
    /// article where the server first stored it, which can be among the
    /// rows the reader is looking at (ADR 0045). It is left out of `rows`
    /// and named in `kept` until it would land off the screen. A new row
    /// from anywhere else shows at once, as before.
    public static func keepingMovesOffScreen(_ rows: [TimelineRow],
                                             onScreen: [TimelineRow],
                                             previous: (String) -> TimelineRow? = { _ in nil }) -> (rows: [TimelineRow], kept: [String]) {
        guard let first = onScreen.first, let last = onScreen.last else { return (rows, []) }
        var shown: [String: TimelineRow] = [:]
        shown.reserveCapacity(onScreen.count)
        for row in onScreen { shown[row.mergeKey] = row }
        var kept: [TimelineRow] = []
        var withheld: [String] = []
        var others: [TimelineRow] = []
        // Most refreshes keep nothing. Copy runs of unchanged rows only
        // when we actually need a different array on the main thread.
        var start = 0
        for index in rows.indices {
            let row = rows[index]
            if row.servedAt != nil, shown[row.mergeKey] == nil, landsBetween(row, first, last), previous(row.mergeKey) == nil {
                withheld.append(row.mergeKey)
            } else {
                // An offscreen row can also move into the viewport.
                let was = shown[row.mergeKey] ?? (landsBetween(row, first, last) ? previous(row.mergeKey) : nil)
                guard let was, was.sortDate != row.sortDate else { continue }
                kept.append(was)
            }
            if start == 0 { others.reserveCapacity(rows.count) }
            others.append(contentsOf: rows[start..<index])
            start = index + 1
        }
        guard start > 0 else { return (rows, []) }
        others.append(contentsOf: rows[start...])
        for row in kept {
            // After every row that comes before it, so the rows stay in
            // timeline order.
            var low = 0
            var high = others.count
            while low < high {
                let mid = (low + high) / 2
                if ReadingPosition.comesBefore(others[mid], row) {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            others.insert(row, at: low)
        }
        return (others, kept.map(\.mergeKey) + withheld)
    }
    /// Whether a row would split two posts that are on the screen.
    public static func landsBetween(_ row: TimelineRow, _ first: TimelineRow, _ last: TimelineRow) -> Bool {
        ReadingPosition.comesBefore(first, row) && ReadingPosition.comesBefore(row, last)
    }

}
