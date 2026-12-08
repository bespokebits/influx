import Foundation
import Testing
@testable import InfluxKit

/// A long-form article's body on a rich thread's focus (`longform`,
/// contract version 11): read from the contract's thread, held to the
/// contract leniently, and mapped to the Reader's blocks (ADR 0031).
@Suite struct SammyRichLongformTests {
    private static let ref = "contract-thread-1"
    private static let focusID = "urn:uuid:2eb84ebf-0321-84ee-8fba-57d7f6d121a8"
    private typealias Paragraph = ReaderArticle.Paragraph

    /// The contract's thread body, with `change` made to it.
    private static func body(_ change: (inout [String: Any]) throws -> Void = { _ in }) throws -> Data {
        let exchange = try RichFixtures.object("rich-feed-thread.json")
        let response = try #require(exchange["response"] as? [String: Any])
        var body = try #require(response["body"] as? [String: Any])
        try change(&body)
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// The thread with its focus's `longform` changed by `change`.
    private static func thread(longform change: (inout [String: Any]) throws -> Void) throws -> RichThread {
        let data = try body { body in
            var focus = try #require(body["focus"] as? [String: Any])
            var longform = try #require(focus["longform"] as? [String: Any])
            try change(&longform)
            focus["longform"] = longform
            body["focus"] = focus
        }
        return try RichThread.decode(data, ref: ref, focusID: focusID)
    }

    /// A thread whose focus's long-form body is exactly `blocks`.
    private static func thread(blocks: [[String: Any]]) throws -> RichThread {
        try thread(longform: { $0["blocks"] = blocks })
    }

    private static let source = RichFixtures.source(.post)

    // MARK: The contract's thread

    @Test func theContractThreadsFocusCarriesItsBody() throws {
        let thread = try RichThread.decode(try Self.body(), ref: Self.ref, focusID: Self.focusID)
        let longform = try #require(thread.longform)
        #expect(longform.title == "A long read about coast paths")
        #expect(longform.blocks.map(\.kind) == [.paragraph, .heading, .paragraph, .quote, .item, .item, .numbered, .numbered, .code])
        #expect(longform.blocks[0].links == [Item.Link(start: 26, length: 4, url: "https://example.com/maps")])
        #expect(longform.blocks[2].text == "The first stage climbs from the harbour to the headland.\nIt is short, but steep in places.")
        // The post itself is unchanged by it.
        #expect(thread.focus.text == "First: the headland path, about an hour before sunset.")
        #expect(thread.focus.replyToHandle == "@another_author")
    }

    @Test func theThreadsArticleIsTheBodyInTheReadersBlocks() throws {
        let thread = try RichThread.decode(try Self.body(), ref: Self.ref, focusID: Self.focusID)
        let posts = thread.postThread(feedID: RichFixtures.richFeedID, source: Self.source, fetchedAt: RichFixtures.now)
        let article = try #require(posts.article)
        #expect(article.paragraphs == [
            Paragraph(text: "A long read about coast paths", links: [], kind: .heading),
            Paragraph(text: "Before the walk, read the maps for every stage of the route.",
                      links: [Item.Link(start: 26, length: 4, url: "https://example.com/maps")]),
            Paragraph(text: "Day one", links: [], kind: .heading),
            Paragraph(text: "The first stage climbs from the harbour to the headland.\nIt is short, but steep in places.", links: []),
            Paragraph(text: "The best light on this coast comes in the last hour of the day.", links: [], kind: .quote),
            Paragraph(text: "Water for the whole stage", links: [], kind: .item),
            Paragraph(text: "A warm layer for the top", links: [], kind: .item),
            Paragraph(text: "Leave the harbour by the north steps.", links: [], kind: .item, number: 1),
            Paragraph(text: "Follow the wall to the headland gate.", links: [], kind: .item, number: 2),
            Paragraph(text: "start: harbour\nend: headland\ntime: 1h", links: []),
        ])
        #expect(article.byline == "Example Author")
        #expect(article.published == FeedDate.iso8601("2026-11-03T08:00:00Z"))
        #expect(article.format == ReaderArticle.currentFormat)
        // Under a headline that is its title, the title isn't repeated.
        #expect(article.blocks(under: "A long read about coast paths").first?.text == "Before the walk, read the maps for every stage of the route.")
        // The thread's posts are as before.
        #expect(posts.ancestors.count == 2 && posts.replies.count == 2)
    }

    @Test func aThreadWithoutABodyHasNoArticle() throws {
        let data = try Self.body { body in
            var focus = try #require(body["focus"] as? [String: Any])
            focus["longform"] = nil
            focus["capabilities"] = ["text", "thread", "reply"]
            body["focus"] = focus
        }
        let thread = try RichThread.decode(data, ref: Self.ref, focusID: Self.focusID)
        #expect(thread.longform == nil)
        #expect(thread.postThread(feedID: RichFixtures.richFeedID, source: Self.source, fetchedAt: RichFixtures.now).article == nil)
    }

    @Test func anotherServicesThreadHasNoArticle() {
        let post = Item(sourceID: "s", remoteID: "r", kind: .post, mergeKey: "s/r", authorName: "A", authorHandle: "",
                        body: "b", publishedAt: RichFixtures.now, fetchedAt: RichFixtures.now)
        #expect(PostThread(ancestors: [], post: post, replies: []).article == nil)
    }

    // MARK: Held to the contract, leniently

    @Test(arguments: [
        "a link past its text", "a link overlapping the one before", "a link out of order", "a negative start", "a zero length",
        "an http link", "an over-long link", "a link of another shape",
    ])
    func aBrokenLinkIsLeftOutAndItsBlockStays(_ fault: String) throws {
        let text = "Read the maps and the tides."
        var links: [[String: Any]] = [["start": 9, "length": 4, "url": "https://example.com/maps"]]
        switch fault {
        case "a link past its text": links.append(["start": 22, "length": 7, "url": "https://example.com/tides"])
        case "a link overlapping the one before": links.append(["start": 11, "length": 4, "url": "https://example.com/tides"])
        case "a link out of order": links.append(["start": 0, "length": 4, "url": "https://example.com/read"])
        case "a negative start": links.append(["start": -1, "length": 2, "url": "https://example.com/tides"])
        case "a zero length": links.append(["start": 22, "length": 0, "url": "https://example.com/tides"])
        case "an http link": links.append(["start": 22, "length": 5, "url": "http://example.com/tides"])
        case "an over-long link": links.append(["start": 22, "length": 5, "url": "https://example.com/" + String(repeating: "a", count: 2030)])
        case "a link of another shape": links.append(["start": "22", "length": 5, "url": "https://example.com/tides"])
        default: Issue.record("unknown fault \(fault)")
        }
        let thread = try Self.thread(blocks: [["kind": "paragraph", "text": text, "links": links]])
        let block = try #require(thread.longform?.blocks.first)
        #expect(block.text == text)
        #expect(block.links == [Item.Link(start: 9, length: 4, url: "https://example.com/maps")], "\(fault)")
    }

    @Test func aLinkThatEndsTheTextIsKept() throws {
        // UTF-16: the emoji is two units.
        let text = "Maps 🗺 here"
        let thread = try Self.thread(blocks: [["kind": "paragraph", "text": text, "links": [["start": 8, "length": 4, "url": "https://example.com/maps"]]]])
        #expect(thread.longform?.blocks.first?.links == [Item.Link(start: 8, length: 4, url: "https://example.com/maps")])
    }

    @Test(arguments: [
        "an unknown kind", "empty text", "blank text", "a line break in a heading", "a line break in an item", "text too long",
        "no kind", "text of another type",
    ])
    func aBrokenBlockIsLeftOutAndTheRestStay(_ fault: String) throws {
        var broken: [String: Any] = ["kind": "paragraph", "text": "Broken"]
        switch fault {
        case "an unknown kind": broken["kind"] = "table"
        case "empty text": broken["text"] = ""
        case "blank text": broken["text"] = "  \n "
        case "a line break in a heading": broken = ["kind": "heading", "text": "Day\none"]
        case "a line break in an item": broken = ["kind": "item", "text": "Water\nfor the stage"]
        case "text too long": broken["text"] = String(repeating: "a", count: RichFeedPage.maxLongformTextLength + 1)
        case "no kind": broken["kind"] = nil
        case "text of another type": broken["text"] = 7
        default: Issue.record("unknown fault \(fault)")
        }
        let thread = try Self.thread(blocks: [["kind": "heading", "text": "Day one"], broken, ["kind": "code", "text": "a\nb"]])
        #expect(thread.longform?.blocks.map(\.text) == ["Day one", "a\nb"], "\(fault)")
        #expect(thread.focus.id == Self.focusID)
    }

    @Test(arguments: [
        "no blocks", "only broken blocks", "a blank title", "an over-long title", "no title", "blocks of another shape", "a null",
        "a string",
    ])
    func aBodyWithNothingToShowIsNoArticleAndThePostStays(_ fault: String) throws {
        let data = try Self.body { body in
            var focus = try #require(body["focus"] as? [String: Any])
            var longform = try #require(focus["longform"] as? [String: Any])
            switch fault {
            case "no blocks": longform["blocks"] = []
            case "only broken blocks": longform["blocks"] = [["kind": "table", "text": "x"], ["kind": "paragraph", "text": ""]]
            case "a blank title": longform["title"] = "  "
            case "an over-long title": longform["title"] = String(repeating: "a", count: RichFeedPage.maxLongformTitleLength + 1)
            case "no title": longform["title"] = nil
            case "blocks of another shape": longform["blocks"] = ["kind": "paragraph", "text": "x"]
            default: break
            }
            focus["longform"] = switch fault {
            case "a null": NSNull()
            case "a string": "A long read"
            default: longform
            }
            body["focus"] = focus
        }
        let thread = try RichThread.decode(data, ref: Self.ref, focusID: Self.focusID)
        #expect(thread.longform == nil, "\(fault)")
        #expect(thread.focus.text == "First: the headland path, about an hour before sunset.")
        #expect(thread.postThread(feedID: RichFixtures.richFeedID, source: Self.source, fetchedAt: RichFixtures.now).article == nil)
    }

    @Test func blocksPastTheContractsCountAreCut() throws {
        let blocks = (0...RichFeedPage.maxLongformBlocks).map { ["kind": "paragraph", "text": "Block \($0)"] as [String: Any] }
        let thread = try Self.thread(blocks: blocks)
        #expect(thread.longform?.blocks.count == RichFeedPage.maxLongformBlocks)
        #expect(thread.longform?.blocks.last?.text == "Block \(RichFeedPage.maxLongformBlocks - 1)")
    }

    @Test func aContextPostsBodyIsNeverTheArticle() throws {
        let data = try Self.body { body in
            var focus = try #require(body["focus"] as? [String: Any])
            var ancestors = try #require(body["ancestors"] as? [[String: Any]])
            ancestors[0]["longform"] = focus["longform"]
            focus["longform"] = nil
            body["focus"] = focus
            body["ancestors"] = ancestors
        }
        let thread = try RichThread.decode(data, ref: Self.ref, focusID: Self.focusID)
        #expect(thread.ancestors.count == 2)
        #expect(thread.longform == nil)
    }

    @Test func aPageItemNeverYieldsAnArticle() throws {
        let exchange = try RichFixtures.object("rich-feed-thread.json")
        let longform = try #require(((exchange["response"] as? [String: Any])?["body"] as? [String: Any])?["focus"] as? [String: Any])["longform"]
        let page = try RichFixtures.page("rich-feed-page-attribution.json") { page in
            var items = try #require(page["items"] as? [[String: Any]])
            items[0]["longform"] = longform
            items[1]["longform"] = "broken"
            page["items"] = items
        }
        let decoded = try RichFeedPage.decode(page, feedID: RichFixtures.richFeedID, feedURL: URL(string: RichFixtures.richFeedURL)!)
        // The posts stay, and a stored item has nowhere to keep a body.
        #expect(decoded.posts.count == 5)
        let items = RichFeedMapper.items(from: decoded, source: Self.source, fetchedAt: RichFixtures.now)
        #expect(items.count == 5)
        #expect(items[0].body.hasPrefix(decoded.posts[0].text))
    }

    // MARK: Mapping

    @Test func aNumberedRunIsNumberedFromOneAndRestartsAfterAnyOtherBlock() {
        let blocks: [RichFeedPage.Longform.Block] = [
            .init(kind: .numbered, text: "a", links: []), .init(kind: .numbered, text: "b", links: []),
            .init(kind: .item, text: "c", links: []), .init(kind: .numbered, text: "d", links: []),
            .init(kind: .paragraph, text: "e", links: []), .init(kind: .numbered, text: "f", links: []),
            .init(kind: .numbered, text: "g", links: []), .init(kind: .numbered, text: "h", links: []),
        ]
        let article = ReaderArticle.longform(.init(title: "T", blocks: blocks), byline: nil, published: nil)
        #expect(article.paragraphs.dropFirst().map(\.number) == [1, 2, nil, 1, nil, 1, 2, 3])
        #expect(article.paragraphs.dropFirst().map(\.kind) == [.item, .item, .item, .item, nil, .item, .item, .item])
    }

    @Test func eachKindTakesTheReadersKind() {
        let kinds: [RichFeedPage.Longform.Block.Kind] = [.paragraph, .heading, .subheading, .quote, .item, .numbered, .code]
        let article = ReaderArticle.longform(
            .init(title: "Title", blocks: kinds.map { .init(kind: $0, text: $0.rawValue, links: []) }), byline: "By", published: nil
        )
        #expect(article.paragraphs.map(\.kind) == [.heading, nil, .heading, .subheading, .quote, .item, .item, nil])
        #expect(article.paragraphs.map(\.text) == ["Title"] + kinds.map(\.rawValue))
        #expect(article.byline == "By" && article.published == nil)
        #expect(article.minutes == 1)
    }

    @Test func aTitleUnlikeTheHeadlineStaysAsTheFirstHeading() {
        let article = ReaderArticle.longform(
            .init(title: "A long read about coast paths", blocks: [.init(kind: .paragraph, text: "Body", links: [])]), byline: nil, published: nil
        )
        #expect(article.blocks(under: "Article by Example Author on example.com").map(\.text) == ["A long read about coast paths", "Body"])
    }
}
