import Foundation
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

func timelineRow(_ key: String, at minutes: Double) -> TimelineRow {
    TimelineRow(
        id: 1, kind: .post, mergeKey: key, sourceID: "s", sourceTitle: "Source", colorIndex: 0,
        authorName: "Ana Ruiz", authorHandle: "@ana", title: nil, body: "Text", url: nil,
        publishedAt: t0, sortDate: t0.addingTimeInterval(minutes * 60), boostedBy: [], replyToHandle: nil,
        linkCard: nil, media: [], quote: nil, isRead: false, viewer: nil, links: []
    )
}

/// Which row the timeline holds still when its rows change.
@Suite struct HeldRows {
    /// Eight rows a minute apart, with "c", "d" and "e" on the screen.
    let rows = ["a", "b", "c", "d", "e", "f", "g", "h"].enumerated().map { timelineRow($1, at: Double($0)) }
    let visible = 2..<5

    /// The row to hold once the rows named in `moved` have gone to `minute`
    /// and those in `gone` have left.
    private func held(moved: Set<String> = [], to minute: Double = -30, gone: Set<String> = []) -> String? {
        var now: [String: TimelineRow] = [:]
        for shown in rows where !gone.contains(shown.mergeKey) {
            now[shown.mergeKey] = moved.contains(shown.mergeKey) ? timelineRow(shown.mergeKey, at: minute) : shown
        }
        return HeldRow.choose(in: rows, visible: visible) { now[$0] }.map { rows[$0].mergeKey }
    }

    @Test func theTopRowIsHeldWhenItStayed() {
        #expect(held() == "c")
        // Rows going elsewhere change its index, not where it is.
        #expect(held(gone: ["a", "h"]) == "c")
        #expect(held(moved: ["a", "e"]) == "c")
    }

    @Test func aTopRowThatMovedGivesWayToTheNextThatStayed() {
        #expect(held(moved: ["c"]) == "d")
        #expect(held(moved: ["c"], to: 90) == "d")
        #expect(held(moved: ["c", "d"]) == "e")
    }

    @Test func withNothingLeftOnTheScreenTheNearestRowBelowIsHeldThenTheNearestAbove() {
        #expect(held(moved: ["c", "d", "e"]) == "f")
        #expect(held(moved: ["c", "d", "e", "f"], gone: ["g"]) == "h")
        #expect(held(moved: ["c", "d", "e", "f", "g", "h"]) == "b")
        #expect(held(moved: ["c", "d", "e"], gone: ["b", "f", "g", "h"]) == "a")
    }

    @Test func noRowIsHeldWhenNoneStayed() {
        #expect(held(gone: Set(rows.map(\.mergeKey))) == nil)
        #expect(HeldRow.choose(in: [], visible: 0..<0) { _ in nil } == nil)
    }
}

/// The same between two pretend devices, as it went wrong on a phone
/// (influx-dev #125): the row at the top of the reader's screen was one
/// that sync then moved hours up the timeline. The screen went with it, and
/// the reader's next pause there was saved as the place for every device.
@Suite struct MovedRowsOnScreen {
    private let moved = "post:boosted"

    /// One post, as a device sees it when someone boosts it at `minute`.
    private func boosted(at minute: Double, by booster: String) -> Item {
        let date = simStart.addingTimeInterval(minute * 60)
        return Item(
            sourceID: "mastodon:@me@example.social:home", remoteID: "boost-\(booster)", kind: .post, mergeKey: moved,
            authorName: "Ana Ruiz", authorHandle: "@ana", body: "Boosted",
            publishedAt: simStart.addingTimeInterval(-3_600), fetchedAt: date, sortDate: date, boostedBy: booster
        )
    }

