import Foundation
import Testing
@testable import InfluxKit

/// A row's received time says why it shows (#415): a late one in the late
/// colour, an undated repost in the ordinary one, and a tap on either
/// explains it from what the device recorded.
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

    @Test func aLatePostSaysWhenItCameAndWhereTheLineWas() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        let b = try await row(store, "b")
        #expect(b.isLate && !b.hasUndatedBoost)
        let explanation = try #require(ArrivalExplanation.make(b, facts: await store.arrivalFacts(for: b), time: time))
        #expect(explanation.title == "Why is this time yellow?")
        #expect(explanation.paragraphs.first == "Written +1200. This device first got it at +2400.")
        #expect(explanation.text.contains("It came from Social, in a check for new posts."))
        #expect(explanation.text.contains("your last-read line in All was at +1800"))
        #expect(explanation.text.contains("out of time order"))
        #expect(explanation.paragraphs.last?.hasPrefix("The time after the arrow is yellow") == true)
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
        #expect(explanation.paragraphs[0] == "Written +1200. Boosted by Ben.")
        #expect(explanation.paragraphs[1].hasPrefix("Followed posts is a Sammy feed. A Sammy feed doesn't say when a post was reposted"))
        #expect(explanation.paragraphs.last == "The time after the arrow isn't yellow: a repost coming in after its post is expected.")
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
        #expect(explanation.paragraphs[0].hasSuffix("This device first got the post itself at +2400, before the repost."))
        #expect(explanation.text.contains("It came from Social"))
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
        let explanation = try #require(ArrivalExplanation.make(b, facts: await store.arrivalFacts(for: b), time: time))
        #expect(explanation.text.contains("This device's check of that source before that ended at +1901 and didn't bring it. So the source first offered it to this device between +1901 and +2400."))
    }

    @Test func aRowWithNoHistorySaysSo() async throws {
        let store = try await store(late: post("b", at: t0 + 1_200, fetched: t0 + 2_400))
        let b = try await row(store, "b")
        var facts = await store.arrivalFacts(for: b)
        facts.history?.events = []
        let explanation = try #require(ArrivalExplanation.make(b, facts: facts, time: time))
        #expect(explanation.text.contains("This device has no record of how it placed this post"))
        // A copy that joined later is recorded, but the placing still isn't.
        facts.history?.events = [RowEvent(mergeKey: b.mergeKey, at: t0 + 2_600, kind: .joined, sortDate: b.sortDate)]
        let joined = try #require(ArrivalExplanation.make(b, facts: facts, time: time))
        #expect(joined.text.contains("This device has no record of how it placed this post"))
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
                #expect(explanation.paragraphs.count >= 3 && explanation.paragraphs.allSatisfy { !$0.isEmpty })
            }
        }
    }
}
