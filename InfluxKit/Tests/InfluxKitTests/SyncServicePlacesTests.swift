import Foundation
import GRDB
import Testing
@testable import InfluxKit

// Places through Influx Sync, the second carrier beside iCloud (ADR 0053):
// the seal, the carrier's rules against a server that keeps the contract,
// and two devices on both carriers or on Influx Sync alone.

@Suite struct SyncServicePlaceSealing {
    @Test func hmacIsRFC4231() {
        // RFC 4231, test case 1.
        let mac = HMACSHA256.mac(key: Data(repeating: 0x0b, count: 20), message: Data("Hi There".utf8))
        #expect(mac.map { String(format: "%02x", $0) }.joined() == "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
    }

    @Test func aPlaceIDIsTheSameOnEveryDeviceAndHidesTheName() {
        let name = SyncRecord.name(type: .readingPlace, key: "all")
        let id = SyncServicePlaceKey.test().placeID(for: name)
        #expect(SyncServiceContract.PlaceLimit.isID(id))
        #expect(id == SyncServicePlaceKey.test().placeID(for: name))
        #expect(id != SyncServicePlaceKey.test(8).placeID(for: name))
        #expect(SyncServicePlaceKey.test().id.count == 16)
    }

    @Test func aSealedRecordOpensOnlyWithItsKeyAndUnderItsID() throws {
        let cipher = SyncServicePlaceCipher.fake()
        let record = SyncRecord(type: .readingPlace, key: "all", payload: Data(#"{"viewID":"all","mergeKey":"post:001"}"#.utf8))
        let sealed = try SyncServicePlaceSeal.seal(record, key: .test(), cipher: cipher)
        #expect(try SyncServicePlaceSeal.open(sealed.sealed, id: sealed.id, key: .test(), cipher: cipher) == record)
        #expect(!String(decoding: sealed.sealed, as: UTF8.self).contains("payload"))

        #expect(throws: SyncServicePlaceSeal.Failure.otherKey) {
            try SyncServicePlaceSeal.open(sealed.sealed, id: sealed.id, key: .test(8), cipher: cipher)
        }
        let other = SyncServicePlaceKey.test().placeID(for: SyncRecord.name(type: .readingPlace, key: "list:1"))
        #expect(throws: SyncServicePlaceSeal.Failure.unopenable) {
            try SyncServicePlaceSeal.open(sealed.sealed, id: other, key: .test(), cipher: cipher)
        }
        var damaged = sealed.sealed
        damaged[damaged.count - 1] ^= 1
        #expect(throws: SyncServicePlaceSeal.Failure.unopenable) {
            try SyncServicePlaceSeal.open(damaged, id: sealed.id, key: .test(), cipher: cipher)
        }
        #expect(throws: SyncServicePlaceSeal.Failure.unknownForm) {
            try SyncServicePlaceSeal.open(Data([2]) + sealed.sealed.dropFirst(), id: sealed.id, key: .test(), cipher: cipher)
        }
    }

    /// The cipher works under a key made from the reader's key, never
    /// under the key the IDs are hashed with.
    @Test func theCipherNeverWorksUnderTheKeyTheHashesUse() throws {
        let key = SyncServicePlaceKey.test()
        #expect(key.sealingKey.count == 32)
        #expect(key.sealingKey != key.secret)
        #expect(key.sealingKey != SyncServicePlaceKey.test(8).sealingKey)

        // A cipher that hands back the key it was given.
        let telling = SyncServicePlaceCipher(seal: { _, key, _ in key }, open: { sealed, _, _ in sealed }, randomBytes: { Data(count: $0) })
        let record = SyncRecord(type: .readingPlace, key: "all", payload: Data("{}".utf8))
        let sealed = try SyncServicePlaceSeal.seal(record, key: key, cipher: telling)
        #expect(Data(sealed.sealed.dropFirst(9)) == key.sealingKey)
    }

    @Test func theFirstDeviceMakesTheKeyAndTheNextFindsIt() throws {
        let store = InMemoryCredentialStore()
        let keys = SyncServicePlaceKeys(store: store, cipher: .fake())
        let made = try keys.key()
        #expect(made.secret.count == 32)
        #expect(try SyncServicePlaceKeys(store: store, cipher: .fake()).key() == made)
    }
}

/// Two devices of one reader, each with its own store, on one Influx Sync
/// and either one iCloud or none they share.
private struct Pair {
    let clock = SimClock()
    let placeServer = FakePlaceServer()
    let mac: SimDevice
    let phone: SimDevice

    /// With `sharedICloud` false, each device has an iCloud of its own, so
    /// only Influx Sync carries anything between them.
    init(sharedICloud: Bool = true, phoneKey: SyncServicePlaceKey = .test()) throws {
        let iCloud = InMemorySyncServer()
        mac = try SimDevice("mac", server: iCloud, clock: clock, placeServer: placeServer)
        phone = try SimDevice("phone", server: sharedICloud ? iCloud : InMemorySyncServer(), clock: clock,
                              placeServer: placeServer, key: phoneKey)
    }

    func open(_ minutes: Range<Int>) async throws {
        try await mac.fetch(minutes)
        try await phone.fetch(minutes)
    }

    func scroll(_ device: SimDevice, to row: Int, after seconds: Double) async throws {
        clock.advance(by: seconds)
        device.scroll(to: row)
        try await device.pause()
    }
}

