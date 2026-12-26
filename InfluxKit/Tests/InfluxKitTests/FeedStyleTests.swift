import Foundation
import GRDB
import Testing
@testable import InfluxKit

@Suite struct FeedStyleTests {
    let feed = Source(id: "rss:https://example.com/rss", kind: .rss, title: "Journal", url: "https://example.com/rss", colorIndex: 4)
    let edits = FeedChoices(title: "Weekend", color: 1, picture: "leaf.fill")
    let start = Date(timeIntervalSince1970: 1_793_000_000)

    @Test func delayedRemovalDoesNotResetChoicesFromAReaddedFeed() async throws {
        let sender = try InfluxStore.inMemory()
        let sourceName = SyncRecord.name(type: .source, key: feed.id)
        let styleName = SyncRecord.name(type: .setting, key: FeedStyle.prefix + feed.id)
        func outgoing(_ name: String) async throws -> FetchedSyncRecord {
            let change = try #require(try await sender.syncRecordToSend(named: name))
            return FetchedSyncRecord(record: change.record, systemFields: Data())
        }
        try await sender.save(sources: [feed], at: start)
        let original = try await outgoing(sourceName)
        try await sender.delete(sourceID: feed.id, at: start.addingTimeInterval(1))
        let removal = try await outgoing(sourceName)
        try await sender.save(sources: [feed], at: start.addingTimeInterval(2))
        try await sender.editFeed(feed, choices: edits, at: start.addingTimeInterval(3))
        let style = try await outgoing(styleName)
        let readded = try await outgoing(sourceName)
        for order in [[style, removal], [removal, style, removal], [removal, style]] {
            let receiver = try InfluxStore.inMemory()
            _ = try await receiver.mergeSyncRecords([original] + order)
            #expect(try await receiver.source(id: feed.id) == nil)
            _ = try await receiver.mergeSyncRecords([readded])
            #expect(try await receiver.source(id: feed.id)?.choices == edits)
        }
    }

    @Test func removalOfAnUnstyledFeedRetiresUnseenOfflineChoices() async throws {
        let offline = try InfluxStore.inMemory()
        let remover = try InfluxStore.inMemory()
        let sourceName = SyncRecord.name(type: .source, key: feed.id)
        let styleName = SyncRecord.name(type: .setting, key: FeedStyle.prefix + feed.id)
        func outgoing(_ store: InfluxStore, _ name: String) async throws -> FetchedSyncRecord {
            let change = try #require(try await store.syncRecordToSend(named: name))
            return FetchedSyncRecord(record: change.record, systemFields: Data())
        }
        try await offline.save(sources: [feed], at: start)
        let original = try await outgoing(offline, sourceName)
        _ = try await remover.mergeSyncRecords([original])
        try await offline.editFeed(feed, choices: edits, at: start.addingTimeInterval(1))
        let stale = try await outgoing(offline, styleName)
        try await remover.delete(sourceID: feed.id, at: start.addingTimeInterval(2))
        let removal = try await outgoing(remover, sourceName)
        _ = try await remover.mergeSyncRecords([stale])
        let readded = start.addingTimeInterval(3)
        try await remover.save(sources: [feed], at: readded)
        #expect(try await remover.source(id: feed.id)?.choices == FeedChoices())
        for order in [[stale, removal], [removal, stale], [removal, stale, removal], [removal]] {
            let receiver = try InfluxStore.inMemory()
            _ = try await receiver.mergeSyncRecords([original] + order)
            try await receiver.save(sources: [feed], at: readded)
            _ = try await receiver.mergeSyncRecords([stale])
            #expect(try await receiver.source(id: feed.id)?.choices == FeedChoices())
        }
    }

