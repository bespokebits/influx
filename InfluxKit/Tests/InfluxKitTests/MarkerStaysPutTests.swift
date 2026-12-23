import Foundation
import GRDB
import Testing
@testable import InfluxKit

// Two devices can hold the same rows in different places until their
// positions are agreed: one that fetched them late holds them directly
// below what the reader had read (ADR 0041), one that fetched them in time
// has them at their own dates, days earlier. What one says of such a row
// must not make the rows the reader has passed on the other unread again
// (influx-dev#537).

private let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 5 * 24 * 3600)
private let day: TimeInterval = 24 * 3600
private let source = Source(id: "mastodon:@reader@example.social:home", kind: .mastodonHome, accountID: "@reader@example.social",
                            title: "Mastodon", colorIndex: 1)

private func post(_ id: String, at date: Date, fetched: Date? = nil) -> Item {
    Item(sourceID: source.id, remoteID: id, kind: .post, mergeKey: "post:\(id)", authorName: "Ada", authorHandle: "@ada",
         body: "Post \(id)", publishedAt: date, fetchedAt: fetched ?? date)
}

/// The rows of an ordinary few days, which both devices have in time.
private let days = [post("mon", at: start), post("tue", at: start + day), post("wed", at: start + 2 * day), post("thu", at: start + 3 * day)]
/// Posts dated just after Monday's.
private let early = [post("x", at: start + 600), post("y", at: start + 700)]
/// When the Mac fetches them: after the reader is through Thursday.
private let lateFetch = start + 3 * day + 3600

private func read(_ store: InfluxStore, to id: String, at now: Date = lateFetch) async throws {
    let row = try #require(try await store.rows().first { $0.mergeKey == "post:\(id)" })
    #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (row.sortDate, row.mergeKey), at: now, passedPosts: [row.mergeKey]))
}

/// The rows after the reader's marker.
private func unread(_ store: InfluxStore) async throws -> [String] {
    let marker = try #require(try await store.lastReadMarker(viewID: SavedView.allID))
    return try await store.rows().filter { ReadingPosition.isAfter($0, marker) }.map(\.mergeKey)
}

private func markerKey(_ store: InfluxStore) async throws -> String? {
    try await store.lastReadMarker(viewID: SavedView.allID)?.mergeKey
}

private func marker(on id: String, at date: Date, tag: String = "1") throws -> FetchedSyncRecord {
    let payload = LastReadMarkerPayload(viewID: SavedView.allID, mergeKey: "post:\(id)", sortDate: date, updatedAt: lateFetch)
    return FetchedSyncRecord(record: SyncRecord(type: .lastReadMarker, key: SavedView.allID, payload: try SyncCoding.encode(payload, for: .lastReadMarker)),
                             systemFields: Data(tag.utf8))
}

private func position(of id: String, at date: Date, placed: Date) throws -> FetchedSyncRecord {
    let payload = TimelinePositionPayload(mergeKey: "post:\(id)", sortDate: date, placedAt: placed)
    return FetchedSyncRecord(record: SyncRecord(type: .timelinePosition, key: payload.mergeKey, payload: try SyncCoding.encode(payload, for: .timelinePosition)),
                             systemFields: Data("1".utf8))
}

/// A device that has read through Thursday.
private func caughtUp(_ items: [Item]) async throws -> InfluxStore {
    let store = try InfluxStore.inMemory()
    try await store.save(sources: [source])
    try await store.insert(items)
    try await read(store, to: "thu")
    let sent = try await store.pendingSyncChanges()
    for change in sent {
        guard let record = try await store.syncRecordToSend(named: change.name) else { continue }
        try await store.didSaveSyncRecords([SavedSyncRecord(name: change.name, version: record.version, systemFields: Data("0".utf8))])
    }
    #expect(try await store.pendingSyncChanges().isEmpty)
    return store
}

@Suite struct MarkerStaysPut {
    /// The report: the reader read on to a post the Mac held below
    /// Thursday's. The phone had that post at its own date, on Monday, and
    /// its marker went there.
    @Test func aMarkerOnARowThatSitsEarlierHereDoesNotTakeTheReaderBack() async throws {
        let phone = try await caughtUp(days + early)
        _ = try await phone.mergeSyncRecords([marker(on: "x", at: start + 3 * day + 0.001)])
        #expect(try await unread(phone) == [])
        #expect(try await markerKey(phone) == "post:thu")
        // The sender is ahead in its own order, so only it speaks.
        #expect(try await phone.pendingSyncChanges().isEmpty)
    }

