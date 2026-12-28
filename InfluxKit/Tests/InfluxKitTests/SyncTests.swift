import Foundation
import GRDB
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private let rss = Source(id: "rss:https://example.com/feed", kind: .rss, title: "Example", url: "https://example.com/feed", colorIndex: 3)
private let mastodon = Source(id: "mastodon:@me@example.social:home", kind: .mastodonHome, accountID: "@me@example.social", title: "Mastodon", colorIndex: 1)

private func post(_ remoteID: String, in source: Source = mastodon, key: String? = nil, at offset: TimeInterval,
                  fetchedAt: TimeInterval? = nil, sortDate: TimeInterval? = nil, boostedBy: String? = nil) -> Item {
    Item(
        sourceID: source.id, remoteID: remoteID, kind: .post, mergeKey: key ?? "post:\(remoteID)",
        authorName: "Ana Ruiz", authorHandle: "@ana", body: "Post \(remoteID)",
        publishedAt: t0.addingTimeInterval(offset), fetchedAt: t0.addingTimeInterval(fetchedAt ?? offset),
        sortDate: sortDate.map(t0.addingTimeInterval),
        boostedBy: boostedBy
    )
}

private func article(_ remoteID: String, at offset: TimeInterval, fetchedAt: TimeInterval? = nil) -> Item {
    Item(
        sourceID: rss.id, remoteID: remoteID, kind: .article, mergeKey: "https://example.com/\(remoteID)",
        authorName: "Example", authorHandle: "example.com", title: "Article \(remoteID)", body: "Summary",
        url: "https://example.com/\(remoteID)",
        publishedAt: t0.addingTimeInterval(offset), fetchedAt: t0.addingTimeInterval(fetchedAt ?? offset)
    )
}

/// Two devices on one stand-in iCloud.
private struct Pair {
    let server = InMemorySyncServer()
    let mac: InfluxStore
    let phone: InfluxStore
    private let macSync: SyncCoordinator
    private let phoneSync: SyncCoordinator

    init(previewsPremium: Bool = false) throws {
        mac = try InfluxStore.inMemory(previewsPremium: previewsPremium)
        phone = try InfluxStore.inMemory(previewsPremium: previewsPremium)
        macSync = SyncCoordinator(store: mac, server: server)
        phoneSync = SyncCoordinator(store: phone, server: server)
    }

    /// Syncs both devices twice each, so everything either had reaches the
    /// other however the merges fall out.
    func settle() async throws {
        for _ in 0..<2 {
            try await macSync.sync()
            try await phoneSync.sync()
        }
    }

    func syncMac() async throws { try await macSync.sync() }
    func syncPhone() async throws { try await phoneSync.sync() }
}

@Suite struct SyncedSources {
    @Test func nothingIsSentTwice() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss])
        try await pair.settle()
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
        // Saving the same source again is not a change.
        try await pair.mac.save(sources: [rss])
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
    }

    @Test func anOlderDeletionReachingICloudLaterLosesToANewerChange() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss], at: t0)
        try await pair.settle()
        // Deleted on the Mac while offline, then renamed on the phone.
        try await pair.mac.delete(sourceID: rss.id, at: t0.addingTimeInterval(60))
        var renamed = rss
        renamed.title = "Renamed on the phone"
        try await pair.phone.save(sources: [renamed], at: t0.addingTimeInterval(120))
        try await pair.syncPhone()
        try await pair.settle()
        #expect(try await pair.mac.sources().map(\.title) == ["Renamed on the phone"])
        #expect(try await pair.phone.sources().map(\.title) == ["Renamed on the phone"])
    }

    @Test func iCloudKeepsTheLaterOfTwoDeletions() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss], at: t0)
        try await pair.settle()
        try await pair.mac.delete(sourceID: rss.id, at: t0.addingTimeInterval(60))
        try await pair.phone.delete(sourceID: rss.id, at: t0.addingTimeInterval(120))
        try await pair.syncMac()
        try await pair.settle()
        let record = try #require(pair.server.records().first { $0.type == .source })
        #expect(SyncCoding.decode(SyncTombstone.self, from: record.payload)?.deletedAt == t0.addingTimeInterval(120))
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
    }

    @Test func aFeedAddedAgainAfterADeletionComesBack() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss], at: t0)
        try await pair.settle()
        try await pair.mac.delete(sourceID: rss.id, at: t0.addingTimeInterval(60))
        try await pair.settle()
        try await pair.phone.save(sources: [rss], at: t0.addingTimeInterval(120))
        try await pair.settle()
        #expect(try await pair.mac.sources().map(\.id) == [rss.id])
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
    }

    @Test func aLateConfirmationDoesNotClearAChangeMadeAfterTheFetchCameBack() async throws {
        let mac = try InfluxStore.inMemory()
        try await mac.save(sources: [rss], at: t0)
        let name = SyncRecord.name(type: .source, key: rss.id)
        let sent = try #require(try await mac.syncRecordToSend(named: name))
        // The direct fetch brings the saved record back before the save's
        // confirmation arrives, which clears the pending change.
        _ = try await mac.mergeSyncRecords([FetchedSyncRecord(record: sent.record, systemFields: Data("1".utf8))])
        #expect(try await mac.pendingSyncChanges().isEmpty)
        var renamed = rss
        renamed.title = "Renamed"
        try await mac.save(sources: [renamed], at: t0.addingTimeInterval(60))
        try await mac.didSaveSyncRecords([SavedSyncRecord(name: name, version: sent.version, systemFields: Data("1".utf8))])
        #expect(try await mac.pendingSyncChanges().map(\.name) == [name])
    }
}

