import Foundation
import Testing
@testable import InfluxKit

/// A source's title follows what its service lists for it now, e.g. a
/// Sammy feed the server renamed after it was added (#435).
@Suite struct SourceTitleTests {
    private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

    private static let picks = Source(
        id: "sammy:sub42@example.com:feed:f1", kind: .sammyFeed, accountID: "sub42@example.com",
        title: "Authored posts", url: "https://example.com/api/v1/feeds/f1", colorIndex: 4, itemKind: .post
    )
    private static let reads = Source(
        id: "sammy:sub42@example.com:feed:f2", kind: .sammyFeed, accountID: "sub42@example.com",
        title: "Longreads", url: "https://example.com/api/v1/feeds/f2", colorIndex: 7, itemKind: .article
    )

    /// Sends every pending change, as a sync would, so a test sees only
    /// the changes made after it.
    private func sendPending(_ store: InfluxStore) async throws {
        for change in try await store.pendingSyncChanges() {
            guard let record = try await store.syncRecordToSend(named: change.name) else { continue }
            try await store.didSaveSyncRecords([SavedSyncRecord(name: change.name, version: record.version, systemFields: Data())])
        }
    }

    private func pendingSources(_ store: InfluxStore) async throws -> [String] {
        try await store.pendingSyncChanges().filter { $0.type == .source }.map(\.name).sorted()
    }

    @Test func onlyATitleThatDiffersChangesAndNothingElseOfTheSource() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [Self.picks, Self.reads], at: t0)
        try await sendPending(store)

        // The server lists its own colours and no item kinds; only the
        // titles are taken.
        var renamed = Self.picks
        renamed.title = "My posts"
        renamed.colorIndex = 0
        renamed.itemKind = nil
        renamed.url = "https://example.com/api/v1/feeds/elsewhere"
        var same = Self.reads
        same.colorIndex = 0
        let changed = try await store.updateTitles(from: [renamed, same], at: t0.addingTimeInterval(60))

        #expect(changed == [Self.picks.id])
        var expected = Self.picks
        expected.title = "My posts"
        let stored = try await store.sources()
        #expect(stored.first { $0.id == Self.picks.id } == expected)
        #expect(stored.first { $0.id == Self.reads.id } == Self.reads)
    }

    @Test func aSourceThatIsNotStoredIsNotAdded() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [Self.reads], at: t0)
        try await sendPending(store)

        var unadded = Self.picks
        unadded.title = "My posts"
        #expect(try await store.updateTitles(from: [unadded], at: t0.addingTimeInterval(60)).isEmpty)
        #expect(try await store.sources() == [Self.reads])
        #expect(try await pendingSources(store).isEmpty)
    }

    @Test func aRenameGoesToICloudAndTheSameTitleSendsNothing() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [Self.picks, Self.reads], at: t0)
        try await sendPending(store)

        // The same titles again change nothing, so nothing goes up.
        #expect(try await store.updateTitles(from: [Self.picks, Self.reads], at: t0.addingTimeInterval(30)).isEmpty)
        #expect(try await pendingSources(store).isEmpty)

        var renamed = Self.picks
        renamed.title = "My posts"
        try await store.updateTitles(from: [renamed], at: t0.addingTimeInterval(60))
        let name = SyncRecord.name(type: .source, key: Self.picks.id)
        #expect(try await pendingSources(store) == [name])
        let record = try #require(try await store.syncRecordToSend(named: name))
        let sent = try #require(SyncCoding.decode(SourcePayload.self, from: record.record.payload))
        #expect(sent.source.title == "My posts")
        #expect(sent.source.colorIndex == Self.picks.colorIndex)
        #expect(sent.modifiedAt == t0.addingTimeInterval(60))
    }
}