    @Test func oldAppCanReimportANewLabelAfterRemoval() async throws {
        let remover = try InfluxStore.inMemory()
        try await remover.save(sources: [feed], at: start)
        try await remover.editFeed(feed, choices: edits, at: start)
        try await remover.delete(sourceID: feed.id, at: start.addingTimeInterval(1))
        let name = SyncRecord.name(type: .setting, key: FeedStyle.prefix + feed.id)
        let reset = try #require(try await remover.syncRecordToSend(named: name))
        let removal = FetchedSyncRecord(record: reset.record, systemFields: Data())
        let label = SourcePayload(source: feed, modifiedAt: start.addingTimeInterval(2), hasFeedChoices: nil)
        let old = SyncRecord(type: .source, key: feed.id, payload: try SyncCoding.encode(label, for: .source))
        let reimport = FetchedSyncRecord(record: old, systemFields: Data())
        _ = try await remover.mergeSyncRecords([reimport])
        #expect(try await remover.source(id: feed.id)?.choices == FeedChoices(title: feed.title))
        for order in [[removal, reimport], [reimport, removal]] {
            let receiver = try InfluxStore.inMemory()
            try await receiver.save(sources: [feed], at: start)
            try await receiver.editFeed(feed, choices: edits, at: start)
            _ = try await receiver.mergeSyncRecords(order)
            let current = try #require(try await receiver.source(id: feed.id))
            var page = FetchedPage(items: [], newer: nil, older: nil)
            page.feedTitle = "Publisher"
            let request = Refresher.request(for: current, direction: .newer, cursor: nil, now: start.addingTimeInterval(3))
            try await receiver.record(page, for: request, sourceID: feed.id)
            let result = try #require(try await receiver.source(id: feed.id))
            #expect(result.title == "Publisher")
            #expect(result.displayTitle == feed.title)
            #expect(result.choices == FeedChoices(title: feed.title))
        }
    }

