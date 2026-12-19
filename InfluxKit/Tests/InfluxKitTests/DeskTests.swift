import Foundation
import Testing
@testable import InfluxKit

/// The Desk's widths (ADR 0059), at the sizes the design was drawn for.
@Suite struct DeskWidths {
    @Test func phonesAndSlideOverKeepThePhoneLayout() {
        for width in [320.0, 375, 393, 402, 440, 499] {
            #expect(DeskLayout.arrangement(width: width) == .phone, "\(width)")
        }
    }

    @Test func halfAScreenFoldsThePane() {
        // Half of a 13-inch iPad in landscape, an iPad mini in portrait,
        // and a narrow Mac window.
        for width in [500.0, 683, 744, 817] {
            #expect(DeskLayout.arrangement(width: width) == .folded, "\(width)")
        }
    }

    @Test func portraitAndLandscapeShowThePane() {
        // An 11-inch iPad in portrait, a 13-inch in portrait, an 11-inch in
        // landscape, and what's left beside a sidebar on a 13-inch.
        for width in [818.0, 834, 1032, 1194, 1376 - DeskLayout.sidebarWidth] {
            #expect(DeskLayout.arrangement(width: width) == .desk, "\(width)")
        }
        #expect(DeskLayout.narrowestOpenPane == 818)
    }

    @Test func theSidebarSitsBesideOnlyInAWideWindow() {
        #expect(DeskLayout.sidebarFitsBeside(windowWidth: 1376))
        #expect(DeskLayout.sidebarFitsBeside(windowWidth: 1440))
        #expect(!DeskLayout.sidebarFitsBeside(windowWidth: 1194))
        #expect(!DeskLayout.sidebarFitsBeside(windowWidth: 1032))
        // Beside the sidebar, the rest is always wide enough for the pane.
        #expect(DeskLayout.arrangement(width: DeskLayout.sidebarBesideFrom - DeskLayout.sidebarWidth) == .desk)
    }

    @Test func thePaneTakesWhatTheTimelineLeaves() {
        #expect(DeskLayout.paneWidth(in: 834) == 376)
        #expect(DeskLayout.paneWidth(in: 1194) == 736)
        #expect(DeskLayout.paneWidth(in: 700) == DeskLayout.narrowestPane)
        #expect(DeskLayout.slideOverWidth(in: 683) == 619)
        #expect(DeskLayout.slideOverWidth(in: 817) == 640)
        #expect(DeskLayout.slideOverWidth(in: 500) == 436)
    }
}

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
private let rss = Source(id: "rss:https://example.com/feed", kind: .rss, title: "Example", url: "https://example.com/feed", colorIndex: 3)
private let otherRSS = Source(id: "rss:https://example.org/feed", kind: .rss, title: "Other", url: "https://example.org/feed", colorIndex: 5)
private let mastodon = Source(id: "mastodon:@me@example.social:home", kind: .mastodonHome, accountID: "@me@example.social", title: "Mastodon", colorIndex: 1)

private func item(_ remoteID: String, in source: Source, article: Bool = false, at offset: TimeInterval) -> Item {
    Item(
        sourceID: source.id, remoteID: remoteID, kind: article ? .article : .post, mergeKey: "item:\(remoteID)",
        authorName: "Ana Ruiz", authorHandle: "@ana", title: article ? "Article \(remoteID)" : nil, body: "Body \(remoteID)",
        publishedAt: t0.addingTimeInterval(offset), fetchedAt: t0.addingTimeInterval(offset)
    )
}

private func store() async throws -> InfluxStore {
    let store = try InfluxStore.inMemory()
    try await store.save(sources: [rss, otherRSS, mastodon])
    try await store.insert([
        item("a", in: mastodon, at: 10), item("b", in: rss, article: true, at: 20),
        item("c", in: mastodon, at: 30), item("d", in: otherRSS, article: true, at: 40),
        item("e", in: mastodon, at: 50),
    ])
    return store
}