@Suite struct SyncedReadState {
    /// Both devices with the same three posts.
    private func pairWithPosts() async throws -> Pair {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon, rss])
        try await pair.phone.save(sources: [mastodon, rss])
        let items = [post("a", at: 10), post("b", at: 20), post("c", at: 30)]
        try await pair.mac.insert(items)
        try await pair.phone.insert(items)
        try await pair.settle()
        return pair
    }

    @Test func theFurthestMarkerWins() async throws {
        let pair = try await pairWithPosts()
        let rows = try await pair.mac.rows()
        // The phone read further, but wrote its marker first.
        _ = try await pair.phone.moveLastReadMarker(viewID: "all", to: (rows[2].sortDate, rows[2].mergeKey), at: t0)
        _ = try await pair.mac.moveLastReadMarker(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey), at: t0.addingTimeInterval(60))
        try await pair.settle()
        #expect(try await pair.mac.lastReadMarker(viewID: "all")?.mergeKey == "post:c")
        #expect(try await pair.phone.lastReadMarker(viewID: "all")?.mergeKey == "post:c")
    }

    @Test func aFurtherMarkerReachesICloudEvenIfTheOtherRowNeverArrives() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.phone.save(sources: [mastodon])
        try await pair.mac.insert([post("a", at: 10)])
        try await pair.phone.insert([post("c", at: 30)])
        let macRows = try await pair.mac.rows(), phoneRows = try await pair.phone.rows()
        _ = try await pair.mac.moveLastReadMarker(viewID: "all", to: (macRows[0].sortDate, macRows[0].mergeKey))
        _ = try await pair.phone.moveLastReadMarker(viewID: "all", to: (phoneRows[0].sortDate, phoneRows[0].mergeKey))
        try await pair.syncMac()
        try await pair.settle()
        let marker = try #require(pair.server.records().first { $0.type == .lastReadMarker })
        #expect(SyncCoding.decode(LastReadMarkerPayload.self, from: marker.payload)?.mergeKey == "post:c")
        #expect(try await pair.phone.lastReadMarker(viewID: "all")?.mergeKey == "post:c")
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
    }

    /// The phone read on to a post the Mac hasn't fetched. Reading a little
    /// on the Mac meanwhile must not take the shared marker back, or a
    /// device that opens next shows what the phone read as unread.
    @Test func readingBehindAMarkerThatWaitsForItsRowDoesNotTakeTheSharedOneBack() async throws {
        let pair = try Pair()
        let pad = try InfluxStore.inMemory()
        for store in [pair.mac, pair.phone, pad] { try await store.save(sources: [mastodon]) }
        let items = [post("a", at: 10), post("b", at: 20), post("c", at: 30), post("d", at: 40)]
        try await pair.phone.insert(items)
        try await pad.insert(items)
        try await pair.mac.insert(Array(items.prefix(2)))
        let rows = try await pair.phone.rows()
        #expect(try await pair.phone.moveLastReadMarker(viewID: "all", to: (rows[2].sortDate, rows[2].mergeKey), at: t0 + 100))
        try await pair.syncPhone()
        try await pair.syncMac()

        #expect(try await pair.mac.moveLastReadMarker(viewID: "all", to: (rows[1].sortDate, rows[1].mergeKey), at: t0 + 200))
        #expect(try await pair.mac.lastReadMarker(viewID: "all")?.mergeKey == "post:b")
        try await pair.syncMac()
        // The next poll, seconds later, brings the Mac's own save back.
        try await pair.syncMac()
        // The posts arrive, and the marker that waited is placed.
        try await pair.mac.insert(items)
        #expect(try await pair.mac.lastReadMarker(viewID: "all")?.mergeKey == "post:c")
        try await pair.syncMac()

        // The iPad opens while the phone is away.
        try await SyncCoordinator(store: pad, server: pair.server).sync()
        #expect(try await pad.lastReadMarker(viewID: "all")?.mergeKey == "post:c")

        // Read past it, and the Mac's marker is the shared one again.
        #expect(try await pair.mac.moveLastReadMarker(viewID: "all", to: (rows[3].sortDate, rows[3].mergeKey), at: t0 + 300))
        try await pair.syncMac()
        try await pair.syncPhone()
        #expect(try await pair.phone.lastReadMarker(viewID: "all")?.mergeKey == "post:d")
    }

    /// A marker whose row is further back than this device has fetched
    /// still says how far back to fetch, so the row can arrive.
    @Test func aMarkerWaitingForItsRowSetsHowFarBackToFetch() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.phone.save(sources: [mastodon])
        try await pair.mac.insert([post("a", at: 10), post("b", at: 20)])
        try await pair.phone.insert([post("b", at: 20)])
        let macRows = try await pair.mac.rows()
        _ = try await pair.mac.moveLastReadMarker(viewID: "all", to: (macRows[0].sortDate, macRows[0].mergeKey))
        try await pair.syncMac()
        try await pair.syncPhone()
        #expect(try await pair.phone.lastReadMarker(viewID: "all") == nil)
        #expect(try await pair.phone.earliestLastReadDate() == macRows[0].sortDate)
    }

    @Test func theLaterReadChangeWins() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss])
        try await pair.phone.save(sources: [rss])
        try await pair.mac.insert([article("one", at: 10)])
        try await pair.phone.insert([article("one", at: 10)])
        let key = "https://example.com/one"
        try await pair.mac.setArticle(mergeKey: key, read: true, at: t0.addingTimeInterval(60))
        try await pair.phone.setArticle(mergeKey: key, read: false, at: t0)
        try await pair.settle()
        #expect(try await pair.mac.rows().map(\.isRead) == [true])
        #expect(try await pair.phone.rows().map(\.isRead) == [true])
    }
}

/// Article bookmarks, which no service keeps.
@Suite struct SyncedArticleBookmarks {
    private let key = "https://example.com/one"

    private func pairWithArticle() async throws -> Pair {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss])
        try await pair.phone.save(sources: [rss])
        try await pair.mac.insert([article("one", at: 10)])
        try await pair.phone.insert([article("one", at: 10)])
        return pair
    }

    @Test func theLaterBookmarkChangeWins() async throws {
        let pair = try await pairWithArticle()
        try await pair.mac.setArticle(mergeKey: key, bookmarked: false, at: t0.addingTimeInterval(60))
        try await pair.phone.setArticle(mergeKey: key, bookmarked: true, at: t0)
        try await pair.settle()
        #expect(try await pair.mac.rows(inView: SavedView.bookmarksID).isEmpty)
        #expect(try await pair.phone.rows(inView: SavedView.bookmarksID).isEmpty)
    }

    @Test func aBookmarkForAnArticleNotFetchedYetShowsWhenItArrives() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss])
        try await pair.phone.save(sources: [rss])
        try await pair.mac.insert([article("one", at: 10)])
        try await pair.mac.toggleOwnBookmark(mergeKey: key)
        try await pair.settle()
        try await pair.phone.insert([article("one", at: 10)])
        #expect(try await pair.phone.rows(inView: SavedView.bookmarksID).map(\.mergeKey) == [key])
    }
}

/// Where the reader is, which moves both ways, unlike the marker.
@Suite struct SyncedReadingPlaces {
    private func pairWithPosts() async throws -> Pair {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.phone.save(sources: [mastodon])
        let items = [post("a", at: 10), post("b", at: 20), post("c", at: 30)]
        try await pair.mac.insert(items)
        try await pair.phone.insert(items)
        try await pair.settle()
        return pair
    }

