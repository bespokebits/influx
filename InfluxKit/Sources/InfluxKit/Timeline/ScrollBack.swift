import Foundation

// The scroll-back mark of one open timeline: the furthest place the reader
// has been. Once they scroll back up into older posts, a button at the
// bottom of the screen takes them straight back to it.
//
// It belongs to this device's screen and lasts while the timeline is open.
// Nothing saves or syncs it, unlike the reading place and the last-read
// marker. Only the reader moves it on: the timeline tells it where the
// reader's own scrolling went, and where the screen rested before they
// moved it. A jump, a place from another device or a Find result moves the
// mark only once the reader scrolls on from where it went.
//
// The mark is the row at the top of the screen at that place, kept by its
// date and merge key and found again by timeline order, as a reading place
// is (`ReadingPosition.find`). A row that sync moves elsewhere doesn't take
// the mark with it.

/// The furthest place the reader has been in an open timeline, and when
/// the button that goes back there shows. Values only: the timeline gives
/// it the rows and their geometry, and it knows nothing of views.
public struct ScrollBack: Sendable {
    public struct Mark: Sendable, Hashable {
        public var mergeKey: String
        public var sortDate: Date
        /// How far down the row the top of the screen was: 0 at its top.
        public var depth: Double

        public init(mergeKey: String, sortDate: Date, depth: Double) {
            self.mergeKey = mergeKey
            self.sortDate = sortDate
            self.depth = depth
        }
    }

    /// How far back up from the mark the reader goes before the button
    /// shows, in screens, so a small move back while reading doesn't
    /// bring it up.
    public static let showDistance = 0.5

    public private(set) var mark: Mark?
    /// The row the mark goes to and the top of the screen there, for the
    /// rows of `version`. Finding a row that sync moved looks through
    /// every row, so this is worked out again only when the rows or the
    /// mark change, never for each scroll event.
    private var resolved: (version: Int, place: (row: Int, top: Double)?)?

    public init() {}

    /// Where the top of the screen was at the mark, in the coordinates of
    /// the rows of `version`, or nil with no mark or no rows. `offset` and
    /// `height` give where each row begins and how tall it is.
    public mutating func top(version: Int, rows: [TimelineRow], offset: (Int) -> Double, height: (Int) -> Double) -> Double? {
        place(version: version, rows: rows, offset: offset, height: height)?.top
    }

    /// The index of the row the mark goes to in the rows of `version`: its
    /// own row, or the row standing in for it once sync moved or removed
    /// it. Its time is the one to show for the mark.
    public mutating func row(version: Int, rows: [TimelineRow], offset: (Int) -> Double, height: (Int) -> Double) -> Int? {
        place(version: version, rows: rows, offset: offset, height: height)?.row
    }

    private mutating func place(version: Int, rows: [TimelineRow], offset: (Int) -> Double,
                                height: (Int) -> Double) -> (row: Int, top: Double)? {
        if let resolved, resolved.version == version { return resolved.place }
        let place = mark.flatMap { Self.place(of: $0, in: rows, offset: offset, height: height) }
        resolved = (version, place)
        return place
    }

    /// The top of the screen reached `top`, with the row at `index` there.
    /// The mark moves here when here is further along than the mark.
    /// Returns whether it moved.
    @discardableResult
    public mutating func reached(top: Double, row index: Int, version: Int, rows: [TimelineRow],
                                 offset: (Int) -> Double, height: (Int) -> Double) -> Bool {
        if let markTop = self.top(version: version, rows: rows, offset: offset, height: height),
           top <= markTop + 0.5 {
            return false
        }
        let row = rows[index]
        mark = Mark(mergeKey: row.mergeKey, sortDate: row.sortDate, depth: max(0, top - offset(index)))
        resolved = (version, (index, top))
        return true
    }

    /// Whether the button shows for a screen whose top is at `top`: the
    /// reader is at least `showDistance` screens back up from the mark.
    /// `bottom` is the furthest down the top of the screen can go, so a
    /// mark beyond it after rows went away still counts from there.
    public static func shows(markTop: Double?, top: Double, viewportHeight: Double, bottom: Double) -> Bool {
        guard let markTop, viewportHeight > 0 else { return false }
        return min(markTop, bottom) - top >= viewportHeight * showDistance
    }

    /// The mark's own row keeps the depth into it, as far as the row is
    /// tall now. A row standing in for it is gone to at its top.
    private static func place(of mark: Mark, in rows: [TimelineRow],
                              offset: (Int) -> Double, height: (Int) -> Double) -> (row: Int, top: Double)? {
        guard let found = ReadingPosition.find(sortDate: mark.sortDate, mergeKey: mark.mergeKey, in: rows) else { return nil }
        guard found.standing == .ownRow else { return (found.index, offset(found.index)) }
        return (found.index, offset(found.index) + min(mark.depth, height(found.index)))
    }
}
