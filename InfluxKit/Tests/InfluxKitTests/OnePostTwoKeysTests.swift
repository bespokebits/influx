import Foundation
import GRDB
import Testing
@testable import InfluxKit

// One post can have a different merge key on each of the reader's devices:
// the copy stored first names the row (ADR 0014), and a rich feed's copy
// and the post's own service's can come in either order. What one device
// says of the row under its key must still reach the row on the other
// (influx-dev#535).

private let canonical = "urn:uuid:0193a1b2-0000-7000-8000-000000000030"
private let richKey = "sammy-post:example.com:\(canonical)"
private let nativeKey = "https://posts.example.com/authors/ada/posts/1001"
private let mastodon = MastodonMapper.homeSource(accountID: "@reader@example.social", colorIndex: 2)
private let rich = RichFixtures.source(.post)
/// A whole second, as the seconds in a post's own time are, within the
/// time history keeps.
private let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 9 * 3600)
private let published = start + 3600

private func post(_ source: Source, key: String, id: String, at date: Date = published, fetched: Date) -> Item {
    Item(sourceID: source.id, remoteID: id, kind: .post, mergeKey: key, authorName: "Ada", authorHandle: "@ada",
         body: "A post", publishedAt: date, fetchedAt: fetched)
}

private func richCopy(fetched: Date) -> Item { post(rich, key: richKey, id: "urn:uuid:7bba3b0c-45df-8386-8c67-1dafda0e9042", fetched: fetched) }
private func nativeCopy(fetched: Date) -> Item { post(mastodon, key: nativeKey, id: "1001", fetched: fetched) }
private func filler(_ name: String, at date: Date, fetched: Date? = nil) -> Item {
    post(mastodon, key: "https://posts.example.com/authors/ada/posts/\(name)", id: name, at: date, fetched: fetched ?? date)
}
/// What the rich feed says its post is: its canonical ID and the native
/// copy's legacy identity.
private var identities: [String: [String]] { [richKey: [canonical, LegacyPostIdentity.alias(of: nativeKey)!]] }

/// Two devices of one reader, joined by a places server.
private struct Pair {
    let cloud = FakePlaceServer()
    let mac: InfluxStore
    let phone: InfluxStore
    let macPlaces: SyncServicePlaces
    let phonePlaces: SyncServicePlaces

    init() async throws {
        mac = try InfluxStore.inMemory()
        phone = try InfluxStore.inMemory()
        for store in [mac, phone] { try await store.save(sources: [mastodon, rich]) }
        macPlaces = SyncServicePlaces(store: mac, client: cloud.client(FakeSyncSessions()), keys: .test())
        phonePlaces = SyncServicePlaces(store: phone, client: cloud.client(FakeSyncSessions()), keys: .test())
        try await macPlaces.sync()
        try await phonePlaces.sync()
        // Both start from the same post.
        for store in [mac, phone] { try await store.insert([filler("900", at: start)]) }
    }

    /// The Mac takes the post in time from `first`, then the other copy,
    /// and reads on past it.
    func readOnMac(_ first: Item, then second: Item) async throws {
        try await mac.insert([first], identities: identities, belowTheLine: true)
        try await mac.insert([second], identities: identities, belowTheLine: true)
        let last = filler("902", at: published + 7200)
        try await mac.insert([last], belowTheLine: true)
        #expect(try await mac.moveLastReadMarker(viewID: SavedView.allID, to: (last.publishedAt, last.mergeKey),
                                                 passedPosts: [first.mergeKey, last.mergeKey]))
        try await macPlaces.sync()
    }

    /// The posts the phone's reader still has ahead of them.
    func unreadOnPhone() async throws -> [String] {
        let rows = try await phone.rows()
        let marker = try #require(try await phone.lastReadMarker(viewID: SavedView.allID))
        guard let first = ReadingPosition.firstRow(after: marker, in: rows) else { return [] }
        return rows[first...].map(\.mergeKey)
    }
}

@Suite struct OnePostTwoKeys {
    /// The report: the Mac filed the post under its rich copy, which came
    /// first there. The phone woke hours later, stored the Mastodon copy
    /// first, and held a post the reader had read below its screen.
    @Test func aPostReadOnTheMacIsNotUnreadOnThePhoneUnderItsOtherKey() async throws {
        let pair = try await Pair()
        try await pair.readOnMac(richCopy(fetched: published + 240), then: nativeCopy(fetched: published + 5600))
        try await pair.phonePlaces.sync()

        let woke = published + 8 * 3600
        try await pair.phone.insert([filler("902", at: published + 7200, fetched: woke), nativeCopy(fetched: woke)], belowTheLine: true)
        try await pair.phone.insert([richCopy(fetched: woke)], identities: identities, belowTheLine: true)

        let rows = try await pair.phone.rows()
        let row = try #require(rows.first { $0.mergeKey == nativeKey })
        #expect(rows.filter { [nativeKey, richKey].contains($0.mergeKey) }.count == 1)
        #expect(row.sortDate == published)
        #expect(try await pair.unreadOnPhone() == [])
    }