    @Test func aMoveFromAnUncaughtUpScreenCannotRewindAPlaceWhoseRowMovedEarlier() async throws {
        let pair = try await pairWithPosts()
        let rows = try await pair.mac.rows()
        // The shared place was set when row a sat after row c. Its post
        // is back at its earlier position in this store.
        try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[2].sortDate.addingTimeInterval(1), rows[0].mergeKey))
        try await pair.settle()
        let move = try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[1].sortDate, rows[1].mergeKey), knowing: .seen(nil))
        guard case .stayedLocal = move else {
            Issue.record("A move behind the shared reading position was accepted")
            return
        }
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
    }

    @Test func goingBackUpOnTheMacTakesThePhoneThere() async throws {
        let pair = try await pairWithPosts()
        let rows = try await pair.mac.rows()
        try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[2].sortDate, rows[2].mergeKey), at: t0)
        try await pair.settle()
        #expect(try await pair.phone.readingPlace(viewID: "all")?.mergeKey == "post:c")
        // Back up to an older post, from the place itself: the place
        // follows, the marker doesn't.
        try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey), at: t0.addingTimeInterval(60))
        try await pair.settle()
        #expect(try await pair.phone.readingPlace(viewID: "all")?.mergeKey == "post:a")
        #expect(try await pair.mac.readingPlace(viewID: "all")?.mergeKey == "post:a")
        #expect(try await pair.phone.readingPlace(viewID: "all")?.move == 2)
    }

    /// A move the reader made without having seen the place it would
    /// replace stands only if it goes further along (ADR 0028).
    @Test func aMoveFromAScreenThatHadNotSeenThePlaceStaysOnItsDevice() async throws {
        let pair = try await pairWithPosts()
        let rows = try await pair.mac.rows()
        let first = try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[1].sortDate, rows[1].mergeKey))
        guard case .moved(let b) = first else {
            Issue.record("the first move should stand")
            return
        }
        #expect(b.move == 1)
        try await pair.settle()

        // The phone's screen had not shown it. Back from it: stays local.
        let back = try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey), knowing: .seen(nil))
        #expect(back == .stayedLocal(current: try #require(try await pair.phone.readingPlace(viewID: "all"))))
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
        // On from it: stands, as the next move.
        let on = try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[2].sortDate, rows[2].mergeKey), knowing: .seen(nil))
        #expect(on.changed)
        // And back, having seen the place it replaces: stands too.
        let seen = try #require(try await pair.phone.readingPlace(viewID: "all")).identity
        #expect(seen == ReadingPlace.Identity(move: 2, mergeKey: "post:c", sortDate: rows[2].sortDate))
        let chosen = try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey), knowing: .seen(seen))
        #expect(chosen.changed)
        try await pair.settle()
        #expect(try await pair.mac.readingPlace(viewID: "all")?.identity == ReadingPlace.Identity(move: 3, mergeKey: "post:a", sortDate: rows[0].sortDate))
    }

    /// A move made here that iCloud hasn't had goes back on purpose from a
    /// place both devices had. That place arriving again, as records do
    /// when they are fetched twice, is not news and doesn't undo it.
    @Test func thePlaceAMoveWasMadeFromDoesNotUndoItByArrivingAgain() async throws {
        let pair = try await pairWithPosts()
        let rows = try await pair.mac.rows()
        try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[2].sortDate, rows[2].mergeKey))
        try await pair.settle()
        let shared = try #require(try await pair.phone.readingPlace(viewID: "all"))
        try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey), knowing: .seen(shared.identity))

        let again = ReadingPlacePayload(viewID: "all", mergeKey: shared.mergeKey, sortDate: shared.sortDate, updatedAt: shared.updatedAt,
                                        move: shared.move, device: shared.device)
        let result = try await pair.phone.mergeSyncRecords([FetchedSyncRecord(
            record: SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(again, for: .readingPlace)), systemFields: Data()
        )])
        #expect(result.toSend.count == 1)
        #expect(try await pair.phone.readingPlace(viewID: "all")?.mergeKey == "post:a")
        try await pair.settle()
        #expect(try await pair.mac.readingPlace(viewID: "all")?.mergeKey == "post:a")
    }

    /// The same for this device's own earlier move coming back while a
    /// later one waits to go up.
    @Test func aDevicesOwnEarlierMoveComingBackDoesNotUndoItsLaterOne() async throws {
        let pair = try await pairWithPosts()
        let rows = try await pair.phone.rows()
        try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[2].sortDate, rows[2].mergeKey))
        let earlier = try #require(try await pair.phone.readingPlace(viewID: "all"))
        #expect(earlier.device != nil)
        try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey))

        let echo = ReadingPlacePayload(viewID: "all", mergeKey: earlier.mergeKey, sortDate: earlier.sortDate, updatedAt: earlier.updatedAt,
                                       move: earlier.move, device: earlier.device)
        _ = try await pair.phone.mergeSyncRecords([FetchedSyncRecord(
            record: SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(echo, for: .readingPlace)), systemFields: Data()
        )])
        #expect(try await pair.phone.readingPlace(viewID: "all")?.mergeKey == "post:a")
    }

    /// A place that waits only to be sent again, because an older one
    /// arrived late, is not a move the reader made here. A move made
    /// elsewhere from that place stands over it, back or forward.
    @Test func aPlaceWaitingOnlyToBeSentAgainGivesWayToAMoveBackMadeElsewhere() async throws {
        let pair = try await pairWithPosts()
        let rows = try await pair.mac.rows()
        try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[1].sortDate, rows[1].mergeKey))
        try await pair.settle()
        let earlier = try #require(try await pair.phone.readingPlace(viewID: "all"))
        try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[2].sortDate, rows[2].mergeKey))
        try await pair.settle()
        let shared = try #require(try await pair.mac.readingPlace(viewID: "all"))
        #expect(shared.identity == ReadingPlace.Identity(move: 2, mergeKey: "post:c", sortDate: rows[2].sortDate))

        // The earlier place arrives at the Mac again: the Mac's stays, and
        // waits to go up again.
        func arriving(_ place: ReadingPlace) throws -> FetchedSyncRecord {
            let payload = ReadingPlacePayload(viewID: "all", mergeKey: place.mergeKey, sortDate: place.sortDate, updatedAt: place.updatedAt,
                                              move: place.move, device: "another")
            return FetchedSyncRecord(record: SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(payload, for: .readingPlace)), systemFields: Data())
        }
        #expect(try await pair.mac.mergeSyncRecords([try arriving(earlier)]).toSend.count == 1)
        #expect(try await pair.mac.readingPlace(viewID: "all")?.identity == shared.identity)

        // Before it has gone, the reader goes back on the phone, from the
        // place both devices have. Nobody moved on the Mac.
        try await pair.phone.moveReadingPlace(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey), knowing: .seen(shared.identity))
        let back = try #require(try await pair.phone.readingPlace(viewID: "all"))
        _ = try await pair.mac.mergeSyncRecords([try arriving(back)])
        #expect(try await pair.mac.readingPlace(viewID: "all")?.identity == ReadingPlace.Identity(move: 3, mergeKey: "post:a", sortDate: rows[0].sortDate))
        try await pair.settle()
        #expect(try await pair.mac.readingPlace(viewID: "all")?.identity == ReadingPlace.Identity(move: 3, mergeKey: "post:a", sortDate: rows[0].sortDate))
        #expect(try await pair.phone.readingPlace(viewID: "all")?.identity == ReadingPlace.Identity(move: 3, mergeKey: "post:a", sortDate: rows[0].sortDate))
    }

    /// A store from before moves were counted has no record of the place
    /// iCloud had. Its place, if nothing waited to go up, is that place.
    @Test func aPlaceAlreadyInICloudBeforeMovesWereCountedIsTheSharedOne() throws {
        let db = try DatabaseQueue()
        try Schema.migrator.migrate(db, upTo: "v20: sync journal")
        try db.write { db in
            for (view, pending) in [("sent", nil), ("waiting", 7)] as [(String, Int?)] {
                try db.execute(sql: """
                    INSERT INTO readingPlace (viewID, mergeKey, sortDate, updatedAt) VALUES (?, 'post:b', '2026-10-24 00:00:00.000', '2026-10-24 00:00:00.000')
                    """, arguments: [view])
                try db.execute(sql: """
                    INSERT INTO syncRecord (recordName, type, key, modifiedAt, pending) VALUES (?, 'ReadingPlace', ?, '2026-10-24 00:00:00.000', ?)
                    """, arguments: [SyncRecord.name(type: .readingPlace, key: view), view, pending])
            }
            // Sync never ran for this one.
            try db.execute(sql: """
                INSERT INTO readingPlace (viewID, mergeKey, sortDate, updatedAt) VALUES ('local', 'post:b', '2026-10-24 00:00:00.000', '2026-10-24 00:00:00.000')
                """)
        }
        try Schema.migrator.migrate(db)
        let bases = try db.read { try ReadingPlaceBase.fetchAll($0) }
        #expect(bases.map(\.viewID) == ["sent"])
        #expect(bases.first?.place.identity == ReadingPlace.Identity(move: 0, mergeKey: "post:b", sortDate: Date(timeIntervalSince1970: 1_792_800_000)))
    }

    @Test func stayingOnTheSameRowChangesNothing() async throws {
        let pair = try await pairWithPosts()
        let rows = try await pair.mac.rows()
        #expect(try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[1].sortDate, rows[1].mergeKey)).changed)
        try await pair.settle()
        #expect(try await !pair.mac.moveReadingPlace(viewID: "all", to: (rows[1].sortDate, rows[1].mergeKey)).changed)
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
    }

    /// A place sent by a version from before moves were counted still
    /// reads, as move 0, and any counted move stands over it.
    @Test func anOlderPlaceRecordIsMoveZero() async throws {
        let old = #"{"mergeKey":"post:b","sortDate":0,"updatedAt":0,"viewID":"all","newestMergeKey":"post:c"}"#
        let payload = try #require(SyncCoding.decode(ReadingPlacePayload.self, from: Data(old.utf8)))
        #expect(payload.mergeKey == "post:b")
        #expect(payload.move == nil)

        let pair = try await pairWithPosts()
        let rows = try await pair.mac.rows()
        try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey))
        try await pair.settle()
        let late = ReadingPlacePayload(viewID: "all", mergeKey: "post:c", sortDate: rows[2].sortDate, updatedAt: Date().addingTimeInterval(3600))
        _ = try await pair.mac.mergeSyncRecords([FetchedSyncRecord(
            record: SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(late, for: .readingPlace)), systemFields: Data()
        )])
        #expect(try await pair.mac.readingPlace(viewID: "all")?.mergeKey == "post:a")
    }
}

