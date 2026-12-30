// The Timeline menu's jumps and the unread pill, driven through the shared controller with
// a stand-in for the platform view.
import CoreGraphics
import Foundation
import InfluxKit
import Synchronization
import Testing
@testable import Influx

@MainActor
@Test func jumpsGoToTheNewestRowsTheMarkerAndBack() async throws {
    let (timeline, surface, _) = try await openTimeline()
    let model = timeline.model
    let bottom = model.totalHeight - surface.viewportHeight
    // No marker yet, so it opened on the newest rows, with nowhere to go back to.
    #expect(isNear(surface.viewportTop, bottom))
    #expect(!timeline.canJumpBack)

    // The reader reads from the top down to the middle, then goes back up
    // to look at something older; the marker stays where they had got to.
    let middle = model.count / 2, early = model.count / 10
    surface.scroll(to: 0)
    surface.scroll(to: model.offsets[middle])
    surface.scroll(to: model.offsets[early])

    timeline.jumpToMarker()
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
    #expect(timeline.canJumpBack)
    timeline.jumpBack()
    #expect(isNear(surface.viewportTop, model.offsets[early]))
    // Going back is a jump too, so going back again returns.
    timeline.jumpBack()
    #expect(isNear(surface.viewportTop, model.offsets[middle]))

    timeline.jumpToNewest()
    #expect(isNear(surface.viewportTop, bottom))
    timeline.jumpBack()
    #expect(isNear(surface.viewportTop, model.offsets[middle]))

    // A jump that goes nowhere must preserve the way back.
    timeline.jumpToNewest()
    timeline.jumpToNewest()
    timeline.jumpBack()
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
}

/// The iOS status bar goes to the marker when the reader is back above it,
/// and to the newest rows otherwise, never to the oldest row at the top.
@MainActor
@Test func theStatusBarGoesToTheMarkerOrTheNewestRows() async throws {
    let (timeline, surface, _) = try await openTimeline()
    let model = timeline.model
    let bottom = model.totalHeight - surface.viewportHeight
    let middle = model.count / 2
    surface.scroll(to: 0)
    surface.scroll(to: model.offsets[middle])

    // At the marker already: on to the newest rows.
    timeline.statusBarTapped()
    #expect(isNear(surface.viewportTop, bottom))

    // Back above the marker: down to it.
    surface.scroll(to: model.offsets[model.count / 10])
    timeline.statusBarTapped()
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
}

/// Reading on and then back up before the save still saves how far the
/// reader got.
@MainActor
@Test func readingOnThenBackUpSavesTheFurthestRow() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    let readUpTo = model.rows[middle - 1].mergeKey
    surface.scroll(to: 0)
    surface.scroll(to: model.offsets[middle])
    surface.scroll(to: model.offsets[model.count / 10])
    timeline.stop()
    var saved: LastReadMarker?
    for _ in 0..<200 where saved?.mergeKey != readUpTo {
        try await Task.sleep(for: .milliseconds(10))
        saved = try await store.lastReadMarker(viewID: timeline.viewID)
    }
    #expect(saved?.mergeKey == readUpTo)
}

/// Sync can move the row the marker is on past rows not read yet, and the
/// store's marker stays behind them. Reading down to that row in the same
/// open timeline saves it again, so the rows before it don't stay unread.
@MainActor
@Test func aSavedRowThatSyncMovedOnIsSavedAgainWhenReached() async throws {
    let (timeline, surface, store) = try await openTimeline()
    defer { timeline.stop() }
    func waitForMarker(_ key: String) async throws {
        var saved: LastReadMarker?
        for _ in 0..<1000 where saved?.mergeKey != key {
            try await Task.sleep(for: .milliseconds(10))
            saved = try await store.lastReadMarker(viewID: timeline.viewID)
        }
        #expect(saved?.mergeKey == key)
    }
    let middle = timeline.model.count / 2
    let moved = timeline.model.rows[middle - 1].mergeKey, before = timeline.model.rows[middle - 2].mergeKey
    let end = try #require(timeline.model.rows.last).sortDate.addingTimeInterval(60)
    surface.scroll(to: 0)
    surface.scroll(to: timeline.model.offsets[middle])
    timeline.scrollPaused()
    try await waitForMarker(moved)

    // Another device placed the row first, below everything else.
    let placed = Date(timeIntervalSince1970: 1)
    let payload = try JSONSerialization.data(withJSONObject: [
        "mergeKey": moved, "sortDate": end.timeIntervalSinceReferenceDate, "placedAt": placed.timeIntervalSinceReferenceDate, "v": 1,
    ] as [String: Any])
    _ = try await store.mergeSyncRecords([
        FetchedSyncRecord(record: SyncRecord(type: .timelinePosition, key: moved, payload: payload), systemFields: Data("1".utf8)),
    ])
    try await waitFor { timeline.model.rows.last?.mergeKey == moved }
    try await waitForMarker(before)

    surface.scroll(to: timeline.model.totalHeight - surface.viewportHeight)
    timeline.scrollPaused()
    try await waitForMarker(moved)
}

/// Only the reader's own scrolling moves the marker: jumping to the newest
/// rows and leaving doesn't mark everything read.
@MainActor
@Test func jumpingToTheNewestRowsLeavesTheMarker() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    let readUpTo = model.rows[middle - 1].mergeKey
    surface.scroll(to: 0)
    surface.scroll(to: model.offsets[middle])
    timeline.jumpToNewest()
    timeline.stop()

    var saved: LastReadMarker?
    for _ in 0..<200 where saved?.mergeKey != readUpTo {
        try await Task.sleep(for: .milliseconds(10))
        saved = try await store.lastReadMarker(viewID: timeline.viewID)
    }
    #expect(saved?.mergeKey == readUpTo)
}

/// Going up from the newest rows a timeline opened on reads nothing: the
/// first steps are still at the bottom, and once counted they held the
/// marker on the last row, so the view reopened at the bottom. With
/// no marker yet, the place the reader went back to is the one kept.
@MainActor
@Test func goingUpFromTheNewestRowsKeepsThatPlace() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let bottom = model.totalHeight - surface.viewportHeight
    let target = model.count / 2
    // Up a few points at a time at first, as a drag starts.
    var top = bottom
    for step: CGFloat in [2, 4, 8, 16, 40, 80] {
        top -= step
        surface.scroll(to: top)
    }
    surface.scroll(to: model.offsets[target] + 300)
    surface.scroll(to: model.offsets[target])
    timeline.stop()

    let place = model.rows[target - 1].mergeKey
    var saved: LastReadMarker?
    for _ in 0..<200 where saved?.mergeKey != place {
        try await Task.sleep(for: .milliseconds(10))
        saved = try await store.lastReadMarker(viewID: timeline.viewID)
    }
    #expect(saved?.mergeKey == place)
}

/// Going back up after reading on keeps the furthest row read, even in a
/// timeline that had no marker yet.
@MainActor
@Test func goingUpAfterReadingDownToTheBottomKeepsTheLastRow() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let bottom = model.totalHeight - surface.viewportHeight
    surface.scroll(to: 0)
    surface.scroll(to: bottom)
    surface.scroll(to: bottom - 1000)
    timeline.stop()

    let last = try #require(model.rows.last).mergeKey
    var saved: LastReadMarker?
    for _ in 0..<200 where saved?.mergeKey != last {
        try await Task.sleep(for: .milliseconds(10))
        saved = try await store.lastReadMarker(viewID: timeline.viewID)
    }
    #expect(saved?.mergeKey == last)
}

// MARK: - Unread pill

/// The view counts visible unread rows as well as those below the screen.
/// Returning to older rows still offers the jump but cannot raise the count.
@MainActor
@Test func theUnreadPillUsesTheViewTallyOnlyWhileThereAreRowsBelow() async throws {
    let (timeline, surface, _) = try await openTimeline()
    let model = timeline.model
    timeline.setViewUnread(10)
    #expect(surface.unread == 0)

    surface.scroll(to: model.offsets[model.count / 2])
    timeline.scrollPaused()
    #expect(surface.unread == 10)
    surface.scroll(to: model.offsets[model.count / 10])
    timeline.scrollPaused()
    #expect(surface.unread == 10)

    // A new tally, even with no change of position or row count.
    timeline.setViewUnread(7)
    #expect(surface.unread == 7)
    timeline.setViewUnread(0)
    #expect(surface.unread == 0)
    timeline.setViewUnread(3)
    #expect(surface.unread == 3)
    timeline.jumpToNewest()
    try await waitFor { surface.unread == 0 }
}

// MARK: - The reading place

/// The row at the top of the screen is saved as the place once scrolling
/// pauses, going back up as well as down.
@MainActor
@Test func thePlaceFollowsTheReaderBothWays() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2, early = model.count / 10
    surface.scroll(to: model.offsets[middle])
    try await waitForPlace(model.rows[middle].mergeKey, in: store)
    surface.scroll(to: model.offsets[early])
    try await waitForPlace(model.rows[early].mergeKey, in: store)
    // The marker stays where the reader had read to.
    #expect(timeline.markerKey == model.rows[middle - 1].mergeKey)
}

/// A place another device moved to takes a still reader there, forward
/// or back, and Jump Back returns.
@MainActor
@Test func aPlaceFromAnotherDeviceMovesAStillReaderEitherWay() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await waitFor { timeline.placeKey == model.rows[middle].mergeKey }
    // Stored too, before another device's place arrives: a save still on
    // its way would land after it and put this row back.
    try await waitForPlace(model.rows[middle].mergeKey, in: store)

    let ahead = model.rows[middle + 30]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (ahead.sortDate, ahead.mergeKey), at: Date().addingTimeInterval(1))
    try await waitFor { isNear(surface.viewportTop, model.offsets[middle + 30]) }
    #expect(timeline.canJumpBack)

    let back = model.rows[10]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (back.sortDate, back.mergeKey), at: Date().addingTimeInterval(2))
    try await waitFor { isNear(surface.viewportTop, model.offsets[10]) }
    timeline.jumpBack()
    #expect(isNear(surface.viewportTop, model.offsets[middle + 30]))
    // Going back was the reader's own move, so it's the place now.
    try await waitForPlace(ahead.mergeKey, in: store)
}