    /// The other way round: Mastodon came first on the Mac, the rich feed
    /// on the phone.
    @Test func aPostReadUnderItsNativeKeyIsNotUnreadUnderItsRichKey() async throws {
        let pair = try await Pair()
        try await pair.readOnMac(nativeCopy(fetched: published + 240), then: richCopy(fetched: published + 5600))
        try await pair.phonePlaces.sync()

        let woke = published + 8 * 3600
        try await pair.phone.insert([filler("902", at: published + 7200, fetched: woke)], belowTheLine: true)
        try await pair.phone.insert([richCopy(fetched: woke)], identities: identities, belowTheLine: true)
        try await pair.phone.insert([nativeCopy(fetched: woke)], identities: identities, belowTheLine: true)

        #expect(try await pair.phone.rows().first { $0.mergeKey == richKey }?.sortDate == published)
        #expect(try await pair.unreadOnPhone() == [])
    }

    /// The position can also come after the phone has both copies.
    @Test func aPositionThatArrivesLaterMovesTheRowHeldUnderTheOtherKey() async throws {
        let pair = try await Pair()
        try await pair.readOnMac(richCopy(fetched: published + 240), then: nativeCopy(fetched: published + 5600))

        let woke = published + 8 * 3600
        let last = filler("902", at: published + 7200, fetched: woke)
        try await pair.phone.insert([last])
        _ = try await pair.phone.moveLastReadMarker(viewID: SavedView.allID, to: (last.publishedAt, last.mergeKey))
        try await pair.phone.insert([nativeCopy(fetched: woke)], belowTheLine: true)
        try await pair.phone.insert([richCopy(fetched: woke)], identities: identities, belowTheLine: true)
        #expect(try await pair.unreadOnPhone() == [nativeKey])

        try await pair.phonePlaces.sync()
        #expect(try await pair.phone.rows().first { $0.mergeKey == nativeKey }?.sortDate == published)
        #expect(try await pair.unreadOnPhone() == [])
    }

    /// The phone's own later claim, under its key, never moves the Mac's
    /// row, and the two devices stop sending.
    @Test func theLaterClaimUnderTheOtherKeyLosesAndTheDevicesSettle() async throws {
        let pair = try await Pair()
        try await pair.readOnMac(richCopy(fetched: published + 240), then: nativeCopy(fetched: published + 5600))
        try await pair.phonePlaces.sync()
        let woke = published + 8 * 3600
        try await pair.phone.insert([filler("902", at: published + 7200, fetched: woke), nativeCopy(fetched: woke)], belowTheLine: true)
        try await pair.phone.insert([richCopy(fetched: woke)], identities: identities, belowTheLine: true)
        for _ in 0..<3 {
            try await pair.phonePlaces.sync()
            try await pair.macPlaces.sync()
        }
        let writes = pair.cloud.puts
        try await pair.phonePlaces.sync()
        try await pair.macPlaces.sync()
        #expect(pair.cloud.puts == writes)
        #expect(try await pair.mac.rows().first { $0.mergeKey == richKey }?.sortDate == published)
        #expect(try await pair.phone.rows().first { $0.mergeKey == nativeKey }?.sortDate == published)
    }

    /// The Mac stopped on the post itself: its marker names a key the
    /// phone files the post under as another.
    @Test func aMarkerOnTheOtherKeyCountsOnTheRowHere() async throws {
        let pair = try await Pair()
        try await pair.mac.insert([richCopy(fetched: published + 240)], identities: identities, belowTheLine: true)
        _ = try await pair.mac.moveLastReadMarker(viewID: SavedView.allID, to: (published, richKey), passedPosts: [richKey])
        try await pair.macPlaces.sync()
        try await pair.phonePlaces.sync()

        let woke = published + 8 * 3600
        let unread = filler("902", at: published + 7200, fetched: woke)
        try await pair.phone.insert([nativeCopy(fetched: woke), unread], belowTheLine: true)
        try await pair.phone.insert([richCopy(fetched: woke)], identities: identities, belowTheLine: true)
        #expect(try await pair.phone.lastReadMarker(viewID: SavedView.allID)?.mergeKey == nativeKey)
        #expect(try await pair.unreadOnPhone() == [unread.mergeKey])
    }

    /// A post the reader has on no other device still goes below what they
    /// have read, whichever copy comes first.
    @Test func aPostNoOtherDeviceHadStaysBelowTheLine() async throws {
        let pair = try await Pair()
        let woke = published + 8 * 3600
        let last = filler("902", at: published + 7200, fetched: woke)
        try await pair.phone.insert([last])
        _ = try await pair.phone.moveLastReadMarker(viewID: SavedView.allID, to: (last.publishedAt, last.mergeKey))
        try await pair.phone.insert([nativeCopy(fetched: woke)], belowTheLine: true)
        try await pair.phone.insert([richCopy(fetched: woke)], identities: identities, belowTheLine: true)
        #expect(try await pair.unreadOnPhone() == [nativeKey])
    }

