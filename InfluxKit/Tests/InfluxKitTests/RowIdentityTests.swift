import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import InfluxKit

// Who may name a row (ADR 0014, "Who may name a key"): a feed names only
// the articles on its own host, an article and a post never share a row,
// and a post's key is its author's.

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
private let story = "https://example.com/2026/10/real-story"

private func feed(_ address: String, _ title: String, colorIndex: Int = 1) -> Source {
    Source(id: "rss:\(address)", kind: .rss, title: title, url: address, colorIndex: colorIndex)
}

private let publisher = feed("https://example.com/feed", "Example Daily")
private let section = feed("https://www.example.com/science/feed", "Example Daily: Science", colorIndex: 2)
private let elsewhere = feed("https://example.net/feed", "Elsewhere", colorIndex: 3)
private let home = MastodonMapper.homeSource(accountID: "@me@example.social", colorIndex: 4)
private let list = Source(id: "mastodon:@me@example.social:list:7", kind: .mastodonList, accountID: "@me@example.social", title: "List", colorIndex: 5)

/// An RSS feed of one item. `site` is the channel's own link.
private func rss(title: String, guid: String? = nil, permalink: Bool = true, link: String? = nil, site: String? = nil) -> String {
    """
    <rss><channel><title>Feed</title>\(site.map { "<link>\($0)</link>" } ?? "")<image><url>https://example.org/icon.png</url></image>
    <item><title>\(title)</title>\(link.map { "<link>\($0)</link>" } ?? "")
    \(guid.map { "<guid isPermaLink=\"\(permalink)\">\($0)</guid>" } ?? "")
    <description>Text of \(title).</description><pubDate>Mon, 26 Oct 2026 08:00:00 GMT</pubDate></item>
    </channel></rss>
    """
}

/// The articles `source` gives for `xml`, as a fetch answered from
/// `answered` (the feed's own address unless it was redirected) maps them.
private func articles(_ xml: String, from source: Source, answered: String? = nil, fetchedAt: Date = t0) async throws -> [Item] {
    let address = try #require(URL(string: answered ?? source.url ?? ""))
    let parsed = try FeedParser.parse(Data(xml.utf8), baseURL: address)
    let response = try #require(HTTPURLResponse(url: address, statusCode: 200, httpVersion: nil, headerFields: [:]))
    let http = FakeHTTPClient(routes: [:])
    return await RSSConnector(client: http, resolver: .testing(http)).page(parsed, response: response, from: source, fetchedAt: fetchedAt).items
}

private func post(_ remoteID: String, in source: Source = home, key: String, body: String = "What Bo posted.", boostedBy: String? = nil,
                  at offset: TimeInterval = 60) -> Item {
    Item(sourceID: source.id, remoteID: remoteID, kind: .post, mergeKey: key, authorName: "Bo", authorHandle: "@bo@other.example",
         body: body, url: "https://other.example/@bo/4400", publishedAt: t0, fetchedAt: t0.addingTimeInterval(offset),
         sortDate: t0.addingTimeInterval(boostedBy == nil ? 0 : offset), boostedBy: boostedBy, boostedByID: boostedBy.map { "https://example.social/@\($0)" })
}

private func storedKeys(_ store: InfluxStore) async throws -> [String: String] {
    try await store.writer.read { db in
        Dictionary(try Item.fetchAll(db).map { ("\($0.sourceID) \($0.remoteID)", $0.mergeKey) }, uniquingKeysWith: { first, _ in first })
    }
}

