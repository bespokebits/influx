import Foundation
import Synchronization
import Testing
@testable import InfluxKit

/// Which posts a timeline finds the language of, and when.
@Suite struct PostLanguagesTests {
    /// Counts the texts it was asked about.
    private final class Reader: Sendable {
        let read = Mutex<[String]>([])
        var count: Int { read.withLock { $0.count } }
        var languages: PostLanguages {
            PostLanguages { [self] text in
                read.withLock { $0.append(text.body) }
                return text.body.contains("bateau") ? "fr" : text.body.isEmpty ? nil : "en"
            }
        }
    }

    /// `count` posts, each with its own text as real ones have, every other
    /// one in French. Without a store: writing ten thousand posts would hold
    /// up the tests that run beside these.
    private func rows(_ count: Int, editing edited: Int? = nil) -> [TimelineRow] {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        return (0..<count).map { index in
            let date = start.addingTimeInterval(Double(index) * 60), url = "https://example.com/\(index)"
            let body = index == edited ? "The boats are back." : index.isMultiple(of: 2) ? "Le bateau \(index) vient de partir." : "Boat \(index) just left."
            return TimelineRow(
                id: Int64(index + 1), kind: .post, mergeKey: url, sourceID: "s1", sourceTitle: "Home", colorIndex: 0,
                authorName: "Port", authorHandle: "@port.example", title: nil, body: body, url: url,
                publishedAt: date, sortDate: date, boostedBy: [], replyToHandle: nil, linkCard: nil,
                media: [], isRead: false, viewer: nil, links: []
            )
        }
    }

    private func offers(_ languages: PostLanguages, _ rows: [TimelineRow], previous: [TimelineRow] = [], reader: String?,
                        saved: [Int64: [Bool: ReadingTranslation]] = [:], target: String = "en", never: Set<String> = []) -> [TimelineRow] {
        languages.offers(in: rows, saved: saved, previous: previous, reader: reader, target: target, never: never)
    }

    @Test func aLongTimelineWaitsOnlyForThePostsNearTheReaderAndTheNewest() throws {
        let rows = rows(10_000)
        let reader = Reader(), languages = reader.languages
        let middle = rows.count / 2
        let shown = offers(languages, rows, reader: rows[middle].mergeKey)
        #expect(shown.count == 10_000)
        // In numbers, so that widening the reach has to change this too.
        #expect(reader.count <= 400)
        for index in [middle - PostLanguages.near, middle, middle + PostLanguages.near, rows.count - 1] {
            #expect((shown[index].translation?.source == "fr") == rows[index].body.contains("bateau"))
        }
        #expect(shown[0..<(middle - PostLanguages.near)].allSatisfy { $0.translation == nil && $0.quoteTranslation == nil })

        // The same rows again, and with one more: nothing is found twice.
        let before = reader.count
        _ = offers(languages, rows, previous: shown, reader: rows[middle].mergeKey)
        #expect(reader.count == before)
        _ = offers(languages, Array(rows.dropLast()), previous: shown, reader: rows[middle].mergeKey)
        #expect(reader.count <= before + 2)
    }

    @Test func aTimelineAsShortAsTheOpeningWindowIsReadWhole() throws {
        let rows = rows(81)
        let shown = offers(Reader().languages, rows, reader: nil)
        for (row, offered) in zip(rows, shown) {
            #expect((offered.translation?.source == "fr") == row.body.contains("bateau"))
        }
    }

    @Test func lookingAheadFindsTheRowsTheReaderScrollsIntoNext() throws {
        let rows = rows(2_000)
        let reader = Reader(), languages = reader.languages
        let middle = rows.count / 2, key = rows[middle].mergeKey
        let shown = offers(languages, rows, reader: key)
        #expect(languages.lookAhead(in: shown, reader: key, target: "en", never: []))
        let ahead = offers(languages, shown, previous: shown, reader: key)
        for index in (middle - PostLanguages.wide)...(middle + PostLanguages.wide) {
            #expect((ahead[index].translation?.source == "fr") == rows[index].body.contains("bateau"))
        }
        #expect(!languages.lookAhead(in: ahead, reader: key, target: "en", never: []))
        #expect(reader.count < rows.count)

        // Gone elsewhere, the rows left behind keep what they offer.
        let away = offers(languages, ahead, previous: ahead, reader: rows[0].mergeKey)
        #expect(away[middle - PostLanguages.wide...middle].map(\.translation) == ahead[middle - PostLanguages.wide...middle].map(\.translation))
    }

    @Test func anotherLanguageOrOneNeverTranslatedNeedsNoSecondLook() throws {
        let rows = rows(300)
        let reader = Reader(), languages = reader.languages
        _ = offers(languages, rows, reader: nil)
        let before = reader.count
        #expect(offers(languages, rows, reader: nil, never: ["fr"]).allSatisfy { $0.translation == nil })
        let french = offers(languages, rows, reader: nil, target: "fr")
        #expect(french.suffix(PostLanguages.near).contains { $0.translation?.source == "en" })
        #expect(!french.contains { $0.translation?.source == "fr" })
        #expect(reader.count == before)
    }

    @Test func savedAnswersShowHoweverFarAway() throws {
        let rows = rows(2_000)
        let far = try #require(rows.first { $0.body.contains("bateau") })
        let answer = ReadingTranslation(source: "fr", target: "en", answer: .init(body: "The ferry just left"))
        let languages = Reader().languages
        var shown = offers(languages, rows, reader: nil, saved: [far.id: [false: answer]])
        let index = try #require(shown.firstIndex { $0.id == far.id })
        #expect(shown[index].shownBody == "The ferry just left")
        // The reader's choice of the original holds through a refresh.
        shown[index].translation?.mode = .original
        let again = offers(languages, rows, previous: shown, reader: nil, saved: [far.id: [false: answer]])
        #expect(again[index].shownBody == far.body)
        #expect(offers(languages, rows, reader: nil, saved: [far.id: [false: answer]], never: ["fr"])[index].translation == nil)
    }

    @Test func anEditedPostDropsItsOldOffer() throws {
        let rows = rows(2_000)
        let languages = Reader().languages
        let key = rows[rows.count / 2].mergeKey
        let shown = offers(languages, rows, reader: key)
        let index = try #require(shown.firstIndex { $0.translation != nil })
        let edited = self.rows(2_000, editing: index)
        #expect(offers(languages, edited, previous: shown, reader: rows[0].mergeKey)[index].translation == nil)
    }
}