    /// The same marker counts on its row once the row is where the sender
    /// has it.
    @Test func theMarkerCountsOnceItsRowsPositionIsAgreed() async throws {
        let phone = try await caughtUp(days + [post("x", at: start + 600, fetched: lateFetch + 60)])
        let held = start + 3 * day + 0.001
        _ = try await phone.mergeSyncRecords([marker(on: "x", at: held)])
        #expect(try await markerKey(phone) == "post:thu")
        _ = try await phone.mergeSyncRecords([position(of: "x", at: held, placed: lateFetch)])
        #expect(try await phone.rows().last?.mergeKey == "post:x")
        #expect(try await markerKey(phone) == "post:x")
        #expect(try await unread(phone) == [])
        #expect(try await phone.pendingSyncChanges().isEmpty)
    }

    /// The other half, on the Mac: the reader is on the row it held late,
    /// and the phone's earlier claim takes the row back to Monday.
    @Test func aRowThatGoesBackLeavesItsMarkerWhereTheReaderWas() async throws {
        let mac = try await caughtUp(days)
        try await mac.insert(early.map { var late = $0; late.fetchedAt = lateFetch; return late }, belowTheLine: true)
        #expect(try await unread(mac) == ["post:x", "post:y"])
        try await read(mac, to: "y")
        _ = try await mac.mergeSyncRecords([
            position(of: "x", at: start + 600, placed: start + 600),
            position(of: "y", at: start + 700, placed: start + 700),
        ])
        #expect(try await mac.rows().prefix(3).map(\.mergeKey) == ["post:mon", "post:x", "post:y"])
        #expect(try await unread(mac) == [])
        #expect(try await markerKey(mac) == "post:thu")
        #expect(try await mac.pendingSyncChanges().contains { $0.type == .lastReadMarker })
    }

    /// A row that goes back past no other takes its marker with it.
    @Test func aMarkerStaysOnARowThatPassesNoOther() async throws {
        let store = try await caughtUp(days)
        _ = try await store.mergeSyncRecords([position(of: "thu", at: start + 3 * day - 60, placed: start)])
        #expect(try await markerKey(store) == "post:thu")
        #expect(try await store.lastReadMarker(viewID: SavedView.allID)?.sortDate == start + 3 * day - 60)
        #expect(try await store.pendingSyncChanges().isEmpty)
    }

    /// Both devices, through each carrier, in either order: nothing is
    /// unread again on either at any step, and they stop sending.
    @Test(arguments: [false, true], [false, true])
    func theDevicesSettleWithNothingUnreadAgain(throughInfluxCloud: Bool, phoneFirst: Bool) async throws {
        let mac = try InfluxStore.inMemory(), phone = try InfluxStore.inMemory()
        let cloud = FakePlaceServer(), iCloud = InMemorySyncServer()
        for store in [mac, phone] { try await store.save(sources: [source], at: start) }
        let macSync = SyncCoordinator(store: mac, server: iCloud), phoneSync = SyncCoordinator(store: phone, server: iCloud)
        let macPlaces = SyncServicePlaces(store: mac, client: cloud.client(FakeSyncSessions()), keys: .test())
        let phonePlaces = SyncServicePlaces(store: phone, client: cloud.client(FakeSyncSessions()), keys: .test())
        func sync(_ onMac: Bool) async throws {
            if throughInfluxCloud {
                try await (onMac ? macPlaces : phonePlaces).sync()
            } else {
                try await (onMac ? macSync : phoneSync).sync()
            }
        }
        try await sync(true)
        try await sync(false)

        try await mac.insert(days)
        try await phone.insert(days + early)
        try await read(mac, to: "thu", at: start + 3 * day)
        try await read(phone, to: "thu", at: start + 3 * day)
        try await mac.insert(early.map { var late = $0; late.fetchedAt = lateFetch; return late }, belowTheLine: true)
        try await read(mac, to: "y")
        #expect(try await unread(mac) == [])
        #expect(try await unread(phone) == [])

        for _ in 0..<4 {
            for onMac in phoneFirst ? [false, true] : [true, false] {
                try await sync(onMac)
                #expect(try await unread(mac) == [])
                #expect(try await unread(phone) == [])
            }
        }
        let puts = cloud.puts
        try await sync(true)
        try await sync(false)
        #expect(cloud.puts == puts)
        if !throughInfluxCloud {
            #expect(try await mac.pendingSyncChanges().isEmpty)
            #expect(try await phone.pendingSyncChanges().isEmpty)
        }
        #expect(try await mac.rows().map(\.mergeKey) == phone.rows().map(\.mergeKey))
    }
}
