import Foundation
import GRDB
import Testing
@testable import InfluxKit

@Suite struct PostTranslationTests {
    @Test func protectsDestinationsAndRecomputesUTF16Offsets() throws {
        let text = "Visitez ici avec @ami@example.com #été `git pull` https://example.com/test"
        let link = Item.Link(start: 8, length: 3, url: "https://example.com/other")
        let input = try #require(TranslationGuard(text, links: [link]))
        let output = input.masked.replacingOccurrences(of: "Visitez", with: "👋 Visit")
        let restored = try #require(input.restored(output))
        #expect(restored.body == text.replacingOccurrences(of: "Visitez", with: "👋 Visit"))
        #expect(restored.links == [.init(start: "👋 Visit ".utf16.count, length: 3, url: link.url)])
        #expect(input.restored(output + " ⟦0⟧") == nil)
        #expect(input.restored(output.replacingOccurrences(of: "⟦0⟧", with: "")) == nil)
        #expect(input.restored(output + " https://example.com") == nil)
        #expect(input.restored(output + " #new") == nil)
        #expect(input.restored(output + " @someone") == nil)
        #expect(input.restored(output + " `print(1)`") == nil)
        #expect(TranslationGuard("bad", links: [.init(start: 1, length: .max, url: link.url)]) == nil)
        #expect(TranslationGuard("Do not use ⟦0⟧") == nil)
        #expect(TranslationGuard("an unfinished `code") == nil)
    }

    @Test func rejectsUnboundedCodeAndProtectsCompleteCallsAndBlocks() throws {
        #expect(TranslationGuard("Le résultat est let x = 42") == nil)
        let text = "Appelez service.send(123) puis vérifiez.\n```swift\nlet x = 1\n```"
        let guarded = try #require(TranslationGuard(text))
        let translated = guarded.masked.replacingOccurrences(of: "Appelez", with: "Call")
        #expect(guarded.restored(translated)?.body == text.replacingOccurrences(of: "Appelez", with: "Call"))
        #expect(guarded.restored(translated + " let value = 2") == nil)
        #expect(guarded.restored(translated + " method()") == nil)
        #expect(guarded.restored(translated + " mailto:new@example.com") == nil)
        #expect(guarded.restored(translated + " <a>") == nil)
    }

    @Test func originalsFeedFiltersAndBothTextsAreSearchable() async throws {
        let store = try InfluxStore.inMemory()
        try await SeedFeed.load(into: store, count: 8, mixedLanguages: true)
        var row = try #require(try await store.rows().first { $0.body.contains("bateau") })
        row.translation = .init(source: "fr", target: "en", answer: .init(body: "The ferry just left"))
        #expect(row.shownBody == "The ferry just left")
        #expect(TimelineFilter([.init(pattern: "ferry", match: .keyword)]).apply(to: [row]).count == 1)
        #expect(TimelineFilter([.init(pattern: "bateau", match: .keyword)]).apply(to: [row]).isEmpty)
        row.translation?.mode = .original
        #expect(row.shownBody == row.body)
        #expect(try SearchableRows([row]).results(for: TimelineSearch("bateau ferry")).count == 1)
    }

    @Test func editDeletionAndSignOutEvictAnswersAndRejectLateWrites() async throws {
        let store = try InfluxStore.inMemory()
        try await SeedFeed.load(into: store, count: 8, mixedLanguages: true)
        let row = try #require(try await store.rows().first { $0.body.contains("bateau") && $0.kind == .post })
        let value = ReadingTranslation(source: "fr", target: "en", answer: .init(body: "The ferry just left"))
        try await store.saveTranslations([(row, false, value)])
        #expect(try await store.translations(for: [row], target: "en")[row.id]?[false] == value)
        #expect(try await store.translations(for: [row], target: "es").isEmpty)
        try await store.writer.write { db in
            try db.execute(sql: "UPDATE item SET body = 'Nouveau texte' WHERE id = ?", arguments: [row.id])
        }
        try await store.saveTranslations([(row, false, value)])
        func count() async throws -> Int? {
            try await store.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM localTranslation") }
        }
        #expect(try await count() == 0)
        let edited = try #require(try await store.rows().first { $0.id == row.id })
        try await store.saveTranslations([(edited, false, value)])
        #expect(try await count() == 1)
        try await store.delete(sourceID: row.sourceID)
        try await store.saveTranslations([(edited, false, value)])
        #expect(try await count() == 0)
        let remaining = try #require(try await store.rows().first)
        try await store.saveTranslations([(remaining, false, value)])
        #expect(try await count() == 1)
        _ = try await store.prune(now: remaining.sortDate.addingTimeInterval(60 * 86_400))
        #expect(try await count() == 0)
    }
}