    @Test func aTopRowThatSyncMovesDoesNotTakeTheReaderBack() async throws {
        let server = InMemorySyncServer()
        let clock = SimClock()
        let mac = try SimDevice("mac", server: server, clock: clock)
        let phone = try SimDevice("phone", server: server, clock: clock)
        try await mac.fetch(0..<20)
        try await phone.fetch(0..<20)

        // The Mac sees a post first, boosted between minutes 5 and 6, and
        // tells iCloud where it put it.
        try await mac.store.insert([boosted(at: 5.5, by: "Ben")])
        try await mac.sync()
        // The phone hasn't heard. It sees the post when someone else boosts
        // it at minute 30, and puts it there, with the posts that follow.
        try await phone.store.insert([boosted(at: 30, by: "Cal")])
        try await phone.fetch(31..<40)
        #expect(phone.screen.rows[20].mergeKey == moved)

        // The reader reads down to the post after it, which is saved as the
        // place, with the boosted post still at the top of the screen,
        // mostly scrolled past.
        clock.advance(by: 5)
        phone.scroll(to: 21)
        try await phone.pause()
        phone.screen.top = 20
        #expect(try await phone.storedPlace()?.mergeKey == simKey(31))

        // Sync settles on the Mac's position, and the post goes there.
        try await phone.sync()
        #expect(phone.screen.rows.firstIndex { $0.mergeKey == moved } == 6)
        // The reader is still where they were, on the rows that stayed.
        #expect(phone.screen.rows[phone.screen.top + 1].mergeKey == simKey(31))
        #expect(try await phone.storedPlace()?.mergeKey == simKey(31))

        // And reading on from there is what every device takes.
        clock.advance(by: 5)
        phone.scroll(to: phone.screen.top + 2)
        try await phone.pause()
        try await phone.sync()
        try await mac.sync()
        #expect(try await mac.storedPlace()?.mergeKey == simKey(32))
    }
}

/// Rows on the screen that sync moved stay where they are until they are
/// off it (influx-dev #324).
@Suite struct MovesOffScreen {
    /// Eight rows a minute apart, with "c", "d" and "e" on the screen.
    let rows = ["a", "b", "c", "d", "e", "f", "g", "h"].enumerated().map { timelineRow($1, at: Double($0)) }
    var onScreen: [TimelineRow] { Array(rows[2..<5]) }

    /// The store's rows once the rows in `moved` have gone to the minutes
    /// given, in timeline order.
    private func store(moving moved: [String: Double]) -> [TimelineRow] {
        rows.map { shown in moved[shown.mergeKey].map { timelineRow(shown.mergeKey, at: $0) } ?? shown }
            .sorted { ReadingPosition.comesBefore($0, $1) }
    }

    @Test func aRowOffTheScreenMovesAtOnce() {
        let moved = store(moving: ["g": -30, "d": 90])
        let kept = HeldRow.keepingMovesOffScreen(moved, onScreen: onScreen)
        #expect(kept.rows.map(\.mergeKey) == ["g", "a", "b", "c", "d", "e", "f", "h"])
        #expect(kept.kept == ["d"])
    }

