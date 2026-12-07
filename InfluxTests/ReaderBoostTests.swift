import Foundation
import Testing
import InfluxKit
@testable import Influx

/// The Reader names who boosted the opened post, as its timeline row does.
@Suite struct ReaderBoostLine {
    private let written = Date(timeIntervalSince1970: 1_800_000_000)

    private func post(source: String = "m", boostedBy: String?, boostedAfter seconds: TimeInterval = 0) -> Item {
        Item(sourceID: source, remoteID: "1", kind: .post, mergeKey: "https://example.social/1",
             authorName: "Ana", authorHandle: "@ana@example.social", body: "Hello",
             url: "https://example.social/@ana/1", publishedAt: written, fetchedAt: written.addingTimeInterval(7200),
             sortDate: written.addingTimeInterval(seconds), boostedBy: boostedBy)
    }

    /// The timeline's one row for `items`, which are copies of one post.
    private func row(_ items: [Item]) async throws -> TimelineRow {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: items.map {
            Source(id: $0.sourceID, kind: .mastodonHome, accountID: $0.sourceID, title: "S", colorIndex: 0)
        })
        try await store.insert(items)
        let rows = try await store.rows()
        #expect(rows.count == 1)
        return try #require(rows.first)
    }

    @Test func aPostNoOneBoostedHasNoLine() async throws {
        #expect(ReaderBoost.line(for: try await row([post(boostedBy: nil)])) == nil)
    }

    @Test func aBoostNamesItsBoosterAndWhenItWasBoosted() async throws {
        let row = try await row([post(boostedBy: "Mira Okonkwo", boostedAfter: 3600)])
        let line = try #require(ReaderBoost.line(for: row))
        let boosted = try #require(RowText.boostDate(row))
        #expect(line == "Boosted by Mira Okonkwo · 🚀 \(boosted.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
    }

    /// A boost with no time of its own (placed at the post's time, as a rich
    /// feed's repost is) names only the booster.
    @Test func aBoostWithoutItsOwnTimeNamesOnlyTheBooster() async throws {
        let row = try await row([post(boostedBy: "Mira Okonkwo", boostedAfter: 30)])
        #expect(ReaderBoost.line(for: row) == "Boosted by Mira Okonkwo")
    }

    /// A row joined from an unboosted copy and a boosted one is boosted,
    /// whichever copy the Reader opens.
    @Test func aJoinedRowKeepsTheBoostOfAnyCopy() async throws {
        let row = try await row([post(source: "a", boostedBy: nil), post(source: "b", boostedBy: "Mira Okonkwo", boostedAfter: 3600)])
        let line = try #require(ReaderBoost.line(for: row))
        #expect(line.hasPrefix("Boosted by Mira Okonkwo"))
    }
}