@Suite struct SyncedTimelinePositions {
    @Test func aLaterPlacedPositionArrivingSecondDoesNotReplaceOneWaitingForItsRow() async throws {
        let phone = try InfluxStore.inMemory()
        try await phone.save(sources: [mastodon])
        func position(_ sortDate: TimeInterval, placedAt: TimeInterval, tag: String) throws -> FetchedSyncRecord {
            let payload = try SyncCoding.encode(TimelinePositionPayload(
                mergeKey: "post:a", sortDate: t0.addingTimeInterval(sortDate), placedAt: t0.addingTimeInterval(placedAt)
            ), for: .timelinePosition)
            return FetchedSyncRecord(record: SyncRecord(type: .timelinePosition, key: "post:a", payload: payload), systemFields: Data(tag.utf8))
        }
        // The winning claim, then an older version of the record placed later.
        _ = try await phone.mergeSyncRecords([position(500, placedAt: 600, tag: "2")])
        _ = try await phone.mergeSyncRecords([position(800, placedAt: 900, tag: "1")])
        try await phone.insert([post("a", at: 10, fetchedAt: 1_000)])
        #expect(try await phone.rows().map(\.sortDate) == [t0.addingTimeInterval(500)])
    }

    /// A post dated in the future is placed at each device's fetch time.
    /// The Mac stored it first but was offline; the phone, which fetched it
    /// later, reached iCloud first. The Mac's earlier position still wins,
    /// so the row doesn't move on the device that saw it first.
    @Test func theEarliestStoredPositionWinsEvenWhenItReachesICloudLater() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.phone.save(sources: [mastodon])
        try await pair.mac.insert([post("a", at: 3_600, fetchedAt: 600)])
        try await pair.phone.insert([post("a", at: 3_600, fetchedAt: 900)])
        try await pair.syncPhone()
        try await pair.settle()
        #expect(try await pair.mac.rows().map(\.sortDate) == [t0.addingTimeInterval(600)])
        #expect(try await pair.phone.rows().map(\.sortDate) == [t0.addingTimeInterval(600)])
    }

    @Test func postsStoredWithoutALineCostNoPositionRecords() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.mac.insert([post("a", at: 10), post("b", at: 20)])
        try await pair.settle()
        #expect(pair.server.records().filter { $0.type == .timelinePosition }.isEmpty)
    }

    /// An article published before the newest row here and fetched after it.
    private func lateArticle(fetchedAt: TimeInterval) -> Item {
        Item(
            sourceID: rss.id, remoteID: "late", kind: .article, mergeKey: "https://example.com/late",
            authorName: "Example", authorHandle: "example.com", title: "Late", body: "Summary",
            url: "https://example.com/late",
            publishedAt: t0.addingTimeInterval(300), fetchedAt: t0.addingTimeInterval(fetchedAt)
        )
    }

    /// The reader of `store` has read down to the post `id`.
    private func read(_ store: InfluxStore, to id: String, at offset: TimeInterval) async throws {
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (t0.addingTimeInterval(offset), "post:\(id)")))
    }

    /// A row that arrives late, dated above what the reader has read, goes
    /// directly below it (ADR 0041), and that is the position its device
    /// gives iCloud. The device used to say the row sat at its own date
    /// instead, so the first time the record came back the row went to
    /// wherever its date put it, hours above the reader, and a reader with
    /// that row at the top of their screen went back with it
    /// (influx-dev #125).
    @Test func aRowPlacedBelowTheLineStaysThereWhenItsOwnPositionComesBack() async throws {
        let pair = try Pair()
        try await pair.phone.save(sources: [rss, mastodon])
        try await pair.phone.insert([post("a", at: 0), post("b", at: 600)])
        try await read(pair.phone, to: "b", at: 600)
        try await pair.phone.insert([lateArticle(fetchedAt: 900)], belowTheLine: true)
        let placed = try await pair.phone.rows()
        #expect(placed.map(\.mergeKey) == ["post:a", "post:b", "https://example.com/late"])

        try await pair.syncPhone()
        // A fetch that asks iCloud for everything since some earlier point
        // hands a device its own saves back, as the app's direct fetch does.
        let own = pair.server.records().filter { $0.type == .timelinePosition }
        #expect(own.map(\.key) == ["https://example.com/late"])
        _ = try await pair.phone.mergeSyncRecords(own.map { FetchedSyncRecord(record: $0, systemFields: Data("9".utf8)) })

        let after = try await pair.phone.rows()
        #expect(after.map(\.mergeKey) == placed.map(\.mergeKey))
        #expect(after.map(\.sortDate) == placed.map(\.sortDate))
    }

    /// One device's reader hadn't reached a late article's time, so it
    /// went by its own time there; the other's had read past it, so it
    /// went below what they had read. They settle as devices always have:
    /// on the place of the device that stored the article first.
    @Test(arguments: [true, false])
    func theDeviceThatStoredALateArticleFirstSettlesItsPlace(phoneFirst: Bool) async throws {
        let pair = try Pair()
        for store in [pair.mac, pair.phone] {
            try await store.save(sources: [rss, mastodon])
            try await store.insert([post("a", at: 0), post("b", at: 600)])
        }
        try await read(pair.mac, to: "b", at: 600)
        try await pair.phone.insert([lateArticle(fetchedAt: phoneFirst ? 900 : 1_200)], belowTheLine: true)
        try await pair.mac.insert([lateArticle(fetchedAt: phoneFirst ? 1_200 : 900)], belowTheLine: true)
        #expect(try await pair.phone.rows().map(\.mergeKey) == ["post:a", "https://example.com/late", "post:b"])
        #expect(try await pair.mac.rows().map(\.mergeKey) == ["post:a", "post:b", "https://example.com/late"])
        try await pair.settle()

        let expected = phoneFirst ? ["post:a", "https://example.com/late", "post:b"] : ["post:a", "post:b", "https://example.com/late"]
        let macRows = try await pair.mac.rows()
        let phoneRows = try await pair.phone.rows()
        #expect(macRows.map(\.mergeKey) == expected)
        #expect(phoneRows.map(\.mergeKey) == expected)
        #expect(macRows.map(\.sortDate) == phoneRows.map(\.sortDate))
    }

    // MARK: Rows a refresh brings at their own time (#369, #479)

    private func positionRecords(_ pair: Pair) -> [String] {
        pair.server.records().filter { $0.type == .timelinePosition }.map(\.key).sorted()
    }

    /// The Mac read through two posts. By the time the phone fetched
    /// them, another source had already filled its screen past both.
    @Test(arguments: [mastodon, Source(id: "sammy:s@example.com:feed:f", kind: .sammyFeed,
                                     accountID: "s@example.com", title: "Following", colorIndex: 2)])
    func postsReadOnTheMacKeepTheirFirstArrivalOnThePhone(source: Source) async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [source, rss])
        func posts(fetchedAt: TimeInterval) -> [Item] {
            [post("a", in: source, at: 300, fetchedAt: fetchedAt),
             post("b", in: source, at: 310, fetchedAt: fetchedAt)]
        }
        try await pair.mac.insert(posts(fetchedAt: 366), belowTheLine: true)
        try await read(pair.mac, to: "b", at: 310)
        try await pair.settle()
        #expect(positionRecords(pair) == ["post:a", "post:b"])

        try await pair.phone.insert([article("newer", at: 1_500)])
        let screen = pair.phone.timelineOnScreen(viewID: SavedView.allID)
        screen.show(downTo: t0 + 1_500)
        try await pair.phone.insert(posts(fetchedAt: 5_000), belowTheLine: true)
        screen.close()

        // Check the first display, before another round trip to the Mac.
        let rows = try await pair.phone.rows()
        #expect(rows.map(\.sortDate) == [t0 + 300, t0 + 310, t0 + 1_500])
        let marker = try #require(try await pair.phone.lastReadMarker(viewID: SavedView.allID))
        #expect(marker.sortDate == t0 + 310)
        #expect(ReadingPosition.firstRow(after: marker, in: rows) == 2)
        for row in rows where row.mergeKey.hasPrefix("post:") {
            #expect(row.firstArrivedAt == t0 + 366)
            #expect(row.receivedAt == nil)
            #expect(try await pair.phone.rowHistory(mergeKey: row.mergeKey).events.first?.how == .iCloud)
        }
        #expect(try await pair.phone.pendingSyncChanges().filter { $0.type == .timelinePosition }.isEmpty)
    }

    /// An article a refresh stores at its own time costs one record, from
    /// the device that stored it first. The other device finds it waiting,
    /// places the row there and sends nothing.
    @Test func anArticleARefreshStoresAtItsOwnTimeGoesUpOnce() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss])
        try await pair.mac.insert([article("one", at: 10, fetchedAt: 60)], belowTheLine: true)
        try await pair.settle()
        #expect(positionRecords(pair) == ["https://example.com/one"])
        try await pair.phone.insert([article("one", at: 10, fetchedAt: 900)], belowTheLine: true)
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
        #expect(try await pair.phone.rows().map(\.sortDate) == [t0.addingTimeInterval(10)])
        #expect(try await pair.phone.rowHistory(mergeKey: "https://example.com/one").events.first?.how == .iCloud)
    }

    /// The report (#369). The Mac stored two articles at their own times,
    /// and the reader read past them there; the reading place names the
    /// later one. The phone slept. It woke, synced, and stored a post
    /// from a faster source that went onto its screen below both
    /// articles' times. Its refresh then stored the place's article, and
    /// after it the older one. Each went below the screen, then below the
    /// place, as unread rows, and moved to their own times seconds later,
    /// under the reader. With the Mac's positions waiting, each goes
    /// straight to where the Mac has it, and the phone sends nothing.
    @Test func articlesReadOnTheMacKeepTheirPlaceOnAPhoneThatFetchesThemLate() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss, mastodon])
        try await pair.settle()
        try await pair.mac.insert([post("a", at: 0)])
        try await pair.mac.insert([article("older", at: 300, fetchedAt: 400), article("place", at: 900, fetchedAt: 1_000)], belowTheLine: true)
        try await pair.mac.insert([post("b", at: 1_100), post("c", at: 1_200)])
        let macRows = try await pair.mac.rows()
        let place = try #require(macRows.first { $0.mergeKey == "https://example.com/place" })
        try await pair.mac.moveReadingPlace(viewID: SavedView.allID, to: (place.sortDate, place.mergeKey))
        try await read(pair.mac, to: "c", at: 1_200)
        try await pair.settle()

        try await pair.phone.insert([post("a", at: 0), post("b", at: 1_100, fetchedAt: 5_000), post("c", at: 1_200, fetchedAt: 5_000)])
        let screen = pair.phone.timelineOnScreen(viewID: SavedView.allID)
        screen.show(downTo: t0.addingTimeInterval(1_200))
        try await pair.phone.insert([article("place", at: 900, fetchedAt: 5_000)], belowTheLine: true)
        try await pair.phone.insert([article("older", at: 300, fetchedAt: 5_000)], belowTheLine: true)
        screen.close()

        let phoneRows = try await pair.phone.rows()
        #expect(phoneRows.map(\.mergeKey) == macRows.map(\.mergeKey))
        #expect(phoneRows.map(\.sortDate) == macRows.map(\.sortDate))
        #expect(try await pair.phone.pendingSyncChanges().filter { $0.type == .timelinePosition }.isEmpty)
        for key in ["https://example.com/place", "https://example.com/older"] {
            #expect(try await pair.phone.rowHistory(mergeKey: key).events.first?.how == .iCloud)
        }
    }
}