@Suite struct PlacesThroughInfluxSync {
    @Test func aLateReceiptOnTheSameCarrierCannotShareAnUnsentWinner() async throws {
        let store = try InfluxStore.inMemory()
        try await store.startSyncServiceCarrier(server: "example", readerID: "one", keyID: "k")
        try await store.moveReadingPlace(viewID: "all", to: (simStart + 10, "local"))
        let first = try #require(try await store.syncServiceOutgoing().saving.first)
        let remote = ReadingPlacePayload(viewID: "all", mergeKey: "remote", sortDate: simStart + 5,
                                         updatedAt: simStart, move: 4, device: "other")
        let record = SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(remote, for: .readingPlace))
        let arrival = FetchedSyncRecord(record: record, systemFields: Data("remote".utf8))
        _ = try await store.mergeSyncServiceRecords([arrival], deletions: [], cursor: "1")
        #expect(try await store.readingPlace(viewID: "all")?.move == 5)

        func acknowledge(_ sent: OutgoingSyncRecord, tag: String) async throws {
            let receipt = SavedSyncRecord(name: sent.record.name, version: sent.version, systemFields: Data(tag.utf8))
            _ = try await store.applySyncServiceAnswer(saved: [receipt], deleted: [], unknown: [], conflicts: [])
        }
        try await acknowledge(first, tag: "first")
        let base = try await store.writer.read { try ReadingPlaceBase.fetchOne($0, key: "all") }
        #expect(base == nil)
        let next = try #require(try await store.syncServiceOutgoing().saving.first)
        #expect(next.version != first.version)
        let winner = try #require(SyncCoding.decode(ReadingPlacePayload.self, from: next.record.payload))
        #expect(winner.move == 5)
        #expect(winner.mergeKey == "local")
        try await acknowledge(next, tag: "winner")
        #expect(try await store.syncServiceOutgoing().saving.isEmpty)
        let shared = try await store.writer.read { try ReadingPlaceBase.fetchOne($0, key: "all") }
        #expect(shared?.move == 5)
    }

    /// The carriers send independently. While one is saving move 1, the
    /// other learns of move 4. Either it wins, or the local place becomes
    /// move 5. A late receipt for move 1 cannot acknowledge either change.
    @Test(arguments: [SyncCarrier.iCloud, .influxSync], [false, true])
    func anInFlightSaveDoesNotClearThePlaceSettledThroughTheOtherCarrier(
        sending: SyncCarrier, localWins: Bool
    ) async throws {
        let store = try InfluxStore.inMemory()
        try await store.startSyncServiceCarrier(server: "example", readerID: "one", keyID: "k")
        try await store.moveReadingPlace(viewID: "all", to: (simStart + 10, "local"))
        let name = SyncRecord.name(type: .readingPlace, key: "all")
        func outgoing() async throws -> OutgoingSyncRecord? {
            switch sending {
            case .iCloud: try await store.syncRecordToSend(named: name)
            case .influxSync: try await store.syncServiceOutgoing().saving.first { $0.record.name == name }
            }
        }
        let first = try #require(try await outgoing())
        let receipt = SavedSyncRecord(name: name, version: first.version, systemFields: Data("first".utf8))
        let remote = ReadingPlacePayload(viewID: "all", mergeKey: "remote", sortDate: simStart + (localWins ? 5 : 15),
                                         updatedAt: simStart, move: 4, device: "other")
        let record = SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(remote, for: .readingPlace))
        let arrival = FetchedSyncRecord(record: record, systemFields: Data("other".utf8))
        switch sending {
        case .iCloud:
            _ = try await store.mergeSyncServiceRecords([arrival], deletions: [], cursor: "1")
            try await store.didSaveSyncRecords([receipt])
        case .influxSync:
            _ = try await store.mergeSyncRecords([arrival])
            _ = try await store.applySyncServiceAnswer(saved: [receipt], deleted: [], unknown: [], conflicts: [])
        }
        let next = try #require(try await outgoing())
        #expect(next.version != first.version)
        #expect(next.systemFields == receipt.systemFields)
        let place = try #require(SyncCoding.decode(ReadingPlacePayload.self, from: next.record.payload))
        #expect(place.move == (localWins ? 5 : 4))
        #expect(place.mergeKey == (localWins ? "local" : "remote"))
    }

    @Test func anInFlightMarkerSaveDoesNotClearReadingProgressFromICloud() async throws {
        let device = try SimDevice("phone", server: InMemorySyncServer(), clock: SimClock())
        try await device.fetch(0..<4)
        let store = device.store
        try await store.startSyncServiceCarrier(server: "example", readerID: "one", keyID: "k")
        try await store.moveLastReadMarker(viewID: "all", to: (simStart, simKey(0)))
        let first = try #require(try await store.syncServiceOutgoing().saving.first { $0.record.type == .lastReadMarker })
        let remote = LastReadMarkerPayload(viewID: "all", mergeKey: simKey(2), sortDate: simStart + 120, updatedAt: simStart + 180)
        let record = SyncRecord(type: .lastReadMarker, key: "all", payload: try SyncCoding.encode(remote, for: .lastReadMarker))
        _ = try await store.mergeSyncRecords([FetchedSyncRecord(record: record, systemFields: Data("other".utf8))])
        let receipt = SavedSyncRecord(name: first.record.name, version: first.version, systemFields: Data("first".utf8))
        _ = try await store.applySyncServiceAnswer(saved: [receipt], deleted: [], unknown: [], conflicts: [])
        let next = try #require(try await store.syncServiceOutgoing().saving.first { $0.record.type == .lastReadMarker })
        #expect(SyncCoding.decode(LastReadMarkerPayload.self, from: next.record.payload)?.mergeKey == simKey(2))
    }

    @Test(arguments: [true, false])
    func onlyTheSenderCanSkipItsAcceptedBatch(returnsCursors: Bool) async throws {
        let server = FakePlaceServer(returnsCursors: returnsCursors)
        let clock = SimClock()
        func device(_ name: String) throws -> SimDevice {
            try SimDevice(name, server: InMemorySyncServer(), clock: clock, placeServer: server)
        }
        let first = try device("first")
        let second = try device("second")
        let third = try device("third")
        for reader in [first, second, third] { try await reader.fetch(0..<20) }
        clock.advance(by: 5)
        first.scroll(to: 8)
        try await first.pause()
        try await first.syncPlaces()
        let requests = server.requests
        try await first.syncPlaces()
        #expect(server.requests - requests == (returnsCursors ? 1 : 2))
        for reader in [second, third] {
            try await reader.syncPlaces()
            #expect(try await reader.storedPlace()?.mergeKey == "post:008")
        }
        clock.advance(by: 5)
        second.scroll(to: 12)
        try await second.pause()
        try await second.syncPlaces()
        try await first.syncPlaces()
        #expect(try await first.storedPlace()?.mergeKey == "post:012")
    }

    @Test func aPlaceReachesTheOtherDeviceWithoutICloud() async throws {
        let pair = try Pair(sharedICloud: false)
        try await pair.open(0..<20)

        try await pair.scroll(pair.mac, to: 8, after: 5)
        try await pair.mac.syncPlaces()
        // Influx Sync confirming it is enough for it to be the shared place.
        let base = try await pair.mac.store.writer.read { db in try ReadingPlaceBase.fetchOne(db, key: SimDevice.viewID) }
        #expect(base?.mergeKey == "post:008")
        try await pair.phone.syncPlaces()
        #expect(pair.phone.screen.topKey == "post:008")
        #expect(try await pair.phone.storedPlace()?.mergeKey == "post:008")

        // And back, from the phone.
        try await pair.scroll(pair.phone, to: 3, after: 5)
        try await pair.phone.syncPlaces()
        try await pair.mac.syncPlaces()
        #expect(pair.mac.screen.topKey == "post:003")
        #expect(try await pair.mac.storedPlace()?.move == 2)
        #expect(try await !pair.mac.hasUnsentPlaces())
        #expect(try await !pair.phone.hasUnsentPlaces())

        // Reading down moves the marker, and it crosses too.
        try await pair.scroll(pair.mac, to: 12, after: 5)
        try await pair.mac.syncPlaces()
        try await pair.phone.syncPlaces()
        let marker = try await pair.mac.store.lastReadMarker(viewID: SimDevice.viewID)
        #expect(marker != nil)
        #expect(try await pair.phone.store.lastReadMarker(viewID: SimDevice.viewID)?.mergeKey == marker?.mergeKey)
    }

    /// A place changed again while its earlier change still waits is one
    /// record waiting, as before. The app must hear of it all the same, or
    /// that change waits until the app is put away.
    @Test func aRecordChangedAgainWhileItWaitsIsNewsToTheApp() async throws {
        let pair = try Pair(sharedICloud: false)
        try await pair.open(0..<20)
        try await pair.mac.syncPlaces()

        try await pair.scroll(pair.mac, to: 8, after: 5)
        var waiting = pair.mac.store.observePendingSyncServiceChanges().makeAsyncIterator()
        let first = try #require(try await waiting.next())
        #expect(first > 0)

        // The same place moves again before anything was sent.
        try await pair.scroll(pair.mac, to: 9, after: 5)
        let second = try #require(try await waiting.next())
        #expect(second > first)

        // Sent, nothing waits. The number may pass through others on the
        // way down, as one record after another is taken.
        try await pair.mac.syncPlaces()
        #expect(try await !pair.mac.hasUnsentPlaces())
        while let now = try await waiting.next(), now != 0 {}
    }

    /// Each device moves before hearing of the other's move. One hears the
    /// other through Influx Sync first, the other through iCloud first:
    /// the move that stands is counted once, not once per carrier.
    @Test func movesMadeApartCountOnceWhicheverCarrierLandsFirst() async throws {
        let pair = try Pair()
        try await pair.open(0..<30)
        try await pair.scroll(pair.mac, to: 8, after: 5)
        try await pair.mac.sync()
        // iCloud first, then Influx Sync: the same one change.
        try await pair.phone.syncICloud()
        try await pair.phone.syncPlaces()
        let first = try await pair.phone.storedPlace()
        #expect(first?.mergeKey == "post:008")
        #expect(first?.move == 1)
        #expect(try await !pair.phone.hasUnsent())

        try await pair.scroll(pair.mac, to: 12, after: 5)
        try await pair.scroll(pair.phone, to: 15, after: 1)
        try await pair.mac.syncICloud()
        try await pair.mac.syncPlaces()

        try await pair.phone.syncPlaces()
        try await pair.phone.syncICloud()
        try await pair.mac.syncICloud()
        try await pair.mac.syncPlaces()
        // The phone's place stood over the mac's through iCloud, so it
        // goes out once more; then both are quiet.
        try await pair.phone.sync()
        try await pair.mac.sync()

        let mac = try await pair.mac.storedPlace(), phone = try await pair.phone.storedPlace()
        #expect(mac?.mergeKey == "post:015")
        #expect(phone?.mergeKey == "post:015")
        #expect(mac?.move == 3)
        #expect(phone?.move == 3)
        #expect(try await !pair.mac.hasUnsent())
        #expect(try await !pair.phone.hasUnsent())
        #expect(try await !pair.mac.hasUnsentPlaces())
        #expect(try await !pair.phone.hasUnsentPlaces())
    }

    @Test func theServerHoldsNothingItCanRead() async throws {
        let pair = try Pair(sharedICloud: false)
        try await pair.open(0..<20)
        try await pair.scroll(pair.mac, to: 8, after: 5)
        try await pair.mac.syncPlaces()
        try await pair.phone.syncPlaces()

        #expect(!pair.placeServer.held.isEmpty)
        // The bodies carry each record in base64, so look inside it. What is
        // sealed names its type and view in plain text.
        for (id, sealed) in pair.placeServer.held {
            let text = String(decoding: sealed, as: UTF8.self)
            #expect(!text.contains(SyncRecordType.readingPlace.rawValue) && !text.contains("payload"))
            #expect(!id.contains(SimDevice.viewID))
        }
    }

    @Test func bothCarriersBringOneChangeOnce() async throws {
        let pair = try Pair()
        try await pair.open(0..<20)

        try await pair.scroll(pair.mac, to: 8, after: 5)
        try await pair.mac.sync()
        // The phone hears it from Influx Sync first, then iCloud brings
        // the same place: one move, and nothing to send back on either.
        try await pair.phone.syncPlaces()
        #expect(pair.phone.screen.topKey == "post:008")
        try await pair.phone.syncICloud()
        let place = try await pair.phone.storedPlace()
        #expect(place?.mergeKey == "post:008")
        #expect(place?.move == 1)
        #expect(try await !pair.phone.hasUnsent())
        #expect(try await !pair.phone.hasUnsentPlaces())

        // Another pass on each sends nothing more to Influx Sync.
        let puts = pair.placeServer.puts
        try await pair.mac.sync()
        try await pair.phone.sync()
        #expect(pair.placeServer.puts == puts)
    }

    @Test func movesMadeApartSettleOnOnePlace() async throws {
        let pair = try Pair(sharedICloud: false)
        try await pair.open(0..<30)
        try await pair.scroll(pair.mac, to: 8, after: 5)
        try await pair.mac.syncPlaces()
        try await pair.phone.syncPlaces()

        // Each moves before hearing of the other's move.
        try await pair.scroll(pair.mac, to: 12, after: 5)
        try await pair.scroll(pair.phone, to: 15, after: 1)
        try await pair.mac.syncPlaces()
        try await pair.phone.syncPlaces()
        try await pair.mac.syncPlaces()

        let mac = try await pair.mac.storedPlace(), phone = try await pair.phone.storedPlace()
        #expect(mac?.mergeKey == phone?.mergeKey)
        #expect(mac?.move == phone?.move)
        #expect(try await !pair.mac.hasUnsentPlaces())
        #expect(try await !pair.phone.hasUnsentPlaces())
    }

    @Test func aPlaceSealedWithAnotherKeyIsLeftToICloud() async throws {
        let pair = try Pair(phoneKey: .test(9))
        try await pair.open(0..<20)
        try await pair.scroll(pair.mac, to: 8, after: 5)
        try await pair.mac.syncPlaces()

        // The phone can't open the mac's place: it keeps its own, says so,
        // and doesn't send the same save over and over.
        try await pair.phone.syncPlaces()
        #expect(try await pair.phone.storedPlace()?.mergeKey != "post:008")
        // Its IDs differ from the mac's, so its own places go under them.
        let puts = pair.placeServer.puts
        try await pair.phone.syncPlaces()
        #expect(pair.placeServer.puts == puts)

        // iCloud still carries it.
        try await pair.mac.syncICloud()
        try await pair.phone.syncICloud()
        #expect(try await pair.phone.storedPlace()?.mergeKey == "post:008")
    }

    @Test func aDeletedViewIsDeletedOnTheServer() async throws {
        let clock = SimClock()
        let placeServer = FakePlaceServer()
        let device = try SimDevice("mac", server: InMemorySyncServer(), clock: clock, placeServer: placeServer)
        let store = device.store
        let view = SavedView(id: "view-1", name: "Reading", sourceIDs: [], sortIndex: 0)
        try await store.save(view: view)
        _ = try await store.moveReadingPlace(viewID: view.id, to: (simStart, "post:001"), at: simStart)
        try await device.syncICloud()
        try await device.syncPlaces()
        #expect(placeServer.held.count == 1)

        try await store.deleteView(id: view.id)
        try await device.syncPlaces()
        #expect(placeServer.held.isEmpty)
        #expect(try await !device.hasUnsentPlaces())
    }
}