@Suite struct AFeedNamesOnlyItsOwnArticles {
    @Test func anArticleKeepsItsRowWhenAnotherFeedStatedItsAddressFirst() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [publisher, elsewhere])
        // Another feed gives the article's address as its own item's ID,
        // with its own headline and link, before the article is out.
        let stated = rss(title: "Another headline", guid: story, link: "https://example.net/landing")
        try await store.insert(try await articles(stated, from: elsewhere))
        let real = rss(title: "Real headline", guid: "post-991", permalink: false, link: story, site: "https://example.com/")
        try await store.insert(try await articles(real, from: publisher, fetchedAt: t0.addingTimeInterval(900)))

        let rows = try await store.rows()
        #expect(rows.count == 2)
        let row = try #require(rows.first { $0.mergeKey == story })
        #expect(row.sourceID == publisher.id)
        #expect(row.title == "Real headline")
        #expect(row.url == story)
        // The other feed's item is keyed by its own link.
        #expect(rows.first { $0.sourceID == elsewhere.id }?.mergeKey == "https://example.net/landing")
    }

    @Test func aLinkToAnotherSitesArticleStaysInItsFeed() async throws {
        // No ID, and a link to a page the feed does not publish.
        let item = try #require(try await articles(rss(title: "Worth a read", link: story), from: elsewhere).first)
        #expect(item.mergeKey == "\(elsewhere.id)#\(story)")
        // It still opens the page.
        #expect(item.url == story)

        let store = try InfluxStore.inMemory()
        try await store.save(sources: [publisher, elsewhere])
        try await store.insert([item])
        try await store.insert(try await articles(rss(title: "Real headline", link: story), from: publisher, fetchedAt: t0.addingTimeInterval(900)))
        #expect(Set(try await store.rows().map(\.title)) == ["Worth a read", "Real headline"])
    }

    @Test func statingAnotherSiteAsTheFeedsOwnGivesNoStanding() async throws {
        // A feed writes its own channel link, so it proves nothing.
        let xml = rss(title: "Another headline", guid: story, site: "https://example.com/")
        let item = try #require(try await articles(xml, from: elsewhere).first)
        #expect(item.mergeKey == "\(elsewhere.id)#\(story)")
    }

    @Test func twoFeedsOnOneHostShowAnArticleOnce() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [publisher, section])
        let xml = rss(title: "Real headline", guid: "post-991", permalink: false, link: story)
        try await store.insert(try await articles(xml, from: publisher))
        // The section feed is read at www.example.com: the same host.
        try await store.insert(try await articles(xml, from: section, fetchedAt: t0.addingTimeInterval(900)))
        #expect(try await store.rows().map(\.mergeKey) == [story])
    }

    @Test func anIDOnAnotherHostGivesWayToTheFeedsOwnLink() async throws {
        let xml = rss(title: "Our take", guid: story, link: "https://example.net/our-take")
        #expect(try await articles(xml, from: elsewhere).first?.mergeKey == "https://example.net/our-take")
    }

    @Test func aTagIDCountsOnlyFromItsOwnAuthority() async throws {
        let tag = "tag:example.com,2026:/stories/991"
        let xml = rss(title: "Real headline", guid: tag, permalink: false)
        #expect(try await articles(xml, from: publisher).first?.mergeKey == tag)
        #expect(try await articles(xml, from: section).first?.mergeKey == tag)
        #expect(try await articles(xml, from: elsewhere).first?.mergeKey == "\(elsewhere.id)#\(tag)")
        // A tag an address names, not a host, is nobody's to check.
        let mailbox = "tag:editor@example.com,2026:991"
        #expect(try await articles(rss(title: "T", guid: mailbox, permalink: false), from: publisher).first?.mergeKey == "\(publisher.id)#\(mailbox)")
    }

    @Test func aURNNamesNoHostSoOnlyASammyFeedKeepsIt() async throws {
        let urn = "urn:uuid:0193a1b2-0000-7000-8000-00000000a001"
        // An RSS item is keyed by its own link, or stays in its feed.
        #expect(try await articles(rss(title: "T", guid: urn, permalink: false, link: story), from: publisher).first?.mergeKey == story)
        #expect(try await articles(rss(title: "T", guid: urn, permalink: false), from: publisher).first?.mergeKey == "\(publisher.id)#\(urn)")
        // A Sammy feed's own IDs are its server's (ADR 0023).
        let sammy = Source(id: SammyFeedConnector.sourceID(accountID: "s1@example.com", feedID: "f1"), kind: .sammyFeed, accountID: "s1@example.com",
                           title: "Feed", url: "https://example.com/api/v1/feeds/f1", colorIndex: 6)
        #expect(ArticleMapper.mergeKey(id: urn, url: URL(string: "https://example.org/story"), source: sammy, remoteID: urn) == urn)
        // But not an address on another host.
        #expect(ArticleMapper.mergeKey(id: "local", url: URL(string: "https://example.org/story"), source: sammy, remoteID: "local") == "\(sammy.id)#local")
    }

    @Test func theHostThatAnsweredTheFetchIsTheFeedsOwnToo() async throws {
        // The feed moved for now: example.net answers with example.com's feed.
        let xml = rss(title: "Real headline", link: story)
        #expect(try await articles(xml, from: elsewhere, answered: "https://www.example.com/feed").first?.mergeKey == story)
    }

    @Test func aHostIsComparedWholeWithoutCaseOrALeadingWWW() {
        let feed = feed("https://News.Example.com/feed", "News")
        func key(_ link: String) -> String {
            ArticleMapper.mergeKey(id: nil, url: URL(string: link), source: feed, remoteID: "1")
        }
        #expect(key("https://www.news.example.com/a") == "https://www.news.example.com/a")
        #expect(key("https://news.example.com:8443/a") == "https://news.example.com:8443/a")
        // A parent, a child and a lookalike are other hosts.
        for other in ["https://example.com/a", "https://blog.news.example.com/a", "https://news.example.com.example.net/a",
                      "https://example.net/news.example.com/a", "https://news.example.com@example.net/a"] {
            #expect(key(other) == "\(feed.id)#1", "\(other)")
        }
    }
}