@Suite struct SyncedSettings {
    @Test func previewStartsOnWithoutPublishingAndTheLatestChoiceWinsOffline() async throws {
        let pair = try Pair(previewsPremium: true)
        try await pair.settle()
        for device in [pair.mac, pair.phone] {
            #expect(try await device.premiumEnabled())
            #expect(try await device.setting(InfluxStore.previewPremiumKey) == nil)
            #expect(try await device.pendingSyncChanges().isEmpty)
        }
        try await pair.phone.setPreviewPremium(false, at: t0)
        try await pair.settle()
        #expect(try await !pair.mac.premiumEnabled())
        try await pair.mac.setPreviewPremium(true, at: t0 + 10)
        try await pair.phone.setPreviewPremium(true, at: t0 + 20)
        try await pair.phone.setPreviewPremium(false, at: t0 + 30)
        try await pair.syncPhone()
        try await pair.settle()
        for device in [pair.mac, pair.phone] {
            #expect(try await !device.premiumEnabled())
            #expect(try await device.pendingSyncChanges().isEmpty)
        }
        try await pair.mac.setPreviewPremium(true, at: t0 + 40)
        try await pair.settle()
        #expect(try await pair.phone.premiumEnabled())
    }

    @Test func simultaneousPreviewChoicesSettleAndAnAccountChangeStartsFresh() async throws {
        let pair = try Pair(previewsPremium: true)
        try await pair.phone.setPreviewPremium(true, at: t0)
        try await pair.mac.setPreviewPremium(false, at: t0)
        try await pair.syncPhone()
        try await pair.settle()
        #expect(try await !pair.mac.premiumEnabled())
        #expect(try await !pair.phone.premiumEnabled())
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
        try pair.mac.blocking.resetSync(uploadingEverything: true, accountChanged: true)
        #expect(try await pair.mac.setting(InfluxStore.previewPremiumKey) == nil)
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
    }

