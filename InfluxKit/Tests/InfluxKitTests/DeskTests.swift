import Foundation
import GRDB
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

    @Test func thePaneIsAsWideAsTheReaderLeftIt() {
        // Until the divider is moved, the platform's own split.
        #expect(DeskLayout.paneWidth(in: 1180, chosen: nil, standard: 580) == 580)
        #expect(DeskLayout.paneWidth(in: 1180, chosen: 700, standard: 580) == 700)
        // Neither column goes below its narrowest.
        #expect(DeskLayout.paneWidth(in: 1180, chosen: 1000, standard: 580) == 740)
        #expect(DeskLayout.paneWidth(in: 1180, chosen: 100, standard: 580) == 360)
        // A smaller window takes from a wide pane before it folds.
        #expect(DeskLayout.paneWidth(in: 820, chosen: 700, standard: 380) == 380)
        // No room of its own: a width kept from before doesn't make any.
        #expect(DeskLayout.paneWidth(in: 700, chosen: 700, standard: 100) == nil)
        #expect(DeskLayout.paneWidth(in: 1440, chosen: 700, standard: 0) == nil)
        #expect(DeskLayout.paneWidth(in: 799, chosen: nil, standard: 610) == nil)
    }

    @Test func postsTakeTheColumnTheDividerLeaves() {
        for (width, chosen, column) in [(1376.0, 500.0, 876.0), (1180, 700, 480), (1180, 2000, 440), (820, 700, 440), (590, 700, 590)] {
            #expect(DeskLayout.postWidth(in: width, chosen: chosen) == column)
        }
        #expect(DeskLayout.postWidth(in: 1180, chosen: nil) == 600)
    }

    @Test func thePaneOverTheTimelineLeavesAStripToTapBackTo() {
        #expect(DeskLayout.slideOverWidth(in: 1440, chosen: 900) == 900)
        #expect(DeskLayout.slideOverWidth(in: 1440, chosen: 2000) == 1376)
        #expect(DeskLayout.slideOverWidth(in: 1440, chosen: 10) == 360)
        #expect(DeskLayout.slideOverWidth(in: 590, chosen: 900) == 526)
        #expect(DeskLayout.slideOverWidth(in: 1440) == 640)
    }

    @Test func theWindowMakesRoomForThePaneTheReaderLeft() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1000)
        let start = CGRect(x: 100, y: 100, width: 800, height: 800)
        #expect(DeskLayout.expandedFrame(start, visible: screen, by: 800)?.width == 1600)
        #expect(DeskLayout.expandedFrame(start, visible: screen, by: 400)?.width == 1200)
        #expect(DeskLayout.expandedFrame(start, visible: screen, by: 1500) == CGRect(x: 0, y: 100, width: 1920, height: 800))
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
    @Test func unfilteredCountsNeedNoDisplayPayloads() async throws {
        let store = try await store()
        let view = SavedView(name: "Both", sourceIDs: [rss.id, mastodon.id], sortIndex: 0)
        try await store.save(view: view)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0 + 10, "item:a"))
        try await store.moveLastReadMarker(viewID: view.id, to: (t0 + 20, "item:b"))
        try await store.insert([item("c", in: rss, at: 30)])
        // Make decoding an item fail if a count still tries to build a row.
        try await store.writer.write { db in try db.execute(sql: "UPDATE item SET media = '{}'") }
        let tally = try await store.deskTally()
        #expect(tally.views == [SavedView.allID: 4, view.id: 2])
        #expect(tally.services == [.rss: 3, .mastodon: 2])
        #expect(tally.sources == [rss.id: 2, otherRSS.id: 1, mastodon.id: 2])
    }

    @Test func filteredAndUnfilteredCountsMatchTheRowsAtATie() async throws {
        let store = try await store()
        let view = SavedView(name: "Both", sourceIDs: [rss.id, mastodon.id], sortIndex: 0)
        try await store.save(view: view)
        var hidden = item("bookmark", in: rss, at: 32)
        hidden.onlyInBookmarks = true
        try await store.insert([item("c", in: rss, at: 30), item("cc", in: rss, at: 30), hidden])
        try await store.save(filter: ContentFilter(pattern: "Article", match: .keyword, viewID: view.id))
        for id in [SavedView.allID, view.id] {
            try await store.moveLastReadMarker(viewID: id, to: (t0 + 30, "item:c"))
        }
        let marker = try #require(try await store.lastReadMarker(viewID: SavedView.allID))
        let tally = try await store.deskTally()
        for id in [SavedView.allID, view.id, SavedView.sourceViewID(rss.id), SavedView.serviceViewID(.rss)] {
            let rows = try await store.rows(inView: id)
            #expect(tally.ahead(in: id) == rows.filter { ReadingPosition.isAfter($0, marker) }.count)
        }
    }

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

