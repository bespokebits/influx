import Foundation
import GRDB
import Testing
@testable import InfluxKit

@Suite struct FeedPictureTests {
    let source = Source(id: "rss:https://example.com/news", kind: .rss, title: "News", url: "https://example.com/news", colorIndex: 1)
    let original = "https://example.com/original.png"
    let first = "asset:" + UUID().uuidString
    let second = "asset:" + UUID().uuidString
    let bytes = Data("private bytes".utf8)
    let start = Date(timeIntervalSince1970: 1_793_000_000)

    private func makeStore() async throws -> InfluxStore {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [source], at: start)
        try await store.insert([Item(sourceID: source.id, remoteID: "one", kind: .article, mergeKey: "one",
                                     authorName: "Writer", authorHandle: "", authorAvatar: original, title: "Weekend",
                                     body: "", publishedAt: start, fetchedAt: start)])
        return store
    }

    private func pictures(_ records: [SyncRecord]) -> [Data] {
        records.compactMap { SyncCoding.decode(FeedPicture.Payload.self, from: $0.payload)?.picture.bytes }
    }

    @Test func separateSettingArrivesLateAndCannotReturnAfterReset() async throws {
        let a = try await makeStore(), b = try await makeStore()
        let server = InMemorySyncServer()
        let sync = SyncCoordinator(store: a, server: server)
        try await a.editFeed(source, choices: FeedChoices(picture: first), photo: bytes, at: start)
        try await sync.sync()
        let fetched = try await server.fetchChanges(since: nil).changed
        let picture = try #require(fetched.first { $0.record.key == first })
        #expect(picture.record.type == .setting)
        #expect(pictures(fetched.map(\.record)) == [bytes])
        #expect(!SyncServiceLog.carried.contains(picture.record.type))
        let rest = fetched.filter { $0.record.key != first }
        #expect(rest.allSatisfy { SyncCoding.version(of: $0.record.payload) == 1 })
        #expect(rest.allSatisfy { !$0.record.payload.contains(bytes.base64EncodedData()) })
        _ = try await b.mergeSyncRecords(rest)
        #expect(try await b.rows().first?.feedPicture == nil)
        #expect(try await b.presentedSources().first?.displayPicture == original)
        _ = try await b.mergeSyncRecords([picture])
        #expect(try await b.rows().first?.feedPicture == first)
        #expect(try await b.feedPicture(first) == bytes)
        let feed = try #require(try await b.source(id: source.id))
        try await b.editFeed(feed, choices: FeedChoices(), at: start.addingTimeInterval(1))
        _ = try await b.mergeSyncRecords([picture])
        #expect(try await b.feedPicture(first) == nil)
        #expect(try await b.presentedSources().first?.displayPicture == original)
        #expect(try await b.pendingSyncChanges().contains { $0.name == picture.record.name && $0.isDeletion })
    }

    @Test func replacementRemovalAndSyncResetRetireOnlyTheOldRevision() async throws {
        let a = try await makeStore(), b = try await makeStore()
        let server = InMemorySyncServer()
        let left = SyncCoordinator(store: a, server: server), right = SyncCoordinator(store: b, server: server)
        func settle() async throws {
            for _ in 0..<3 {
                try await left.sync()
                try await right.sync()
            }
        }
        try await a.editFeed(source, choices: FeedChoices(picture: first), photo: bytes, at: start)
        try await settle()
        #expect(try await b.feedPicture(first) == bytes)
        let old = try #require(try await a.source(id: source.id))
        try await a.editFeed(old, choices: FeedChoices(picture: second), photo: Data([42]), at: start.addingTimeInterval(2))
        try await b.editFeed(old, choices: FeedChoices(picture: "star.fill"), at: start.addingTimeInterval(1))
        try await settle()
        #expect(pictures(server.records()) == [Data([42])])
        for store in [a, b] {
            #expect(try await store.feedPicture(first) == nil)
            #expect(try await store.rows().first?.feedPicture == second)
            #expect(try await store.feedPicture(second) == Data([42]))
        }
        server.reset()
        try await settle()
        #expect(pictures(server.records()) == [Data([42])])
        try await b.delete(sourceID: source.id, at: start.addingTimeInterval(3))
        try await settle()
        #expect(pictures(server.records()).isEmpty)
        #expect(try await a.feedPicture(second) == nil)
        #expect(try await a.sources().isEmpty)
    }

    private func fetched(_ store: InfluxStore, _ type: SyncRecordType, _ key: String) async throws -> FetchedSyncRecord {
        let name = SyncRecord.name(type: type, key: key)
        let outgoing = try #require(try await store.syncRecordToSend(named: name))
        return FetchedSyncRecord(record: outgoing.record, systemFields: Data())
    }

    @Test func anEarlierRemovalCannotRetireThePictureOfAReaddedFeed() async throws {
        let a = try await makeStore()
        let initial = try await fetched(a, .source, source.id)
        try await a.delete(sourceID: source.id, at: start.addingTimeInterval(1))
        let removed = try await fetched(a, .source, source.id)
        try await a.save(sources: [source], at: start.addingTimeInterval(2))
        let choices = FeedChoices(title: "Weekend", color: 3, picture: first)
        try await a.editFeed(source, choices: choices, photo: bytes, at: start.addingTimeInterval(3))
        let picture = try await fetched(a, .setting, first)
        let style = try await fetched(a, .setting, FeedStyle.prefix + source.id)
        let readded = try await fetched(a, .source, source.id)

        // The two fetch paths can overlap. Either setting can arrive
        // before the new subscription, even between copies of a removal.
        for delivery in [[removed, picture, removed, readded, style],
                         [picture, removed, readded, style],
                         [style, removed, picture, readded],
                         [removed, style, picture, removed, readded]] {
            let b = try InfluxStore.inMemory()
            _ = try await b.mergeSyncRecords([initial])
            for change in delivery {
                _ = try await b.mergeSyncRecords([change])
                #expect(try await !b.pendingSyncChanges().contains { $0.name == picture.record.name && $0.isDeletion })
            }
            #expect(try await b.feedPicture(first) == bytes)
            #expect(try await b.presentedSources().first?.displayPicture == first)
            #expect(try await b.source(id: source.id)?.choices == choices)
        }
    }

    @Test(arguments: [1.0, 2.0])
    func anOfflinePictureCannotReturnAfterAnUnstyledFeedIsRemovedAndReadded(editTime: TimeInterval) async throws {
        let a = try await makeStore(), b = try await makeStore()
        let choices = FeedChoices(color: 2, picture: first)
        try await a.editFeed(source, choices: choices, photo: bytes, at: start.addingTimeInterval(editTime))
        let picture = try await fetched(a, .setting, first)
        let style = try await fetched(a, .setting, FeedStyle.prefix + source.id)
        try await b.delete(sourceID: source.id, at: start.addingTimeInterval(2))
        let removed = try await fetched(b, .source, source.id)
        _ = try await b.mergeSyncRecords([style])
        try await b.save(sources: [source], at: start.addingTimeInterval(3))
        #expect(try await b.source(id: source.id)?.choices == FeedChoices())
        _ = try await b.mergeSyncRecords([picture])
        #expect(try await b.feedPicture(first) == nil)

        for order in [[style, removed], [removed, style], [removed, style, removed], [removed]] {
            let receiver = try await makeStore()
            _ = try await receiver.mergeSyncRecords(order)
            try await receiver.save(sources: [source], at: start.addingTimeInterval(3))
            _ = try await receiver.mergeSyncRecords([picture, style])
            #expect(try await receiver.source(id: source.id)?.choices == FeedChoices())
            #expect(try await receiver.feedPicture(first) == nil)
            #expect(try await receiver.pendingSyncChanges().contains { $0.name == picture.record.name && $0.isDeletion })
        }
    }

    @Test func aNewPictureAfterClockRollbackSurvivesTheSyncedRemovalDate() async throws {
        let a = try InfluxStore.inMemory()
        try await a.save(sources: [source], at: start.addingTimeInterval(100))
        let initial = try await fetched(a, .source, source.id)
        try await a.delete(sourceID: source.id, at: start.addingTimeInterval(10))
        let removal = try await fetched(a, .source, source.id)
        try await a.save(sources: [source], at: start.addingTimeInterval(11))
        let choices = FeedChoices(title: "Weekend", color: 2, picture: first)
        try await a.editFeed(source, choices: choices, photo: bytes, at: start.addingTimeInterval(12))
        let picture = try await fetched(a, .setting, first)
        let style = try await fetched(a, .setting, FeedStyle.prefix + source.id)
        let readded = try await fetched(a, .source, source.id)
        for order in [[picture, readded, style], [readded, style, picture]] {
            let receiver = try InfluxStore.inMemory()
            _ = try await receiver.mergeSyncRecords([initial, removal])
            _ = try await receiver.mergeSyncRecords(order)
            #expect(try await receiver.source(id: source.id)?.choices == choices)
            #expect(try await receiver.feedPicture(first) == bytes)
            #expect(try await !receiver.pendingSyncChanges().contains { $0.name == picture.record.name && $0.isDeletion })
        }
    }

    @Test(arguments: [false, true])
    func aDifferentDeviceCanReaddAfterAnEditAheadOfTheClock(earlyBytes: Bool) async throws {
        let a = try await makeStore()
        let ahead = start.addingTimeInterval(100)
        if earlyBytes {
            // Only the image arrived before removal, without its reference.
            let sender = try await makeStore()
            try await sender.editFeed(source, choices: FeedChoices(picture: first), photo: bytes, at: ahead)
            let picture = try await fetched(sender, .setting, first)
            _ = try await a.mergeSyncRecords([picture])
        } else {
            try await a.editFeed(source, choices: FeedChoices(title: "Earlier"), at: ahead)
        }
        try await a.delete(sourceID: source.id, at: start.addingTimeInterval(10))
        let removal = try await fetched(a, .source, source.id)
        let reset = try await fetched(a, .setting, FeedStyle.prefix + source.id)
        for lateReset in [true, false] {
            let b = try await makeStore()
            _ = try await b.mergeSyncRecords(lateReset ? [removal] : [removal, reset])
            try await b.save(sources: [source], at: start.addingTimeInterval(11))
            let choices = FeedChoices(title: "Weekend", color: 2, picture: second)
            try await b.editFeed(source, choices: choices, photo: bytes, at: start.addingTimeInterval(12))
            if lateReset { _ = try await b.mergeSyncRecords([reset]) }
            #expect(try await b.source(id: source.id)?.choices == choices)
            #expect(try await b.feedPicture(second) == bytes)
            let name = SyncRecord.name(type: .setting, key: second)
            #expect(try await !b.pendingSyncChanges().contains { $0.name == name && $0.isDeletion })
        }
    }

    @Test func removalCleansUpUnreferencedPicturesEvenWhenTheLocalClockMovesBack() async throws {
        let a = try await makeStore()
        try await a.editFeed(source, choices: FeedChoices(picture: first), photo: bytes, at: start.addingTimeInterval(2))
        let name = SyncRecord.name(type: .setting, key: first)
        let sent = try #require(try await a.syncRecordToSend(named: name))
        let picture = FetchedSyncRecord(record: sent.record, systemFields: Data())
        let b = try await makeStore()
        _ = try await b.mergeSyncRecords([picture])
        #expect(try await b.feedPicture(first) == bytes)
        try await b.delete(sourceID: source.id, at: start.addingTimeInterval(1))
        #expect(try await b.feedPicture(first) == nil)
        #expect(try await b.pendingSyncChanges().contains { $0.name == name && $0.isDeletion })

        try await b.save(sources: [source], at: start.addingTimeInterval(3))
        _ = try await b.mergeSyncRecords([picture])
        #expect(try await b.feedPicture(first) == nil)

        try await a.delete(sourceID: source.id, at: start.addingTimeInterval(3))
        let sourceName = SyncRecord.name(type: .source, key: source.id)
        let deleted = try #require(try await a.syncRecordToSend(named: sourceName))
        let removal = FetchedSyncRecord(record: deleted.record, systemFields: Data())
        for order in [[removal, picture], [picture, removal]] {
            let receiver = try await makeStore()
            _ = try await receiver.mergeSyncRecords(order)
            #expect(try await receiver.feedPicture(first) == nil)
            #expect(try await receiver.pendingSyncChanges().contains { $0.name == name && $0.isDeletion })
        }
    }

    @Test func resetBeforeDownloadDeletesTheRemotePicture() async throws {
        let a = try await makeStore(), b = try await makeStore()
        let server = InMemorySyncServer()
        try await a.editFeed(source, choices: FeedChoices(picture: first), photo: bytes, at: start)
        try await SyncCoordinator(store: a, server: server).sync()
        let remote = try await server.fetchChanges(since: nil).changed
        _ = try await b.mergeSyncRecords(remote.filter { $0.record.key != first })
        let feed = try #require(try await b.source(id: source.id))
        try await b.editFeed(feed, choices: FeedChoices(), at: start.addingTimeInterval(1))
        let name = SyncRecord.name(type: .setting, key: first)
        #expect(try await b.pendingSyncChanges().contains { $0.name == name && $0.isDeletion })
        try await SyncCoordinator(store: b, server: server).sync()
        #expect(pictures(server.records()).isEmpty)
    }

    @Test func versionOneReaderKeepsThePictureForUpgradeAndHonorsDeletion() async throws {
        let a = try await makeStore()
        try await a.editFeed(source, choices: FeedChoices(picture: first), photo: bytes, at: start)
        let name = SyncRecord.name(type: .setting, key: first)
        let picture = try #require(try await a.syncRecordToSend(named: name)).record
        // The v1 reader gates on type version before decoding a Setting.
        #expect(SyncCoding.version(of: picture.payload) > SyncRecordType.setting.payloadVersion)
        #expect(SyncCoding.decode(SettingPayload.self, from: picture.payload) == nil)
        for removed in [false, true] {
            let b = try await makeStore()
            try await b.writer.write { db in
                try UnreadSyncRecord(recordName: name, type: "Setting", key: first, payload: picture.payload,
                                     systemFields: Data([1]), isNewer: true, receivedAt: start).insert(db)
            }
            #expect(try await b.feedPicture(first) == nil)
            #expect(try await b.syncRecordToSend(named: name) == nil)
            if removed { _ = try await b.mergeSyncRecords([], deletions: [name]) }
            _ = try await b.readKeptSyncRecords()
            #expect(try await b.feedPicture(first) == (removed ? nil : bytes))
        }
    }

    @Test func manyPicturesSplitIntoBoundedBatchesWithoutDelayingReadingPlaces() async throws {
        let store = try InfluxStore.inMemory()
        let large = Data(repeating: 255, count: 60_000)
        for index in 0..<30 {
            let id = "rss:https://example.com/\(index)"
            let source = Source(id: id, kind: .rss, title: "Sample", colorIndex: 0)
            try await store.save(sources: [source], at: start)
            try await store.editFeed(source, choices: FeedChoices(picture: "asset:" + UUID().uuidString), photo: large, at: start)
        }
        try await store.moveReadingPlace(viewID: "all", to: (start, "sample"), at: start)
        let firstBatch = try store.blocking.pendingBatch(limit: 400)
        #expect(firstBatch.first?.change.type == .readingPlace)
        var revisions = Set<String>()
        var batches = 0
        while batches < 10 {
            let outgoing = try store.blocking.pendingBatch(limit: 400).compactMap(\.record)
            if outgoing.isEmpty { break }
            batches += 1
            let size = outgoing.reduce(0) { $0 + $1.record.payload.count + $1.record.key.utf8.count + 512 }
            #expect(size <= 1_000_000)
            for entry in outgoing where FeedPicture.isRevision(entry.record.key) {
                #expect(entry.record.payload.count <= FeedPicture.payloadLimit)
                #expect(entry.record.payload.count < 81_000)
                revisions.insert(entry.record.key)
            }
            try await store.didSaveSyncRecords(outgoing.map {
                SavedSyncRecord(name: $0.record.name, version: $0.version, systemFields: Data([1]))
            })
        }
        #expect(batches > 1)
        #expect(revisions.count == 30)
        #expect(try await store.pendingSyncChanges().isEmpty)
    }

    @Test func changingOnlyTheTitleDoesNotResendThePhoto() async throws {
        let store = try await makeStore()
        try await store.editFeed(source, choices: FeedChoices(picture: first), photo: bytes, at: start)
        try await SyncCoordinator(store: store, server: InMemorySyncServer()).sync()
        let current = try #require(try await store.source(id: source.id))
        try await store.editFeed(current, choices: FeedChoices(title: "New", picture: first))
        let records = try store.blocking.pendingBatch(limit: 400).compactMap(\.record?.record)
        #expect(!records.isEmpty)
        #expect(pictures(records).isEmpty)
        #expect(records.allSatisfy { $0.key != first })
    }

    @Test func badImportRollsBackTheWholeEdit() async throws {
        let store = try await makeStore()
        for photo in [Data(), Data(count: 60_001)] {
            await #expect(throws: InfluxStore.FeedEditError.self) {
                try await store.editFeed(source, choices: FeedChoices(title: "New", picture: first), photo: photo)
            }
        }
        #expect(try await store.source(id: source.id)?.choices == FeedChoices())
    }
}
