import Foundation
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

private func post(_ id: String, at date: Date, fetched: Date? = nil, sourceID: String = source.id) -> Item {
    Item(sourceID: sourceID, remoteID: id, kind: .post, mergeKey: "post:\(id)", authorName: "Ada", authorHandle: "@ada",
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

private func marker(on id: String, at date: Date, inView viewID: String = SavedView.allID) throws -> FetchedSyncRecord {
    let payload = LastReadMarkerPayload(viewID: viewID, mergeKey: "post:\(id)", sortDate: date, updatedAt: lateFetch)
    return FetchedSyncRecord(record: SyncRecord(type: .lastReadMarker, key: viewID, payload: try SyncCoding.encode(payload, for: .lastReadMarker)),
                             systemFields: Data("1".utf8))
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
    @Test(arguments: [true, false])
    func aLateMondayReceiptKeepsTuesdayQueuedWhileThursdayIsMissing(historyFirst: Bool) async throws {
        let store = try InfluxStore.inMemory()
        let view = SavedView.allID
        try await store.save(sources: [source])
        try await store.insert(Array(days.prefix(3)))
        for change in try await store.pendingSyncChanges() {
            let sent = try #require(try await store.syncRecordToSend(named: change.name))
            try await store.didSaveSyncRecords([SavedSyncRecord(name: change.name, version: sent.version, systemFields: Data())])
        }
        try await store.startSyncServiceCarrier(server: "example", readerID: "reader", keyID: "key")
        try await store.moveLastReadMarker(viewID: view, to: (start, days[0].mergeKey), at: start)
        let name = SyncRecord.name(type: .lastReadMarker, key: view)
        let monday = try #require(try await store.syncRecordToSend(named: name))
        let entry = TimelineHistory.Entry(key: days[1].mergeKey, position: days[1].publishedAt,
                                          first: days[1].fetchedAt, passed: [view])
        let record = SyncRecord(type: .timelinePosition, key: TimelineHistory.bucket(entry.key),
                                payload: try TimelineHistory.packed([entry]).payload)
        let history = FetchedSyncRecord(record: record, systemFields: Data("history".utf8))
        let thursday = try marker(on: "thu", at: days[3].publishedAt)
        for (index, incoming) in (historyFirst ? [history, thursday] : [thursday, history]).enumerated() {
            _ = try await store.mergeSyncServiceRecords([incoming], deletions: [], cursor: String(index), at: lateFetch)
        }
        #expect(try await markerKey(store) == "post:tue")
        let tag = Data("monday".utf8)
        try await store.didSaveSyncRecords([SavedSyncRecord(name: name, version: monday.version, systemFields: tag)])
        let tuesday = try #require(try await store.syncRecordToSend(named: name))
        #expect(tuesday.systemFields == tag)
        #expect(tuesday.version != monday.version)
        #expect(SyncCoding.decode(LastReadMarkerPayload.self, from: tuesday.record.payload)?.mergeKey == "post:tue")
        let waiting = try await store.writer.read { db in try PendingLastReadMarker.fetchAll(db).map(\.mergeKey) }
        #expect(waiting == ["post:thu"])
        try await store.didSaveSyncRecords([SavedSyncRecord(name: name, version: tuesday.version, systemFields: Data("tuesday".utf8))])
        let service = try await store.syncServiceOutgoing()
        #expect(!service.saving.contains { $0.record.type == .lastReadMarker })
        let saved = service.saving.map { SavedSyncRecord(name: $0.record.name, version: $0.version, systemFields: Data("ok".utf8)) }
        _ = try await store.applySyncServiceAnswer(saved: saved, deleted: [], unknown: [], conflicts: [])
        #expect(try await store.pendingSyncChanges().isEmpty)
        #expect(try await store.syncServiceOutgoing().saving.isEmpty)
        #expect(try await store.syncServiceOutgoing().deleting.isEmpty)
        try await store.insert([days[3]])
        #expect(try await markerKey(store) == "post:thu")
    }

    @Test func anICloudMarkerUsesPassedPostsThatAlreadyArrivedThroughPremium() async throws {
        let phone = try InfluxStore.inMemory()
        try await phone.save(sources: [source])
        try await phone.insert(Array(days.prefix(3)))
        try await phone.startSyncServiceCarrier(server: "example", readerID: "reader", keyID: "key")
        let passed = TimelineHistory.Entry(key: days[1].mergeKey, position: days[1].publishedAt,
                                           first: days[1].fetchedAt, passed: [SavedView.allID])
        let history = SyncRecord(type: .timelinePosition, key: TimelineHistory.bucket(passed.key),
                                 payload: try TimelineHistory.packed([passed]).payload)
        _ = try await phone.mergeSyncServiceRecords([FetchedSyncRecord(record: history, systemFields: Data("first".utf8))],
                                                     deletions: [], cursor: "1", at: lateFetch)
        #expect(try await markerKey(phone) == nil)
        // Thursday's post isn't on the phone. Tuesday is known to have
        // been passed, but Wednesday has no such evidence.
        _ = try await phone.mergeSyncRecords([marker(on: "thu", at: days[3].publishedAt)])
        #expect(try await markerKey(phone) == "post:tue")
        try await phone.insert([days[3]])
        #expect(try await markerKey(phone) == "post:thu")
    }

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

    /// A row that moves forward past unread rows must not drag a view's
    /// last-read marker forward over them and wipe their unread counts.
    @Test func aRowThatMovesForwardDoesNotMarkUnreadRowsRead() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [source])
        let view = SavedView(id: "view:social", name: "Social", sourceIDs: [source.id], sortIndex: 0)
        try await store.save(view: view)
        // Monday, x (slightly after Monday), Tuesday, Wednesday — all fetched at t = lateFetch + 60.
        let arrived = lateFetch + 60
        let items = [
            post("mon", at: start, fetched: arrived),
            post("x", at: start + 600, fetched: arrived),
            post("tue", at: start + day, fetched: arrived),
            post("wed", at: start + 2 * day, fetched: arrived),
        ]
        try await store.insert(items)
        // Reader read through x in both All and the saved view; Tuesday and Wednesday are unread.
        let xRow = try #require(try await store.rows().first { $0.mergeKey == "post:x" })
        #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (xRow.sortDate, xRow.mergeKey), at: arrived))
        #expect(try await store.moveLastReadMarker(viewID: view.id, to: (xRow.sortDate, xRow.mergeKey), at: arrived))
        #expect(try await store.unreadCount(inSavedView: view.id) == 2)
        #expect(try await store.deskTally().views[SavedView.allID] == 2)
        #expect(try await store.deskTally().views[view.id] == 2)

        // Another device had fetched x earlier (at lateFetch) and placed it late, after Wednesday.
        let forwardDate = start + 3 * day
        _ = try await store.mergeSyncRecords([position(of: "x", at: forwardDate, placed: lateFetch)])

        // Tuesday and Wednesday must still be unread (and x now sits after them).
        let remaining = try await unread(store)
        #expect(remaining.contains("post:tue"))
        #expect(remaining.contains("post:wed"))
        #expect(try await store.unreadCount(inSavedView: view.id) == remaining.count)
        #expect(try await store.deskTally().views[SavedView.allID] == remaining.count)
        #expect(try await store.deskTally().views[view.id] == remaining.count)
    }

    /// Even when the moved-forward row was the very first row in the store,
    /// unread rows after it must remain unread (including if the row later
    /// moves again).
    @Test func aFirstRowThatMovesForwardDoesNotMarkUnreadRowsRead() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [source])
        let view = SavedView(id: "view:first", name: "First", sourceIDs: [source.id], sortIndex: 0)
        try await store.save(view: view)
        let arrived = lateFetch + 60
        let items = [
            post("x", at: start + 600, fetched: arrived),
            post("tue", at: start + day, fetched: arrived),
            post("wed", at: start + 2 * day, fetched: arrived),
        ]
        try await store.insert(items)
        let xRow = try #require(try await store.rows().first { $0.mergeKey == "post:x" })
        #expect(try await store.moveLastReadMarker(viewID: view.id, to: (xRow.sortDate, xRow.mergeKey), at: arrived))
        #expect(try await store.unreadCount(inSavedView: view.id) == 2)

        // First move forward past tue and wed.
        _ = try await store.mergeSyncRecords([position(of: "x", at: start + 3 * day, placed: lateFetch)])
        #expect(try await store.unreadCount(inSavedView: view.id) == 3)
        #expect(try await store.deskTally().views[view.id] == 3)

        // A second even earlier claim moves x slightly back (still after wed): marker must not jump past tue/wed.
        _ = try await store.mergeSyncRecords([position(of: "x", at: start + 2 * day + 600, placed: lateFetch - 60)])
        #expect(try await store.unreadCount(inSavedView: view.id) == 3)
        #expect(try await store.deskTally().views[view.id] == 3)
    }

    /// The reader has read x on the Mac, which has it before Tuesday. The
    /// phone placed it first, after Wednesday. Neither device may take
    /// Tuesday and Wednesday as read from that, whichever syncs first,
    /// and whether or not a row comes before x.
    @Test(arguments: [false, true], [false, true])
    func aMarkerOnARowThatSitsLaterElsewhereMarksNothingUnreadRead(throughInfluxCloud: Bool, phoneFirst: Bool) async throws {
        for isFirstRow in [true, false] {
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

            let around = Array(days[(isFirstRow ? 1 : 0)...2])
            try await phone.insert(around)
            // A second copy, with a date of its own, has the phone share
            // where it holds the row.
            try await phone.insert([post("x", at: start + 3 * day, fetched: lateFetch)])
            try await phone.insert([Item(sourceID: source.id, remoteID: "x-again", kind: .post, mergeKey: "post:x", authorName: "Ada",
                                         authorHandle: "@ada", body: "Post x", publishedAt: start + 600, fetchedAt: lateFetch)])
            try await mac.insert(around + [post("x", at: start + 600, fetched: lateFetch + 60)])
            #expect(try await phone.rows().last?.mergeKey == "post:x")
            try await read(mac, to: "x", at: lateFetch + 60)
            #expect(try await unread(mac) == ["post:tue", "post:wed"])

            for _ in 0..<4 {
                for onMac in phoneFirst ? [false, true] : [true, false] {
                    try await sync(onMac)
                    for store in [mac, phone] {
                        let marker = try await store.lastReadMarker(viewID: SavedView.allID)
                        let left = try await store.rows().filter { row in marker.map { ReadingPosition.isAfter(row, $0) } ?? true }.map(\.mergeKey)
                        #expect(left.contains("post:tue") && left.contains("post:wed"))
                    }
                }
            }
            #expect(try await mac.rows().map(\.mergeKey) == phone.rows().map(\.mergeKey))
            #expect(try await mac.rows().last?.mergeKey == "post:x")
            // What was read before x is read on both.
            if !isFirstRow {
                #expect(try await markerKey(mac) == "post:mon")
                #expect(try await markerKey(phone) == "post:mon")
            }
            let puts = cloud.puts
            try await sync(true)
            try await sync(false)
            #expect(cloud.puts == puts)
            if !throughInfluxCloud {
                #expect(try await mac.pendingSyncChanges().isEmpty)
                #expect(try await phone.pendingSyncChanges().isEmpty)
            }

            // Reading on carries over from either device.
            try await read(phone, to: "x", at: lateFetch + 120)
            for onMac in [false, true, false, true] { try await sync(onMac) }
            #expect(try await unread(mac) == [])
            #expect(try await unread(phone) == [])
        }
    }

    /// A marker that waits for its row, which then comes in further down.
    @Test func aWaitingMarkerWhoseRowComesInLaterMarksNothingUnreadRead() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [source])
        try await store.insert(Array(days[0...2]))
        _ = try await store.mergeSyncRecords([marker(on: "x", at: start + 600)])
        #expect(try await markerKey(store) == nil)
        try await store.insert([post("x", at: start + 3 * day, fetched: lateFetch)])
        #expect(try await unread(store) == ["post:tue", "post:wed", "post:x"])
        // The row goes to where the sender has it, and the marker with it.
        _ = try await store.mergeSyncRecords([position(of: "x", at: start + 600, placed: start + 600)])
        #expect(try await markerKey(store) == "post:x")
        #expect(try await unread(store) == ["post:tue", "post:wed"])
    }

    /// The row sits later here, but directly after what has been read: then
    /// it is read here too, as it is there.
    @Test func aMarkerOnTheNextRowCountsThoughItSitsLaterHere() async throws {
        let store = try await caughtUp(days)
        try await store.insert([post("x", at: start + 600, fetched: lateFetch)], belowTheLine: true)
        #expect(try await unread(store) == ["post:x"])
        _ = try await store.mergeSyncRecords([marker(on: "x", at: start + 600)])
        #expect(try await unread(store) == [])
    }

    enum MarkerDelivery: CaseIterable { case position, marker, waitingMarker }
    enum HiddenBy: CaseIterable { case source, word, author }

    @Test(arguments: MarkerDelivery.allCases, HiddenBy.allCases)
    func onlyRowsVisibleInEachViewCanHoldBackItsMarker(_ delivery: MarkerDelivery, hiddenBy: HiddenBy) async throws {
        let store = try InfluxStore.inMemory()
        let other = Source(id: "mastodon:other", kind: .mastodonHome, title: "Other", colorIndex: 2)
        try await store.save(sources: [source, other])
        let included = SavedView(id: "view:included", name: "Included", sourceIDs: [source.id, other.id], sortIndex: 0)
        let excluded = SavedView(id: "view:excluded", name: "Excluded", sourceIDs: hiddenBy == .source ? [source.id] : included.sourceIDs, sortIndex: 1)
        for view in [included, excluded] { try await store.save(view: view) }
        switch hiddenBy {
        case .source: break
        case .word: try await store.save(filter: ContentFilter(pattern: "tue", match: .keyword, viewID: excluded.id))
        case .author: try await store.save(filter: ContentFilter(pattern: "@Grace", match: .author, viewID: excluded.id))
        }

        let sent = start + 600
        let later = start + 2 * day
        var tuesday = post("tue", at: start + day, sourceID: other.id)
        tuesday.authorHandle = "@grace"
        try await store.insert([days[0], tuesday])
        switch delivery {
        case .position:
            try await store.insert([post("x", at: sent, fetched: lateFetch + 60)])
            for viewID in [included.id, excluded.id, SavedView.allID] {
                try await store.moveLastReadMarker(viewID: viewID, to: (sent, "post:x"), at: lateFetch + 60)
            }
            _ = try await store.mergeSyncRecords([position(of: "x", at: later, placed: lateFetch)])
        case .marker, .waitingMarker:
            if delivery == .marker { try await store.insert([post("x", at: later)]) }
            _ = try await store.mergeSyncRecords([included.id, excluded.id, SavedView.allID].map { try marker(on: "x", at: sent, inView: $0) })
            if delivery == .waitingMarker { try await store.insert([post("x", at: later)]) }
        }

        #expect(try await store.lastReadMarker(viewID: included.id)?.mergeKey == "post:mon")
        #expect(try await store.unreadCount(inSavedView: included.id) == 2)
        #expect(try await store.lastReadMarker(viewID: excluded.id)?.sortDate == later)
        #expect(try await store.unreadCount(inSavedView: excluded.id) == 0)
        #expect(try await unread(store) == ["post:tue", "post:x"])
    }

    @Test(arguments: [false, true])
    func aHeldMarkerUsesTheLastVisiblePredecessor(movePosition: Bool) async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [source])
        let view = SavedView(id: "view:filtered", name: "Filtered", sourceIDs: [source.id], sortIndex: 0)
        try await store.save(view: view)
        try await store.save(filter: ContentFilter(pattern: "hidden", match: .keyword, viewID: view.id))
        let sent = start + 600
        let later = start + 2 * day
        try await store.insert([days[0], post("hidden", at: start + 300), days[1],
                                post("x", at: movePosition ? sent : later, fetched: lateFetch + 60)])
        if movePosition {
            try await store.moveLastReadMarker(viewID: view.id, to: (sent, "post:x"), at: lateFetch + 60)
            _ = try await store.mergeSyncRecords([position(of: "x", at: later, placed: lateFetch)])
        } else {
            _ = try await store.mergeSyncRecords([marker(on: "x", at: sent, inView: view.id)])
        }
        #expect(try await store.lastReadMarker(viewID: view.id)?.mergeKey == "post:mon")
        #expect(try await store.unreadCount(inSavedView: view.id) == 2)
    }

    @Test func aMarkerWaitsForItsMissingSavedView() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [source])
        let view = SavedView(id: "view:missing", name: "Missing", sourceIDs: [source.id], sortIndex: 0)
        try await store.insert([days[0]])
        _ = try await store.mergeSyncRecords([marker(on: "mon", at: start, inView: view.id)])
        #expect(try await store.lastReadMarker(viewID: view.id) == nil)

        let payload = SavedViewPayload(view: view, modifiedAt: lateFetch)
        let record = SyncRecord(type: .savedView, key: view.id, payload: try SyncCoding.encode(payload, for: .savedView))
        _ = try await store.mergeSyncRecords([FetchedSyncRecord(record: record, systemFields: Data())])
        #expect(try await store.lastReadMarker(viewID: view.id)?.mergeKey == "post:mon")
    }
}