@Suite struct SyncServicePlacesCarrier {
    private static func carrier(_ server: FakePlaceServer, sessions: FakeSyncSessions = FakeSyncSessions(),
                                store: InfluxStore) -> SyncServicePlaces {
        SyncServicePlaces(store: store, client: server.client(sessions), keys: .test())
    }

    @Test(arguments: [false, true], [false, true])
    func deletingAViewAfterAnInterruptedSaveSurvivesTheNextFetch(cloudFirst: Bool, clockReset: Bool) async throws {
        let server = FakePlaceServer()
        let store = try InfluxStore.inMemory()
        let source = Source(id: "rss:example", kind: .rss, title: "Example", url: "https://example.com/feed", colorIndex: 0)
        try await store.save(sources: [source])
        try await store.insert([Item(sourceID: source.id, remoteID: "1", kind: .article, mergeKey: "post:001",
                                     authorName: "", authorHandle: "", body: "One", publishedAt: simStart, fetchedAt: simStart)])
        try await Self.carrier(server, store: store).sync()
        let view = SavedView(id: "gone", name: "Reading", sourceIDs: [source.id], sortIndex: 0)
        try await store.save(view: view)
        let moved = Date() + (clockReset ? 3_600 : 0)
        try await store.moveReadingPlace(viewID: view.id, to: (simStart, "post:001"), at: moved)
        try #require(try await store.moveLastReadMarker(viewID: view.id, to: (simStart, "post:001"), at: moved))

        // The server commits both, but the app closes before storing the reply.
        let outgoing = try await store.syncServiceOutgoing()
        let saves = try outgoing.saving.map { change in
            let place = try SyncServicePlaceSeal.seal(change.record, key: .test(), cipher: .fake())
            return SealedPlaceSave(id: place.id, sealed: place.sealed, tag: nil)
        }
        _ = try await server.client(FakeSyncSessions()).putPlaces(SealedPlaceChanges(save: saves, delete: []))
        try #require(server.held.count == 2)

        // Remove the view offline. The restarted carrier reads those old
        // saves before it can send either deletion.
        try await store.deleteView(id: view.id)
        try #require(try await store.syncServiceOutgoing().deleting.count == 2)
        let names = outgoing.saving.map(\.record.name)
        if cloudFirst {
            // iCloud can deliver the old saves too, then confirm its own
            // deletions while the other carrier is still offline.
            let copies = outgoing.saving.map { FetchedSyncRecord(record: $0.record, systemFields: Data([1])) }
            _ = try await store.mergeSyncRecords(copies)
            #expect(try await store.readingPlace(viewID: view.id) == nil)
            #expect(try await store.lastReadMarker(viewID: view.id) == nil)
            let deletes = try await store.pendingSyncChanges().filter { $0.isDeletion && names.contains($0.name) }
            #expect(deletes.count == 2)
            try await store.didDeleteSyncRecords(named: deletes.map(\.name))
            #expect(try await !store.pendingSyncChanges().contains { names.contains($0.name) })
        }
        try await Self.carrier(server, store: store).sync()
        #expect(try await store.readingPlace(viewID: view.id) == nil)
        #expect(try await store.lastReadMarker(viewID: view.id) == nil)
        #expect(server.held.count == 0)
        #expect(try await store.syncServiceOutgoing().deleting.isEmpty)
        if !cloudFirst {
            #expect(try await store.pendingSyncChanges().filter { $0.isDeletion && names.contains($0.name) }.count == 2)
            _ = try await store.mergeSyncRecords([], deletions: names)
        }
        let remaining = try await store.writer.read { try SyncRecordState.filter(keys: names).fetchCount($0) }
        #expect(remaining == 0)
    }