/// A place whose row isn't here yet goes to the nearest row, and then to
/// its own row once that arrives.
@MainActor
@Test func aPlaceWhoseRowArrivesLaterIsReachedWhenItDoes() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await waitFor { timeline.placeKey == model.rows[middle].mergeKey }
    // Stored too, before another device's place arrives: a save still on
    // its way would land after it and put this row back.
    try await waitForPlace(model.rows[middle].mergeKey, in: store)

    let last = try #require(model.rows.last)
    let newer = SeedFeed.newer(count: 20, after: last.sortDate, batch: 1)
    let target = newer[10]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (target.publishedAt, target.mergeKey), at: Date().addingTimeInterval(1))
    // Not here yet: the newest row stands in.
    try await waitFor { isNear(surface.viewportTop, model.totalHeight - surface.viewportHeight) }

    _ = try await store.insert(newer)
    try await waitFor { model.index(of: target.mergeKey).map { isNear(surface.viewportTop, model.offsets[$0]) } ?? false }
}

/// A place whose own row this device doesn't have yet stands in at the
/// row nearest its date. Rows that arrive before its own row moves that
/// row, and the screen goes with it rather than holding the row that
/// stood in before. On opening, the rest of the timeline filling in
/// around the first rows did this: the place stood in at the last of those
/// rows, the rows after them went in below it, and the screen stayed 31
/// rows above the newest (influx-dev #125).
@MainActor
@Test func aPlaceWithoutItsRowFollowsTheRowStandingInForIt() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await waitForPlace(model.rows[middle].mergeKey, in: store)

    // The other device's place, a day on from this device's newest row,
    // and not on this device yet: the newest row stands in.
    let last = try #require(model.rows.last)
    let target = try #require(SeedFeed.newer(count: 1, after: last.sortDate.addingTimeInterval(86_400), batch: 1).first)
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (target.publishedAt, target.mergeKey), at: Date().addingTimeInterval(1))
    try await waitFor { isNear(surface.viewportTop, model.totalHeight - surface.viewportHeight) }

    // Posts from before the place arrive after the row standing in, but
    // not the place's own: the newest of them stands in now.
    let between = SeedFeed.newer(count: 40, after: last.sortDate, batch: 2)
    #expect(between.allSatisfy { $0.publishedAt < target.publishedAt })
    _ = try await store.insert(between)
    try await waitFor { model.index(of: between[39].mergeKey) != nil }
    try await waitFor { isNear(surface.viewportTop, model.totalHeight - surface.viewportHeight) }

    // Nothing the reader did, so nothing goes up over the place.
    try await Task.sleep(for: .milliseconds(800))
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == target.mergeKey)
}

/// A place among this device's newest rows can't be brought to the top of
/// the screen, which stops at the bottom with older rows above it. When
/// the rows this device was missing before it arrive, the screen goes on
/// to the place rather than holding the row that was at the top, and no
/// older place is sent over it (influx-dev #111).
@MainActor
@Test func aPlaceAmongTheNewestRowsIsKeptAsMissingRowsArriveBeforeIt() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    // Taller than any one row, so at the bottom of the timeline the row at
    // the top of the screen is an older one, as on a phone with short rows.
    surface.viewportHeight = 3_000
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await waitForPlace(model.rows[middle].mergeKey, in: store)

    // The other device's place, a day on from this device's newest row.
    let last = try #require(model.rows.last)
    let target = try #require(SeedFeed.newer(count: 1, after: last.sortDate.addingTimeInterval(86_400), batch: 1).first)
    _ = try await store.insert([target])
    try await waitFor { model.rows.last?.mergeKey == target.mergeKey }
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (target.publishedAt, target.mergeKey), at: Date().addingTimeInterval(1))
    try await waitFor { isNear(surface.viewportTop, model.totalHeight - surface.viewportHeight) }
    let top = model.row(at: surface.viewportTop)
    try #require(model.rows[top].mergeKey != target.mergeKey)

    // The posts in between, which this device hadn't fetched yet.
    let between = SeedFeed.newer(count: 40, after: last.sortDate, batch: 2)
    #expect(between.allSatisfy { $0.publishedAt < target.publishedAt })
    _ = try await store.insert(between)
    try await waitFor { model.index(of: between[39].mergeKey) != nil }
    try await waitFor { isNear(surface.viewportTop, model.totalHeight - surface.viewportHeight) }
    #expect(model.row(at: surface.viewportTop) > model.index(of: between[0].mergeKey) ?? .max)

    // Nothing the reader did, so nothing goes up over the place.
    try await Task.sleep(for: .milliseconds(800))
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == target.mergeKey)
}

/// A place from another device that the screen can't show at its top yet
/// waits for the posts before it, which holds the "Syncing in Progress"
/// screen while a fetch runs; once newer rows let it reach the top, it no
/// longer does (influx-dev #119).
@MainActor
@Test func aPlaceAmongTheNewestRowsWaitsForThePostsBeforeIt() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    surface.viewportHeight = 3_000
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await waitForPlace(model.rows[middle].mergeKey, in: store)
    #expect(!timeline.waitsForPostsBeforePlace)

    let last = try #require(model.rows.last)
    let target = try #require(SeedFeed.newer(count: 1, after: last.sortDate.addingTimeInterval(86_400), batch: 1).first)
    _ = try await store.insert([target])
    try await waitFor { model.rows.last?.mergeKey == target.mergeKey }
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (target.publishedAt, target.mergeKey), at: Date().addingTimeInterval(1))
    try await waitFor { timeline.waitsForPostsBeforePlace }

    // Enough newer rows that the place can be at the top.
    _ = try await store.insert(SeedFeed.newer(count: 40, after: target.publishedAt, batch: 2))
    try await waitFor { model.index(of: target.mergeKey).map { isNear(surface.viewportTop, model.offsets[$0]) } ?? false }
    #expect(!timeline.waitsForPostsBeforePlace)
}

/// A follow that stops short of the place, as when rows arrive while it
/// animates and the timeline holds the row at the top by then, still ends
/// on the place, and no older row is sent over it (influx-dev #119).
@MainActor
@Test func aFollowCutShortStillEndsOnThePlace() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await waitForPlace(model.rows[middle].mergeKey, in: store)

    // Close enough that the follow animates, and the animation hasn't run
    // when the next rows go in.
    surface.animationsLand = false
    let ahead = model.rows[middle + 1]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (ahead.sortDate, ahead.mergeKey), at: Date().addingTimeInterval(1))
    try await waitFor { surface.pendingAnimation != nil }
    #expect(isNear(surface.viewportTop, model.offsets[middle]))

    // A relayout holds the row at the top, which ends the animation there.
    timeline.use(RowEnvironment(width: 375, scale: 2, dark: false, typography: Typography()))
    try await waitFor { surface.pendingAnimation == nil && isNear(surface.viewportTop, model.offsets[middle + 1]) }
    #expect(model.rows[model.row(at: surface.viewportTop)].mergeKey == ahead.mergeKey)

    // Nothing the reader did, so nothing goes up over the place.
    try await Task.sleep(for: .milliseconds(800))
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == ahead.mergeKey)
}

/// A place arrives from another device while the reader here is mid-move.
/// They aren't taken anywhere until they stop. Where they stop is short of
/// that place, which this screen never showed, so the move stays on this
/// device and the screen is taken to the place (ADR 0028). Before, the
/// later move won by the clock and took every device back with it.
@MainActor
@Test func aMoveMadeWithoutSeeingThePlaceStaysHereAndTheScreenGoesToIt() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])

    let other = model.rows[middle + 30]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (other.sortDate, other.mergeKey))
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
    try await waitFor { isNear(surface.viewportTop, model.offsets[middle + 30]) }
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == other.mergeKey)

    // Going back from the place itself is the reader's choice, and stands.
    surface.scroll(to: model.offsets[middle])
    try await waitForPlace(model.rows[middle].mergeKey, in: store)
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
}

/// The same, but the reader stops beyond the place that arrived: reading
/// on stands, seen or not.
@MainActor
@Test func readingOnPastAPlaceThatArrivedMidMoveStands() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])

    let behind = model.rows[middle - 30]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (behind.sortDate, behind.mergeKey))
    try await waitForPlace(model.rows[middle].mergeKey, in: store)
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.move == 2)
}

/// A place this device hasn't reached: its post isn't here, and is dated
/// after every row that is, as when another device has fetched further.
/// The newest rows stand in. Scrolling about there moves nothing anywhere
/// else, and the reader isn't pulled back each time they stop
/// (influx-dev #131).
@MainActor
@Test func aDeviceThatHasNotReachedThePlaceCannotMoveIt() async throws {
    let (timeline, surface, store) = try await openTimeline { store in
        try await store.moveReadingPlace(viewID: SavedView.allID, to: (Date().addingTimeInterval(86_400), "post:not-here-yet"))
    }
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await Task.sleep(for: .milliseconds(900))
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == "post:not-here-yet")
    #expect(try await store.pendingSyncChanges().filter { $0.type == .readingPlace }.count == 1)
}

/// The view moving itself, as when a device comes back after a gap and
/// re-anchors while rows load, isn't the reader moving: a newer place from
/// another device still takes the reader there, and the old place isn't
/// sent over it.
@MainActor
@Test func aViewThatMovesItselfStillFollowsAnotherDevice() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await waitForPlace(model.rows[middle].mergeKey, in: store)

    surface.nudge(to: model.offsets[middle - 20])
    let newer = model.rows[middle + 30]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (newer.sortDate, newer.mergeKey), at: Date().addingTimeInterval(1))
    try await waitFor { isNear(surface.viewportTop, model.offsets[middle + 30]) }
    // The pause after the nudge must not send the old row back up.
    try await Task.sleep(for: .milliseconds(800))
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == newer.mergeKey)
}

/// A save runs after the move, once the scroll has paused, and is stamped
/// with when the reader moved, not when it ran (influx-dev #125).
@MainActor
@Test func aSaveIsStampedWithWhenTheReaderMoved() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    let before = Date()
    surface.scroll(to: model.offsets[middle])
    let moved = Date()
    try await waitForPlace(model.rows[middle].mergeKey, in: store)
    let saved = try #require(try await store.readingPlace(viewID: timeline.viewID))
    // It waited 500 ms for the pause. The store keeps milliseconds, so a
    // stamp from the same millisecond as `before` reads a little earlier.
    #expect(saved.updatedAt >= before.addingTimeInterval(-0.001))
    #expect(saved.updatedAt <= moved.addingTimeInterval(0.25))
    #expect(saved.move == 1)
}

