import Foundation
import GRDB
import Synchronization
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
private let source = Source(id: "mastodon:@me@example.social:home", kind: .mastodonHome, accountID: "@me@example.social", title: "Mastodon", colorIndex: 1)

private func post(_ remoteID: String, at offset: TimeInterval) -> Item {
    Item(
        sourceID: source.id, remoteID: remoteID, kind: .post, mergeKey: "post:\(remoteID)",
        authorName: "Ana Ruiz", authorHandle: "@ana", body: "Post \(remoteID)",
        publishedAt: t0.addingTimeInterval(offset), fetchedAt: t0.addingTimeInterval(offset)
    )
}

/// Which writes read an open timeline again.
@Suite struct TimelineRegionTests {
    /// Saving where the reader is happens at every pause in scrolling, and
    /// changes no row, so it must not read the timeline again.
    @Test func savingThePlaceReadsNoTimeline() async throws {
        let store = try InfluxStore.inMemory()
        let posts = (0..<4).map { post("p\($0)", at: Double($0 * 10)) }
        try await store.save(sources: [source])
        try await store.insert(posts)
        let reads = Mutex(0)
        let observation = InfluxStore.rowsObservation(inView: SavedView.allID)
            .handleEvents(willFetch: { reads.withLock { $0 += 1 } })
        var values = observation.values(in: store.writer).makeAsyncIterator()
        #expect(try await values.next()?.count == 4)
        let before = reads.withLock { $0 }
        for (n, row) in try await store.rows().dropFirst().enumerated() {
            let at = t0.addingTimeInterval(Double(100 + n))
            _ = try await store.moveReadingPlace(viewID: SavedView.allID, to: (row.sortDate, row.mergeKey), at: at)
            #expect(try await store.moveLastReadMarker(viewID: SavedView.allID, to: (row.sortDate, row.mergeKey), at: at, passedPosts: [row.mergeKey]))
        }
        // iCloud taking them changes no row either.
        let saved = try await store.pendingSyncChanges().map { SavedSyncRecord(name: $0.name, version: 0, systemFields: Data("1".utf8)) }
        #expect(!saved.isEmpty)
        try await store.didSaveSyncRecords(saved)
        #expect(reads.withLock { $0 } == before)
        // A new post does, once.
        try await store.insert([post("new", at: 50)])
        #expect(try await values.next()?.count == 5)
        #expect(reads.withLock { $0 } == before + 1)
    }
}
