import Foundation
import Testing
import InfluxKit
@testable import Influx

/// A late row's header.
@Suite struct RowTextTimes {
    private let boosted = Date(timeIntervalSince1970: 1_800_090_000)

    /// A row that arrives late, dated above what the reader has read, goes
    /// below it (ADR 0041), and still shows when it was posted, then an
    /// arrow and when it arrived (#261, #282).
    @Test func aLateRowHeldBelowWhatWasReadShowsWhenItWasPosted() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [Source(id: "rss", kind: .rss, title: "Feed", url: "https://example.com/feed", colorIndex: 0)])
        func refresh(_ id: String, posted: Date, at now: Date) async throws {
            let cursor = try await store.fetchState(sourceID: "rss")?.newerCursor
            let request = FetchRequest(direction: .newer, cursor: cursor, notBefore: now.addingTimeInterval(-86_400), now: now)
            let item = Item(sourceID: "rss", remoteID: id, kind: .article, mergeKey: "https://example.com/\(id)",
                            authorName: "Feed", authorHandle: "", body: id, publishedAt: posted, fetchedAt: now)
            _ = try await store.record(FetchedPage(items: [item], newer: Cursor(rawValue: id), older: nil), for: request, sourceID: "rss")
        }
        try await refresh("new", posted: boosted, at: boosted + 60)
        let read = try #require(try await store.rows().last)
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (read.sortDate, read.mergeKey)))
        // An hour older than the article read: one more than 12 hours older
        // counts as listed again, and goes by its own time (influx-dev #355).
        let posted = boosted - 3_600
        try await refresh("late", posted: posted, at: boosted + 120)
        let late = try #require(try await store.rows().last)
        #expect(late.body == "late")
        #expect(late.sortDate > read.sortDate)
        let header = RowText.header(late, Typography(scale: 1)).string
        let received = RowText.laterText(boosted + 120, after: posted)
        #expect(header.hasSuffix("\(posted.formatted(.dateTime.weekday(.abbreviated).hour().minute())) → \(received)"))
    }
}

/// A handle on its own line breaks at its dots and server "@", not mid-word.
@Suite struct RowTextHandles {
    @Test func breaksAfterDotsAndBeforeTheServer() {
        #expect(RowText.breakable("@ana@example.social") == "@ana\u{200B}@example.\u{200B}social")
        #expect(RowText.breakable("@ana.bsky.social") == "@ana.\u{200B}bsky.\u{200B}social")
    }
}

/// A quoted post's card lays out only what it can show.
@Suite struct RowTextQuotes {
    @Test func aVeryLongQuoteIsLaidOutFromItsStart() throws {
        let long = Item.Quote(mergeKey: "https://example.com/q", url: "https://example.com/q", authorName: "Ana", authorHandle: "@ana",
                              body: String(repeating: "word ", count: 20_000))
        let laidOut = try #require(RowText.quoteBody(long, Typography(scale: 1)))
        #expect(laidOut.length <= TimelineRow.bodyLimit + 1)
        // At the widest text column it still fills the card's six lines, so
        // the card looks as it did.
        let width = CGFloat(1_000)
        let full = RowLayout.lines(laidOut, width: width, font: Typography(scale: 1).linkSummary, max: RowLayout.quoteBodyLines)
        #expect(RowLayout.measure(laidOut, width: width) > full)
    }
}