/// A phone locked straight after a scroll: the place is saved as the app
/// is put away, without the pause after the scroll, and is ready to go to
/// iCloud. Left to the pause, it stayed on the phone and the Mac opened on
/// the place before it (influx-dev #125).
@MainActor
@Test func leavingSavesThePlaceAtOnce() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    let before = Date()
    surface.scroll(to: model.offsets[middle])
    let moved = Date()
    await TimelineController.saveAllForLeaving()
    let saved = try #require(try await store.readingPlace(viewID: timeline.viewID))
    #expect(saved.mergeKey == model.rows[middle].mergeKey)
    // Stamped with the move, for the journal, to the millisecond.
    #expect(saved.updatedAt >= before.addingTimeInterval(-0.001))
    #expect(saved.updatedAt <= moved.addingTimeInterval(0.25))
    #expect(try await store.pendingSyncChanges().contains { $0.type == .readingPlace })
}

/// Leaving a timeline the reader hasn't moved writes no place: opening and
/// following aren't moves, and a place written for them would be the
/// latest and win everywhere.
@MainActor
@Test func leavingWithoutMovingSavesNoPlace() async throws {
    let (timeline, surface, store) = try await openTimeline()
    surface.nudge(to: timeline.model.offsets[timeline.model.count / 2])
    await TimelineController.saveAllForLeaving()
    #expect(try await store.readingPlace(viewID: timeline.viewID) == nil)
    #expect(try await store.pendingSyncChanges().contains { $0.type == .readingPlace } == false)
    #expect(try await store.lastReadMarker(viewID: timeline.viewID) == nil)
}

/// A layout callback or a Find result between the last drag and its
/// delayed save must never become the place that the other device opens.
@MainActor
@Test(arguments: [false, true])
func aPassiveMoveBeforeTheSaveKeepsTheLastReaderPosition(find: Bool) async throws {
    let (timeline, surface, store) = try await openTimeline()
    defer { timeline.stop() }
    let model = timeline.model
    let read = model.count / 4, other = model.count * 3 / 4
    surface.scroll(to: model.offsets[read])
    if find {
        #expect(timeline.jump(toResult: model.rows[other].mergeKey))
    } else {
        surface.nudge(to: model.offsets[other])
    }
    await timeline.saveForLeaving()
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == model.rows[read].mergeKey)
    #expect(try await store.lastReadMarker(viewID: timeline.viewID)?.mergeKey == model.rows[read - 1].mergeKey)
}

/// A library can age out between visits and refill after sync has already
/// brought the shared place. Opening logic ran before the old rows expired.
@MainActor
@Suite struct TimelineRefillTests {
    @Test(arguments: [false, true])
    func anElasticPullWithoutReadingAnotherPostDoesNotPublishAPlace(empty: Bool) async throws {
        let (timeline, surface, store) = try await openTimeline()
        defer { timeline.stop() }
        if empty {
            try await store.save(sources: [], removing: SeedFeed.sources.map(\.id))
            try await waitFor { timeline.model.count == 0 }
        }
        let edge = max(0, timeline.model.totalHeight - surface.viewportHeight)
        surface.isReaderInput = true
        surface.viewportTop = edge + 240
        timeline.scrolled()
        surface.isReaderInput = false
        if empty {
            surface.viewportTop = 0
            timeline.scrolled()
            try await SeedFeed.load(into: store, count: 200)
            try await waitFor { timeline.model.count > 0 }
        }
        // The phone can lock while the collection is still stretched.
        await timeline.saveForLeaving()
        #expect(try await store.readingPlace(viewID: timeline.viewID) == nil)
        #expect(try await store.lastReadMarker(viewID: timeline.viewID) == nil)
    }

    @Test(arguments: [true, false])
    func aWheelNotchDuringARemoteFollowCanAdvanceButCannotRewindAnUnseenPlace(advances: Bool) async throws {
        let (timeline, surface, store) = try await openTimeline()
        defer { timeline.stop() }
        let model = timeline.model
        let middle = model.count / 2
        surface.scroll(to: model.offsets[middle])
        await timeline.saveForLeaving()

        surface.animationsLand = false
        let incoming = model.rows[advances ? middle + 1 : middle - 1]
        let destination = advances ? middle + 3 : middle - 12
        try await store.moveReadingPlace(viewID: timeline.viewID, to: (incoming.sortDate, incoming.mergeKey))
        try await waitFor { surface.pendingAnimation != nil }

        // A mouse notch, keyboard or assistive scroll moves the screen
        // without entering the platform's live drag state.
        timeline.readerWillScroll()
        surface.isReaderInput = true
        surface.setViewportTop(model.offsets[destination], animated: false)
        surface.isReaderInput = false
        await timeline.saveForLeaving()
        let shared = try await store.readingPlace(viewID: timeline.viewID)
        #expect(shared?.mergeKey == (advances ? model.rows[destination].mergeKey : incoming.mergeKey))
        if !advances { #expect(isNear(surface.viewportTop, model.offsets[middle - 1])) }
    }

    @Test func aReturnFinishesAnInterruptedFollowBeforeReportingThePlacePresented() async throws {
        let (timeline, surface, store) = try await openTimeline()
        defer { timeline.stop() }
        let model = timeline.model
        let middle = model.count / 2
        surface.scroll(to: model.offsets[middle])
        await timeline.saveForLeaving()
        surface.animationsLand = false
        let ahead = model.rows[middle + 1]
        try await store.moveReadingPlace(viewID: timeline.viewID, to: (ahead.sortDate, ahead.mergeKey))
        try await waitFor { surface.pendingAnimation != nil }
        #expect(isNear(surface.viewportTop, model.offsets[middle]))
        #expect(await TimelineController.placesPresented(in: store))
        #expect(surface.pendingAnimation == nil)
        #expect(isNear(surface.viewportTop, model.offsets[middle + 1]))
    }

    @Test func aReturnRestoresADriftedResolvedPlaceUnderTheCover() async throws {
        let (timeline, surface, store) = try await openTimeline()
        defer { timeline.stop() }
        let model = timeline.model
        let middle = model.count / 2
        surface.scroll(to: model.offsets[middle])
        await timeline.saveForLeaving()
        // A non-reader offset drift while away must not be revealed when the
        // syncing cover lifts, even though the place is already resolved.
        surface.nudge(to: model.offsets[middle - 15])
        #expect(isNear(surface.viewportTop, model.offsets[middle - 15]))
        #expect(await TimelineController.placesPresented(in: store))
        #expect(isNear(surface.viewportTop, model.offsets[middle]))
    }

    @Test func aReturnKeepsAPartialRowPauseAndAnActiveFindResult() async throws {
        let (timeline, surface, store) = try await openTimeline()
        defer { timeline.stop() }
        let model = timeline.model
        let middle = model.count / 2
        let inset = min(20, model.geometries[middle].height / 4)
        let paused = model.offsets[middle] + inset
        surface.scroll(to: paused)
        await timeline.saveForLeaving()
        #expect(await TimelineController.placesPresented(in: store))
        #expect(isNear(surface.viewportTop, paused))

        // Viewing a Find result intentionally leaves the shared place behind;
        // returning must not snap away from that result.
        let found = model.rows[middle - 20].mergeKey
        #expect(timeline.jump(toResult: found))
        let resultTop = surface.viewportTop
        #expect(abs(resultTop - model.offsets[middle]) > 100)
        #expect(await TimelineController.placesPresented(in: store))
        #expect(isNear(surface.viewportTop, resultTop))
    }

    @Test func aPlaceArrivingWhileAnOpenTimelineIsEmptyIsShownWhenItRefills() async throws {
        let (timeline, surface, store) = try await openTimeline()
        defer { timeline.stop() }
        let target = timeline.model.rows[timeline.model.count / 3]
        try await store.save(sources: [], removing: SeedFeed.sources.map(\.id))
        try #require(try await store.rows(inView: timeline.viewID).isEmpty)
        try await waitFor { timeline.model.count == 0 }
        try await store.moveReadingPlace(viewID: timeline.viewID, to: (target.sortDate, target.mergeKey))
        try await waitFor { timeline.placeKey == target.mergeKey }
        #expect(await !TimelineController.placesPresented(in: store))
        try await SeedFeed.load(into: store, count: 200)
        let restored = try await index(of: target.mergeKey, in: timeline)
        // The first refilled snapshot must already show the place. A
        // later idle scroll callback would move a screen the reader saw.
        #expect(isNear(surface.viewportTop, timeline.model.offsets[restored]))
        #expect(await TimelineController.placesPresented(in: store))
    }
}

/// Resting a finger on the phone while the Mac sends an earlier place
/// must not publish the phone's scroll offset as a new forward move.
@MainActor
@Test func aTouchWithoutScrollingFollowsOnRelease() async throws {
    let (timeline, surface, store) = try await openTimeline()
    defer { timeline.stop() }
    let target = timeline.model.count / 3
    let row = timeline.model.rows[target]
    let before = surface.viewportTop
    surface.isScrolling = true
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (row.sortDate, row.mergeKey))
    try await waitFor { timeline.placeKey == row.mergeKey }
    try await Task.sleep(for: .milliseconds(650))
    #expect(surface.viewportTop == before)
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.move == 1)
    #expect(await !TimelineController.placesPresented(in: store))
    surface.isScrolling = false
    try await waitFor { isNear(surface.viewportTop, timeline.model.offsets[target]) }
    #expect(await TimelineController.placesPresented(in: store))
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.move == 1)
}

/// The reader reads on at the Mac. The phone hasn't synced, and still
/// shows where it was; a scroll there, short of the Mac's place, is saved
/// and waits to go up. When the two meet, neither device knew of the
/// other's move, and the one further along stands: both end on the Mac's
/// place. Decided by the clock, the phone's scroll was the later move and
/// took both devices back to old posts (influx-dev #125).
@MainActor
@Test func aScrollOnAPhoneThatHadNotCaughtUpLosesToReadingOnAtTheMac() async throws {
    let server = InMemorySyncServer()
    let mac = try InfluxStore.inMemory()
    try await SeedFeed.load(into: mac, count: 200)
    let (timeline, surface, phone) = try await openTimeline()
    let phoneSync = SyncCoordinator(store: phone, server: server)
    let macSync = SyncCoordinator(store: mac, server: server)
    try await macSync.sync()
    try await phoneSync.sync()

    let model = timeline.model
    let middle = model.count / 2
    let later = model.rows[middle + 30]
    try await mac.moveReadingPlace(viewID: timeline.viewID, to: (later.sortDate, later.mergeKey))
    try await macSync.sync()

    surface.scroll(to: model.offsets[middle])
    try await waitForPlace(model.rows[middle].mergeKey, in: phone)
    for _ in 0..<2 {
        try await phoneSync.sync()
        try await macSync.sync()
    }
    #expect(try await mac.readingPlace(viewID: timeline.viewID)?.mergeKey == later.mergeKey)
    try await waitForPlace(later.mergeKey, in: phone)
    try await waitFor { isNear(surface.viewportTop, model.offsets[middle + 30]) }
}

