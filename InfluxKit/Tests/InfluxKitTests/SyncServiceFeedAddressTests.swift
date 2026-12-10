import Foundation
import Testing
@testable import InfluxKit

/// The feed addresses Influx Sync takes, as the app and the server both
/// judge them.
@Suite struct SyncServiceFeedAddressTests {
    @Test(arguments: [
        ("https://example.com/feed.xml", "https://example.com/feed.xml"),
        ("http://example.com/feed.xml", "https://example.com/feed.xml"),
        ("HTTPS://Example.COM/Feed.xml", "https://example.com/Feed.xml"),
        ("https://example.com:443/feed.xml", "https://example.com/feed.xml"),
        ("http://example.com:80/feed.xml", "https://example.com/feed.xml"),
        ("https://example.com.", "https://example.com/"),
        ("https://example.com/feed.xml#top", "https://example.com/feed.xml"),
        ("  https://example.com/feed.xml\n", "https://example.com/feed.xml"),
        ("https://example.com/feed?format=rss", "https://example.com/feed?format=rss"),
    ])
    func accepted(address: String, kept: String) throws {
        #expect(try SyncServiceFeedAddress.normalized(address) == kept)
    }

    @Test(arguments: [
        "", "   ", "example.com/feed.xml", "feed://example.com/feed.xml", "ftp://example.com/feed.xml",
        "file:///etc/passwd", "https://", "https:///feed.xml", "not a url",
    ])
    func malformed(address: String) {
        #expect(throws: SyncServiceFeedAddress.Refusal.malformed) { try SyncServiceFeedAddress.normalized(address) }
    }

    /// Well-formed, but the server never fetches there: the device keeps
    /// fetching them itself.
    @Test(arguments: [
        "https://user:secret@example.com/feed.xml",
        "https://user@example.com/feed.xml",
        "https://example.com:8443/feed.xml",
        "http://example.com:443/feed.xml",
        "https://example.com:80/feed.xml",
        "https://localhost/feed.xml",
        "https://nas.local/feed.xml",
        "https://router.home.arpa/feed.xml",
        "https://intranet/feed.xml",
        "https://127.0.0.1/feed.xml",
        "https://169.254.169.254/latest/meta-data/",
        "https://10.0.0.1/feed.xml",
        "https://8.8.8.8/feed.xml",
        "https://2130706433/feed.xml",
        "https://0x7f.1/feed.xml",
        "https://017700000001/feed.xml",
        "https://127.1/feed.xml",
        "https://[::1]/feed.xml",
        "https://[fd00:ec2::254]/feed.xml",
        "https://[::ffff:169.254.169.254]/feed.xml",
        // Names that work only on the reader's Tailscale network.
        "https://feeds.example.ts.net/feed.xml",
        "https://FEEDS.EXAMPLE.TS.NET./feed.xml",
        "http://feeds.example.ts.net:80/feed.xml",
        "https://ts.net/feed.xml",
        "https://nas.example.beta.tailscale.net/feed.xml",
    ])
    func notServed(address: String) {
        #expect(throws: SyncServiceFeedAddress.Refusal.notServed) { try SyncServiceFeedAddress.normalized(address) }
    }

    /// Only names under a Tailscale domain stay on the device: a name that
    /// merely ends with the same letters is public.
    @Test(arguments: [
        ("https://blog.notts.net/feed.xml", "https://blog.notts.net/feed.xml"),
        ("https://ts.net.example.com/feed.xml", "https://ts.net.example.com/feed.xml"),
        ("https://tailscale.net/feed.xml", "https://tailscale.net/feed.xml"),
    ])
    func lookalikesAreServed(address: String, kept: String) throws {
        #expect(try SyncServiceFeedAddress.normalized(address) == kept)
    }

    /// The device's own fetches still treat a Tailscale name as public:
    /// the rule is only about what goes to the server.
    @Test func aTailscaleNameIsStillPublicForTheDevice() {
        #expect(PublicAddress.isPublicName("feeds.example.ts.net"))
    }

    @Test func theLengthLimitCountsBytes() throws {
        let base = "https://example.com/"
        let longest = base + String(repeating: "a", count: SyncServiceFeedAddress.maximumLength - base.utf8.count)
        #expect(try SyncServiceFeedAddress.normalized(longest) == longest)
        #expect(throws: SyncServiceFeedAddress.Refusal.tooLong) { try SyncServiceFeedAddress.normalized(longest + "a") }
        // Two bytes a character: half as many characters reach the limit.
        let wide = base + String(repeating: "é", count: SyncServiceFeedAddress.maximumLength / 2)
        #expect(throws: SyncServiceFeedAddress.Refusal.tooLong) { try SyncServiceFeedAddress.normalized(wide) }
    }
}
