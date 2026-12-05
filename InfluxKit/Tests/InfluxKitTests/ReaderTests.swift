import Foundation
import Testing
@testable import InfluxKit

@Suite struct ReaderTests {
    let url = URL(string: "https://example.com/notice")!

    @Test func extractsParagraphsAndRelativeLinks() throws {
        let html = """
            <head><title>Site</title></head><main>Elsewhere<article>
            <header data-label="a > b">Subscribe</header><p>The café &amp; <a href='../path'>river</a>.</p>
            <script>discard()</script><p>Back on   Saturday.</p></article><article>Related link.</article></main><footer>More</footer>
            """
        let article = try #require(ReaderArticle.extract(html, base: url))
        #expect(article.paragraphs.map(\.text) == ["The café & river.", "Back on Saturday."])
        #expect(article.paragraphs[0].links == [Item.Link(start: 11, length: 5, url: "https://example.com/path")])
    }

    @Test func refreshCachesThePageAndASecondLibraryReadsItOffline() async throws {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "feed", kind: .rss, title: "News", colorIndex: 0)
        let now = Date()
        let item = Item(sourceID: source.id, remoteID: "1", kind: .article, mergeKey: "one", authorName: "News",
                        authorHandle: "", body: "Summary", url: url.absoluteString, publishedAt: now, fetchedAt: now)
        try await store.save(sources: [source])
        try await store.insert([item])
        let http = FakeHTTPClient(routes: [url.absoluteString: .init(headers: ["Content-Type": "text/html"], text: "<article><p>Full article.</p></article>")])
        let library = ArticleLibrary(store: store, resolver: .testing(http))
        await library.fill()
        #expect(http.requests.count == 1)
        let offline = FakeHTTPClient(routes: [:])
        let reopened = ArticleLibrary(store: store, resolver: .testing(offline))
        #expect(await reopened.article(at: url)?.paragraphs.first?.text == "Full article.")
        #expect(offline.requests.isEmpty)
        try await store.setArticle(mergeKey: "one", bookmarked: true, at: now)
        let later = now.addingTimeInterval(InfluxStore.articleRetention + 3600)
        try await store.prune(now: later)
        #expect(try await store.readerArticle(url) != nil)
        try await store.setArticle(mergeKey: "one", bookmarked: false, at: later)
        try await store.prune(now: later)
        #expect(try await store.readerArticle(url) == nil)
    }

    @Test func feedContentIsSavedWithItsItemEvenWithoutAWebAddress() async throws {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "feed", kind: .rss, title: "News", colorIndex: 0)
        try await store.save(sources: [source])
        let now = Date()
        let item = Item(sourceID: source.id, remoteID: "1", kind: .article, mergeKey: "one", authorName: "News",
                        authorHandle: "", body: "Summary", publishedAt: now, fetchedAt: now)
        var page = FetchedPage(items: [item], newer: nil, older: nil)
        page.feedArticles["1"] = ReaderArticle.extract("<p>Inline content</p>", base: nil)
        let request = FetchRequest(direction: .newer, cursor: nil, notBefore: .distantPast, now: now)
        _ = try await store.record(page, for: request, sourceID: source.id)
        let id = try #require(try await store.rows(inView: SavedView.allID).first?.id)
        #expect(await ArticleLibrary(store: store).feedArticle(for: id)?.paragraphs.first?.text == "Inline content")
    }
}