    @Test func storeBuildIgnoresPreviewOnTheSameCloudAccount() async throws {
        let pair = try Pair(previewsPremium: true)
        let store = try InfluxStore.inMemory()
        let sync = SyncCoordinator(store: store, server: pair.server)
        try await pair.mac.setPreviewPremium(true, at: t0)
        try await pair.syncMac()
        try await sync.sync()
        #expect(try await store.setting(InfluxStore.previewPremiumKey) == nil)
        try await store.setPreviewPremium(false)
        #expect(try await store.pendingSyncChanges().isEmpty)
        try await pair.mac.setPreviewPremium(false, at: t0 + 10)
        try await pair.syncMac()
        try await sync.sync()
        #expect(try await store.setting(InfluxStore.previewPremiumKey) == nil)
        #expect(try await store.premiumEnabled())
    }

    @Test func clearingASettingSyncs() async throws {
        let pair = try Pair()
        try await pair.mac.setSetting("textSize", to: Data("large".utf8))
        try await pair.settle()
        #expect(try await pair.phone.setting("textSize") == Data("large".utf8))
        try await pair.mac.setSetting("textSize", to: nil)
        try await pair.settle()
        #expect(try await pair.phone.setting("textSize") == nil)
    }
}

@Suite struct SyncMechanics {
    @Test func aRecordTheServerForgotIsSentAgain() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss])
        try await pair.settle()
        // The server loses the row, and the device never hears that it did:
        // its next save of the record is rejected as unknown, and the record
        // has to go up again as new.
        pair.server.reset()
        _ = try await pair.server.fetchChanges(since: nil)
        var renamed = rss
        renamed.title = "Renamed"
        try await pair.mac.save(sources: [renamed])
        try await pair.syncMac()
        try await pair.syncMac()
        #expect(pair.server.records().filter { $0.type == .source }.count == 1)
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
    }

    @Test func aHandoffGetsIntoTheFirstBatchAheadOfOlderFeedChanges() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [rss, mastodon])
        try await store.moveReadingPlace(viewID: "all", to: (t0, "post:a"))
        let batch = try store.blocking.pendingBatch(limit: 1)
        #expect(batch.map(\.change.type) == [.readingPlace])
        #expect(batch.first?.record != nil)
        #expect(try store.blocking.pendingBatch(limit: 0).isEmpty)
    }

    @Test func interruptedReportKeepsTheReadingPlacePendingUntilTheWholeReportCommits() async throws {
        let store = try InfluxStore.inMemory()
        try await store.moveReadingPlace(viewID: "all", to: (t0, "post:here"))
        let outgoing = try #require(try store.blocking.pendingBatch(limit: 1).first?.record)
        let ack = SavedSyncRecord(name: outgoing.record.name, version: outgoing.version, systemFields: Data([1]))
        let unknown = UnknownSyncRecord(name: "Future.1", type: "Future", key: "1", payload: Data(), systemFields: Data())
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER interruptReport BEFORE INSERT ON unreadSyncRecord
                BEGIN SELECT RAISE(ABORT, 'interrupted report'); END
                """)
        }
        func deliver() throws -> SyncMergeResult {
            try store.blocking.applySyncReport(saved: [ack], deleted: [], missing: [], fetched: [],
                                               unknown: [unknown], removed: [])
        }
        #expect(throws: DatabaseError.self) { try deliver() }
        #expect(try store.blocking.pendingBatch(limit: 1).first?.record == outgoing)

        try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER interruptReport") }
        #expect(try deliver().unread == 1)
        #expect(try store.blocking.pendingBatch(limit: 1).isEmpty)
    }

    @Test func theBlockingBatchHoldsWhatTheAsyncCallsSend() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [rss, mastodon])
        let batch = try store.blocking.pendingBatch(limit: 10)
        #expect(batch.map(\.change) == (try await store.pendingSyncChanges()))
        for (change, record) in batch {
            #expect(record == (try await store.syncRecordToSend(named: change.name)))
        }
        #expect(try store.blocking.pendingBatch(limit: 1).count == 1)
    }

    // The CloudKit framework calls the store from Swift concurrency's pool
    // and waits there. More callers than the pool has threads must all
    // finish, which waiting on a task from each of them never did.
    @Test(.timeLimit(.minutes(1)))
    func blockingCallsFinishWithEveryPoolThreadWaiting() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [rss, mastodon])
        let callers = ProcessInfo.processInfo.activeProcessorCount * 4
        let finished = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<callers {
                group.addTask {
                    let batch = try store.blocking.pendingBatch(limit: 400)
                    _ = try store.blocking.mergeSyncRecords([])
                    return batch.count
                }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(finished == Array(repeating: 2, count: callers))
    }

    @Test func recordNamesAreTheSameOnEveryDeviceAndFitCloudKit() async throws {
        let long = String(repeating: "x", count: 2_000)
        let name = SyncRecord.name(type: .articleReadState, key: "https://example.com/\(long)")
        #expect(name == SyncRecord.name(type: .articleReadState, key: "https://example.com/\(long)"))
        #expect(name.count <= 255)
        #expect(name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." })
    }

    @Test func recordNamesAreTheDigestTheyClaim() {
        // Known-answer tests for the hash the names rest on.
        #expect(RecordNameHash.hex("".utf8) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(RecordNameHash.hex("abc".utf8) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(RecordNameHash.hex(String(repeating: "a", count: 1_000).utf8)
            == "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    @Test func markersDoNotBounceBetweenDevicesThatOrderRowsDifferently() async throws {
        // Two devices that placed the same rows in opposite orders, before
        // positions were agreed: each thinks its own marker is ahead.
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.phone.save(sources: [mastodon])
        try await pair.mac.insert([post("a", at: 10, fetchedAt: 10), post("b", at: 20, fetchedAt: 20)])
        try await pair.phone.insert([post("b", at: 20, fetchedAt: 5), post("a", at: 10, fetchedAt: 10)])
        let macRows = try await pair.mac.rows()
        let phoneRows = try await pair.phone.rows()
        _ = try await pair.mac.moveLastReadMarker(viewID: "all", to: (macRows[1].sortDate, macRows[1].mergeKey))
        _ = try await pair.phone.moveLastReadMarker(viewID: "all", to: (phoneRows[1].sortDate, phoneRows[1].mergeKey))
        try await pair.settle()
        try await pair.settle()
        // Both ended up with one marker, and neither has anything left to send.
        #expect(try await pair.mac.pendingSyncChanges().isEmpty)
        #expect(try await pair.phone.pendingSyncChanges().isEmpty)
        let macMarker = try await pair.mac.lastReadMarker(viewID: "all")?.mergeKey
        let phoneMarker = try await pair.phone.lastReadMarker(viewID: "all")?.mergeKey
        #expect(macMarker != nil)
        #expect(macMarker == phoneMarker)
    }

    @Test func prunedPositionsGoFromICloudToo() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.mac.insert([post("a", at: 10, fetchedAt: 600, sortDate: 500, boostedBy: "Ben")])
        try await pair.settle()
        #expect(pair.server.records().filter { $0.type == .timelinePosition }.count == 1)
        _ = try await pair.mac.prune(now: t0.addingTimeInterval(40 * 24 * 60 * 60))
        try await pair.settle()
        #expect(pair.server.records().filter { $0.type == .timelinePosition }.isEmpty)
    }
}

@Suite struct SyncedViewsAndFilters {
    @Test func theLaterViewEditWins() async throws {
        let pair = try Pair()
        try await pair.mac.save(view: SavedView(id: "news", name: "News", sourceIDs: [], sortIndex: 0))
        try await pair.settle()
        try await pair.mac.updateView(id: "news", at: Date().addingTimeInterval(60)) { $0.name = "Mac's name" }
        try await pair.phone.updateView(id: "news", at: Date().addingTimeInterval(120)) { $0.name = "Phone's name" }
        try await pair.settle()
        #expect(try await pair.mac.savedViews().map(\.name) == ["Phone's name"])
        #expect(try await pair.phone.savedViews().map(\.name) == ["Phone's name"])
    }

    @Test func deletingAViewDeletesItsFiltersAndMarkerEverywhere() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.phone.save(sources: [mastodon])
        try await pair.mac.insert([post("a", at: 10)])
        try await pair.phone.insert([post("a", at: 10)])
        try await pair.mac.save(view: SavedView(id: "social", name: "Social", sourceIDs: [mastodon.id], sortIndex: 0))
        try await pair.mac.save(filter: ContentFilter(id: "f", pattern: "spoiler", match: .keyword, viewID: "social"))
        let row = try await pair.mac.rows()[0]
        _ = try await pair.mac.moveLastReadMarker(viewID: "social", to: (row.sortDate, row.mergeKey))
        try await pair.mac.moveReadingPlace(viewID: "social", to: (row.sortDate, row.mergeKey))
        try await pair.settle()
        #expect(try await pair.phone.readingPlace(viewID: "social") != nil)
        #expect(try await pair.phone.filters().map(\.id) == ["f"])
        #expect(try await pair.phone.lastReadMarker(viewID: "social") != nil)

        try await pair.mac.deleteView(id: "social")
        try await pair.settle()
        #expect(try await pair.phone.savedViews().isEmpty)
        #expect(try await pair.phone.filters().isEmpty)
        #expect(try await pair.phone.lastReadMarker(viewID: "social") == nil)
        #expect(try await pair.phone.readingPlace(viewID: "social") == nil)
        // Only the source is left, besides the view's and filter's tombstones.
        let left = pair.server.records().filter { SyncCoding.decode(SyncTombstone.self, from: $0.payload) == nil }
        #expect(left.map(\.type) == [.source])
        #expect(pair.server.records().filter { $0.type == .lastReadMarker }.isEmpty)
        #expect(pair.server.records().filter { $0.type == .readingPlace }.isEmpty)
    }

    @Test func aFilterAddedOnOneDeviceHidesPostsOnTheOther() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.phone.save(sources: [mastodon])
        try await pair.phone.insert([post("a", at: 10), post("b", at: 20)])
        try await pair.mac.save(filter: ContentFilter(id: "f", pattern: "Post a", match: .keyword))
        try await pair.settle()
        #expect(try await pair.phone.rows(inView: SavedView.allID).map(\.mergeKey) == ["post:b"])
    }
}

/// Sync starts over when iCloud loses the zone, the account changes, or the
/// engine has no saved state. Everything here goes up again, each thing
/// with when it last changed, so an old copy never beats a newer one.
@Suite struct SyncStartingOver {
    private func renamed(_ title: String) -> Source {
        var source = rss
        source.title = title
        return source
    }

    @Test func everythingIsQueuedWithWhenItLastChanged() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [rss], at: t0)
        try await store.resetSync(uploadingEverything: true, at: t0.addingTimeInterval(1_000))
        let change = try #require(try await store.pendingSyncChanges().first { $0.type == .source })
        let record = try #require(try await store.syncRecordToSend(named: change.name))
        #expect(record.systemFields == nil)
        #expect(SyncCoding.decode(SourcePayload.self, from: record.record.payload)?.modifiedAt == t0)
        #expect(try await store.syncJournal().last?.message.contains("each with when it last changed") == true)
    }

    @Test func aCopyThatMissedAChangeDoesNotBeatIt() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss], at: t0)
        try await pair.settle()
        try await pair.mac.save(sources: [renamed("Renamed")], at: t0.addingTimeInterval(100))
        try await pair.syncMac()
        // The phone hasn't heard of the new name when it starts over.
        try await pair.phone.resetSync(uploadingEverything: true, at: t0.addingTimeInterval(1_000))
        try await pair.settle()
        #expect(try await pair.phone.sources().map(\.title) == ["Renamed"])
        #expect(try await pair.mac.sources().map(\.title) == ["Renamed"])
    }

    @Test func aChangeMadeHereSinceStillWins() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss], at: t0)
        try await pair.settle()
        try await pair.mac.save(sources: [renamed("Mac")], at: t0.addingTimeInterval(100))
        try await pair.syncMac()
        try await pair.phone.save(sources: [renamed("Phone")], at: t0.addingTimeInterval(200))
        try await pair.phone.resetSync(uploadingEverything: true, at: t0.addingTimeInterval(1_000))
        try await pair.settle()
        #expect(try await pair.phone.sources().map(\.title) == ["Phone"])
        #expect(try await pair.mac.sources().map(\.title) == ["Phone"])
    }

    @Test func aSourceDeletedElsewhereDoesNotComeBack() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss], at: t0)
        try await pair.settle()
        try await pair.mac.delete(sourceID: rss.id, at: t0.addingTimeInterval(100))
        try await pair.syncMac()
        try await pair.phone.resetSync(uploadingEverything: true, at: t0.addingTimeInterval(1_000))
        try await pair.settle()
        #expect(try await pair.phone.sources().isEmpty)
        #expect(try await pair.mac.sources().isEmpty)
    }

    /// iCloud lost everything, the deletion with it. The device that
    /// deleted the source sends the deletion again, so the other device's
    /// copy doesn't bring the source back.
    @Test func aDeletionGoesUpAgainWhenICloudLostIt() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [rss], at: t0)
        try await pair.settle()
        try await pair.mac.delete(sourceID: rss.id, at: t0.addingTimeInterval(100))
        try await pair.syncMac()
        pair.server.reset()
        // The phone hears that iCloud started over and sends its copy.
        try await pair.syncPhone()
        #expect(pair.server.records().map(\.type) == [.source])
        try await pair.mac.resetSync(uploadingEverything: true, at: t0.addingTimeInterval(1_000))
        try await pair.settle()
        #expect(try await pair.mac.sources().isEmpty)
        #expect(try await pair.phone.sources().isEmpty)
    }

    /// A device that doesn't know when a thing last changed doesn't claim
    /// it changed now.
    @Test func aThingOfUnknownAgeLosesToICloudsCopy() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [renamed("Mac")], at: t0)
        try await pair.syncMac()
        try await pair.phone.save(sources: [renamed("Phone")], at: t0.addingTimeInterval(500))
        // Forgets everything it knew of sync, the times with it.
        try await pair.phone.resetSync(uploadingEverything: false)
        try await pair.phone.resetSync(uploadingEverything: true, at: t0.addingTimeInterval(1_000))
        try await pair.settle()
        #expect(try await pair.phone.sources().map(\.title) == ["Mac"])
        #expect(try await pair.mac.sources().map(\.title) == ["Mac"])
    }

    /// The reading place of a device nobody moved is still the one it and
    /// iCloud both had, so a move back made elsewhere stands over it.
    @Test func aPlaceNobodyMovedHereDoesNotUndoAMoveBackMadeElsewhere() async throws {
        let pair = try Pair()
        try await pair.mac.save(sources: [mastodon])
        try await pair.phone.save(sources: [mastodon])
        let items = [post("a", at: 10), post("b", at: 20), post("c", at: 30)]
        try await pair.mac.insert(items)
        try await pair.phone.insert(items)
        let rows = try await pair.mac.rows()
        try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[2].sortDate, rows[2].mergeKey))
        try await pair.settle()
        let shared = try #require(try await pair.mac.readingPlace(viewID: "all"))
        try await pair.mac.moveReadingPlace(viewID: "all", to: (rows[0].sortDate, rows[0].mergeKey), knowing: .seen(shared.identity))
        try await pair.syncMac()

        try await pair.phone.resetSync(uploadingEverything: true)
        try await pair.settle()
        #expect(try await pair.phone.readingPlace(viewID: "all")?.identity == ReadingPlace.Identity(move: 2, mergeKey: "post:a", sortDate: rows[0].sortDate))
        #expect(try await pair.mac.readingPlace(viewID: "all")?.identity == ReadingPlace.Identity(move: 2, mergeKey: "post:a", sortDate: rows[0].sortDate))
    }
}

@Suite struct PendingSyncLookups {
    @Test func emptyOutboxUsesItsIndexAndAllVersionsStillCount() async throws {
        let store = try InfluxStore.inMemory()
        try await store.writer.write { db in
            var statement = ""
            db.trace { event in
                if case let .statement(query) = event, query.sql.contains("unreadSyncRecord") { statement = query.sql }
            }
            _ = try SyncLog.pending(db)
            db.trace(nil)
            let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + statement,
                                        arguments: StatementArguments(Array(repeating: 0, count: statement.filter { $0 == "?" }.count)))
            #expect(plan.contains { ($0["detail"] as String).contains("syncRecord_on_pending") })
            for version in [Int64.min, 0, 1] {
                let key = String(version)
                try SyncRecordState(recordName: key, type: .source, key: key, modifiedAt: t0,
                                    systemFields: nil, pending: version, isDeleted: false).insert(db)
            }
            #expect(try SyncLog.pending(db).map(\.name) == [String(Int64.min), "0", "1"])
        }
    }
}