/// A service's or one source's timeline, opened from the sidebar.
@Suite struct SliceTimelines {
    @Test func viewIDsNameWhatTheyShow() {
        #expect(SavedView.Scope(viewID: SavedView.allID) == .all)
        #expect(SavedView.Scope(viewID: SavedView.bookmarksID) == .bookmarks)
        #expect(SavedView.Scope(viewID: SavedView.serviceViewID(.rss)) == .service(.rss))
        #expect(SavedView.Scope(viewID: SavedView.sourceViewID(rss.id)) == .source(rss.id))
        #expect(SavedView.Scope(viewID: "6F9619FF-8B86-D011-B42D-00C04FC964FF") == .saved("6F9619FF-8B86-D011-B42D-00C04FC964FF"))
        // An unknown service or an empty source is a saved view's ID, which no saved view has.
        #expect(SavedView.Scope(viewID: "service:myspace") == .saved("service:myspace"))
        #expect(SavedView.Scope(viewID: "source:") == .saved("source:"))
        #expect(SavedView.isBuiltIn(SavedView.serviceViewID(.bluesky)))
        #expect(SavedView.isBuiltIn(SavedView.sourceViewID(rss.id)))
        #expect(!SavedView.isBuiltIn("6F9619FF-8B86-D011-B42D-00C04FC964FF"))
    }

    @Test func aServiceShowsOnlyItsSources() async throws {
        let store = try await store()
        let rows = try await store.rows(inView: SavedView.serviceViewID(.rss))
        #expect(rows.map(\.mergeKey) == ["item:b", "item:d"])
        let mastodonRows = try await store.rows(inView: SavedView.serviceViewID(.mastodon))
        #expect(mastodonRows.map(\.mergeKey) == ["item:a", "item:c", "item:e"])
        #expect(try await store.rows(inView: SavedView.serviceViewID(.bluesky)).isEmpty)
    }

    @Test func aSourceShowsOnlyItself() async throws {
        let store = try await store()
        let rows = try await store.rows(inView: SavedView.sourceViewID(otherRSS.id))
        #expect(rows.map(\.mergeKey) == ["item:d"])
    }

    @Test func allsFiltersHideRowsInASlice() async throws {
        let store = try await store()
        try await store.save(filter: ContentFilter(pattern: "Article", match: .keyword, viewID: SavedView.allID))
        #expect(try await store.rows(inView: SavedView.serviceViewID(.rss)).isEmpty)
        // A saved view's own filter stays in that view.
        let social = SavedView(name: "Social", sourceIDs: [mastodon.id], sortIndex: 0)
        try await store.save(view: social)
        try await store.save(filter: ContentFilter(pattern: "Body", match: .keyword, viewID: social.id))
        #expect(try await store.rows(inView: SavedView.serviceViewID(.mastodon)).count == 3)
    }

