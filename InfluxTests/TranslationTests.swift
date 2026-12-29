import Foundation
import InfluxKit
import Testing
@testable import Influx

@Suite struct TranslationTests {
    private struct Fake: PostTranslationEngine {
        let output: Result<String, TranslationFailure>
        func translate(_ text: String, from source: String, to target: String) async throws -> String {
            try output.get()
        }
    }

    @Test func onlyConfidentForeignWordsQualify() {
        let english = TranslationPreferences(target: "en", never: ["de"])
        for text in ["Bof.", "Bof. https://example.org", "@testexample #programming", "@demo Swift 6で `async let` 試した？ #iOS",
                     "The station is closed for repairs.", "Der Streik fällt aus. Alle Züge fahren nach Plan."] {
            #expect(english.candidate(.init(body: text)) == nil)
        }
        #expect(english.candidate(.init(body: "Le pont rouvrira lundi aux vélos uniquement."))?.source == "fr")
    }

    @Test func unsafeOrUnchangedAnswersAreNotOffered() async throws {
        let input = TranslatedText(body: "Le pont rouvrira lundi matin.")
        for output in [input.body, "", "The bridge reopens Monday. #new", "Visit https://example.com for details"] {
            let engine = PostTranslator(engine: Fake(output: .success(output)))
            let value = try await engine.resolve(.init(source: "fr", target: "en"), input: input)
            #expect(value.label == nil)
            #expect(value.answer == nil)
        }
    }

    @Test func cancellationAndEngineFailureKeepTheOriginal() async throws {
        struct Interrupted: PostTranslationEngine {
            func translate(_ text: String, from source: String, to target: String) async throws -> String {
                throw CancellationError()
            }
        }
        let input = TranslatedText(body: "Le pont rouvrira lundi matin.")
        let original = ReadingTranslation(source: "fr", target: "en")
        await #expect(throws: CancellationError.self) {
            try await PostTranslator(engine: Interrupted()).resolve(original, input: input)
        }
        let previous = UserDefaults.standard.string(forKey: "InfluxMissingLanguage")
        defer { UserDefaults.standard.set(previous, forKey: "InfluxMissingLanguage") }
        await #expect(throws: TranslationFailure.self) {
            try await PostTranslator(engine: Fake(output: .failure(.missing))).resolve(original, input: input)
        }
        #expect(UserDefaults.standard.string(forKey: "InfluxMissingLanguage") == "fr")
        #expect(original.shown == nil)
    }

    @Test func cancelledDownloadKeepsTheOfferWithoutRestarting() {
        var request = LanguageDownload(offer: "fr")
        #expect(request.configuration == nil)
        request.begin(target: "en")
        #expect(request.configuration != nil)
        request.finish(installed: false)
        #expect(request.offer == "fr")
        #expect(request.configuration == nil)
        request.begin(target: "en")
        request.finish(installed: true)
        #expect(request.offer == nil)
    }

    @Test func engineErrorsLeaveTheOriginalAndCanBeRetried() async throws {
        struct Failed: PostTranslationEngine {
            func translate(_ text: String, from source: String, to target: String) async throws -> String {
                throw CocoaError(.fileReadUnknown)
            }
        }
        let original = ReadingTranslation(source: "fr", target: "en")
        let input = TranslatedText(body: "Le pont rouvrira lundi matin.")
        await #expect(throws: CocoaError.self) {
            try await PostTranslator(engine: Failed()).resolve(original, input: input)
        }
        #expect(original.label == "Translate")
        let unsupported = try await PostTranslator(engine: Fake(output: .failure(.unsupported)))
            .resolve(original, input: input)
        #expect(unsupported.shown == nil && unsupported.label == nil)
    }

    @Test func articleKeepsOriginalDestinationAndTranslatesBothFields() async throws {
        let store = try InfluxStore.inMemory()
        let source = try #require(SeedFeed.sources.first { $0.kind == .rss })
        try await store.save(sources: [source])
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let address = "https://example.com/boats"
        let item = Item(sourceID: source.id, remoteID: "boats", kind: .article, mergeKey: address,
                        authorName: "Port", authorHandle: "", title: "Le retour des bateaux sur la rivière",
                        body: "Le premier bateau vient de partir et on entend la sirène depuis la cuisine.",
                        url: address, publishedAt: date, fetchedAt: date)
        try await store.insert([item])
        var row = try #require(try await store.rows().first)
        let input = try #require(row.translationInput(quote: false))
        let value = try await PostTranslator(engine: SampleTranslation()).resolve(.init(source: "fr", target: "en"), input: input)
        row.translation = value
        #expect(row.shownTitle == "The boats return to the river")
        #expect(row.shownBody.hasPrefix("The first ferry"))
        #expect(ItemMenu.text(of: row) == row.shownTitle! + "\n\n" + row.shownBody)
        #expect(ItemMenu.originalURL(row)?.absoluteString == address)
        try await store.saveTranslations([(row, false, value)])
        let original = try #require(try await store.item(id: row.id))
        #expect(original.title == item.title && original.body == item.body)
        let excluded = await PostTranslator.project([row], store: store, preferences: .init(target: "en", never: ["fr"]))
        #expect(excluded.first?.translation == nil)
    }

    @Test func twoIndependentActionsFitEvenAtLargeText() async throws {
        let store = try InfluxStore.inMemory()
        try await SeedFeed.load(into: store, count: 150)
        var row = try #require(try await store.rows().first { $0.quote?.isUnavailable == false })
        let body = TranslatedText(body: "We are arriving early.")
        row.translation = .init(source: "fr", target: "en", answer: body)
        row.quoteTranslation = .init(source: "ja", target: "en", answer: .init(body: "See you there."))
        #expect(ItemMenu.text(of: row) == body.body)
        #expect(RowText.accessibilityLabel(row).contains("Translated from"))
        #expect(RowHit.accessibilityActions(for: row).contains { $0.name == "Show original for quote" })
        for scale in [1.0, 3.1] {
            let env = RowEnvironment(width: 375, scale: 2, dark: false, typography: Typography(scale: scale))
            let layout = RowLayout.geometry(for: row, in: env)
            let mark = try #require(layout.translation), quote = try #require(layout.quoteTranslation)
            #expect(mark.height >= 44 && quote.height >= 44)
            #expect(mark.minY == layout.body.maxY)
            for action in layout.actions {
                #expect(!RowLayout.target(around: action).intersects(mark))
                #expect(!RowLayout.target(around: action).intersects(quote))
            }
            if case .translation(_, true) = RowHit.at(.init(x: quote.midX, y: quote.midY), in: row,
                                                     geometry: layout, typography: env.typography) {} else {
                Issue.record("The quote opened instead of switching languages")
            }
            var waiting = row
            waiting.translation?.mode = .waiting
            #expect(RowLayout.geometry(for: waiting, in: env).translation?.height == mark.height)
            #expect(waiting.shownQuote?.body == "See you there.")
        }
    }
}