    @Test func aNewerPlaceVersionStillProtectsTheRecordOfARemovedView() async throws {
        let store = try InfluxStore.inMemory()
        let view = SavedView(id: "gone", name: "Reading", sourceIDs: [], sortIndex: 0)
        try await store.save(view: view)
        try await store.moveReadingPlace(viewID: view.id, to: (simStart, "post:001"))
        let name = SyncRecord.name(type: .readingPlace, key: view.id)
        let copy = try #require(try await store.syncRecordToSend(named: name)).record
        try await store.deleteView(id: view.id)
        var future = copy
        var fields = try #require(try JSONSerialization.jsonObject(with: copy.payload) as? [String: Any])
        fields["v"] = 99
        future.payload = try JSONSerialization.data(withJSONObject: fields)
        let result = try await store.mergeSyncRecords([FetchedSyncRecord(record: future, systemFields: Data([1]))])
        #expect(result.unread == 1)
        #expect(try await !store.pendingSyncChanges().contains { $0.name == name })

        _ = try await store.mergeSyncRecords([FetchedSyncRecord(record: copy, systemFields: Data([2]))])
        #expect(try await store.pendingSyncChanges().contains { $0.name == name && $0.isDeletion })
        #expect(try await store.readingPlace(viewID: view.id) == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func aNewerPlaceCanArriveBeforeItsRestoredView(placeFirst: Bool, clockReset: Bool) async throws {
        let store = try InfluxStore.inMemory()
        let other = try InfluxStore.inMemory()
        let view = SavedView(id: "gone", name: "Reading", sourceIDs: [], sortIndex: 0)
        try await store.save(view: view)
        let now = Date() + 60
        let first = now + (clockReset ? 3_600 : -10)
        try await store.moveReadingPlace(viewID: view.id, to: (simStart, "post:001"), at: first)
        let name = SyncRecord.name(type: .readingPlace, key: view.id)
        let initial = try #require(try await store.syncRecordToSend(named: name)).record
        _ = try await other.mergeSyncRecords([FetchedSyncRecord(record: initial, systemFields: Data([1]))])
        // After a clock reset, each device advances the same old clock
        // by one tick, one for the removal and one for the second move.
        try await store.deleteView(id: view.id, at: now)
        try await other.moveReadingPlace(viewID: view.id, to: (simStart + 5, "post:002"), at: now + 60)
        let edited = SavedViewPayload(view: view, modifiedAt: now + 30)
        let saved = SyncRecord(type: .savedView, key: view.id, payload: try SyncCoding.encode(edited, for: .savedView))
        let place = try #require(try await other.syncRecordToSend(named: name)).record
        let records = placeFirst ? [place, saved] : [saved, place]
        _ = try await store.mergeSyncRecords(records.map { FetchedSyncRecord(record: $0, systemFields: Data([1])) })
        #expect(try await store.readingPlace(viewID: view.id)?.mergeKey == "post:002")
        #expect(try await !store.pendingSyncChanges().contains { $0.name == place.name && $0.isDeletion })
    }

