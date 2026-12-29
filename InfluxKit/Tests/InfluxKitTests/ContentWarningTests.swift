import Foundation
import GRDB
import Testing
@testable import InfluxKit

// Posts marked adult or sensitive, and authors the reader hides (ADR 0064).

private let at = Date(timeIntervalSince1970: 1_800_000_000)
private let home = Source(id: "m", kind: .mastodonHome, accountID: "@me@example.social", title: "Home", colorIndex: 0)

private func post(_ id: String, by handle: String = "@ana@example.social", body: String = "Words", sourceID: String = home.id,
                  mergeKey: String? = nil, warning: Item.ContentWarning? = nil) -> Item {
    Item(sourceID: sourceID, remoteID: id, kind: .post, mergeKey: mergeKey ?? id, authorName: "Ana", authorHandle: handle, body: body,
         url: "https://example.social/\(id)", publishedAt: at, fetchedAt: at,
         linkCard: Item.LinkCard(url: "https://example.com", site: "example.com", title: "Card"),
         media: [Item.Media(kind: .image, url: "https://example.com/a.jpg", width: 4, height: 3)!],
         quote: Item.Quote(mergeKey: "q", url: nil, authorName: "Bo", authorHandle: "@bo", body: "Quoted"),
         viewer: Item.Viewer(), links: [Item.Link(start: 0, length: 5, url: "https://example.com")], contentWarning: warning)
}

private func store(_ items: [Item]) async throws -> InfluxStore {
    let store = try InfluxStore.inMemory()
    try await store.save(sources: [home])
    try await store.insert(items)
    return store
}

@Suite struct CoveredRows {
    @Test func aPostMarkedAdultShowsOnlyItsWarning() async throws {
        let store = try await store([post("1", warning: .init(reason: "Adult content", coversText: true))])
        let row = try #require(try await store.rows().first)
        #expect(row.shownBody == "Adult content\n\nHidden. Open the post to see it.")
        #expect(row.media.isEmpty && row.linkCard == nil && row.shownQuote == nil && row.shownLinks.isEmpty)
        #expect(row.translationInput(quote: false) == nil && row.translationInput(quote: true) == nil)
        // The post itself is kept whole, for the Reader once it's uncovered.
        let item = try #require(try await store.item(id: row.id))
        #expect(item.body == "Words" && item.media.count == 1 && item.contentWarning?.reason == "Adult content")
        // Filters still read what is covered.
        #expect(TimelineFilter([ContentFilter(pattern: "words", match: .keyword)]).hides(row))
    }

    @Test func sensitivePicturesLeaveTheTextReadable() async throws {
        let store = try await store([post("1", warning: .init(reason: "Sensitive content", coversText: false))])
        let row = try #require(try await store.rows().first)
        #expect(row.shownBody == "Words\n\nSensitive content hidden. Open the post to see it.")
        #expect(row.media.isEmpty && row.linkCard == nil)
        #expect(row.shownLinks.count == 1 && row.shownQuote != nil)
        #expect(row.postText == "Words")
    }

    @Test func anUnmarkedPostIsShownAsItWas() async throws {
        let row = try #require(try await store([post("1")]).rows().first)
        #expect(row.contentWarning == nil && row.shownBody == "Words")
        #expect(row.media.count == 1 && row.linkCard != nil && row.shownQuote != nil)
    }

    @Test func aMarkOnAnyCopyCoversTheRow() async throws {
        let store = try InfluxStore.inMemory()
        let list = Source(id: "l", kind: .mastodonList, accountID: "@me@example.social", title: "List", colorIndex: 1)
        try await store.save(sources: [home, list])
        try await store.insert([
            post("1", mergeKey: "same"),
            post("2", sourceID: list.id, mergeKey: "same", warning: .init(reason: "Nudity", coversText: true)),
        ])
        let rows = try await store.rows()
        #expect(rows.count == 1 && rows.first?.contentWarning?.reason == "Nudity")
    }

