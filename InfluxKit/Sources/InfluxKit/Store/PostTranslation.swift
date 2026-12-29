import Foundation
import GRDB

/// Local display material. Never part of Item, its sync records or diagnostics.
public struct TranslatedText: Codable, Hashable, Sendable {
    public var title: String?
    public var body: String
    public var links: [Item.Link]

    public init(title: String? = nil, body: String, links: [Item.Link] = []) {
        self.title = title
        self.body = body
        self.links = links
    }
}

public struct ReadingTranslation: Hashable, Sendable {
    public enum Mode: Sendable { case waiting, translated, original, rejected }
    public let source: String
    public let target: String
    public var answer: TranslatedText?
    public var mode: Mode

    public init(source: String, target: String, answer: TranslatedText? = nil) {
        self.source = source
        self.target = target
        self.answer = answer
        mode = answer == nil ? .waiting : .translated
    }

    public var shown: TranslatedText? { mode == .translated ? answer : nil }
    public var language: String { mode == .translated ? target : source }
}

extension TimelineRow {
    /// The post's own words, translated when the reader sees them so.
    public var postText: String { translation?.shown?.body ?? body }
    /// What the row shows as its text. A post marked adult or sensitive
    /// says so here, in the place of what the mark covers.
    public var shownBody: String {
        guard let contentWarning else { return postText }
        if contentWarning.coversText || postText.isEmpty { return contentWarning.notice }
        // After the text, so the links in it keep their places.
        return "\(postText)\n\n\(contentWarning.notice)"
    }
    public var shownTitle: String? { coversText ? nil : translation?.shown?.title ?? title }
    public var shownLinks: [Item.Link] { coversText ? [] : translation?.shown?.links ?? links }
    private var coversText: Bool { contentWarning?.coversText == true }
    public var shownQuote: Item.Quote? {
        guard !coversText else { return nil }
        guard var quote, let answer = quoteTranslation?.shown else { return quote }
        quote.body = answer.body
        return quote
    }

    public subscript(translatingQuote quote: Bool) -> ReadingTranslation? {
        get { quote ? quoteTranslation : translation }
        set {
            if quote { quoteTranslation = newValue } else { translation = newValue }
        }
    }

    public func translationInput(quote: Bool) -> TranslatedText? {
        guard !coversText else { return nil }
        if quote {
            guard let q = self.quote, !q.isUnavailable else { return nil }
            return TranslatedText(body: q.body)
        }
        return TranslatedText(title: title, body: body, links: links)
    }
}

private extension TimelineRow {
    func matchesRevision(_ item: Item) -> Bool {
        guard item.id == id, item.sourceID == sourceID, item.mergeKey == mergeKey else { return false }
        let bounded = Self.bounded(item.body, item.links)
        let headline = item.title.map { Self.line($0, limit: Self.titleLimit) }
        return headline.map { Data($0.utf8) } == title.map { Data($0.utf8) }
            && bounded.0.utf8.elementsEqual(body.utf8) && bounded.1 == links
            // A hidden author's quote is left out of the row, not of the post.
            && (item.quote == quote || quote == nil)
    }
}

extension InfluxStore {
    /// A translation is valid for exactly one revision. Recheck inside the
    /// writer since an edit or a sign-out can win a race with the engine.
    public func saveTranslations(_ results: [(row: TimelineRow, quote: Bool, value: ReadingTranslation)]) async throws {
        guard !results.isEmpty else { return }
        try await writer.write { db in
            for (row, quote, value) in results {
                guard let item = try Item.fetchOne(db, key: row.id), row.matchesRevision(item),
                      value.answer != nil || value.mode == .rejected else { continue }
                let bytes = try value.answer.map { try JSONEncoder().encode($0) }
                try db.execute(sql: """
                    INSERT OR REPLACE INTO localTranslation(itemID, isQuote, source, target, answer)
                    VALUES (?, ?, ?, ?, ?)
                    """, arguments: [row.id, quote, value.source, value.target, bytes])
            }
        }
    }

    /// Join with the current item so a stale timeline cannot pick up the
    /// translation of an edit. Keep this read out of timeline observation.
    public func translations(for rows: [TimelineRow], target: String) async throws -> [Int64: [Bool: ReadingTranslation]] {
        let ids = rows.map(\.id)
        guard !ids.isEmpty else { return [:] }
        return try await writer.read { db in
            var values: [Int64: [Bool: ReadingTranslation]] = [:]
            let originals = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for start in stride(from: 0, to: ids.count, by: 500) {
                let batch = Array(ids[start..<min(start + 500, ids.count)])
                let query: SQL = """
                    SELECT item.*, t.isQuote, t.source, t.answer
                    FROM localTranslation t JOIN item ON item.id = t.itemID
                    WHERE t.target = \(target) AND t.itemID IN \(batch)
                    """
                for record in try SQLRequest<Row>(literal: query).fetchAll(db) {
                    let item = try Item(row: record)
                    guard let id = item.id, let row = originals[id], row.matchesRevision(item) else { continue }
                    var value = ReadingTranslation(source: record["source"], target: target)
                    if let data: Data = record["answer"] {
                        value.answer = try JSONDecoder().decode(TranslatedText.self, from: data)
                        value.mode = .translated
                    } else {
                        value.mode = .rejected
                    }
                    values[id, default: [:]][record["isQuote"]] = value
                }
            }
            return values
        }
    }
}

extension InfluxStore {
    public func translationRow(for item: Item) async throws -> TimelineRow? {
        guard let id = item.id else { return nil }
        return try await writer.read { db in
            let row = try Self.rowsRequest(.sources([item.sourceID]), mergeKey: item.mergeKey).fetchOne(db)
            return row?.id == id ? row : nil
        }
    }
}
