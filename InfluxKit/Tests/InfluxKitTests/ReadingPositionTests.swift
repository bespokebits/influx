import Foundation
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func marker(_ key: String, at minutes: Double) -> LastReadMarker {
    LastReadMarker(viewID: ReadingPosition.allViewID, sortDate: t0.addingTimeInterval(minutes * 60), mergeKey: key, updatedAt: t0)
}

private func place(_ key: String, at minutes: Double) -> ReadingPlace {
    ReadingPlace(viewID: ReadingPosition.allViewID, mergeKey: key, sortDate: t0.addingTimeInterval(minutes * 60), updatedAt: t0)
}

@Suite struct ReadingPositions {
    let rows = [timelineRow("a", at: 0), timelineRow("b", at: 1), timelineRow("c", at: 2), timelineRow("d", at: 3)]

    @Test func aPrunedMarkerRowStillFindsItsPlace() {
        #expect(ReadingPosition.firstRow(after: marker("gone", at: 1.5), in: rows) == 2)
        #expect(ReadingPosition.firstRow(after: marker("older", at: -10), in: rows) == 0)
    }

    @Test func rowsWithTheSameDateOrderByKeyBytes() {
        // "é" is C3 A9 in UTF-8, so it sorts after "z" in the store.
        let tied = [timelineRow("z", at: 0), timelineRow("é", at: 0)]
        #expect(ReadingPosition.firstRow(after: marker("z", at: 0), in: tied) == 1)
        #expect(ReadingPosition.firstRow(after: marker("é", at: 0), in: tied) == nil)
    }

    @Test func agreesWithTheStoreOrder() async throws {
        let store = try InfluxStore.inMemory()
        try await SeedFeed.load(into: store, count: 30)
        let stored = try await store.rows()
        let read = stored[20]
        try await store.moveLastReadMarker(viewID: ReadingPosition.allViewID, to: (read.sortDate, read.mergeKey))
        let saved = try #require(try await store.lastReadMarker(viewID: ReadingPosition.allViewID))
        #expect(ReadingPosition.firstRow(after: saved, in: stored) == 21)
    }
}

/// How a device's rows stand for a place set on another device.
@Suite struct PlacesOnAnotherDevicesRows {
    let rows = [timelineRow("a", at: 0), timelineRow("b", at: 1), timelineRow("d", at: 3)]

    @Test func aPlaceBeyondTheLastRowHasNotBeenReached() throws {
        let found = try #require(ReadingPosition.find(place("e", at: 4), in: rows))
        #expect(found.index == 2)
        #expect(found.standing == .pastTheEnd)
        #expect(ReadingPosition.find(place("e", at: 4), in: []) == nil)
    }