    /// The copy a row is shown from may ask for less than another does.
    @Test func theMarkThatCoversTheWordsWins() async throws {
        let pictures = Item.ContentWarning(reason: "Sensitive content", coversText: false)
        let everything = Item.ContentWarning(reason: "Adult content", coversText: true)
        let list = Source(id: "l", kind: .mastodonList, accountID: "@me@example.social", title: "List", colorIndex: 1)
        for (first, second) in [(pictures, everything), (everything, pictures)] {
            let store = try InfluxStore.inMemory()
            try await store.save(sources: [home, list])
            try await store.insert([
                post("1", mergeKey: "same", warning: first), post("2", sourceID: list.id, mergeKey: "same", warning: second),
            ])
            let row = try #require(try await store.rows().first)
            #expect(row.contentWarning == everything)
            var opened = post("1", warning: first)
            opened.cover(with: second)
            #expect(opened.contentWarning == everything)
            opened.cover(with: nil)
            #expect(opened.contentWarning == everything)
        }
    }
}

@Suite struct HiddenAuthors {
    @Test func hidingAnAuthorTakesTheirPostsOutOfEveryView() async throws {
        let store = try await store([post("1"), post("2", by: "@bo@example.social")])
        try await store.hide(author: "@Ana@example.social")
        #expect(try await store.rows(inView: SavedView.allID).map(\.authorHandle) == ["@bo@example.social"])
        // Once, however often it is asked, and undone by its filter.
        try await store.hide(author: "ana@example.social")
        let filter = try #require(try await store.filters().first)
        #expect(try await store.filters().count == 1 && filter.match == .author && filter.isValid)
        try await store.deleteFilter(id: filter.id)
        #expect(try await store.rows(inView: SavedView.allID).count == 2)
    }

    @Test func aPostQuotingThemStaysWithoutTheQuote() async throws {
        let store = try await store([post("1")])
        try await store.hide(author: "@bo")
        let row = try #require(try await store.rows(inView: SavedView.allID).first)
        #expect(row.body == "Words" && row.quote == nil && row.shownQuote == nil)
        // Its translation can still be kept.
        try await store.saveTranslations([(row, false, ReadingTranslation(source: "en", target: "de", answer: TranslatedText(body: "Worte")))])
        #expect(try await store.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM localTranslation") } == 1)
        let thread = PostThread(ancestors: [post("a")], post: post("p"), replies: [.init(item: post("r"), depth: 1)])
        let shown = thread.hiding(try await store.filters())
        #expect(shown.ancestors.first?.quote == nil && shown.post.quote == nil && shown.replies.first?.item.quote == nil)
        #expect(shown.replies.count == 1)
    }

    @Test func hidingAgainSwitchesTheFilterBackOn() async throws {
        let store = try await store([post("1")])
        try await store.hide(author: "@ana@example.social")
        var filter = try #require(try await store.filters().first)
        filter.isEnabled = false
        try await store.save(filter: filter)
        #expect(try await store.rows(inView: SavedView.allID).count == 1)
        try await store.hide(author: "@ana@example.social")
        #expect(try await store.rows(inView: SavedView.allID).isEmpty)
        #expect(try await store.filters().count == 1)
    }

    @Test func onlyTheWholeHandleMatches() async throws {
        let filter = TimelineFilter([.hiding(author: "@ana")])
        #expect(filter.hides(author: "@ANA") && filter.hides(author: "ana"))
        #expect(!filter.hides(author: "@anabel") && !filter.hides(author: "@ana@example.social") && !filter.hides(author: ""))
        #expect(TimelineFilter([.hiding(author: " @ ")]).isEmpty)
    }

    @Test func theDeskDoesNotCountThem() async throws {
        let store = try await store([post("0"), post("1"), post("2"), post("3", by: "@bo@example.social")])
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (at, "0")))
        #expect(try await store.deskTally().views[SavedView.allID] == 3)
        try await store.hide(author: "@ana@example.social")
        #expect(try await store.deskTally().views[SavedView.allID] == 1)
    }

    @Test func aThreadLosesTheirRepliesAndTheAnswersToThem() {
        func reply(_ id: String, _ handle: String, _ depth: Int) -> PostThread.Reply { .init(item: post(id, by: handle), depth: depth) }
        let thread = PostThread(ancestors: [post("a", by: "@bad"), post("b", by: "@ok")], post: post("p", by: "@bad"), replies: [
            reply("1", "@ok", 1), reply("2", "@bad", 2), reply("3", "@ok", 3), reply("4", "@ok", 2), reply("5", "@bad", 1), reply("6", "@ok", 1),
        ])
        let shown = thread.hiding([.hiding(author: "@bad")])
        #expect(shown.ancestors.map(\.remoteID) == ["b"])
        #expect(shown.post.remoteID == "p")
        #expect(shown.replies.map(\.item.remoteID) == ["1", "4", "6"])
        #expect(thread.hiding([]) == thread)
    }
}