    @Test func aSliceStartsAtAllsPlaceAndKeepsItsOwn() async throws {
        let store = try await store()
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        try await store.moveReadingPlace(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        let viewID = SavedView.serviceViewID(.mastodon)
        let before = try await store.deskTally()
        #expect(before.ahead(in: viewID) == 2)

        try await store.startSlice(viewID: viewID)
        #expect(try await store.lastReadMarker(viewID: viewID)?.mergeKey == "item:a")
        #expect(try await store.readingPlace(viewID: viewID)?.mergeKey == "item:a")
        // Opening it doesn't change its count.
        #expect(try await store.deskTally().ahead(in: viewID) == 2)

        // Reading on in the slice moves its count, not All's.
        try await store.moveLastReadMarker(viewID: viewID, to: (t0.addingTimeInterval(50), "item:e"))
        let after = try await store.deskTally()
        #expect(after.ahead(in: viewID) == 0)
        #expect(after.views[SavedView.allID] == 4)
        #expect(after.services[.rss] == 2)

        // Starting it again leaves its own place where it is.
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(20), "item:b"))
        try await store.startSlice(viewID: viewID)
        #expect(try await store.lastReadMarker(viewID: viewID)?.mergeKey == "item:e")
    }

    @Test func startingAnyOtherViewDoesNothing() async throws {
        let store = try await store()
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        try await store.startSlice(viewID: SavedView.bookmarksID)
        #expect(try await store.lastReadMarker(viewID: SavedView.bookmarksID) == nil)
    }

    @Test func eachSourceIsCountedAndListedUnderItsService() async throws {
        let store = try await store()
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        let tally = try await store.deskTally()
        #expect(tally.sources == [rss.id: 1, otherRSS.id: 1, mastodon.id: 2])
        #expect(tally.serviceSources[.rss]?.map(\.title) == ["Example", "Other"])
        #expect(tally.serviceSources[.mastodon]?.map(\.id) == [mastodon.id])
        #expect(tally.ahead(in: SavedView.sourceViewID(otherRSS.id)) == 1)
        #expect(tally.ahead(in: SavedView.bookmarksID) == nil)

        let sourceView = SavedView.sourceViewID(rss.id)
        try await store.startSlice(viewID: sourceView)
        try await store.moveLastReadMarker(viewID: sourceView, to: (t0.addingTimeInterval(20), "item:b"))
        let after = try await store.deskTally()
        #expect(after.sources[rss.id] == 0)
        #expect(after.sources[otherRSS.id] == 1)
        #expect(after.services[.rss] == 2, "the service still counts from All until its own timeline is opened")
    }

    @Test func aPostTwoSourcesCarryCountsInEach() async throws {
        let store = try await store()
        // The same post from both feeds: All shows one copy, each feed's
        // timeline shows its own.
        try await store.insert([item("x", in: rss, article: true, at: 45), item("x", in: otherRSS, article: true, at: 45)])
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(40), "item:d"))
        for source in [rss, otherRSS] {
            let viewID = SavedView.sourceViewID(source.id)
            #expect(try await store.rows(inView: viewID).contains { $0.mergeKey == "item:x" })
            #expect(try await store.deskTally().ahead(in: viewID) == 1)
            try await store.startSlice(viewID: viewID)
            #expect(try await store.deskTally().ahead(in: viewID) == 1, "opening it keeps the count")
        }
        #expect(try await store.deskTally().services[.rss] == 1)
    }

    /// The counts read only the rows from each marker on. They must be the
    /// ones a read of the whole timeline gives, wherever the reader is:
    /// on rows that share a time, with a filter, and in every slice.
    @Test func theCountsMatchAReadOfTheWholeTimeline() async throws {
        let sources = [rss, otherRSS, mastodon]
        let viewIDs = [SavedView.allID, SavedView.serviceViewID(.rss), SavedView.serviceViewID(.mastodon)]
            + sources.map { SavedView.sourceViewID($0.id) }
        // Three rows to a time, and every sixth hidden by the filter.
        let items = (0..<30).map { n -> Item in
            var item = item(n % 6 == 0 ? "hidden\(n)" : "row\(n)", in: sources[n % 3], at: Double(n / 3) + 0.123)
            if n % 6 == 0 { item.body = "A spoiler" }
            return item
        }
        for place in items {
            let store = try InfluxStore.inMemory()
            try await store.save(sources: sources)
            try await store.insert(items)
            try await store.save(filter: ContentFilter(id: "spoilers", pattern: "spoiler", match: .keyword))
            try await store.moveLastReadMarker(viewID: SavedView.allID, to: (place.publishedAt, place.mergeKey))
            let marker = try #require(try await store.lastReadMarker(viewID: SavedView.allID))
            let tally = try await store.deskTally()
            for viewID in viewIDs {
                let rows = try await store.rows(inView: viewID)
                let ahead = ReadingPosition.firstRow(after: marker, in: rows).map { rows.count - $0 } ?? 0
                #expect(tally.ahead(in: viewID) == ahead, "\(viewID) from \(place.mergeKey)")
            }
        }
    }

    @Test func aNewRowGoesBelowASlicesMarker() async throws {
        let store = try await store()
        let viewID = SavedView.serviceViewID(.mastodon)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        try await store.startSlice(viewID: viewID)
        try await store.moveLastReadMarker(viewID: viewID, to: (t0.addingTimeInterval(50), "item:e"))
        // A Mastodon post dated before the slice's marker arrives late.
        try await store.insert([item("late", in: mastodon, at: 25)], belowTheLine: true)
        let rows = try await store.rows(inView: viewID)
        #expect(rows.last?.mergeKey == "item:late", "nothing is inserted above where the reader is")
    }
}