/// A marker from another device moves what Jump to Marker goes to, not
/// the reader.
@MainActor
@Test func aMarkerFromAnotherDeviceLeavesTheReaderWhereTheyAre() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle])
    try await waitFor { timeline.markerKey == model.rows[middle - 1].mergeKey }

    let read = model.rows[middle + 29]
    try await store.moveLastReadMarker(viewID: timeline.viewID, to: (read.sortDate, read.mergeKey))
    try await waitFor { timeline.markerKey == read.mergeKey }
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
    timeline.jumpToMarker()
    #expect(isNear(surface.viewportTop, model.offsets[middle + 30]))
}

/// The row at the top of the reader's screen, mostly scrolled past, is one
/// another device stored first and put far earlier. Sync moves it there.
/// It used to go at once: holding it took the reader back to posts they
/// had read hours before (influx-dev #125), and holding the rows that
/// stayed instead jumped the screen when the whole screen moved, as a
/// refresh's late rows do (influx-dev #324). Now it stays on the screen
/// until the reader scrolls it off, and then moves with nothing on the
/// screen moving.
@MainActor
@Test func aTopRowThatSyncMovesAwayStaysUntilTheReaderScrollsOn() async throws {
    let server = InMemorySyncServer()
    let mac = try InfluxStore.inMemory()
    try await SeedFeed.load(into: mac, count: 200)
    let (timeline, surface, phone) = try await openTimeline()
    let model = timeline.model
    let source = try #require(SeedFeed.sources.first { $0.kind != .rss })
    let newest = try #require(model.rows.last).sortDate
    func boosted(by booster: String, at date: Date) -> Item {
        Item(sourceID: source.id, remoteID: "boost-\(booster)", kind: .post, mergeKey: "post:moved",
             authorName: "Ana Ruiz", authorHandle: "@ana", body: "Boosted",
             publishedAt: model.rows[0].sortDate, fetchedAt: date, sortDate: date, boostedBy: booster)
    }
    // The Mac saw the post first, boosted early on, and says where it put it.
    try await mac.insert([boosted(by: "Ben", at: model.rows[10].sortDate.addingTimeInterval(1))])
    try await SyncCoordinator(store: mac, server: server).sync()
    // The phone hasn't heard: it sees a later boost, among its newest rows.
    let count = model.count
    try await phone.insert([boosted(by: "Cal", at: newest.addingTimeInterval(60))])
    try await phone.insert(SeedFeed.newer(count: 20, after: newest.addingTimeInterval(120), batch: 1))
    try await waitFor { model.count == count + 21 }
    let index = try #require(model.index(of: "post:moved"))
    try #require(index == count)

    // The reader has read most of the way past it, so the place is the next row.
    let next = model.rows[index + 1].mergeKey
    surface.scroll(to: model.offsets[index] + model.geometries[index].height * 0.75)
    try await waitForPlace(next, in: phone)
    let top = surface.viewportTop

    try await SyncCoordinator(store: phone, server: server).sync()
    let stored = try await phone.rows(inView: SavedView.allID)
    try #require((stored.firstIndex { $0.mergeKey == "post:moved" } ?? index) < 20)
    // The store has moved it; the screen hasn't.
    try await Task.sleep(for: .milliseconds(700))
    #expect(model.index(of: "post:moved") == index)
    #expect(isNear(surface.viewportTop, top))
    // Nothing was saved for it: the place is still the row they had reached.
    #expect(try await phone.readingPlace(viewID: timeline.viewID)?.mergeKey == next)

    // Scrolled off the screen, it moves, and the rows on the screen stay.
    surface.scroll(to: top + surface.viewportHeight)
    let reading = model.rows[model.row(at: surface.viewportTop)].mergeKey
    let readingIndex = try #require(model.index(of: reading))
    let inset = model.offsets[readingIndex] - surface.viewportTop
    try await waitFor { (model.index(of: "post:moved") ?? index) < 20 }
    let nowIndex = try #require(model.index(of: reading))
    #expect(isNear(model.offsets[nowIndex] - surface.viewportTop, inset))
}

/// A timeline opens on its reading place, even with a marker elsewhere.
@MainActor
@Test func aTimelineOpensOnItsReadingPlace() async throws {
    let (timeline, surface, _) = try await openTimeline { store in
        let rows = try await store.rows(inView: SavedView.allID)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (rows[150].sortDate, rows[150].mergeKey))
        try await store.moveReadingPlace(viewID: SavedView.allID, to: (rows[60].sortDate, rows[60].mergeKey))
    }
    try await waitFor { isNear(surface.viewportTop, timeline.model.offsets[60]) }
}

/// New rows at the bottom don't carry a reader there with them: the pill
/// counts them instead.
@MainActor
@Test func newRowsDoNotMoveAReaderAtTheBottom() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let bottom = model.totalHeight - surface.viewportHeight
    #expect(isNear(surface.viewportTop, bottom))
    let last = try #require(model.rows.last)
    let before = model.count
    _ = try await store.insert(SeedFeed.newer(count: 20, after: last.sortDate, batch: 1))
    try await waitFor { model.count == before + 20 }
    timeline.setViewUnread(20)
    try await waitFor { surface.unread == 20 }
    #expect(isNear(surface.viewportTop, bottom))
}

// MARK: - Find in timeline

/// A Find result is a jump that marks nothing read and leaves the reading
/// place, highlights the row, and offers the way back, which returns.
@MainActor
@Test func aFindResultMarksNothingAndGoesBack() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let early = model.count / 10, late = model.count * 9 / 10
    surface.scroll(to: 0)
    surface.scroll(to: model.offsets[early])
    try await waitForPlace(model.rows[early].mergeKey, in: store)
    let marker = timeline.markerKey

    #expect(timeline.jump(toResult: model.rows[late].mergeKey))
    #expect(model.row(at: surface.viewportTop + surface.viewportHeight / 4) == late)
    #expect(surface.flashed == [model.frame(ofRow: late)])
    #expect(timeline.offersReturn)
    // Past the save pause: still nothing read, and the place hasn't moved.
    try await Task.sleep(for: .milliseconds(700))
    #expect(timeline.markerKey == marker)
    #expect(try await store.readingPlace(viewID: SavedView.allID)?.mergeKey == model.rows[early].mergeKey)

    timeline.returnFromResult()
    #expect(isNear(surface.viewportTop, model.offsets[early]))
    #expect(!timeline.offersReturn)
    timeline.stop()
    try await Task.sleep(for: .milliseconds(100))
    #expect(try await store.lastReadMarker(viewID: SavedView.allID)?.mergeKey == marker)
    #expect(try await store.readingPlace(viewID: SavedView.allID)?.mergeKey == model.rows[early].mergeKey)
}

/// Scrolling on from a result makes that the reading place, and the way
/// back goes. A second result in a row still goes back to before the first.
@MainActor
@Test func scrollingOnFromAFindResultMakesItThePlace() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let early = model.count / 10, middle = model.count / 2, late = model.count * 9 / 10
    surface.scroll(to: model.offsets[early])
    try await waitForPlace(model.rows[early].mergeKey, in: store)

    timeline.jump(toResult: model.rows[late].mergeKey)
    timeline.jump(toResult: model.rows[middle].mergeKey)
    #expect(timeline.offersReturn)
    let resultTop = surface.viewportTop
    surface.scroll(to: resultTop + 40)
    #expect(!timeline.offersReturn)
    // Saved once scrolling pauses: a row by the result, not the old place.
    let near = Set(model.rows[(middle - 2)...(middle + 2)].map(\.mergeKey))
    var saved: ReadingPlace?
    for _ in 0..<1000 where !(saved.map { near.contains($0.mergeKey) } ?? false) {
        try await Task.sleep(for: .milliseconds(10))
        saved = try await store.readingPlace(viewID: SavedView.allID)
    }
    #expect(saved.map { near.contains($0.mergeKey) } == true)
    // Jump Back still knows where the reader was before the first result.
    timeline.jumpBack()
    #expect(isNear(surface.viewportTop, model.offsets[early]))
}

/// A result already on screen where it would go isn't a move, so there's
/// nothing to go back to; one no longer in the timeline goes nowhere.
@MainActor
@Test func aFindResultWhereTheReaderIsOffersNoWayBack() async throws {
    let (timeline, surface, _) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: model.offsets[middle] - surface.viewportHeight / 4)
    timeline.jumpToNewest()
    surface.scroll(to: model.offsets[middle] - surface.viewportHeight / 4)
    timeline.jump(toResult: model.rows[middle].mergeKey)
    #expect(!timeline.offersReturn)
    #expect(surface.flashed.count == 1)
    #expect(!timeline.jump(toResult: "no such row"))
}

/// A link back to a bookmark asks a timeline still opening to go to its row:
/// it goes there, highlighted, once the row is on screen. A row that isn't
/// in the timeline leaves the reader where they are.
@MainActor
@Test func aRevealBeforeTheTimelineOpensGoesToTheRow() async throws {
    let store = try InfluxStore.inMemory()
    try await SeedFeed.load(into: store, count: 200)
    let rows = try await store.rows(inView: SavedView.allID)
    let late = rows.count * 9 / 10
    let timeline = TimelineController(store: store)
    let surface = FakeSurface()
    surface.timeline = timeline
    timeline.surface = surface
    timeline.reveal(rows[late].mergeKey)
    timeline.start()
    timeline.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
    let model = timeline.model
    for _ in 0..<500 where surface.flashed.isEmpty || model.count != rows.count {
        try await Task.sleep(for: .milliseconds(10))
    }
    let index = try #require(model.index(of: rows[late].mergeKey))
    // On screen, highlighted once. (Rows filled in around the opening
    // window after the jump move its frame, but not what is on screen.)
    #expect(model.offsets[index] >= surface.viewportTop)
    #expect(model.offsets[index] < surface.viewportTop + surface.viewportHeight)
    #expect(surface.flashed.count == 1)

    let top = surface.viewportTop
    timeline.reveal("no such row")
    #expect(surface.viewportTop == top)
    #expect(surface.flashed.count == 1)
}

#if os(macOS)
/// The toolbar field is editable even before its focus change reaches Find.
@MainActor
@Test func typingBeforeToolbarFocusShowsMatchesAndEscapeClearsThem() async throws {
    let (timeline, _, _) = try await openTimeline()
    defer { timeline.stop() }
    let jumps = TimelineJumps()
    jumps.attach(timeline)
    let find = TimelineFind(jumps: jumps)
    find.query = "hairlines"
    try await waitFor { find.isCurrent }
    #expect(!find.results.isEmpty)
    #expect(find.showsResults)
    find.cancel()
    #expect(find.query.isEmpty)
    #expect(find.results.isEmpty)
    #expect(!find.showsResults)
}

