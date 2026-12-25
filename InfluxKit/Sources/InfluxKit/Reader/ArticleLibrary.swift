import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GRDB

/// Shares an in-flight page fetch between the Reader and background feed refresh.
public actor ArticleLibrary {
    private let store: InfluxStore
    private let resolver: MediaResolver
    private var loading: [URL: Task<Fetch, Never>] = [:]
    private var filling = false
    private var arrivalsDuringFill = false
    /// Pages whose last fetch got no answer at all, and when. They aren't
    /// kept as failed: a page asked for on a weak connection (an airport's
    /// Wi-Fi) is asked for again once `unansweredHold` has passed, rather
    /// than the next day. Kept in memory only, so a relaunch asks again.
    private var unanswered: [URL: Date] = [:]
    private let now: @Sendable () -> Date

    /// How long a background fill leaves a page that got no answer.
    static let unansweredHold: TimeInterval = 15 * 60
    /// How long after an article arrives a background fill goes on asking
    /// for a page that gave no article, once a day. A page behind a paywall
    /// or drawn by scripts gives none on any later day either.
    static let retryWindow: TimeInterval = 3 * 86_400
    /// Pages in a row that get no answer before a fill stops: the
    /// device is most likely offline, and the next fill starts again.
    static let unansweredInARow = 3

    public init(store: InfluxStore, resolver: MediaResolver = MediaResolver(client: URLSession.shared)) {
        self.init(store: store, resolver: resolver, now: { Date() })
    }

    init(store: InfluxStore, resolver: MediaResolver, now: @escaping @Sendable () -> Date) {
        self.store = store
        self.resolver = resolver
        self.now = now
    }

    public func feedArticle(for id: Int64) async -> ReaderArticle? {
        try? await store.writer.read { db in
            let data = try Data.fetchOne(db, sql: "SELECT body FROM feedArticle WHERE itemID = ?", arguments: [id])
            return try data.map { try JSONDecoder().decode(ReaderArticle.self, from: $0) }
        }
    }

    public func article(at url: URL) async -> ReaderArticle? {
        // A page kept under an older format is fetched again, and kept as
        // it is when the fetch fails.
        let cached = try? await store.readerArticle(url)
        if let cached, (cached.format ?? 1) >= ReaderArticle.currentFormat { return cached }
        if let task = loading[url] { return await task.value.article ?? cached }
        let task = Task { [store, resolver, now] () -> Fetch in
            let limit = 2 * 1024 * 1024
            var article: ReaderArticle?
            switch await resolver.page(HTTPRedirects.upgraded(url) ?? url, headers: ["Accept": "text/html, application/xhtml+xml"],
                                       upTo: limit + 1, timeout: .seconds(12)) {
            case .unanswered:
                // Nothing is kept: the page is asked for again soon.
                return Fetch(article: nil, answered: false)
            case .refused:
                break
            case .answered(let data, let response):
                if data.count <= limit, response.statusCode == 200,
                   ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased()),
                   let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
                    article = ReaderArticle.extract(html, base: response.url ?? url)
                }
            }
            try? await store.saveReaderArticle(article, at: url, now: now())
            return Fetch(article: article, answered: true)
        }
        loading[url] = task
        let fetch = await task.value
        loading[url] = nil
        unanswered[url] = fetch.answered ? nil : now()
        return fetch.article ?? cached
    }

    private struct Fetch: Sendable {
        var article: ReaderArticle?
        /// False when the page got no answer at all.
        var answered: Bool
    }

    /// One background fetch at a time. A page that was answered but
    /// couldn't be read is retried at the next day's refresh, for the first
    /// days after its article arrived (`retryWindow`); one that got
    /// no answer, at a fill after `unansweredHold`. Either is retried at
    /// once by opening it in the Reader.
    public func fill() async {
        if filling {
            arrivalsDuringFill = true
            return
        }
        filling = true
        defer { filling = false }
        repeat {
            arrivalsDuringFill = false
            let start = now()
            guard let addresses = try? await store.pendingReaderArticles(now: start) else { return }
            var unansweredInARow = 0
            for address in addresses {
                guard !Task.isCancelled else { return }
                guard let url = URL(string: address) else { continue }
                if let when = unanswered[url], start.timeIntervalSince(when) < Self.unansweredHold { continue }
                _ = await article(at: url)
                if unanswered[url] == nil {
                    unansweredInARow = 0
                } else {
                    unansweredInARow += 1
                    // Offline: leave the rest for a later fill.
                    if unansweredInARow >= Self.unansweredInARow { return }
                }
            }
        } while arrivalsDuringFill
    }
}

extension InfluxStore {
    /// Watch arrivals from every connector, including article sources outside RSS.
    public func observeNewestArticleID() -> AsyncValueObservation<Int64?> {
        ValueObservation.tracking { db in
            try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM item WHERE kind = 'article'")
        }.removeDuplicates().values(in: writer)
    }

    func readerArticle(_ url: URL) async throws -> ReaderArticle? {
        try await writer.read { db in
            let data = try Data.fetchOne(db, sql: "SELECT body FROM readerArticle WHERE url = ?", arguments: [url.absoluteString])
            return try data.map { try JSONDecoder().decode(ReaderArticle.self, from: $0) }
        }
    }

    func saveReaderArticle(_ article: ReaderArticle?, at url: URL, now: Date = Date()) async throws {
        let body = try article.map { try JSONEncoder().encode($0) }
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO readerArticle (url, body, fetchedAt) VALUES (?, ?, ?)
                ON CONFLICT(url) DO UPDATE SET body = excluded.body, fetchedAt = excluded.fetchedAt
                WHERE excluded.body IS NOT NULL OR readerArticle.body IS NULL
                """, arguments: [url.absoluteString, body, now])
        }
    }

    func pendingReaderArticles(now: Date = Date()) async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: """
                SELECT item.url FROM item LEFT JOIN readerArticle r ON r.url = item.url
                WHERE item.kind = ? AND item.url IS NOT NULL AND r.body IS NULL
                    AND (r.fetchedAt IS NULL OR (r.fetchedAt < ? AND item.fetchedAt > ?))
                GROUP BY item.url ORDER BY MAX(item.fetchedAt) DESC
                """, arguments: [Item.Kind.article.rawValue, now.addingTimeInterval(-86400),
                                 now.addingTimeInterval(-ArticleLibrary.retryWindow)])
        }
    }
}
