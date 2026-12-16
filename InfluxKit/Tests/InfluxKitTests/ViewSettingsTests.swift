import Foundation
import GRDB
import Testing
@testable import InfluxKit

struct ViewSettingsTests {
    private let source = Source(id: "rss:https://example.com/feed", kind: .rss, title: "News",
                                url: "https://example.com/feed", colorIndex: 1)

    private func example() async throws -> (InfluxStore, SavedView) {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [source])
        let view = SavedView(name: "Morning", sourceIDs: [source.id, "removed"], sortIndex: 0)
        try await store.save(view: view)
        try await store.save(filter: ContentFilter(pattern: "sale", match: .keyword))
        try await store.save(filter: ContentFilter(pattern: "quiet", match: .keyword, viewID: SavedView.allID))
        try await store.save(filter: ContentFilter(pattern: "review", match: .keyword, viewID: SavedView.bookmarksID))
        try await store.save(filter: ContentFilter(pattern: "^ad", match: .regex, viewID: view.id, isEnabled: false))
        return (store, view)
    }

    @Test func reviewIsReadOnlyAndImportKeepsScopesAndQueuesChanges() async throws {
        let (origin, view) = try await example()
        let text = try await origin.exportViewSettings()
        #expect(!text.contains("example.com"))
        #expect(!text.contains(view.id))
        #expect(!text.contains("removed"))
        #expect(!text.contains("News"))
        #expect(!text.contains("updatedAt"))
        let target = try InfluxStore.inMemory()
        try await target.save(sources: [source])
        let previous = SavedView(name: view.name, sourceIDs: [], sortIndex: 5)
        try await target.save(view: previous)
        let before = try await target.pendingSyncChanges()
        let plan = try await target.reviewViewSettings(text)
        #expect(try await target.pendingSyncChanges() == before)
        #expect(try await target.savedViews().map(\.id) == [previous.id])
        #expect(try await target.filters().isEmpty)
        let copy = try #require(plan.views.first)
        #expect(copy.name == "Morning (2)")
        #expect(copy.missing == 1 && copy.sourceTitles == ["News"])
        #expect(copy.id != view.id && copy.id != previous.id)
        try await target.applyViewSettings(plan)
        let result = try await target.savedViews()
        #expect(result.map(\.id) == [previous.id, copy.id])
        #expect(result.last?.sourceIDs == [source.id])
        #expect(result.last?.sortIndex == 6)
        let filters = try await target.filters()
        #expect(filters.count == 4)
        #expect(filters.contains { $0.viewID == nil && $0.pattern == "sale" })
        #expect(filters.contains { $0.viewID == SavedView.allID && $0.pattern == "quiet" })
        #expect(filters.contains { $0.viewID == SavedView.bookmarksID && $0.pattern == "review" })
        #expect(filters.contains { $0.viewID == copy.id && $0.pattern == "^ad" && $0.match == .regex && !$0.isEnabled })
        let changes = try await target.pendingSyncChanges().filter { !before.contains($0) }
        #expect(changes.filter { $0.type == .contentFilter }.count == 4)
        #expect(changes.filter { $0.type == .savedView }.count == 1)
        await #expect(throws: ViewSettingsError.changedSinceReview) { try await target.applyViewSettings(plan) }
        let again = try await target.reviewViewSettings(text)
        #expect(again.filters.count == 1)
    }

    @Test func missingSourcesNeverBecomeSubscriptionsAndCannotChangeDuringReview() async throws {
        let (origin, _) = try await example()
        let text = try await origin.exportViewSettings()
        let target = try InfluxStore.inMemory()
        let empty = try InfluxStore.inMemory()
        let plan = try await target.reviewViewSettings(text)
        #expect(plan.views.first?.missing == 2)
        await #expect(throws: ViewSettingsError.changedSinceReview) { try await empty.applyViewSettings(plan) }
        try await target.save(sources: [source])
        await #expect(throws: ViewSettingsError.changedSinceReview) { try await target.applyViewSettings(plan) }
        #expect(try await target.savedViews().isEmpty)
        try await empty.applyViewSettings(empty.reviewViewSettings(text))
        #expect(try await empty.sources().isEmpty)
        #expect(try await empty.savedViews().first?.sourceIDs == [])
    }

    @Test func acceptsAnIndependentDocumentAndRejectsInvalidFieldsInIsolation() async throws {
        let target = try InfluxStore.inMemory()
        let document = """
        {
          "format":"bespokebits.settings/1","app":"influx","module":"views","secrets":[],
          "settings":{
            "views":[{"name":"All","sources":[],"filters":[]}],
            "everyView":[],"all":[],"bookmarks":[{"pattern":"ad","match":"keyword","enabled":true}]
          }
        }
        """
        let review = try await target.reviewViewSettings(document)
        #expect(review.views.map(\.name) == ["All (2)"])
        #expect(review.filters.map(\.viewID) == [SavedView.bookmarksID])
        for (from, to) in [
            (#""secrets":[]"#, #""secrets":["unknown"]"#),
            (#""sources":[]"#, #""sources":["https://example.com"]"#),
            (#""everyView":[],"#, ""),
            (#""enabled":true"#, #""enabled":1"#),
            (#""match":"keyword""#, #""match":"unknown""#),
        ] {
            let invalid = document.replacingOccurrences(of: from, with: to)
            #expect(invalid != document)
            await #expect(throws: ViewSettingsError.invalidDocument) { try await target.reviewViewSettings(invalid) }
        }
        #expect(try await target.pendingSyncChanges().isEmpty)
    }

    @Test func malformedDocumentsAreRejectedBeforeReview() async throws {
        let (store, _) = try await example()
        let text = try await store.exportViewSettings()
        let before = try await store.pendingSyncChanges()
        for (from, to) in [
            ("bespokebits.settings/1", "bespokebits.settings/2"), ("\"influx\"", "\"other\""),
            ("\"module\" : \"views\"", "\"module\" : \"other\""),
            ("\"name\" :", "\"id\" : 1, \"name\" :"), ("\"^ad\"", "\"(\""), ("\"Morning\"", "\"  \""),
            ("\"enabled\" :", "\"other\" : null, \"enabled\" :"),
        ] {
            let invalid = text.replacingOccurrences(of: from, with: to)
            #expect(invalid != text)
            await #expect(throws: ViewSettingsError.invalidDocument) { try await store.reviewViewSettings(invalid) }
        }
        await #expect(throws: ViewSettingsError.tooLarge) {
            try await store.reviewViewSettings(String(repeating: "a", count: 1_048_577))
        }
        #expect(try await store.pendingSyncChanges() == before)
    }

    @Test func aFailedFilterInsertRollsBackBothTheViewAndSyncChanges() async throws {
        let (origin, _) = try await example()
        let target = try InfluxStore.inMemory()
        let plan = try await target.reviewViewSettings(origin.exportViewSettings())
        try await target.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectFilter BEFORE INSERT ON contentFilter
                BEGIN SELECT RAISE(ABORT, 'Test conflict'); END
                """)
        }
        await #expect(throws: DatabaseError.self) { try await target.applyViewSettings(plan) }
        #expect(try await target.savedViews().isEmpty)
        #expect(try await target.filters().isEmpty)
        #expect(try await target.pendingSyncChanges().isEmpty)
    }
}