    @Test func movesIntoTheMiddleOfTheScreenWaitUntilTheReaderPasses() {
        let changed = store(moving: ["a": 2.5, "h": 3.5])
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.mergeKey, $0) })
        let held = HeldRow.keepingMovesOffScreen(changed, onScreen: onScreen) { previous[$0] }
        #expect(held.rows == rows)
        #expect(Set(held.kept) == ["a", "h"])
        let released = HeldRow.keepingMovesOffScreen(changed, onScreen: [rows[5], rows[6]]) { previous[$0] }
        #expect(released.rows == changed)
        #expect(released.kept.isEmpty)
    }

    @Test func everyRowOnTheScreenThatMovedStays() {
        // A refresh's late rows all on the screen, all moved up to their
        // own times by the device that stored them first.
        let moved = store(moving: ["c": -40, "d": -35, "e": -30])
        let kept = HeldRow.keepingMovesOffScreen(moved, onScreen: onScreen)
        #expect(kept.rows == rows)
        #expect(Set(kept.kept) == ["c", "d", "e"])
    }

    @Test func aKeptRowGoesAmongRowsThatArrivedMeanwhile() {
        var moved = store(moving: ["d": -30])
        moved.append(timelineRow("d2", at: 3.5))
        moved.sort { ReadingPosition.comesBefore($0, $1) }
        let kept = HeldRow.keepingMovesOffScreen(moved, onScreen: onScreen)
        #expect(kept.rows.map(\.mergeKey) == ["a", "b", "c", "d", "d2", "e", "f", "g", "h"])
    }

    @Test func aChangeInPlaceIsNotKept() {
        var changed = rows
        changed[3] = TimelineRow(
            id: 2, kind: .post, mergeKey: "d", sourceID: "s", sourceTitle: "Source", colorIndex: 0,
            authorName: "Ana Ruiz", authorHandle: "@ana", title: nil, body: "Edited", url: nil,
            publishedAt: t0, sortDate: rows[3].sortDate, boostedBy: [], replyToHandle: nil,
            linkCard: nil, media: [], quote: nil, isRead: false, viewer: nil, links: []
        )
        let kept = HeldRow.keepingMovesOffScreen(changed, onScreen: onScreen)
        #expect(kept.rows == changed)
        #expect(kept.kept.isEmpty)
    }

    @Test func aRowThatWentIsNotKept() {
        let gone = rows.filter { $0.mergeKey != "d" }
        let kept = HeldRow.keepingMovesOffScreen(gone, onScreen: onScreen)
        #expect(kept.rows == gone)
        #expect(kept.kept.isEmpty)
    }

    @Test func aServedRowThatWouldSplitTheScreenWaitsUntilItWouldNot() {
        // Influx Sync stored an article a minute late, where the server
        // first stored it: between c and d, both on the screen.
        var served = timelineRow("served", at: 2.5)
        served.servedAt = served.sortDate
        var changed = rows + [served]
        changed.sort { ReadingPosition.comesBefore($0, $1) }
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.mergeKey, $0) })
        let held = HeldRow.keepingMovesOffScreen(changed, onScreen: onScreen) { previous[$0] }
        #expect(held.rows == rows)
        #expect(held.kept == ["served"])
        // Once the reader has scrolled past it, it shows.
        let released = HeldRow.keepingMovesOffScreen(changed, onScreen: [rows[5], rows[6]]) { previous[$0] }
        #expect(released.rows == changed)
        #expect(released.kept.isEmpty)
        // A row that wasn't served shows at once, as before.
        var fetched = served
        fetched.servedAt = nil
        var arrived = rows + [fetched]
        arrived.sort { ReadingPosition.comesBefore($0, $1) }
        #expect(HeldRow.keepingMovesOffScreen(arrived, onScreen: onScreen) { previous[$0] }.rows == arrived)
        // So does a served row already shown.
        let shown = Dictionary(uniqueKeysWithValues: changed.map { ($0.mergeKey, $0) })
        #expect(HeldRow.keepingMovesOffScreen(changed, onScreen: onScreen) { shown[$0] }.rows == changed)
    }

    @Test func movesAtBothEndsAndAdjacentServedRowsLeaveTheRestIntact() {
        var changed = store(moving: ["c": -1, "e": 10])
        for minute in [2.25, 2.5] {
            var served = timelineRow("new-\(minute)", at: minute)
            served.servedAt = served.sortDate
            changed.append(served)
        }
        changed.sort(by: ReadingPosition.comesBefore)
        let held = HeldRow.keepingMovesOffScreen(changed, onScreen: onScreen)
        #expect(held.rows == rows)
        #expect(held.kept == ["c", "e", "new-2.25", "new-2.5"])
    }

    @Test func nothingOnTheScreenKeepsNothing() {
        let moved = store(moving: ["d": -30])
        #expect(HeldRow.keepingMovesOffScreen(moved, onScreen: []).rows == moved)
    }
}
