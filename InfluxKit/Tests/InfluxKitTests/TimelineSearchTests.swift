import Foundation
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func row(
    _ key: String = "k", body: String, title: String? = nil, card: String? = nil, quote: String? = nil,
    author: String = "Ana Ruiz", handle: String = "@ana@example.social", source: String = "Mastodon"
) -> TimelineRow {
    TimelineRow(
        id: 1, kind: title == nil ? .post : .article, mergeKey: key, sourceID: "s", sourceTitle: source, colorIndex: 0,
        authorName: author, authorHandle: handle, title: title, body: body, url: nil,
        publishedAt: t0, sortDate: t0, boostedBy: [], replyToHandle: nil,
        linkCard: card.map { Item.LinkCard(url: "https://example.com", site: "example.com", title: $0) }, media: [],
        quote: quote.map { Item.Quote(mergeKey: "q", url: nil, authorName: "Bo", authorHandle: "@bo", body: $0) },
        isRead: false, viewer: nil, links: []
    )
}

private func finds(_ query: String, in row: TimelineRow) -> Bool {
    TimelineSearch(query).matches(row)
}

@Suite struct FindInTimeline {
    @Test func everyWordMustBeThereInAnyOrderAndAnyPlace() {
        let post = row(body: "The dog barked", title: "A cat story")
        #expect(finds("cat dog", in: post))
        #expect(finds("dog cat", in: post))
        #expect(!finds("cat mouse", in: post))
        #expect(finds("  cat   dog  ", in: post))
    }

    @Test func looksAtTheWordsAFilterLooksAt() {
        #expect(finds("eclipse", in: row(body: "x", title: "Eclipse tonight")))
        #expect(finds("eclipse", in: row(body: "x", card: "Watching the eclipse")))
        #expect(finds("eclipse", in: row(body: "x", quote: "Did you see the eclipse?")))
    }

    @Test func alsoLooksAtTheAuthorAndTheSource() {
        #expect(finds("ruiz", in: row(body: "x")))
        #expect(finds("@ana", in: row(body: "x")))
        #expect(finds("ana", in: row(body: "x", author: "Someone", handle: "@ana@example.social")))
        #expect(finds("verge", in: row(body: "x", source: "The Verge")))
        #expect(finds("ana verge", in: row(body: "x", source: "The Verge")))
        #expect(!finds("bo", in: row(body: "x")), "The quoted post's author isn't searched, only its text")
    }

    @Test func trailingPunctuationIsDroppedButTagsAndHandlesKeepTheirMark() {
        #expect(finds("asleep.", in: row(body: "My cat is asleep")))
        #expect(finds("\"asleep\"", in: row(body: "My cat is asleep")))
        #expect(finds("cat…", in: row(body: "My cat is asleep")))
        #expect(finds("cat，", in: row(body: "My cat is asleep")))
        #expect(finds("«cat»", in: row(body: "My cat is asleep")))
        #expect(finds("#swift", in: row(body: "Loving #swift today")))
        #expect(!finds("#swift", in: row(body: "Loving swift today")))
        #expect(!finds("#swift", in: row(body: "Loving #SwiftUI today")))
        #expect(!finds("#swift", in: row(body: "See https://example.com/page#swift")))
        for address in ["https://example.com/page/#swift", "https://example.com/#swift", "example.com/page/#swift", "(www.example.com/#swift)",
                        "https://example.com/wiki/C_(language)#swift", "https://example.com/?q=#swift", "HTTPS://example.com:8443/#swift"] {
            #expect(!finds("#swift", in: row(body: "See \(address)")), "\(address)")
            #expect(finds("#swift", in: row(body: "See \(address) #swift")), "\(address)")
        }
        for text in ["#ios/#swift", "iOS/#swift", "Swift 6.0/#swift", "@ana.example/#swift", "U.S./#swift", "https://example.com/、#swift", "\u{201C}#swift\u{201D}"] {
            #expect(finds("#swift", in: row(body: text)), "\(text)")
        }
        #expect(!finds("@ana", in: row(body: "https://example.social/@ana/1", author: "Bob", handle: "@bob@example.social")))
        #expect(finds("#swift", in: row(body: "See (#swift)")))
        #expect(!finds("@ana", in: row(body: "hi", author: "Bob", handle: "@bob@ana.example")))
        #expect(!finds("@ana", in: row(body: "email bob@ana.example", author: "Bob", handle: "@bob@example.social")))
        #expect(finds("@ana", in: row(body: "cc (@ana)", author: "Bob", handle: "@bob@example.social")))
    }

    @Test func anUnderscoreIsPartOfAHandleOrWord() throws {
        let tagged = row("tagged", body: "Read #daily_ and _news", handle: "@ana_@example.social")
        let plain = row("plain", body: "Read #daily and news", handle: "@ana@example.social")
        let rows = SearchableRows([tagged, plain])
        for query in ["@ana_", "#daily_,", "«_news»", "＠ana＿", "＃daily＿"] {
            let search = TimelineSearch(query)
            #expect(search.matches(tagged))
            #expect(!search.matches(plain))
            #expect(try rows.results(for: search).map(\.mergeKey) == ["tagged"])
        }
    }

    @Test func anEmptyQueryFindsNothing() throws {
        #expect(TimelineSearch("").isEmpty)
        #expect(TimelineSearch("   ").isEmpty)
        #expect(TimelineSearch("!?").isEmpty)
        #expect(!finds("", in: row(body: "anything")))
        #expect(try TimelineSearch(" ").results(in: [row(body: "anything")]).isEmpty)
    }

    @Test func resultsKeepTheTimelineOrder() throws {
        let rows = [row("a", body: "cat one"), row("b", body: "dog"), row("c", body: "cat two"), row("d", body: "Cat three")]
        #expect(try TimelineSearch("cat").results(in: rows).map(\.mergeKey) == ["a", "c", "d"])
    }

    @Test func aCancelledSearchStops() async {
        let rows = (0..<1_000).map { row("k\($0)", body: "cat \($0)") }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try SearchableRows(rows).results(for: TimelineSearch("cat"))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func searchingTwoThousandRowsIsFast() async throws {
        let rows = SeedFeed.items(count: 2_000).map { row($0.remoteID, body: $0.body, title: $0.title) }
        var searchable: SearchableRows?
        let prepared = await Scaling.fastest(within: .milliseconds(150)) { searchable = SearchableRows(rows) }
        // Once each time the view's rows change, off the main thread.
        #expect(prepared < .milliseconds(150), "Preparing took \(prepared)")
        // A word that is rare, so nearly every row is read in full, then
        // two common ones.
        for query in ["zyzzyva", "the apple", "swift"] {
            let elapsed = try await Scaling.fastest(within: .milliseconds(50)) { _ = try searchable?.results(for: TimelineSearch(query)) }
            // One keystroke's search, also off the main thread.
            #expect(elapsed < .milliseconds(50), "\(query) took \(elapsed)")
        }
    }
}
