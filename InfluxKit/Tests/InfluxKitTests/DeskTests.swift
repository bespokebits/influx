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
        // and a narrow iPad window.
        for width in [500.0, 683, 744, 799] {
            #expect(DeskLayout.arrangement(width: width) == .folded, "\(width)")
        }
    }

    @Test func portraitAndLandscapeShowThePane() {
        // An 11-inch iPad in portrait, a 13-inch in portrait, an 11-inch in
        // landscape, and what's left beside a sidebar on a 13-inch.
        for width in [800.0, 834, 1032, 1194, 1376 - DeskLayout.sidebarWidth] {
            #expect(DeskLayout.arrangement(width: width) == .desk, "\(width)")
        }
        #expect(DeskLayout.narrowestOpenPane == 800)
    }

    @Test func postsKeepTheirMeasureWhenAPageOpens() {
        for (width, column) in [(1180.0, 600.0), (1376, 600), (820, 440), (800, 440), (590, 590), (375, 375)] {
            #expect(DeskLayout.postWidth(in: width) == column)
            #expect(DeskLayout.postWidth(in: column) == column)
        }
        #expect(DeskLayout.slideOverWidth(in: 590) == 526)
        #expect(DeskLayout.slideOverWidth(in: 300) == 300)
    }

    @Test func expansionRespectsTheCurrentDisplay() {
        let screen = CGRect(x: -1920, y: 64, width: 1920, height: 1000)
        let start = CGRect(x: -1820, y: 100, width: 1010, height: 800)
        #expect(DeskLayout.expandedFrame(start, visible: screen) == CGRect(x: -1820, y: 100, width: 1620, height: 800))
        let right = CGRect(x: -520, y: 100, width: 520, height: 800)
        #expect(DeskLayout.expandedFrame(right, visible: screen) == CGRect(x: -1130, y: 100, width: 1130, height: 800))
        let large = CGRect(x: -1920, y: 100, width: 1560, height: 800)
        #expect(DeskLayout.expandedFrame(large, visible: screen)?.width == 1920)
        #expect(DeskLayout.expandedFrame(large.insetBy(dx: -1, dy: 0), visible: screen) == nil)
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

/// The sidebar's counts.
@Suite struct DeskCounts {
    @Test func nothingIsAheadBeforeTheReaderHasAPlace() async throws {
        let store = try await store()
        let tally = try await store.deskTally()
        #expect(tally.views[SavedView.allID] == 0)
        // Every service with a source is listed, even with nothing ahead.
        #expect(tally.listedServices == [.mastodon, .rss])
        #expect(tally.services[.rss] == 0)
    }

    @Test func countsTheRowsAfterTheAllViewsPlace() async throws {
        let store = try await store()
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        let tally = try await store.deskTally()
        #expect(tally.views[SavedView.allID] == 4)
        #expect(tally.services == [.mastodon: 2, .rss: 2])
        #expect(tally.serviceColors[.rss] == 3, "the first RSS source's colour, by ID")
    }

    @Test func eachViewCountsFromItsOwnPlace() async throws {
        let store = try await store()
        let social = SavedView(name: "Social", sourceIDs: [mastodon.id], sortIndex: 0)
        try await store.save(view: social)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(40), "item:d"))
        try await store.moveLastReadMarker(viewID: social.id, to: (t0.addingTimeInterval(10), "item:a"))
        let tally = try await store.deskTally()
        #expect(tally.views[SavedView.allID] == 1)
        #expect(tally.views[social.id] == 2)
        #expect(tally.views[SavedView.bookmarksID] == nil)
        // The services follow All.
        #expect(tally.services == [.mastodon: 1, .rss: 0])
    }

    @Test func aFilteredRowIsNotAhead() async throws {
        let store = try await store()
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        try await store.save(filter: ContentFilter(pattern: "Article", match: .keyword))
        let tally = try await store.deskTally()
        #expect(tally.views[SavedView.allID] == 2)
        #expect(tally.services == [.mastodon: 2, .rss: 0])
    }

    @Test func theObservationFollowsThePlace() async throws {
        let store = try await store()
        var values = store.observeDeskTally().makeAsyncIterator()
        #expect(try await values.next()?.views[SavedView.allID] == 0)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(30), "item:c"))
        var latest = try await values.next()
        while latest?.views[SavedView.allID] != 2, latest != nil { latest = try await values.next() }
        #expect(latest?.services == [.mastodon: 1, .rss: 1])
    }

    @Test func servicesGroupTheirKinds() {
        #expect(SourceService(.blueskyFeed) == .bluesky)
        #expect(SourceService(.blueskyFollowing) == .bluesky)
        #expect(SourceService(.mastodonList) == .mastodon)
        #expect(SourceService(.sammyFeed) == .sammy)
        #expect(SourceService.allCases.map(\.name) == ["Bluesky", "Mastodon", "RSS", "Sammy"])
    }
}
