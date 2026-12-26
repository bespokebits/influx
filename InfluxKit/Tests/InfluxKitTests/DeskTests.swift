import Foundation
import GRDB
import Testing
@testable import InfluxKit

/// The Desk's widths (ADR 0059), at the sizes the design was drawn for.
@Suite struct DeskWidths {
    @Test func theLayoutChangesAt500And800() {
        #expect(DeskLayout.arrangement(width: 499) == .phone)
        #expect(DeskLayout.arrangement(width: 500) == .folded)
        #expect(DeskLayout.arrangement(width: 799) == .folded)
        #expect(DeskLayout.arrangement(width: 800) == .desk)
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
    @Test func filteredCountsReadThePostsOnceAcrossSourcesAndViews() async throws {
        let store = try await store()
        let view = SavedView(name: "Both", sourceIDs: [rss.id, mastodon.id], sortIndex: 0)
        try await store.save(view: view)
        // The original wins in All and Both despite the filter on the copy.
        var copy = item("c", in: rss, at: 30)
        copy.body = "Spoiler"
        var card = item("f", in: rss, at: 60)
        card.linkCard = Item.LinkCard(url: "https://example.com", site: "example.com", title: "Spoiler")
        var quote = item("g", in: mastodon, at: 70)
        quote.quote = Item.Quote(mergeKey: "other", url: nil, authorName: "A", authorHandle: "@a", body: "Spoiler")
        try await store.insert([copy, card, quote])
        try await store.save(filter: ContentFilter(pattern: "Spoiler", match: .keyword))
        try await store.save(filter: ContentFilter(pattern: "Article", match: .regex, viewID: view.id))
        for id in [SavedView.allID, view.id] {
            try await store.moveLastReadMarker(viewID: id, to: (t0 + 10, "item:a"))
        }
        try await store.writer.read { db in
            var reads = 0
            db.trace { event in
                if case let .statement(query) = event, query.sql.contains("timelinePosition") { reads += 1 }
            }
            defer { db.trace(nil) }
            let tally = try InfluxStore.deskTally(db)
            #expect(tally.views == [SavedView.allID: 4, view.id: 2])
            #expect(reads == 1)
        }
    }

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
        for id in [SavedView.allID, view.id] {
            let rows = try await store.rows(inView: id)
            #expect(tally.views[id] == rows.filter { ReadingPosition.isAfter($0, marker) }.count)
        }
    }

    @Test func noUnreadCountBeforeTheFirstMarker() async throws {
        let store = try await store()
        let tally = try await store.deskTally()
        #expect(tally.views[SavedView.allID] == 0)
        // Every service with a source is listed, even without a marker.
        #expect(tally.listedServices == [.mastodon, .rss])
    }

    @Test func eachViewCountsFromItsOwnMarker() async throws {
        let store = try await store()
        let social = SavedView(name: "Social", sourceIDs: [mastodon.id], sortIndex: 0)
        try await store.save(view: social)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(40), "item:d"))
        try await store.moveLastReadMarker(viewID: social.id, to: (t0.addingTimeInterval(10), "item:a"))
        let tally = try await store.deskTally()
        #expect(tally.views[SavedView.allID] == 1)
        #expect(tally.views[social.id] == 2)
        #expect(tally.views[SavedView.bookmarksID] == nil)
        #expect(tally.serviceColors[.rss] == 3, "the first RSS source's colour, by ID")
    }

    @Test func aFilteredRowDoesNotCount() async throws {
        let store = try await store()
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        try await store.save(filter: ContentFilter(pattern: "Article", match: .keyword))
        let tally = try await store.deskTally()
        #expect(tally.views[SavedView.allID] == 2)
    }

    @Test func theObservationFollowsTheMarker() async throws {
        let store = try await store()
        var values = store.observeDeskTally().makeAsyncIterator()
        #expect(try await values.next()?.views[SavedView.allID] == 0)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(30), "item:c"))
        var latest = try await values.next()
        while latest?.views[SavedView.allID] != 2, latest != nil { latest = try await values.next() }
        #expect(latest?.views == [SavedView.allID: 2])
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

    @Test func sliceMarkersAloneNeverTriggerAPostCount() async throws {
        let store = try await store()
        for id in [SavedView.serviceViewID(.rss), SavedView.sourceViewID(rss.id)] {
            try await store.moveLastReadMarker(viewID: id, to: (t0 + 20, "item:b"))
            try await store.moveReadingPlace(viewID: id, to: (t0 + 20, "item:b"))
        }
        try await store.writer.read { db in
            var reads = 0
            db.trace { event in
                if case let .statement(query) = event, query.sql.contains("timelinePosition") { reads += 1 }
            }
            defer { db.trace(nil) }
            let tally = try InfluxStore.deskTally(db)
            #expect(tally.views == [SavedView.allID: 0])
            #expect(reads == 0)
        }
    }

    @Test func eachSourceIsListedUnderItsService() async throws {
        let store = try await store()
        let tally = try await store.deskTally()
        #expect(tally.serviceSources[.rss]?.map(\.title) == ["Example", "Other"])
        #expect(tally.serviceSources[.mastodon]?.map(\.id) == [mastodon.id])
    }

    /// The counts read only the rows from each marker on. They must be the
    /// ones a read of the whole timeline gives, wherever the reader is:
    /// on rows that share a time, with a filter and overlapping views.
    @Test func theCountsMatchAReadOfTheWholeTimeline() async throws {
        let sources = [rss, otherRSS, mastodon]
        let view = SavedView(name: "Feeds", sourceIDs: [rss.id, otherRSS.id], sortIndex: 0)
        let viewIDs = [SavedView.allID, view.id]
        // Three rows to a time, and every sixth hidden by the filter.
        let items = (0..<30).map { n -> Item in
            var item = item(n % 6 == 0 ? "hidden\(n)" : "row\(n)", in: sources[n % 3], at: Double(n / 3) + 0.123)
            if n % 6 == 0 { item.body = "A spoiler" }
            return item
        }
        let store = try InfluxStore.inMemory()
        try await store.save(sources: sources)
        try await store.save(view: view)
        try await store.insert(items)
        try await store.save(filter: ContentFilter(id: "spoilers", pattern: "spoiler", match: .keyword))
        // The marker only goes on, so in the timeline's order.
        for place in items.sorted(by: { ($0.publishedAt, $0.mergeKey) < ($1.publishedAt, $1.mergeKey) }) {
            for id in viewIDs {
                #expect(try await store.moveLastReadMarker(viewID: id, to: (place.publishedAt, place.mergeKey)))
            }
            let marker = try #require(try await store.lastReadMarker(viewID: SavedView.allID))
            let tally = try await store.deskTally()
            for viewID in viewIDs {
                let rows = try await store.rows(inView: viewID)
                let unread = ReadingPosition.firstRow(after: marker, in: rows).map { rows.count - $0 } ?? 0
                #expect(tally.views[viewID] == unread, "\(viewID) from \(place.mergeKey)")
            }
        }
    }

    @Test func aNewRowGoesBelowASlicesMarker() async throws {
        let store = try await store()
        let viewID = SavedView.serviceViewID(.mastodon)
        try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(10), "item:a"))
        try await store.moveLastReadMarker(viewID: viewID, to: (t0.addingTimeInterval(50), "item:e"))
        // A Mastodon post dated before the slice's marker arrives late.
        try await store.insert([item("late", in: mastodon, at: 25)], belowTheLine: true)
        let rows = try await store.rows(inView: viewID)
        #expect(rows.last?.mergeKey == "item:late", "nothing is inserted above where the reader is")
    }
}
