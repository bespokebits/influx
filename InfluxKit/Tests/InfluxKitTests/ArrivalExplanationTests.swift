import Foundation
import Testing
@testable import InfluxKit

/// A row's received time says why it shows (#415): a late one in the late
/// colour, an undated repost in the ordinary one, and a tap on either
/// explains it, in a few short sentences, from what the device recorded.
private extension Item {
    /// The item with its own place set, as a dated boost has.
    func dated(_ date: Date) -> Item {
        var item = self
        item.sortDate = date
        return item
    }
}

@Suite struct ArrivalExplanations {
    private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
    private let social = Source(id: "social", kind: .mastodonHome, title: "Social", colorIndex: 1)
    private let rich = Source(id: "rich", kind: .sammyFeed, accountID: "acct", title: "Followed posts", colorIndex: 2)

    private func time(_ date: Date) -> String { "+\(Int(date.timeIntervalSince(t0)))" }

    private func post(_ id: String, at date: Date, fetched: Date, source: String = "social", booster: String? = nil) -> Item {
        Item(sourceID: source, remoteID: id, kind: .post, mergeKey: "https://example.social/\(id)", authorName: "Ana",
             authorHandle: "@ana@example.social", body: id, publishedAt: date, fetchedAt: fetched,
             boostedBy: booster, boostedByID: booster.map { "https://example.social/@\($0)" })
    }

    private func refresh(_ store: InfluxStore, _ items: [Item], source: String = "social", at now: Date) async throws {
        let state = try await store.fetchState(sourceID: source)
        let request = FetchRequest(direction: .newer, cursor: state?.newerCursor, notBefore: now.addingTimeInterval(-7 * 86_400), now: now)
        let page = FetchedPage(items: items, newer: Cursor(rawValue: "n\(now.timeIntervalSince1970)"), older: Cursor(rawValue: "o"))
        _ = try await store.record(page, for: request, sourceID: source)
    }