    @Test func aReplayedMoveFromThisDeviceCannotTieItsOwnRemoval() async throws {
        let store = try InfluxStore.inMemory()
        try await store.startSyncServiceCarrier(server: "example", readerID: "one", keyID: "k")
        let other = try InfluxStore.inMemory()
        let view = SavedView(id: "gone", name: "Reading", sourceIDs: [], sortIndex: 0)
        try await store.save(view: view)
        let name = SyncRecord.name(type: .readingPlace, key: view.id)
        let now = Date()
        try await store.moveReadingPlace(viewID: view.id, to: (simStart, "one"), at: now + 3_600)
        let initial = try #require(try await store.syncRecordToSend(named: name)).record
        _ = try await other.mergeSyncRecords([FetchedSyncRecord(record: initial, systemFields: Data([1]))])
        // Both clocks go back. This device moves twice and loses the
        // receipt. The other moves once, farther along, and wins.
        try await store.moveReadingPlace(viewID: view.id, to: (simStart + 1, "two"), at: now)
        try await store.moveReadingPlace(viewID: view.id, to: (simStart + 2, "three"), at: now)
        let lost = try #require(try await store.syncServiceOutgoing().saving.first).record
        try await other.moveReadingPlace(viewID: view.id, to: (simStart + 3, "four"), at: now)
        let fresh = try #require(try await other.syncRecordToSend(named: name)).record
        _ = try await store.mergeSyncRecords([FetchedSyncRecord(record: fresh, systemFields: Data([2]))])
        try #require(try await store.readingPlace(viewID: view.id)?.mergeKey == "four")
        try await store.deleteView(id: view.id, at: now)
        let replay = FetchedSyncRecord(record: lost, systemFields: Data([3]))
        _ = try await store.mergeSyncServiceRecords([replay], deletions: [], cursor: "1")
        #expect(try await store.readingPlace(viewID: view.id) == nil)
        #expect(try await store.syncServiceOutgoing().deleting.count == 1)
    }