@MainActor
@Test func keyboardMatchesWrapAndNeverUseAnEarlierQuery() async throws {
    let (timeline, _, _) = try await openTimeline()
    defer { timeline.stop() }
    let jumps = TimelineJumps()
    jumps.attach(timeline)
    let find = TimelineFind(jumps: jumps)
    find.begin()
    find.query = "hairlines"
    try await waitFor { find.isCurrent }
    try #require(!find.results.isEmpty)
    find.moveMatch(backward: true)
    #expect(find.selectedResult == find.results.last)
    find.moveMatch(backward: false)
    #expect(find.selectedResult == find.results.first)
    find.query = "zyzzyva"
    find.moveMatch(backward: false)
    #expect(find.selectedResult == nil)
    try await waitFor { find.isCurrent }
    #expect(find.results.isEmpty)
    find.moveMatch(backward: true)
    #expect(find.selectedResult == nil)
}

@MainActor
@Test(arguments: [false, true])
func returnOpensTheHighlightedMatchAfterRefreshOrResize(resize: Bool) async throws {
    let (timeline, surface, store) = try await openTimeline()
    defer { timeline.stop() }
    let jumps = TimelineJumps()
    jumps.attach(timeline)
    let find = TimelineFind(jumps: jumps)
    find.query = "Mastodon"
    try await waitFor { find.isCurrent }
    try #require(find.results.count > 1)
    find.moveMatch(backward: false)
    let key = try #require(find.selectedResult).mergeKey
    let count = find.matchCount
    let before = jumps.rowsChanged
    if resize {
        timeline.use(RowEnvironment(width: 375, scale: 2, dark: false, typography: Typography()))
    } else {
        let date = try #require(timeline.model.rows.last).sortDate.addingTimeInterval(60)
        let source = try #require(SeedFeed.sources.first { $0.kind == .blueskyFollowing })
        try await store.insert([Item(sourceID: source.id, remoteID: "extra", kind: .post, mergeKey: "extra",
                                     authorName: "Example", authorHandle: "@example", body: "Unrelated",
                                     publishedAt: date, fetchedAt: date)])
    }
    try await waitFor { jumps.rowsChanged > before }
    find.rowsChanged()
    try await waitFor { find.isCurrent }
    #expect(find.matchCount == count)
    #expect(find.selectedResult?.mergeKey == key)
    find.submit()
    try await waitFor { !surface.flashed.isEmpty }
    let index = try #require(timeline.model.index(of: key))
    #expect(surface.flashed.last == timeline.model.frame(ofRow: index))
}

@MainActor
@Test func findSelectionFollowsThePostOnlyInTheSameView() async throws {
    let (timeline, _, store) = try await openTimeline()
    timeline.stop() // Replace the rows ourselves, without a store observation.
    let model = timeline.model
    let jumps = TimelineJumps()
    jumps.attach(timeline)
    let find = TimelineFind(jumps: jumps)
    find.query = "Mastodon"
    try await waitFor { find.isCurrent }
    try #require(find.results.count > 2)
    find.moveMatch(backward: false)
    find.moveMatch(backward: false)
    let second = try #require(find.selectedResult).mergeKey
    func removeFirstMatch() async throws {
        let first = try #require(find.results.first)
        let through = try #require(model.index(of: first.mergeKey)) + 1
        model.replace(Array(model.rows.dropFirst(through)), geometries: Array(model.geometries.dropFirst(through)))
        find.rowsChanged()
        try await waitFor { find.isCurrent }
    }
    try await removeFirstMatch()
    #expect(find.selectedIndex == 0)
    #expect(find.selectedResult?.mergeKey == second)
    try await removeFirstMatch()
    #expect(find.selectedResult == nil)

    find.moveMatch(backward: false)
    try #require(find.selectedResult != nil)
    let other = TimelineController(store: store, viewID: SavedView.bookmarksID)
    other.model.replace(model.rows, geometries: model.geometries)
    jumps.attach(other)
    find.rowsChanged()
    try await waitFor { find.isCurrent }
    #expect(jumps.timeline === other)
    #expect(find.selectedResult == nil)
}
#endif

/// Typing searches the rows on screen off the main thread; choosing a
/// result closes Find and takes the timeline there.
@MainActor
@Test func findSearchesTheTimelineAndChoosingAResultGoesThere() async throws {
    let (timeline, surface, _) = try await openTimeline()
    let jumps = TimelineJumps()
    jumps.attach(timeline)
    let find = TimelineFind(jumps: jumps)
    find.begin()
    #expect(find.isPresented)
    #expect(!find.showsResults)
    find.query = "hairlines serifs"
    #expect(find.showsResults)
    try await waitFor { find.isCurrent }
    let expected = try SearchableRows(timeline.model.rows).results(for: TimelineSearch("hairlines serifs"))
    #expect(!expected.isEmpty)
    #expect(find.results.map(\.mergeKey) == expected.map(\.mergeKey))
    #expect(find.words == ["hairlines", "serifs"])

    // A word nothing has.
    find.query = "zyzzyva"
    try await waitFor { find.isCurrent }
    #expect(find.results.isEmpty)

    find.query = "hairlines"
    try await waitFor { find.isCurrent && !find.results.isEmpty }
    let chosen = try #require(find.results.first)
    find.choose(chosen)
    #expect(!find.isPresented)
    #expect(find.query.isEmpty)
    try await waitFor { jumps.offersReturn }
    let index = try #require(timeline.model.index(of: chosen.mergeKey))
    #expect(timeline.model.row(at: surface.viewportTop + surface.viewportHeight / 4) == index || isNear(surface.viewportTop, timeline.model.totalHeight - surface.viewportHeight))
}

/// Find's prepared rows belong to one timeline: another view's timeline,
/// even with the same row version, is searched afresh, so a row it doesn't
/// show is never offered. An open search runs again when rows change.
@MainActor
@Test func findSearchesTheTimelineShowingNow() async throws {
    let (all, _, store) = try await openTimeline()
    let jumps = TimelineJumps()
    jumps.attach(all)
    let find = TimelineFind(jumps: jumps)
    find.begin()
    find.query = "hairlines"
    try await waitFor { find.isCurrent && !find.results.isEmpty }
    let everywhere = find.results.map(\.mergeKey)

    let bookmarks = TimelineController(store: store, viewID: SavedView.bookmarksID)
    let surface = FakeSurface()
    surface.timeline = bookmarks
    bookmarks.surface = surface
    bookmarks.start()
    bookmarks.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
    let expected = try await store.rows(inView: SavedView.bookmarksID).count
    try await waitFor { bookmarks.model.count == expected }
    jumps.detach(all)
    jumps.attach(bookmarks)
    find.rowsChanged()
    let shown = Set(bookmarks.model.rows.map(\.mergeKey))
    try await waitFor { find.isCurrent && find.results.allSatisfy { shown.contains($0.mergeKey) } }
    #expect(find.results.count < everywhere.count)
    #expect(find.results.allSatisfy { shown.contains($0.mergeKey) })
    bookmarks.stop()
}

@MainActor
@Test func aMatchDeepInALinkStaysInTheExcerpt() {
    let text = "See https://example.com/" + String(repeating: "section/", count: 16) + "cafe/details for more"
    let excerpt = FindResultRow.excerpt(of: [text], words: ["cafe"])
    #expect(excerpt.hasPrefix("…"))
    #expect(excerpt.hasSuffix("/cafe/details for more"))
    #expect(excerpt.count < 70)
}

/// A result's text starts near the match when it's far in, and the
/// matching words are bold, ignoring case and accents.
@MainActor
@Test func aResultShowsTheTextAroundItsMatch() {
    let long = String(repeating: "word ", count: 40) + "the Café is open"
    let excerpt = FindResultRow.excerpt(of: ["", long], words: ["cafe"])
    #expect(excerpt.hasPrefix("…"))
    #expect(excerpt.hasSuffix("the Café is open"))
    #expect(excerpt.count < 70)
    let marked = FindResultRow.marked("the Café is open", ["cafe"])
    let bold = marked.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.map { String(marked[$0.range].characters) }
    #expect(bold == ["Café"])
    // Whole words only, as the search matches.
    let cats = FindResultRow.marked("A category of cats, and one cat.", ["cat"])
    let boldCats = cats.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.map { String(cats[$0.range].characters) }
    #expect(boldCats == ["cat"])
    #expect(FindResultRow.firstMatch(of: "#swift", in: "Loving #SwiftUI and #swift") != nil)
    #expect(FindResultRow.firstMatch(of: "cat", in: "category") == nil)
    // A tag in an address isn't one, but the same tag after it is.
    let address = "See https://example.com/page/#swift and #swift"
    #expect(FindResultRow.firstMatch(of: "#swift", in: String(address.dropLast(11))) == nil)
    #expect(FindResultRow.firstMatch(of: "#swift", in: address)?.upperBound == address.endIndex)
}