    @Test func aMissingPostAmongEqualDatesUsesTheSameKeyOrderAsTheStore() throws {
        let tied = [timelineRow("a", at: 1), timelineRow("c", at: 1), timelineRow("é", at: 1)]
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

    /// A move from `old` that the store is still writing as a timeline opens.
    private func moveBeingWritten() -> (old: ReadingPlace, move: ReadingPlace) {
        var old = place("a", at: 0), move = place("d", at: 3)
        old.move = 1
        move.move = 2
        return (old, move)
    }

    private func openedKey(_ tracker: PlaceTracker) -> String? {
        let screen = SimScreen(height: 1)
        screen.rows = rows
        tracker.open(on: screen, marker: nil)
        return screen.topKey
    }

    @Test func aPlaceReadBeforeAMoveWasWrittenDoesNotTakeTheOpeningBack() {
        let (old, move) = moveBeingWritten()
        let late = PlaceTracker(viewID: "all")
        late.begin(with: old, writing: move)
        late.arrivedBeforeOpening(old)
        #expect(openedKey(late) == "d")

        let early = PlaceTracker(viewID: "all")
        early.arrivedBeforeOpening(old)
        early.begin(with: old, writing: move)
        #expect(openedKey(early) == "d")
    }

    @Test func aPlaceReadBeforeAMoveWasWrittenIsNotFollowedOnceOpen() {
        let (old, move) = moveBeingWritten()
        let tracker = PlaceTracker(viewID: "all")
        tracker.begin(with: old, writing: move)
        let screen = SimScreen(height: 1)
        screen.rows = rows
        tracker.open(on: screen, marker: nil)
        #expect(tracker.arrived(old, on: screen) == .ignored)
        #expect(screen.topKey == "d")
        // Settled on again later, it is the shared place.
        #expect(tracker.arrived(old, on: screen) == .followed)
        #expect(screen.topKey == "a")
    }

    @Test func aPlaceTheStoreSettlesOnBeatsAMoveBeingWritten() {
        let (old, move) = moveBeingWritten()
        // A conflict can settle on a place with a lower count.
        var settled = place("b", at: 1)
        settled.move = 1
        let after = PlaceTracker(viewID: "all")
        after.begin(with: old, writing: move)
        after.arrivedBeforeOpening(settled)
        #expect(openedKey(after) == "b")

        let before = PlaceTracker(viewID: "all")
        before.arrivedBeforeOpening(settled)
        before.begin(with: old, writing: move)
        #expect(openedKey(before) == "b")
    }

    @Test func aMoveTheStoreRefusedGivesWayToThePlaceItWasMadeFrom() {
        let (old, move) = moveBeingWritten()
        let tracker = PlaceTracker(viewID: "all")
        tracker.begin(with: old, writing: move)
        #expect(tracker.holdsFallen(move))
        tracker.arrivedBeforeOpening(old)
        #expect(openedKey(tracker) == "a")
        #expect(!tracker.holdsFallen(move))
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
    let rows = [timelineRow("a", at: 0), timelineRow("late", at: 0.5), timelineRow("b", at: 10), timelineRow("c", at: 31), timelineRow("d", at: 40), timelineRow("e", at: 50)]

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
        screen.replace(rows + [timelineRow("f", at: 60)])
        tracker.rowsChanged(on: screen)
        #expect(screen.topKey == "c")
    }

    @Test(arguments: [true, false])
    func equalMovesOnTheSamePostKeepTheFurtherPosition(laterFirst: Bool) async throws {
        let store = try InfluxStore.inMemory()
        let view = SavedView.allID
        var earlier = place("late", at: 0.5)
        var later = place("late", at: 30)
        earlier.move = 4
        later.move = 4
        func delivery(_ place: ReadingPlace) throws -> FetchedSyncRecord {
            let payload = ReadingPlacePayload(viewID: view, mergeKey: place.mergeKey, sortDate: place.sortDate,
                                              updatedAt: t0, move: place.move, device: "remote")
            let record = SyncRecord(type: .readingPlace, key: view, payload: try SyncCoding.encode(payload, for: .readingPlace))
            return FetchedSyncRecord(record: record, systemFields: Data(String(place.sortDate.timeIntervalSince1970).utf8))
        }
        let first = laterFirst ? later : earlier
        _ = try await store.mergeSyncRecords([delivery(first)])
        let tracker = PlaceTracker(viewID: view)
        let screen = SimScreen(height: 1)
        screen.rows = rows
        tracker.begin(with: first)
        tracker.open(on: screen, marker: nil)
        let result = try await store.mergeSyncRecords([delivery(laterFirst ? earlier : later)])
        #expect(result.toSend.count == (laterFirst ? 1 : 0))
        let winner = try #require(try await store.readingPlace(viewID: view))
        #expect(winner.sortDate == later.sortDate)
        #expect(winner.move == 4)
        _ = tracker.arrived(winner, on: screen)
        #expect(screen.topKey == "c")
        let stale = try await store.moveReadingPlace(viewID: view, to: (rows[0].sortDate, "a"), knowing: .seen(earlier.identity))
        #expect(!stale.changed)
        let back = try await store.moveReadingPlace(viewID: view, to: (earlier.sortDate, earlier.mergeKey), knowing: .seen(winner.identity))
        #expect(back.changed)
        let chosen = try #require(try await store.readingPlace(viewID: view))
        #expect(chosen.move == 5)
        #expect(tracker.arrived(chosen, on: screen) == .followed)
        #expect(screen.topKey == "late")
    }

    @Test func seeingAnEarlierTieDoesNotMeanTheWindowSawTheWinner() {
        let tracker = PlaceTracker(viewID: SavedView.allID)
        let screen = SimScreen(height: 1)
        screen.rows = rows
        var earlier = place("late", at: 0.5)
        var later = place("late", at: 30)
        earlier.move = 4
        later.move = 4
        tracker.begin(with: earlier)
        tracker.open(on: screen, marker: nil)
        screen.isScrolling = true
        screen.top = 0
        tracker.readerScrolled(at: t0, on: screen)
        #expect(tracker.arrived(later, on: screen) == .stayed)
        screen.isScrolling = false
        #expect(tracker.save(from: screen, at: t0, because: "pause") == .stayedLocal)
        #expect(screen.topKey == "c")
    }

    @Test func deliberatelyReturningToTheEarlierPostMovesThePlace() async throws {
        let store = try InfluxStore.inMemory()
        let view = SavedView.allID
        let original = place("late", at: 30)
        try await store.moveReadingPlace(viewID: view, to: (original.sortDate, original.mergeKey))
        let stored = try #require(try await store.readingPlace(viewID: view))
        let tracker = PlaceTracker(viewID: view)
        let screen = SimScreen(height: 2)
        screen.rows = rows
        tracker.begin(with: stored)
        tracker.open(on: screen, marker: nil)
        #expect(screen.topKey == "c")

        // The reader chooses the post itself, now half an hour earlier
        // than the position where they last read it.
        screen.top = 1
        tracker.readerScrolled(at: t0, on: screen)
        if case .save(let save) = tracker.save(from: screen, at: t0, because: "pause") {
            #expect(save.place.sortDate == rows[1].sortDate)
            #expect(save.knowing == .seen(stored.identity))
        } else {
            Issue.record("The old and new places name the same post but stand on different rows")
        }
        let target = (rows[1].sortDate, rows[1].mergeKey)
        let unseen = try await store.moveReadingPlace(viewID: view, to: target, knowing: .seen(nil))
        #expect(!unseen.changed)
        let outcome = try await store.moveReadingPlace(viewID: view, to: target, knowing: .seen(stored.identity))
        #expect(outcome.changed)
        let updated = try #require(try await store.readingPlace(viewID: view))
        #expect(ReadingPosition.row(at: updated, in: rows) == 1)
        // Neither rounding on a round trip nor a later local copy
        // makes a second move.
        for offset in [-0.0001, 0, 60] {
            let same = try await store.moveReadingPlace(viewID: view, to: (target.0 + offset, target.1))
            #expect(!same.changed)
        }
    }

    @Test func anotherDeviceCanReturnToTheEarlierPostAfterItsPositionChanges() {
        let tracker = PlaceTracker(viewID: SavedView.allID)
        let screen = SimScreen(height: 2)
        screen.rows = rows
        tracker.begin(with: place("late", at: 30))
        tracker.open(on: screen, marker: nil)
        #expect(screen.topKey == "c")
        var chosen = place("late", at: 0.5)
        chosen.move = 1
        #expect(tracker.arrived(chosen, on: screen) == .followed)
        #expect(screen.topKey == "late")
        var echo = chosen
        echo.sortDate += 0.0001
        echo.move += 1
        #expect(tracker.arrived(echo, on: screen) == .ignored)

        // A second window opens before the write finishes. Its first
        // delivery can still be the place that this move replaces.
        let opening = PlaceTracker(viewID: SavedView.allID)
        let old = place("late", at: 30)
        opening.begin(with: old, writing: chosen)
        opening.arrivedBeforeOpening(old)
        opening.open(on: screen, marker: nil)
        #expect(screen.topKey == "late")
    }
}
