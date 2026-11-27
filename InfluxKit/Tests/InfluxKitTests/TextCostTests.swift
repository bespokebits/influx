import Foundation
import Testing
@testable import InfluxKit

/// Text from a feed, a page or a server is read in time that grows with
/// its length, whatever it holds. Each test gives four times the text and
/// expects well under the sixteen times that starting over at every "<",
/// link or span would take; reading it once takes about four.
@Suite(.serialized) struct TextCost {
    /// `work` on `text(count)` against `text(count * 4)`. Each count is
    /// sized so the smaller text takes a millisecond or more to read.
    private func ratio(_ count: Int, _ text: (Int) -> String, _ work: (String) -> Void) -> Double {
        Scaling.ratio(text(count), text(count * 4), work)
    }

    private func repeated(_ piece: String) -> (Int) -> String {
        { String(repeating: piece, count: $0) }
    }

    /// Tags and comments that never close, then ones that do.
    @Test(arguments: ["<a", "<!--a>", "<script><a", "<!--a-->", "<p>a &amp; b</p>"])
    func plainTextReadsItsTextOnce(piece: String) {
        let grew = ratio(4_000, repeated(piece)) { _ = HTMLText.plainText($0, limit: 400) }
        #expect(grew < 8, "4 times the text took \(grew) times as long")
    }

    /// The check for markup escaped twice looks for a tag and for an
    /// escaped closing tag; neither is here, only what begins like one.
    @Test(arguments: ["&lt;/ <a", "&lt;/1 "])
    func theDoubleEscapeCheckReadsItsTextOnce(piece: String) {
        let grew = ratio(10_000, repeated(piece)) { _ = HTMLText.unescapingDoubleEscapedMarkup($0) }
        #expect(grew < 8, "4 times the text took \(grew) times as long")
    }

    /// A status of "<" with no ">", of links, and of line breaks before
    /// paragraphs.
    @Test(arguments: ["<a", "<a href=\"https://example.com/é\">é</a> ", "<br><p>"])
    func aStatusIsReadOnce(piece: String) {
        let grew = ratio(2_000, repeated(piece)) { _ = MastodonHTML.textAndLinks($0) }
        #expect(grew < 8, "4 times the text took \(grew) times as long")
    }

    @Test func spansLeftOpenCostNothingPerCharacter() {
        let grew = ratio(4_000, { String(repeating: "<span>", count: $0) + String(repeating: "a", count: $0) }) { _ = MastodonHTML.text($0) }
        #expect(grew < 8, "4 times the text took \(grew) times as long")
    }

    @Test func aStatusesLinksAreListedOnce() {
        let status: (Int) -> String = { count in (0..<count).map { "<a href=\"https://example.com/\($0)\">x</a> " }.joined() }
        let grew = ratio(2_000, status) { _ = MastodonHTML.links($0) }
        #expect(grew < 8, "4 times the text took \(grew) times as long")
    }

    /// Links whose text is most of the post, so each one after the first
    /// finds its text where another link already is.
    @Test func aRichPostsLinksAreFoundWithoutStartingOver() {
        func post(_ count: Int) -> (String, [RichFeedPage.Link]) {
            let text = String(repeating: "a", count: count * 2)
            let links = (0..<8).map { RichFeedPage.Link(url: "https://example.com/\($0)", text: String(repeating: "a", count: count / 2)) }
            return (text, links)
        }
        let grew = Scaling.ratio(post(10_000), post(40_000)) { _ = RichFeedMapper.textAndLinks($0.0, $0.1) }
        #expect(grew < 8, "4 times the text took \(grew) times as long")
    }

    /// A page's head is parsed on the resolver's actor, outside the lookup
    /// deadline, so it must cost no more than its length.
    @Test func aPagesHeadIsReadOnce() throws {
        let page: (Int) -> String = { #"<head><meta property="og:title" content="Title"><meta name="description" content=""# + String(repeating: "<a", count: $0) + #""></head>"# }
        let url = try #require(URL(string: "https://example.com/"))
        let grew = ratio(10_000, page) { _ = OpenGraph.parse($0, at: url) }
        #expect(grew < 8, "4 times the text took \(grew) times as long")
    }

    @Test func aPagesFeedLinksAreListedOnce() throws {
        let page: (Int) -> String = { count in
            "<head>" + (0..<count).map { #"<link rel="alternate" type="application/rss+xml" href="/feed/\#($0)">"# }.joined() + "</head>"
        }
        let url = try #require(URL(string: "https://example.com/"))
        let grew = ratio(1_000, page) { _ = FeedDiscovery.feeds(inPage: $0, at: url) }
        #expect(grew < 8, "4 times the text took \(grew) times as long")
    }
}

/// The linear readers give the text the earlier ones gave.
@Suite struct TextCostKeepsResults {
    @Test func unclosedTagsAndCommentsStayAsText() {
        #expect(HTMLText.plainText("a <b and <!-- c") == "a <b and <!-- c")
        #expect(HTMLText.plainText("a <!-- b > c") == "a c")
        #expect(HTMLText.plainText("a <!-- b > c --> d <!-- e > f") == "a d f")
        #expect(HTMLText.plainText("a<!---->b<!--->c") == "a b c")
        #expect(HTMLText.plainText("<p>one</p><script>var a = '<b>';</script>two") == "one two")
    }

    @Test func aStatusKeepsItsLinksWhereTheyWere() {
        let html = #"<p>née <a href="https://example.com/a">ça</a> <span class="invisible">https://</span><span class="ellipsis">example.com/b</span><br><br></p><p><a href="https://example.com/b">😀b</a> <"#
        let (text, links) = MastodonHTML.textAndLinks(html)
        #expect(text == "née ça example.com/b…\n\n😀b <")
        #expect(links == [Item.Link(start: 4, length: 2, url: "https://example.com/a"), Item.Link(start: 23, length: 3, url: "https://example.com/b")])
        #expect(MastodonHTML.links(html + #"<A HREF="https://example.com/a">again</A>"#) == ["https://example.com/a", "https://example.com/b"])
    }

    @Test func aRichLinkTakesTheFirstPlaceNoOtherLinkHas() {
        let links = [
            RichFeedPage.Link(url: "https://example.com/1", text: "aba"),
            RichFeedPage.Link(url: "https://example.com/2", text: "aba"),
            RichFeedPage.Link(url: "https://example.com/3", text: "ab"),
            RichFeedPage.Link(url: "https://example.com/4", text: "😀"),
        ]
        let (body, placed) = RichFeedMapper.textAndLinks("ababababa 😀", links)
        // The third finds "ab" only inside the first two, so it goes below.
        #expect(body == "ababababa 😀\n\nhttps://example.com/3")
        #expect(placed == [
            Item.Link(start: 0, length: 3, url: "https://example.com/1"),
            Item.Link(start: 4, length: 3, url: "https://example.com/2"),
            Item.Link(start: 10, length: 2, url: "https://example.com/4"),
            Item.Link(start: 14, length: 21, url: "https://example.com/3"),
        ])
        let (extended, more) = RichFeedMapper.textAndLinks("é", [RichFeedPage.Link(url: "https://example.com/1", text: nil), RichFeedPage.Link(url: "https://example.com/é", text: "")])
        #expect(extended == "é\n\nhttps://example.com/1\nhttps://example.com/é")
        #expect(more == [Item.Link(start: 3, length: 21, url: "https://example.com/1"), Item.Link(start: 25, length: 21, url: "https://example.com/é")])
    }
}