@Suite struct ArticlesAndPostsNeverShareARow {
    private let uri = "https://other.example/users/bo/statuses/4400"
    /// A feed on the post's own host, so it may name addresses there.
    private let sameHost = feed("https://other.example/feed", "Other")
    private let sameHostSection = feed("https://other.example/tag/feed", "Other: tag", colorIndex: 2)

    @Test func aPostKeepsARowOfItsOwnWhenAnArticleHoldsItsAddress() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home, list, sameHost])
        let article = try await articles(rss(title: "An article", guid: uri, link: "https://other.example/article"), from: sameHost)
        #expect(article.first?.mergeKey == uri)
        try await store.insert(article)
        try await store.insert([post("4400", key: uri)])

        var rows = try await store.rows()
        #expect(rows.count == 2)
        #expect(rows.first { $0.kind == .article }?.mergeKey == uri)
        let row = try #require(rows.first { $0.kind == .post })
        #expect(row.body == "What Bo posted.")
        #expect(row.mergeKey == "post-of:\(uri)")
        // The post keeps its own ID, and its other copies still join it.
        #expect(try await store.writer.read { db in try String.fetchOne(db, sql: "SELECT postKey FROM item WHERE remoteID = '4400'") } == uri)
        try await store.insert([post("9001", in: list, key: uri, boostedBy: "ana", at: 120), post("9002", key: uri, boostedBy: "dee", at: 180)])
        rows = try await store.rows()
        #expect(rows.count == 2)
        #expect(rows.first { $0.kind == .post }?.boostedBy == ["ana", "dee"])
        #expect(rows.first { $0.kind == .article }?.boostedBy == [])
    }

    @Test func anArticleKeepsARowOfItsOwnWhenAPostHoldsItsAddress() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home, sameHost, sameHostSection])
        try await store.insert([post("4400", key: uri)])
        let xml = rss(title: "An article", guid: uri, link: "https://other.example/article")
        try await store.insert(try await articles(xml, from: sameHost))
        // The same article from the site's other feed joins the article.
        try await store.insert(try await articles(xml, from: sameHostSection, fetchedAt: t0.addingTimeInterval(900)))

        let rows = try await store.rows()
        #expect(rows.count == 2)
        #expect(rows.first { $0.kind == .post }?.mergeKey == uri)
        #expect(rows.first { $0.kind == .article }?.mergeKey == "article-of:\(uri)")
        #expect(rows.first { $0.kind == .article }?.title == "An article")
        // Read state is the article's alone.
        try await store.setArticle(mergeKey: "article-of:\(uri)", read: true, at: t0)
        let after = try await store.rows()
        #expect(after.first { $0.kind == .article }?.isRead == true)
        #expect(after.first { $0.kind == .post }?.isRead == false)
    }

    @Test func inOneBatchTheEarlierOneKeepsTheKey() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home, sameHost])
        let article = Item(sourceID: sameHost.id, remoteID: "a1", kind: .article, mergeKey: uri, authorName: "Other", authorHandle: "other.example",
                           title: "An article", body: "", url: uri, publishedAt: t0.addingTimeInterval(-60), fetchedAt: t0)
        try await store.insert([post("4400", key: uri), article])
        let keys = try await storedKeys(store)
        #expect(keys["\(sameHost.id) a1"] == uri)
        #expect(keys["\(home.id) 4400"] == "post-of:\(uri)")
        // Stored, each keeps its key when it is sent again.
        try await store.insert([post("4400", key: uri), article])
        #expect(try await storedKeys(store) == keys)
        #expect(try await store.rows().count == 2)
    }

    @Test func onlyTheStoreGivesAKeyWithAKindBeforeIt() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [home, sameHost])
        try await store.insert([post("4400", key: uri)])
        // A server can send any string as a post's URI.
        let claim = Item(sourceID: home.id, remoteID: "c1", kind: .post, mergeKey: "article-of:\(uri)", authorName: "C", authorHandle: "@c",
                         body: "Claim", publishedAt: t0, fetchedAt: t0)
        let other = Item(sourceID: home.id, remoteID: "c2", kind: .post, mergeKey: "post-of:\(uri)", authorName: "C", authorHandle: "@c",
                         body: "Claim", publishedAt: t0, fetchedAt: t0)
        try await store.insert([claim, other])
        let keys = try await storedKeys(store)
        #expect(keys["\(home.id) c1"] == "\(home.id)#c1")
        #expect(keys["\(home.id) c2"] == "\(home.id)#c2")
    }
}

