// A Mac timeline row's VoiceOver text.
#if os(macOS)
import AppKit
import InfluxKit
import Testing
@testable import Influx

@MainActor
@Suite struct TimelineItemTests {
    private func row(_ body: String) async throws -> TimelineRow {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [Source(id: "m", kind: .mastodonHome, accountID: "a", title: "S", colorIndex: 0)])
        try await store.insert([Item(sourceID: "m", remoteID: "1", kind: .post, mergeKey: "https://example.social/1",
                                     authorName: "Ana", authorHandle: "@ana@example.social", body: body,
                                     publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                     fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))])
        return try #require(try await store.rows().first)
    }

    /// Written when VoiceOver asks for it, not for every row a scroll brings
    /// on screen.
    @Test func aRowsVoiceOverTextIsWrittenOnlyWhenAskedFor() async throws {
        let first = try await row("Hello there"), second = try await row("Goodbye")
        let item = TimelineItem()
        var written = 0
        for row in [first, second] {
            item.show(nil, label: {
                written += 1
                return RowText.accessibilityLabel(row)
            })
        }
        #expect(written == 0)
        // The row shown last, as a cell is used again.
        let label = item.view.accessibilityLabel()
        #expect(label == RowText.accessibilityLabel(second))
        #expect(written == 1)
    }
}
#endif