    /// Posts a and c, read down to c; then `late` arrives at +2400.
    private func store(late: Item, source: String = "social") async throws -> InfluxStore {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [social, rich])
        try await refresh(store, [post("a", at: t0 + 600, fetched: t0 + 1_810), post("c", at: t0 + 1_800, fetched: t0 + 1_810)], at: t0 + 1_810)
        // The rich feed's first fetch keeps its posts' own times, so it
        // has one before the late post comes.
        try await refresh(store, [post("z", at: t0 + 100, fetched: t0 + 1_810, source: "rich")], source: "rich", at: t0 + 1_810)
        let c = try #require(try await store.rows().first { $0.body == "c" })
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (c.sortDate, c.mergeKey)))
        try await refresh(store, [late], source: source, at: t0 + 2_400)
        return store
    }

    private func row(_ store: InfluxStore, _ body: String) async throws -> TimelineRow {
        try #require(try await store.rows().first { $0.body == body })
    }

    @Test func aLatePostSaysWhenItCameAndWhereItSits() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        let b = try await row(store, "b")
        #expect(b.isLate && !b.hasUndatedBoost)
        let explanation = try #require(ArrivalExplanation.make(b, facts: await store.arrivalFacts(for: b), device: "this Mac", time: time))
        #expect(explanation.title == "Why is this time yellow?")
        #expect(explanation.paragraphs == [
            "It arrived late: posted +1200, reached this Mac at +2400.",
            "You had already read past that time, so it's placed just below where you were reading, where you won't miss it.",
        ])
    }

    /// A rich feed's repost has no time of its own, so its row has no boost
    /// time and its coming after the post is not late (#415).
    @Test func anUndatedRepostIsNotLate() async throws {
        let repost = post("r", at: t0 + 1_200, fetched: t0 + 2_400, source: "rich", booster: "Ben")
        let store = try await store(late: repost, source: "rich")
        let r = try await row(store, "r")
        #expect(r.boostedBy == ["Ben"])
        #expect(r.boostedAt == nil && r.hasUndatedBoost)
        #expect(r.receivedAt == t0 + 2_400)
        #expect(r.placedByRepost && !r.isLate)
        let explanation = try #require(ArrivalExplanation.make(r, facts: await store.arrivalFacts(for: r), time: time))
        #expect(explanation.title == "Why this time?")
        #expect(explanation.paragraphs[0] == "Posted +1200 and reposted by Ben. The feed didn't say when, so this shows when the repost reached this device at +2400.")
        #expect(!explanation.text.contains("late"))
    }

    /// A dated boost of the same post, from another service, dates the row.
    @Test func aDatedBoostDatesARichRepost() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [social, rich])
        try await store.insert([
            post("r", at: t0, fetched: t0 + 900, source: "rich", booster: "Ben"),
            Item(sourceID: "social", remoteID: "x", kind: .post, mergeKey: "https://example.social/r", authorName: "Ana",
                 authorHandle: "@ana@example.social", body: "r", publishedAt: t0, fetchedAt: t0 + 700, sortDate: t0 + 600,
                 boostedBy: "Ben", boostedByID: "https://example.social/@Ben"),
        ])
        let r = try await row(store, "r")
        #expect(r.boostedAt == t0 + 600 && !r.hasUndatedBoost)
    }

    /// A post that came late itself stays late when an undated repost of
    /// it joins after: only a row the repost placed is excused.
    @Test func aRepostJoiningALatePostKeepsItLate() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        try await refresh(store, [post("b", at: t0 + 1_200, fetched: t0 + 2_500, source: "rich", booster: "Ben")], source: "rich", at: t0 + 2_500)
        let b = try await row(store, "b")
        #expect(b.boostedBy == ["Ben"] && b.hasUndatedBoost)
        #expect(!b.placedByRepost)
        #expect(b.receivedAt == t0 + 2_400 && b.isLate)
        let explanation = try #require(ArrivalExplanation.make(b, facts: await store.arrivalFacts(for: b), time: time))
        #expect(explanation.title == "Why is this time yellow?")
        #expect(explanation.paragraphs[0] == "It arrived late: posted +1200, reached this device at +2400. Ben reposted it after.")
    }

    @Test func theRefreshLogNamesTheCheckBefore() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        store.keepsRefreshes = true
        for (start, end, outcome) in [(t0 + 1_000, t0 + 1_001, "fetched"), (t0 + 1_500, t0 + 1_501, "failed"),
                                       (t0 + 1_900, t0 + 1_901, "fetched"), (t0 + 2_399, t0 + 2_401, "fetched")] {
            await store.noteRefresh(RefreshEvent(at: end, startedAt: start, sourceID: "social", direction: .newer, outcome: outcome))
        }
        await store.noteRefresh(RefreshEvent(at: t0 + 2_000, startedAt: t0 + 2_000, sourceID: "rich", direction: .newer, outcome: "fetched"))
        let b = try await row(store, "b")
        let explanation = try #require(ArrivalExplanation.make(b, facts: await store.arrivalFacts(for: b), device: "this Mac", time: time))
        #expect(explanation.paragraphs[1] == "Social didn't have it yet when this Mac checked at +1901.")
    }

    private func check(_ start: Date, _ end: Date, _ outcome: String) -> RefreshEvent {
        RefreshEvent(at: end, startedAt: start, sourceID: "social", direction: .newer, outcome: outcome)
    }

    private func why(_ row: TimelineRow, fetched: Date, _ refreshes: [RefreshEvent]) -> String? {
        ArrivalExplanation.why(row, source: "Social", sourceID: "social", fetchedAt: fetched, refreshes: refreshes,
                               device: "this Mac", time: time)
    }

    /// A long stretch with no check, as while the app isn't running, is
    /// named; so are the checks that failed before the one that brought it.
    @Test func aLongGapAndFailedChecksAreNamed() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        let b = try await row(store, "b")
        #expect(why(b, fetched: t0 + 2_400, [check(t0 + 99, t0 + 100, "fetched"), check(t0 + 2_300, t0 + 2_301, "failed")])
            == "This Mac didn't check Social between +100 and +2300. That check failed, and the next one brought it at +2400.")
        #expect(why(b, fetched: t0 + 2_400, [check(t0 + 99, t0 + 100, "fetched")])
            == "This Mac didn't check Social between +100 and +2400.")
        #expect(why(b, fetched: t0 + 1_500, [check(t0 + 1_099, t0 + 1_100, "fetched"), check(t0 + 1_150, t0 + 1_151, "failed"),
                                             check(t0 + 1_300, t0 + 1_301, "failed")])
            == "Checks of Social failed from +1150 until one brought it at +1500.")
        // Checks on time that all worked say nothing beyond the times.
        #expect(why(b, fetched: t0 + 1_500, [check(t0 + 1_099, t0 + 1_100, "fetched")]) == nil)
        #expect(why(b, fetched: t0 + 1_500, []) == nil)
    }

    @Test func aRowWithNoHistoryStillSaysWhenItCame() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        let b = try await row(store, "b")
        var facts = await store.arrivalFacts(for: b)
        facts.history?.events = []
        let explanation = try #require(ArrivalExplanation.make(b, facts: facts, time: time))
        #expect(explanation.paragraphs == ["It arrived late: posted +1200, reached this device at +2400."])
        // A copy that joined later is recorded, but the placing still isn't.
        facts.history?.events = [RowEvent(mergeKey: b.mergeKey, at: t0 + 2_600, kind: .joined, sortDate: b.sortDate)]
        let joined = try #require(ArrivalExplanation.make(b, facts: facts, time: time))
        #expect(joined.paragraphs == explanation.paragraphs)
    }

    private func position(_ key: String, sortDate: Date, placedAt: Date) throws -> FetchedSyncRecord {
        let payload = try SyncCoding.encode(TimelinePositionPayload(mergeKey: key, sortDate: sortDate, placedAt: placedAt),
                                            for: .timelinePosition)
        return FetchedSyncRecord(record: SyncRecord(type: .timelinePosition, key: key, payload: payload), systemFields: Data("1".utf8))
    }

    /// A late row's time is when the first of the reader's devices got it,
    /// the same on each: a device that got it later, from the position
    /// another shared, shows the other's time (#419).
    @Test func aRowAnotherDeviceGotFirstShowsThatDevicesTime() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [social, rich])
        try await refresh(store, [post("a", at: t0 + 600, fetched: t0 + 1_810), post("c", at: t0 + 1_800, fetched: t0 + 1_810)], at: t0 + 1_810)
        // Another device got b at +2000, below its line, and shared that.
        let key = "https://example.social/b"
        _ = try await store.mergeSyncRecords([position(key, sortDate: t0 + 1_800.001, placedAt: t0 + 2_000)])
        try await refresh(store, [post("b", at: t0 + 1_200, fetched: t0 + 9_000)], at: t0 + 9_000)
        let b = try await row(store, "b")
        #expect(b.sortDate == t0 + 1_800.001)
        #expect(b.fetchedAt == t0 + 9_000 && b.arrivedElsewhereAt == t0 + 2_000)
        #expect(b.receivedAt == t0 + 2_000 && b.isLate)
        let explanation = try #require(ArrivalExplanation.make(b, facts: await store.arrivalFacts(for: b), time: time))
        #expect(explanation.paragraphs[0] == "It arrived late: posted +1200, reached another of your devices at +2000, the time all of them show.")
        #expect(explanation.text.contains("Another of your devices placed it first, so it's in the same spot here."))
    }

    /// The same when the other device's position comes after this device
    /// placed the row itself: the earlier claim wins, and its time with it.
    @Test func anEarlierClaimThatComesLaterGivesItsTime() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        let key = "https://example.social/b"
        let placed = try await row(store, "b")
        #expect(placed.receivedAt == t0 + 2_400 && placed.arrivedElsewhereAt == nil)
        _ = try await store.mergeSyncRecords([position(key, sortDate: placed.sortDate, placedAt: t0 + 2_000)])
        let b = try await row(store, "b")
        #expect(b.sortDate == placed.sortDate)
        #expect(b.arrivedElsewhereAt == t0 + 2_000 && b.receivedAt == t0 + 2_000)
    }

    /// A timeline that is open shows that time too, though the row stays
    /// where it is and nothing but the claim's own record changed.
    @Test func anOpenTimelineShowsAnEarlierClaimsTime() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        let key = "https://example.social/b"
        let placed = try await row(store, "b")
        var values = store.observeRows(inView: SavedView.allID).makeAsyncIterator()
        #expect(try await values.next()?.first { $0.mergeKey == key }?.arrivedElsewhereAt == nil)
        _ = try await store.mergeSyncRecords([position(key, sortDate: placed.sortDate, placedAt: t0 + 2_000)])
        let shown = try await values.next()?.first { $0.mergeKey == key }
        #expect(shown?.arrivedElsewhereAt == t0 + 2_000 && shown?.sortDate == placed.sortDate)
        // Starting sync over forgets it.
        try await store.resetSync(uploadingEverything: false)
        #expect(try await values.next()?.first { $0.mergeKey == key }?.arrivedElsewhereAt == nil)
    }

    /// This device's own position, offered when it placed the row, is not
    /// another device's arrival, whatever the clock says at the time.
    @Test func thisDevicesOwnOfferIsNoOtherDevicesArrival() async throws {
        // A whole second, as the store keeps times to the millisecond.
        let base = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 400 * 86_400).rounded(.down))
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [social])
        try await refresh(store, [post("c", at: base + 1_800, fetched: base + 1_810)], at: base + 1_810)
        let c = try await row(store, "c")
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (c.sortDate, c.mergeKey)))
        try await refresh(store, [post("b", at: base + 1_200, fetched: base + 2_400)], at: base + 2_400)
        let b = try await row(store, "b")
        #expect(b.arrivedElsewhereAt == nil)
        #expect(b.receivedAt == base + 2_400 && b.isLate)
    }

    /// A row at its shown copy's own time is still late against an earlier
    /// boost from another copy, and takes the first device's time too.
    @Test func aRowLateAgainstAnotherCopysBoostTakesTheAgreedTime() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [social, rich])
        try await store.insert([post("r", at: t0, fetched: t0 + 7_210, source: "rich", booster: "Ben")
            .dated(t0 + 7_200)])
        try await store.insert([post("r", at: t0, fetched: t0 + 7_300, booster: "Cy").dated(t0 + 3_600)])
        let before = try await row(store, "r")
        #expect(before.sourceID == "rich" && before.sortDate == t0 + 7_200 && before.boostedAt == t0 + 3_600)
        #expect(before.receivedAt == t0 + 7_210)
        _ = try await store.mergeSyncRecords([position("https://example.social/r", sortDate: t0 + 7_200, placedAt: t0 + 5_000)])
        let r = try await row(store, "r")
        #expect(r.arrivedElsewhereAt == t0 + 5_000 && r.receivedAt == t0 + 5_000)
    }

    /// A device that got the row first keeps its own time when another's
    /// later claim arrives.
    @Test func aRowThisDeviceGotFirstKeepsItsTime() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        let key = "https://example.social/b"
        _ = try await store.mergeSyncRecords([position(key, sortDate: t0 + 5_000, placedAt: t0 + 5_000)])
        let b = try await row(store, "b")
        #expect(b.arrivedElsewhereAt == nil)
        #expect(b.receivedAt == t0 + 2_400 && b.isLate)
        let explanation = try #require(ArrivalExplanation.make(b, facts: await store.arrivalFacts(for: b), time: time))
        #expect(explanation.paragraphs.first == "It arrived late: posted +1200, reached this device at +2400.")
    }

    /// Every row that shows a received time can explain it; no other row
    /// offers to.
    @Test func everyReceivedTimeHasAnExplanation() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        try await refresh(store, [post("r", at: t0 + 1_300, fetched: t0 + 2_500, source: "rich", booster: "Ben")], source: "rich", at: t0 + 2_500)
        let rows = try await store.rows()
        #expect(rows.filter { $0.receivedAt != nil }.count == 2)
        for row in rows {
            let explanation = ArrivalExplanation.make(row, facts: await store.arrivalFacts(for: row), time: time)
            if row.receivedAt == nil {
                #expect(explanation == nil)
            } else {
                let explanation = try #require(explanation)
                #expect(!explanation.paragraphs.isEmpty && explanation.paragraphs.allSatisfy { !$0.isEmpty })
            }
        }
    }
}
