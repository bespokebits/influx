#if os(macOS)
import Foundation
import Testing
@testable import Influx

/// Only the Mac app downloaded outside the App Store updates itself (ADR 0062).
@Suite struct UpdatesOffered {
    @Test func aBuildThatNamesNoFeedOffersNoUpdates() {
        #expect(!Updates.areOffered(feed: nil))
        #expect(!Updates.areOffered(feed: ""))
        #expect(!Updates.areOffered(feed: "  "))
        #expect(!Updates.areOffered(feed: 1))
        #expect(Updates.areOffered(feed: "https://example.com/appcast.xml"))
    }

    /// The project that makes the App Store's and TestFlight's builds has no
    /// feed and no trace of Sparkle.
    @Test func thisProjectsAppHasNoUpdater() throws {
        #expect(!Updates.areOffered)
        #expect(Bundle.main.object(forInfoDictionaryKey: Updates.feedInfoKey) == nil)
        let frameworks = try #require(Bundle.main.privateFrameworksURL)
        for name in ["Sparkle", "InfluxUpdates"] {
            #expect(!FileManager.default.fileExists(atPath: frameworks.appending(path: "\(name).framework").path))
        }
    }
}
#endif