@MainActor
private func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<1000 {
        if condition() { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(condition())
}

/// Waits up to 10 s for the store's reading place to be the row `key`.
@MainActor
private func waitForPlace(_ key: String, in store: InfluxStore) async throws {
    var saved: ReadingPlace?
    for _ in 0..<1000 where saved?.mergeKey != key {
        try await Task.sleep(for: .milliseconds(10))
        saved = try await store.readingPlace(viewID: SavedView.allID)
    }
    #expect(saved?.mergeKey == key)
}

/// A post from the sample feed's first source, dated an hour before the
/// timeline's first row and fetched now: a row that arrives late.
private func latePost(_ id: String, in store: InfluxStore) async throws -> Item {
    let first = try #require(try await store.rows(inView: SavedView.allID).first)
    return Item(sourceID: first.sourceID, remoteID: id, kind: .post, mergeKey: id, authorName: "Late", authorHandle: "@late",
                body: id, publishedAt: first.sortDate.addingTimeInterval(-3_600), fetchedAt: Date())
}

/// Waits until the timeline shows the row `key`, and returns its index.
@MainActor
private func index(of key: String, in timeline: TimelineController) async throws -> Int {
    for _ in 0..<500 where timeline.model.index(of: key) == nil {
        try await Task.sleep(for: .milliseconds(10))
    }
    return try #require(timeline.model.index(of: key))
}


/// The timeline tells the store the last row on its screen, so a row that
/// a refresh brings late lands directly below it: not above the screen,
/// not between two rows on it, and not at the bottom of the timeline
/// (ADR 0041). The rows on screen stay where they are.
@MainActor
@Test func aLateRowLandsDirectlyBelowTheLastRowOnScreen() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    surface.scroll(to: 0)
    surface.scroll(to: model.offsets[model.count / 2])
    // The scroll pauses, as it does half a second after the last scroll.
    timeline.scrollPaused()
    let top = surface.viewportTop
    let visible = model.rows(in: top, height: surface.viewportHeight)
    let shown = model.rows[visible].map(\.mergeKey)
    let count = model.count
    try #require(visible.upperBound < count - 10)

    try await store.insert([latePost("late-1", in: store)], belowTheLine: true)
    #expect(try await index(of: "late-1", in: timeline) == visible.upperBound)
    #expect(model.count == count + 1)
    #expect(model.rows[visible].map(\.mergeKey) == shown)
    #expect(isNear(surface.viewportTop, top))
    #expect(model.count == count + 1)

    // The reader scrolls on a screen: the next late row lands below what
    // they see now.
    surface.scroll(to: top + surface.viewportHeight)
    // The scroll pauses, as it does half a second after the last scroll.
    timeline.scrollPaused()
    let later = model.rows(in: surface.viewportTop, height: surface.viewportHeight)
    try await store.insert([latePost("late-2", in: store)], belowTheLine: true)
    #expect(try await index(of: "late-2", in: timeline) == later.upperBound)
    timeline.stop()
}

/// While the reader scrolls, the screen moves on before a row being stored
/// is shown. A late row then lands two screens further down, so that it is
/// still below the screen when it arrives, not on it or above it.
@MainActor
@Test func aLateRowLandsFurtherDownWhileTheReaderScrolls() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    surface.scroll(to: 0)
    // Still scrolling when the row arrives.
    surface.isScrolling = true
    surface.isReaderInput = true
    surface.setViewportTop(model.offsets[model.count / 3], animated: false)
    let top = surface.viewportTop, height = surface.viewportHeight
    let ahead = model.row(at: top + height * (1 + TimelineController.scrollLead) - 0.5)
    try #require(ahead > model.rows(in: top, height: height).upperBound)
    try #require(ahead < model.count - 10)

    try await store.insert([latePost("late-1", in: store)], belowTheLine: true)
    #expect(try await index(of: "late-1", in: timeline) == ahead + 1)
    // The reader goes on a screen and a half before it is shown: it is
    // still below what they see.
    #expect(model.offsets[ahead + 1] >= top + height * 2.5)
    timeline.stop()
}

/// A reader at the bottom of the timeline sees what they always did: a late
/// row lands below the newest row.
@MainActor
@Test func aLateRowLandsBelowTheNewestRowForAReaderAtTheBottom() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let count = timeline.model.count
    let top = surface.viewportTop
    try await store.insert([latePost("late-1", in: store)], belowTheLine: true)
    #expect(try await index(of: "late-1", in: timeline) == count)
    #expect(isNear(surface.viewportTop, top))
    timeline.stop()
}

/// At launch the rows are read ahead, and the timeline shows its first
/// screen in the call that starts it. It tells the store what that screen
/// shows then, not at the reader's first scroll: a row that arrives late
/// before they touch it still lands below the screen.
@MainActor
@Test func aTimelineOpenedFromRowsReadAheadHoldsALateRowBeforeAnyScroll() async throws {
    let store = try InfluxStore.inMemory()
    try await SeedFeed.load(into: store, count: 200)
    let all = try await store.rows(inView: SavedView.allID)
    // The reader left off in the middle.
    let place = all[all.count / 2]
    _ = try await store.moveReadingPlace(viewID: SavedView.allID, to: (place.sortDate, place.mergeKey))
    let environment = RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography())
    let pending = TimelineOpening.read(from: store, expected: (environment, 600))
    _ = await pending.value
    let timeline = TimelineController(store: store, opening: pending)
    let surface = FakeSurface()
    surface.timeline = timeline
    timeline.surface = surface
    timeline.start()
    timeline.use(environment)
    for _ in 0..<500 where timeline.model.count != all.count {
        try await Task.sleep(for: .milliseconds(10))
    }
    let model = timeline.model
    try #require(model.count == all.count)
    try #require(isNear(surface.viewportTop, model.offsets[all.count / 2]))
    let visible = model.rows(in: surface.viewportTop, height: surface.viewportHeight)

    try await store.insert([latePost("late-1", in: store)], belowTheLine: true)
    #expect(try await index(of: "late-1", in: timeline) == visible.upperBound)
    timeline.stop()
}

/// A timeline that has closed holds no row down: only what its reader read
/// and where they stopped does, so a late row lands directly below the row
/// the view will open on.
@MainActor
@Test func aClosedTimelineHoldsOnlyByWhatWasReadAndWhereItStopped() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let middle = model.count / 2
    surface.scroll(to: 0)
    surface.scroll(to: model.offsets[middle])
    let place = model.rows[middle].mergeKey
    // The scroll pauses, as it does half a second after the last scroll.
    timeline.scrollPaused()
    let last = model.rows(in: surface.viewportTop, height: surface.viewportHeight).upperBound - 1
    let before = try await store.insert([latePost("late-0", in: store)], belowTheLine: true)
    try #require(before == 1)
    timeline.stop()
    // It holds its screen until the place and marker it saved are stored,
    // so no row can go by the ones from before them.
    await timeline.closing?.value
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == place)
    #expect(try await store.lastReadMarker(viewID: timeline.viewID)?.mergeKey == model.rows[middle - 1].mergeKey)

    try await store.insert([latePost("late-1", in: store)], belowTheLine: true)
    let rows = try await store.rows(inView: SavedView.allID).map(\.mergeKey)
    // While it was open: below the last row on its screen. Closed: below
    // the row it will open on.
    #expect(rows.firstIndex(of: "late-1") == middle + 1)
    #expect(rows.firstIndex(of: "late-0") == last + 2)
}

/// A timeline that closes while a place is still being written, after the
/// reader has moved again, saves that last move only when the first write
/// has answered. It holds its screen until that write has landed too.
@MainActor
@Test func aClosingTimelineWaitsForTheLastPlaceItSaves() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let first = model.count / 3, last = model.count / 2
    surface.scroll(to: 0)
    surface.scroll(to: model.offsets[first])
    // The pause starts the write of the first place; the reader moves on
    // and the timeline closes before it has answered.
    timeline.scrollPaused()
    surface.scroll(to: model.offsets[last])
    timeline.stop()
    await timeline.closing?.value
    #expect(try await store.readingPlace(viewID: timeline.viewID)?.mergeKey == model.rows[last].mergeKey)

    try await store.insert([latePost("late-1", in: store)], belowTheLine: true)
    let rows = try await store.rows(inView: SavedView.allID).map(\.mergeKey)
    #expect(rows.firstIndex(of: "late-1") == last + 1)
}

/// A view switch releases the platform controller. Finish the last move
/// even when the old scroll view never reports the end of its drag.
@MainActor
@Test func aDismantledTimelineFinishesSavingItsLastDrag() async throws {
    func closeDuringDrag() async throws -> (InfluxStore, String, Task<Void, Never>?) {
        let (timeline, surface, store) = try await openTimeline()
        let model = timeline.model
        let last = model.count / 2
        surface.scroll(to: model.offsets[model.count / 3])
        timeline.scrollPaused()
        surface.scroll(to: model.offsets[last])
        surface.isScrolling = true
        timeline.stop()
        return (store, model.rows[last].mergeKey, timeline.closing)
    }
    let (store, last, closing) = try await closeDuringDrag()
    await closing?.value
    #expect(try await store.readingPlace(viewID: SavedView.allID)?.mergeKey == last)
}

/// Scrolling back up from the furthest place the reader has been shows
/// a button with that place's time, and the button goes back there.
@MainActor
@Test func theScrollBackButtonReturnsToTheFurthestPlace() async throws {
    let (timeline, surface, _) = try await openTimeline()
    let model = timeline.model
    let bottom = model.totalHeight - surface.viewportHeight
    // Opened on the newest rows, with nothing to go back to.
    #expect(surface.scrollBack == nil)

    // A small move back while reading doesn't bring it up.
    surface.scroll(to: bottom - surface.viewportHeight * 0.3)
    #expect(surface.scrollBack == nil)

    // Two screens back up, it shows the time of the post at the top of
    // the screen they had got to.
    surface.scroll(to: bottom - surface.viewportHeight * 2)
    let atBottom = model.rows[model.row(at: bottom)]
    #expect(surface.scrollBack == atBottom.shownDate)
    surface.scroll(to: model.offsets[model.count / 3])
    #expect(surface.scrollBack == atBottom.shownDate)

    let back = surface.viewportTop
    timeline.jumpToScrollBack()
    #expect(isNear(surface.viewportTop, bottom))
    #expect(surface.scrollBack == nil)
    // A jump like the others: Jump Back returns.
    timeline.jumpBack()
    #expect(isNear(surface.viewportTop, back))
    #expect(surface.scrollBack == atBottom.shownDate)
}

/// The mark stays at the furthest place: going back up and partway down
/// again leaves it there, and reading on past it moves it on.
@MainActor
@Test func theScrollBackMarkKeepsTheFurthestPlace() async throws {
    let middle = 100
    let (timeline, surface, _) = try await openTimeline { store in
        let rows = try await store.rows(inView: SavedView.allID)
        let read = rows[middle - 1]
        _ = try await store.moveLastReadMarker(viewID: SavedView.allID, to: (read.sortDate, read.mergeKey))
    }
    let model = timeline.model
    // Opened on the first row after the marker.
    #expect(isNear(surface.viewportTop, model.offsets[middle]))

    surface.scroll(to: model.offsets[middle / 2])
    #expect(surface.scrollBack == model.rows[middle].shownDate)
    // Partway back down, not as far as before: the mark doesn't move.
    surface.scroll(to: model.offsets[middle - 20])
    surface.scroll(to: model.offsets[middle / 3])
    timeline.jumpToScrollBack()
    #expect(isNear(surface.viewportTop, model.offsets[middle]))
    #expect(surface.scrollBack == nil)

    // Reading on past it moves the mark on.
    let further = middle + 30
    surface.scroll(to: model.offsets[further])
    #expect(surface.scrollBack == nil)
    surface.scroll(to: model.offsets[middle])
    #expect(surface.scrollBack == model.rows[further].shownDate)
    timeline.jumpToScrollBack()
    #expect(isNear(surface.viewportTop, model.offsets[further]))
}

