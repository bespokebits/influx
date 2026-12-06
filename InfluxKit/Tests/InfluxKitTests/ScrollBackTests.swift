import Foundation
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func row(_ key: String, at minutes: Double) -> TimelineRow {
    TimelineRow(
        id: 1, kind: .post, mergeKey: key, sourceID: "s", sourceTitle: "Source", colorIndex: 0,
        authorName: "Ana Ruiz", authorHandle: "@ana", title: nil, body: "Text", url: nil,
        publishedAt: t0, sortDate: t0.addingTimeInterval(minutes * 60), boostedBy: [], replyToHandle: nil,
        linkCard: nil, media: [], quote: nil, isRead: false, viewer: nil, links: []
    )
}

/// Rows of one height each, as a timeline lays them out.
private struct Layout {
    var rows: [TimelineRow]
    var heights: [Double]
    var version = 1

    init(_ rows: [TimelineRow], height: Double = 100) {
        self.rows = rows
        heights = Array(repeating: height, count: rows.count)
    }

    func offset(_ index: Int) -> Double { heights[..<index].reduce(0, +) }
    func height(_ index: Int) -> Double { heights[index] }
    var total: Double { heights.reduce(0, +) }

    func row(at y: Double) -> Int {
        var index = 0
        while index + 1 < rows.count, offset(index + 1) <= y { index += 1 }
        return index
    }

    mutating func replace(_ newRows: [TimelineRow], height: Double = 100) {
        rows = newRows
        heights = Array(repeating: height, count: newRows.count)
        version += 1
    }
}

private extension ScrollBack {
    mutating func reach(_ y: Double, in layout: Layout) {
        let index = layout.row(at: y)
        reached(top: y, row: index, version: layout.version,
                rows: layout.rows, offset: layout.offset, height: layout.height)
    }

    mutating func top(in layout: Layout) -> Double? {
        top(version: layout.version, rows: layout.rows, offset: layout.offset, height: layout.height)
    }

    mutating func row(in layout: Layout) -> Int? {
        row(version: layout.version, rows: layout.rows, offset: layout.offset, height: layout.height)
    }
}

private func rows(_ count: Int) -> [TimelineRow] {
    (0..<count).map { row("r\($0)", at: Double($0)) }
}

@Suite struct ScrollBackMarks {
    @Test func keepsTheFurthestPlaceTheScreenReached() {
        let layout = Layout(rows(50))
        var back = ScrollBack()
        #expect(back.top(in: layout) == nil)
        back.reach(1_000, in: layout)
        back.reach(2_350, in: layout)
        // Going back up leaves the mark where the reader had got to.
        back.reach(1_200, in: layout)
        back.reach(400, in: layout)
        #expect(back.top(in: layout) == 2_350)
        #expect(back.mark?.mergeKey == "r23")
        #expect(back.mark?.depth == 50)
        // Further along than the mark moves it on.
        back.reach(3_000, in: layout)
        #expect(back.top(in: layout) == 3_000)
    }

    @Test func showsOnceTheReaderIsHalfAScreenBackUp() {
        let screen = 800.0, bottom = 4_200.0
        #expect(!ScrollBack.shows(markTop: nil, top: 0, viewportHeight: screen, bottom: bottom))
        #expect(!ScrollBack.shows(markTop: 3_000, top: 3_000, viewportHeight: screen, bottom: bottom))
        // A small move back while reading doesn't bring it up.
        #expect(!ScrollBack.shows(markTop: 3_000, top: 2_700, viewportHeight: screen, bottom: bottom))
        #expect(ScrollBack.shows(markTop: 3_000, top: 2_600, viewportHeight: screen, bottom: bottom))
        #expect(ScrollBack.shows(markTop: 3_000, top: 0, viewportHeight: screen, bottom: bottom))
        // Below the bottom the screen can reach, it counts from the bottom.
        #expect(!ScrollBack.shows(markTop: 9_000, top: 3_900, viewportHeight: screen, bottom: bottom))
        #expect(ScrollBack.shows(markTop: 9_000, top: 3_800, viewportHeight: screen, bottom: bottom))
    }

    @Test func rowsAddedAboveMoveTheMarkWithItsRow() {
        var layout = Layout(rows(50))
        var back = ScrollBack()
        back.reach(2_350, in: layout)
        // Three older rows arrive above: the mark's row is three rows lower.
        layout.replace([row("old0", at: -3), row("old1", at: -2), row("old2", at: -1)] + rows(50))
        #expect(back.top(in: layout) == 2_650)
        #expect(back.row(in: layout) == 26)
    }

    @Test func rowsAddedBelowLeaveTheMarkWhereItWas() {
        var layout = Layout(rows(50))
        var back = ScrollBack()
        back.reach(4_200, in: layout)
        layout.replace(rows(60))
        #expect(back.top(in: layout) == 4_200)
    }

    @Test func aRowThatSyncMovedBackDoesNotTakeTheMarkWithIt() throws {
        var layout = Layout(rows(50))
        var back = ScrollBack()
        back.reach(2_350, in: layout)
        // Another device stored the mark's row half an hour earlier: the
        // row that now follows where it was stands in, at its top.
        var moved = rows(50)
        moved.remove(at: 23)
        layout.replace([row("r23", at: 23 - 30)] + moved)
        let standIn = try #require(layout.rows.firstIndex { $0.mergeKey == "r24" })
        #expect(back.top(in: layout) == layout.offset(standIn))
        // The button names the row it goes to, not the one that moved.
        #expect(back.row(in: layout) == standIn)
    }

    @Test func aRowThatWentAwayLeavesTheNextRowInItsPlace() {
        var layout = Layout(rows(50))
        var back = ScrollBack()
        back.reach(2_350, in: layout)
        var pruned = rows(50)
        pruned.remove(at: 23)
        layout.replace(pruned)
        #expect(back.top(in: layout) == 2_300)
    }

    @Test func aShorterRowKeepsTheMarkInsideIt() {
        var layout = Layout(rows(50))
        var back = ScrollBack()
        back.reach(2_390, in: layout)
        // A narrower screen lays every row out again, here shorter.
        layout.replace(rows(50), height: 60)
        #expect(back.top(in: layout) == Double(23 * 60 + 60))
    }

    @Test func theMarkIsWorkedOutAgainOnlyForNewRows() {
        var layout = Layout(rows(50))
        var back = ScrollBack()
        back.reach(2_350, in: layout)
        var lookups = 0
        for _ in 0..<5 {
            _ = back.top(version: layout.version, rows: layout.rows, offset: { lookups += 1; return layout.offset($0) },
                         height: layout.height)
        }
        #expect(lookups == 0)
        layout.version += 1
        _ = back.top(version: layout.version, rows: layout.rows, offset: { lookups += 1; return layout.offset($0) },
                     height: layout.height)
        #expect(lookups == 1)
    }

    @Test func noRowsNoMark() {
        var layout = Layout(rows(10))
        var back = ScrollBack()
        back.reach(500, in: layout)
        layout.replace([])
        #expect(back.top(in: layout) == nil)
    }
}
