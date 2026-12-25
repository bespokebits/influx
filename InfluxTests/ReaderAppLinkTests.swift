import Testing
@testable import Influx

/// Which app, besides the web, the Reader offers for a post.
@Suite struct ReaderAppLinks {
    /// A Sammy feed post's own app is whichever app claims its link: only
    /// on iPhone, where the system hands a link to the app that claims it.
    @Test func appForEachPostSource() {
        #expect(ReaderAppLink.forPost(sourceID: "bluesky:did:plc:abc:home") == .bluesky)
        #expect(ReaderAppLink.forPost(sourceID: "mastodon:example.social:home") == .none)
        #expect(ReaderAppLink.forPost(sourceID: "rss:https://example.com/feed") == .none)
        #if os(iOS)
        #expect(ReaderAppLink.forPost(sourceID: "sammy:account-1:feed:posts") == .claimingApp)
        #else
        #expect(ReaderAppLink.forPost(sourceID: "sammy:account-1:feed:posts") == .none)
        #endif
    }
}

#if os(macOS)
import AppKit

/// Open in Web on the Mac opens the default browser, not always Safari.
@Suite struct ReaderWebBrowser {
    /// The app found is the one the system opens web pages with.
    @Test func defaultAppIsTheSystemsWebBrowser() throws {
        // A site-specific address could select an app that claims that site.
        #expect(WebBrowser.probe.scheme == "https")
        #expect(WebBrowser.probe.host == nil)
        let found = try #require(WebBrowser.defaultApp())
        let system = try #require(NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!))
        #expect(found.standardizedFileURL == system.standardizedFileURL)
    }
}
#endif