/// A Find result offers its own way back, so the button waits until the
/// reader scrolls on from the result.
@MainActor
@Test func theScrollBackButtonWaitsWhileAFindResultOffersAReturn() async throws {
    let (timeline, surface, _) = try await openTimeline()
    let model = timeline.model
    let bottom = model.totalHeight - surface.viewportHeight
    surface.scroll(to: bottom - 10)
    #expect(timeline.jump(toResult: model.rows[model.count / 4].mergeKey))
    #expect(timeline.offersReturn)
    #expect(surface.scrollBack == nil)

    surface.scroll(to: surface.viewportTop + 40)
    #expect(!timeline.offersReturn)
    #expect(surface.scrollBack != nil)
}

/// The button gives the time the mark's row shows, which for a boost is
/// the boosted post's own time, not the time the row is ordered by.
@MainActor
@Test func theScrollBackButtonShowsTheTimeItsRowShows() async throws {
    let boostKey = "social/scroll-back-boost"
    let (timeline, surface, _) = try await openTimeline { store in
        // A post written an hour before it was boosted, boosted just
        // after the row the marker is on, so the timeline opens on it.
        let rows = try await store.rows(inView: SavedView.allID)
        let read = rows[100]
        try await store.insert([Item(
            sourceID: read.sourceID, remoteID: "scroll-back-boost", kind: .post, mergeKey: boostKey,
            authorName: "Ana", authorHandle: "@ana@example.social", body: "Boosted",
            publishedAt: read.sortDate.addingTimeInterval(-3_600), fetchedAt: read.sortDate.addingTimeInterval(1),
            sortDate: read.sortDate.addingTimeInterval(0.5), boostedBy: "Ben", boostedByID: "https://example.social/@Ben"
        )])
        _ = try await store.moveLastReadMarker(viewID: SavedView.allID, to: (read.sortDate, read.mergeKey))
    }
    let model = timeline.model
    let index = try #require(model.index(of: boostKey))
    let row = model.rows[index]
    try #require(row.shownDate != row.sortDate)
    try #require(isNear(surface.viewportTop, model.offsets[index]))
    surface.scroll(to: model.offsets[index / 2])
    #expect(surface.scrollBack == row.shownDate)
}

/// New rows arriving below a reader at the bottom don't bring the button
/// up: the reader is still where they had got to.
@MainActor
@Test func newRowsBelowAReaderAtTheBottomBringNoScrollBackButton() async throws {
    let (timeline, surface, store) = try await openTimeline()
    let model = timeline.model
    let bottom = model.totalHeight - surface.viewportHeight
    surface.scroll(to: bottom - 20)
    surface.scroll(to: bottom)
    let last = try #require(model.rows.last)
    let atBottom = model.rows[model.row(at: bottom)]
    let before = model.count
    _ = try await store.insert(SeedFeed.newer(count: 20, after: last.sortDate, batch: 1))
    try await waitFor { model.count == before + 20 }
    timeline.setViewUnread(20)
    try await waitFor { surface.unread == 20 }
    #expect(surface.scrollBack == nil)

    // Back up, the button goes to where they were, not to the new rows.
    surface.scroll(to: bottom - surface.viewportHeight * 2)
    #expect(surface.scrollBack == atBottom.shownDate)
    timeline.jumpToScrollBack()
    #expect(isNear(surface.viewportTop, bottom))
}

/// A place from another device that takes the screen back up shows the
/// button, back to where the reader had got to here. One that takes it
/// further along becomes the mark once the reader moves on from it.
@MainActor
@Test func aPlaceFromAnotherDeviceAndTheScrollBackMark() async throws {
    let middle = 100
    let (timeline, surface, store) = try await openTimeline { store in
        let rows = try await store.rows(inView: SavedView.allID)
        let read = rows[middle - 1]
        _ = try await store.moveLastReadMarker(viewID: SavedView.allID, to: (read.sortDate, read.mergeKey))
    }
    let model = timeline.model
    let further = middle + 30
    surface.scroll(to: model.offsets[further])
    try await waitFor { timeline.placeKey == model.rows[further].mergeKey }
    try await waitForPlace(model.rows[further].mergeKey, in: store)

    let back = model.rows[10]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (back.sortDate, back.mergeKey), at: Date().addingTimeInterval(1))
    try await waitFor { isNear(surface.viewportTop, model.offsets[10]) }
    #expect(surface.scrollBack == model.rows[further].shownDate)

    let ahead = model.rows[middle + 60]
    try await store.moveReadingPlace(viewID: timeline.viewID, to: (ahead.sortDate, ahead.mergeKey), at: Date().addingTimeInterval(2))
    try await waitFor { isNear(surface.viewportTop, model.offsets[middle + 60]) }
    #expect(surface.scrollBack == nil)
    surface.scroll(to: model.offsets[middle])
    #expect(surface.scrollBack == ahead.shownDate)
}

/// Once the screen is on another day than the mark's post, the button
/// gives the day with the time, and drops it again back on that day.
@MainActor
@Test func theScrollBackButtonGivesTheDayOnceTheScreenIsOnAnotherDay() async throws {
    let oldKey = "social/scroll-back-old"
    let (timeline, surface, _) = try await openTimeline { store in
        // A post two days before the others, at the top of the timeline.
        let rows = try await store.rows(inView: SavedView.allID)
        let first = try #require(rows.first)
        let date = first.sortDate.addingTimeInterval(-2 * 86_400)
        try await store.insert([Item(
            sourceID: first.sourceID, remoteID: "scroll-back-old", kind: .post, mergeKey: oldKey,
            authorName: "Ana", authorHandle: "@ana@example.social", body: "Old",
            publishedAt: date, fetchedAt: date, sortDate: date
        )])
    }
    let model = timeline.model
    try #require(model.rows.first?.mergeKey == oldKey)
    let bottom = model.totalHeight - surface.viewportHeight
    let atBottom = model.rows[model.row(at: bottom)]
    let markTime = atBottom.shownDate
    // Today is the mark's day, so only the screen's day can bring the day in.
    timeline.now = { markTime }

    // A couple of screens back up, the day goes with the time only if the
    // screen has already crossed into another day.
    surface.scroll(to: bottom - surface.viewportHeight * 2)
    let near = model.rows[model.row(at: surface.viewportTop)]
    let label = try #require(surface.scrollBackLabel)
    #expect(label.time == markTime)
    #expect(label.showsDay == !Calendar.current.isDate(markTime, inSameDayAs: near.sortDate))

    // At the post two days back, it gives the day.
    surface.scroll(to: 0)
    #expect(surface.scrollBackLabel == ScrollBackButton.Label(time: markTime, showsDay: true))

    // Back down where it was, it gives what it gave there.
    surface.scroll(to: bottom - surface.viewportHeight * 2)
    #expect(surface.scrollBackLabel == label)
}

private func isNear(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 1 }

#if os(iOS)
@MainActor
@Test func theCoverWaitsForAnAttachedTimelineAndItsVisibleCells() async throws {
    let (timeline, surface, store) = try await openTimeline()
    defer { timeline.stop() }
    surface.visibleRowsDrawn = false
    #expect(TimelineController.visibleContent(in: store) == .drawing)
    surface.visibleRowsDrawn = true
    try await waitFor { TimelineController.visibleContent(in: store) != .drawing }
    // A refresh under way doesn't keep a screen with posts covered.
    #expect(TimelineController.visibleContent(in: store, isRefreshing: true) == TimelineController.visibleContent(in: store))
}

@MainActor
@Test func anEmptyTimelineIsReadyOnceTheStoreHasAnswered() async throws {
    let store = try InfluxStore.inMemory()
    try await store.moveReadingPlace(viewID: SavedView.allID, to: (.now, "pruned"))
    #expect(TimelineController.visibleContent(in: store) == .drawing)
    let timeline = TimelineController(store: store)
    let surface = FakeSurface()
    timeline.surface = surface
    defer { timeline.stop() }
    timeline.start()
    timeline.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
    try await waitFor { TimelineController.visibleContent(in: store) == .ready }
    // With nothing to show, a refresh that may bring the first posts is waited for.
    #expect(TimelineController.visibleContent(in: store, isRefreshing: true) == .loading)
    #expect(await TimelineController.placesPresented(in: store))
    withExtendedLifetime(surface) {}
}
#endif

/// Older builds may have left both a place and a marker in the source.
@MainActor
@Test func sourceVisitsIgnoreOldPlacesAndLeaveViewsAlone() async throws {
    let store = try InfluxStore.inMemory()
    try await SeedFeed.load(into: store, count: 600)
    let source = try #require(SeedFeed.sources.first)
    let view = SavedView(name: "Following", sourceIDs: [source.id], sortIndex: 0)
    try await store.save(view: view)
    let rows = try await store.rows(inView: view.id)
    try #require(rows.count > 50)
    let early = (rows[3].sortDate, rows[3].mergeKey)
    for id in [SavedView.allID, view.id] {
        try await store.moveReadingPlace(viewID: id, to: early)
        try await store.moveLastReadMarker(viewID: id, to: early)
    }
    let counts = try await store.deskTally().views
    for id in [SavedView.sourceViewID(source.id), SavedView.serviceViewID(.bluesky)] {
        try await store.moveLastReadMarker(viewID: id, to: early)
        try await store.moveReadingPlace(viewID: id, to: early)
        for preload in [false, true] {
            let opening = preload ? TimelineOpening.read(from: store, viewID: id) : nil
            let timeline = TimelineController(store: store, viewID: id, opening: opening)
            let surface = FakeSurface()
            surface.timeline = timeline
            timeline.surface = surface
            timeline.start()
            timeline.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
            let expected = try await store.rows(inView: id).count
            try await waitFor { timeline.model.count == expected && timeline.markerKey != nil }
            let model = timeline.model
            try #require(model.count > 50)
            #expect(isNear(surface.viewportTop, model.totalHeight - surface.viewportHeight))
            surface.scroll(to: 0)
            surface.scroll(to: model.offsets[15])
            let top = surface.viewportTop
            await timeline.saveForLeaving()
            #expect(await TimelineController.placesPresented(in: store))
            #expect(isNear(surface.viewportTop, top))
            #expect(surface.unread == 0)
            #expect(try await store.readingPlace(viewID: id)?.mergeKey == early.1)
            timeline.stop()
            await timeline.closing?.value
        }
    }
    #expect(try await store.deskTally().views == counts)
    for id in [SavedView.allID, view.id] {
        #expect(try await store.readingPlace(viewID: id)?.mergeKey == early.1)
        #expect(try await store.lastReadMarker(viewID: id)?.mergeKey == early.1)
    }
}