    @Test func remoteRemovalOnlyClearsFieldsThroughItsDate() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue)
        try queue.write { db in
            var style = FeedStyle()
            let first = FeedChoices(title: "Original", color: 1)
            style.change(from: FeedChoices(), to: first, at: start, device: "a")
            style.change(from: first, to: edits, at: start.addingTimeInterval(2), device: "b")
            try style.store(feed.id, db, queueAt: nil)
            try FeedStyle.recordRemoval(feed.id, db, at: start.addingTimeInterval(1), preservingNewerEdits: true)
            let saved = try #require(try FeedStyle.stored(feed.id, db))
            #expect(saved.title == style.title)
            #expect(saved.picture == style.picture)
            #expect(saved.color?.value == nil)
            #expect(saved.merging(style) == saved)
            try FeedStyle.recordRemoval(feed.id, db, at: start.addingTimeInterval(1), preservingNewerEdits: true)
            #expect(try FeedStyle.stored(feed.id, db) == saved)
        }
    }

    @Test func localRemovalStillClearsChoicesWhenTheClockMovesBack() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [feed], at: start)
        try await store.editFeed(feed, choices: edits, at: start.addingTimeInterval(3))
        try await store.delete(sourceID: feed.id, at: start.addingTimeInterval(1))
        try await store.save(sources: [feed], at: start.addingTimeInterval(4))
        #expect(try await store.source(id: feed.id)?.choices == FeedChoices())
    }

    @Test(arguments: [false, true])
    func readdedChoicesSurviveTheTransmittedRemovalWhenTheClockMovesBack(bulk: Bool) async throws {
        let sender = try InfluxStore.inMemory()
        let receiver = try InfluxStore.inMemory()
        func deliver(_ type: SyncRecordType, _ key: String) async throws {
            let name = SyncRecord.name(type: type, key: key)
            let change = try #require(try await sender.syncRecordToSend(named: name))
            _ = try await receiver.mergeSyncRecords([FetchedSyncRecord(record: change.record, systemFields: Data())])
        }
        try await sender.save(sources: [feed], at: start.addingTimeInterval(100))
        try await deliver(.source, feed.id)
        let deletion = start.addingTimeInterval(10)
        if bulk {
            try await sender.save(sources: [], removing: [feed.id], at: deletion)
        } else {
            try await sender.delete(sourceID: feed.id, at: deletion)
        }
        try await deliver(.source, feed.id)
        #expect(try await receiver.source(id: feed.id) == nil)
        try await sender.save(sources: [feed], at: start.addingTimeInterval(11))
        try await sender.editFeed(feed, choices: edits, at: start.addingTimeInterval(12))
        try await deliver(.source, feed.id)
        try await deliver(.setting, FeedStyle.prefix + feed.id)
        #expect(try await receiver.source(id: feed.id)?.choices == edits)
    }

    @Test(arguments: [false, true])
    func anotherDeviceReaddsAfterAnOfflineTitleEditAndClockRollback(resetFirst: Bool) async throws {
        let sender = try InfluxStore.inMemory()
        let receiver = try InfluxStore.inMemory()
        func outgoing(_ type: SyncRecordType, _ key: String) async throws -> FetchedSyncRecord {
            let name = SyncRecord.name(type: type, key: key)
            let change = try #require(try await sender.syncRecordToSend(named: name))
            return FetchedSyncRecord(record: change.record, systemFields: Data())
        }
        try await sender.save(sources: [feed], at: start)
        let original = try await outgoing(.source, feed.id)
        _ = try await receiver.mergeSyncRecords([original])
        try await sender.editFeed(feed, choices: FeedChoices(title: "Offline"), at: start.addingTimeInterval(100))
        try await sender.delete(sourceID: feed.id, at: start.addingTimeInterval(10))
        let removal = try await outgoing(.source, feed.id)
        let reset = try await outgoing(.setting, FeedStyle.prefix + feed.id)
        _ = try await receiver.mergeSyncRecords(resetFirst ? [reset, removal] : [removal])
        #expect(try await receiver.source(id: feed.id) == nil)
        try await receiver.save(sources: [feed], at: start.addingTimeInterval(11))
        try await receiver.editFeed(feed, choices: edits, at: start.addingTimeInterval(12))
        _ = try await receiver.mergeSyncRecords([reset, removal])
        #expect(try await receiver.source(id: feed.id)?.choices == edits)
    }

    @Test func refreshUnderOverridesAndIndependentReset() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [feed])
        try await store.editFeed(feed, choices: edits)
        let item = Item(sourceID: feed.id, remoteID: "one", kind: .article, mergeKey: "one", authorName: "Writer",
                        authorHandle: "", title: "Walk", body: "", publishedAt: start, fetchedAt: start)
        var page = FetchedPage(items: [item], newer: nil, older: nil, articleIcon: "https://example.com/new.png")
        page.feedTitle = "New Journal"
        try await store.record(page, for: Refresher.request(for: feed, direction: .newer, cursor: nil, now: start), sourceID: feed.id)
        let updated = try #require(try await store.source(id: feed.id))
        #expect(updated.title == "New Journal")
        #expect(updated.colorIndex == 4)
        #expect(updated.choices == edits)
        let row = try #require(try await store.rows().first)
        #expect(row.sourceTitle == "Weekend")
        #expect(row.colorIndex == 1)
        #expect(row.feedPicture == "leaf.fill")
        #expect(row.authorName == "Writer")
        #expect(try await store.deskTally().serviceSources[.rss]?.first?.title == "Weekend")
        try await store.editFeed(updated, choices: FeedChoices(color: 1))
        let reset = try #require(try await store.rows().first)
        #expect(reset.sourceTitle == "New Journal")
        #expect(reset.colorIndex == 1)
        #expect(reset.feedPicture == nil)
        #expect(reset.authorAvatar == "https://example.com/new.png")
        try await store.delete(sourceID: feed.id)
        await #expect(throws: InfluxStore.FeedEditError.self) { try await store.editFeed(feed, choices: edits) }
        try await store.save(sources: [feed])
        #expect(try await store.source(id: feed.id)?.choices == FeedChoices())
    }

    @Test func premiumUpdatesTheOriginalOnAnEmptyPage() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [feed])
        try await store.editFeed(feed, choices: edits)
        let address = try #require(feed.url)
        var page = ArticlePage(articles: [], next: "next")
        page.publishers = [address: .init(title: "New name", icon: nil)]
        _ = try await Refresher(store: store).recordServed(page, after: nil, key: "sample", server: "https://example.com", now: start)
        let updated = try #require(try await store.source(id: feed.id))
        #expect(updated.choices == edits)
        #expect(updated.title == "New name")
    }

    @Test func upgradePreservesNamesOfUnknownOriginUntilReset() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "v38: sammy outbox origin")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO source (id, kind, title, colorIndex) VALUES (?, 'rss', 'Weekend', 1)",
                           arguments: [feed.id])
        }
        try Schema.migrator.migrate(queue)
        try queue.write { db in
            try InfluxStore.updatePublisher(feed.id, title: "Journal", icon: nil, db, at: start)
            let source = try #require(try Source.fetchOne(db, key: feed.id))
            #expect(source.displayTitle == "Weekend")
            #expect(source.title == "Journal")
            #expect(try FeedStyle.stored(feed.id, db)?.title?.value == "Weekend")
        }
    }

    @Test func upgradeReconcilesAnOpaqueSettingAlreadyOnTheOldDevice() throws {
        for mode in ["earlier", "equal", "later", "edited", "reset"] {
            let queue = try DatabaseQueue()
            try Schema.migrator.migrate(queue, upTo: "v38: sammy outbox origin")
            try queue.write { db in
                let date = start.addingTimeInterval(mode == "later" ? 3 : mode == "equal" ? 2 : 0)
                var saved = try FeedStyle.legacy("Weekend", db, at: date)
                let title: String? = mode == "edited" ? "Chosen" : mode == "reset" ? nil : "Weekend"
                saved.change(from: FeedChoices(title: "Weekend"),
                             to: FeedChoices(title: title, color: 2, picture: "leaf.fill"), at: start, device: "other")
                try SyncedSetting(key: FeedStyle.prefix + feed.id, value: JSONEncoder().encode(saved)).insert(db)
                // Reimport on v38 reuses the ID but leaves the setting alone.
                try db.execute(sql: "INSERT INTO source (id, kind, title, colorIndex) VALUES (?, 'rss', 'Journal', 1)",
                               arguments: [feed.id])
                try SyncLog.recordChange(db, .source, key: feed.id, at: start.addingTimeInterval(2))
            }
            try Schema.migrator.migrate(queue)
            try queue.write { db in
                let source = try #require(try Source.fetchOne(db, key: feed.id))
                let title: String? = mode == "edited" ? "Chosen" : mode == "reset" ? nil : mode == "earlier" ? "Journal" : "Weekend"
                #expect(source.choices == FeedChoices(title: title, color: 2, picture: "leaf.fill"))
                #expect(try FeedStyle.stored(feed.id, db) == source.style)
                if mode == "earlier" {
                    let name = SyncRecord.name(type: .setting, key: FeedStyle.prefix + feed.id)
                    #expect(try SyncWork.record(named: name, db) != nil)
                }
            }
        }
    }

    @Test func newerLegacyLabelWinsRegardlessOfUpgradeOrderButLosesToReset() throws {
        func upgraded(_ title: String, _ date: Date) throws -> DatabaseQueue {
            let queue = try DatabaseQueue()
            try Schema.migrator.migrate(queue, upTo: "v38: sammy outbox origin")
            try queue.write { db in
                try db.execute(sql: "INSERT INTO source (id, kind, title, colorIndex) VALUES (?, 'rss', ?, 1)",
                               arguments: [feed.id, title])
                try SyncLog.recordChange(db, .source, key: feed.id, at: date)
            }
            try Schema.migrator.migrate(queue)
            return queue
        }
        let newer = start.addingTimeInterval(2)
        let a = try upgraded("Weekend", start), b = try upgraded("Journal", newer)
        let name = SyncRecord.name(type: .source, key: feed.id)
        let modern = try b.write { db in try #require(try SyncWork.record(named: name, db)).record }
        let legacy = SourcePayload(source: feed, modifiedAt: newer, hasFeedChoices: nil)
        let old = SyncRecord(type: .source, key: feed.id, payload: try SyncCoding.encode(legacy, for: .source))
        for (queue, record) in [(a, old), (try upgraded("Weekend", start), modern)] {
            try queue.write { db in
                _ = try SyncWork.merge([FetchedSyncRecord(record: record, systemFields: Data())],
                                       deletions: [], db, at: newer, previewsPremium: false)
                let current = try #require(try Source.fetchOne(db, key: feed.id))
                #expect(current.displayTitle == "Journal")
                let style = try #require(current.style)
                var reset = FeedStyle()
                reset.change(from: current.choices, to: FeedChoices(), at: start, device: "other")
                #expect(style.merging(reset).title?.value == nil)
            }
        }
    }

    @Test func offlineRedirectAndRenameSurviveAConcurrentColorEdit() async throws {
        let a = try InfluxStore.inMemory(), b = try InfluxStore.inMemory()
        let server = InMemorySyncServer()
        let left = SyncCoordinator(store: a, server: server), right = SyncCoordinator(store: b, server: server)
        try await a.save(sources: [feed], at: start)
        try await left.sync()
        try await right.sync()
        let moved = "https://example.com/new"
        var page = FetchedPage(items: [], newer: nil, older: nil, movedTo: moved)
        page.feedTitle = "New Journal"
        let request = Refresher.request(for: feed, direction: .newer, cursor: nil, now: start.addingTimeInterval(1))
        try await a.record(page, for: request, sourceID: feed.id)
        try await b.editFeed(feed, choices: FeedChoices(color: 2), at: start.addingTimeInterval(2))
        try await right.sync()
        for _ in 0..<3 {
            try await left.sync()
            try await right.sync()
        }
        for store in [a, b] {
            let current = try #require(try await store.source(id: feed.id))
            #expect(current.url == moved)
            #expect(current.title == "New Journal")
            #expect(current.displayColor == 2)
            #expect(try await store.pendingSyncChanges().isEmpty)
        }
    }

    @Test func publisherRenameCannotResubscribeAfterADeletion() async throws {
        let a = try InfluxStore.inMemory(), b = try InfluxStore.inMemory()
        let server = InMemorySyncServer()
        let left = SyncCoordinator(store: a, server: server), right = SyncCoordinator(store: b, server: server)
        try await a.save(sources: [feed], at: start)
        try await left.sync()
        try await right.sync()
        try await a.delete(sourceID: feed.id, at: start.addingTimeInterval(1))
        try await left.sync()
        var page = FetchedPage(items: [], newer: nil, older: nil)
        page.feedTitle = "Renamed"
        let request = Refresher.request(for: feed, direction: .newer, cursor: nil, now: start.addingTimeInterval(2))
        try await b.record(page, for: request, sourceID: feed.id)
        #expect(try await b.source(id: feed.id)?.title == "Renamed")
        try await right.sync()
        try await left.sync()
        #expect(try await a.sources().isEmpty)
        #expect(try await b.sources().isEmpty)
    }

    @Test func devicesMergeIndependentFieldsAndStaleEditorTouchesOnlyItsChange() async throws {
        let a = try InfluxStore.inMemory(), b = try InfluxStore.inMemory()
        let server = InMemorySyncServer()
        let first = SyncCoordinator(store: a, server: server), second = SyncCoordinator(store: b, server: server)
        func settle() async throws {
            for _ in 0..<3 {
                try await first.sync()
                try await second.sync()
            }
        }
        try await a.save(sources: [feed], at: start)
        try await settle()
        try await a.editFeed(feed, choices: FeedChoices(title: edits.title), at: start)
        try await b.editFeed(feed, choices: FeedChoices(color: 1), at: start)
        try await settle()
        try await a.editFeed(feed, choices: FeedChoices(picture: edits.picture), at: start)
        try await settle()
        for store in [a, b] {
            #expect(try await store.source(id: feed.id)?.choices == edits)
            #expect(try await store.pendingSyncChanges().isEmpty)
        }
        let current = try #require(try await a.source(id: feed.id))
        try await a.editFeed(current, choices: FeedChoices(), at: start.addingTimeInterval(2))
        try await b.editFeed(current, choices: FeedChoices(title: "Older", color: 1), at: start.addingTimeInterval(1))
        try await settle()
        #expect(try await b.source(id: feed.id)?.choices == FeedChoices())
        #expect(try await a.source(id: feed.id)?.choices == FeedChoices())
    }

    private struct OldSource: Codable {
        var id: String
        var kind: Source.Kind
        var title: String
        var url: String?
        var colorIndex: Int
    }
    private struct OldPayload: Codable {
        var source: OldSource
        var modifiedAt: Date
    }

    @Test func oldReimportAfterColorOnlyEditSurvivesPublisherRefresh() async throws {
        for newer in [false, true] {
            let store = try InfluxStore.inMemory()
            try await store.save(sources: [feed], at: start)
            try await store.editFeed(feed, choices: FeedChoices(color: 2), at: start)
            let name = SyncRecord.name(type: .source, key: feed.id)
            var record = try #require(try await store.syncRecordToSend(named: name)).record
            // A v38 reader knows nothing about color overrides. It either
            // relays the source or deletes and reimports it with an OPML name.
            var old = try JSONDecoder().decode(OldPayload.self, from: record.payload)
            if newer {
                old.source.title = "Weekend"
                old.modifiedAt = start.addingTimeInterval(1)
            }
            record.payload = try SyncCoding.encode(old, for: .source)
            _ = try await store.mergeSyncRecords([FetchedSyncRecord(record: record, systemFields: Data())])
            let accepted = try #require(try await store.source(id: feed.id))
            var page = FetchedPage(items: [], newer: nil, older: nil)
            page.feedTitle = "Publisher"
            let request = Refresher.request(for: accepted, direction: .newer, cursor: nil, now: start.addingTimeInterval(2))
            try await store.record(page, for: request, sourceID: feed.id)
            let result = try #require(try await store.source(id: feed.id))
            #expect(result.title == "Publisher")
            #expect(result.displayTitle == (newer ? "Weekend" : "Publisher"))
            #expect(result.choices == FeedChoices(title: newer ? "Weekend" : nil, color: 2))
            let outgoing = try #require(try await store.syncRecordToSend(named: name)).record
            #expect(SyncCoding.decode(SourcePayload.self, from: outgoing.payload)?.source.choices == result.choices)
        }
    }

    @Test func oldWriterDropsTheNewFieldsButAFreshInstallRecoversThemInEitherOrder() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [feed], at: start)
        try await store.editFeed(feed, choices: edits, at: start)
        var records = [FetchedSyncRecord]()
        for change in try await store.pendingSyncChanges() {
            var record = try #require(try await store.syncRecordToSend(named: change.name)).record
            if change.type == .source {
                let modern = try #require(SyncCoding.decode(SourcePayload.self, from: record.payload))
                #expect(modern.source.choices == edits)
                var old = try JSONDecoder().decode(OldPayload.self, from: record.payload)
                old.source.title = "Renamed"
                old.modifiedAt = start.addingTimeInterval(5)
                record.payload = try SyncCoding.encode(old, for: .source)
                #expect(SyncCoding.decode(SourcePayload.self, from: record.payload)?.source.style == nil)
            } else {
                let old = try JSONDecoder().decode(SettingPayload.self, from: record.payload)
                record.payload = try SyncCoding.encode(old, for: .setting)
            }
            records.append(FetchedSyncRecord(record: record, systemFields: Data()))
        }
        for order in [records, Array(records.reversed())] {
            let fresh = try InfluxStore.inMemory()
            _ = try await fresh.mergeSyncRecords(order)
            let source = try #require(try await fresh.source(id: feed.id))
            #expect(source.choices == edits)
            #expect(source.title == "Renamed")
        }
    }
}
