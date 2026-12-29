#if DEBUG
import Foundation
import InfluxKit

/// A deterministic feed for the UI tests. Populate the same local table
/// that an earlier visit would have filled, before the timeline opens.
enum TranslationSample {
    @MainActor static var loading: Task<Void, Error>?
    static func load(_ store: InfluxStore) async throws {
        let messages = [
            ("Noa", "I finally found the typo. It was in the name of the test."),
            ("Léo", "Avez-vous essayé de le faire sans connexion à Internet ?"),
            ("Yui", "大雨のため、本日の花火大会は来週に延期されました。"),
            ("Kira", "Der Streik fällt aus. Alle Züge fahren nach Plan."),
            ("Wes", "The first ferry is running again. I can hear it from the kitchen.")
        ]
        let quote = Item.Quote(mergeKey: "quote", url: "https://example.com/quote", authorName: "Inés",
                               authorHandle: "@ines.example", body: "Le pedí que encontrara el fallo. Hasta escribió la prueba.")
        let origin = SeedFeed.sources[0]
        try await store.save(sources: [origin])
        let items = messages.enumerated().map { index, entry in
            let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 180)
            let url = "https://example.com/\(index)"
            return Item(sourceID: origin.id, remoteID: String(index), kind: .post, mergeKey: url,
                        authorName: entry.0, authorHandle: "@\(entry.0.lowercased()).example", body: entry.1,
                        url: url, publishedAt: date, fetchedAt: date, quote: index == 1 ? quote : nil, viewer: .init())
        }
        try await store.insert(items)
        let preferences = TranslationPreferences(target: "en")
        let engine = PostTranslator(engine: SampleTranslation())
        let rows = await PostTranslator.project(try await store.rows(), store: store, preferences: preferences)
        var values: [(TimelineRow, Bool, ReadingTranslation)] = []
        for row in rows {
            for quote in [false, true] {
                guard let value = row[translatingQuote: quote], let input = row.translationInput(quote: quote) else { continue }
                let answer = try await engine.resolve(value, input: input)
                values.append((row, quote, answer))
            }
        }
        try await store.saveTranslations(values)
    }
}
#endif
