import Testing
@testable import Influx

/// Which app, besides the web, the Reader offers for a post.
@Suite struct ReaderAppLinks {
    @Test func blueskyPostsOpenInBluesky() {
        #expect(ReaderAppLink.forPost(sourceID: "bluesky:did:plc:abc:home") == .bluesky)
    }

    /// A Sammy feed post's own app is whichever app claims its link: only
    /// on iPhone, where the system hands a link to the app that claims it.
    @Test func sammyFeedPostsOpenInTheAppThatClaimsTheirLink() {
        #if os(iOS)
        #expect(ReaderAppLink.forPost(sourceID: "sammy:account-1:feed:posts") == .claimingApp)
        #else
        #expect(ReaderAppLink.forPost(sourceID: "sammy:account-1:feed:posts") == .none)
        #endif
    }

    @Test func otherPostsOfferOnlyTheWeb() {
        #expect(ReaderAppLink.forPost(sourceID: "mastodon:example.social:home") == .none)
        #expect(ReaderAppLink.forPost(sourceID: "rss:https://example.com/feed") == .none)
    }
}
