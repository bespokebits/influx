import Foundation
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

private func row(_ key: String, body: String = "Text", boostedBy: [String] = []) -> TimelineRow {
    TimelineRow(
        id: 1, kind: .post, mergeKey: key, sourceID: "s", sourceTitle: "Source", colorIndex: 0,
        authorName: "Ana Ruiz", authorHandle: "@ana", title: nil, body: body, url: nil,
        publishedAt: t0, sortDate: t0, boostedBy: boostedBy, replyToHandle: nil,
        linkCard: nil, media: [], quote: nil, isRead: false, viewer: nil, links: []
    )
}

@Suite struct TimelineDiffs {
    @Test func firstLoadInsertsEverythingAndAppendsNothing() {
        let diff = TimelineDiff(from: [], to: [row("a"), row("b")])
        #expect(diff.inserted == [0, 1])
        #expect(diff.appendedAtEnd == 0)
        #expect(diff.removed.isEmpty)
    }

    @Test func rowsPlacedAmongOlderOnesAreInsertedNotAppended() {
        let diff = TimelineDiff(from: [row("a"), row("c")], to: [row("a"), row("b"), row("c"), row("d")])
        #expect(diff.inserted == [1, 3])
        #expect(diff.appendedAtEnd == 1)
    }

    @Test func aNewBoostChangesTheRowWithoutReplacingIt() {
        let diff = TimelineDiff(from: [row("a")], to: [row("a", boostedBy: ["Sam Okafor"])])
        #expect(diff.inserted.isEmpty)
        #expect(diff.changed == [0])
    }

    @Test func sortDateChangesAreReportedEvenWhenTheRowKeepsItsIndex() {
        let rows = [timelineRow("a", at: 1), timelineRow("b", at: 2), timelineRow("c", at: 3)]
        let moved = timelineRow("b", at: 2.5)
        #expect(TimelineDiff(from: rows, to: [rows[0], moved, rows[2]]).changed == [1])
        let earlier = timelineRow("c", at: 0)
        #expect(TimelineDiff(from: rows, to: [earlier, rows[0], moved]).changed == [0, 2])
    }

    @Test func goneRowsAreRemoved() {
        let diff = TimelineDiff(from: [row("a"), row("b"), row("c")], to: [row("a"), row("c")])
        #expect(diff.removed == ["b"])
        #expect(diff.isEmpty == false)
        #expect(TimelineDiff(from: [row("a")], to: [row("a")]).isEmpty)
    }

    @Test func swappingUnchangedRowsIsAChange() {
        let diff = TimelineDiff(from: [row("a"), row("b"), row("c")], to: [row("b"), row("a"), row("c")])
        #expect(diff.reordered)
        #expect(diff.isEmpty == false)
        #expect(diff.inserted.isEmpty && diff.changed.isEmpty && diff.removed.isEmpty)
        // Inserts and removals alone don't reorder what is kept.
        #expect(TimelineDiff(from: [row("a"), row("b"), row("c")], to: [row("a"), row("x"), row("c")]).reordered == false)
    }

    /// The rows at both ends are matched in place, and only the rest by key:
    /// the answer is the plain comparison's, whatever changed.
    @Test func everyKindOfChangeReadsAsComparingEveryRowByKeyDoes() {
        var random = SeededRandom(state: 7)
        var differing = 0
        for round in 0..<4_000 {
            let old = (0..<Int.random(in: 0...14, using: &random)).map { row("k\($0)") }
            var new = old
            for _ in 0..<Int.random(in: 0...5, using: &random) {
                let at = Int.random(in: 0...new.count, using: &random)
                switch Int.random(in: 0..<6, using: &random) {
                case 0: new.insert(row("n\(round)-\(random.next())"), at: at)
                case 1 where at < new.count: new.remove(at: at)
                case 2 where at < new.count: new[at] = row(new[at].mergeKey, body: "Edited")
                case 3 where at < new.count:
                    let moved = new.remove(at: at)
                    new.insert(moved, at: Int.random(in: 0...new.count, using: &random))
                case 4: new.append(row("e\(round)-\(random.next())"))
                case 5 where Int.random(in: 0..<10, using: &random) == 0: new.shuffle(using: &random)
                default: break
                }
            }
            let diff = TimelineDiff(from: old, to: new)
            if !Self.matches(diff, old, new) { differing += 1 }
        }
        #expect(differing == 0)
    }

    /// Whether `diff` is what comparing every row by its key gives.
    private static func matches(_ diff: TimelineDiff, _ old: [TimelineRow], _ new: [TimelineRow]) -> Bool {
        let before = Dictionary(uniqueKeysWithValues: old.map { ($0.mergeKey, $0) })
        let after = Set(new.map(\.mergeKey))
        let inserted = new.indices.filter { before[new[$0].mergeKey] == nil }
        let lastKept = new.lastIndex { before[$0.mergeKey] != nil } ?? -1
        return diff.rows == new
            && diff.inserted == inserted
            && diff.changed == new.indices.filter { index in before[new[index].mergeKey].map { $0 != new[index] } ?? false }
            && diff.removed == old.map(\.mergeKey).filter { !after.contains($0) }
            && diff.appendedAtEnd == (old.isEmpty ? 0 : inserted.count { $0 > lastKept })
            && diff.reordered == (old.map(\.mergeKey).filter(after.contains) != new.map(\.mergeKey).filter { before[$0] != nil })
    }
}

/// The same numbers on every run.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct SeedBatches {
    @Test func newerBatchesFollowTheDateAndNeverCollide() async throws {
        let store = try InfluxStore.inMemory()
        try await SeedFeed.load(into: store, count: 100)
        let last = try #require(try await store.rows().last)
        let first = SeedFeed.newer(count: 20, after: last.sortDate, batch: 1)
        let second = SeedFeed.newer(count: 20, after: last.sortDate, batch: 2)
        #expect(first.allSatisfy { $0.sortDate > last.sortDate })
        let before = try await store.rows().count
        #expect(try await store.insert(first) == 20)
        #expect(try await store.insert(second) == 20)
        // Every item is a row of its own: the "N newer" pill counts rows.
        #expect(try await store.rows().count == before + 40)
        #expect(try await store.rows().suffix(5).allSatisfy { $0.sortDate > last.sortDate })
    }
}
