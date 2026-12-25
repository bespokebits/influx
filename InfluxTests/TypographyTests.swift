import Foundation
import Testing
import InfluxKit
@testable import Influx

/// Reading sizes, Dynamic Type and the font used for article excerpts.
@Suite struct TypographySizes {
    @Test func dynamicTypeStillScalesEveryRole() {
        let base = Typography(scale: 1, sizes: Typography.phone)
        #expect(base.body.pointSize >= 17)
        #expect(base.meta.pointSize >= 13)
        #expect(base.linkSummary.pointSize >= 15)
        let large = Typography(scale: 1.35, sizes: Typography.phone)
        #expect(large.body.pointSize > base.body.pointSize)
        #expect(large.title.pointSize > base.title.pointSize)
        #expect(large.excerpt.pointSize > base.excerpt.pointSize)
        #expect(large.meta.pointSize > base.meta.pointSize)
        #expect(large != base)
    }

    @Test func anArticleBodyIsSetAsAnExcerpt() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [Source(id: "r", kind: .rss, title: "Blog", colorIndex: 0)])
        var item = Item(sourceID: "r", remoteID: "1", kind: .post, mergeKey: "https://blog.example/1",
                        authorName: "Ana", authorHandle: "blog.example", body: "An excerpt",
                        publishedAt: Date(timeIntervalSince1970: 1_800_000_000), fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
        item.kind = .article
        try await store.insert([item])
        let row = try #require(try await store.rows().first)
        let type = Typography(sizes: Typography.phone)
        let font = RowText.body(row, type).attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont
        #expect(font?.pointSize == type.excerpt.pointSize)
    }
}
