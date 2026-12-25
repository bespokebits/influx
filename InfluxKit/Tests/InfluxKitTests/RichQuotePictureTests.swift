import Foundation
import Testing
@testable import InfluxKit

@Suite struct RichQuotePictures {
    private func media(_ id: String, _ kind: Item.Media.Kind, preview: Bool = false) -> RichFeedPage.Media {
        RichFeedPage.Media(id: id, kind: kind, width: 1200, height: 800, alt: nil, durationMs: nil, preview: preview)
    }

    private func picture(of media: [RichFeedPage.Media]) -> String? {
        let author = RichFeedPage.Person(name: "Author", url: "https://example.com/author")
        let quoted = RichFeedPage.QuotedPost(url: "https://example.com/posts/1", canonicalID: nil, author: author, text: "Text",
                                             media: media, publishedAt: Date(timeIntervalSince1970: 1_793_000_000))
        return RichFeedMapper.quote(.post(quoted), feedID: "feed", accountID: "account", authority: nil, thread: nil)?.image?.url
    }

    /// A video without a still doesn't hide the picture after it.
    @Test func aQuoteShowsTheFirstAttachmentThatHasAStill() {
        #expect(picture(of: [media("clip", .video), media("photo", .image)]) == "sammy-media:account/feed/photo")
        #expect(picture(of: [media("clip", .video), media("film", .video, preview: true), media("photo", .image)])?.contains("film") == true)
        #expect(picture(of: [media("clip", .video)]) == nil)
        #expect(picture(of: []) == nil)
    }
}
