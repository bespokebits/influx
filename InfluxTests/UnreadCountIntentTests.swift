import AppIntents
import Foundation
import InfluxKit
import Testing
@testable import Influx

@Suite(.serialized) @MainActor
struct UnreadCountIntentTests {
    @Test func readsOnlyTheSelectedSavedViewAndResolvesRenames() async throws {
        let store = try InfluxStore.inMemory()
        ShortcutLibrary.store = store
        defer { ShortcutLibrary.store = nil }
        let source = Source(id: "sample", kind: .rss, title: "Sample", colorIndex: 0)
        try await store.save(sources: [source])
        let view = SavedView(name: "Reading", sourceIDs: [source.id], sortIndex: 1)
        let other = SavedView(name: view.name, sourceIDs: [], sortIndex: 0)
        try await store.save(view: view)
        try await store.save(view: other)
        let now = Date()
        try await store.insert((0...2).map { i in
            Item(sourceID: source.id, remoteID: "\(i)", kind: .article, mergeKey: "article:\(i)",
                 authorName: "Author", authorHandle: "", body: "Row \(i)",
                 publishedAt: now.addingTimeInterval(Double(i)), fetchedAt: now)
        })
        let first = try #require(try await store.rows(inView: view.id).first)
        try await store.moveLastReadMarker(viewID: view.id, to: (first.sortDate, first.mergeKey))
        let query = SavedViewQuery()
        let choices = try await query.suggestedEntities()
        #expect(choices.map(\.id) == [other.id, view.id])
        var intent = UnreadCountIntent()
        intent.view = try #require(choices.last)
        try await store.updateView(id: view.id) { $0.name = "Later" }
        let resolved = try await query.entities(for: [view.id, "gone", SavedView.allID, other.id])
        #expect(resolved.map(\.name) == ["Later", "Reading"])
        #expect(try await intent.perform().value == 2)
        try await store.deleteView(id: view.id)
        #expect(try await query.entities(for: [view.id]).isEmpty)
        await #expect(throws: ShortcutLibrary.Unavailable.self) { _ = try await intent.perform() }
    }

    @Test func noFallbackToTheLibraryWhenUnavailableOrReplaced() async throws {
        #expect(UnreadCountIntent.authenticationPolicy == .requiresLocalDeviceAuthentication)
        #expect(UnreadCountIntent.allowedExecutionTargets == .main)
        #expect(SavedViewQuery.allowedExecutionTargets == .main)
        #expect(ShortcutLibrary.store == nil)
        await #expect(throws: ShortcutLibrary.Unavailable.self) {
            _ = try await SavedViewQuery().suggestedEntities()
        }
        let original = try InfluxStore.inMemory()
        let replacement = try InfluxStore.inMemory()
        ShortcutLibrary.store = original
        defer { ShortcutLibrary.store = nil }
        await #expect(throws: ShortcutLibrary.Unavailable.self) {
            _ = try await ShortcutLibrary.read { _ in
                await MainActor.run { ShortcutLibrary.store = replacement }
                return 1
            }
        }
    }
}
