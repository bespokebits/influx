import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GRDB

/// Shares an in-flight page fetch between the Reader and background feed refresh.
public actor ArticleLibrary {
    private let store: InfluxStore
    private let resolver: MediaResolver
    private var loading: [URL: Task<ReaderArticle?, Never>] = [:]
    private var filling = false
    private var arrivalsDuringFill = false

    public init(store: InfluxStore, resolver: MediaResolver = MediaResolver(client: URLSession.shared)) {
        self.store = store
        self.resolver = resolver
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
        if let task = loading[url] { return await task.value ?? cached }
        let task = Task { [store, resolver] () -> ReaderArticle? in
            let limit = 2 * 1024 * 1024
            var article: ReaderArticle?
            if let (data, response) = await resolver.response(HTTPRedirects.upgraded(url) ?? url, headers: ["Accept": "text/html, application/xhtml+xml"],
                                                               upTo: limit + 1, timeout: .seconds(12)),
               data.count <= limit, response.statusCode == 200,
               ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased()),
               let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
                article = ReaderArticle.extract(html, base: response.url ?? url)
            }
            try? await store.saveReaderArticle(article, at: url)
            return article
        }
        loading[url] = task
        let article = await task.value
        loading[url] = nil
        return article ?? cached
    }

    /// One background fetch at a time. Failed pages can be retried at the
    /// next day's refresh, or immediately by opening them in the Reader.
    public func fill() async {
        if filling {
            arrivalsDuringFill = true
            return
        }
        filling = true
        defer { filling = false }
        repeat {
            arrivalsDuringFill = false
            guard let addresses = try? await store.pendingReaderArticles() else { return }
            for address in addresses {
                guard !Task.isCancelled else { return }
                if let url = URL(string: address) { _ = await article(at: url) }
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
                    AND (r.fetchedAt IS NULL OR r.fetchedAt < ?)
                GROUP BY item.url ORDER BY MAX(item.fetchedAt) DESC
                """, arguments: [Item.Kind.article.rawValue, now.addingTimeInterval(-86400)])
        }
    }
}