    /// Without Influx Premium, the same through iCloud's position record.
    @Test func aPositionFromICloudReachesTheRowUnderItsOtherKey() async throws {
        let phone = try InfluxStore.inMemory()
        try await phone.save(sources: [mastodon, rich])
        let woke = published + 8 * 3600
        let last = filler("902", at: published + 7200, fetched: woke)
        try await phone.insert([last])
        _ = try await phone.moveLastReadMarker(viewID: SavedView.allID, to: (last.publishedAt, last.mergeKey))
        let claim = TimelinePositionPayload(mergeKey: richKey, sortDate: published, placedAt: published + 240)
        let record = SyncRecord(type: .timelinePosition, key: richKey, payload: try SyncCoding.encode(claim, for: .timelinePosition))
        _ = try await phone.mergeSyncRecords([FetchedSyncRecord(record: record, systemFields: Data("tag".utf8))], deletions: [], at: woke)
        try await phone.insert([nativeCopy(fetched: woke)], belowTheLine: true)
        try await phone.insert([richCopy(fetched: woke)], identities: identities, belowTheLine: true)
        let row = try #require(try await phone.rows().first { $0.mergeKey == nativeKey })
        #expect(row.sortDate == published)
        // It goes up as this row's own claim, as placed when the other
        // device placed it, and never under the other device's key.
        let sent = try phone.blocking.pendingBatch(limit: 100).compactMap(\.record?.record).filter { $0.type == .timelinePosition }
        let own = try #require(sent.first { $0.key == nativeKey })
        #expect(SyncCoding.decode(TimelinePositionPayload.self, from: own.payload)?.placedAt == published + 240)
        #expect(!sent.contains { $0.key == richKey })
    }

    /// The phone's reader read the late row before the rich copy came. The
    /// row goes back to its own time, and what they have read stays read.
    @Test func aRowThatMovesBackLeavesTheReaderWhereTheyWere() async throws {
        let pair = try await Pair()
        try await pair.readOnMac(richCopy(fetched: published + 240), then: nativeCopy(fetched: published + 5600))
        try await pair.mac.insert([filler("901", at: published + 3600)])
        try await pair.phonePlaces.sync()
        let woke = published + 8 * 3600
        let between = filler("901", at: published + 3600, fetched: woke), last = filler("902", at: published + 7200, fetched: woke)
        try await pair.phone.insert([between, last])
        try await pair.phone.insert([nativeCopy(fetched: woke)], belowTheLine: true)
        let late = try #require(try await pair.phone.rows().last)
        #expect(late.mergeKey == nativeKey)
        _ = try await pair.phone.moveLastReadMarker(viewID: SavedView.allID, to: (late.sortDate, nativeKey), passedPosts: [nativeKey])
        try await pair.phone.insert([richCopy(fetched: woke)], identities: identities, belowTheLine: true)
        #expect(try await pair.phone.rows().first { $0.mergeKey == nativeKey }?.sortDate == published)
        #expect(try await pair.phone.lastReadMarker(viewID: SavedView.allID)?.mergeKey == last.mergeKey)
        #expect(try await pair.unreadOnPhone() == [])
    }

    /// The phone has only the Mastodon copy, held late, and its marker is
    /// on it. The Mac, which has the post hours earlier, keeps its place.
    @Test func aMarkerOnTheLateRowDoesNotTakeTheOtherDeviceBack() async throws {
        let pair = try await Pair()
        try await pair.readOnMac(richCopy(fetched: published + 240), then: nativeCopy(fetched: published + 5600))
        let before = try #require(try await pair.mac.lastReadMarker(viewID: SavedView.allID))
        try await pair.phonePlaces.sync()
        let woke = published + 8 * 3600
        try await pair.phone.insert([filler("902", at: published + 7200, fetched: woke)], belowTheLine: true)
        try await pair.phone.insert([nativeCopy(fetched: woke)], belowTheLine: true)
        let late = try #require(try await pair.phone.rows().last)
        #expect(late.mergeKey == nativeKey)
        _ = try await pair.phone.moveLastReadMarker(viewID: SavedView.allID, to: (late.sortDate, nativeKey), passedPosts: [nativeKey])
        for _ in 0..<3 {
            try await pair.phonePlaces.sync()
            try await pair.macPlaces.sync()
        }
        #expect(try await pair.mac.lastReadMarker(viewID: SavedView.allID)?.mergeKey == before.mergeKey)
        #expect(try await pair.mac.lastReadMarker(viewID: SavedView.allID)?.sortDate == before.sortDate)
        let writes = pair.cloud.puts
        try await pair.phonePlaces.sync()
        try await pair.macPlaces.sync()
        #expect(pair.cloud.puts == writes)
    }
}
