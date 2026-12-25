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

    /// A page that got no answer on a weak connection (an airport's
    /// Wi-Fi) is asked for again after a short hold, not the next day; a
    /// page that was answered with an error waits a day as before.
    @Test func aPageThatGotNoAnswerIsAskedForAgainSoon() async throws {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "feed", kind: .rss, title: "News", colorIndex: 0)
        let start = Date()
        let missing = URL(string: "https://example.com/missing")!
        try await store.save(sources: [source])
        try await store.insert([
            Item(sourceID: source.id, remoteID: "1", kind: .article, mergeKey: "one", authorName: "News",
                 authorHandle: "", body: "Summary", url: url.absoluteString, publishedAt: start, fetchedAt: start),
            Item(sourceID: source.id, remoteID: "2", kind: .article, mergeKey: "two", authorName: "News",
                 authorHandle: "", body: "Summary", url: missing.absoluteString, publishedAt: start, fetchedAt: start),
        ])
        let clock = TestClock(start)
        let http = FakeHTTPClient { request in
            if request.url == missing { return .init(status: 404) }
            throw ConnectorError.offline
        }
        let library = ArticleLibrary(store: store, resolver: .testing(http), now: { clock.now })
        await library.fill()
        #expect(http.requests.count == 2)
        #expect(try await store.pendingReaderArticles(now: start) == [url.absoluteString])

        // Within the hold, a fill leaves the page alone.
        clock.now = start.addingTimeInterval(60)
        await library.fill()
        #expect(http.requests.count == 2)

        // After it, the connection is back and the page is kept.
        clock.now = start.addingTimeInterval(ArticleLibrary.unansweredHold + 1)
        http.respond { request in
            if request.url == missing { return .init(status: 404) }
            return .init(headers: ["Content-Type": "text/html"], text: "<article><p>Full article.</p></article>")
        }
        await library.fill()
        #expect(http.requests.count == 3)
        #expect(try await store.readerArticle(url)?.paragraphs.first?.text == "Full article.")
        #expect(try await store.pendingReaderArticles(now: clock.now).isEmpty)
    }

    /// A page that was answered but held no article is asked for again once
    /// a day while its article is new, and then only when the reader opens it.
    @Test func aPageWithNoArticleIsGivenUpAfterAFewDays() async throws {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "feed", kind: .rss, title: "News", colorIndex: 0)
        let start = Date()
        try await store.save(sources: [source])
        try await store.insert([
            Item(sourceID: source.id, remoteID: "1", kind: .article, mergeKey: "one", authorName: "News",
                 authorHandle: "", body: "Summary", url: url.absoluteString, publishedAt: start, fetchedAt: start),
        ])
        let clock = TestClock(start)
        let http = FakeHTTPClient { _ in .init(headers: ["Content-Type": "text/html"], text: "<nav>Sign in to read</nav>") }
        let library = ArticleLibrary(store: store, resolver: .testing(http), now: { clock.now })
        var asked: [Int] = []
        for hour in stride(from: 0, through: 14 * 24, by: 6) {
            clock.now = start.addingTimeInterval(TimeInterval(hour) * 3600 + 1)
            let before = http.requests.count
            await library.fill()
            if http.requests.count > before { asked.append(hour) }
        }
        #expect(asked == [0, 30, 60])
        // Opening it always asks.
        let before = http.requests.count
        #expect(await library.article(at: url) == nil)
        #expect(http.requests.count == before + 1)

        // One never asked for is, however old its article.
        try await store.insert([
            Item(sourceID: source.id, remoteID: "2", kind: .article, mergeKey: "two", authorName: "News",
                 authorHandle: "", body: "Summary", url: "https://example.com/late", publishedAt: start, fetchedAt: start),
        ])
        #expect(try await store.pendingReaderArticles(now: clock.now) == ["https://example.com/late"])
    }

    /// Offline, a fill stops after a few pages in a row get no answer,
    /// rather than spending a timeout on every page waiting.
    @Test func aFillStopsWhenPagesInARowGetNoAnswer() async throws {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "feed", kind: .rss, title: "News", colorIndex: 0)
        let now = Date()
        try await store.save(sources: [source])
        try await store.insert((1...6).map { index in
            Item(sourceID: source.id, remoteID: "\(index)", kind: .article, mergeKey: "item\(index)", authorName: "News",
                 authorHandle: "", body: "Summary", url: "https://example.com/\(index)", publishedAt: now, fetchedAt: now)
        })
        let http = FakeHTTPClient { _ in throw ConnectorError.offline }
        let library = ArticleLibrary(store: store, resolver: .testing(http), now: { now })
        await library.fill()
        #expect(http.requests.count == ArticleLibrary.unansweredInARow)
        #expect(try await store.pendingReaderArticles(now: now).count == 6)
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