    enum Interruption: CaseIterable, Sendable {
        case anotherDevice, newerSave, changedReader, changedServer, changedKey, failedWrite
    }

    @Test(arguments: Interruption.allCases)
    func anInterruptedSaveDoesNotSkipARead(_ interruption: Interruption) async throws {
        let store = try InfluxStore.inMemory()
        try await store.startSyncServiceCarrier(server: "example", readerID: "first", keyID: "one")
        _ = try await store.mergeSyncServiceRecords([], deletions: [], cursor: "a")
        _ = try await store.moveReadingPlace(viewID: "all", to: (simStart, "post:001"), at: simStart)
        let sent = try #require(try await store.syncServiceOutgoing().saving.first)
        let saved = SavedSyncRecord(name: sent.record.name, version: sent.version, systemFields: Data("tag".utf8))
        var expected = SyncServiceCarrierState(server: "example", readerID: "first", keyID: "one", cursor: "a")
        switch interruption {
        case .anotherDevice: expected.cursor = "b"
        case .newerSave:
            _ = try await store.moveReadingPlace(viewID: "all", to: (simStart + 1, "post:002"), at: simStart + 1)
        case .changedReader: expected.readerID = "second"
        case .changedServer: expected.server = "other"
        case .changedKey: expected.keyID = "two"
        case .failedWrite:
            try await store.writer.write { db in
                try db.execute(sql: """
                    CREATE TEMP TRIGGER failSave BEFORE UPDATE ON syncServiceRecord
                    BEGIN SELECT RAISE(ABORT, 'interrupted'); END
                    """)
            }
        }
        let proof = SyncServiceWork.Advance(expected: expected, next: "c")
        func acknowledge() async throws {
            _ = try await store.applySyncServiceAnswer(saved: [saved], deleted: [], unknown: [], conflicts: [],
                                                       advance: proof, at: simStart + 2)
        }
        if interruption == .failedWrite {
            await #expect(throws: DatabaseError.self) { try await acknowledge() }
            #expect(try await store.syncServiceOutgoing().saving.first?.version == sent.version)
            #expect(try await store.syncServiceCarrierCursor() == "a")
            try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER failSave") }
            try await acknowledge()
            #expect(try await store.syncServiceCarrierCursor() == "c")
        } else {
            try await acknowledge()
            #expect(try await store.syncServiceCarrierCursor() == "a")
            if interruption == .newerSave {
                #expect(try await store.syncServiceOutgoing().saving.count == 1)
            }
        }
    }

