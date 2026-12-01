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

private func marker(_ key: String, at minutes: Double) -> LastReadMarker {
    LastReadMarker(viewID: ReadingPosition.allViewID, sortDate: t0.addingTimeInterval(minutes * 60), mergeKey: key, updatedAt: t0)
}

@Suite struct ReadingPositions {
    let rows = [row("a", at: 0), row("b", at: 1), row("c", at: 2), row("d", at: 3)]

    @Test func opensOnTheRowAfterTheMarker() {
        #expect(ReadingPosition.firstRow(after: marker("b", at: 1), in: rows) == 2)
        #expect(ReadingPosition.firstRow(after: marker("a", at: 0), in: rows) == 1)
    }

    @Test func aPrunedMarkerRowStillFindsItsPlace() {
        #expect(ReadingPosition.firstRow(after: marker("gone", at: 1.5), in: rows) == 2)
        #expect(ReadingPosition.firstRow(after: marker("older", at: -10), in: rows) == 0)
    }

    @Test func nothingAfterTheLastRow() {
        #expect(ReadingPosition.firstRow(after: marker("d", at: 3), in: rows) == nil)
        #expect(ReadingPosition.firstRow(after: marker("a", at: 0), in: []) == nil)
    }

    @Test func rowsWithTheSameDateOrderByKeyBytes() {
        // "é" is C3 A9 in UTF-8, so it sorts after "z" in the store.
        let tied = [row("z", at: 0), row("é", at: 0)]
        #expect(ReadingPosition.firstRow(after: marker("z", at: 0), in: tied) == 1)
        #expect(ReadingPosition.firstRow(after: marker("é", at: 0), in: tied) == nil)
    }

    @Test func agreesWithTheStoreOrder() async throws {
        let store = try InfluxStore.inMemory()
        try await SeedFeed.load(into: store, count: 200)
        let stored = try await store.rows()
        let read = stored[120]
        try await store.moveLastReadMarker(viewID: ReadingPosition.allViewID, to: (read.sortDate, read.mergeKey))
        let saved = try #require(try await store.lastReadMarker(viewID: ReadingPosition.allViewID))
        #expect(ReadingPosition.firstRow(after: saved, in: stored) == 121)
    }
}

/// How a device's rows stand for a place set on another device.
@Suite struct PlacesOnAnotherDevicesRows {
    let rows = [row("a", at: 0), row("b", at: 1), row("d", at: 3)]

    private func place(_ key: String, at minutes: Double) -> ReadingPlace {
        ReadingPlace(viewID: ReadingPosition.allViewID, mergeKey: key, sortDate: t0.addingTimeInterval(minutes * 60), updatedAt: t0)
    }

    @Test func aPlacesOwnRowStandsForIt() throws {
        let found = try #require(ReadingPosition.find(place("b", at: 1), in: rows))
        #expect(found.index == 1)
        #expect(found.standing == .ownRow)
    }

    @Test func theNextRowStandsInForAPostThatIsNotHere() throws {
        let found = try #require(ReadingPosition.find(place("c", at: 2), in: rows))
        #expect(found.index == 2)
        #expect(found.standing == .standIn)
    }

    @Test func aPlaceBeyondTheLastRowHasNotBeenReached() throws {
        let found = try #require(ReadingPosition.find(place("e", at: 4), in: rows))
        #expect(found.index == 2)
        #expect(found.standing == .pastTheEnd)
        #expect(ReadingPosition.find(place("e", at: 4), in: []) == nil)
    }

    @Test func aMissingPostAmongEqualDatesUsesTheSameKeyOrderAsTheStore() throws {
        let tied = [row("a", at: 1), row("c", at: 1), row("é", at: 1)]
        let within = try #require(ReadingPosition.find(place("b", at: 1), in: tied))
        #expect(within.index == 1)
        #expect(within.standing == .standIn)
        let beyond = try #require(ReadingPosition.find(place("雪", at: 1), in: tied))
        #expect(beyond.index == 2)
        #expect(beyond.standing == .pastTheEnd)
    }

    @Test func aConflictSettledBeforeOpeningWinsOverThePrefetchedPlace() {
        let tracker = PlaceTracker(viewID: "all")
        var prefetched = place("a", at: 0)
        prefetched.move = 8
        var settled = place("b", at: 1)
        settled.move = 3
        tracker.arrivedBeforeOpening(settled)
        tracker.begin(with: prefetched)
        let screen = SimScreen(height: 1)
        screen.rows = rows
        tracker.open(on: screen, marker: nil)
        #expect(screen.topKey == "b")
        #expect(tracker.hasPresented(settled))
    }

