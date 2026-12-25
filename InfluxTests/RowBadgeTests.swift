import CoreGraphics
import Foundation
import Testing
import InfluxKit
@testable import Influx

/// A scored article's row: the badge capsule sits on its own line above
/// the title, VoiceOver reads it, and the glyph in the text stays.
@Suite struct RowBadge {
    private func row(badge: Item.Badge?) async throws -> TimelineRow {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "sammy:s@example.com:feed:f1", kind: .sammyFeed, accountID: "s@example.com", title: "Movies: first scores", colorIndex: 3)
        try await store.save(sources: [source])
        try await store.insert([Item(
            sourceID: source.id, remoteID: "urn:uuid:1", kind: .article, mergeKey: "urn:uuid:1",
            authorName: "Movies: first scores", authorHandle: "example.com", title: "Example Film",
            body: "🟢 74 · Out Oct 24, 2026. Critics call it a patient, beautifully shot ghost story.",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000), fetchedAt: Date(timeIntervalSince1970: 1_800_000_100),
            badge: badge
        )])
        return try #require(try await store.rows().first)
    }

    @Test func theBadgeSitsAboveTheTitleAndIsSpoken() async throws {
        let environment = RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography(scale: 1))
        let scored = try await row(badge: Item.Badge(text: "74", tone: .favorable))
        let plain = try await row(badge: nil)
        let geometry = RowLayout.geometry(for: scored, in: environment)
        let badge = try #require(geometry.badge)
        let title = try #require(geometry.title)
        #expect(badge.width >= badge.height)
        for score in [Item.Badge(text: "74", tone: .favorable), Item.Badge(text: "54", tone: .mixed), Item.Badge(text: "31", tone: .unfavorable)] {
            let article = try await row(badge: score)
            for dark in [false, true] {
                let style = RowEnvironment(width: 390, scale: 2, dark: dark, typography: Typography(scale: 1))
                let layout = RowLayout.geometry(for: article, in: style)
                #expect(RowRenderer.render(article, geometry: layout, in: style)?.image != nil)
            }
        }
        #expect(badge.maxY < title.minY)
        #expect(badge.minX == title.minX)
        // The row grows by the badge's line, and nothing else moves.
        let without = RowLayout.geometry(for: plain, in: environment)
        #expect(without.badge == nil)
        #expect(geometry.height > without.height)
        #expect(RowText.accessibilityLabel(scored).contains("Score 74, favorable. Example Film"))
        #expect(RowText.accessibilityLabel(scored).contains("🟢 74"))
        #expect(!RowText.accessibilityLabel(plain).contains("Score"))
    }
}