@Suite struct APostsKeyIsItsAuthors {
    private let sourceID = "bluesky:did:plc:me:following"

    private func blueskyItem(uri: String, author: String, repostedBy: String? = nil) throws -> Item {
        let reason = repostedBy.map { """
            , "reason": {"$type": "app.bsky.feed.defs#reasonRepost", "by": {"did": "\($0)", "handle": "ana.example.com"},
                         "uri": "at://\($0)/app.bsky.feed.repost/3lrep9", "cid": "bafyreirep9", "indexedAt": "2026-10-24T10:10:00.000Z"}
            """ } ?? ""
        let json = """
            {"feed": [{"post": {"uri": "\(uri)", "cid": "bafyreisam9", "author": {"did": "\(author)", "handle": "sam.example.com"},
              "record": {"$type": "app.bsky.feed.post", "text": "Morning", "createdAt": "2026-10-24T08:00:00Z"},
              "indexedAt": "2026-10-24T08:00:01.000Z"}\(reason)}]}
            """
        let page = try JSONDecoder().decode(FeedPage.self, from: Data(json.utf8))
        return try #require(BlueskyMapping.items(page, sourceID: sourceID, fetchedAt: t0).first)
    }

    @Test func aBlueskyPostIsKeyedByItsURIOnlyUnderItsAuthorsDID() throws {
        let uri = "at://did:plc:sam/app.bsky.feed.post/3lsam9"
        #expect(try blueskyItem(uri: uri, author: "did:plc:sam").mergeKey == uri)
        #expect(try blueskyItem(uri: uri, author: "did:plc:sam", repostedBy: "did:plc:ana").mergeKey == uri)
        // Another account's record, a longer DID, and no record at all.
        #expect(try blueskyItem(uri: uri, author: "did:plc:other").mergeKey == "\(sourceID)#\(uri)")
        #expect(try blueskyItem(uri: uri, author: "did:plc:sa").mergeKey == "\(sourceID)#\(uri)")
        #expect(try blueskyItem(uri: "at://did:plc:sam", author: "did:plc:sam").mergeKey == "\(sourceID)#at://did:plc:sam")
        #expect(try blueskyItem(uri: "https://example.com/2026/10/real-story", author: "did:plc:sam").mergeKey
            == "\(sourceID)#https://example.com/2026/10/real-story")
        // A repost of such a post is keyed by the repost.
        #expect(try blueskyItem(uri: uri, author: "did:plc:other", repostedBy: "did:plc:ana").mergeKey
            == "\(sourceID)#at://did:plc:ana/app.bsky.feed.repost/3lrep9")
        // The post's own address is still what its actions use.
        #expect(try blueskyItem(uri: uri, author: "did:plc:other").remoteID == uri)
    }

    private func mastodonItem(uri: String) throws -> Item {
        let json = """
            [{"id": "5500", "created_at": "2026-10-24T09:00:00.000Z", "spoiler_text": "", "uri": "\(uri)", "url": null, "content": "<p>Hello</p>",
              "account": {"id": "1", "username": "cy", "acct": "cy@example.org", "display_name": "Cy"},
              "mentions": [], "media_attachments": [], "card": null, "filtered": [], "reblog": null}]
            """
        let statuses = try Mastodon.decoder().decode([Mastodon.Status].self, from: Data(json.utf8))
        return try #require(MastodonMapper.items(from: statuses, source: home.id, instanceHost: "example.social", fetchedAt: t0).first)
    }

    @Test func aMastodonPostHasABlueskyKeyOnlyThroughTheBridge() throws {
        let record = "at://did:plc:cy/app.bsky.feed.post/3lcy1"
        #expect(try mastodonItem(uri: "https://bsky.brid.gy/convert/ap/\(record)").mergeKey == record)
        #expect(try mastodonItem(uri: "https://example.org/users/cy/statuses/1").mergeKey == "https://example.org/users/cy/statuses/1")
        // Sent as the status's own URI, it is not the bridge's word.
        #expect(try mastodonItem(uri: record).mergeKey == "\(home.id)#5500")
    }
}