    @Test func aFailedWriteCannotGiveTheReaderKnowledgeOfAnUnseenPlace() {
        let tracker = PlaceTracker(viewID: "all")
        let screen = SimScreen(height: 1)
        screen.rows = rows
        let remote = place("b", at: 1)
        screen.isScrolling = true
        _ = tracker.arrived(remote, on: screen)
        screen.top = 2
        tracker.readerScrolled(at: t0, on: screen)
        screen.isScrolling = false
        guard case .save(let save) = tracker.save(from: screen, at: t0, because: "pause") else {
            Issue.record("Reading on should produce a move")
            return
        }
        tracker.saved(save, as: nil, on: screen)
        screen.top = 0
        tracker.readerScrolled(at: t0, on: screen)
        #expect(tracker.save(from: screen, at: t0, because: "pause") == .stayedLocal)
        #expect(screen.topKey == "b")
    }

    @Test func furtherAlongGoesByDateThenKey() {
        #expect(place("b", at: 1).isFurtherAlong(than: place("a", at: 0)))
        #expect(!place("a", at: 0).isFurtherAlong(than: place("b", at: 1)))
        #expect(place("b", at: 1).isFurtherAlong(than: place("a", at: 1)))
        #expect(!place("a", at: 1).isFurtherAlong(than: place("a", at: 1)))
    }
}

/// A place whose row sync moved back, since it was set, stays where it was
/// (influx-dev #324).
@Suite struct PlacesWhoseRowMovedBack {
    /// "late" was put below the reader's line at minute 30, and has since
    /// gone back to its own time, minute 0.5, where another device stored it
    /// first.
    let rows = [row("a", at: 0), row("late", at: 0.5), row("b", at: 10), row("c", at: 31), row("d", at: 40), row("e", at: 50)]

    private func place(_ key: String, at minutes: Double) -> ReadingPlace {
        ReadingPlace(viewID: ReadingPosition.allViewID, mergeKey: key, sortDate: t0.addingTimeInterval(minutes * 60), updatedAt: t0)
    }

    @Test func theRowNowWhereThePlaceWasStandsForIt() throws {
        let found = try #require(ReadingPosition.find(place("late", at: 30), in: rows))
        #expect(found.index == 3)
        #expect(found.standing == .movedBack)
        #expect(ReadingPosition.row(at: place("late", at: 30), in: rows) == 3)
    }

    @Test func aRowWhereThePlaceWasSetOrLaterStillStandsForIt() throws {
        #expect(try #require(ReadingPosition.find(place("late", at: 0.5), in: rows)).standing == .ownRow)
        // Set on a device that had it earlier: this one's later row is
        // still the place's own.
        let found = try #require(ReadingPosition.find(place("c", at: 20), in: rows))
        #expect(found.index == 3)
        #expect(found.standing == .ownRow)
    }

    /// Places sync and posts don't: a device that hasn't fetched up to the
    /// place hasn't reached it, even with the place's own row further back.
    @Test func aPlaceBeyondTheLastRowIsNotReachedThoughItsRowIsHere() throws {
        let found = try #require(ReadingPosition.find(place("late", at: 60), in: rows))
        #expect(found.index == 5)
        #expect(found.standing == .pastTheEnd)
    }

    @Test func theTimelineOpensWhereThePlaceWasNotWhereItsRowWent() {
        let read = marker("b", at: 10)
        #expect(ReadingPosition.openingRow(in: rows, place: place("late", at: 30), marker: read) == 3)
    }

    @Test func theTrackerOpensThereAndCountsItShown() {
        let tracker = PlaceTracker(viewID: ReadingPosition.allViewID)
        tracker.begin(with: place("late", at: 30))
        let screen = SimScreen(height: 2)
        screen.rows = rows
        tracker.open(on: screen, marker: marker("b", at: 10))
        #expect(screen.top == 3)
        #expect(tracker.unresolved == nil)
        #expect(!tracker.waitsForPosts)
        // Rows arriving later leave the screen where it is.
        screen.replace(rows + [row("f", at: 60)])
        tracker.rowsChanged(on: screen)
        #expect(screen.topKey == "c")
    }
}