/// With translation on, a timeline shows all its posts after finding the
/// language of the few near the reader, not of every one. Finding them all
/// kept a launch on its opening window for ten seconds, without the new
/// posts that its unread count spoke of (#690).
@MainActor
@Test func aTranslatedTimelineFillsAfterReadingOnlyThePostsNearTheReader() async throws {
    let read = Mutex(0)
    let languages = PostLanguages { text in
        read.withLock { $0 += 1 }
        return text.body.contains("bateau") ? "fr" : "en"
    }
    let (timeline, surface, store) = try await openTimeline(count: 10_000, languages: languages) { store in
        let rows = try await store.rows()
        let place = rows[rows.count / 2]
        _ = try await store.moveReadingPlace(viewID: SavedView.allID, to: (place.sortDate, place.mergeKey))
        _ = try await store.moveLastReadMarker(viewID: SavedView.allID, to: (place.sortDate, place.mergeKey))
    }
    defer { timeline.stop() }
    #expect(read.withLock { $0 } <= 600)
    let unread = try #require(try await store.deskTally().views[SavedView.allID])
    timeline.setViewUnread(unread)
    #expect(unread > timeline.model.count / 3)
    #expect(surface.unread == unread)
    let near = timeline.model.rows(in: surface.viewportTop, height: surface.viewportHeight)
    #expect(timeline.model.rows[near].contains { $0.translation?.source == "fr" })
}

/// The languages of the rows further on come in while the reader stays
/// where they are.
@MainActor
@Test func languagesFoundFurtherOnLeaveTheReaderInPlace() async throws {
    struct Offline: PostTranslationEngine {
        func translate(_ text: String, from source: String, to target: String) async throws -> String { throw TranslationFailure.missing }
    }
    let languages = PostLanguages { $0.body.contains("bateau") ? "fr" : "en" }
    var middle = 0
    let (timeline, surface, _) = try await openTimeline(count: 2_000, languages: languages, translator: PostTranslator(engine: Offline())) { store in
        let rows = try await store.rows()
        middle = rows.count / 2
        _ = try await store.moveReadingPlace(viewID: SavedView.allID, to: (rows[middle].sortDate, rows[middle].mergeKey))
    }
    defer { timeline.stop() }
    let model = timeline.model
    func top() -> String { model.rows[model.row(at: surface.viewportTop)].mergeKey }
    let reading = top()
    let further = (middle - PostLanguages.wide + 10)..<(middle - PostLanguages.near - 10)
    try await waitFor {
        model.rows[further].allSatisfy { ($0.translation?.source == "fr") == $0.body.contains("bateau") }
    }
    #expect(top() == reading)
}

/// Opens the sample timeline and waits until every row is in.
@MainActor
private func openTimeline(count: Int = 200, languages: PostLanguages? = nil, translator: PostTranslator? = nil,
                          before: (InfluxStore) async throws -> Void = { _ in }) async throws -> (TimelineController, FakeSurface, InfluxStore) {
    let store = try InfluxStore.inMemory()
    try await SeedFeed.load(into: store, count: count, mixedLanguages: languages != nil)
    try await before(store)
    let expected = try await store.rows(inView: SavedView.allID).count
    let timeline = if let languages {
        // Without an engine, only what the timeline waits for is found.
        TimelineController(store: store, translationPreferences: .init(target: "en"), translator: translator, languages: languages)
    } else {
        TimelineController(store: store)
    }
    let surface = FakeSurface()
    surface.timeline = timeline
    timeline.surface = surface
    timeline.start()
    timeline.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
    for _ in 0..<500 where timeline.model.count != expected {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(timeline.model.count == expected)
    try #require(timeline.model.totalHeight > surface.viewportHeight * 10)
    return (timeline, surface, store)
}

/// A viewport with no view behind it. Moves land at once, animated or not,
/// and report the scroll the way the platform views do.
@MainActor
private final class FakeSurface: TimelineSurface {
    var visibleRowsDrawn = true
    weak var timeline: TimelineController?
    var viewportTop: CGFloat = 0
    var viewportHeight: CGFloat = 600
    var isScrolling = false
    var isReaderInput = false
    var unread = 0
    /// False holds animated moves back, as a view still animating does:
    /// the target waits in `pendingAnimation`, and the next move without
    /// animation ends it where the view is, as setting the offset does.
    var animationsLand = true
    private(set) var pendingAnimation: CGFloat?

    func setViewportTop(_ y: CGFloat, animated: Bool) {
        let bottom = (timeline?.model.contentHeight ?? 0) - viewportHeight
        if animated, !animationsLand {
            pendingAnimation = max(0, min(y, bottom))
            return
        }
        pendingAnimation = nil
        viewportTop = max(0, min(y, bottom))
        timeline?.scrolled()
    }

    func show(_ keys: [String], reload: Bool, reconfigure: [String]) async {}
    func refreshCell(_ key: String) {}
    func showUnread(_ count: Int) { unread = count }
    /// What the scroll-back button says, and its time; nil while it's hidden.
    var scrollBackLabel: ScrollBackButton.Label?
    var scrollBack: Date? { scrollBackLabel?.time }
    func showScrollBack(_ label: ScrollBackButton.Label?) { scrollBackLabel = label }
    var flashed: [CGRect] = []
    func flash(_ frame: CGRect) { flashed.append(frame) }

    /// The reader scrolling to `y`.
    func scroll(to y: CGFloat) {
        isScrolling = true
        isReaderInput = true
        setViewportTop(y, animated: false)
        isScrolling = false
        isReaderInput = false
    }

    /// The view moving itself, as a relayout or the system restoring the
    /// app does: not the reader.
    func nudge(to y: CGFloat) {
        setViewportTop(y, animated: false)
    }
}

#if INFLUX_TRANSLATION
@MainActor
@Suite struct TimelineTranslationTests {
    private struct Quick: PostTranslationEngine {
        let answer: String
        func translate(_ text: String, from source: String, to target: String) async throws -> String { answer }
    }

    private func bridgeFeed() async throws -> InfluxStore {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: SeedFeed.sources)
        let items = (0..<24).map { index in
            let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 180)
            return Item(sourceID: SeedFeed.sources[0].id, remoteID: String(index), kind: .post,
                        mergeKey: "https://example.com/\(index)", authorName: "Rail", authorHandle: "@rail",
                        body: "Le pont rouvrira lundi matin.", publishedAt: date, fetchedAt: date, viewer: .init())
        }
        try await store.insert(items)
        return store
    }

    @MainActor private final class Slow: PostTranslationEngine {
        var calls = 0
        var cancelled = false

        func translate(_ text: String, from source: String, to target: String) async throws -> String {
            calls += 1
            do { try await Task.sleep(for: .seconds(30)) } catch {
                cancelled = true
                throw error
            }
            return "The bridge reopens on Monday."
        }
    }

    @Test func flingCancelsTheEngineAndScrollEventsDoNotRestartIt() async throws {
        let store = try await bridgeFeed()
        let slow = Slow()
        let timeline = TimelineController(store: store, translationPreferences: .init(target: "en"),
                                          translator: PostTranslator(engine: slow))
        let surface = FakeSurface()
        surface.timeline = timeline
        timeline.surface = surface
        timeline.start()
        defer { timeline.stop() }
        timeline.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
        try await waitFor { slow.calls == 1 }
        surface.isScrolling = true
        timeline.readerWillScroll()
        for offset in 1...20 { surface.setViewportTop(CGFloat(offset * 5), animated: false) }
        try await waitFor { slow.cancelled }
        try await Task.sleep(for: .milliseconds(150))
        #expect(slow.calls == 1)
        #expect(try await store.translations(for: timeline.model.rows, target: "en").isEmpty)
    }

    @Test func prefetchStopsTwoRowsBeyondTheScreenAndReleasesOldRowsOnlyAfterTheyLeave() async throws {
        let store = try await bridgeFeed()
        let timeline = TimelineController(store: store, translationPreferences: .init(target: "en"),
                                          translator: PostTranslator(engine: Quick(answer: "The bridge reopens Monday.")))
        let surface = FakeSurface()
        surface.timeline = timeline
        timeline.surface = surface
        timeline.start()
        defer { timeline.stop() }
        timeline.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
        let model = timeline.model
        try await waitFor { model.rows.last?.translation?.answer != nil }
        let first = model.rows(in: surface.viewportTop, height: surface.viewportHeight).lowerBound
        try #require(first >= 3)
        #expect(model.rows[first - 3].translation?.answer == nil)
        #expect(model.rows[first - 1].translation?.mode == .translated)
        #expect(model.rows.last?.translation?.mode == .waiting)
        surface.scroll(to: 0)
        timeline.scrollPaused()
        try await waitFor { model.rows.last?.translation?.mode == .translated }
        try await waitFor { model.rows.first?.translation?.answer != nil }
        let end = model.rows(in: surface.viewportTop, height: surface.viewportHeight).upperBound
        #expect(model.rows[end + 1].translation?.mode == .translated)
        #expect(model.rows[end + 2].translation?.answer == nil)
    }

    @Test(arguments: ["The bridge reopens on Monday.", String(repeating: "The bridge reopens on Monday. ", count: 8)])
    func lateAnswerWaitsForATapAndPreservesTheTop(_ answer: String) async throws {
        let store = try await bridgeFeed()
        let timeline = TimelineController(store: store, translationPreferences: .init(target: "en"),
                                          translator: PostTranslator(engine: Quick(answer: answer)))
        let surface = FakeSurface()
        surface.timeline = timeline
        timeline.surface = surface
        timeline.start()
        defer { timeline.stop() }
        timeline.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
        let model = timeline.model
        try await waitFor { model.count == 24 }
        let index = model.count - 2
        let original = model.rows[index]
        let top = model.offsets[index] - surface.viewportTop
        let geometry = model.geometries[index]
        try await waitFor { model.rows[index].translation?.answer?.body == answer }
        #expect(model.rows[index].shownBody == original.body)
        #expect(model.geometries[index] == geometry)
        #expect(model.rows.first?.translation?.answer == nil)
        timeline.switchTranslation(model.rows[index], quote: false)
        try await waitFor { model.rows[index].shownBody == answer }
        #expect(isNear(model.offsets[index] - surface.viewportTop, top))
        timeline.switchTranslation(model.rows[index], quote: false)
        try await waitFor { model.rows[index].translation?.mode == .original }
        #expect(model.rows[index].shownBody == original.body)
        #expect(isNear(model.offsets[index] - surface.viewportTop, top))
    }
}
#endif