    @Test func aPendingMarkerStillGetsItsRestorationPass() async throws {
        let store = try InfluxStore.inMemory()
        try await store.startSyncServiceCarrier(server: "example", readerID: "first", keyID: "one")
        _ = try await store.mergeSyncServiceRecords([], deletions: [], cursor: "a")
        let change = try await store.writer.write { db in
            try PendingLastReadMarker(viewID: "all", mergeKey: "missing", updatedAt: simStart, sortDate: simStart).insert(db)
            try SyncServiceLog.queue(db, .lastReadMarker, key: "all")
            return try #require(try SyncServiceLog.pending(db).first)
        }
        let saved = SavedSyncRecord(name: change.recordName, version: try #require(change.pending), systemFields: Data("tag".utf8))
        let expected = SyncServiceCarrierState(server: "example", readerID: "first", keyID: "one", cursor: "a")
        _ = try await store.applySyncServiceAnswer(saved: [saved], deleted: [], unknown: [], conflicts: [],
                                                   advance: .init(expected: expected, next: "b"), at: simStart + 1)
        #expect(try await store.syncServiceCarrierCursor() == "a")
    }

    @Test func replacingPlacesNearTheLimitFitsEveryUpload() async throws {
        let server = FakePlaceServer()
        let store = try InfluxStore.inMemory()
        let places = Self.carrier(server, store: store)
        let old = SavedView(id: "old", name: "Old", sourceIDs: [], sortIndex: 0)
        try await store.save(view: old)
        try await store.moveReadingPlace(viewID: old.id, to: (simStart, "post:old"))
        try await places.sync()
        var live = Set(server.held.keys)
        try #require(live.count == 1)
        let before = server.bodies.count

        // Other devices already occupy all but one batch of the quota.
        // Removing the old view makes room for exactly that many places.
        let count = SyncServiceContract.PlaceLimit.changes
        let others = SyncServiceContract.PlaceLimit.perReader - count
        try await store.deleteView(id: old.id)
        for n in 0..<count {
            try await store.moveReadingPlace(viewID: "view-\(n)", to: (simStart, "post:\(n)"))
        }
        try await places.sync()
        // The actual server checks the live count at every transaction.
        // One oversized intermediate set would reject the whole request.
        let uploads = server.bodies.dropFirst(before).compactMap {
            try? SyncServiceCoding.decoder().decode(SealedPlaceChanges.self, from: $0)
        }
        #expect(uploads.count == 2)
        for upload in uploads {
            live.formUnion(upload.save.map(\.id))
            live.subtract(upload.delete)
            #expect(others + live.count <= SyncServiceContract.PlaceLimit.perReader)
        }
        #expect(live.count == count)
        #expect(live == Set(server.held.keys))
    }

    @Test func signedOutSendsNothing() async throws {
        let server = FakePlaceServer()
        let store = try InfluxStore.inMemory()
        let places = Self.carrier(server, sessions: FakeSyncSessions(nil), store: store)
        await #expect(throws: SyncServiceError.signedOut) { try await places.sync() }
        #expect(server.bodies.isEmpty)
        #expect(try await !store.isSyncServiceCarrierOn())
    }

    @Test func aLapsedReaderIsLeftToICloudUntilItIsTimeToAskAgain() async throws {
        let server = FakePlaceServer()
        server.lapsed = true
        let store = try InfluxStore.inMemory()
        let places = Self.carrier(server, store: store)
        _ = try await store.moveReadingPlace(viewID: "all", to: (simStart, "post:001"), at: simStart)
        await #expect(throws: SyncServiceError.refused(status: 403, code: "subscription_required")) { try await places.sync() }
        #expect(await places.subscription.isLapsed)
        let requests = server.requests
        #expect(requests > 0)
        await #expect(throws: SyncServiceError.refused(status: 403, code: "subscription_required")) { try await places.sync() }
        #expect(server.requests == requests)
        // The place stays here, waiting.
        #expect(try await store.readingPlace(viewID: "all")?.mergeKey == "post:001")
    }

    @Test func aPlaceTooLargeForTheServerIsLeftToICloud() async throws {
        let server = FakePlaceServer()
        let store = try InfluxStore.inMemory()
        let places = Self.carrier(server, store: store)
        let long = "post:" + String(repeating: "x", count: SyncServiceContract.PlaceLimit.sealedBytes)
        _ = try await store.moveReadingPlace(viewID: "long", to: (simStart, long), at: simStart)
        _ = try await store.moveReadingPlace(viewID: "all", to: (simStart, "post:001"), at: simStart)
        try await places.sync()
        // The other place went; the long one left Influx Sync's outbox,
        // and nothing was refused.
        #expect(server.held.count == 1)
        let outgoing = try await store.syncServiceOutgoing()
        #expect(outgoing.saving.isEmpty && outgoing.deleting.isEmpty)
        #expect(server.puts == 1)
        // It is still the place here, and the journal says why it stayed.
        #expect(try await store.readingPlace(viewID: "long")?.mergeKey == long)
        #expect(try await store.syncJournal().contains { $0.message.contains("too large for it to iCloud") })
    }

    @Test func anotherReaderStartsTheCarrierOver() async throws {
        let server = FakePlaceServer()
        let store = try InfluxStore.inMemory()
        let sessions = FakeSyncSessions()
        let places = Self.carrier(server, sessions: sessions, store: store)
        _ = try await store.moveReadingPlace(viewID: "all", to: (simStart, "post:001"), at: simStart)
        try await places.sync()
        #expect(try await store.syncServiceCarrierCursor() != nil)

        #expect(try await store.startSyncServiceCarrier(server: FakePlaceServer.origin.absoluteString, readerID: "reader-0002",
                                                        keyID: SyncServicePlaceKey.test().id))
        #expect(try await store.syncServiceCarrierCursor() == nil)
        let outgoing = try await store.syncServiceOutgoing()
        #expect(outgoing.saving.map(\.record.type) == [.readingPlace])
        #expect(outgoing.saving.first?.systemFields == nil)
    }

    @Test func signingOutForgetsTheCarrierAndKeepsThePlaces() async throws {
        let server = FakePlaceServer()
        let store = try InfluxStore.inMemory()
        let places = Self.carrier(server, store: store)
        _ = try await store.moveReadingPlace(viewID: "all", to: (simStart, "post:001"), at: simStart)
        try await places.sync()
        try await places.stop()
        #expect(try await !store.isSyncServiceCarrierOn())
        #expect(try await store.readingPlace(viewID: "all")?.mergeKey == "post:001")
        // A change made signed out waits for iCloud alone.
        _ = try await store.moveReadingPlace(viewID: "all", to: (simStart.addingTimeInterval(60), "post:002"), at: simStart.addingTimeInterval(60))
        let outgoing = try await store.syncServiceOutgoing()
        #expect(outgoing.saving.isEmpty)
    }

    @Test func theStreamReadsPlacesOnlyWhenTheyChange() {
        #expect(SyncServiceEventStream.reads(name: "ready", data: "{}") == [.feeds, .places])
        #expect(SyncServiceEventStream.reads(name: "place.changed", data: "{}") == [.places])
        #expect(SyncServiceEventStream.reads(name: "feed.changed", data: #"{"feed":"https://example.com/feed.xml"}"#) == [.feeds])
        #expect(SyncServiceEventStream.reads(name: "feed.changed", data: "{}").isEmpty)
        #expect(SyncServiceEventStream.reads(name: "something.else", data: "{}").isEmpty)
    }
}

