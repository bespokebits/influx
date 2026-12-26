import Testing
import InfluxKit
@testable import Influx

@MainActor
@Suite struct SettingsSearchTests {
    @Test func searchByTitleOrAddressKeepsSourceIdentity() {
        let feeds = (1...86).map { index in
            Source(id: "feed-\(index)", kind: .rss, title: "Journal \(index)",
                   url: "https://example.com/section-\(index)/feed", colorIndex: 0)
        }
        #expect(SettingsScreen.matching(feeds, query: "  ") == feeds)
        #expect(SettingsScreen.matching(feeds, query: "  JOURNAL 86 ") == [feeds[85]])
        #expect(SettingsScreen.matching(feeds, query: "section-44/") == [feeds[43]])
        #expect(SettingsScreen.matching(feeds, query: "unknown").isEmpty)
    }
}
