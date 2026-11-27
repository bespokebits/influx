import Foundation
import Testing
@testable import InfluxKit

/// A row is drawn into one bitmap, so its body is bounded however long the
/// post; the item keeps the whole text.
@Suite struct RowBodyLimitTests {
    private let limit = TimelineRow.bodyLimit

    @Test func aBodyWithinTheLimitIsShownWhole() {
        let body = String(repeating: "a", count: limit)
        let links = [Item.Link(start: 0, length: 5, url: "https://example.com/a")]
        let (shown, kept) = TimelineRow.bounded(body, links)
        #expect(shown == body)
        #expect(kept == links)
    }

    @Test func aLongBodyIsCutAtASpaceNearTheLimitWithAnEllipsis() {
        let word = "word "
        let body = String(repeating: word, count: limit / word.count * 3)
        let (shown, _) = TimelineRow.bounded(body, [])
        #expect(shown.hasSuffix("word…"))
        #expect(shown.utf16.count <= limit + 1)
        #expect(shown.utf16.count >= limit * 9 / 10)
    }

    @Test func aBodyWithNoSpaceNearTheEndIsCutAtTheLimit() {
        let body = String(repeating: "x", count: limit * 2)
        let (shown, _) = TimelineRow.bounded(body, [])
        #expect(shown == String(repeating: "x", count: limit) + "…")
    }

    @Test func theCutNeverSplitsACharacter() {
        // Each flag is four UTF-16 units; the limit falls inside one.
        let body = "a" + String(repeating: "🇺🇳", count: limit)
        let (shown, _) = TimelineRow.bounded(body, [])
        #expect(shown.hasSuffix("🇺🇳…"))
        #expect(shown.utf16.count <= limit + 1)
    }

    @Test func linksThatNoLongerFitWholeAreDroppedAndTheRestKeepTheirPlaces() {
        // Leading space stays, so offsets counted from the start still hold.
        let body = "  " + String(repeating: "y", count: limit * 2)
        let inside = Item.Link(start: 2, length: 10, url: "https://example.com/in")
        let across = Item.Link(start: limit - 5, length: 10, url: "https://example.com/across")
        let after = Item.Link(start: limit + 100, length: 10, url: "https://example.com/after")
        let (shown, kept) = TimelineRow.bounded(body, [inside, across, after])
        #expect(shown.hasPrefix("  y"))
        #expect(kept == [inside])
    }

    @Test func aBodyOfManyShortLinesIsCutAtTheLineLimit() {
        let lines = TimelineRow.bodyLineLimit
        let body = String(repeating: "a\n", count: 999) + "a"
        #expect(body.utf16.count <= limit)
        let inside = Item.Link(start: 2, length: 1, url: "https://example.com/in")
        let after = Item.Link(start: lines * 2, length: 1, url: "https://example.com/after")
        let (shown, kept) = TimelineRow.bounded(body, [inside, after])
        #expect(shown == String(repeating: "a\n", count: lines - 1) + "a…")
        #expect(kept == [inside])
    }

    @Test func aBodyOfAsManyLinesAsTheLimitIsShownWhole() {
        let body = String(repeating: "line\n", count: TimelineRow.bodyLineLimit - 1) + "line"
        #expect(TimelineRow.bounded(body, []).0 == body)
    }

    /// Text is laid out with a new line at each of these, so each counts.
    @Test(arguments: ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{85}", "\u{0B}", "\u{0C}"])
    func everyKindOfLineBreakCounts(separator: String) {
        let lines = TimelineRow.bodyLineLimit
        let body = Array(repeating: "é", count: lines * 3).joined(separator: separator)
        let (shown, _) = TimelineRow.bounded(body, [])
        #expect(shown == Array(repeating: "é", count: lines).joined(separator: separator) + "…")
    }

    @Test func letterBytesThatLookLikeLineBreaksAreNotCounted() {
        // "é" and "è" end in the bytes that end U+2029 and U+2028, and "Å" in U+0085's.
        let body = String(repeating: "éèÅ ", count: limit / 4)
        #expect(TimelineRow.bounded(body, []).0 == body)
    }

    @Test func whicheverLimitComesFirstCuts() {
        let longLines = String(repeating: String(repeating: "x", count: 99) + "\n", count: 50)
        // Twenty lines of a hundred units reach the unit limit first; the
        // cut falls back to the line break that ends the twentieth.
        let (shown, _) = TimelineRow.bounded(longLines, [])
        #expect(shown == Array(repeating: String(repeating: "x", count: 99), count: 20).joined(separator: "\n") + "…")
    }
}

/// A row's title and names are bounded as its body is, whatever is stored.
@Suite struct RowTextLimits {
    private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
    private let source = Source(id: "rss:https://example.com/feed", kind: .rss, title: "Example", url: "https://example.com/feed", colorIndex: 3)

    private func row(title: String?, author: String) async throws -> TimelineRow {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [source])
        try await store.insert([Item(
            sourceID: source.id, remoteID: "a", kind: .article, mergeKey: "https://example.com/a",
            authorName: author, authorHandle: "example.com", title: title, body: "Summary",
            url: "https://example.com/a", publishedAt: t0, fetchedAt: t0
        )])
        return try #require(try await store.rows().first)
    }

    @Test func aStoredTitleAndAuthorOfAnyLengthAreCutInTheRow() async throws {
        let long = String(repeating: "word ", count: 40_000)
        let row = try await row(title: long, author: long)
        let title = try #require(row.title)
        #expect(title.hasPrefix("word word") && title.hasSuffix("word…"))
        #expect(title.utf16.count <= TimelineRow.titleLimit + 1)
        #expect(title.utf16.count >= TimelineRow.titleLimit * 9 / 10)
        #expect(row.authorName.hasSuffix("word…"))
        #expect(row.authorName.utf16.count <= TimelineRow.nameLimit + 1)
    }

    @Test func anOrdinaryTitleAndAuthorAreShownWhole() async throws {
        let title = String(repeating: "é", count: TimelineRow.titleLimit)
        let author = String(repeating: "è", count: TimelineRow.nameLimit)
        let row = try await row(title: title, author: author)
        #expect(row.title == title)
        #expect(row.authorName == author)
        #expect(try await self.row(title: nil, author: "Ana").title == nil)
    }

    @Test func aTitleIsOneLine() {
        #expect(TimelineRow.line("One\nTwo\nThree", limit: TimelineRow.titleLimit) == "One…")
        #expect(TimelineRow.line("One line", limit: TimelineRow.titleLimit) == "One line")
        #expect(TimelineRow.line("", limit: TimelineRow.titleLimit) == "")
    }

    @Test func aCharacterOfManyUnitsIsNeverSplit() {
        let piled = "a" + String(repeating: "\u{301}", count: 5_000)
        #expect(TimelineRow.line("Short \(piled) title", limit: TimelineRow.titleLimit) == "Short…")
        #expect(TimelineRow.line(piled, limit: TimelineRow.titleLimit) == "…")
    }
}