/// Formatting and pictures: a news-network page laid out like the one that
/// showed every line as body text (section label, byline, date, credit,
/// story-stream box, author bio and ads all inline).
@Suite struct ReaderFormattingTests {
    let base = URL(string: "https://www.example.com/2026/12/8/ringside-roundup")!

    func fixture() throws -> String {
        let url = try #require(Bundle.module.url(forResource: "news-network-article", withExtension: "html", subdirectory: "Fixtures/reader"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test func aNewsPageKeepsItsShapeAndDropsThePagesFurniture() throws {
        let article = try #require(ReaderArticle.extract(try fixture(), base: base))
        let blocks = article.paragraphs.map { "\($0.kind?.rawValue ?? "body"): \($0.text)" }
        #expect(blocks == [
            "standfirst: One star’s contract status will be talked about until it gets resolved. Plus, more rumors for the day!",
            "image: Promotion via Example Images",
            "heading: Lead rumor: the contract status",
            "body: The subject of the star and her contract status continues to be a point of interest. There have been too many updates to count and we’ve got another that sounds awfully similar to ones before it.",
            "body: She still has yet to sign, per a report.",
            "image: The arena before the show. Example Photos",
            "subheading: Other notes",
            "item: A title rematch is being talked about for January, with both sides said to be interested in it.",
            "item: The halftime show is still on the schedule, according to people who have seen the plans for it.",
            "quote: All feelings internally are that they expect her to sign.",
        ])
        #expect(article.byline == "Jordan Avery")
        #expect(article.published == ISO8601DateFormatter().date(from: "2026-12-08T06:00:00Z"))
        #expect(article.format == ReaderArticle.currentFormat)
    }

    @Test func picturesAreTheArticlesOwnAtAUsefulSize() throws {
        let article = try #require(ReaderArticle.extract(try fixture(), base: base))
        let images = article.paragraphs.compactMap(\.image)
        #expect(images.map(\.url) == [
            "https://cdn.example.com/uploads/hero.jpg?w=1200",
            "https://www.example.com/uploads/inline.jpg",
        ])
        #expect(images[0].width == 2400 && images[0].height == 1600)
        #expect(images[0].alt == "A wrestler walks to the ring")
        let inline = try #require(article.paragraphs.first { $0.image?.url.hasSuffix("inline.jpg") == true })
        #expect(inline.links == [Item.Link(start: 27, length: 14, url: "https://example.com/photos")])
    }

    @Test func anArticlesOwnHeaderKeepsItsSummaryAndPictureOnly() throws {
        let html = """
            <head><meta property="og:title" content="A headline"><meta name="description" content="What it is about."></head>
            <article><header><span>World</span><h1>A headline</h1><p>What it is about.</p><span>Share this</span>
            <img src="https://cdn.example.com/lead.jpg" width="1600" height="900"></header>
            <p>The words of the article, which go on for long enough to be read as the body.</p></article>
            """
        let article = try #require(ReaderArticle.extract(html, base: base))
        #expect(article.paragraphs.map { $0.kind?.rawValue ?? "body" } == ["standfirst", "image", "body"])
    }

    /// Script inside an ad box can hold markup in its strings and stray `<` comparisons, and none of
    /// that may knock the reader off the story into the page's own leftovers.
    @Test func scriptStringsInsideAdsDontSwallowTheStory() throws {
        let url = try #require(Bundle.module.url(forResource: "ad-interstitial-article", withExtension: "html", subdirectory: "Fixtures/reader"))
        let html = try String(contentsOf: url, encoding: .utf8)
        let article = try #require(ReaderArticle.extract(html, base: base))
        let text = article.paragraphs.map(\.text).joined(separator: "\n")
        #expect(text.contains("hospice like a hotel"))
        #expect(text.contains("opens online this week"))
        #expect(text.contains("between a parent and child"))
        for junk in ["redirected", "Newswire", "Powered by", "Copyright", "Not the story", "unrelated", "Related Stories",
                     "Watch on", "More Stories", "Preferred Source", "Services to share"] {
            #expect(!text.contains(junk), "kept \(junk)")
        }
        #expect(article.paragraphs.contains { $0.image?.url.contains("quiet-hours.jpg") == true })
    }

    /// "Author" inside a longer class name, as in a story laid out with an author ruler, doesn't make
    /// the whole story a byline; a class that ends in it does.
    @Test func aBylineIsNamedByTheEndOfItsClass() throws {
        let story = "<p>A whole paragraph of the story that has to stay in the body, not the byline.</p>"
        let ruled = try #require(ReaderArticle.extract("<article><div class='article-author-ruler post'>\(story)</div></article>", base: base))
        #expect(ruled.paragraphs.map(\.text).contains { $0.contains("has to stay in the body") })
        let named = try #require(ReaderArticle.extract("<article><div class='post-author'>Sam Writer</div>\(story)</article>", base: base))
        #expect(named.byline == "Sam Writer")
    }

    /// A page whose main column comes out empty gives no reader view rather than its footer.
    @Test func anEmptyMainColumnGivesNothingRatherThanThePagesLeftovers() {
        let html = "<body><div id='timer'>You will be redirected back to your article in seconds</div><main><script>var a = 1;</script></main><p>Copyright 2026 Example Media, LLC. All Rights Reserved.</p></body>"
        #expect(ReaderArticle.extract(html, base: base) == nil)
    }

    @Test func orderedListsKeepTheirOwnNumbers() throws {
        let intro = "<p>Steps to follow, in the order given here by the team.</p>"
        func numbers(_ list: String) throws -> [Int] {
            try #require(ReaderArticle.extract("<article>\(intro)\(list)</article>", base: base)).paragraphs.compactMap(\.number)
        }
        #expect(try numbers("<ol><li>First</li><li>Second</li></ol>") == [1, 2])
        #expect(try numbers("<ol start='5'><li>Fifth step</li><li>Sixth step</li></ol>") == [5, 6])
        #expect(try numbers("<ol reversed start='3'><li>Third</li><li>Second</li><li>First</li></ol>") == [3, 2, 1])
        #expect(try numbers("<ol><li>One</li><li value='7'>Seven</li><li>Eight</li></ol>") == [1, 7, 8])
        #expect(try numbers("<ol start='9223372036854775807'><li>Last</li><li>After</li></ol>") == [Int.max])
        #expect(try numbers("<ol reversed start='-9223372036854775808'><li>Least</li><li>After</li></ol>") == [Int.min])
    }

    @Test func listItemsWithoutClosingTagsEndWithTheirList() throws {
        let html = "<article><p>Steps to follow, in the order given here by the team.</p><ul><li>First<li>Second</ul><p>Article body.</p></article>"
        let article = try #require(ReaderArticle.extract(html, base: base))
        #expect(article.paragraphs.map { $0.kind?.rawValue ?? "body" } == ["body", "item", "item", "body"])
        let nested = "<article><p>Steps to follow, in the order given here by the team.</p><ul><li>Outer<ul><li>Inner</ul><li>Next</ul><p>Article body.</p></article>"
        let second = try #require(ReaderArticle.extract(nested, base: base))
        #expect(second.paragraphs.map { $0.kind?.rawValue ?? "body" } == ["body", "item", "item", "item", "body"])
    }

    @Test func linkedListItemsAndLinksAfterTheFirstParagraphStay() throws {
        let html = """
            <article><p>Here are the resources we leaned on most this week while we planned the move, and each one is worth a read on its own.</p>
            <ul><li><a href='/first'>First resource</a></li><li><a href='/second'>Second resource</a></li></ul>
            <p><a href='/third'>Third resource</a></p></article>
            """
        let article = try #require(ReaderArticle.extract(html, base: base))
        #expect(article.paragraphs.map(\.text).suffix(3) == ["First resource", "Second resource", "Third resource"])
        #expect(article.paragraphs.first { $0.text == "First resource" }?.kind == .item)
    }

    @Test func aRoundupOfLinksInAFeedEntryStays() throws {
        let article = try #require(ReaderArticle.extract("<ul><li><a href='/first'>First resource</a></li></ul>", base: base))
        #expect(article.paragraphs.map(\.text) == ["First resource"])
    }

    @Test func picturesOnHostsThatOnlyLookLikeTrackersStay() throws {
        let kept = ["https://static01.nyt.com/images/a.jpg", "https://blogger.googleusercontent.com/img/b.jpg", "https://cdn.example.com/c.jpg"]
        let dropped = ["https://t.co/i/p.jpg", "https://ads.example.com/a.jpg", "https://c.amazon-adsystem.com/x.jpg",
                       "https://www.google-analytics.com/c.jpg", "https://securepubads.g.doubleclick.net/p.jpg"]
        let images = (kept + dropped).map { "<img src='\($0)' width='800' height='600'>" }.joined()
        let html = "<article><p>The words of the article, long enough to read as its body.</p>\(images)</article>"
        let article = try #require(ReaderArticle.extract(html, base: base))
        #expect(article.paragraphs.compactMap(\.image?.url) == kept)
    }

    @Test func compactAndMultilineSrcsetsPickTheLargePicture() throws {
        for srcset in ["/thumb.jpg 100w,/large.jpg 1600w", "/thumb.jpg 100w,\n  /large.jpg 1600w", "/thumb.jpg 100w, /large.jpg 1600w"] {
            let html = "<article><p>The words of the article, long enough to read as its body.</p><img srcset='\(srcset)' src='/thumb.jpg'></article>"
            let article = try #require(ReaderArticle.extract(html, base: base))
            #expect(article.paragraphs.compactMap(\.image?.url).first?.hasSuffix("/large.jpg") == true, "\(srcset)")
        }
    }

    @Test func aPictureWithOneSizeKeepsNeither() throws {
        let html = "<article><p>The words of the article, long enough to read as its body.</p><img src='/a.jpg' width='600'><img src='/b.jpg' width='600' height='400'></article>"
        let images = try #require(ReaderArticle.extract(html, base: base)).paragraphs.compactMap(\.image)
        #expect(images.map(\.width) == [nil, 600])
        #expect(images.map(\.height) == [nil, 400])
    }

    @Test func aPictureAlsoShownOutsideTheArticleStaysInIt() throws {
        let html = "<img src='/hero.jpg'><article><p>The words of the article, long enough to read as its body.</p><img src='/hero.jpg'><img src='/hero.jpg'></article>"
        let article = try #require(ReaderArticle.extract(html, base: base))
        #expect(article.paragraphs.compactMap(\.image?.url) == ["https://www.example.com/hero.jpg"])
    }

    @Test func aDateThatStartsASentenceIsPartOfIt() throws {
        let html = "<article><p>The words of the article, long enough to read as its body and then some more.</p><p><time datetime='2026-12-08'>December 8, 2026</time> was the day the strike began.</p></article>"
        let article = try #require(ReaderArticle.extract(html, base: base))
        #expect(article.paragraphs.last?.text == "December 8, 2026 was the day the strike began.")
        #expect(article.published == nil)
    }

    @Test func theDateInsideABylineIsTheDateNotTheName() throws {
        let body = "<p>The words of the article, long enough to read as its body and then some more.</p>"
        let one = "<article><div class='byline'>By Jane Doe <time datetime='2026-12-08T06:00:00Z'>December 8, 2026</time></div>\(body)</article>"
        let first = try #require(ReaderArticle.extract(one, base: base))
        #expect(first.byline == "Jane Doe")
        #expect(first.published == ISO8601DateFormatter().date(from: "2026-12-08T06:00:00Z"))
        let two = "<article><div class='byline'><span>Jane Doe</span> · <span class='date'>Dec 8, 2026</span></div>\(body)</article>"
        #expect(try #require(ReaderArticle.extract(two, base: base)).byline == "Jane Doe")
    }

    @Test func theWinningArticleKeepsItsOwnWriterAndDate() throws {
        let html = """
            <article><div class='byline'>By Preview Writer</div><time datetime='2026-12-01T06:00:00Z'>Dec 1</time><p>A short teaser.</p></article>
            <article><div class='byline'>By Real Writer</div><time datetime='2026-12-08T06:00:00Z'>Dec 8</time>
            <p>The words of the article, long enough to read as its body and then some more words besides.</p>
            <p>And another paragraph that makes this article the longest one on the page by far.</p></article>
            """
        let article = try #require(ReaderArticle.extract(html, base: base))
        #expect(article.byline == "Real Writer")
        #expect(article.published == ISO8601DateFormatter().date(from: "2026-12-08T06:00:00Z"))
        let outer = "<div class='byline'>By Page Writer</div><article><p>The words of the article, long enough to read as its body.</p></article>"
        #expect(try #require(ReaderArticle.extract(outer, base: base)).byline == "Page Writer")
    }

    @Test func thePageHeadlineIsNotShownTwice() throws {
        let article = try #require(ReaderArticle.extract("<article><h1>Big news today</h1><p>The words of the article, long enough to read.</p></article>", base: base))
        #expect(article.blocks(under: "Big News Today").map(\.text) == ["The words of the article, long enough to read."])
        #expect(article.blocks(under: "Something else").count == 2)
    }

    @Test func articlesKeptBeforeFormatTwoStillDecode() throws {
        let old = Data(#"{"paragraphs":[{"text":"Kept text","links":[]}]}"#.utf8)
        let article = try JSONDecoder().decode(ReaderArticle.self, from: old)
        #expect(article.paragraphs.first?.kind == nil)
        #expect(article.format == nil)
    }

    @Test func aPageKeptUnderAnOlderFormatIsFetchedAgainOnce() async throws {
        let store = try InfluxStore.inMemory()
        let url = URL(string: "https://example.com/older")!
        let old = ReaderArticle(paragraphs: [.init(text: "Old text", links: [])], format: nil)
        try await store.saveReaderArticle(old, at: url)
        let offline = FakeHTTPClient(routes: [:])
        #expect(await ArticleLibrary(store: store, resolver: .testing(offline)).article(at: url)?.paragraphs.first?.text == "Old text")
        let http = FakeHTTPClient(routes: [url.absoluteString: .init(headers: ["Content-Type": "text/html"], text: "<article><h2>New</h2><p>New text.</p></article>")])
        let library = ArticleLibrary(store: store, resolver: .testing(http))
        #expect(await library.article(at: url)?.paragraphs.map(\.text) == ["New", "New text."])
        _ = await library.article(at: url)
        #expect(http.requests.count == 1)
    }
}

/// A clock a test moves by hand.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date
    init(_ now: Date) { _now = now }
    var now: Date {
        get { lock.withLock { _now } }
        set { lock.withLock { _now = newValue } }
    }
}