@Suite struct TimelineHistoryTests {
    @Test func boundedBatchesFitAndKeepTheNewestPosts() throws {
        let entries = (0..<80).map { index in
            TimelineHistory.Entry(key: "https://example.com/" + String(index), position: simStart,
                                  first: simStart + Double(index), passed: ["a", "b"])
        }
        let packed = try TimelineHistory.packed(entries)
        #expect(packed.entries.count < entries.count)
        #expect(packed.entries.first == entries.last)
        let record = SyncRecord(type: .timelinePosition, key: "history/1/255", payload: packed.payload)
        let envelope = try SyncServicePlaceSeal.seal(record, key: .test(), cipher: .fake())
        #expect(envelope.sealed.count <= SyncServiceContract.PlaceLimit.sealedBytes)
    }

    @Test func twoOfflineWritesToTheSameBucketConvergeAndExpire() async throws {
        let store = try InfluxStore.inMemory()
        try await store.startSyncServiceCarrier(server: "example", readerID: "one", keyID: "k")
        let key = TimelineHistory.bucket("Alpha")
        let other = try #require((0..<5000).map(String.init).first { TimelineHistory.bucket($0) == key })
        let early = TimelineHistory.Entry(key: "Alpha", position: simStart, first: simStart, passed: ["all"])
        let second = TimelineHistory.Entry(key: other, position: simStart, first: simStart, passed: [])
        let late = TimelineHistory.Entry(key: "Alpha", position: simStart + 10, first: simStart + 10, passed: ["list"])
        try await store.writer.write { db in try TimelineHistory.record([late, second], db) }
        let old = try #require(try await store.syncServiceOutgoing().saving.first)
        let record = SyncRecord(type: .timelinePosition, key: key, payload: try TimelineHistory.packed([early]).payload)
        let incoming = FetchedSyncRecord(record: record, systemFields: Data("tag".utf8))
        _ = try await store.applySyncServiceAnswer(saved: [], deleted: [], unknown: [], conflicts: [incoming], at: simStart + 20)
        let save = try #require(try await store.syncServiceOutgoing().saving.first)
        #expect(save.version != old.version)
        #expect(save.systemFields == incoming.systemFields)
        let held = try JSONDecoder().decode([TimelineHistory.Entry].self, from: save.record.payload)
        #expect(held.contains(second))
        #expect(held.first { $0.key == "Alpha" }?.position == simStart)
        #expect(held.first { $0.key == "Alpha" }?.passed == ["all", "list"])
        _ = try await store.prune(now: simStart + InfluxStore.postRetention + 100)
        let cleared = try #require(try await store.syncServiceOutgoing().saving.first)
        #expect(cleared.record.payload == Data("[]".utf8))
        try await store.stopSyncServiceCarrier()
        let after = try await store.writer.read { try TimelineHistory.load(key, $0) }
        #expect(after.isEmpty)
    }
}

extension TimelineHistoryTests {
    @Test func pagedHandoffRetainsEvidenceReceivedBeforeTheMarker() async throws {
        let cloud = FakePlaceServer()
        let mac = try InfluxStore.inMemory()
        let phone = try InfluxStore.inMemory()
        let source = Source(id: "home", kind: .blueskyFollowing, title: "Following", colorIndex: 1)
        for store in [mac, phone] { try await store.save(sources: [source]) }
        let sender = SyncServicePlaces(store: mac, client: cloud.client(FakeSyncSessions()), keys: .test())
        let receiver = SyncServicePlaces(store: phone, client: cloud.client(FakeSyncSessions()), keys: .test())
        try await sender.sync()
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 2000)
        let posts = (0..<600).map { offset in
            let key = "row-\(offset)"
            return Item(sourceID: source.id, remoteID: key, kind: .post, mergeKey: key, authorName: "Author",
                        authorHandle: "", body: "private body", publishedAt: start + Double(offset), fetchedAt: start + 1000)
        }
        try await mac.insert(posts)
        try await phone.insert([posts[1]])
        _ = try await mac.moveLastReadMarker(viewID: SavedView.allID, to: (posts[599].publishedAt, posts[599].mergeKey),
                                              passedPosts: [posts[1].mergeKey])
        try await sender.sync()
        // Enough rows to take two pages, and no more than one record a group.
        #expect(cloud.held.count > SyncServiceContract.PlaceLimit.page)
        #expect(cloud.held.count <= 257)
        try await receiver.sync()
        #expect(try await phone.lastReadMarker(viewID: SavedView.allID)?.mergeKey == posts[1].mergeKey)
        let writes = cloud.puts
        try await receiver.sync()
        try await sender.sync()
        #expect(cloud.puts == writes)
        try await phone.insert([posts[599]])
        #expect(try await phone.lastReadMarker(viewID: SavedView.allID)?.mergeKey == posts[599].mergeKey)
    }
}