/// The sidebar's counts and the pane's list of what is ahead.
@Suite struct DeskCounts {
    @Test func nothingIsAheadBeforeTheReaderHasAPlace() async throws {
        let store = try await store()
        let tally = try await store.deskTally(showing: SavedView.allID)
        #expect(tally.views[SavedView.allID] == 0)
        #expect(tally.ahead == .none)
        // Every service with a source is listed, even with nothing ahead.
        #expect(tally.listedServices == [.mastodon, .rss])
        #expect(tally.services[.rss] == 0)
    }

    @Test func countsTheRowsAfterTheAllViewsPlace() async throws {
        let store = try await store()
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        let tally = try await store.deskTally(showing: SavedView.allID)
        #expect(tally.views[SavedView.allID] == 4)
        #expect(tally.services == [.mastodon: 2, .rss: 2])
        #expect(tally.serviceColors[.rss] == 3, "the first RSS source's colour, by ID")
        #expect(tally.ahead.total == 4)
        #expect(tally.ahead.posts == 2)
        #expect(tally.ahead.articleCount == 2)
        #expect(tally.ahead.articles.map(\.mergeKey) == ["item:b", "item:d"])
        #expect(tally.ahead.stoppedAt == t0.addingTimeInterval(10))
    }

    /// Next goes on to the last article ahead, however many there are.
    @Test func everyArticleAheadIsListed() async throws {
        let store = try await store()
        try await store.insert((0..<150).map { item("x\($0)", in: rss, article: true, at: 100 + TimeInterval($0)) })
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(50), "item:e"))
        let ahead = try await store.deskTally(showing: SavedView.allID).ahead
        #expect(ahead.articleCount == 150)
        #expect(ahead.articles.count == 150)
        #expect(ahead.articles.last?.mergeKey == "item:x149")
    }

    @Test func eachViewCountsFromItsOwnPlace() async throws {
        let store = try await store()
        let social = SavedView(name: "Social", sourceIDs: [mastodon.id], sortIndex: 0)
        try await store.save(view: social)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(40), "item:d"))
        try await store.moveLastReadMarker(viewID: social.id, to: (t0.addingTimeInterval(10), "item:a"))
        let tally = try await store.deskTally(showing: social.id)
        #expect(tally.views[SavedView.allID] == 1)
        #expect(tally.views[social.id] == 2)
        #expect(tally.views[SavedView.bookmarksID] == nil)
        // The pane follows the view on screen; the services follow All.
        #expect(tally.ahead.total == 2)
        #expect(tally.ahead.articles.isEmpty)
        #expect(tally.services == [.mastodon: 1, .rss: 0])
    }

    @Test func aFilteredRowIsNotAhead() async throws {
        let store = try await store()
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        try await store.save(filter: ContentFilter(pattern: "Article", match: .keyword))
        let tally = try await store.deskTally(showing: SavedView.allID)
        #expect(tally.views[SavedView.allID] == 2)
        #expect(tally.ahead.articleCount == 0)
    }

    @Test func theObservationFollowsThePlace() async throws {
        let store = try await store()
        var values = store.observeDeskTally(showing: SavedView.allID).makeAsyncIterator()
        #expect(try await values.next()?.views[SavedView.allID] == 0)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(30), "item:c"))
        var latest = try await values.next()
        while latest?.views[SavedView.allID] != 2, latest != nil { latest = try await values.next() }
        #expect(latest?.ahead.articles.map(\.mergeKey) == ["item:d"])
    }

    @Test func servicesGroupTheirKinds() {
        #expect(SourceService(.blueskyFeed) == .bluesky)
        #expect(SourceService(.blueskyFollowing) == .bluesky)
        #expect(SourceService(.mastodonList) == .mastodon)
        #expect(SourceService(.sammyFeed) == .sammy)
        #expect(SourceService.allCases.map(\.name) == ["Bluesky", "Mastodon", "RSS", "Sammy"])
    }
}
